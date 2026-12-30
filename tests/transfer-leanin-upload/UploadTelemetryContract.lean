/-
  The LeanIn upload telemetry contracts (ULT1–ULT6).

  A downstream consumer imports `Blob`, `Blob.Transfer`, `Blob.S3.Multipart`,
  `BlobTransferLeanin.Upload`, `BlobTransportLeanin`, and `Http.Telemetry`, builds a signed
  client with a fixed SigV4 clock and fixed credentials, opens a `Pooled` with `Pooled.create`
  over a fresh started-carrier executor, and drives `Blob.Transfer.Leanin.uploadFile` from the
  unpinned caller against a fresh scripted loopback S3-like peer (`peer.c`, bound only to
  `127.0.0.1`) and a fresh source file in a temporary directory. Every run closes its pool with
  `Pooled.close` while carriers still run, then stops and joins the carriers, drains the peer
  with `REPORT`/`END`, shuts down the blocking pool, and removes its temporary directories:

  * ULT1: omitting the observer, passing `({} : Blob.Telemetry.Observer)`, or passing
    `Observer.inert` leaves results, captured peer request bodies, parsed wire requests, and HTTP
    lifecycle records (with `parent = none` and `destinationRole = none`) unchanged; a detector
    observer proves the same route invokes all supplied callbacks;
  * ULT2: a single streaming `PUT` reports one `.whole` attempt with request payload increments
    summing to the file length, bracketed by one start and one complete record;
  * ULT3: a concurrent multipart upload over `up2` reports one `.part n` attempt per try, one
    retry between the failed and retried part 2 attempts, per-attempt payload request sums, and
    a complete record with the summed bytes, part count, and retry count;
  * ULT4: an exhausted part failure over `up3` reports every attempt with its span and bytes,
    one retry only between attempt 1 and attempt 2, a bounded `.failure .service` complete
    record, and the exact typed part-scoped failure while abort cleanup is untelemetried;
  * ULT5: every emitted upload transfer record repr contains none of the marker URL, credential,
    source path, upload id, provider error text, or header strings, while the same detector
    finds every marker in a synthetic control and the markers reach the wire/source fixtures;
  * ULT6: single `PUT` HTTP lifecycles carry the `.whole` attempt trace; multipart create,
    complete, and abort lifecycles carry the transfer root trace while each part `PUT` carries
    its attempt trace with a bijection over attempt traces; the configured destination role
    reaches both seams and an unset role stays none.

  The recording transfer observer appends typed events into a `Std.Mutex`-guarded `IO.Ref` array;
  the recording HTTP observer appends typed lifecycle records into a `Std.Mutex`-guarded array;
  the peer's structured records (`REQUEST`, `BODY`, `ETAG`, `MAX_CONCURRENT`, `UPLOAD_ID`,
  `ERROR`, `ABORT`, `END`) are parsed and bound to scenario values. Assertions compare parsed
  values and typed fields, not tokens in concatenated text. Timeouts are watchdogs only and no
  assertion depends on elapsed time.
-/
import Blob
import Blob.Transfer
import Blob.S3
import Blob.S3.Multipart
import Blob.Xml
import Blob.Telemetry
import BlobTransportLeanin
import BlobTransferLeanin
import BlobTransferLeanin.Upload
import Http.Telemetry
import LeanIn.FS.File
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Blocking
import LeanIn.Runtime.Clock
import LeanIn.Runtime.Io
import LeanIn.Runtime.Leaf
import LeanIn.Sched.Executor
import LeanIn.Task.Error
import Std.Sync.Mutex

open Blob
open Blob.Transport.Leanin
open Blob.Transfer.Leanin

namespace BlobTransferLeaninUploadTelemetryCheck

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

/-! ## Fixture bytes and value checks -/

private def fixtureBytes (length : Nat) : ByteArray :=
  ByteArray.mk (Array.ofFn (n := length) fun index : Fin length =>
    UInt8.ofNat ((index.val * 31 + (index.val / 251) * 17 + 7) % 256))

private def checkBytesEq (reporter : Reporter) (label : String)
    (expected actual : ByteArray) : IO Unit :=
  if expected == actual then
    reporter.pass label
  else do
    let mut detail := s!"expected {expected.size} bytes, got {actual.size} bytes"
    let limit := min expected.size actual.size
    let mut index := 0
    let mut found := false
    while index < limit && !found do
      if expected.get! index != actual.get! index then
        detail := s!"first difference at byte {index}: expected {expected.get! index}, got {actual.get! index}"
        found := true
      index := index + 1
    reporter.fail label detail

private def containsSubstr (haystack needle : String) : Bool :=
  needle.isEmpty || (haystack.splitOn needle).length > 1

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

private def stopPeer (peer : Peer) : IO Unit := do
  try peer.child.kill catch _ => pure ()
  try let _ ← peer.child.wait catch _ => pure ()

private def startPeer (executable script artifactDir : String) : IO Peer := do
  let child : IO.Process.Child { stdin := .piped, stdout := .piped, stderr := .inherit } ←
    IO.Process.spawn {
      cmd := executable
      args := #[script, artifactDir]
      stdin := .piped
      stdout := .piped
      stderr := .inherit }
  let line ← readLineFrom child.stdout 256 5000
  let text := (line.getD "").trimAscii.toString
  let port? : Option Nat :=
    if text.startsWith "PORT " then (text.drop 5).toString.toNat? else none
  match port? with
  | some port => pure { port, child }
  | none => do
      try child.kill catch _ => pure ()
      throw (IO.userError s!"the peer printed {reprStr text} instead of a port line")

private def withPeer (reporter : Reporter) (label executable script artifactDir : String)
    (body : Peer → IO Unit) : IO Unit := do
  match ← (try
      pure (some (← startPeer executable script artifactDir))
    catch error => do
      reporter.fail s!"{label}: starts" (toString error)
      pure none) with
  | none => pure ()
  | some peer =>
      try
        body peer
      catch error => reporter.fail label (toString error)
      finally
        stopPeer peer

private def finishPeer (reporter : Reporter) (label : String) (peer : Peer) :
    IO (Array String) := do
  try
    peer.child.stdin.putStr "REPORT\n"
    peer.child.stdin.flush
  catch error =>
    reporter.fail s!"{label}: report request" (toString error)
  let mut lines : Array String := #[]
  let mut done := false
  let mut count := 0
  while !done && count < 10000 do
    match ← readLineFrom peer.child.stdout 4096 5000 with
    | none => do
        reporter.fail s!"{label}: watchdog" "the peer emitted no END record within 5000 ms"
        done := true
    | some line =>
        let trimmed := line.trimAscii.toString
        if !trimmed.isEmpty then
          lines := lines.push trimmed
        if trimmed.startsWith "END " then
          done := true
    count := count + 1
  pure lines

/-! ## Structured peer records -/

inductive PeerEvent where
  | request (id : Nat) (method path query sha256 contentLength : String)
  | body (id : Nat) (path : String)
  | etag (id : Nat) (partNumber : Nat) (etag : String)
  | maxConcurrent (n : Nat)
  | uploadId (id : Nat) (uploadId : String)
  | errorDocument (id : Nat) (code message : String)
  | abort (uploadId : String)
  | endRecord (count : Nat)
deriving Repr

private def parsePeerLine (line : String) : Except String PeerEvent :=
  match line.splitOn " " with
  | "REQUEST" :: idText :: method :: path :: query :: sha :: length :: [] =>
      match idText.toNat? with
      | some id => .ok (.request id method path query sha length)
      | none => .error s!"unparsed REQUEST id {repr idText}"
  | "REQUEST" :: _ => .error s!"malformed REQUEST record {repr line}"
  | "BODY" :: idText :: rest =>
      if rest.isEmpty then
        .error s!"malformed BODY record {repr line}"
      else
        match idText.toNat? with
        | some id => .ok (.body id (String.intercalate " " rest))
        | none => .error s!"unparsed BODY id {repr idText}"
  | "ETAG" :: idText :: partText :: etag :: [] =>
      match idText.toNat?, partText.toNat? with
      | some id, some part => .ok (.etag id part etag)
      | _, _ => .error s!"unparsed ETAG record {repr line}"
  | "MAX_CONCURRENT" :: nText :: [] =>
      match nText.toNat? with
      | some n => .ok (.maxConcurrent n)
      | none => .error s!"unparsed MAX_CONCURRENT record {repr line}"
  | "UPLOAD_ID" :: idText :: uploadText :: [] =>
      match idText.toNat? with
      | some id => .ok (.uploadId id uploadText)
      | none => .error s!"unparsed UPLOAD_ID record {repr line}"
  | "ERROR" :: idText :: code :: rest =>
      match idText.toNat? with
      | some id => .ok (.errorDocument id code (String.intercalate " " rest))
      | none => .error s!"unparsed ERROR record {repr line}"
  | "ABORT" :: uploadText :: [] => .ok (.abort uploadText)
  | "END" :: countText :: [] =>
      match countText.toNat? with
      | some count => .ok (.endRecord count)
      | none => .error s!"unparsed END record {repr line}"
  | _ => .error s!"unparsed peer line {repr line}"

private partial def parseEventsFrom (lines : List String) (acc : Array PeerEvent) :
    Except String (Array PeerEvent) :=
  match lines with
  | [] => .ok acc
  | line :: rest =>
      match parsePeerLine line with
      | .error detail => .error detail
      | .ok event => parseEventsFrom rest (acc.push event)

private def parseEvents (lines : Array String) : Except String (Array PeerEvent) :=
  parseEventsFrom lines.toList #[]

private def decodeQuery (raw : String) : Array (String × String) :=
  if raw.isEmpty || raw == "-" then #[] else
    (raw.splitOn "&").toArray.filterMap fun pair =>
      if pair.isEmpty then none
      else
        match pair.splitOn "=" with
        | [name, value] => some (name, value)
        | [name] => some (name, "")
        | name :: rest => some (name, String.intercalate "=" rest)
        | [] => none

private def sortQuery (pairs : Array (String × String)) : Array (String × String) :=
  pairs.qsort fun left right =>
    left.1 < right.1 || (left.1 == right.1 && left.2 < right.2)

structure RequestRecord where
  id : Nat
  method : String
  path : String
  query : Array (String × String)
  sha256 : String
  contentLength : String
deriving Repr, BEq, Inhabited

structure EtagRecord where
  id : Nat
  partNumber : Nat
  etag : String
deriving Repr, BEq

structure ErrorRecord where
  id : Nat
  code : String
  message : String
deriving Repr, BEq

private def requestRecords (events : Array PeerEvent) : Array RequestRecord :=
  events.filterMap fun event =>
    match event with
    | .request id method path query sha length =>
        some { id, method, path, query := decodeQuery query, sha256 := sha,
               contentLength := length }
    | _ => none

private def bodyPathFor (events : Array PeerEvent) (id : Nat) : Option String :=
  events.findSome? fun event =>
    match event with
    | .body bodyId path => if bodyId == id then some path else none
    | _ => none

private def etagRecords (events : Array PeerEvent) : Array EtagRecord :=
  events.filterMap fun event =>
    match event with
    | .etag id partNumber etag => some { id, partNumber, etag }
    | _ => none

