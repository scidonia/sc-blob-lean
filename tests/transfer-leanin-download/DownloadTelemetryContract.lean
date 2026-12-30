/-
  The LeanIn download telemetry contracts.

  A downstream consumer imports `Blob`, `Blob.S3.Object`, `Blob.Transfer`,
  `BlobTransferLeanin.Download`, `BlobTransportLeanin`, and `Http.Telemetry`, builds a `Pooled`
  with `Pooled.create` over a fresh one-worker started-carrier executor, and invokes
  `Blob.Transfer.Leanin.download` from the unpinned caller with an optional recording
  `Blob.Telemetry.Observer` and a fixed-clock `Blob.Client PooledM`. Every run starts one fresh
  scripted loopback peer (`peer.c`, bound only to `127.0.0.1`) and a fresh temporary destination
  directory, closes the pool with `Pooled.close` while carriers still run, then stops and joins
  the carriers and shuts down the blocking pool, peer, and temporary directory:

  * DLT1: omitting the observer, passing `({} : Blob.Telemetry.Observer)`, or passing
    `Observer.inert` leaves results, destination bytes, temporary-file absence, parsed wire
    requests, and HTTP lifecycle records (with `parent = none` and `destinationRole = none`)
    unchanged; a detector observer proves the same route invokes all supplied callbacks;
  * DLT2: one start record and one complete record bracket every download exit path, with
    bounded outcomes, accumulated response bytes, planned range counts, and mapped failure
    kinds for success, per-range short-body failure, and HEAD failure;
  * DLT3: each planned range emits one attempt observation and positive response payload
    observations whose per-range sums match the attempt and complete bytes, ordered payloads
    before their range attempt and ranges in plan order;
  * DLT4: every emitted transfer record repr contains none of the marker URL, credential,
    bucket/key, destination path, temporary suffix, or signed-header strings, while the same
    detector finds every marker in a synthetic control and the markers reach the wire and
    destination fixtures;
  * DLT5: transfer start/complete root and attempt spans parent every HTTP lifecycle record
    exactly (HEAD to the root, each range GET to its attempt span), and a configured
    destination role reaches both seams while an unset role stays none.

  The recording transfer observer appends typed events into an `IO.Ref` log; the recording HTTP
  observer appends typed lifecycle records into an `IO.Ref` log; the peer's structured
  `REQUEST`/`CLOSED` records are parsed and bound by accept id, ordinal, method, path, and Range
  header. Assertions compare parsed values and typed fields, not tokens in concatenated text.
  Timeouts are watchdogs only and no assertion depends on elapsed time.
-/
import Blob
import Blob.S3.Object
import Blob.Transfer
import Blob.Telemetry
import BlobTransportLeanin
import BlobTransferLeanin.Common
import BlobTransferLeanin.Download
import Http.Telemetry
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Blocking
import LeanIn.Runtime.Clock
import LeanIn.Runtime.Io
import LeanIn.Runtime.Leaf
import LeanIn.Sched.Executor
import LeanIn.Task.Error

open Blob.Transfer
open Blob.Transfer.Leanin
open Blob.Transport.Leanin

namespace BlobTransferLeaninDownloadTelemetryCheck

/-! ## Reporting -/

structure Reporter where
  failures : IO.Ref Nat
  total : IO.Ref Nat

namespace Reporter

def new : IO Reporter := do
  pure { failures := ← IO.mkRef 0, total := ← IO.mkRef 0 }

def pass (reporter : Reporter) (label : String) : IO Unit := do
  reporter.total.modify (· + 1)
  IO.println s!"PASS {label}"

def fail (reporter : Reporter) (label detail : String) : IO Unit := do
  reporter.total.modify (· + 1)
  reporter.failures.modify (· + 1)
  IO.println s!"FAIL {label}: {detail}"

def check (reporter : Reporter) (label : String) (condition : Bool) : IO Unit :=
  if condition then reporter.pass label
  else reporter.fail label "the condition was false"

def checkEq {α : Type} [BEq α] [Repr α] (reporter : Reporter) (label : String)
    (expected actual : α) : IO Unit :=
  if expected == actual then reporter.pass label
  else reporter.fail label s!"expected {repr expected}, got {repr actual}"

end Reporter

/-! ## The scripted loopback peer -/

structure Peer where
  port : Nat
  child : IO.Process.Child { stdin := .piped, stdout := .piped, stderr := .inherit }

private def readLine (handle : IO.FS.Handle) (limit : Nat) : IO String := do
  let mut bytes : Array UInt8 := #[]
  let mut go := true
  while go && bytes.size < limit do
    let chunk ← handle.read 1
    if chunk.size == 0 then
      go := false
    else if chunk.get! 0 == 10 then
      go := false
    else
      bytes := bytes.push (chunk.get! 0)
  pure (String.fromUTF8? (ByteArray.mk bytes) |>.getD "")

private def readLineFrom (handle : IO.FS.Handle) (limit : Nat) (timeoutMs : Nat := 5000) :
    IO (Option String) := do
  let reader ← IO.asTask (readLine handle limit) _root_.Task.Priority.dedicated
  let mut finished := false
  let mut waited : Nat := 0
  while !finished && waited < timeoutMs do
    finished ← IO.hasFinished reader
    if !finished then
      IO.sleep 10
      waited := waited + 10
  if finished then do
    match ← IO.wait reader with
    | .error _ => pure none
    | .ok line => pure (some line)
  else pure none

private def stopPeerBestEffort (peer : Peer) : IO Unit := do
  try peer.child.kill catch _ => pure ()
  try let _ ← peer.child.wait catch _ => pure ()

private def startPeer (executable mode : String) : IO Peer := do
  let child : IO.Process.Child { stdin := .piped, stdout := .piped, stderr := .inherit } ←
    IO.Process.spawn {
      cmd := executable
      args := #[mode]
      stdin := .piped
      stdout := .piped
      stderr := .inherit }
  let line ← readLineFrom child.stdout 128 5000
  let text := (line.getD "").trimAscii.toString
  let port? : Option Nat :=
    if text.startsWith "PORT " then (text.drop 5).toString.toNat? else none
  match port? with
  | some port => pure { port, child }
  | none => do
      try child.kill catch _ => pure ()
      throw (IO.userError s!"the peer printed {reprStr text} instead of a port line")

private def stopPeerAndCollect (peer : Peer) : IO (Array String) := do
  try
    peer.child.stdin.putStr "QUIT\n"
    peer.child.stdin.flush
  catch _ => pure ()
  let mut lines : Array String := #[]
  let mut done := false
  while !done do
    match ← readLineFrom peer.child.stdout 4096 5000 with
    | none => done := true
    | some line =>
        if line.isEmpty then done := true
        else lines := lines.push line
  pure lines

/-! ## Structured peer records -/

structure PeerEvent where
  kind : String
  acceptId : Nat
  ordinal : Nat := 0
  method : String := ""
  path : String := ""
  range : String := ""

private def parseEventLine (line : String) : Except String PeerEvent :=
  let fields := (line.trimAscii.toString).splitOn " "
  match fields with
  | ["REQUEST", accept, ordinal, method, path, range] =>
      match accept.toNat?, ordinal.toNat? with
      | some acceptId, some ord =>
          pure { kind := "REQUEST", acceptId, ordinal := ord, method, path, range }
      | _, _ => .error s!"unparsed peer line {reprStr line}"
  | ["CLOSED", accept] =>
      match accept.toNat? with
      | some acceptId => pure { kind := "CLOSED", acceptId }
      | none => .error s!"unparsed peer line {reprStr line}"
  | _ => .error s!"unparsed peer line {reprStr line}"

private def parseEvents (lines : Array String) : Except String (Array PeerEvent) := do
  let mut events : Array PeerEvent := #[]
  for line in lines do
    let text := (line.trimAscii.toString)
    if !text.isEmpty then
      events := events.push (← parseEventLine text)
  pure events

private def requestEvents (events : Array PeerEvent) : Array PeerEvent :=
  events.filter fun event => event.kind == "REQUEST"

private def requestBindingsValid (requests : Array PeerEvent) : Bool :=
  requests.all (fun request => request.acceptId != 0 && request.ordinal >= 1) &&
    let pairs := requests.toList.map fun request => (request.acceptId, request.ordinal)
    pairs.eraseDups.length == pairs.length

private def requestKeys (requests : Array PeerEvent) :
    List (String × String × String) :=
  requests.toList.map fun request => (request.method, request.path, request.range)

private def parseRangePair (value : String) : Option (Nat × Nat) :=
  let text := value.trimAscii.toString
  if !text.startsWith "bytes=" then
    none
  else
    let body := (text.drop 6).toString
    match body.splitOn "-" with
    | [first, last] =>
        match first.toNat?, last.toNat? with
        | some a, some b => some (a, b)
        | _, _ => none
    | _ => none

/-! ## Runtime setup and shared fixtures -/

private abbrev Executor := LeanIn.Runtime.Executor 256

private def freshExecutor (workers : Nat) : IO Executor :=
  LeanIn.Sched.Executor.new LeanIn.Task.Item 256 workers

private def newStop : IO (LeanIn.Task.Task Unit) := do
  let cell ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let token ← LeanIn.Task.Cancel.new
  pure { cell, token }

private def liveControls : IO TransportLeanin.Controls := do
  let hooks ← LeanIn.Runtime.Hooks.new
  pure { hooks := hooks
         clock := LeanIn.Runtime.Clock.live hooks
         stop := ← newStop }

private def clientFor (port : Nat) : Blob.Client PooledM :=
  { endpoint :=
      { scheme := "http"
        host := "127.0.0.1"
        port := some port
        region := "test" }
    credentials :=
      { accessKeyId := "AKIDEXAMPLE"
        secretAccessKey := "contract-secret-value" }
    clock := pure { date := "20200101", time := "000000" } }

