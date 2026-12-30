/-
  The transfer telemetry seam and pooled parent/role contracts.

  A downstream consumer imports the root `Blob` barrel, `Blob.S3.Object`, and
  `BlobTransportLeanin`, builds `Pooled` values over fresh one-worker executors whose carriers the
  caller starts, and drives `Blob.S3.Object.headObject` and `Blob.S3.Object.getObject` in
  `PooledM` on the unpinned caller. Every pooled scenario starts one fresh scripted loopback peer
  (`peer.c`, bound only to `127.0.0.1`, mode `good11`) and a fresh temporary directory, closes its
  pool with `Pooled.close` while the carriers still run, then stops and joins the carriers, shuts
  down the blocking pool and peer, and removes the temporary directory:

  * TS1: the public `Blob.Telemetry` seam exported by `Blob.lean` is runtime-agnostic, bounded,
    and inert by default; its records round-trip bounded values and render no redaction marker,
    with an affirmative marker-detector control and a positive field-content control; the direct
    import header of `Blob/Telemetry.lean` is exactly `import Http.Telemetry` and `Blob.lean`
    carries the exact line `import Blob.Telemetry`;
  * TS2: default `Pooled.Config` and explicit inert `{ telemetry := {}, destinationRole := none }`
    both read `destinationRole = none` (also after `withParent ... none`), produce identical HEAD
    metadata and GET status/body on `/bucket/key`, and record identical peer request sequences;
  * TS3: `Pooled.withParent` parents every HTTP client lifecycle record on buffered HEAD and
    streaming GET to the exact supplied `TraceContext`, while the base pool stays parentless and
    `withParent ... none` clears the parent; the configured destination role survives every copy;
  * TS4: `Pooled.destinationRole` reads the configured role back from the opaque `Pooled` value
    (default `none`, and unchanged across `withParent`), HTTP lifecycle records carry the
    configured role or `none`, and the role changes no wire request.

  The recording HTTP observer is an in-process `Http.Telemetry.Observer` appending typed records
  into an `IO.Ref` log; the peer's structured `REQUEST`/`CLOSED` records are parsed and bound by
  accept id, ordinal, method, path, and Range header; assertions compare parsed values, not
  tokens in concatenated text. Timeouts are watchdogs only and no assertion depends on elapsed
  time.
-/
import Blob
import Blob.S3.Object
import BlobTransportLeanin
import Http.Telemetry
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Blocking
import LeanIn.Runtime.Clock
import LeanIn.Runtime.Io
import LeanIn.Runtime.Leaf
import LeanIn.Sched.Executor
import LeanIn.Task.Error

open Blob.Transport.Leanin

namespace BlobTransferLeaninSeamCheck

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

/-- Ask the peer to stop after flushing its records, then read every remaining record line up to
end of output. All requests the scenarios made were answered before they returned, so the peer
has already emitted their records before this runs. -/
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

/-- Each request is bound to a nonzero accept id and one-based ordinal, with no duplicate
`(acceptId, ordinal)` binding across the parsed request records. -/
private def requestBindingsValid (requests : Array PeerEvent) : Bool :=
  requests.all (fun request => request.acceptId != 0 && request.ordinal >= 1) &&
    let pairs := requests.toList.map fun request => (request.acceptId, request.ordinal)
    pairs.eraseDups.length == pairs.length

private def requestKeys (requests : Array PeerEvent) :
    List (String × String × String) :=
  requests.toList.map fun request => (request.method, request.path, request.range)

/-! ## Runtime setup and fixtures -/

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

/-- Run one scenario over its own fresh executor and blocking pool: start carriers for every
worker, create the pool on the unpinned test thread, run the body, close the pool while the
carriers still run, then stop and join the carriers and shut down the blocking pool, peer, and
temporary directory. A pool create error or body exception is a case failure; a pool close
failure is reported. Returns the body result when it completed. -/
private def withPoolRun {α : Type} (reporter : Reporter) (label executable mode : String)
    (workers : Nat) (config : Pooled.Config) (body : Peer → Pooled → IO α) :
    IO (Option α) := do
  let dir ← IO.FS.createTempDir
  let peerRef ← IO.mkRef (none : Option Peer)
  let blockPoolRef ← IO.mkRef (none : Option LeanIn.Runtime.BlockingPool)
  let resultRef ← IO.mkRef (none : Option α)
  try
    let peer ← startPeer executable mode
    peerRef.set (some peer)
    let blockPool ← LeanIn.Runtime.BlockingPool.new 1
    blockPoolRef.set (some blockPool)
    let executor ← freshExecutor workers
    let carriers ← LeanIn.Runtime.startCarriersFrom executor 0
      (LeanIn.Sched.Executor.workerCount executor)
    let outcome ←
      try
        match ← Pooled.create executor config liveControls with
        | .error error =>
            reporter.fail (label ++ " pool create") (reprStr error)
            pure (none : Option IO.Error)
        | .ok pooled =>
            try
              let value ← body peer pooled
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