private def errorRecords (events : Array PeerEvent) : Array ErrorRecord :=
  events.filterMap fun event =>
    match event with
    | .errorDocument id code message => some { id, code, message }
    | _ => none

private def uploadIdRecords (events : Array PeerEvent) : Array (Nat × String) :=
  events.filterMap fun event =>
    match event with
    | .uploadId id uploadId => some (id, uploadId)
    | _ => none

private def abortValues (events : Array PeerEvent) : Array String :=
  events.filterMap fun event =>
    match event with
    | .abort uploadId => some uploadId
    | _ => none

private def endCounts (events : Array PeerEvent) : Array Nat :=
  events.filterMap fun event =>
    match event with
    | .endRecord count => some count
    | _ => none

private def queryValue? (record : RequestRecord) (name : String) : Option String :=
  record.query.findSome? fun pair =>
    if pair.1 == name then some pair.2 else none

private def loadCapturedBody (reporter : Reporter) (label : String)
    (events : Array PeerEvent) (id : Nat) : IO (Option ByteArray) := do
  match bodyPathFor events id with
  | none => do
      reporter.fail s!"{label}: body recorded" s!"no BODY record for request {id}"
      pure none
  | some path =>
      try
        pure (some (← IO.FS.readBinFile path))
      catch error => do
        reporter.fail s!"{label}: body recorded" (toString error)
        pure none

private def checkEndRecord (reporter : Reporter) (label : String)
    (events : Array PeerEvent) (requestCount : Nat) : IO Unit := do
  let ends := endCounts events
  reporter.checkEq s!"{label}: one END record" 1 ends.size
  reporter.checkEq s!"{label}: END request count" (some requestCount) (ends[0]?)

/-! ## Completion document decoding -/

private def localName (name : String) : String :=
  match name.splitOn ":" with
  | [_prefix, part] => part
  | _ => name

private def directChildrenNamed (element : Blob.Xml.Element) (name : String) :
    Array Blob.Xml.Element :=
  element.children.filterMap fun content =>
    match content with
    | .element child => if localName child.name == name then some child else none
    | .text _ => none

private def completionParts (body : ByteArray) :
    Except String (String × Array (Nat × String)) := do
  let root ←
    match Blob.Xml.parse body with
    | .ok root => pure root
    | .error error => throw s!"the completion body is not XML: {reprStr error}"
  let parts := directChildrenNamed root "Part"
  let mut decoded : Array (Nat × String) := #[]
  for index in List.range parts.size do
    let part := parts[index]!
    let numbers := directChildrenNamed part "PartNumber"
    let etags := directChildrenNamed part "ETag"
    if numbers.size != 1 then
      throw s!"part {index} carries {numbers.size} PartNumber elements, expected one"
    if etags.size != 1 then
      throw s!"part {index} carries {etags.size} ETag elements, expected one"
    let raw := numbers[0]!.text.trimAscii.toString
    let number ←
      match raw.toNat? with
      | some value => pure value
      | none => throw s!"part {index} has the unparseable PartNumber {repr raw}"
    decoded := decoded.push (number, etags[0]!.text)
  pure (localName root.name, decoded)

/-! ## Shared runtime and guarded logs -/

private def newStop : IO (LeanIn.Task.Task Unit) := do
  let cell ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let token ← LeanIn.Task.Cancel.new
  pure { cell, token }

private def liveControls : IO TransportLeanin.Controls := do
  let hooks ← LeanIn.Runtime.Hooks.new
  pure { hooks := hooks
         clock := LeanIn.Runtime.Clock.live hooks
         stop := ← newStop }

private def uploadClientAt (port : Nat) : Blob.Client PooledM :=
  { endpoint :=
      { scheme := "http"
        host := "127.0.0.1"
        port := some port
        region := "test" }
    credentials :=
      { accessKeyId := "AKIDEXAMPLE"
        secretAccessKey := "contract-secret-value" }
    clock := pure { date := "20240101", time := "000000" } }

private structure SharedEnv where
  pooled : Pooled
  client : Blob.Client PooledM
  env : FileEnv