private def objectFor : Blob.S3.ObjectRef := { bucket := "bucket", key := "key" }

private def textOf (bytes : ByteArray) : String :=
  String.fromUTF8? bytes |>.getD s!"<{bytes.size} octets>"

private def makeRequest (client : Blob.Client PooledM) (object : Blob.S3.ObjectRef)
    (destination : String) (chunkSize concurrency : Nat) (declaredLength : Option Nat)
    (suffix : String := ".part") : DownloadRequest :=
  { client := client
    object := object
    destination := destination
    options := { chunkSize := chunkSize, concurrency := concurrency,
                 temporarySuffix := suffix }
    declaredLength := declaredLength }

/-- Run one scenario over its own fresh executor and blocking pool: start carriers for every
worker, create the pool on the unpinned test thread, run the body, close the pool while the
carriers still run, then stop and join the carriers and shut down the blocking pool, peer, and
temporary directory. A pool create error or body exception is a case failure; a pool close
failure is reported. Returns the body result when it completed. -/
private def withPoolRun {α : Type} (reporter : Reporter) (label executable mode : String)
    (workers : Nat) (config : Pooled.Config)
    (body : Peer → System.FilePath → FileEnv → Pooled → IO α) : IO (Option α) := do
  let dir ← IO.FS.createTempDir
  let peerRef ← IO.mkRef (none : Option Peer)
  let blockPoolRef ← IO.mkRef (none : Option LeanIn.Runtime.BlockingPool)
  let resultRef ← IO.mkRef (none : Option α)
  try
    let peer ← startPeer executable mode
    peerRef.set (some peer)
    let blockPool ← LeanIn.Runtime.BlockingPool.new 1
    blockPoolRef.set (some blockPool)
    let hooks ← LeanIn.Runtime.Hooks.new
    let env : FileEnv := { pool := blockPool, hooks := hooks }
    let executor ← freshExecutor workers
    let carriers ← LeanIn.Runtime.startCarriersFrom executor 0
      (LeanIn.Sched.Executor.workerCount executor)
    let outcome ←
      try
        match ← Pooled.create executor config (liveControls : IO TransportLeanin.Controls) with
        | .error error =>
            reporter.fail (label ++ " pool create") (reprStr error)
            pure (none : Option IO.Error)
        | .ok pooled =>
            try
              let value ← body peer dir env pooled
              resultRef.set (some value)
              pure (none : Option IO.Error)
            catch error => pure (some error)
            finally
              match ← Pooled.close pooled with
              | none => pure ()
              | some error => reporter.fail (label ++ " pool close") (reprStr error)
      catch error => pure (some error)
    try LeanIn.Runtime.Carriers.stop carriers catch _ => pure ()
    try LeanIn.Runtime.Carriers.join carriers catch _ => pure ()
    match outcome with
    | some error => reporter.fail (label ++ " setup") (toString error)
    | none => pure ()
  catch error =>
    reporter.fail (label ++ " setup") (toString error)
  finally
    match ← blockPoolRef.get with
    | some pool => (try LeanIn.Runtime.BlockingPool.shutdownAndWait pool catch _ => pure ())
    | none => pure ()
    match ← peerRef.get with
    | some peer => stopPeerBestEffort peer
    | none => pure ()
    try IO.FS.removeDirAll dir catch _ => pure ()
  pure (← resultRef.get)

/-! ## Recording transfer observer fake -/

private inductive TransferEvent where
  | start (record : Blob.Telemetry.TransferStart)
  | attempt (record : Blob.Telemetry.AttemptObservation)
  | retry (record : Blob.Telemetry.RetryObservation)
  | payload (record : Blob.Telemetry.PayloadObservation)
  | complete (record : Blob.Telemetry.TransferComplete)
deriving Repr

private def recordingTransferObserver (log : IO.Ref (Array TransferEvent)) :
    Blob.Telemetry.Observer :=
  { Blob.Telemetry.Observer.inert with
    onTransferStart := some (fun record => log.modify (·.push (.start record)))
    onAttempt := some (fun record => log.modify (·.push (.attempt record)))
    onRetry := some (fun record => log.modify (·.push (.retry record)))
    onPayload := some (fun record => log.modify (·.push (.payload record)))
    onTransferComplete := some (fun record => log.modify (·.push (.complete record))) }

private def allTransferCallbacksPresent (observer : Blob.Telemetry.Observer) : Bool :=
  observer.onTransferStart.isSome && observer.onAttempt.isSome && observer.onRetry.isSome &&
    observer.onPayload.isSome && observer.onTransferComplete.isSome

private def allTransferCallbacksAbsent (observer : Blob.Telemetry.Observer) : Bool :=
  observer.onTransferStart.isNone && observer.onAttempt.isNone && observer.onRetry.isNone &&
    observer.onPayload.isNone && observer.onTransferComplete.isNone

private def startEvents (events : Array TransferEvent) :
    Array Blob.Telemetry.TransferStart :=
  events.filterMap fun event =>
    match event with
    | .start record => some record
    | _ => none

private def attemptEvents (events : Array TransferEvent) :
    Array Blob.Telemetry.AttemptObservation :=
  events.filterMap fun event =>
    match event with
    | .attempt record => some record
    | _ => none

private def retryEvents (events : Array TransferEvent) :
    Array Blob.Telemetry.RetryObservation :=
  events.filterMap fun event =>
    match event with
    | .retry record => some record
    | _ => none

private def payloadEvents (events : Array TransferEvent) :
    Array Blob.Telemetry.PayloadObservation :=
  events.filterMap fun event =>
    match event with
    | .payload record => some record
    | _ => none

private def completeEvents (events : Array TransferEvent) :
    Array Blob.Telemetry.TransferComplete :=
  events.filterMap fun event =>
    match event with
    | .complete record => some record
    | _ => none

private def completeOf? (events : Array TransferEvent) :
    Option Blob.Telemetry.TransferComplete :=
  match completeEvents events with
  | completes =>
      match completes[0]? with
      | some complete => some complete
      | none => none

private def completeOutcome? (events : Array TransferEvent) :
    Option Blob.Telemetry.Outcome :=
  match completeOf? events with
  | some complete => some complete.outcome
  | none => none

private def transferEventFieldText : TransferEvent → String
  | .start r =>
      s!"{reprStr r.direction}|{reprStr r.totalBytes}|{reprStr r.rangeCount}|{reprStr r.partCount}|{reprStr r.trace}|{reprStr r.destinationRole}"
  | .attempt r =>
      s!"{reprStr r.kind}|{reprStr r.attempt}|{reprStr r.offset}|{reprStr r.length}|{reprStr r.outcome}|{reprStr r.bytes.requestBytes}|{reprStr r.bytes.responseBytes}|{reprStr r.trace}|{reprStr r.destinationRole}"
  | .retry r =>
      s!"{reprStr r.kind}|{reprStr r.attempt}|{reprStr r.nextAttempt}|{reprStr r.outcome}|{reprStr r.trace}|{reprStr r.destinationRole}"
  | .payload r =>
      s!"{reprStr r.kind}|{reprStr r.attempt}|{reprStr r.direction}|{reprStr r.bytes}|{reprStr r.trace}|{reprStr r.destinationRole}"
  | .complete r =>
      s!"{reprStr r.direction}|{reprStr r.outcome}|{reprStr r.bytes.requestBytes}|{reprStr r.bytes.responseBytes}|{reprStr r.rangeCount}|{reprStr r.partCount}|{reprStr r.retries}|{reprStr r.trace}|{reprStr r.destinationRole}"

/-! ## Recording HTTP observer fake -/

private structure TelemetryRecord where
  kind : String
  requestId : Nat := 0
  parent : Option Http.Telemetry.TraceContext := none
  destinationRole : Option Http.Telemetry.DestinationRole := none
  hop : Nat := 0
  attempt : Nat := 0
  method : Option Http.Method := none
  url : Option Http.Url := none
  outcome : Option Http.Telemetry.Outcome := none
  bytes : Http.Telemetry.PayloadBytes := {}
  retries : Nat := 0
  redirects : Nat := 0
  headers : Array Http.Header := #[]
deriving Repr, BEq

private def recordingObserver (log : IO.Ref (Array TelemetryRecord)) :
    Http.Telemetry.Observer :=
  { prepareHop := fun context request => do
      let headers : Array Http.Header := #[]
      log.modify (·.push {
        kind := "prepareHop"
        hop := context.hop
        requestId := context.requestId
        parent := context.parent
        destinationRole := context.destinationRole
        method := some request.method
        url := some request.url
        headers := headers })
      pure headers
    prepareAttempt := fun context request => do
      let headers : Array Http.Header := #[]
      log.modify (·.push {
        kind := "prepareAttempt"
        hop := context.hop
        attempt := context.attempt
        requestId := context.requestId
        parent := context.parent
        destinationRole := context.destinationRole
        method := some request.method
        url := some request.url
        headers := headers })
      pure headers
    onClientStart := fun start =>
      log.modify (·.push {
        kind := "onClientStart"
        requestId := start.requestId
        parent := start.parent
        destinationRole := start.destinationRole
        method := some start.method
        url := some start.url })
    onAttempt := fun observation =>
      log.modify (·.push {
        kind := "onAttempt"
        hop := observation.hop
        attempt := observation.attempt
        requestId := observation.requestId
        parent := observation.parent
        destinationRole := observation.destinationRole
        outcome := some observation.outcome
        bytes := observation.bytes })
    onClientComplete := fun lifecycle =>
      log.modify (·.push {
        kind := "onClientComplete"
        requestId := lifecycle.requestId
        parent := lifecycle.parent
        destinationRole := lifecycle.destinationRole
        method := some lifecycle.method
        url := some lifecycle.url
        outcome := some lifecycle.outcome
        bytes := lifecycle.bytes
        retries := lifecycle.retries
        redirects := lifecycle.redirects }) }