/-- Pull every data piece of a streaming GET until `none`, close the stream, and return the
concatenated bytes. A stream error is reported as a case failure and returns the bytes received
so far. -/
private def drainStream (reporter : Reporter) (label : String) (pooled : Pooled)
    (stream : Blob.Stream PooledM) : IO ByteArray := do
  let mut body := ByteArray.empty
  let mut go := true
  while go do
    match ← runPooled pooled stream.next with
    | .error error =>
        reporter.fail (label ++ " stream next") (reprStr error)
        go := false
    | .ok none => go := false
    | .ok (some (.data bytes)) => body := body ++ bytes
    | .ok (some (.trailers _)) => pure ()
  runPooled pooled stream.close
  pure body

/-! ## The recording HTTP observer fake -/

/-- One record appended by the in-process recording observer. Lifecycle records carry
`requestId`, `parent`, and `destinationRole`; `prepareHop`/`prepareAttempt` records also carry
returned headers. -/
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

/-- Partition the observer log into lifecycles by distinct `requestId`, preserving first-seen
order and the callback order within each lifecycle. -/
private def lifecycleGroups (records : Array TelemetryRecord) :
    List (Nat × List TelemetryRecord) :=
  records.toList.foldl (fun groups record => insertTelemetryRecord record groups) []

/-- Assert one lifecycle's callback shape: exactly the five lifecycle callbacks in order, one
nonzero `requestId` shared by every record, the expected role on every record, the expected
method on `onClientStart` and `onClientComplete`, no headers from the two preparation hooks, and
a `200` response outcome. When `expectedParent` is `some parent`, every record must carry that
exact parent; `none` skips the parent assertion. -/
private def checkLifecycleRecords (reporter : Reporter) (label : String)
    (records : List TelemetryRecord)
    (expectedRole : Option Http.Telemetry.DestinationRole)
    (expectedMethod : Option Http.Method)
    (expectedParent : Option (Option Http.Telemetry.TraceContext)) : IO Unit := do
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
      reporter.checkEq (label ++ " onClientComplete outcome")
        (some (.response ({ code := 200 } : Http.Status))) complete.outcome
      reporter.checkEq (label ++ " onClientComplete method") expectedMethod complete.method
  | _ => reporter.fail (label ++ " one onClientComplete") s!"got {completes.length} records"

private def configuredRole (pooled : Pooled) : Option Http.Telemetry.DestinationRole :=
  Pooled.destinationRole pooled

/-! ## TS1 -/

private def containsSubstr (haystack needle : String) : Bool :=
  needle.isEmpty || (haystack.splitOn needle).length > 1

private def importLines (content : String) : List String :=
  (content.splitOn "\n").filterMap fun line =>
    let text := line.trimAscii.toString
    if text.startsWith "import " then some text else none