private def logNew (α : Type) : IO (Std.Mutex (Array α)) := do
  pure (← Std.Mutex.new (#[] : Array α))

private def logPush {α : Type} (log : Std.Mutex (Array α)) (value : α) : IO Unit :=
  log.atomically do
    let current ← get
    set (current.push value)

private def logSnapshot {α : Type} (log : Std.Mutex (Array α)) : IO (Array α) :=
  log.atomically do
    let current ← get
    pure current

/-- Run `body` with a fresh pool over its own executor whose carriers are started for every
worker, and a fresh temporary `FileEnv`; close the pool while the carriers still run, then stop
and join the carriers and shut down the blocking pool. A pool create error or body exception is
reported; the body result is returned when it completed. -/
private def withSharedEnvSetup {α : Type} (reporter : Reporter) (label : String) (port : Nat)
    (workers : Nat) (config : Pooled.Config)
    (body : SharedEnv → IO α) : IO (Option α) := do
  let blockPoolRef ← IO.mkRef (none : Option LeanIn.Runtime.BlockingPool)
  let resultRef ← IO.mkRef (none : Option α)
  try
    let blockPool ← LeanIn.Runtime.BlockingPool.new 1
    blockPoolRef.set (some blockPool)
    let fileHooks ← LeanIn.Runtime.Hooks.new
    let env : FileEnv := { pool := blockPool, hooks := fileHooks }
    let executor ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 workers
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
              let value ← body { pooled := pooled
                                 client := uploadClientAt port
                                 env := env }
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
    | some error => reporter.fail label (toString error)
    | none => pure ()
  catch error => reporter.fail label (toString error)
  finally
    match ← blockPoolRef.get with
    | some pool => (try LeanIn.Runtime.BlockingPool.shutdownAndWait pool catch _ => pure ())
    | none => pure ()
  pure (← resultRef.get)

private def withUploadRun {α : Type} (reporter : Reporter) (label executable script artifactDir : String)
    (workers : Nat) (config : Pooled.Config)
    (body : Peer → SharedEnv → IO α) : IO (Option α) := do
  let slot ← IO.mkRef (none : Option α)
  withPeer reporter label executable script artifactDir fun peer => do
    match ← withSharedEnvSetup reporter (label ++ " pool") peer.port workers config
        fun state => body peer state with
    | some value => slot.set (some value)
    | none => pure ()
  pure (← slot.get)

private def withSourceFile {α : Type} (name : String) (bytes : ByteArray)
    (body : System.FilePath → String → IO α) : IO α := do
  let dir ← IO.FS.createTempDir
  try
    let path := dir / name
    IO.FS.writeBinFile path bytes
    body dir path.toString
  finally
    try IO.FS.removeDirAll dir catch _ => pure ()

private def runUpload (state : SharedEnv) (object : Blob.S3.ObjectRef)
    (source : String) (options : Blob.Transfer.UploadOptions) :
    IO (Except String (Except Blob.Transfer.Failure Blob.Transfer.UploadResult)) := do
  try
    pure (.ok (← runPooled state.pooled
      (uploadFile state.client state.env object source options)))
  catch error => pure (.error (toString error))

private def runUploadWithObserver (state : SharedEnv) (object : Blob.S3.ObjectRef)
    (source : String) (options : Blob.Transfer.UploadOptions)
    (observer : Blob.Telemetry.Observer) :
    IO (Except String (Except Blob.Transfer.Failure Blob.Transfer.UploadResult)) := do
  try
    pure (.ok (← runPooled state.pooled
      (uploadFile state.client state.env object source options observer)))
  catch error => pure (.error (toString error))

/-! ## Recording transfer observer fake -/

private inductive TransferEvent where
  | start (record : Blob.Telemetry.TransferStart)
  | attempt (record : Blob.Telemetry.AttemptObservation)
  | retry (record : Blob.Telemetry.RetryObservation)
  | payload (record : Blob.Telemetry.PayloadObservation)
  | complete (record : Blob.Telemetry.TransferComplete)
deriving Repr

private def recordingTransferObserver (log : Std.Mutex (Array TransferEvent)) :
    Blob.Telemetry.Observer :=
  { Blob.Telemetry.Observer.inert with
    onTransferStart := some (fun record => logPush log (.start record))
    onAttempt := some (fun record => logPush log (.attempt record))
    onRetry := some (fun record => logPush log (.retry record))
    onPayload := some (fun record => logPush log (.payload record))
    onTransferComplete := some (fun record => logPush log (.complete record)) }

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

private def recordingObserver (log : Std.Mutex (Array TelemetryRecord)) :
    Http.Telemetry.Observer :=
  { prepareHop := fun context request => do
      let headers : Array Http.Header := #[]
      logPush log {
        kind := "prepareHop"
        hop := context.hop
        requestId := context.requestId
        parent := context.parent
        destinationRole := context.destinationRole
        method := some request.method
        url := some request.url
        headers := headers }
      pure headers
    prepareAttempt := fun context request => do
      let headers : Array Http.Header := #[]
      logPush log {
        kind := "prepareAttempt"
        hop := context.hop
        attempt := context.attempt
        requestId := context.requestId
        parent := context.parent
        destinationRole := context.destinationRole
        method := some request.method
        url := some request.url
        headers := headers }
      pure headers
    onClientStart := fun start =>
      logPush log {
        kind := "onClientStart"
        requestId := start.requestId
        parent := start.parent
        destinationRole := start.destinationRole
        method := some start.method
        url := some start.url }
    onAttempt := fun observation =>
      logPush log {
        kind := "onAttempt"
        hop := observation.hop
        attempt := observation.attempt
        requestId := observation.requestId
        parent := observation.parent
        destinationRole := observation.destinationRole
        outcome := some observation.outcome
        bytes := observation.bytes }
    onClientComplete := fun lifecycle =>
      logPush log {
        kind := "onClientComplete"
        requestId := lifecycle.requestId
        parent := lifecycle.parent
        destinationRole := lifecycle.destinationRole
        method := some lifecycle.method
        url := some lifecycle.url
        outcome := some lifecycle.outcome
        bytes := lifecycle.bytes
        retries := lifecycle.retries
        redirects := lifecycle.redirects } }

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

private def checkHttpLifecycleIds (reporter : Reporter) (label : String)
    (records : Array TelemetryRecord) : IO Unit := do
  let groups := lifecycleGroups records
  let ids := lifecycleIds groups
  reporter.check (label ++ " lifecycle requestIds are nonzero")
    (ids.all fun id => id != 0)
  reporter.checkEq (label ++ " lifecycle requestIds are distinct")
    ids.length ids.eraseDups.length

private def checkHttpLifecycleOrder (reporter : Reporter) (label : String)
    (records : Array TelemetryRecord) (createId finalId : Nat)
    (middleIds : List Nat) : IO Unit := do
  let indexed := records.toList.zip (List.range records.size)
  let createPositions := indexed.filterMap fun (record, index) =>
    if record.requestId == createId then some index else none
  let middlePositions := indexed.filterMap fun (record, index) =>
    if middleIds.contains record.requestId then some index else none
  let finalPositions := indexed.filterMap fun (record, index) =>
    if record.requestId == finalId then some index else none
  reporter.check (label ++ " create callbacks precede every middle-lifecycle callback")
    (createPositions.length == 5 && middlePositions.length == 5 * middleIds.length &&
      createPositions.all fun createPos =>
        middlePositions.all fun middlePos => createPos < middlePos)
  reporter.check (label ++ " middle-lifecycle callbacks precede the final lifecycle callbacks")
    (finalPositions.length == 5 &&
      middlePositions.all fun middlePos =>
        finalPositions.all fun finalPos => middlePos < finalPos)

/-! ## Transfer trace and record helpers -/

private def isLowerHexChar (c : Char) : Bool :=
  let n := c.toNat
  (48 <= n && n <= 57) || (97 <= n && n <= 102)

private def isCanonicalHex (text : String) (width : Nat) : Bool :=
  text.length == width && text.toList.all isLowerHexChar &&
    !(text.toList.all fun c => c == '0')

private def isCanonicalTrace (trace : Http.Telemetry.TraceContext) : Bool :=
  isCanonicalHex trace.traceId 32 && isCanonicalHex trace.spanId 16

private def eventPositions (events : Array TransferEvent)
    (pred : TransferEvent → Bool) : List Nat :=
  ((events.toList.zip (List.range events.size)).filterMap fun (event, index) =>
    if pred event then some index else none)

/-- Check the common start/complete bracket of one upload event log: exactly one start first,
one complete last, retries between start and complete, canonical root trace, bounded
start/complete fields, expected counts, and complete request bytes equal to the sum of attempt
request bytes. -/
private def checkStartComplete (reporter : Reporter) (label : String)
    (events : Array TransferEvent)
    (expectedRole : Option Http.Telemetry.DestinationRole)
    (expectedRangeCount expectedPartCount expectedRetries : Nat)
    (expectedSuccessBytes : Option Nat) : IO (Option Http.Telemetry.TraceContext) := do
  let starts := startEvents events
  let completes := completeEvents events
  let attempts := attemptEvents events
  let retries := retryEvents events
  reporter.checkEq (label ++ " start event count") 1 starts.size
  reporter.checkEq (label ++ " complete event count") 1 completes.size
  reporter.checkEq (label ++ " retry event count") expectedRetries retries.size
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
  let middlePositions := eventPositions events fun event =>
    match event with
    | .attempt _ => true
    | .retry _ => true
    | .payload _ => true
    | _ => false
  reporter.check (label ++ " every attempt/retry/payload lies strictly between start and complete")
    (events.size > 0 && middlePositions.all fun index => 0 < index && index + 1 < events.size)
  let attemptByteSum :=
    attempts.toList.foldl (fun acc attempt => acc + attempt.bytes.requestBytes) 0
  match starts[0]? with
  | none =>
      reporter.fail (label ++ " start and complete records present") "missing start event"
      pure none
  | some start =>
      match completes[0]? with
      | none =>
          reporter.fail (label ++ " start and complete records present") "missing complete event"
          pure none
      | some complete =>
          reporter.checkEq (label ++ " start direction") Blob.Telemetry.Direction.upload
            start.direction
          reporter.checkEq (label ++ " start totalBytes") (none : Option Nat) start.totalBytes
          reporter.checkEq (label ++ " start rangeCount") (none : Option Nat) start.rangeCount
          reporter.checkEq (label ++ " start partCount") (none : Option Nat) start.partCount
          reporter.checkEq (label ++ " start destinationRole") expectedRole start.destinationRole
          reporter.check (label ++ " start trace is some canonical trace")
            (match start.trace with
             | some root => isCanonicalTrace root
             | none => false)
          reporter.checkEq (label ++ " complete direction") Blob.Telemetry.Direction.upload
            complete.direction
          reporter.checkEq (label ++ " complete trace equals start trace")
            start.trace complete.trace
          reporter.checkEq (label ++ " complete destinationRole") expectedRole
            complete.destinationRole
          reporter.checkEq (label ++ " complete rangeCount") expectedRangeCount complete.rangeCount
          reporter.checkEq (label ++ " complete partCount") expectedPartCount complete.partCount
          reporter.checkEq (label ++ " complete retries") expectedRetries complete.retries
          reporter.checkEq (label ++ " complete request bytes equal attempt request byte sum")
            attemptByteSum complete.bytes.requestBytes
          reporter.checkEq (label ++ " complete response bytes") 0 complete.bytes.responseBytes
          match expectedSuccessBytes with
          | some expected =>
              reporter.checkEq
                (label ++ " complete request bytes equal expected success bytes")
                expected complete.bytes.requestBytes
          | none => pure ()
          pure start.trace

private structure AttemptSpec where
  kind : Blob.Telemetry.AttemptKind
  attempt : Nat
  offset : Nat
  length : Nat
  outcome : Blob.Telemetry.Outcome
  requestBytes : Nat

private def attemptFor? (attempts : List Blob.Telemetry.AttemptObservation)
    (kind : Blob.Telemetry.AttemptKind) (attempt : Nat) :
    Option Blob.Telemetry.AttemptObservation :=
  attempts.find? fun entry => entry.kind == kind && entry.attempt == attempt

private def checkAttempts (reporter : Reporter) (label : String)
    (attempts : Array Blob.Telemetry.AttemptObservation)
    (expectedRole : Option Http.Telemetry.DestinationRole)
    (expected : List AttemptSpec) : IO Unit := do
  reporter.checkEq (label ++ " attempt count") expected.length attempts.size
  let keys := attempts.toList.map fun entry => (entry.kind, entry.attempt)
  reporter.check (label ++ " attempt (kind, attempt) pairs are distinct")
    (keys.eraseDups.length == keys.length)
  for spec in expected do
    let matching := attempts.toList.filter fun entry =>
      entry.kind == spec.kind && entry.attempt == spec.attempt
    reporter.checkEq
      (label ++ s!" attempt events for {reprStr spec.kind} attempt {spec.attempt}")
      1 matching.length
    match matching with
    | [entry] =>
        reporter.checkEq (label ++ s!" {reprStr spec.kind} attempt {spec.attempt} kind")
          spec.kind entry.kind
        reporter.checkEq (label ++ s!" {reprStr spec.kind} attempt {spec.attempt} number")
          spec.attempt entry.attempt
        reporter.checkEq (label ++ s!" {reprStr spec.kind} attempt {spec.attempt} offset")
          spec.offset entry.offset
        reporter.checkEq (label ++ s!" {reprStr spec.kind} attempt {spec.attempt} length")
          spec.length entry.length
        reporter.checkEq (label ++ s!" {reprStr spec.kind} attempt {spec.attempt} outcome")
          spec.outcome entry.outcome
        reporter.checkEq
          (label ++ s!" {reprStr spec.kind} attempt {spec.attempt} request bytes")
          spec.requestBytes entry.bytes.requestBytes
        reporter.checkEq (label ++ s!" {reprStr spec.kind} attempt {spec.attempt} response bytes")
          0 entry.bytes.responseBytes
        reporter.checkEq
          (label ++ s!" {reprStr spec.kind} attempt {spec.attempt} destinationRole")
          expectedRole entry.destinationRole
    | _ => pure ()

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

private def checkRetryObservation (reporter : Reporter) (label : String)
    (events : Array TransferEvent)
    (expectedRole : Option Http.Telemetry.DestinationRole)
    (kind : Blob.Telemetry.AttemptKind) (failedAttempt nextAttempt : Nat)
    (outcome : Blob.Telemetry.Outcome) : IO Unit := do
  let retries := retryEvents events
  reporter.checkEq (label ++ " retry event count") 1 retries.size
  match retries[0]? with
  | none => reporter.fail (label ++ " retry event present") "missing retry event"
  | some retry =>
      reporter.checkEq (label ++ " retry kind") kind retry.kind
      reporter.checkEq (label ++ " retry attempt") failedAttempt retry.attempt
      reporter.checkEq (label ++ " retry nextAttempt") nextAttempt retry.nextAttempt
      reporter.checkEq (label ++ " retry outcome") outcome retry.outcome
      reporter.checkEq (label ++ " retry destinationRole") expectedRole retry.destinationRole
      let attemptsList := (attemptEvents events).toList
      match attemptFor? attemptsList kind failedAttempt with
      | none =>
          reporter.fail (label ++ " retry failed attempt recorded") "no matching attempt event"
      | some failedAttemptEvent =>
          reporter.checkEq (label ++ " retry trace equals failed attempt trace")
            failedAttemptEvent.trace retry.trace
          let failedPositions := eventPositions events fun event =>
            match event with
            | .attempt entry => entry.kind == kind && entry.attempt == failedAttempt
            | _ => false
          let retryPositions := eventPositions events fun event =>
            match event with
            | .retry _ => true
            | _ => false
          let nextAttemptPositions := eventPositions events fun event =>
            match event with
            | .payload entry => entry.kind == kind && entry.attempt == nextAttempt
            | .attempt entry => entry.kind == kind && entry.attempt == nextAttempt
            | _ => false
          reporter.check
            (label ++ " retry follows the failed attempt and precedes every next-attempt event")
            (match failedPositions with
             | [failedPos] =>
                 match retryPositions with
                 | [retryPos] =>
                     failedPos < retryPos &&
                       nextAttemptPositions.all fun pos => retryPos < pos
                 | _ => false
             | _ => false)

private def checkUploadPayloads (reporter : Reporter) (label : String)
    (events : Array TransferEvent)
    (attempts : Array Blob.Telemetry.AttemptObservation)
    (expectedRole : Option Http.Telemetry.DestinationRole)
    (expectedSums : List (Blob.Telemetry.AttemptKind × Nat × Nat)) : IO Unit := do
  let payloads := payloadEvents events
  let attemptList := attempts.toList
  reporter.check (label ++ " every payload byte count is positive and at most 1 MiB")
    (payloads.toList.all fun payload => payload.bytes > 0 && payload.bytes <= 1048576)
  reporter.check (label ++ " every payload is request direction")
    (payloads.toList.all fun payload =>
      payload.direction == Http.Telemetry.PayloadDirection.request)
  reporter.check (label ++ " every payload carries the expected destinationRole")
    (payloads.toList.all fun payload => payload.destinationRole == expectedRole)
  reporter.check (label ++ " every payload names a recorded attempt and matches its trace")
    (payloads.toList.all fun payload =>
      match attemptFor? attemptList payload.kind payload.attempt with
      | some attempt => payload.trace == attempt.trace
      | none => false)
  for spec in expectedSums do
    let kind := spec.1
    let attemptNumber := spec.2.1
    let expectedBytes := spec.2.2
    let keyPayloads := payloads.toList.filter fun payload =>
      payload.kind == kind && payload.attempt == attemptNumber
    reporter.check
      (label ++ s!" {reprStr kind} attempt {attemptNumber} has at least one payload event")
      (!keyPayloads.isEmpty)
    let sum := keyPayloads.foldl (fun acc payload => acc + payload.bytes) 0
    reporter.checkEq
      (label ++ s!" {reprStr kind} attempt {attemptNumber} payload byte sum")
      expectedBytes sum
    let payloadPositions := eventPositions events fun event =>
      match event with
      | .payload payload => payload.kind == kind && payload.attempt == attemptNumber
      | _ => false
    let attemptPositions := eventPositions events fun event =>
      match event with
      | .attempt attempt => attempt.kind == kind && attempt.attempt == attemptNumber
      | _ => false
    match attemptPositions with
    | [attemptPos] =>
        reporter.check
          (label ++ s!" every payload for {reprStr kind} attempt {attemptNumber} precedes its attempt")
          (payloadPositions.all fun payloadPos => payloadPos < attemptPos)
    | _ =>
        reporter.fail
          (label ++ s!" one attempt event for {reprStr kind} attempt {attemptNumber}")
          "missing or duplicate attempt event"
  let totalPayload := payloads.toList.foldl (fun acc payload => acc + payload.bytes) 0
  let totalAttempt :=
    attempts.toList.foldl (fun acc attempt => acc + attempt.bytes.requestBytes) 0
  reporter.checkEq (label ++ " total payload bytes equal total attempt request bytes")
    totalAttempt totalPayload
  match completeOf? events with
  | some complete =>
      reporter.checkEq (label ++ " complete request bytes equal total payload bytes")
        totalPayload complete.bytes.requestBytes
  | none => reporter.fail (label ++ " complete present") "no complete event"

/-! ## Upload snapshots and peer helpers -/

private structure UploadSnapshot where
  result? : Option Blob.Transfer.UploadResult := none
  failed : Bool := false
  requests : Array RequestRecord := #[]
  body : Option ByteArray := none
  endCounts : Array Nat := #[]

private def snapshotResult (outcome : Except String (Except Blob.Transfer.Failure Blob.Transfer.UploadResult)) :
    Option Blob.Transfer.UploadResult :=
  match outcome with
  | .ok (.ok result) => some result
  | _ => none

private def snapshotFailed (outcome : Except String (Except Blob.Transfer.Failure Blob.Transfer.UploadResult)) :
    Bool :=
  match outcome with
  | .ok (.error _) => true
  | .error _ => true
  | .ok (.ok _) => false

private def requestSignature (record : RequestRecord) :
    String × String × Array (String × String) × String × String :=
  (record.method, record.path, sortQuery record.query, record.sha256, record.contentLength)

private def uploadSnapshotEqual (left right : UploadSnapshot) : Bool :=
  left.result? == right.result? && left.failed == right.failed &&
    (left.requests.map requestSignature) == (right.requests.map requestSignature) &&
    left.body == right.body && left.endCounts == right.endCounts

private def finishParsed (reporter : Reporter) (label : String) (peer : Peer) :
    IO (Array PeerEvent) := do
  let lines ← finishPeer reporter label peer
  match parseEvents lines with
  | .error detail =>
      reporter.fail (label ++ " peer records parse") detail
      pure #[]
  | .ok events => pure events

private def makeUp1Snapshot (reporter : Reporter) (label : String)
    (outcome : Except String (Except Blob.Transfer.Failure Blob.Transfer.UploadResult))
    (events : Array PeerEvent) : IO UploadSnapshot := do
  let requests := requestRecords events
  let body ←
    match requests[0]? with
    | some request => loadCapturedBody reporter label events request.id
    | none => pure none
  pure {
    result? := snapshotResult outcome
    failed := snapshotFailed outcome
    requests := requests
    body := body
    endCounts := endCounts events }

private def checkUp1ResultAndPeer (reporter : Reporter) (label : String)
    (snapshot : UploadSnapshot) (sourceBytes : ByteArray) : IO Unit := do
  match snapshot.result? with
  | some result =>
      reporter.checkEq (label ++ " result")
        ({ bytesRead := 11, partCount := 1, etag := none } :
          Blob.Transfer.UploadResult) result
  | none =>
      reporter.fail (label ++ " result is ok") "no successful result was recorded"
  reporter.check (label ++ " result not failed") (!snapshot.failed)
  reporter.checkEq (label ++ " request count") 1 snapshot.requests.size
  reporter.checkEq (label ++ " request signature")
    [("PUT", "/bucket/key", (#[] : Array (String × String)), "UNSIGNED-PAYLOAD", "11")]
    (snapshot.requests.toList.map requestSignature)
  match snapshot.requests[0]? with
  | some request =>
      reporter.check (label ++ " request id is nonzero") (request.id != 0)
  | none => reporter.fail (label ++ " one request present") "missing request record"
  match snapshot.body with
  | some body => checkBytesEq reporter (label ++ " captured body equals source") sourceBytes body
  | none => reporter.fail (label ++ " captured body") "no body was captured"
  reporter.checkEq (label ++ " END count") (#[1] : Array Nat) snapshot.endCounts

private def checkPartRequest (reporter : Reporter) (label : String)
    (events : Array PeerEvent) (uploadId expectedLength : String)
    (record : RequestRecord) (expectedBody : ByteArray) : IO Unit := do
  reporter.checkEq (label ++ " method") "PUT" record.method
  reporter.checkEq (label ++ " path") "/bucket/key" record.path
  reporter.checkEq (label ++ " unsigned payload") "UNSIGNED-PAYLOAD" record.sha256
  reporter.checkEq (label ++ " content length") expectedLength record.contentLength
  reporter.checkEq (label ++ " bound upload id") (some uploadId)
    (queryValue? record "uploadId")
  match ← loadCapturedBody reporter label events record.id with
  | some body => checkBytesEq reporter (label ++ " body") expectedBody body
  | none => pure ()

private def checkUp2Peer (reporter : Reporter) (label : String)
    (events : Array PeerEvent) (sourceBytes : ByteArray) : IO Unit := do
  let requests := requestRecords events
  let firstSlice := sourceBytes.extract 0 5242880
  let secondSlice := sourceBytes.extract 5242880 6291456
  reporter.checkEq (label ++ " total request count") 5 requests.size
  checkEndRecord reporter label events requests.size
  let creates := requests.filter fun request =>
    request.method == "POST" && request.path == "/bucket/key" &&
      sortQuery request.query == sortQuery #[("uploads", "")]
  reporter.checkEq (label ++ " create request count") 1 creates.size
  let uploadIds := uploadIdRecords events
  let uploadId? :=
    match creates[0]? with
    | some create =>
        uploadIds.findSome? fun pair => if pair.1 == create.id then some pair.2 else none
    | none => none
  reporter.checkEq (label ++ " create upload id") (some "upload-up2") uploadId?
  let partRequests := requests.filter fun request =>
    request.method == "PUT" && request.path == "/bucket/key" &&
      (queryValue? request "partNumber").isSome && (queryValue? request "uploadId").isSome
  let part1 := (partRequests.filter fun request =>
    queryValue? request "partNumber" == some "1").qsort fun left right => left.id < right.id
  let part2 := (partRequests.filter fun request =>
    queryValue? request "partNumber" == some "2").qsort fun left right => left.id < right.id
  reporter.checkEq (label ++ " part 1 request count") 1 part1.size
  reporter.checkEq (label ++ " part 2 request count") 2 part2.size
  for record in part1 do
    checkPartRequest reporter (label ++ " part 1") events "upload-up2" "5242880" record firstSlice
  for index in List.range part2.size do
    let record := part2[index]!
    checkPartRequest reporter (label ++ s!" part 2 attempt {index + 1}") events "upload-up2"
      "1048576" record secondSlice
  let etags := etagRecords events
  match (etags.findSome? (fun record => if record.partNumber == 1 then some record else none),
      part1[0]?) with
  | (some record, some request) =>
      reporter.checkEq (label ++ " part 1 ETag request id") request.id record.id
      reporter.checkEq (label ++ " part 1 ETag value") "\"etag-1\"" record.etag
  | _ => reporter.fail (label ++ " part 1 ETag record") "missing part 1 ETag or request"
  match (etags.findSome? (fun record => if record.partNumber == 2 then some record else none),
      part2[1]?) with
  | (some record, some request) =>
      reporter.checkEq (label ++ " part 2 ETag request id") request.id record.id
      reporter.checkEq (label ++ " part 2 ETag value") "\"etag-2\"" record.etag
  | _ => reporter.fail (label ++ " part 2 ETag record") "missing part 2 ETag or retry request"
  let completes := requests.filter fun request =>
    request.method == "POST" && request.path == "/bucket/key" &&
      sortQuery request.query == sortQuery #[("uploadId", "upload-up2")]
  reporter.checkEq (label ++ " completion request count") 1 completes.size
  match completes[0]? with
  | some complete =>
      match ← loadCapturedBody reporter label events complete.id with
      | some body =>
          match completionParts body with
          | .error detail => reporter.fail (label ++ " completion document parses") detail
          | .ok (root, parts) =>
              reporter.checkEq (label ++ " completion document root")
                "CompleteMultipartUpload" root
              reporter.checkEq (label ++ " completion parts bind peer ETags in order")
                (#[(1, "\"etag-1\""), (2, "\"etag-2\"")] : Array (Nat × String)) parts
      | none => pure ()
  | none => reporter.fail (label ++ " completion request captured") "no completion request"
  reporter.checkEq (label ++ " abort request count") 0
    (requests.filter fun request => request.method == "DELETE").size
  reporter.checkEq (label ++ " ABORT peer record count") 0 (abortValues events).size

private def checkUp3FailureOutcome (reporter : Reporter) (label : String)
    (outcome : Except String (Except Blob.Transfer.Failure Blob.Transfer.UploadResult)) :
    IO Unit :=
  match outcome with
  | .error harness => reporter.fail (label ++ " harness") s!"the upload harness failed: {harness}"
  | .ok (.ok result) =>
      reporter.fail (label ++ " result is a part failure")
        s!"expected .error, got .ok {repr result}"
  | .ok (.error failure) =>
      match failure with
      | .part partFailure => do
          reporter.checkEq (label ++ " part failure partNumber") 2 partFailure.partNumber
          reporter.checkEq (label ++ " part failure offset") 5242880 partFailure.offset
          reporter.checkEq (label ++ " part failure length") 1048576 partFailure.length
          match partFailure.failure with
          | .object (.service response) => do
              match response.«class» with
              | .retryable =>
                  reporter.pass (label ++ " part failure response class is retryable")
              | other =>
                  reporter.fail (label ++ " part failure response class is retryable")
                    (reprStr other)
              reporter.checkEq (label ++ " part failure response code")
                "InternalError" response.code
              reporter.checkEq (label ++ " part failure response message")
                "internal failure" response.message
          | other =>
              reporter.fail (label ++ " part failure is .object (.service _)") (reprStr other)
      | other =>
          reporter.fail (label ++ " result is .error (.part _)") (reprStr other)

private def checkUp3Peer (reporter : Reporter) (label : String)
    (events : Array PeerEvent) (sourceBytes : ByteArray) : IO Unit := do
  let requests := requestRecords events
  let firstSlice := sourceBytes.extract 0 5242880
  let secondSlice := sourceBytes.extract 5242880 6291456
  reporter.checkEq (label ++ " total request count") 5 requests.size
  checkEndRecord reporter label events requests.size
  let creates := requests.filter fun request =>
    request.method == "POST" && request.path == "/bucket/key" &&
      sortQuery request.query == sortQuery #[("uploads", "")]
  reporter.checkEq (label ++ " create request count") 1 creates.size
  let uploadIds := uploadIdRecords events
  let uploadId? :=
    match creates[0]? with
    | some create =>
        uploadIds.findSome? fun pair => if pair.1 == create.id then some pair.2 else none
    | none => none
  reporter.checkEq (label ++ " create upload id") (some "upload-up3") uploadId?
  let partRequests := requests.filter fun request =>
    request.method == "PUT" && request.path == "/bucket/key" &&
      (queryValue? request "partNumber").isSome && (queryValue? request "uploadId").isSome
  let part1 := (partRequests.filter fun request =>
    queryValue? request "partNumber" == some "1").qsort fun left right => left.id < right.id
  let part2 := (partRequests.filter fun request =>
    queryValue? request "partNumber" == some "2").qsort fun left right => left.id < right.id
  reporter.checkEq (label ++ " part 1 request count") 1 part1.size
  reporter.checkEq (label ++ " part 2 request count") 2 part2.size
  for record in part1 do
    checkPartRequest reporter (label ++ " part 1") events "upload-up3" "5242880" record firstSlice
  for index in List.range part2.size do
    let record := part2[index]!
    checkPartRequest reporter (label ++ s!" part 2 attempt {index + 1}") events "upload-up3"
      "1048576" record secondSlice
  let etags := etagRecords events
  match (etags.findSome? (fun record => if record.partNumber == 1 then some record else none),
      part1[0]?) with
  | (some record, some request) =>
      reporter.checkEq (label ++ " part 1 ETag request id") request.id record.id
      reporter.checkEq (label ++ " part 1 ETag value") "\"etag-ok\"" record.etag
  | _ => reporter.fail (label ++ " part 1 ETag record") "missing part 1 ETag or request"
  let errors := errorRecords events
  let part2Ids := part2.map fun request => request.id
  let part2Errors := errors.filter fun record => part2Ids.contains record.id
  reporter.checkEq (label ++ " part 2 error document count") 2 part2Errors.size
  reporter.check (label ++ " part 2 error documents carry InternalError")
    (part2Errors.all fun record => record.code == "InternalError")
  reporter.check (label ++ " part 2 error documents carry internal failure")
    (part2Errors.all fun record => record.message == "internal failure")
  let aborts := requests.filter fun request => request.method == "DELETE"
  reporter.checkEq (label ++ " abort request count") 1 aborts.size
  match aborts[0]? with
  | some abortRequest =>
      reporter.checkEq (label ++ " abort path") "/bucket/key" abortRequest.path
      reporter.checkEq (label ++ " abort query")
        (sortQuery #[("uploadId", "upload-up3")]) (sortQuery abortRequest.query)
      match ← loadCapturedBody reporter label events abortRequest.id with
      | some body =>
          checkBytesEq reporter (label ++ " abort body is empty") ByteArray.empty body
      | none => pure ()
  | none => reporter.fail (label ++ " abort request captured") "no abort request"
  reporter.checkEq (label ++ " ABORT peer record") (#["upload-up3"] : Array String)
    (abortValues events)
  reporter.checkEq (label ++ " no completion request") 0
    (requests.filter fun request =>
      request.method == "POST" && request.path == "/bucket/key" &&
        (queryValue? request "uploadId").isSome).size

/-! ## Marker scanning -/

private def uploadMarkers : List String :=
  ["http://", "127.0.0.1", "AKIDEXAMPLE", "contract-secret-value",
   "marker-source-file.bin", "upload-up3", "InternalError", "internal failure",
   "UNSIGNED-PAYLOAD", "Authorization", "X-Amz-"]

private def checkNoMarkersInEvents (reporter : Reporter) (label : String)
    (events : Array TransferEvent) : IO Unit := do
  let indexed := events.toList.zip (List.range events.size)
  for pair in indexed do
    let event := pair.1
    let index := pair.2
    let text := reprStr event
    for marker in uploadMarkers do
      reporter.check
        s!"{label} event {index} repr contains no marker {reprStr marker}"
        (!containsSubstr text marker)
  let fieldTexts := events.toList.map transferEventFieldText
  for marker in uploadMarkers do
    reporter.check s!"{label} every projected field text contains no marker {reprStr marker}"
      (fieldTexts.all fun text => !containsSubstr text marker)

private def checkPositiveUploadContent (reporter : Reporter) (label : String)
    (events : Array TransferEvent) (expectedTokens : List String) : IO Unit := do
  let reprs := events.toList.map fun event => reprStr event
  reporter.check (label ++ " event reprs are non-empty")
    (!reprs.isEmpty && reprs.all fun text => !text.isEmpty)
  for token in expectedTokens do
    reporter.check (label ++ s!" event reprs include bounded token {reprStr token}")
      (reprs.any fun text => containsSubstr text token)
  reporter.check (label ++ " event reprs include a canonical trace id and span id")
    (match startEvents events with
     | starts =>
        match starts[0]? with
        | some start =>
            match start.trace with
            | some root =>
                reprs.any fun text =>
                  containsSubstr text root.traceId && containsSubstr text root.spanId
            | none => false
        | none => false)
  reporter.check (label ++ " event reprs include bounded numeric field names")
    (reprs.any fun text => containsSubstr text "requestBytes" &&
      reprs.any fun other => containsSubstr other "offset")

/-! ## ULT1 — Inert default leaves upload behavior unchanged, runs no callbacks, and sets no
HTTP parent -/

private def checkSinglePutHttpLifecycle (reporter : Reporter) (label : String)
    (records : Array TelemetryRecord) : IO Unit := do
  let groups := lifecycleGroups records
  reporter.checkEq (label ++ " lifecycle count") 1 groups.length
  let ids := lifecycleIds groups
  reporter.check (label ++ " lifecycle requestId is nonzero")
    (ids.all fun id => id != 0)
  match groups with
  | [(_, lifecycle)] =>
      checkLifecycleRecords reporter (label ++ " PUT lifecycle") lifecycle
        none (some .put)
        (some (none : Option Http.Telemetry.TraceContext))
        (Http.Telemetry.Outcome.response { code := 200 })
  | _ =>
      reporter.fail (label ++ " one lifecycle by nonzero requestId")
        s!"got {groups.length} lifecycle groups"

private def checkUlt1 (reporter : Reporter) (executable artifactDir : String) : IO Unit := do
  let sourceBytes := fixtureBytes 11
  let object : Blob.S3.ObjectRef := { bucket := "bucket", key := "key" }
  let baseline? ← withSourceFile "ult1-source.bin" sourceBytes fun _dir sourcePath => do
    withUploadRun reporter "ULT1 baseline" executable "up1" artifactDir 1
        ({} : Pooled.Config) fun peer state => do
      let outcome ← runUpload state object sourcePath {}
      let events ← finishParsed reporter "ULT1 baseline" peer
      makeUp1Snapshot reporter "ULT1 baseline" outcome events
  match baseline? with
  | none => pure ()
  | some baseline => do
      checkUp1ResultAndPeer reporter "ULT1 baseline" baseline sourceBytes

      let httpLog2 ← logNew TelemetryRecord
      let config2 : Pooled.Config :=
        { ({} : Pooled.Config) with telemetry := recordingObserver httpLog2 }
      let run2? ← withSourceFile "ult1-source.bin" sourceBytes fun _dir sourcePath => do
        withUploadRun reporter "ULT1 omitted observer" executable "up1" artifactDir 1 config2
            fun peer state => do
          let outcome ← runUpload state object sourcePath {}
          let events ← finishParsed reporter "ULT1 omitted observer" peer
          let snapshot ← makeUp1Snapshot reporter "ULT1 omitted observer" outcome events
          let records ← logSnapshot httpLog2
          pure (snapshot, records)
      match run2? with
      | none => pure ()
      | some (snapshot2, records2) => do
          reporter.check "ULT1 omitted observer snapshot equals baseline"
            (uploadSnapshotEqual snapshot2 baseline)
          reporter.checkEq "ULT1 omitted observer request count" 1 snapshot2.requests.size
          checkSinglePutHttpLifecycle reporter "ULT1 omitted observer HTTP" records2

          let inertEmpty : Blob.Telemetry.Observer := {}
          reporter.checkEq "ULT1 explicit empty observer isInert is true" true
            (Blob.Telemetry.Observer.isInert inertEmpty)
          reporter.check "ULT1 explicit empty observer has all five callback fields none"
            (allTransferCallbacksAbsent inertEmpty)
          let httpLog3 ← logNew TelemetryRecord
          let config3 : Pooled.Config :=
            { ({} : Pooled.Config) with telemetry := recordingObserver httpLog3 }
          let run3? ← withSourceFile "ult1-source.bin" sourceBytes fun _dir sourcePath => do
            withUploadRun reporter "ULT1 explicit inert observer" executable "up1" artifactDir 1
                config3 fun peer state => do
              let outcome ← runUploadWithObserver state object sourcePath {} inertEmpty
              let events ← finishParsed reporter "ULT1 explicit inert observer" peer
              let snapshot ← makeUp1Snapshot reporter "ULT1 explicit inert observer" outcome events
              let records ← logSnapshot httpLog3
              pure (snapshot, records)
          match run3? with
          | none => pure ()
          | some (snapshot3, records3) => do
              reporter.check "ULT1 explicit inert observer snapshot equals baseline"
                (uploadSnapshotEqual snapshot3 baseline)
              reporter.checkEq "ULT1 explicit inert observer request count" 1
                snapshot3.requests.size
              checkSinglePutHttpLifecycle reporter "ULT1 explicit inert observer HTTP" records3
              reporter.checkEq
                "ULT1 normalized HTTP log equals omitted-observer normalized HTTP log"
                (records2.map normalizeTelemetryRecord)
                (records3.map normalizeTelemetryRecord)

              let inertDefault : Blob.Telemetry.Observer := Blob.Telemetry.Observer.inert
              reporter.checkEq "ULT1 Observer.inert isInert is true" true
                (Blob.Telemetry.Observer.isInert inertDefault)
              reporter.check "ULT1 Observer.inert has all five callback fields none"
                (allTransferCallbacksAbsent inertDefault)
              let run4? ← withSourceFile "ult1-source.bin" sourceBytes fun _dir sourcePath => do
                withUploadRun reporter "ULT1 inert without HTTP" executable "up1" artifactDir 1
                    ({} : Pooled.Config) fun peer state => do
                  let outcome ← runUploadWithObserver state object sourcePath {} inertDefault
                  let events ← finishParsed reporter "ULT1 inert without HTTP" peer
                  makeUp1Snapshot reporter "ULT1 inert without HTTP" outcome events
              match run4? with
              | none => pure ()
              | some snapshot4 => do
                  reporter.check "ULT1 inert without HTTP snapshot equals baseline"
                    (uploadSnapshotEqual snapshot4 baseline)
                  reporter.checkEq "ULT1 inert without HTTP request count" 1
                    snapshot4.requests.size

                  let transferLog ← logNew TransferEvent
                  let detectorObserver := recordingTransferObserver transferLog
                  reporter.check "ULT1 detector observer supplies all five callbacks"
                    (allTransferCallbacksPresent detectorObserver)
                  let run5? ← withSourceFile "ult1-source.bin" sourceBytes fun _dir sourcePath => do
                    withUploadRun reporter "ULT1 detector observer" executable "up1" artifactDir 1
                        ({} : Pooled.Config) fun peer state => do
                      let outcome ←
                        runUploadWithObserver state object sourcePath {} detectorObserver
                      let events ← finishParsed reporter "ULT1 detector observer" peer
                      let snapshot ←
                        makeUp1Snapshot reporter "ULT1 detector observer" outcome events
                      let transferEvents ← logSnapshot transferLog
                      pure (snapshot, transferEvents)
                  match run5? with
                  | none => pure ()
                  | some (snapshot5, events5) => do
                      reporter.check "ULT1 detector observer snapshot equals baseline"
                        (uploadSnapshotEqual snapshot5 baseline)
                      let root? ← checkStartComplete reporter "ULT1 detector observer" events5
                        none 0 1 0 (some 11)
                      let attempts := attemptEvents events5
                      reporter.checkEq "ULT1 detector observer complete outcome"
                        (some Blob.Telemetry.Outcome.success) (completeOutcome? events5)
                      checkAttempts reporter "ULT1 detector observer" attempts none
                        [{ kind := .whole, attempt := 1, offset := 0, length := 11,
                           outcome := .success, requestBytes := 11 }]
                      match root? with
                      | some root =>
                          checkAttemptTraces reporter "ULT1 detector observer" attempts root
                      | none =>
                          reporter.fail "ULT1 detector observer root trace" "missing root"
                      checkUploadPayloads reporter "ULT1 detector observer" events5 attempts none
                        [(.whole, 1, 11)]
                      reporter.checkEq "ULT1 detector observer retry event count" 0
                        (retryEvents events5).size

/-! ## ULT2 — Single PUT `.whole` attempt, start/complete ordering, request bytes, and success
outcome -/

private def checkUlt2 (reporter : Reporter) (executable artifactDir : String) : IO Unit := do
  let sourceBytes := fixtureBytes 11
  let object : Blob.S3.ObjectRef := { bucket := "bucket", key := "key" }
  let transferLog ← logNew TransferEvent
  let observer := recordingTransferObserver transferLog
  let run? ← withSourceFile "ult2-source.bin" sourceBytes fun _dir sourcePath => do
    withUploadRun reporter "ULT2" executable "up1" artifactDir 1 ({} : Pooled.Config)
        fun peer state => do
      let outcome ← runUploadWithObserver state object sourcePath {} observer
      let peerEvents ← finishParsed reporter "ULT2" peer
      let snapshot ← makeUp1Snapshot reporter "ULT2" outcome peerEvents
      let events ← logSnapshot transferLog
      pure (snapshot, events)
  match run? with
  | none => pure ()
  | some (snapshot, events) => do
      checkUp1ResultAndPeer reporter "ULT2" snapshot sourceBytes
      let root? ← checkStartComplete reporter "ULT2" events none 0 1 0 (some 11)
      reporter.checkEq "ULT2 complete outcome" (some Blob.Telemetry.Outcome.success)
        (completeOutcome? events)
      let attempts := attemptEvents events
      checkAttempts reporter "ULT2" attempts none
        [{ kind := .whole, attempt := 1, offset := 0, length := 11,
           outcome := .success, requestBytes := 11 }]
      match root? with
      | some root => checkAttemptTraces reporter "ULT2" attempts root
      | none => reporter.fail "ULT2 root trace" "missing root"
      checkUploadPayloads reporter "ULT2" events attempts none [(.whole, 1, 11)]
      reporter.checkEq "ULT2 retry event count" 0 (retryEvents events).size

/-! ## ULT3 — Multipart part attempts, payload request bytes, retry observation, and terminal
success (`up2`) -/

private def checkUlt3 (reporter : Reporter) (executable artifactDir : String) : IO Unit := do
  let sourceBytes := fixtureBytes 6291456
  let object : Blob.S3.ObjectRef := { bucket := "bucket", key := "key" }
  let options : Blob.Transfer.UploadOptions :=
    { partSize := 5242880, concurrency := 2, maxAttempts := 2, multipartThreshold := 0 }
  let transferLog ← logNew TransferEvent
  let observer := recordingTransferObserver transferLog
  let run? ← withSourceFile "ult3-source.bin" sourceBytes fun _dir sourcePath => do
    withUploadRun reporter "ULT3" executable "up2" artifactDir 1 { maxConnections := 2 }
        fun peer state => do
      let outcome ← runUploadWithObserver state object sourcePath options observer
      let peerEvents ← finishParsed reporter "ULT3" peer
      let events ← logSnapshot transferLog
      pure (outcome, peerEvents, events)
  match run? with
  | none => pure ()
  | some (outcome, peerEvents, events) => do
      match outcome with
      | .ok (.ok result) =>
          reporter.checkEq "ULT3 result"
            ({ bytesRead := 6291456, partCount := 2, etag := none } :
              Blob.Transfer.UploadResult) result
      | .ok (.error failure) =>
          reporter.fail "ULT3 result" s!"expected .ok, got .error {reprStr failure}"
      | .error harness =>
          reporter.fail "ULT3 result" s!"the upload harness failed: {harness}"
      checkUp2Peer reporter "ULT3" peerEvents sourceBytes
      let root? ← checkStartComplete reporter "ULT3" events none 0 2 1 (some 7340032)
      reporter.checkEq "ULT3 complete outcome" (some Blob.Telemetry.Outcome.success)
        (completeOutcome? events)
      let attempts := attemptEvents events
      checkAttempts reporter "ULT3" attempts none
        [{ kind := .part 1, attempt := 1, offset := 0, length := 5242880,
           outcome := .success, requestBytes := 5242880 },
         { kind := .part 2, attempt := 1, offset := 5242880, length := 1048576,
           outcome := .failure .service, requestBytes := 1048576 },
         { kind := .part 2, attempt := 2, offset := 5242880, length := 1048576,
           outcome := .success, requestBytes := 1048576 }]
      match root? with
      | some root => checkAttemptTraces reporter "ULT3" attempts root
      | none => reporter.fail "ULT3 root trace" "missing root"
      checkRetryObservation reporter "ULT3" events none (.part 2) 1 2 (.failure .service)
      checkUploadPayloads reporter "ULT3" events attempts none
        [(.part 1, 1, 5242880), (.part 2, 1, 1048576), (.part 2, 2, 1048576)]
      let p1Positions := eventPositions events fun event =>
        match event with
        | .attempt entry => entry.kind == .part 2 && entry.attempt == 1
        | _ => false
      let p2Positions := eventPositions events fun event =>
        match event with
        | .attempt entry => entry.kind == .part 2 && entry.attempt == 2
        | _ => false
      reporter.check "ULT3 part 2 attempt 1 precedes part 2 attempt 2"
        (match (p1Positions, p2Positions) with
         | ([first], [second]) => first < second
         | _ => false)

/-! ## ULT4 — Exhausted multipart part failure (`up3`): all attempts, retry, terminal failure
kind, and typed `Failure.part` preserved -/

private def checkUlt4 (reporter : Reporter) (executable artifactDir : String) : IO Unit := do
  let sourceBytes := fixtureBytes 6291456
  let object : Blob.S3.ObjectRef := { bucket := "bucket", key := "key" }
  let options : Blob.Transfer.UploadOptions :=
    { partSize := 5242880, concurrency := 1, maxAttempts := 2, multipartThreshold := 0 }
  let transferLog ← logNew TransferEvent
  let observer := recordingTransferObserver transferLog
  let run? ← withSourceFile "ult4-source.bin" sourceBytes fun _dir sourcePath => do
    withUploadRun reporter "ULT4" executable "up3" artifactDir 1 { maxConnections := 2 }
        fun peer state => do
      let outcome ← runUploadWithObserver state object sourcePath options observer
      let peerEvents ← finishParsed reporter "ULT4" peer
      let events ← logSnapshot transferLog
      pure (outcome, peerEvents, events)
  match run? with
  | none => pure ()
  | some (outcome, peerEvents, events) => do
      checkUp3FailureOutcome reporter "ULT4" outcome
      checkUp3Peer reporter "ULT4" peerEvents sourceBytes
      let root? ← checkStartComplete reporter "ULT4" events none 0 2 1 none
      reporter.checkEq "ULT4 complete outcome"
        (some (Blob.Telemetry.Outcome.failure .service)) (completeOutcome? events)
      let attempts := attemptEvents events
      checkAttempts reporter "ULT4" attempts none
        [{ kind := .part 1, attempt := 1, offset := 0, length := 5242880,
           outcome := .success, requestBytes := 5242880 },
         { kind := .part 2, attempt := 1, offset := 5242880, length := 1048576,
           outcome := .failure .service, requestBytes := 1048576 },
         { kind := .part 2, attempt := 2, offset := 5242880, length := 1048576,
           outcome := .failure .service, requestBytes := 1048576 }]
      match root? with
      | some root => checkAttemptTraces reporter "ULT4" attempts root
      | none => reporter.fail "ULT4 root trace" "missing root"
      checkRetryObservation reporter "ULT4" events none (.part 2) 1 2 (.failure .service)
      checkUploadPayloads reporter "ULT4" events attempts none
        [(.part 1, 1, 5242880), (.part 2, 1, 1048576), (.part 2, 2, 1048576)]
      let p1Positions := eventPositions events fun event =>
        match event with
        | .attempt entry => entry.kind == .part 2 && entry.attempt == 1
        | _ => false
      let p2Positions := eventPositions events fun event =>
        match event with
        | .attempt entry => entry.kind == .part 2 && entry.attempt == 2
        | _ => false
      reporter.check "ULT4 part 2 attempt 1 precedes part 2 attempt 2"
        (match (p1Positions, p2Positions) with
         | ([first], [second]) => first < second
         | _ => false)

/-! ## ULT5 — Transfer observation records are bounded/redacted, with affirmative marker
controls -/

private def checkUlt5 (reporter : Reporter) (executable artifactDir : String) : IO Unit := do
  let syntheticControl := uploadMarkers.foldl (fun acc marker => acc ++ " " ++ marker) ""
  for marker in uploadMarkers do
    reporter.check s!"ULT5 affirmative synthetic control finds marker {reprStr marker}"
      (containsSubstr syntheticControl marker)
  let fixtureClient := uploadClientAt 1
  reporter.checkEq "ULT5 fixture client accessKeyId is the marker credential"
    "AKIDEXAMPLE" fixtureClient.credentials.accessKeyId
  reporter.checkEq "ULT5 fixture client secretAccessKey is the marker credential"
    "contract-secret-value" fixtureClient.credentials.secretAccessKey
  let object : Blob.S3.ObjectRef := { bucket := "bucket", key := "key" }
  let successBytes := fixtureBytes 11
  let successLog ← logNew TransferEvent
  let successObserver := recordingTransferObserver successLog
  let successRun? ← withSourceFile "marker-source-file.bin" successBytes fun _dir sourcePath => do
    let present ← System.FilePath.pathExists sourcePath
    reporter.check "ULT5 marker source file exists at its marker path" present
    let onDisk ← IO.FS.readBinFile sourcePath
    checkBytesEq reporter "ULT5 marker source file bytes" successBytes onDisk
    reporter.check "ULT5 marker source path carries the marker filename"
      (containsSubstr sourcePath "marker-source-file.bin")
    withUploadRun reporter "ULT5 success" executable "up1" artifactDir 1 ({} : Pooled.Config)
        fun peer state => do
      let outcome ← runUploadWithObserver state object sourcePath {} successObserver
      let peerEvents ← finishParsed reporter "ULT5 success" peer
      let snapshot ← makeUp1Snapshot reporter "ULT5 success" outcome peerEvents
      let events ← logSnapshot successLog
      pure (snapshot, peerEvents, events)
  match successRun? with
  | none => pure ()
  | some (snapshot, peerEvents, events) => do
      checkUp1ResultAndPeer reporter "ULT5 success" snapshot successBytes
      reporter.check "ULT5 success wire path carries /bucket/key"
        ((requestRecords peerEvents).all fun request => request.path == "/bucket/key")
      reporter.check "ULT5 success wire sha carries the unsigned marker"
        ((requestRecords peerEvents).all fun request =>
          request.sha256 == "UNSIGNED-PAYLOAD")
      checkNoMarkersInEvents reporter "ULT5 success" events
      checkPositiveUploadContent reporter "ULT5 success" events
        ["upload", "whole", "success"]
      let root? ← checkStartComplete reporter "ULT5 success" events none 0 1 0 (some 11)
      reporter.checkEq "ULT5 success complete outcome" (some Blob.Telemetry.Outcome.success)
        (completeOutcome? events)
      let attempts := attemptEvents events
      checkAttempts reporter "ULT5 success" attempts none
        [{ kind := .whole, attempt := 1, offset := 0, length := 11,
           outcome := .success, requestBytes := 11 }]
      match root? with
      | some root => checkAttemptTraces reporter "ULT5 success" attempts root
      | none => reporter.fail "ULT5 success root trace" "missing root"
      checkUploadPayloads reporter "ULT5 success" events attempts none [(.whole, 1, 11)]
      reporter.checkEq "ULT5 success retry event count" 0 (retryEvents events).size

  let failureBytes := fixtureBytes 6291456
  let options : Blob.Transfer.UploadOptions :=
    { partSize := 5242880, concurrency := 1, maxAttempts := 2, multipartThreshold := 0 }
  let failureLog ← logNew TransferEvent
  let failureObserver := recordingTransferObserver failureLog
  let failureRun? ← withSourceFile "marker-source-file.bin" failureBytes fun _dir sourcePath => do
    let present ← System.FilePath.pathExists sourcePath
    reporter.check "ULT5 failure source file exists at its marker path" present
    let onDisk ← IO.FS.readBinFile sourcePath
    checkBytesEq reporter "ULT5 failure source file bytes" failureBytes onDisk
    withUploadRun reporter "ULT5 failure" executable "up3" artifactDir 1
        { maxConnections := 2 } fun peer state => do
      let outcome ← runUploadWithObserver state object sourcePath options failureObserver
      let peerEvents ← finishParsed reporter "ULT5 failure" peer
      let events ← logSnapshot failureLog
      pure (outcome, peerEvents, events)
  match failureRun? with
  | none => pure ()
  | some (outcome, peerEvents, events) => do
      checkUp3FailureOutcome reporter "ULT5 failure" outcome
      checkUp3Peer reporter "ULT5 failure" peerEvents failureBytes
      let requests := requestRecords peerEvents
      reporter.check "ULT5 failure peer records carry the upload id marker"
        (requests.any fun request => queryValue? request "uploadId" == some "upload-up3" &&
          request.method == "DELETE" ||
          (request.method == "PUT" && queryValue? request "uploadId" == some "upload-up3"))
      reporter.check "ULT5 failure ABORT record carries the upload id marker"
        ((abortValues peerEvents).contains "upload-up3")
      let part2Ids := (requests.filter fun request =>
        queryValue? request "partNumber" == some "2").map fun request => request.id
      let markerErrors := (errorRecords peerEvents).filter fun record =>
        part2Ids.contains record.id && record.code == "InternalError" &&
          record.message == "internal failure"
      reporter.checkEq "ULT5 failure peer ERROR records carry both provider text markers"
        2 markerErrors.size
      checkNoMarkersInEvents reporter "ULT5 failure" events
      checkPositiveUploadContent reporter "ULT5 failure" events
        ["upload", "part", "failure", "service"]
      let root? ← checkStartComplete reporter "ULT5 failure" events none 0 2 1 none
      reporter.checkEq "ULT5 failure complete outcome"
        (some (Blob.Telemetry.Outcome.failure .service)) (completeOutcome? events)
      let attempts := attemptEvents events
      checkAttempts reporter "ULT5 failure" attempts none
        [{ kind := .part 1, attempt := 1, offset := 0, length := 5242880,
           outcome := .success, requestBytes := 5242880 },
         { kind := .part 2, attempt := 1, offset := 5242880, length := 1048576,
           outcome := .failure .service, requestBytes := 1048576 },
         { kind := .part 2, attempt := 2, offset := 5242880, length := 1048576,
           outcome := .failure .service, requestBytes := 1048576 }]
      match root? with
      | some root => checkAttemptTraces reporter "ULT5 failure" attempts root
      | none => reporter.fail "ULT5 failure root trace" "missing root"
      checkRetryObservation reporter "ULT5 failure" events none (.part 2) 1 2
        (.failure .service)
      checkUploadPayloads reporter "ULT5 failure" events attempts none
        [(.part 1, 1, 5242880), (.part 2, 1, 1048576), (.part 2, 2, 1048576)]

/-! ## ULT6 — Attempt spans parent HTTP lifecycles, create/complete/abort parent to the root,
and destinationRole reaches both seams -/

private def checkAllTransferRoles (reporter : Reporter) (label : String)
    (events : Array TransferEvent)
    (expectedRole : Option Http.Telemetry.DestinationRole) : IO Unit := do
  let starts := startEvents events
  let attempts := attemptEvents events
  let retries := retryEvents events
  let payloads := payloadEvents events
  let completes := completeEvents events
  reporter.check (label ++ " every start record carries the expected destinationRole")
    (starts.toList.all fun record => record.destinationRole == expectedRole)
  reporter.check (label ++ " every attempt record carries the expected destinationRole")
    (attempts.toList.all fun record => record.destinationRole == expectedRole)
  reporter.check (label ++ " every retry record carries the expected destinationRole")
    (retries.toList.all fun record => record.destinationRole == expectedRole)
  reporter.check (label ++ " every payload record carries the expected destinationRole")
    (payloads.toList.all fun record => record.destinationRole == expectedRole)
  reporter.check (label ++ " every complete record carries the expected destinationRole")
    (completes.toList.all fun record => record.destinationRole == expectedRole)

private def checkHttpPutLifecycles (reporter : Reporter) (label : String)
    (putGroups : List (Nat × List TelemetryRecord))
    (expected : List (Http.Telemetry.TraceContext × Nat))
    (expectedRole : Option Http.Telemetry.DestinationRole) : IO Unit := do
  reporter.checkEq (label ++ " PUT lifecycle count") expected.length putGroups.length
  let mut matched : List Http.Telemetry.TraceContext := []
  for group in putGroups do
    let records := group.2
    match records with
    | [] => reporter.fail (label ++ " PUT lifecycle has records") "empty lifecycle"
    | head :: _ =>
        let parent := head.parent
        match expected.findSome? (fun entry => if some (entry.1) == parent then some entry else none) with
        | none =>
            reporter.fail (label ++ " PUT lifecycle parent matches an attempt trace")
              s!"unexpected parent {reprStr parent}"
        | some (trace, code) =>
            matched := trace :: matched
            checkLifecycleRecords reporter (label ++ s!" PUT lifecycle span {trace.spanId}")
              records expectedRole (some .put) (some (some trace))
              (Http.Telemetry.Outcome.response { code := code })
  reporter.check (label ++ " each attempt trace parents exactly one PUT lifecycle")
    (matched.length == expected.length && matched.eraseDups.length == matched.length &&
      expected.all fun entry => matched.contains (entry.1))

private def checkUp3TransferLog (reporter : Reporter) (label : String)
    (events : Array TransferEvent)
    (expectedRole : Option Http.Telemetry.DestinationRole) :
    IO (Option Http.Telemetry.TraceContext) := do
  let root? ← checkStartComplete reporter label events expectedRole 0 2 1 none
  reporter.checkEq (label ++ " complete outcome")
    (some (Blob.Telemetry.Outcome.failure .service)) (completeOutcome? events)
  let attempts := attemptEvents events
  checkAttempts reporter label attempts expectedRole
    [{ kind := .part 1, attempt := 1, offset := 0, length := 5242880,
       outcome := .success, requestBytes := 5242880 },
     { kind := .part 2, attempt := 1, offset := 5242880, length := 1048576,
       outcome := .failure .service, requestBytes := 1048576 },
     { kind := .part 2, attempt := 2, offset := 5242880, length := 1048576,
       outcome := .failure .service, requestBytes := 1048576 }]
  match root? with
  | some root => checkAttemptTraces reporter label attempts root
  | none => reporter.fail (label ++ " root trace") "missing root"
  checkRetryObservation reporter label events expectedRole (.part 2) 1 2 (.failure .service)
  checkUploadPayloads reporter label events attempts expectedRole
    [(.part 1, 1, 5242880), (.part 2, 1, 1048576), (.part 2, 2, 1048576)]
  checkAllTransferRoles reporter label events expectedRole
  pure root?

private def checkUp2TransferLog (reporter : Reporter) (label : String)
    (events : Array TransferEvent)
    (expectedRole : Option Http.Telemetry.DestinationRole) :
    IO (Option Http.Telemetry.TraceContext) := do
  let root? ← checkStartComplete reporter label events expectedRole 0 2 1 (some 7340032)
  reporter.checkEq (label ++ " complete outcome")
    (some Blob.Telemetry.Outcome.success) (completeOutcome? events)
  let attempts := attemptEvents events
  checkAttempts reporter label attempts expectedRole
    [{ kind := .part 1, attempt := 1, offset := 0, length := 5242880,
       outcome := .success, requestBytes := 5242880 },
     { kind := .part 2, attempt := 1, offset := 5242880, length := 1048576,
       outcome := .failure .service, requestBytes := 1048576 },
     { kind := .part 2, attempt := 2, offset := 5242880, length := 1048576,
       outcome := .success, requestBytes := 1048576 }]
  match root? with
  | some root => checkAttemptTraces reporter label attempts root
  | none => reporter.fail (label ++ " root trace") "missing root"
  checkRetryObservation reporter label events expectedRole (.part 2) 1 2 (.failure .service)
  checkUploadPayloads reporter label events attempts expectedRole
    [(.part 1, 1, 5242880), (.part 2, 1, 1048576), (.part 2, 2, 1048576)]
  checkAllTransferRoles reporter label events expectedRole
  pure root?

private def checkUp1TransferLog (reporter : Reporter) (label : String)
    (events : Array TransferEvent)
    (expectedRole : Option Http.Telemetry.DestinationRole) :
    IO (Option Http.Telemetry.TraceContext) := do
  let root? ← checkStartComplete reporter label events expectedRole 0 1 0 (some 11)
  reporter.checkEq (label ++ " complete outcome")
    (some Blob.Telemetry.Outcome.success) (completeOutcome? events)
  let attempts := attemptEvents events
  checkAttempts reporter label attempts expectedRole
    [{ kind := .whole, attempt := 1, offset := 0, length := 11,
       outcome := .success, requestBytes := 11 }]
  match root? with
  | some root => checkAttemptTraces reporter label attempts root
  | none => reporter.fail (label ++ " root trace") "missing root"
  checkUploadPayloads reporter label events attempts expectedRole [(.whole, 1, 11)]
  checkAllTransferRoles reporter label events expectedRole
  pure root?

private def checkUlt6 (reporter : Reporter) (executable artifactDir : String) : IO Unit := do
  let role? := Http.Telemetry.DestinationRole.of? "storage.read"
  reporter.check "ULT6 fixture destination role storage.read is some" role?.isSome
  match role? with
  | none => pure ()
  | some role => do
      let object : Blob.S3.ObjectRef := { bucket := "bucket", key := "key" }
      let up2Options : Blob.Transfer.UploadOptions :=
        { partSize := 5242880, concurrency := 2, maxAttempts := 2, multipartThreshold := 0 }
      let up3Options : Blob.Transfer.UploadOptions :=
        { partSize := 5242880, concurrency := 1, maxAttempts := 2, multipartThreshold := 0 }
      let sixMiB := fixtureBytes 6291456

      -- Role-set failure run (up3)
      let httpLog1 ← logNew TelemetryRecord
      let transferLog1 ← logNew TransferEvent
      let transferObserver1 := recordingTransferObserver transferLog1
      let config1 : Pooled.Config :=
        { ({} : Pooled.Config) with
          maxConnections := 2
          telemetry := recordingObserver httpLog1
          destinationRole := some role }
      let run1? ← withSourceFile "ult6-1-source.bin" sixMiB fun _dir sourcePath => do
        withUploadRun reporter "ULT6 role-set" executable "up3" artifactDir 1 config1
            fun peer state => do
          let outcome ←
            runUploadWithObserver state object sourcePath up3Options transferObserver1
          let peerEvents ← finishParsed reporter "ULT6 role-set" peer
          let transferEvents ← logSnapshot transferLog1
          let httpRecords ← logSnapshot httpLog1
          pure (outcome, peerEvents, transferEvents, httpRecords)
      match run1? with
      | none => pure ()
      | some (outcome, peerEvents, events, httpRecords) => do
          let label := "ULT6 role-set"
          checkUp3FailureOutcome reporter label outcome
          checkUp3Peer reporter label peerEvents sixMiB
          let root? ← checkUp3TransferLog reporter label events (some role)
          match root? with
          | none => reporter.fail (label ++ " root trace") "missing root"
          | some root => do
              checkHttpLifecycleIds reporter label httpRecords
              let groups := lifecycleGroups httpRecords
              reporter.checkEq (label ++ " HTTP lifecycle count") 5 groups.length
              match groups with
              | [(createId, createRecords), (id1, g1), (id2, g2), (id3, g3), (lastId, lastRecords)] => do
                  checkLifecycleRecords reporter (label ++ " create lifecycle") createRecords
                    (some role) (some .post) (some (some root))
                    (Http.Telemetry.Outcome.response { code := 200 })
                  checkLifecycleRecords reporter (label ++ " abort lifecycle") lastRecords
                    (some role) (some .delete) (some (some root))
                    (Http.Telemetry.Outcome.response { code := 204 })
                  checkHttpLifecycleOrder reporter label httpRecords createId lastId [id1, id2, id3]
                  let attempts := (attemptEvents events).toList
                  match (attemptFor? attempts (.part 1) 1,
                        attemptFor? attempts (.part 2) 1,
                        attemptFor? attempts (.part 2) 2) with
                  | (some a1, some a2, some a3) =>
                      match (a1.trace, a2.trace, a3.trace) with
                      | (some t1, some t2, some t3) =>
                          checkHttpPutLifecycles reporter label [(id1, g1), (id2, g2), (id3, g3)]
                            [(t1, 200), (t2, 500), (t3, 500)] (some role)
                      | _ =>
                          reporter.fail (label ++ " attempt traces are some") "missing attempt trace"
                  | _ =>
                      reporter.fail (label ++ " three part attempts") "missing attempt event"
              | _ =>
                  reporter.fail (label ++ " five lifecycles: create, three PUTs, abort")
                    s!"got {groups.length} lifecycle groups"

      -- Role-set success run (up2)
      let httpLog2 ← logNew TelemetryRecord
      let transferLog2 ← logNew TransferEvent
      let transferObserver2 := recordingTransferObserver transferLog2
      let config2 : Pooled.Config :=
        { ({} : Pooled.Config) with
          maxConnections := 2
          telemetry := recordingObserver httpLog2
          destinationRole := some role }
      let run2? ← withSourceFile "ult6-2-source.bin" sixMiB fun _dir sourcePath => do
        withUploadRun reporter "ULT6 role-set up2" executable "up2" artifactDir 1 config2
            fun peer state => do
          let outcome ←
            runUploadWithObserver state object sourcePath up2Options transferObserver2
          let peerEvents ← finishParsed reporter "ULT6 role-set up2" peer
          let transferEvents ← logSnapshot transferLog2
          let httpRecords ← logSnapshot httpLog2
          pure (outcome, peerEvents, transferEvents, httpRecords)
      match run2? with
      | none => pure ()
      | some (outcome, peerEvents, events, httpRecords) => do
          let label := "ULT6 role-set up2"
          match outcome with
          | .ok (.ok result) =>
              reporter.checkEq (label ++ " result")
                ({ bytesRead := 6291456, partCount := 2, etag := none } :
                  Blob.Transfer.UploadResult) result
          | .ok (.error failure) =>
              reporter.fail (label ++ " result") s!"expected .ok, got .error {reprStr failure}"
          | .error harness =>
              reporter.fail (label ++ " result") s!"the upload harness failed: {harness}"
          checkUp2Peer reporter label peerEvents sixMiB
          let root? ← checkUp2TransferLog reporter label events (some role)
          match root? with
          | none => reporter.fail (label ++ " root trace") "missing root"
          | some root => do
              checkHttpLifecycleIds reporter label httpRecords
              let groups := lifecycleGroups httpRecords
              reporter.checkEq (label ++ " HTTP lifecycle count") 5 groups.length
              match groups with
              | [(createId, createRecords), (id1, g1), (id2, g2), (id3, g3), (lastId, lastRecords)] => do
                  checkLifecycleRecords reporter (label ++ " create lifecycle") createRecords
                    (some role) (some .post) (some (some root))
                    (Http.Telemetry.Outcome.response { code := 200 })
                  checkLifecycleRecords reporter (label ++ " complete lifecycle") lastRecords
                    (some role) (some .post) (some (some root))
                    (Http.Telemetry.Outcome.response { code := 200 })
                  checkHttpLifecycleOrder reporter label httpRecords createId lastId [id1, id2, id3]
                  let attempts := (attemptEvents events).toList
                  match (attemptFor? attempts (.part 1) 1,
                        attemptFor? attempts (.part 2) 1,
                        attemptFor? attempts (.part 2) 2) with
                  | (some a1, some a2, some a3) =>
                      match (a1.trace, a2.trace, a3.trace) with
                      | (some t1, some t2, some t3) =>
                          checkHttpPutLifecycles reporter label [(id1, g1), (id2, g2), (id3, g3)]
                            [(t1, 200), (t2, 503), (t3, 200)] (some role)
                      | _ =>
                          reporter.fail (label ++ " attempt traces are some") "missing attempt trace"
                  | _ =>
                      reporter.fail (label ++ " three part attempts") "missing attempt event"
              | _ =>
                  reporter.fail (label ++ " five lifecycles: create, three PUTs, complete")
                    s!"got {groups.length} lifecycle groups"

      -- Unset single-PUT control run (up1)
      let singleBytes := fixtureBytes 11
      let httpLog3 ← logNew TelemetryRecord
      let transferLog3 ← logNew TransferEvent
      let transferObserver3 := recordingTransferObserver transferLog3
      let config3 : Pooled.Config :=
        { ({} : Pooled.Config) with telemetry := recordingObserver httpLog3 }
      let run3? ← withSourceFile "ult6-3-source.bin" singleBytes fun _dir sourcePath => do
        withUploadRun reporter "ULT6 unset up1" executable "up1" artifactDir 1 config3
            fun peer state => do
          let outcome ←
            runUploadWithObserver state object sourcePath {} transferObserver3
          let peerEvents ← finishParsed reporter "ULT6 unset up1" peer
          let transferEvents ← logSnapshot transferLog3
          let httpRecords ← logSnapshot httpLog3
          pure (outcome, peerEvents, transferEvents, httpRecords)
      match run3? with
      | none => pure ()
      | some (outcome, peerEvents, events, httpRecords) => do
          let label := "ULT6 unset up1"
          let snapshot : UploadSnapshot := {
            result? := snapshotResult outcome
            failed := snapshotFailed outcome
            requests := requestRecords peerEvents
            endCounts := endCounts peerEvents }
          match snapshot.result? with
          | some result =>
              reporter.checkEq (label ++ " result")
                ({ bytesRead := 11, partCount := 1, etag := none } :
                  Blob.Transfer.UploadResult) result
          | none => reporter.fail (label ++ " result is ok") "no successful result"
          reporter.checkEq (label ++ " request count") 1 snapshot.requests.size
          let root? ← checkUp1TransferLog reporter label events none
          checkHttpLifecycleIds reporter label httpRecords
          let groups := lifecycleGroups httpRecords
          reporter.checkEq (label ++ " HTTP lifecycle count") 1 groups.length
          match (groups, root?) with
          | ([(_, lifecycle)], some _root) =>
              let attempts := (attemptEvents events).toList
              match attemptFor? attempts .whole 1 with
              | some wholeAttempt =>
                  match wholeAttempt.trace with
                  | some trace =>
                      checkLifecycleRecords reporter (label ++ " PUT lifecycle") lifecycle
                        none (some .put) (some (some trace))
                        (Http.Telemetry.Outcome.response { code := 200 })
                  | none => reporter.fail (label ++ " whole attempt trace") "missing trace"
              | none => reporter.fail (label ++ " whole attempt event") "missing event"
          | _ =>
              reporter.fail (label ++ " one lifecycle and root trace")
                s!"got {groups.length} lifecycle groups"

/-! ## Entry point -/

def run (args : List String) : IO UInt32 := do
  let (executable, artifactDir) ←
    match args with
    | [executable, artifactDir] => pure (executable, artifactDir)
    | _ => throw (IO.userError
      "usage: blob-transfer-leanin-upload-telemetry-check <peer-executable> <artifact-directory>")
  let reporter ← Reporter.new
  try checkUlt1 reporter executable artifactDir
  catch error => reporter.fail "ULT1 setup" (toString error)
  try checkUlt2 reporter executable artifactDir
  catch error => reporter.fail "ULT2 setup" (toString error)
  try checkUlt3 reporter executable artifactDir
  catch error => reporter.fail "ULT3 setup" (toString error)
  try checkUlt4 reporter executable artifactDir
  catch error => reporter.fail "ULT4 setup" (toString error)
  try checkUlt5 reporter executable artifactDir
  catch error => reporter.fail "ULT5 setup" (toString error)
  try checkUlt6 reporter executable artifactDir
  catch error => reporter.fail "ULT6 setup" (toString error)
  let failures ← reporter.failures.get
  let total ← reporter.total.get
  if failures == 0 then
    IO.println s!"{total} checks passed"
    pure 0
  else do
    IO.println s!"{failures} of {total} checks failed"
    pure 1

end BlobTransferLeaninUploadTelemetryCheck

def main (args : List String) : IO UInt32 :=
  BlobTransferLeaninUploadTelemetryCheck.run args