private def lifecycleKinds : List String :=
  ["onClientStart", "prepareHop", "prepareAttempt", "onAttempt", "onClientComplete"]

private def insertTelemetryRecord (record : TelemetryRecord)
    (groups : List (Nat × List TelemetryRecord)) : List (Nat × List TelemetryRecord) :=
  match groups with
  | [] => [(record.requestId, [record])]
  | (id, records) :: rest =>
      if id == record.requestId then
        (id, records ++ [record]) :: rest
      else
        (id, records) :: insertTelemetryRecord record rest

private def lifecycleGroups (records : Array TelemetryRecord) :
    List (Nat × List TelemetryRecord) :=
  records.toList.foldl (fun groups record => insertTelemetryRecord record groups) []

private def normalizeTelemetryRecord (record : TelemetryRecord) : TelemetryRecord :=
  let normalizedUrl :=
    match record.url with
    | some url => some { url with port := none }
    | none => none
  { record with requestId := 0, url := normalizedUrl }

/-- Assert one lifecycle's callback shape: exactly the five lifecycle callbacks in order, one
nonzero `requestId` shared by every record, the expected role on every record, the expected
method on `onClientStart` and `onClientComplete`, no headers from the two preparation hooks, and
the expected outcome. When `expectedParent` is `some parent`, every record must carry that
exact parent; `none` skips the parent assertion. -/
private def checkLifecycleRecords (reporter : Reporter) (label : String)
    (records : List TelemetryRecord)
    (expectedRole : Option Http.Telemetry.DestinationRole)
    (expectedMethod : Option Http.Method)
    (expectedParent : Option (Option Http.Telemetry.TraceContext))
    (expectedOutcome : Http.Telemetry.Outcome) : IO Unit := do
  reporter.checkEq (label ++ " callback count") 5 records.length
  reporter.checkEq (label ++ " callback order") lifecycleKinds
    (records.map fun record => record.kind)
  let ids := records.map fun record => record.requestId
  match ids with
  | id :: rest =>
      reporter.check (label ++ " requestId is nonzero") (id != 0)
      reporter.check (label ++ " every record shares one requestId")
        (rest.all fun other => other == id)
  | [] => reporter.fail (label ++ " lifecycle requestId") "no lifecycle records were recorded"
  reporter.check (label ++ " every record carries the expected destinationRole")
    (records.all fun record => record.destinationRole == expectedRole)
  match expectedParent with
  | some parent =>
      reporter.check (label ++ " every record carries the expected parent")
        (records.all fun record => record.parent == parent)
  | none => pure ()
  let starts := records.filter fun record => record.kind == "onClientStart"
  match starts with
  | [start] =>
      reporter.checkEq (label ++ " onClientStart method") expectedMethod start.method
  | _ => reporter.fail (label ++ " one onClientStart") s!"got {starts.length} records"
  let hops := records.filter fun record => record.kind == "prepareHop"
  reporter.check (label ++ " prepareHop returns no headers")
    (hops.all fun record => record.headers.isEmpty)
  let attempts := records.filter fun record => record.kind == "prepareAttempt"
  reporter.check (label ++ " prepareAttempt returns no headers")
    (attempts.all fun record => record.headers.isEmpty)
  let completes := records.filter fun record => record.kind == "onClientComplete"
  match completes with
  | [complete] =>
      reporter.checkEq (label ++ " onClientComplete outcome") (some expectedOutcome)
        complete.outcome
      reporter.checkEq (label ++ " onClientComplete method") expectedMethod complete.method
  | _ => reporter.fail (label ++ " one onClientComplete") s!"got {completes.length} records"

private def lifecycleIds (groups : List (Nat × List TelemetryRecord)) : List Nat :=
  groups.map fun group => group.1

/-! ## Transfer trace and result helpers -/

private def isLowerHexChar (c : Char) : Bool :=
  let n := c.toNat
  (48 <= n && n <= 57) || (97 <= n && n <= 102)

private def isCanonicalHex (text : String) (width : Nat) : Bool :=
  text.length == width && text.toList.all isLowerHexChar &&
    !(text.toList.all fun c => c == '0')

private def isCanonicalTrace (trace : Http.Telemetry.TraceContext) : Bool :=
  isCanonicalHex trace.traceId 32 && isCanonicalHex trace.spanId 16

private def containsSubstr (haystack needle : String) : Bool :=
  needle.isEmpty || (haystack.splitOn needle).length > 1

/-! ## Download observation snapshots -/

private structure RunSnapshot where
  result : Option Blob.Transfer.DownloadResult := none
  failure : Option DownloadFailure := none
  destinationBytes : Option ByteArray := none
  tempPresent : Bool := false
  requests : Array PeerEvent := #[]