private def checkTs1 (reporter : Reporter) (telemetryPath blobPath : String) : IO Unit := do
  let log ← IO.mkRef (0 : Nat)
  let inert : Blob.Telemetry.Observer := Blob.Telemetry.Observer.inert
  reporter.checkEq "TS1 Observer.isInert Observer.inert is true" true
    (Blob.Telemetry.Observer.isInert inert)
  let emptyObserver : Blob.Telemetry.Observer := {}
  reporter.checkEq "TS1 Observer.isInert empty observer is true" true
    (Blob.Telemetry.Observer.isInert emptyObserver)
  reporter.check "TS1 Observer.inert all five callback fields are none"
    (inert.onTransferStart.isNone && inert.onAttempt.isNone && inert.onRetry.isNone &&
      inert.onPayload.isNone && inert.onTransferComplete.isNone)
  let single : Blob.Telemetry.Observer :=
    { Blob.Telemetry.Observer.inert with onAttempt := some (fun _ => log.modify (· + 1)) }
  reporter.checkEq "TS1 single-callback observer isInert is false" false
    (Blob.Telemetry.Observer.isInert single)
  reporter.check "TS1 single-callback observer supplies only onAttempt"
    (single.onAttempt.isSome && single.onTransferStart.isNone && single.onRetry.isNone &&
      single.onPayload.isNone && single.onTransferComplete.isNone)

  let trace? := Http.Telemetry.TraceContext.ofParts?
    "0123456789abcdef0123456789abcdef" "0123456789abcdef"
  reporter.check "TS1 fixture trace context is some" trace?.isSome
  let role? := Http.Telemetry.DestinationRole.of? "storage.read"
  reporter.check "TS1 fixture destination role is some" role?.isSome

  match trace?, role? with
  | some trace, some role => do
      let bytes : Http.Telemetry.PayloadBytes := { requestBytes := 3, responseBytes := 5 }
      let start : Blob.Telemetry.TransferStart :=
        { direction := .download
          totalBytes := some 100
          rangeCount := some 4
          partCount := some 2
          trace := some trace
          destinationRole := some role }
      let attemptSample : Blob.Telemetry.AttemptObservation :=
        { kind := .range 1
          attempt := 2
          offset := 4
          length := 8
          outcome := .success
          bytes := bytes
          trace := some trace
          destinationRole := some role }
      let retrySample : Blob.Telemetry.RetryObservation :=
        { kind := .part 2
          attempt := 1
          nextAttempt := 2
          outcome := .failure .service
          trace := some trace
          destinationRole := some role }
      let payloadSample : Blob.Telemetry.PayloadObservation :=
        { kind := .range 0
          attempt := 1
          direction := .response
          bytes := 8
          trace := some trace
          destinationRole := some role }
      let completeSample : Blob.Telemetry.TransferComplete :=
        { direction := .upload
          outcome := .failure .transport
          bytes := bytes
          rangeCount := 3
          partCount := 2
          retries := 1
          trace := some trace
          destinationRole := some role }

      reporter.checkEq "TS1 TransferStart.direction" Blob.Telemetry.Direction.download
        start.direction
      reporter.checkEq "TS1 TransferStart.totalBytes" (some 100) start.totalBytes
      reporter.checkEq "TS1 TransferStart.rangeCount" (some 4) start.rangeCount
      reporter.checkEq "TS1 TransferStart.partCount" (some 2) start.partCount
      reporter.checkEq "TS1 TransferStart.trace" (some trace) start.trace
      reporter.checkEq "TS1 TransferStart.destinationRole" (some role) start.destinationRole

      reporter.checkEq "TS1 AttemptObservation.kind" (Blob.Telemetry.AttemptKind.range 1)
        attemptSample.kind
      reporter.checkEq "TS1 AttemptObservation.attempt" 2 attemptSample.attempt
      reporter.checkEq "TS1 AttemptObservation.offset" 4 attemptSample.offset
      reporter.checkEq "TS1 AttemptObservation.length" 8 attemptSample.length
      reporter.checkEq "TS1 AttemptObservation.outcome" Blob.Telemetry.Outcome.success
        attemptSample.outcome
      reporter.checkEq "TS1 AttemptObservation.bytes" bytes attemptSample.bytes
      reporter.checkEq "TS1 AttemptObservation.trace" (some trace) attemptSample.trace
      reporter.checkEq "TS1 AttemptObservation.destinationRole" (some role)
        attemptSample.destinationRole

      reporter.checkEq "TS1 RetryObservation.kind" (Blob.Telemetry.AttemptKind.part 2)
        retrySample.kind
      reporter.checkEq "TS1 RetryObservation.attempt" 1 retrySample.attempt
      reporter.checkEq "TS1 RetryObservation.nextAttempt" 2 retrySample.nextAttempt
      reporter.checkEq "TS1 RetryObservation.outcome"
        (Blob.Telemetry.Outcome.failure .service) retrySample.outcome
      reporter.checkEq "TS1 RetryObservation.trace" (some trace) retrySample.trace
      reporter.checkEq "TS1 RetryObservation.destinationRole" (some role)
        retrySample.destinationRole

      reporter.checkEq "TS1 PayloadObservation.kind" (Blob.Telemetry.AttemptKind.range 0)
        payloadSample.kind
      reporter.checkEq "TS1 PayloadObservation.attempt" 1 payloadSample.attempt
      reporter.checkEq "TS1 PayloadObservation.direction" Http.Telemetry.PayloadDirection.response
        payloadSample.direction
      reporter.checkEq "TS1 PayloadObservation.bytes" 8 payloadSample.bytes
      reporter.checkEq "TS1 PayloadObservation.trace" (some trace) payloadSample.trace
      reporter.checkEq "TS1 PayloadObservation.destinationRole" (some role)
        payloadSample.destinationRole

      reporter.checkEq "TS1 TransferComplete.direction" Blob.Telemetry.Direction.upload
        completeSample.direction
      reporter.checkEq "TS1 TransferComplete.outcome"
        (Blob.Telemetry.Outcome.failure .transport) completeSample.outcome
      reporter.checkEq "TS1 TransferComplete.bytes" bytes completeSample.bytes
      reporter.checkEq "TS1 TransferComplete.rangeCount" 3 completeSample.rangeCount
      reporter.checkEq "TS1 TransferComplete.partCount" 2 completeSample.partCount
      reporter.checkEq "TS1 TransferComplete.retries" 1 completeSample.retries
      reporter.checkEq "TS1 TransferComplete.trace" (some trace) completeSample.trace
      reporter.checkEq "TS1 TransferComplete.destinationRole" (some role)
        completeSample.destinationRole

      let startDefault : Blob.Telemetry.TransferStart := { direction := .upload }
      reporter.checkEq "TS1 TransferStart default totalBytes is none" (none : Option Nat)
        startDefault.totalBytes
      reporter.checkEq "TS1 TransferStart default rangeCount is none" (none : Option Nat)
        startDefault.rangeCount
      reporter.checkEq "TS1 TransferStart default partCount is none" (none : Option Nat)
        startDefault.partCount
      reporter.checkEq "TS1 TransferStart default trace is none"
        (none : Option Http.Telemetry.TraceContext) startDefault.trace
      reporter.checkEq "TS1 TransferStart default destinationRole is none"
        (none : Option Http.Telemetry.DestinationRole) startDefault.destinationRole

      let attemptDefault : Blob.Telemetry.AttemptObservation :=
        { kind := .whole, attempt := 1, offset := 0, length := 0, outcome := .success }
      reporter.checkEq "TS1 AttemptObservation default bytes is zero"
        ({} : Http.Telemetry.PayloadBytes) attemptDefault.bytes
      reporter.checkEq "TS1 AttemptObservation default trace is none"
        (none : Option Http.Telemetry.TraceContext) attemptDefault.trace
      reporter.checkEq "TS1 AttemptObservation default destinationRole is none"
        (none : Option Http.Telemetry.DestinationRole) attemptDefault.destinationRole

      let retryDefault : Blob.Telemetry.RetryObservation :=
        { kind := .part 1, attempt := 1, nextAttempt := 2, outcome := .failure .io }
      reporter.checkEq "TS1 RetryObservation default trace is none"
        (none : Option Http.Telemetry.TraceContext) retryDefault.trace
      reporter.checkEq "TS1 RetryObservation default destinationRole is none"
        (none : Option Http.Telemetry.DestinationRole) retryDefault.destinationRole

      let payloadDefault : Blob.Telemetry.PayloadObservation :=
        { kind := .whole, attempt := 1, direction := .request, bytes := 1 }
      reporter.checkEq "TS1 PayloadObservation default trace is none"
        (none : Option Http.Telemetry.TraceContext) payloadDefault.trace
      reporter.checkEq "TS1 PayloadObservation default destinationRole is none"
        (none : Option Http.Telemetry.DestinationRole) payloadDefault.destinationRole

      let completeDefault : Blob.Telemetry.TransferComplete :=
        { direction := .download, outcome := .success }
      reporter.checkEq "TS1 TransferComplete default bytes is zero"
        ({} : Http.Telemetry.PayloadBytes) completeDefault.bytes
      reporter.checkEq "TS1 TransferComplete default rangeCount is zero" 0
        completeDefault.rangeCount
      reporter.checkEq "TS1 TransferComplete default partCount is zero" 0
        completeDefault.partCount
      reporter.checkEq "TS1 TransferComplete default retries is zero" 0
        completeDefault.retries
      reporter.checkEq "TS1 TransferComplete default trace is none"
        (none : Option Http.Telemetry.TraceContext) completeDefault.trace
      reporter.checkEq "TS1 TransferComplete default destinationRole is none"
        (none : Option Http.Telemetry.DestinationRole) completeDefault.destinationRole

      let failureKinds : List Blob.Telemetry.FailureKind :=
        [.options, .plan, .uploadPlan, .io, .transport, .service, .object, .cancelled, .other]
      reporter.checkEq "TS1 nine FailureKind constructors" 9 failureKinds.length
      reporter.checkEq "TS1 nine FailureKind constructors are distinct" 9
        failureKinds.eraseDups.length
      let serviceOutcome : Blob.Telemetry.Outcome := .failure .service
      let serviceNullary : Bool :=
        match serviceOutcome with
        | .failure .service => true
        | _ => false
      reporter.check "TS1 Outcome.failure .service matches the nullary .service constructor"
        serviceNullary
      reporter.check "TS1 Outcome.failure .transport is distinct from Outcome.success"
        ((Blob.Telemetry.Outcome.failure .transport) != Blob.Telemetry.Outcome.success)
      reporter.check "TS1 Outcome.failure .service is distinct from Outcome.success"
        (serviceOutcome != Blob.Telemetry.Outcome.success)
      let attemptKinds : List Blob.Telemetry.AttemptKind := [.whole, .range 0, .part 2]
      reporter.checkEq "TS1 AttemptKind whole, range 0, part 2 are distinct" 3
        attemptKinds.eraseDups.length

      let telemetrySource ← IO.FS.readFile telemetryPath
      let blobSource ← IO.FS.readFile blobPath
      reporter.checkEq "TS1 Blob/Telemetry.lean import lines are exactly [import Http.Telemetry]"
        ["import Http.Telemetry"] (importLines telemetrySource)
      reporter.check "TS1 Blob.lean contains the exact line import Blob.Telemetry"
        ((blobSource.splitOn "\n").any fun line => line == "import Blob.Telemetry")

      let markers : List String :=
        ["http://", "https://", "AKIDEXAMPLE", "contract-secret-value", "X-Amz-",
         "/bucket/key", "hello world"]
      let control :=
        "http:// https:// AKIDEXAMPLE contract-secret-value X-Amz- /bucket/key hello world"
      for marker in markers do
        reporter.check s!"TS1 affirmative marker control finds {reprStr marker}"
          (containsSubstr control marker)

      let directionSamples : List (String × Blob.Telemetry.Direction) :=
        [("Direction.download", .download), ("Direction.upload", .upload)]
      let sampleEntries : List (String × String) :=
        [("TransferStart", reprStr start),
         ("AttemptObservation", reprStr attemptSample),
         ("RetryObservation", reprStr retrySample),
         ("PayloadObservation", reprStr payloadSample),
         ("TransferComplete", reprStr completeSample)] ++
        (failureKinds.map fun kind => (s!"FailureKind {reprStr kind}", reprStr kind)) ++
        [("Outcome.success", reprStr Blob.Telemetry.Outcome.success),
         ("Outcome.failure .service", reprStr serviceOutcome),
         ("Outcome.failure .transport", reprStr (Blob.Telemetry.Outcome.failure .transport))] ++
        (attemptKinds.map fun kind => (s!"AttemptKind {reprStr kind}", reprStr kind)) ++
        (directionSamples.map fun (name, value) => (name, reprStr value))
      for (name, text) in sampleEntries do
        reporter.check s!"TS1 no redaction marker in {name}"
          (markers.all fun marker => !containsSubstr text marker)

      let sampleReprs := sampleEntries.map fun entry => entry.2
      reporter.check "TS1 positive control: destination role text appears in a populated repr"
        (sampleReprs.any fun text => containsSubstr text "storage.read")
      reporter.check "TS1 positive control: traceId appears in a populated repr"
        (sampleReprs.any fun text => containsSubstr text trace.traceId)
      reporter.check "TS1 positive control: spanId appears in a populated repr"
        (sampleReprs.any fun text => containsSubstr text trace.spanId)
  | _, _ => pure ()

/-! ## TS2 -/

private structure InertRunObservation where
  metadata : Option Blob.S3.Object.Metadata := none
  status : Option Http.Status := none
  body : ByteArray := ByteArray.empty
  requests : Array PeerEvent := #[]

private def runInertPool (reporter : Reporter) (label executable : String)
    (config : Pooled.Config) : IO (Option InertRunObservation) :=
  withPoolRun reporter label executable "good11" 1 config fun peer pooled => do
    reporter.checkEq (label ++ " destinationRole default is none")
      (none : Option Http.Telemetry.DestinationRole) (configuredRole pooled)
    reporter.checkEq (label ++ " withParent none destinationRole is none")
      (none : Option Http.Telemetry.DestinationRole)
      (configuredRole (Pooled.withParent pooled none))
    let client := clientFor peer.port
    let metadata ←
      match ← runPooled pooled (Blob.S3.Object.headObject client objectFor) with
      | .ok metadata => do
          reporter.checkEq (label ++ " HEAD contentLength") (some 11) metadata.contentLength
          reporter.checkEq (label ++ " HEAD etag") (some "\"etag-a\"") metadata.etag
          pure (some metadata)
      | .error failure => do
          reporter.fail (label ++ " HEAD is ok") (reprStr failure)
          pure none
    let getObs ←
      match ← runPooled pooled (Blob.S3.Object.getObject client objectFor) with
      | .ok result => do
          reporter.checkEq (label ++ " GET status") 200 result.status.code
          let body ← drainStream reporter label pooled result.stream
          if body == "hello world".toUTF8 then
            reporter.pass (label ++ " GET body bytes equal hello world")
          else
            reporter.fail (label ++ " GET body bytes equal hello world") (textOf body)
          pure (some (result.status, body))
      | .error failure => do
          reporter.fail (label ++ " GET is ok") (reprStr failure)
          pure none
    let lines ← stopPeerAndCollect peer
    match parseEvents lines with
    | .error detail =>
        reporter.fail (label ++ " peer records") detail
        pure { metadata, requests := #[], status := none, body := ByteArray.empty }
    | .ok events => do
        let requests := requestEvents events
        reporter.checkEq (label ++ " request count") 2 requests.size
        reporter.checkEq (label ++ " request (method,path,range) sequence")
          [("HEAD", "/bucket/key", "-"), ("GET", "/bucket/key", "-")]
          (requestKeys requests)
        reporter.check (label ++ " request accept/ordinal bindings are valid distinct")
          (requestBindingsValid requests)
        let status? := match getObs with | some (status, _) => some status | none => none
        let body := match getObs with | some (_, body) => body | none => ByteArray.empty
        pure { metadata, status := status?, body, requests }

private def checkTs2 (reporter : Reporter) (executable : String) : IO Unit := do
  let obsA? ← runInertPool reporter "TS2 run A" executable ({} : Pooled.Config)
  let obsB? ← runInertPool reporter "TS2 run B" executable
    { telemetry := ({} : Http.Telemetry.Observer), destinationRole := none }
  match obsA?, obsB? with
  | some obsA, some obsB => do
      reporter.checkEq "TS2 run B HEAD metadata equals run A metadata"
        obsA.metadata obsB.metadata
      reporter.checkEq "TS2 run B GET status equals run A status"
        obsA.status obsB.status
      reporter.check "TS2 run B GET body bytes equal run A body bytes"
        (obsA.body == obsB.body)
      reporter.checkEq "TS2 peer request sequences equal between run A and run B"
        (requestKeys obsA.requests) (requestKeys obsB.requests)
  | _, _ => pure ()

/-! ## TS3 -/

private def checkTs3 (reporter : Reporter) (executable : String) : IO Unit := do
  let role? := Http.Telemetry.DestinationRole.of? "storage.read"
  reporter.check "TS3 fixture role is some storage.read" role?.isSome
  let trace? := Http.Telemetry.TraceContext.ofParts?
    "0123456789abcdef0123456789abcdef" "0123456789abcdef"
  reporter.check "TS3 fixture trace context is some" trace?.isSome
  match role?, trace? with
  | some role, some trace => do
      let log ← IO.mkRef (#[] : Array TelemetryRecord)
      let config : Pooled.Config :=
        { telemetry := recordingObserver log, destinationRole := some role }
      let _ ← withPoolRun reporter "TS3" executable "good11" 1 config fun peer pooled => do
        let base := pooled
        let parented := Pooled.withParent base (some trace)
        let cleared := Pooled.withParent parented none
        reporter.checkEq "TS3 destinationRole base is some role" (some role)
          (configuredRole base)
        reporter.checkEq "TS3 destinationRole parented is some role" (some role)
          (configuredRole parented)
        reporter.checkEq "TS3 destinationRole cleared is some role" (some role)
          (configuredRole cleared)
        let client := clientFor peer.port
        match ← runPooled parented (Blob.S3.Object.headObject client objectFor) with
        | .ok metadata => do
            reporter.checkEq "TS3 parented HEAD contentLength" (some 11)
              metadata.contentLength
            reporter.checkEq "TS3 parented HEAD etag" (some "\"etag-a\"") metadata.etag
        | .error failure => reporter.fail "TS3 parented HEAD is ok" (reprStr failure)
        match ← runPooled parented (Blob.S3.Object.getObject client objectFor) with
        | .ok result => do
            reporter.checkEq "TS3 parented GET status" 200 result.status.code
            let body ← drainStream reporter "TS3 parented GET" parented result.stream
            reporter.checkEq "TS3 parented GET body is hello world" "hello world" (textOf body)
        | .error failure => reporter.fail "TS3 parented GET is ok" (reprStr failure)
        match ← runPooled base (Blob.S3.Object.headObject client objectFor) with
        | .ok metadata =>
            reporter.checkEq "TS3 base HEAD contentLength" (some 11) metadata.contentLength
        | .error failure => reporter.fail "TS3 base HEAD is ok" (reprStr failure)
        match ← runPooled cleared (Blob.S3.Object.headObject client objectFor) with
        | .ok metadata =>
            reporter.checkEq "TS3 cleared HEAD contentLength" (some 11) metadata.contentLength
        | .error failure => reporter.fail "TS3 cleared HEAD is ok" (reprStr failure)

        let records ← log.get
        let lines ← stopPeerAndCollect peer
        match parseEvents lines with
        | .error detail => reporter.fail "TS3 peer records" detail
        | .ok events => do
            let requests := requestEvents events
            reporter.checkEq "TS3 peer request count is 4" 4 requests.size
            reporter.checkEq "TS3 peer request (method,path,range) sequence"
              [("HEAD", "/bucket/key", "-"), ("GET", "/bucket/key", "-"),
               ("HEAD", "/bucket/key", "-"), ("HEAD", "/bucket/key", "-")]
              (requestKeys requests)
            reporter.check "TS3 peer request accept/ordinal bindings are valid distinct"
              (requestBindingsValid requests)

        let groups := lifecycleGroups records
        reporter.checkEq "TS3 observer lifecycle group count is 4" 4 groups.length
        match groups with
        | [(_, l1), (_, l2), (_, l3), (_, l4)] => do
            checkLifecycleRecords reporter "TS3 lifecycle 1 parented HEAD" l1
              (some role) (some .head) (some (some trace))
            checkLifecycleRecords reporter "TS3 lifecycle 2 parented GET" l2
              (some role) (some .get) (some (some trace))
            checkLifecycleRecords reporter "TS3 lifecycle 3 base HEAD" l3
              (some role) (some .head) (some none)
            checkLifecycleRecords reporter "TS3 lifecycle 4 cleared HEAD" l4
              (some role) (some .head) (some none)
        | _ =>
            reporter.fail "TS3 four lifecycles by distinct nonzero requestId"
              s!"got {groups.length} lifecycle groups"
  | _, _ => pure ()

/-! ## TS4 -/

private structure RoleRunObservation where
  records : Array TelemetryRecord := #[]
  requests : Array PeerEvent := #[]
  metadata : Option Blob.S3.Object.Metadata := none

private def runRolePool (reporter : Reporter) (label executable : String)
    (config : Pooled.Config) (log : IO.Ref (Array TelemetryRecord))
    (expectedRole : Option Http.Telemetry.DestinationRole)
    (trace : Http.Telemetry.TraceContext) : IO (Option RoleRunObservation) :=
  withPoolRun reporter label executable "good11" 1 config fun peer pooled => do
    reporter.checkEq (label ++ " destinationRole readback") expectedRole
      (configuredRole pooled)
    reporter.checkEq (label ++ " withParent copy destinationRole readback") expectedRole
      (configuredRole (Pooled.withParent pooled (some trace)))
    let client := clientFor peer.port
    let metadata ←
      match ← runPooled pooled (Blob.S3.Object.headObject client objectFor) with
      | .ok metadata => do
          reporter.checkEq (label ++ " HEAD contentLength") (some 11) metadata.contentLength
          pure (some metadata)
      | .error failure => do
          reporter.fail (label ++ " HEAD is ok") (reprStr failure)
          pure none
    let records ← log.get
    let lines ← stopPeerAndCollect peer
    match parseEvents lines with
    | .error detail =>
        reporter.fail (label ++ " peer records") detail
        pure { records, requests := #[], metadata }
    | .ok events =>
        pure { records, requests := requestEvents events, metadata }

private def checkTs4 (reporter : Reporter) (executable : String) : IO Unit := do
  let roleA? := Http.Telemetry.DestinationRole.of? "storage.write"
  reporter.check "TS4 fixture roleA is some storage.write" roleA?.isSome
  let trace? := Http.Telemetry.TraceContext.ofParts?
    "0123456789abcdef0123456789abcdef" "0123456789abcdef"
  reporter.check "TS4 fixture trace context is some" trace?.isSome
  match roleA?, trace? with
  | some roleA, some trace => do
      let logA ← IO.mkRef (#[] : Array TelemetryRecord)
      let logB ← IO.mkRef (#[] : Array TelemetryRecord)
      let configA : Pooled.Config :=
        { telemetry := recordingObserver logA, destinationRole := some roleA }
      let configB : Pooled.Config :=
        { ({} : Pooled.Config) with telemetry := recordingObserver logB }
      let obsA? ← runRolePool reporter "TS4 pool A" executable configA logA
        (some roleA) trace
      let obsB? ← runRolePool reporter "TS4 pool B" executable configB logB
        none trace
      match obsA?, obsB? with
      | some obsA, some obsB => do
          let groupsA := lifecycleGroups obsA.records
          reporter.checkEq "TS4 pool A lifecycle group count is 1" 1 groupsA.length
          match groupsA with
          | [(_, lA)] =>
              checkLifecycleRecords reporter "TS4 pool A lifecycle" lA
                (some roleA) (some .head) none
          | _ =>
              reporter.fail "TS4 pool A one lifecycle by nonzero requestId"
                s!"got {groupsA.length} lifecycle groups"
          let groupsB := lifecycleGroups obsB.records
          reporter.checkEq "TS4 pool B lifecycle group count is 1" 1 groupsB.length
          match groupsB with
          | [(_, lB)] =>
              checkLifecycleRecords reporter "TS4 pool B lifecycle" lB
                none (some .head) none
          | _ =>
              reporter.fail "TS4 pool B one lifecycle by nonzero requestId"
                s!"got {groupsB.length} lifecycle groups"
          reporter.checkEq "TS4 pool A peer request count is 1" 1 obsA.requests.size
          reporter.checkEq "TS4 pool B peer request count is 1" 1 obsB.requests.size
          reporter.checkEq "TS4 pool A peer request (method,path,range) sequence"
            [("HEAD", "/bucket/key", "-")] (requestKeys obsA.requests)
          reporter.checkEq "TS4 pool B peer request (method,path,range) sequence"
            [("HEAD", "/bucket/key", "-")] (requestKeys obsB.requests)
          reporter.checkEq "TS4 peer request sequences equal between pool A and pool B"
            (requestKeys obsA.requests) (requestKeys obsB.requests)
          reporter.check "TS4 peer request accept/ordinal bindings are valid distinct"
            (requestBindingsValid obsA.requests && requestBindingsValid obsB.requests)
      | _, _ => pure ()
  | _, _ => pure ()

/-! ## Entry point -/

def run (args : List String) : IO UInt32 := do
  let (executable, telemetryPath, blobPath) ←
    match args with
    | [executable, telemetryPath, blobPath] => pure (executable, telemetryPath, blobPath)
    | _ => throw (IO.userError
      "usage: blob-transfer-leanin-seam-check <peer-executable> <Blob/Telemetry.lean> <Blob.lean>")
  let reporter ← Reporter.new
  checkTs1 reporter telemetryPath blobPath
  checkTs2 reporter executable
  checkTs3 reporter executable
  checkTs4 reporter executable
  let failures ← reporter.failures.get
  let total ← reporter.total.get
  if failures == 0 then
    IO.println s!"{total} checks passed"
    pure 0
  else do
    IO.println s!"{failures} of {total} checks failed"
    pure 1

end BlobTransferLeaninSeamCheck

def main (args : List String) : IO UInt32 :=
  BlobTransferLeaninSeamCheck.run args