private def collectDownload (reporter : Reporter) (label : String)
    (peer : Peer) (dir : System.FilePath) (destName : String) (suffix : String)
    (outcome : Except DownloadFailure DownloadResult) : IO RunSnapshot := do
  let dest := dir / destName
  let temp := dest.toString ++ suffix
  let destPresent ← System.FilePath.pathExists dest
  let destBytes ← if destPresent then some <$> IO.FS.readBinFile dest else pure none
  let tempPresent ← System.FilePath.pathExists temp
  let lines ← stopPeerAndCollect peer
  match parseEvents lines with
  | .error detail =>
      reporter.fail (label ++ " peer records") detail
      pure {
        result := match outcome with | .ok result => some result | .error _ => none
        failure := match outcome with | .ok _ => none | .error failure => some failure
        destinationBytes := destBytes
        tempPresent := tempPresent
        requests := #[] }
  | .ok events =>
      pure {
        result := match outcome with | .ok result => some result | .error _ => none
        failure := match outcome with | .ok _ => none | .error failure => some failure
        destinationBytes := destBytes
        tempPresent := tempPresent
        requests := requestEvents events }

private def snapshotEqual (a b : RunSnapshot) : Bool :=
  a.result == b.result && a.failure.isNone && b.failure.isNone &&
    a.destinationBytes == b.destinationBytes && a.tempPresent == b.tempPresent &&
    requestKeys a.requests == requestKeys b.requests

private def checkResultOk (reporter : Reporter) (label : String) (snapshot : RunSnapshot)
    (bytesWritten rangeCount : Nat) (etag : Option String) : IO Unit :=
  match snapshot.result with
  | some result => do
      reporter.checkEq (label ++ " result.bytesWritten") bytesWritten result.bytesWritten
      reporter.checkEq (label ++ " result.rangeCount") rangeCount result.rangeCount
      reporter.checkEq (label ++ " result.etag") etag result.etag
  | none =>
      reporter.fail (label ++ " result is ok")
        (match snapshot.failure with
         | some failure => reprStr failure
         | none => "no result or failure was recorded")

private def checkDestinationBytes (reporter : Reporter) (label : String)
    (snapshot : RunSnapshot) (expected : String) : IO Unit :=
  match snapshot.destinationBytes with
  | some bytes =>
      if bytes == expected.toUTF8 then
        reporter.pass (label ++ " destination bytes")
      else
        reporter.fail (label ++ " destination bytes")
          s!"expected {repr expected}, got {repr (textOf bytes)}"
  | none => reporter.fail (label ++ " destination bytes") "destination file was absent"

private def checkDestinationAbsent (reporter : Reporter) (label : String)
    (snapshot : RunSnapshot) : IO Unit :=
  reporter.check (label ++ " destination absent") snapshot.destinationBytes.isNone

private def checkTemporaryAbsent (reporter : Reporter) (label : String)
    (snapshot : RunSnapshot) : IO Unit :=
  reporter.check (label ++ " temporary path absent") (!snapshot.tempPresent)

private def checkRequestSequence (reporter : Reporter) (label : String)
    (requests : Array PeerEvent)
    (expected : List (String × String × String)) : IO Unit := do
  reporter.checkEq (label ++ " request (method,path,range) sequence") expected
    (requestKeys requests)
  reporter.check (label ++ " request accept/ordinal bindings are valid distinct")
    (requestBindingsValid requests)

/-- Check the common start/complete bracket of one transfer event log: exactly one start first,
one complete last, all retries zero, canonical root trace, bounded start/complete fields,
complete range count, and complete response bytes equal to the sum of attempt bytes. -/
private def checkStartComplete (reporter : Reporter) (label : String)
    (events : Array TransferEvent)
    (expectedRole : Option Http.Telemetry.DestinationRole)
    (expectedRangeCount : Nat)
    (expectedSuccessBytes : Option Nat) : IO (Option Http.Telemetry.TraceContext) := do
  let starts := startEvents events
  let completes := completeEvents events
  let attempts := attemptEvents events
  let retries := retryEvents events
  reporter.checkEq (label ++ " start event count") 1 starts.size
  reporter.checkEq (label ++ " complete event count") 1 completes.size
  reporter.checkEq (label ++ " retry event count") 0 retries.size
  let firstIsStart :=
    match events[0]? with
    | some (.start _) => true
    | _ => false
  reporter.check (label ++ " start is the first event") firstIsStart
  let lastIndex := if events.size == 0 then 0 else events.size - 1
  let lastIsComplete :=
    events.size > 0 &&
      (match events[lastIndex]? with
       | some (.complete _) => true
       | _ => false)
  reporter.check (label ++ " complete is the last event") lastIsComplete
  let middlePositions :=
    ((events.toList.zip (List.range events.size)).filterMap fun (event, index) =>
      match event with
      | .attempt _ => some index
      | .payload _ => some index
      | _ => none)
  reporter.check (label ++ " every attempt/payload lies strictly between start and complete")
    (events.size > 0 && middlePositions.all fun index => 0 < index && index + 1 < events.size)
  let attemptByteSum :=
    attempts.toList.foldl (fun acc attempt => acc + attempt.bytes.responseBytes) 0
  match starts[0]? with
  | none =>
      reporter.fail (label ++ " start and complete records present")
        "missing start event"
      pure none
  | some start =>
      match completes[0]? with
      | none =>
          reporter.fail (label ++ " start and complete records present")
            "missing complete event"
          pure none
      | some complete =>
          reporter.checkEq (label ++ " start direction") Blob.Telemetry.Direction.download
            start.direction
          reporter.checkEq (label ++ " start totalBytes") (none : Option Nat) start.totalBytes
          reporter.checkEq (label ++ " start rangeCount") (none : Option Nat) start.rangeCount
          reporter.checkEq (label ++ " start partCount") (none : Option Nat) start.partCount
          reporter.checkEq (label ++ " start destinationRole") expectedRole start.destinationRole
          reporter.check (label ++ " start trace is some canonical trace")
            (match start.trace with
             | some root => isCanonicalTrace root
             | none => false)
          reporter.checkEq (label ++ " complete direction") Blob.Telemetry.Direction.download
            complete.direction
          reporter.checkEq (label ++ " complete trace equals start trace")
            start.trace complete.trace
          reporter.checkEq (label ++ " complete destinationRole") expectedRole
            complete.destinationRole
          reporter.checkEq (label ++ " complete partCount") 0 complete.partCount
          reporter.checkEq (label ++ " complete retries") 0 complete.retries
          reporter.checkEq (label ++ " complete rangeCount") expectedRangeCount complete.rangeCount
          reporter.checkEq (label ++ " complete requestBytes") 0 complete.bytes.requestBytes
          reporter.checkEq (label ++ " complete response bytes equal attempt response byte sum")
            attemptByteSum complete.bytes.responseBytes
          match expectedSuccessBytes with
          | some expected =>
              reporter.checkEq
                (label ++ " complete response bytes equal expected success bytes")
                expected complete.bytes.responseBytes
          | none => pure ()
          pure start.trace

private def checkRangeAttempts (reporter : Reporter) (label : String)
    (attempts : Array Blob.Telemetry.AttemptObservation)
    (expectedRole : Option Http.Telemetry.DestinationRole)
    (expected : List (Nat × Nat × Nat × Blob.Telemetry.Outcome × Nat)) : IO Unit := do
  reporter.checkEq (label ++ " attempt count") expected.length attempts.size
  for pair in attempts.toList.zip expected do
    let entry := pair.1
    let spec := pair.2
    let index := spec.1
    let offset := spec.2.1
    let length := spec.2.2.1
    let outcome := spec.2.2.2.1
    let bytes := spec.2.2.2.2
    reporter.checkEq (label ++ s!" attempt range {index} kind")
      (Blob.Telemetry.AttemptKind.range index) entry.kind
    reporter.checkEq (label ++ s!" attempt range {index} attempt number") 1 entry.attempt
    reporter.checkEq (label ++ s!" attempt range {index} offset") offset entry.offset
    reporter.checkEq (label ++ s!" attempt range {index} length") length entry.length
    reporter.checkEq (label ++ s!" attempt range {index} outcome") outcome entry.outcome
    reporter.checkEq (label ++ s!" attempt range {index} response bytes")
      bytes entry.bytes.responseBytes
    reporter.checkEq (label ++ s!" attempt range {index} destinationRole")
      expectedRole entry.destinationRole

private def checkAttemptTraces (reporter : Reporter) (label : String)
    (attempts : Array Blob.Telemetry.AttemptObservation)
    (root : Http.Telemetry.TraceContext) : IO Unit := do
  let traces := attempts.toList.map fun attempt => attempt.trace
  reporter.check
    (label ++ " every attempt trace is canonical under root traceId and not the root span")
    (traces.all fun trace? =>
      match trace? with
      | some trace =>
          isCanonicalTrace trace && trace.traceId == root.traceId &&
            trace.spanId != root.spanId
      | none => false)
  let spans := traces.filterMap fun trace? =>
    match trace? with
    | some trace => some trace.spanId
    | none => none
  reporter.check (label ++ " attempt span ids are distinct")
    (spans.length == attempts.size && spans.eraseDups.length == spans.length)

private def attemptFor? (attempts : List Blob.Telemetry.AttemptObservation) (index : Nat) :
    Option Blob.Telemetry.AttemptObservation :=
  attempts.find? fun attempt => attempt.kind == Blob.Telemetry.AttemptKind.range index

private def checkPayloadShape (reporter : Reporter) (label : String)
    (events : Array TransferEvent)
    (expectedRole : Option Http.Telemetry.DestinationRole)
    (expectedSums : List (Nat × Nat)) : IO Unit := do
  let attempts := attemptEvents events
  let payloads := payloadEvents events
  let attemptList := attempts.toList
  reporter.check (label ++ " every payload byte count is positive")
    (payloads.toList.all fun payload => payload.bytes > 0)
  reporter.check (label ++ " every payload is response direction")
    (payloads.toList.all fun payload =>
      payload.direction == Http.Telemetry.PayloadDirection.response)
  reporter.check (label ++ " every payload attempt is 1")
    (payloads.toList.all fun payload => payload.attempt == 1)
  reporter.check (label ++ " every payload carries the expected destinationRole")
    (payloads.toList.all fun payload => payload.destinationRole == expectedRole)
  reporter.check (label ++ " every payload kind is a range kind")
    (payloads.toList.all fun payload =>
      match payload.kind with
      | .range _ => true
      | _ => false)
  reporter.check (label ++ " every payload trace equals its range attempt trace")
    (payloads.toList.all fun payload =>
      match payload.kind with
      | .range index =>
          match attemptFor? attemptList index with
          | some attempt => payload.trace == attempt.trace
          | none => false
      | _ => false)
  for spec in expectedSums do
    let index := spec.1
    let expectedBytes := spec.2
    let rangePayloads := payloads.toList.filter fun payload =>
      payload.kind == Blob.Telemetry.AttemptKind.range index
    reporter.check (label ++ s!" range {index} has at least one payload event")
      (!rangePayloads.isEmpty)
    let sum := rangePayloads.foldl (fun acc payload => acc + payload.bytes) 0
    reporter.checkEq (label ++ s!" range {index} payload byte sum") expectedBytes sum
  let totalPayload := payloads.toList.foldl (fun acc payload => acc + payload.bytes) 0
  let totalAttempt :=
    attempts.toList.foldl (fun acc attempt => acc + attempt.bytes.responseBytes) 0
  reporter.checkEq (label ++ " total payload bytes equal total attempt response bytes")
    totalAttempt totalPayload
  match completeOf? events with
  | some complete =>
      reporter.checkEq (label ++ " complete response bytes equal total payload bytes")
        totalPayload complete.bytes.responseBytes
  | none => reporter.fail (label ++ " complete present") "no complete event"

private def checkRangeOrdering (reporter : Reporter) (label : String)
    (events : Array TransferEvent) (rangeCount : Nat) : IO Unit := do
  let positions (pred : TransferEvent → Bool) : List Nat :=
    ((events.toList.zip (List.range events.size)).filterMap fun (event, index) =>
      if pred event then some index else none)
  let startPositions := positions fun event =>
    match event with
    | .start _ => true
    | _ => false
  let completePositions := positions fun event =>
    match event with
    | .complete _ => true
    | _ => false
  let middlePositions := positions fun event =>
    match event with
    | .attempt _ => true
    | .payload _ => true
    | _ => false
  reporter.check (label ++ " start precedes all attempt/payload events")
    (match startPositions with
     | [start] => middlePositions.all fun index => start < index
     | _ => false)
  reporter.check (label ++ " complete follows all attempt/payload events")
    (match completePositions with
     | [complete] => middlePositions.all fun index => index < complete
     | _ => false)
  for index in List.range rangeCount do
    let payloadPositions := positions fun event =>
      match event with
      | .payload payload => payload.kind == Blob.Telemetry.AttemptKind.range index
      | _ => false
    let attemptPositions := positions fun event =>
      match event with
      | .attempt attempt => attempt.kind == Blob.Telemetry.AttemptKind.range index
      | _ => false
    reporter.check (label ++ s!" range {index} has exactly one attempt event")
      (attemptPositions.length == 1)
    match attemptPositions with
    | [attemptIndex] =>
        reporter.check (label ++ s!" every payload for range {index} precedes its attempt")
          (payloadPositions.all fun payloadIndex => payloadIndex < attemptIndex)
        if index + 1 < rangeCount then
          let nextPayloadPositions := positions fun event =>
            match event with
            | .payload payload =>
                payload.kind == Blob.Telemetry.AttemptKind.range (index + 1)
            | _ => false
          reporter.check
            (label ++ s!" range {index} attempt precedes every payload for range {index + 1}")
            (nextPayloadPositions.all fun payloadIndex => attemptIndex < payloadIndex)
    | _ => pure ()

/-! ## Observed transfer run helper -/

private structure ObservedRun where
  snapshot : RunSnapshot := {}
  events : Array TransferEvent := #[]
  httpRecords : Array TelemetryRecord := #[]

private def runTransferDownload (reporter : Reporter) (label executable mode : String)
    (config : Pooled.Config) (httpLog : IO.Ref (Array TelemetryRecord))
    (destName : String) (suffix : String := ".part")
    (makeRequest : Peer → System.FilePath → DownloadRequest) :
    IO (Option ObservedRun) := do
  let transferLog ← IO.mkRef (#[] : Array TransferEvent)
  let observer := recordingTransferObserver transferLog
  withPoolRun reporter label executable mode 1 config
      fun peer dir env pooled => do
    let request := makeRequest peer dir
    let outcome ← download pooled env request observer
    let snapshot ← collectDownload reporter label peer dir destName suffix outcome
    let events ← transferLog.get
    let httpRecords ← httpLog.get
    pure { snapshot := snapshot, events := events, httpRecords := httpRecords }

private def defaultMakeRequest (declaredLength : Option Nat)
    (chunkSize concurrency : Nat := 4) : Peer → System.FilePath → DownloadRequest :=
  fun peer dir =>
    makeRequest (clientFor peer.port) objectFor ((dir / "object.bin").toString)
      chunkSize concurrency declaredLength

/-! ## DLT1 — Inert default leaves download behavior unchanged, runs no callbacks, and sets no
HTTP parent -/

private def checkFourGood11HttpLifecycles (reporter : Reporter) (label : String)
    (records : Array TelemetryRecord) : IO Unit := do
  let groups := lifecycleGroups records
  reporter.checkEq (label ++ " lifecycle count") 4 groups.length
  let ids := lifecycleIds groups
  reporter.check (label ++ " lifecycle requestIds are nonzero")
    (ids.all fun id => id != 0)
  reporter.checkEq (label ++ " lifecycle requestIds are distinct")
    ids.length ids.eraseDups.length
  match groups with
  | [(_, headRecords), (_, get0Records), (_, get1Records), (_, get2Records)] => do
      checkLifecycleRecords reporter (label ++ " HEAD lifecycle") headRecords
        none (some .head)
        (some (none : Option Http.Telemetry.TraceContext))
        (Http.Telemetry.Outcome.response { code := 200 })
      checkLifecycleRecords reporter (label ++ " GET range 0 lifecycle") get0Records
        none (some .get)
        (some (none : Option Http.Telemetry.TraceContext))
        (Http.Telemetry.Outcome.response { code := 206 })
      checkLifecycleRecords reporter (label ++ " GET range 1 lifecycle") get1Records
        none (some .get)
        (some (none : Option Http.Telemetry.TraceContext))
        (Http.Telemetry.Outcome.response { code := 206 })
      checkLifecycleRecords reporter (label ++ " GET range 2 lifecycle") get2Records
        none (some .get)
        (some (none : Option Http.Telemetry.TraceContext))
        (Http.Telemetry.Outcome.response { code := 206 })
  | _ =>
      reporter.fail (label ++ " four lifecycles by distinct requestId")
        s!"got {groups.length} lifecycle groups"

private def checkDlt1 (reporter : Reporter) (executable : String) : IO Unit := do
  let baseline? ← withPoolRun reporter "DLT1 baseline" executable "good11" 1
      ({} : Pooled.Config) fun peer dir env pooled => do
    let request := defaultMakeRequest none 4 1 peer dir
    let outcome ← download pooled env request
    collectDownload reporter "DLT1 baseline" peer dir "object.bin" ".part" outcome
  match baseline? with
  | none => pure ()
  | some baseline => do
      checkResultOk reporter "DLT1 baseline" baseline 11 3 (some "\"etag-a\"")
      checkDestinationBytes reporter "DLT1 baseline" baseline "hello world"
      checkTemporaryAbsent reporter "DLT1 baseline" baseline
      reporter.checkEq "DLT1 baseline request count" 4 baseline.requests.size
      checkRequestSequence reporter "DLT1 baseline" baseline.requests
        [("HEAD", "/bucket/key", "-"), ("GET", "/bucket/key", "bytes=0-3"),
         ("GET", "/bucket/key", "bytes=4-7"), ("GET", "/bucket/key", "bytes=8-10")]

      let httpLog2 ← IO.mkRef (#[] : Array TelemetryRecord)
      let config2 : Pooled.Config :=
        { ({} : Pooled.Config) with telemetry := recordingObserver httpLog2 }
      let run2? ← withPoolRun reporter "DLT1 omitted observer" executable "good11" 1
          config2 fun peer dir env pooled => do
        let request := defaultMakeRequest none 4 1 peer dir
        let outcome ← download pooled env request
        let snapshot ← collectDownload reporter "DLT1 omitted observer" peer dir
          "object.bin" ".part" outcome
        let records ← httpLog2.get
        pure (snapshot, records)
      match run2? with
      | none => pure ()
      | some (snapshot2, records2) => do
          reporter.check "DLT1 omitted observer snapshot equals baseline"
            (snapshotEqual snapshot2 baseline)
          reporter.checkEq "DLT1 omitted observer request count" 4
            snapshot2.requests.size
          checkFourGood11HttpLifecycles reporter "DLT1 omitted observer HTTP" records2

          let inertEmpty : Blob.Telemetry.Observer := {}
          reporter.checkEq "DLT1 explicit empty observer isInert is true" true
            (Blob.Telemetry.Observer.isInert inertEmpty)
          reporter.check "DLT1 explicit empty observer has all five callback fields none"
            (allTransferCallbacksAbsent inertEmpty)
          let httpLog3 ← IO.mkRef (#[] : Array TelemetryRecord)
          let config3 : Pooled.Config :=
            { ({} : Pooled.Config) with telemetry := recordingObserver httpLog3 }
          let run3? ← withPoolRun reporter "DLT1 explicit inert observer" executable "good11" 1
              config3 fun peer dir env pooled => do
            let request := defaultMakeRequest none 4 1 peer dir
            let outcome ← download pooled env request inertEmpty
            let snapshot ← collectDownload reporter "DLT1 explicit inert observer" peer dir
              "object.bin" ".part" outcome
            let records ← httpLog3.get
            pure (snapshot, records)
          match run3? with
          | none => pure ()
          | some (snapshot3, records3) => do
              reporter.check "DLT1 explicit inert observer snapshot equals baseline"
                (snapshotEqual snapshot3 baseline)
              reporter.checkEq "DLT1 explicit inert observer request count" 4
                snapshot3.requests.size
              checkFourGood11HttpLifecycles reporter "DLT1 explicit inert observer HTTP" records3
              reporter.checkEq
                "DLT1 normalized HTTP log equals omitted-observer normalized HTTP log"
                (records2.map normalizeTelemetryRecord)
                (records3.map normalizeTelemetryRecord)

              let inertDefault : Blob.Telemetry.Observer := Blob.Telemetry.Observer.inert
              reporter.checkEq "DLT1 Observer.inert isInert is true" true
                (Blob.Telemetry.Observer.isInert inertDefault)
              reporter.check "DLT1 Observer.inert has all five callback fields none"
                (allTransferCallbacksAbsent inertDefault)
              let run4? ← withPoolRun reporter "DLT1 inert without HTTP" executable "good11" 1
                  ({} : Pooled.Config) fun peer dir env pooled => do
                let request := defaultMakeRequest none 4 1 peer dir
                let outcome ← download pooled env request inertDefault
                collectDownload reporter "DLT1 inert without HTTP" peer dir
                  "object.bin" ".part" outcome
              match run4? with
              | none => pure ()
              | some snapshot4 => do
                  reporter.check "DLT1 inert without HTTP snapshot equals baseline"
                    (snapshotEqual snapshot4 baseline)
                  reporter.checkEq "DLT1 inert without HTTP request count" 4
                    snapshot4.requests.size

                  let transferLog ← IO.mkRef (#[] : Array TransferEvent)
                  let detectorObserver := recordingTransferObserver transferLog
                  reporter.check "DLT1 detector observer supplies all five callbacks"
                    (allTransferCallbacksPresent detectorObserver)
                  let run5? ← withPoolRun reporter "DLT1 detector observer" executable "good11" 1
                      ({} : Pooled.Config) fun peer dir env pooled => do
                    let request := defaultMakeRequest none 4 1 peer dir
                    let outcome ← download pooled env request detectorObserver
                    let snapshot ← collectDownload reporter "DLT1 detector observer" peer dir
                      "object.bin" ".part" outcome
                    let events ← transferLog.get
                    pure (snapshot, events)
                  match run5? with
                  | none => pure ()
                  | some (snapshot5, events5) => do
                      reporter.check "DLT1 detector observer snapshot equals baseline"
                        (snapshotEqual snapshot5 baseline)
                      let root? ← checkStartComplete reporter "DLT1 detector observer" events5
                        none 3 (some 11)
                      let attempts := attemptEvents events5
                      let payloads := payloadEvents events5
                      reporter.checkEq "DLT1 detector observer attempt count" 3 attempts.size
                      reporter.check "DLT1 detector observer payload bytes are all positive"
                        (payloads.toList.all fun payload => payload.bytes > 0)
                      for rangeIndex in List.range 3 do
                        reporter.check
                          (s!"DLT1 detector observer range {rangeIndex} has at least one payload")
                          (payloads.toList.any fun payload =>
                            payload.kind == Blob.Telemetry.AttemptKind.range rangeIndex)
                      let totalPayload :=
                        payloads.toList.foldl (fun acc payload => acc + payload.bytes) 0
                      reporter.checkEq "DLT1 detector observer total payload bytes" 11 totalPayload
                      reporter.checkEq "DLT1 detector observer complete response bytes"
                        11 (match completeOf? events5 with
                            | some complete => complete.bytes.responseBytes
                            | none => 0)
                      reporter.checkEq "DLT1 detector observer retry event count" 0
                        (retryEvents events5).size
                      match root? with
                      | some _ => pure ()
                      | none => reporter.fail "DLT1 detector observer root trace" "missing root"

/-! ## DLT2 — Start/complete records: ordering, success outcomes and bytes, failure outcomes and
mapped kinds -/

private def checkDlt2 (reporter : Reporter) (executable : String) : IO Unit := do
  let httpLog2a ← IO.mkRef (#[] : Array TelemetryRecord)
  let runA? ← runTransferDownload reporter "DLT2(a)" executable "good11"
    ({} : Pooled.Config) httpLog2a "object.bin" ".part" (defaultMakeRequest none 4 1)
  match runA? with
  | none => pure ()
  | some obs => do
      let label := "DLT2(a) good11"
      let snapshot := obs.snapshot
      let events := obs.events
      checkResultOk reporter label snapshot 11 3 (some "\"etag-a\"")
      checkDestinationBytes reporter label snapshot "hello world"
      checkTemporaryAbsent reporter label snapshot
      reporter.checkEq (label ++ " request count") 4 snapshot.requests.size
      checkRequestSequence reporter label snapshot.requests
        [("HEAD", "/bucket/key", "-"), ("GET", "/bucket/key", "bytes=0-3"),
         ("GET", "/bucket/key", "bytes=4-7"), ("GET", "/bucket/key", "bytes=8-10")]
      let root? ← checkStartComplete reporter label events none 3 (some 11)
      reporter.checkEq (label ++ " complete outcome") (some Blob.Telemetry.Outcome.success)
        (completeOutcome? events)
      let attempts := attemptEvents events
      checkRangeAttempts reporter label attempts
        (none : Option Http.Telemetry.DestinationRole)
        [(0, 0, 4, .success, 4), (1, 4, 4, .success, 4), (2, 8, 3, .success, 3)]
      match root? with
      | some root => checkAttemptTraces reporter label attempts root
      | none => reporter.fail (label ++ " root trace") "start trace was missing"

  let httpLog2b ← IO.mkRef (#[] : Array TelemetryRecord)
  let runB? ← runTransferDownload reporter "DLT2(b)" executable "good8"
    ({} : Pooled.Config) httpLog2b "object.bin" ".part"
    (defaultMakeRequest (some 8) 4 1)
  match runB? with
  | none => pure ()
  | some obs => do
      let label := "DLT2(b) good8"
      let snapshot := obs.snapshot
      let events := obs.events
      checkResultOk reporter label snapshot 8 2 none
      checkDestinationBytes reporter label snapshot "abcdefgh"
      checkTemporaryAbsent reporter label snapshot
      reporter.checkEq (label ++ " request count") 2 snapshot.requests.size
      checkRequestSequence reporter label snapshot.requests
        [("GET", "/bucket/key", "bytes=0-3"), ("GET", "/bucket/key", "bytes=4-7")]
      let root? ← checkStartComplete reporter label events none 2 (some 8)
      reporter.checkEq (label ++ " complete outcome") (some Blob.Telemetry.Outcome.success)
        (completeOutcome? events)
      let attempts := attemptEvents events
      checkRangeAttempts reporter label attempts
        (none : Option Http.Telemetry.DestinationRole)
        [(0, 0, 4, .success, 4), (1, 4, 4, .success, 4)]
      match root? with
      | some root => checkAttemptTraces reporter label attempts root
      | none => reporter.fail (label ++ " root trace") "start trace was missing"

  let httpLog2c ← IO.mkRef (#[] : Array TelemetryRecord)
  let runC? ← runTransferDownload reporter "DLT2(c)" executable "dl3-6"
    ({} : Pooled.Config) httpLog2c "object.bin" ".part"
    (defaultMakeRequest (some 8) 4 1)
  match runC? with
  | none => pure ()
  | some obs => do
      let label := "DLT2(c) dl3-6"
      let snapshot := obs.snapshot
      let events := obs.events
      match snapshot.failure with
      | some (.range cause) => do
          reporter.checkEq (label ++ " range failure index") 1 cause.index
          reporter.checkEq (label ++ " range failure range")
            ({ offset := 4, length := 4 } : Blob.Transfer.Plan.Range) cause.range
          match cause.failure with
          | .object (.build _) =>
              reporter.pass (label ++ " range failure is .object (.build _)")
          | other =>
              reporter.fail (label ++ " range failure is .object (.build _)") (reprStr other)
      | other =>
          reporter.fail (label ++ " result is .error (.range _)")
            (match other with
             | some failure => reprStr failure
             | none => "result was ok")
      checkDestinationAbsent reporter label snapshot
      checkTemporaryAbsent reporter label snapshot
      reporter.checkEq (label ++ " request count") 2 snapshot.requests.size
      checkRequestSequence reporter label snapshot.requests
        [("GET", "/bucket/key", "bytes=0-3"), ("GET", "/bucket/key", "bytes=4-7")]
      let root? ← checkStartComplete reporter label events none 2 none
      reporter.checkEq (label ++ " complete outcome")
        (some (Blob.Telemetry.Outcome.failure .object)) (completeOutcome? events)
      reporter.checkEq (label ++ " complete response bytes") 6
        (match completeOf? events with
         | some complete => complete.bytes.responseBytes
         | none => 0)
      let attempts := attemptEvents events
      checkRangeAttempts reporter label attempts
        (none : Option Http.Telemetry.DestinationRole)
        [(0, 0, 4, .success, 4), (1, 4, 4, .failure .object, 2)]
      match root? with
      | some root => checkAttemptTraces reporter label attempts root
      | none => reporter.fail (label ++ " root trace") "start trace was missing"

  let httpLog2d ← IO.mkRef (#[] : Array TelemetryRecord)
  let runD? ← runTransferDownload reporter "DLT2(d)" executable "dl5-head-404"
    ({} : Pooled.Config) httpLog2d "object.bin" ".part" (defaultMakeRequest none 4 1)
  match runD? with
  | none => pure ()
  | some obs => do
      let label := "DLT2(d) dl5-head-404"
      let snapshot := obs.snapshot
      let events := obs.events
      match snapshot.failure with
      | some (.failure (.object (.decode (.xml (.parse .noElements "noRoot" 0))))) =>
          reporter.pass
            (label ++
              " result is .error (.failure (.object (.decode (.xml (.parse .noElements \"noRoot\" 0)))))")
      | other =>
          reporter.fail
            (label ++
              " result is .error (.failure (.object (.decode (.xml (.parse .noElements \"noRoot\" 0)))))")
            (match other with
             | some failure => reprStr failure
             | none => "result was ok")
      checkDestinationAbsent reporter label snapshot
      checkTemporaryAbsent reporter label snapshot
      reporter.checkEq (label ++ " request count") 1 snapshot.requests.size
      checkRequestSequence reporter label snapshot.requests
        [("HEAD", "/bucket/key", "-")]
      let _root? ← checkStartComplete reporter label events none 0 none
      reporter.checkEq (label ++ " complete outcome")
        (some (Blob.Telemetry.Outcome.failure .object)) (completeOutcome? events)
      reporter.checkEq (label ++ " complete response bytes") 0
        (match completeOf? events with
         | some complete => complete.bytes.responseBytes
         | none => 0)
      reporter.checkEq (label ++ " attempt event count") 0 (attemptEvents events).size
      reporter.checkEq (label ++ " payload event count") 0 (payloadEvents events).size

/-! ## DLT3 — Per-range attempts and payload observations, including a failing range and success
control -/

private def checkDlt3Subcase (reporter : Reporter) (label mode executable : String)
    (declaredLength : Option Nat) (expectedAttempts : List (Nat × Nat × Nat × Blob.Telemetry.Outcome × Nat))
    (expectedPayloadSums : List (Nat × Nat)) (expectedSuccessBytes : Option Nat)
    (expectedDestination : Option String) (expectedOutcome : Blob.Telemetry.Outcome) :
    IO Unit := do
  let httpLog ← IO.mkRef (#[] : Array TelemetryRecord)
  let run? ← runTransferDownload reporter label executable mode
    ({} : Pooled.Config) httpLog "object.bin" ".part"
    (defaultMakeRequest declaredLength 4 1)
  match run? with
  | none => pure ()
  | some obs => do
      let events := obs.events
      let attempts := attemptEvents events
      let root? ← checkStartComplete reporter label events none expectedPayloadSums.length
        expectedSuccessBytes
      reporter.checkEq (label ++ " complete outcome") (some expectedOutcome)
        (completeOutcome? events)
      checkRangeAttempts reporter label attempts
        (none : Option Http.Telemetry.DestinationRole) expectedAttempts
      match root? with
      | some root => checkAttemptTraces reporter label attempts root
      | none => reporter.fail (label ++ " root trace") "start trace was missing"
      checkPayloadShape reporter label events
        (none : Option Http.Telemetry.DestinationRole) expectedPayloadSums
      checkRangeOrdering reporter label events expectedPayloadSums.length
      match expectedDestination with
      | some expected => checkDestinationBytes reporter label obs.snapshot expected
      | none => checkDestinationAbsent reporter label obs.snapshot
      checkTemporaryAbsent reporter label obs.snapshot
      reporter.checkEq (label ++ " request count") expectedPayloadSums.length
        obs.snapshot.requests.size
      let expectedRanges := expectedPayloadSums.map fun spec =>
        let offset := spec.1 * 4
        ("GET", "/bucket/key", s!"bytes={offset}-{offset + spec.2 - 1}")
      checkRequestSequence reporter label obs.snapshot.requests expectedRanges

private def checkDlt3 (reporter : Reporter) (executable : String) : IO Unit := do
  checkDlt3Subcase reporter "DLT3(a) good11" "good11" executable (some 11)
    [(0, 0, 4, .success, 4), (1, 4, 4, .success, 4), (2, 8, 3, .success, 3)]
    [(0, 4), (1, 4), (2, 3)] (some 11) (some "hello world")
    Blob.Telemetry.Outcome.success
  checkDlt3Subcase reporter "DLT3(b) good8" "good8" executable (some 8)
    [(0, 0, 4, .success, 4), (1, 4, 4, .success, 4)]
    [(0, 4), (1, 4)] (some 8) (some "abcdefgh")
    Blob.Telemetry.Outcome.success
  let httpLog ← IO.mkRef (#[] : Array TelemetryRecord)
  let run? ← runTransferDownload reporter "DLT3(c)" executable "dl3-6"
    ({} : Pooled.Config) httpLog "object.bin" ".part"
    (defaultMakeRequest (some 8) 4 1)
  match run? with
  | none => pure ()
  | some obs => do
      let label := "DLT3(c) dl3-6"
      let events := obs.events
      let attempts := attemptEvents events
      match obs.snapshot.failure with
      | some (.range cause) => do
          reporter.checkEq (label ++ " range failure index") 1 cause.index
          reporter.checkEq (label ++ " range failure range")
            ({ offset := 4, length := 4 } : Blob.Transfer.Plan.Range) cause.range
          match cause.failure with
          | .object (.build _) =>
              reporter.pass (label ++ " range failure is .object (.build _)")
          | other =>
              reporter.fail (label ++ " range failure is .object (.build _)") (reprStr other)
      | other =>
          reporter.fail (label ++ " result is .error (.range _)")
            (match other with
             | some failure => reprStr failure
             | none => "result was ok")
      checkDestinationAbsent reporter label obs.snapshot
      checkTemporaryAbsent reporter label obs.snapshot
      reporter.checkEq (label ++ " request count") 2 obs.snapshot.requests.size
      checkRequestSequence reporter label obs.snapshot.requests
        [("GET", "/bucket/key", "bytes=0-3"), ("GET", "/bucket/key", "bytes=4-7")]
      let root? ← checkStartComplete reporter label events none 2 none
      reporter.checkEq (label ++ " complete outcome")
        (some (Blob.Telemetry.Outcome.failure .object)) (completeOutcome? events)
      reporter.checkEq (label ++ " complete response bytes") 6
        (match completeOf? events with
         | some complete => complete.bytes.responseBytes
         | none => 0)
      checkRangeAttempts reporter label attempts
        (none : Option Http.Telemetry.DestinationRole)
        [(0, 0, 4, .success, 4), (1, 4, 4, .failure .object, 2)]
      match root? with
      | some root => checkAttemptTraces reporter label attempts root
      | none => reporter.fail (label ++ " root trace") "start trace was missing"
      checkPayloadShape reporter label events
        (none : Option Http.Telemetry.DestinationRole) [(0, 4), (1, 2)]
      checkRangeOrdering reporter label events 2

/-! ## DLT4 — Transfer observation records are bounded/redacted, with affirmative marker
controls -/

private def dlt4Markers : List String :=
  ["http://", "127.0.0.1", "AKIDEXAMPLE", "contract-secret-value",
   "marker-bucket-name", "marker-object-key", "marker-destination-path.bin",
   "marker-temp-suffix", "X-Amz-", "Authorization"]

private def checkNoMarkersInEvents (reporter : Reporter) (label : String)
    (events : Array TransferEvent) : IO Unit := do
  let indexed := events.toList.zip (List.range events.size)
  for pair in indexed do
    let event := pair.1
    let index := pair.2
    let text := reprStr event
    for marker in dlt4Markers do
      reporter.check
        s!"{label} event {index} repr contains no marker {reprStr marker}"
        (!containsSubstr text marker)
  let fieldTexts := events.toList.map transferEventFieldText
  for marker in dlt4Markers do
    reporter.check s!"{label} every projected field text contains no marker {reprStr marker}"
      (fieldTexts.all fun text => !containsSubstr text marker)

private def checkPositiveBoundedContent (reporter : Reporter) (label : String)
    (events : Array TransferEvent) (expectedOutcomeText : String) : IO Unit := do
  let reprs := events.toList.map fun event => reprStr event
  reporter.check (label ++ " event reprs are non-empty")
    (!reprs.isEmpty && reprs.all fun text => !text.isEmpty)
  reporter.check (label ++ " event reprs include the download direction")
    (reprs.any fun text => containsSubstr text "download")
  reporter.check (label ++ " event reprs include a range attempt kind")
    (reprs.any fun text => containsSubstr text "range")
  reporter.check (label ++ " event reprs include the expected outcome text")
    (reprs.any fun text => containsSubstr text expectedOutcomeText)
  reporter.check (label ++ " event reprs include a canonical trace id")
    (match startEvents events with
     | starts =>
        match starts[0]? with
        | some start =>
            match start.trace with
            | some root =>
                reprs.any fun text => containsSubstr text root.traceId &&
                  containsSubstr text root.spanId
            | none => false
        | none => false)
  reporter.check (label ++ " event reprs include a bounded responseBytes field")
    (reprs.any fun text => containsSubstr text "responseBytes")
  reporter.check (label ++ " event reprs include a bounded offset field")
    (reprs.any fun text => containsSubstr text "offset")

private def checkDlt4 (reporter : Reporter) (executable : String) : IO Unit := do
  let syntheticControl :=
    dlt4Markers.foldl (fun acc marker => acc ++ " " ++ marker) ""
  for marker in dlt4Markers do
    reporter.check s!"DLT4 affirmative synthetic control finds marker {reprStr marker}"
      (containsSubstr syntheticControl marker)
  let fixtureClient := clientFor 1
  reporter.checkEq "DLT4 fixture client accessKeyId is the marker credential"
    "AKIDEXAMPLE" fixtureClient.credentials.accessKeyId
  reporter.checkEq "DLT4 fixture client secretAccessKey is the marker credential"
    "contract-secret-value" fixtureClient.credentials.secretAccessKey
  let destName := "marker-destination-path.bin"
  let suffix := ".marker-temp-suffix"
  reporter.check "DLT4 destination filename carries its marker"
    (containsSubstr destName "marker-destination-path.bin")
  reporter.check "DLT4 temporary suffix carries its marker"
    (containsSubstr suffix "marker-temp-suffix")

  let markerObject : Blob.S3.ObjectRef :=
    { bucket := "marker-bucket-name", key := "marker-object-key" }
  let markerRequest (declaredLength : Option Nat) :
      Peer → System.FilePath → DownloadRequest :=
    fun peer dir =>
      makeRequest (clientFor peer.port) markerObject
        (dir / destName).toString 4 1 declaredLength suffix

  let httpLogSuccess ← IO.mkRef (#[] : Array TelemetryRecord)
  let successRun? ← runTransferDownload reporter "DLT4 success" executable "good11"
    ({} : Pooled.Config) httpLogSuccess destName suffix (markerRequest (some 11))
  match successRun? with
  | none => pure ()
  | some obs => do
      let label := "DLT4 success"
      let events := obs.events
      let snapshot := obs.snapshot
      checkResultOk reporter label snapshot 11 3 none
      checkDestinationBytes reporter label snapshot "hello world"
      checkTemporaryAbsent reporter label snapshot
      reporter.check (label ++ " parsed peer requests are non-empty")
        (!snapshot.requests.isEmpty)
      reporter.check (label ++ " every wire path carries the bucket and key markers")
        (snapshot.requests.all fun request =>
          request.path == "/marker-bucket-name/marker-object-key")
      checkNoMarkersInEvents reporter label events
      checkPositiveBoundedContent reporter label events "success"
      let root? ← checkStartComplete reporter label events none 3 (some 11)
      reporter.checkEq (label ++ " complete outcome") (some Blob.Telemetry.Outcome.success)
        (completeOutcome? events)
      let attempts := attemptEvents events
      match root? with
      | some root =>
          checkAttemptTraces reporter label attempts root
          checkRangeAttempts reporter label attempts
            (none : Option Http.Telemetry.DestinationRole)
            [(0, 0, 4, .success, 4), (1, 4, 4, .success, 4), (2, 8, 3, .success, 3)]
      | none => reporter.fail (label ++ " root trace") "start trace was missing"
      checkPayloadShape reporter label events
        (none : Option Http.Telemetry.DestinationRole) [(0, 4), (1, 4), (2, 3)]
      checkRangeOrdering reporter label events 3

  let httpLogFailure ← IO.mkRef (#[] : Array TelemetryRecord)
  let failureRun? ← runTransferDownload reporter "DLT4 failure" executable "dl3-6"
    ({} : Pooled.Config) httpLogFailure destName suffix (markerRequest (some 8))
  match failureRun? with
  | none => pure ()
  | some obs => do
      let label := "DLT4 failure"
      let events := obs.events
      let snapshot := obs.snapshot
      checkDestinationAbsent reporter label snapshot
      checkTemporaryAbsent reporter label snapshot
      reporter.check (label ++ " parsed peer requests are non-empty")
        (!snapshot.requests.isEmpty)
      reporter.check (label ++ " every wire path carries the bucket and key markers")
        (snapshot.requests.all fun request =>
          request.path == "/marker-bucket-name/marker-object-key")
      checkNoMarkersInEvents reporter label events
      checkPositiveBoundedContent reporter label events "failure"
      let root? ← checkStartComplete reporter label events none 2 none
      reporter.checkEq (label ++ " complete outcome")
        (some (Blob.Telemetry.Outcome.failure .object)) (completeOutcome? events)
      reporter.checkEq (label ++ " complete response bytes") 6
        (match completeOf? events with
         | some complete => complete.bytes.responseBytes
         | none => 0)
      let attempts := attemptEvents events
      match root? with
      | some root =>
          checkAttemptTraces reporter label attempts root
          checkRangeAttempts reporter label attempts
            (none : Option Http.Telemetry.DestinationRole)
            [(0, 0, 4, .success, 4), (1, 4, 4, .failure .object, 2)]
      | none => reporter.fail (label ++ " root trace") "start trace was missing"
      checkPayloadShape reporter label events
        (none : Option Http.Telemetry.DestinationRole) [(0, 4), (1, 2)]
      checkRangeOrdering reporter label events 2

/-! ## DLT5 — Attempt spans parent HTTP lifecycles, HEAD parents to the root, and destinationRole
reaches both seams -/

private def checkAllTransferRoles (reporter : Reporter) (label : String)
    (events : Array TransferEvent)
    (expectedRole : Option Http.Telemetry.DestinationRole) : IO Unit := do
  let starts := startEvents events
  let attempts := attemptEvents events
  let payloads := payloadEvents events
  let completes := completeEvents events
  reporter.check (label ++ " every start record carries the expected destinationRole")
    (starts.toList.all fun record => record.destinationRole == expectedRole)
  reporter.check (label ++ " every attempt record carries the expected destinationRole")
    (attempts.toList.all fun record => record.destinationRole == expectedRole)
  reporter.check (label ++ " every payload record carries the expected destinationRole")
    (payloads.toList.all fun record => record.destinationRole == expectedRole)
  reporter.check (label ++ " every complete record carries the expected destinationRole")
    (completes.toList.all fun record => record.destinationRole == expectedRole)

private def checkDlt5 (reporter : Reporter) (executable : String) : IO Unit := do
  let role? := Http.Telemetry.DestinationRole.of? "storage.read"
  reporter.check "DLT5 fixture destination role storage.read is some" role?.isSome
  match role? with
  | none => pure ()
  | some role => do
      let roleHttpLog ← IO.mkRef (#[] : Array TelemetryRecord)
      let roleConfig : Pooled.Config :=
        { ({} : Pooled.Config) with
          telemetry := recordingObserver roleHttpLog
          destinationRole := some role }
      let roleRun? ← runTransferDownload reporter "DLT5 role-set" executable "good11"
        roleConfig roleHttpLog "object.bin" ".part" (defaultMakeRequest none 4 1)
      match roleRun? with
      | none => pure ()
      | some obs => do
          let label := "DLT5 role-set"
          let events := obs.events
          let snapshot := obs.snapshot
          let attempts := attemptEvents events
          checkResultOk reporter label snapshot 11 3 (some "\"etag-a\"")
          checkDestinationBytes reporter label snapshot "hello world"
          checkTemporaryAbsent reporter label snapshot
          reporter.checkEq (label ++ " request count") 4 snapshot.requests.size
          checkRequestSequence reporter label snapshot.requests
            [("HEAD", "/bucket/key", "-"), ("GET", "/bucket/key", "bytes=0-3"),
             ("GET", "/bucket/key", "bytes=4-7"), ("GET", "/bucket/key", "bytes=8-10")]
          let root? ← checkStartComplete reporter label events (some role) 3 (some 11)
          reporter.checkEq (label ++ " complete outcome") (some Blob.Telemetry.Outcome.success)
            (completeOutcome? events)
          checkAllTransferRoles reporter label events (some role)
          match root? with
          | some root => do
              checkRangeAttempts reporter label attempts (some role)
                [(0, 0, 4, .success, 4), (1, 4, 4, .success, 4), (2, 8, 3, .success, 3)]
              checkAttemptTraces reporter label attempts root
              checkPayloadShape reporter label events (some role) [(0, 4), (1, 4), (2, 3)]
              checkRangeOrdering reporter label events 3
              let groups := lifecycleGroups obs.httpRecords
              reporter.checkEq (label ++ " HTTP lifecycle count") 4 groups.length
              let ids := lifecycleIds groups
              reporter.check (label ++ " HTTP requestIds are nonzero")
                (ids.all fun id => id != 0)
              reporter.checkEq (label ++ " HTTP requestIds are distinct")
                ids.length ids.eraseDups.length
              match attempts.toList, groups with
              | [attempt0, attempt1, attempt2],
                [(_, headRecords), (_, get0Records), (_, get1Records), (_, get2Records)] => do
                  checkLifecycleRecords reporter (label ++ " HEAD lifecycle") headRecords
                    (some role) (some .head) (some (some root))
                    (Http.Telemetry.Outcome.response { code := 200 })
                  let expectedParent0 : Option (Option Http.Telemetry.TraceContext) :=
                    some attempt0.trace
                  let expectedParent1 : Option (Option Http.Telemetry.TraceContext) :=
                    some attempt1.trace
                  let expectedParent2 : Option (Option Http.Telemetry.TraceContext) :=
                    some attempt2.trace
                  checkLifecycleRecords reporter (label ++ " GET range 0 lifecycle") get0Records
                    (some role) (some .get) expectedParent0
                    (Http.Telemetry.Outcome.response { code := 206 })
                  checkLifecycleRecords reporter (label ++ " GET range 1 lifecycle") get1Records
                    (some role) (some .get) expectedParent1
                    (Http.Telemetry.Outcome.response { code := 206 })
                  checkLifecycleRecords reporter (label ++ " GET range 2 lifecycle") get2Records
                    (some role) (some .get) expectedParent2
                    (Http.Telemetry.Outcome.response { code := 206 })
                  reporter.check (label ++ " attempt traces are some for GET parents")
                    (attempt0.trace.isSome && attempt1.trace.isSome && attempt2.trace.isSome)
              | _, _ =>
                  reporter.fail (label ++ " three attempts and four HTTP lifecycles")
                    s!"got {attempts.size} attempts and {groups.length} groups"
          | none => reporter.fail (label ++ " root trace") "start trace was missing"

      let unsetHttpLog ← IO.mkRef (#[] : Array TelemetryRecord)
      let unsetConfig : Pooled.Config :=
        { ({} : Pooled.Config) with telemetry := recordingObserver unsetHttpLog }
      let unsetRun? ← runTransferDownload reporter "DLT5 role-unset" executable "good8"
        unsetConfig unsetHttpLog "object.bin" ".part" (defaultMakeRequest (some 8) 4 1)
      match unsetRun? with
      | none => pure ()
      | some obs => do
          let label := "DLT5 role-unset"
          let events := obs.events
          let snapshot := obs.snapshot
          let attempts := attemptEvents events
          checkResultOk reporter label snapshot 8 2 none
          checkDestinationBytes reporter label snapshot "abcdefgh"
          checkTemporaryAbsent reporter label snapshot
          reporter.checkEq (label ++ " request count") 2 snapshot.requests.size
          checkRequestSequence reporter label snapshot.requests
            [("GET", "/bucket/key", "bytes=0-3"), ("GET", "/bucket/key", "bytes=4-7")]
          let root? ← checkStartComplete reporter label events none 2 (some 8)
          reporter.checkEq (label ++ " complete outcome") (some Blob.Telemetry.Outcome.success)
            (completeOutcome? events)
          checkAllTransferRoles reporter label events none
          match root? with
          | some root => do
              checkRangeAttempts reporter label attempts
                (none : Option Http.Telemetry.DestinationRole)
                [(0, 0, 4, .success, 4), (1, 4, 4, .success, 4)]
              checkAttemptTraces reporter label attempts root
              checkPayloadShape reporter label events
                (none : Option Http.Telemetry.DestinationRole) [(0, 4), (1, 4)]
              checkRangeOrdering reporter label events 2
              let groups := lifecycleGroups obs.httpRecords
              reporter.checkEq (label ++ " HTTP lifecycle count") 2 groups.length
              let ids := lifecycleIds groups
              reporter.check (label ++ " HTTP requestIds are nonzero")
                (ids.all fun id => id != 0)
              reporter.checkEq (label ++ " HTTP requestIds are distinct")
                ids.length ids.eraseDups.length
              match attempts.toList, groups with
              | [attempt0, attempt1], [(_, get0Records), (_, get1Records)] => do
                  let expectedParent0 : Option (Option Http.Telemetry.TraceContext) :=
                    some attempt0.trace
                  let expectedParent1 : Option (Option Http.Telemetry.TraceContext) :=
                    some attempt1.trace
                  checkLifecycleRecords reporter (label ++ " GET range 0 lifecycle") get0Records
                    none (some .get) expectedParent0
                    (Http.Telemetry.Outcome.response { code := 206 })
                  checkLifecycleRecords reporter (label ++ " GET range 1 lifecycle") get1Records
                    none (some .get) expectedParent1
                    (Http.Telemetry.Outcome.response { code := 206 })
                  reporter.check (label ++ " attempt traces are some for GET parents")
                    (attempt0.trace.isSome && attempt1.trace.isSome)
              | _, _ =>
                  reporter.fail (label ++ " two attempts and two HTTP lifecycles")
                    s!"got {attempts.size} attempts and {groups.length} groups"
          | none => reporter.fail (label ++ " root trace") "start trace was missing"

/-! ## Entry point -/

def run (args : List String) : IO UInt32 := do
  let executable ←
    match args with
    | [executable] => pure executable
    | _ => throw (IO.userError
      "usage: blob-transfer-leanin-download-telemetry-check <peer-executable>")
  let reporter ← Reporter.new
  checkDlt1 reporter executable
  checkDlt2 reporter executable
  checkDlt3 reporter executable
  checkDlt4 reporter executable
  checkDlt5 reporter executable
  let failures ← reporter.failures.get
  let total ← reporter.total.get
  if failures == 0 then
    IO.println s!"{total} checks passed"
    pure 0
  else do
    IO.println s!"{failures} of {total} checks failed"
    pure 1

end BlobTransferLeaninDownloadTelemetryCheck

def main (args : List String) : IO UInt32 :=
  BlobTransferLeaninDownloadTelemetryCheck.run args
