/-
  The LeanIn concurrent upload loopback contracts (UP1–UP5).

  A downstream consumer imports `BlobTransferLeanin.Upload`, `BlobTransferLeanin`,
  `BlobTransportLeanin`, and `Blob.Transfer`, builds a signed client with a fixed SigV4 clock
  and fixed credentials, opens a `Pooled` with `Blob.Transport.Leanin.Pooled.create executor
  config controls` over a fresh executor whose carriers are started for every worker, and drives
  `planUpload` / `uploadFile` from the unpinned caller against a scripted loopback S3-like peer
  (`peer.c`) bound only to `127.0.0.1` on an ephemeral port; no carrier loop or owner-thread
  driving is used.

  * UP1: a single streaming PUT of a 1.5 MiB file (and a zero-byte file) sends
    `UNSIGNED-PAYLOAD`, the exact `Content-Length`, and the exact source bytes, returning
    `(bytesRead = length, partCount = 1, etag = none)` with no multipart request.
  * UP2: a 6 MiB multipart upload with two parts and concurrency two overlaps both UploadPart
    requests (`MAX_CONCURRENT >= 2`), retries the throttled second part once with a fresh
    cursor and the same exact body, completes with the peer's ETags in ascending part order, and
    records no abort.
  * UP3: a part failing with a retryable 500 on both attempts aborts the upload once with the
    peer-returned upload id, sends no completion, and returns a part-scoped typed failure
    carrying part 2's number and range plus the peer's typed service failure, with no secret,
    path, URL, upload id, or header value in its formatted text.
  * UP4: invalid options return typed `.options` refusals (with missing-file validation ordering)
    and a refused multipart plan returns the typed `.uploadPlan` refusal, before any request,
    while an affirmative control upload in the same run records its one PUT, so the peer
    detector is shown recording requests.
  * UP5: a 6 MiB multipart upload from an unpinned caller over a two-worker default `Pooled`
    (one connection per worker) overlaps both UploadPart requests on distinct worker lanes
    (`MAX_CONCURRENT >= 2`), sends each part once with the exact body, completes with the
    peer's ETags in ascending part order, and records no abort.

  The peer's structured stdout records are parsed and bound to scenario values: request
  method/path/query/headers, captured body bytes compared to the fixture file and its planned
  slices, ETags compared to the completion document, the upload id bound from the create
  response to part, abort, and completion queries, and error codes/messages bound to the typed
  failure. Peer stdout line reads and the peer's concurrency gate use finite watchdogs only; no
  assertion depends on elapsed time.
-/
import Blob.Transfer
import Blob.S3
import Blob.S3.Multipart
import Blob.Xml
import BlobTransportLeanin
import BlobTransferLeanin
import BlobTransferLeanin.Upload
import LeanIn.FS.File
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Blocking
import LeanIn.Runtime.Clock
import LeanIn.Runtime.Io
import LeanIn.Runtime.Leaf
import LeanIn.Sched.Executor
import LeanIn.Task.Error

open Blob
open Blob.Transport.Leanin
open Blob.Transfer.Leanin

namespace BlobTransferLeaninUploadContract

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

/-- Deterministic non-periodic byte pattern of the requested length. -/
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

private def checkAbsent (reporter : Reporter) (label token text : String) : IO Unit :=
  if token.isEmpty then
    reporter.fail label "the forbidden token was empty"
  else
    let loweredText := text.toLower
    let loweredToken := token.toLower
    if (loweredText.splitOn loweredToken).length > 1 then
      reporter.fail label s!"the text contains the forbidden value {repr token}"
    else
      reporter.pass label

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

/-- Ask the peer for an `END` record and read the peer's output through it. The record count
refers to every request the peer handled, so a reader sees all records without a timing
assumption. -/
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
deriving Repr, Inhabited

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

private def maxConcurrentValues (events : Array PeerEvent) : Array Nat :=
  events.filterMap fun event =>
    match event with
    | .maxConcurrent n => some n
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

/-! ## Shared pooled runtime and upload execution -/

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

/-- Run `body` with a fresh pool over its own executor whose carriers are started for every
worker, and a fresh temporary `FileEnv`; close the pool while the carriers still run, then stop
and join the carriers and shut down the blocking pool. A pool create error is a case failure; a
pool close failure is reported. -/
private def withSharedEnvSetup (reporter : Reporter) (label : String) (port : Nat)
    (workers : Nat) (config : Pooled.Config)
    (body : SharedEnv → IO Unit) : IO Unit := do
  let blockPoolRef ← IO.mkRef (none : Option LeanIn.Runtime.BlockingPool)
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
              body { pooled := pooled
                     client := uploadClientAt port
                     env := env }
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

private def withSharedEnv (reporter : Reporter) (label : String) (port : Nat)
    (body : SharedEnv → IO Unit) : IO Unit :=
  withSharedEnvSetup reporter label port 1 {} body

/-- Run one upload from the unpinned caller; a thrown IO error is reported to the result
helper as a harness failure. -/
private def runUpload (state : SharedEnv) (object : Blob.S3.ObjectRef)
    (source : String) (options : Blob.Transfer.UploadOptions) :
    IO (Except String (Except Blob.Transfer.Failure Blob.Transfer.UploadResult)) := do
  try
    pure (.ok (← runPooled state.pooled
      (uploadFile state.client state.env object source options)))
  catch error => pure (.error (toString error))

/-! ## Result helpers -/

private def expectUploadOk (reporter : Reporter) (label : String)
    (result : Except String (Except Blob.Transfer.Failure Blob.Transfer.UploadResult)) :
    IO (Option Blob.Transfer.UploadResult) :=
  match result with
  | .error harness => do
      reporter.fail label s!"the upload harness failed: {harness}"
      pure none
  | .ok (.error failure) => do
      reporter.fail label s!"expected .ok, got .error {reprStr failure}"
      pure none
  | .ok (.ok value) => do
      reporter.pass (label ++ ": returned .ok")
      pure (some value)

private def expectUploadFailure (reporter : Reporter) (label : String)
    (result : Except String (Except Blob.Transfer.Failure Blob.Transfer.UploadResult)) :
    IO (Option Blob.Transfer.Failure) :=
  match result with
  | .error harness => do
      reporter.fail label s!"the upload harness failed: {harness}"
      pure none
  | .ok (.ok value) => do
      reporter.fail label s!"expected .error, got .ok {repr value}"
      pure none
  | .ok (.error failure) => do
      reporter.pass (label ++ ": returned .error")
      pure (some failure)

private def expectOptionsFailure {α : Type} (reporter : Reporter) (label detail : String)
    (result : Except Blob.Transfer.Failure α) : IO Unit :=
  match result with
  | .error (.options actual) =>
      reporter.checkEq s!"{label}: options detail" detail actual
  | .error failure =>
      reporter.fail s!"{label}: options refusal"
        s!"expected .error (.options {repr detail}), got {reprStr failure}"
  | .ok _ =>
      reporter.fail s!"{label}: options refusal"
        s!"expected .error (.options {repr detail}), got a success"

private def expectUploadOptionsFailure (reporter : Reporter) (label detail : String)
    (result : Except String (Except Blob.Transfer.Failure Blob.Transfer.UploadResult)) :
    IO Unit :=
  match result with
  | .error harness => reporter.fail label s!"the upload harness failed: {harness}"
  | .ok outcome => expectOptionsFailure reporter label detail outcome

private def expectFailureRepr {α : Type} (reporter : Reporter) (label expected : String)
    (result : Except Blob.Transfer.Failure α) : IO Unit :=
  match result with
  | .error failure =>
      reporter.checkEq s!"{label}: failure representation" expected (reprStr failure)
  | .ok _ =>
      reporter.fail s!"{label}: failure representation"
        s!"expected .error with representation {repr expected}, got a success"

private def expectUploadFailureRepr (reporter : Reporter) (label expected : String)
    (result : Except String (Except Blob.Transfer.Failure Blob.Transfer.UploadResult)) :
    IO Unit :=
  match result with
  | .error harness => reporter.fail label s!"the upload harness failed: {harness}"
  | .ok outcome => expectFailureRepr reporter label expected outcome

private def checkPartRequest (reporter : Reporter) (label : String)
    (events : Array PeerEvent) (uploadId expectedLength : String) (record : RequestRecord)
    (expectedBody : ByteArray) : IO Unit := do
  reporter.checkEq s!"{label}: unsigned payload" "UNSIGNED-PAYLOAD" record.sha256
  reporter.checkEq s!"{label}: content length" expectedLength record.contentLength
  reporter.checkEq s!"{label}: bound upload id" (some uploadId)
    (queryValue? record "uploadId")
  match ← loadCapturedBody reporter label events record.id with
  | some body => checkBytesEq reporter s!"{label}: body" expectedBody body
  | none => pure ()

private def checkEndRecord (reporter : Reporter) (label : String)
    (events : Array PeerEvent) (requestCount : Nat) : IO Unit := do
  let ends := endCounts events
  reporter.checkEq s!"{label}: one END record" 1 ends.size
  reporter.checkEq s!"{label}: END request count" (some requestCount) (ends[0]?)

/-! ## UP1 — single streaming PUT route -/

private def checkUp1 (reporter : Reporter) (executable artifactDir : String) : IO Unit := do
  let dir ← IO.FS.createTempDir
  try
    let sourceSize := 1048576 + 524288
    let sourceBytes := fixtureBytes sourceSize
    let sourceFile := dir / "up1-source.bin"
    let emptyFile := dir / "up1-empty.bin"
    IO.FS.writeBinFile sourceFile sourceBytes
    IO.FS.writeBinFile emptyFile ByteArray.empty
    withPeer reporter "UP1 peer" executable "up1" artifactDir fun peer => do
      withSharedEnv reporter "UP1 shared pool" peer.port fun state => do
        let object : Blob.S3.ObjectRef := { bucket := "bucket", key := "key" }
        let first ← runUpload state object sourceFile.toString {}
        match ← expectUploadOk reporter "UP1 single PUT" first with
        | none => pure ()
        | some value =>
            reporter.checkEq "UP1 single PUT result"
              ({ bytesRead := sourceSize, partCount := 1, etag := none } :
                Blob.Transfer.UploadResult) value
        let second ← runUpload state object emptyFile.toString {}
        match ← expectUploadOk reporter "UP1 zero-byte PUT" second with
        | none => pure ()
        | some value =>
            reporter.checkEq "UP1 zero-byte PUT result"
              ({ bytesRead := 0, partCount := 1, etag := none } :
                Blob.Transfer.UploadResult) value
        let lines ← finishPeer reporter "UP1 peer records" peer
        match parseEvents lines with
        | .error detail => reporter.fail "UP1 peer records parse" detail
        | .ok events =>
            let requests := requestRecords events
            reporter.checkEq "UP1 exactly two requests recorded" 2 requests.size
            checkEndRecord reporter "UP1 peer" events requests.size
            reporter.check "UP1 only PUT /bucket/key without query"
              (requests.all fun request =>
                request.method == "PUT" && request.path == "/bucket/key" &&
                  request.query.isEmpty)
            let sorted := requests.qsort fun left right => left.id < right.id
            match sorted[0]?, sorted[1]? with
            | some firstRequest, some secondRequest =>
                reporter.checkEq "UP1 first request method" "PUT" firstRequest.method
                reporter.checkEq "UP1 first request path" "/bucket/key" firstRequest.path
                reporter.checkEq "UP1 first request query"
                  (#[] : Array (String × String)) firstRequest.query
                reporter.checkEq "UP1 first request unsigned payload"
                  "UNSIGNED-PAYLOAD" firstRequest.sha256
                reporter.checkEq "UP1 first request content length"
                  "1572864" firstRequest.contentLength
                reporter.checkEq "UP1 second request method" "PUT" secondRequest.method
                reporter.checkEq "UP1 second request path" "/bucket/key" secondRequest.path
                reporter.checkEq "UP1 second request query"
                  (#[] : Array (String × String)) secondRequest.query
                reporter.checkEq "UP1 second request unsigned payload"
                  "UNSIGNED-PAYLOAD" secondRequest.sha256
                reporter.checkEq "UP1 second request content length"
                  "0" secondRequest.contentLength
                match ← loadCapturedBody reporter "UP1 first request" events firstRequest.id with
                | some body =>
                    checkBytesEq reporter "UP1 first request body equals the source file"
                      sourceBytes body
                | none => pure ()
                match ← loadCapturedBody reporter "UP1 zero-byte request" events
                    secondRequest.id with
                | some body =>
                    checkBytesEq reporter "UP1 zero-byte request body is empty"
                      ByteArray.empty body
                | none => pure ()
            | _, _ =>
                reporter.fail "UP1 two PUT requests present"
                  "fewer than two requests were recorded"
  finally
    try IO.FS.removeDirAll dir catch _ => pure ()

/-! ## UP2 — multipart concurrent upload, retry, and completion -/

private def checkUp2 (reporter : Reporter) (executable artifactDir : String) : IO Unit := do
  let dir ← IO.FS.createTempDir
  try
    let totalSize := 6 * 1024 * 1024
    let partSize := 5 * 1024 * 1024
    let firstPartLength := partSize
    let secondPartLength := totalSize - partSize
    let sourceBytes := fixtureBytes totalSize
    let firstSlice := sourceBytes.extract 0 firstPartLength
    let secondSlice := sourceBytes.extract partSize totalSize
    let sourceFile := dir / "up2-source.bin"
    IO.FS.writeBinFile sourceFile sourceBytes
    let options : Blob.Transfer.UploadOptions :=
      { partSize := partSize, concurrency := 2, maxAttempts := 2, multipartThreshold := 0 }
    withPeer reporter "UP2 peer" executable "up2" artifactDir fun peer => do
      withSharedEnvSetup reporter "UP2 shared pool" peer.port 1 { maxConnections := 2 }
          fun state => do
        let object : Blob.S3.ObjectRef := { bucket := "bucket", key := "key" }
        let result ← runUpload state object sourceFile.toString options
        let lines ← finishPeer reporter "UP2 peer records" peer
        match parseEvents lines with
        | .error detail => reporter.fail "UP2 peer records parse" detail
        | .ok events =>
            let requests := requestRecords events
            let creates := requests.filter fun request =>
              request.method == "POST" && request.path == "/bucket/key" &&
                sortQuery request.query == sortQuery #[("uploads", "")]
            reporter.checkEq "UP2 exactly one create request" 1 creates.size
            let uploadIds := uploadIdRecords events
            let uploadId? :=
              match creates[0]? with
              | some create =>
                  uploadIds.findSome? fun pair =>
                    if pair.1 == create.id then some pair.2 else none
              | none => none
            reporter.checkEq "UP2 create returned upload identifier"
              (some "upload-up2") uploadId?
            let uploadId := uploadId?.getD ""
            let partRequests := requests.filter fun request =>
              request.method == "PUT" && request.path == "/bucket/key" &&
                (queryValue? request "partNumber").isSome &&
                (queryValue? request "uploadId").isSome
            let part1 := (partRequests.filter fun request =>
              queryValue? request "partNumber" == some "1").qsort
                fun left right => left.id < right.id
            let part2 := (partRequests.filter fun request =>
              queryValue? request "partNumber" == some "2").qsort
                fun left right => left.id < right.id
            reporter.checkEq "UP2 part 1 request count" 1 part1.size
            reporter.checkEq "UP2 part 2 attempt count" 2 part2.size
            for (record, attemptLabel) in part1.map (fun request => (request, "UP2 part 1")) do
              checkPartRequest reporter attemptLabel events uploadId
                (toString firstPartLength) record firstSlice
            for index in List.range part2.size do
              let record := part2[index]!
              checkPartRequest reporter s!"UP2 part 2 attempt {index + 1}" events uploadId
                (toString secondPartLength) record secondSlice
            let maxima := maxConcurrentValues events
            let maxValue := maxima.foldl max 0
            if maxValue >= 2 then
              reporter.pass "UP2 both UploadPart requests overlap concurrently (MAX_CONCURRENT >= 2)"
            else
              reporter.fail "UP2 both UploadPart requests overlap concurrently (MAX_CONCURRENT >= 2)"
                s!"MAX_CONCURRENT was {maxValue} over {maxima.size} records"
            let etags := etagRecords events
            let etag1? := etags.findSome? fun record =>
              if record.partNumber == 1 then some record else none
            let etag2? := etags.findSome? fun record =>
              if record.partNumber == 2 then some record else none
            match etag1?, part1[0]? with
            | some record, some request =>
                reporter.checkEq "UP2 part 1 ETag names the part 1 request"
                  request.id record.id
                reporter.checkEq "UP2 part 1 ETag value" "\"etag-1\"" record.etag
            | _, _ =>
                reporter.fail "UP2 part 1 ETag record"
                  "no ETag record for part 1 or no part 1 request"
            match etag2?, part2[1]? with
            | some record, some request =>
                reporter.checkEq "UP2 part 2 ETag names the retry request"
                  request.id record.id
                reporter.checkEq "UP2 part 2 ETag value" "\"etag-2\"" record.etag
            | _, _ =>
                reporter.fail "UP2 part 2 ETag record"
                  "no ETag record for part 2 or no retry request"
            let completes := requests.filter fun request =>
              request.method == "POST" && request.path == "/bucket/key" &&
                sortQuery request.query == sortQuery #[("uploadId", uploadId)]
            reporter.checkEq "UP2 exactly one completion request" 1 completes.size
            match completes[0]? with
            | some complete =>
                reporter.checkEq "UP2 completion query binds the create upload id"
                  (some uploadId) (queryValue? complete "uploadId")
                match ← loadCapturedBody reporter "UP2 completion" events complete.id with
                | none => pure ()
                | some body =>
                    match completionParts body with
                    | .error detail => reporter.fail "UP2 completion document parses" detail
                    | .ok (root, parts) => do
                        reporter.checkEq "UP2 completion document root"
                          "CompleteMultipartUpload" root
                        let expectedParts : Array (Nat × String) :=
                          match etag1?, etag2? with
                          | some first, some second => #[(1, first.etag), (2, second.etag)]
                          | _, _ => #[]
                        reporter.checkEq "UP2 completion parts bind the peer ETags in order"
                          expectedParts parts
                        reporter.checkEq "UP2 completion part numbers ascend"
                          (#[1, 2] : Array Nat) (parts.map fun part => part.1)
            | none =>
                reporter.fail "UP2 completion request captured"
                  "no completion request was recorded"
            let abortRequests := requests.filter fun request => request.method == "DELETE"
            reporter.checkEq "UP2 no abort request" 0 abortRequests.size
            reporter.checkEq "UP2 no ABORT peer record" 0 (abortValues events).size
            reporter.checkEq "UP2 total request count" 5 requests.size
            checkEndRecord reporter "UP2 peer" events requests.size
        match ← expectUploadOk reporter "UP2 multipart upload" result with
        | none => pure ()
        | some value =>
            reporter.checkEq "UP2 multipart result"
              ({ bytesRead := totalSize, partCount := 2, etag := none } :
                Blob.Transfer.UploadResult) value
  finally
    try IO.FS.removeDirAll dir catch _ => pure ()

/-! ## UP3 — abort on part failure with typed error -/

private def checkUp3 (reporter : Reporter) (executable artifactDir : String) : IO Unit := do
  let dir ← IO.FS.createTempDir
  try
    let totalSize := 6 * 1024 * 1024
    let partSize := 5 * 1024 * 1024
    let firstPartLength := partSize
    let secondPartLength := totalSize - partSize
    let sourceBytes := fixtureBytes totalSize
    let firstSlice := sourceBytes.extract 0 firstPartLength
    let secondSlice := sourceBytes.extract partSize totalSize
    let sourceFile := dir / "up3-source.bin"
    let sourcePath := sourceFile.toString
    IO.FS.writeBinFile sourceFile sourceBytes
    let options : Blob.Transfer.UploadOptions :=
      { partSize := partSize, concurrency := 2, maxAttempts := 2, multipartThreshold := 0 }
    withPeer reporter "UP3 peer" executable "up3" artifactDir fun peer => do
      withSharedEnvSetup reporter "UP3 shared pool" peer.port 1 { maxConnections := 2 }
          fun state => do
        let object : Blob.S3.ObjectRef := { bucket := "bucket", key := "key" }
        let result ← runUpload state object sourcePath options
        let lines ← finishPeer reporter "UP3 peer records" peer
        match parseEvents lines with
        | .error detail => reporter.fail "UP3 peer records parse" detail
        | .ok events =>
            let requests := requestRecords events
            let creates := requests.filter fun request =>
              request.method == "POST" && request.path == "/bucket/key" &&
                sortQuery request.query == sortQuery #[("uploads", "")]
            reporter.checkEq "UP3 exactly one create request" 1 creates.size
            let uploadIds := uploadIdRecords events
            let uploadId? :=
              match creates[0]? with
              | some create =>
                  uploadIds.findSome? fun pair =>
                    if pair.1 == create.id then some pair.2 else none
              | none => none
            reporter.checkEq "UP3 create returned upload identifier"
              (some "upload-up3") uploadId?
            let uploadId := uploadId?.getD ""
            let partRequests := requests.filter fun request =>
              request.method == "PUT" && request.path == "/bucket/key" &&
                (queryValue? request "partNumber").isSome &&
                (queryValue? request "uploadId").isSome
            let part1 := (partRequests.filter fun request =>
              queryValue? request "partNumber" == some "1").qsort
                fun left right => left.id < right.id
            let part2 := (partRequests.filter fun request =>
              queryValue? request "partNumber" == some "2").qsort
                fun left right => left.id < right.id
            reporter.checkEq "UP3 part 1 request count" 1 part1.size
            reporter.checkEq "UP3 part 2 attempt count" 2 part2.size
            for record in part1 do
              checkPartRequest reporter "UP3 part 1" events uploadId
                (toString firstPartLength) record firstSlice
            for index in List.range part2.size do
              let record := part2[index]!
              checkPartRequest reporter s!"UP3 part 2 attempt {index + 1}" events uploadId
                (toString secondPartLength) record secondSlice
            let etags := etagRecords events
            match etags.findSome? (fun record =>
              if record.partNumber == 1 then some record else none), part1[0]? with
            | some record, some request =>
                reporter.checkEq "UP3 part 1 ETag names the part 1 request"
                  request.id record.id
                reporter.checkEq "UP3 part 1 ETag value" "\"etag-ok\"" record.etag
            | _, _ =>
                reporter.fail "UP3 part 1 ETag record"
                  "no ETag record for part 1 or no part 1 request"
            let errors := errorRecords events
            let part2Ids := part2.map fun request => request.id
            let part2Errors := errors.filter fun record => part2Ids.contains record.id
            reporter.checkEq "UP3 peer recorded two part 2 error documents"
              2 part2Errors.size
            reporter.check "UP3 peer error documents carry InternalError"
              (part2Errors.all fun record => record.code == "InternalError")
            reporter.check "UP3 peer error documents carry internal failure"
              (part2Errors.all fun record => record.message == "internal failure")
            let abortRequests := requests.filter fun request => request.method == "DELETE"
            reporter.checkEq "UP3 exactly one abort request" 1 abortRequests.size
            match abortRequests[0]? with
            | some abortRequest =>
                reporter.checkEq "UP3 abort path" "/bucket/key" abortRequest.path
                reporter.checkEq "UP3 abort query"
                  (sortQuery #[("uploadId", uploadId)]) (sortQuery abortRequest.query)
                reporter.checkEq "UP3 abort binds the create upload id"
                  (some uploadId) (queryValue? abortRequest "uploadId")
                match ← loadCapturedBody reporter "UP3 abort" events abortRequest.id with
                | some body =>
                    checkBytesEq reporter "UP3 abort body is empty" ByteArray.empty body
                | none => pure ()
            | none =>
                reporter.fail "UP3 abort request captured"
                  "no abort request was recorded"
            let aborts := abortValues events
            reporter.checkEq "UP3 exactly one ABORT peer record" 1 aborts.size
            reporter.checkEq "UP3 ABORT peer record binds the create upload id"
              (some uploadId) (aborts[0]?)
            let completes := requests.filter fun request =>
              request.method == "POST" && request.path == "/bucket/key" &&
                (queryValue? request "uploadId").isSome
            reporter.checkEq "UP3 no completion request" 0 completes.size
            reporter.checkEq "UP3 total request count" 5 requests.size
            checkEndRecord reporter "UP3 peer" events requests.size
            match ← expectUploadFailure reporter "UP3 part failure" result with
            | none => pure ()
            | some failure =>
                let text := reprStr failure
                match part2Errors[0]? with
                | some peerError => do
                    let expected :=
                      "Blob.Transfer.Failure.part\n  { partNumber := 2,\n    offset := 5242880,\n    length := 1048576,\n    failure := Blob.Transfer.Failure.object\n                 (Blob.S3.Object.Failure.service\n                   { class := Blob.S3.Error.ResponseClass.retryable,\n                     code := \"" ++ peerError.code ++ "\",\n                     message := \"" ++ peerError.message ++ "\" }) }"
                    reporter.checkEq "UP3 returned failure is the part-scoped typed failure"
                      expected text
                | none =>
                    reporter.fail "UP3 typed error binds a peer document"
                      "no peer error document was recorded for the failing part"
                checkAbsent reporter "UP3 error text omits the source path" sourcePath text
                checkAbsent reporter "UP3 error text omits the upload id" uploadId text
                checkAbsent reporter "UP3 error text omits the access key id"
                  "AKIDEXAMPLE" text
                checkAbsent reporter "UP3 error text omits the secret access key"
                  "contract-secret-value" text
                checkAbsent reporter "UP3 error text omits the peer host" "127.0.0.1" text
                checkAbsent reporter "UP3 error text omits the URL scheme" "http://" text
                checkAbsent reporter "UP3 error text omits the payload header value"
                  "UNSIGNED-PAYLOAD" text
                checkAbsent reporter "UP3 error text omits the authorization header"
                  "Authorization" text
  finally
    try IO.FS.removeDirAll dir catch _ => pure ()

/-! ## UP4 — option and plan refusal before effects -/

private def checkUp4 (reporter : Reporter) (executable artifactDir : String) : IO Unit := do
  let dir ← IO.FS.createTempDir
  try
    let totalSize := 6 * 1024 * 1024
    let bigBytes := fixtureBytes totalSize
    let bigFile := dir / "up4-6mib.bin"
    IO.FS.writeBinFile bigFile bigBytes
    let smallBytes := fixtureBytes 32
    let smallFile := dir / "up4-small.bin"
    IO.FS.writeBinFile smallFile smallBytes
    let missingPath := (dir / "up4-missing.bin").toString
    withPeer reporter "UP4 peer" executable "up4" artifactDir fun peer => do
      withSharedEnv reporter "UP4 shared pool" peer.port fun state => do
        let object : Blob.S3.ObjectRef := { bucket := "bucket", key := "key" }
        let zeroPart : Blob.Transfer.UploadOptions :=
          { partSize := 0, concurrency := 2, maxAttempts := 2, multipartThreshold := 0 }
        let zeroConcurrency : Blob.Transfer.UploadOptions :=
          { partSize := 5 * 1024 * 1024, concurrency := 0, maxAttempts := 2,
            multipartThreshold := 0 }
        let zeroAttempts : Blob.Transfer.UploadOptions :=
          { partSize := 5 * 1024 * 1024, concurrency := 2, maxAttempts := 0,
            multipartThreshold := 0 }
        let allZero : Blob.Transfer.UploadOptions :=
          { partSize := 0, concurrency := 0, maxAttempts := 0, multipartThreshold := 0 }
        let planRefuse : Blob.Transfer.UploadOptions :=
          { partSize := 4 * 1024 * 1024, concurrency := 2, maxAttempts := 2,
            multipartThreshold := 0 }
        expectOptionsFailure reporter "UP4 plan zero partSize"
          "partSize must be positive" (planUpload 1024 zeroPart)
        expectUploadOptionsFailure reporter "UP4 upload zero partSize (missing file)"
          "partSize must be positive"
          (← runUpload state object missingPath zeroPart)
        expectOptionsFailure reporter "UP4 plan all zero fields"
          "partSize must be positive" (planUpload 1024 allZero)
        expectOptionsFailure reporter "UP4 plan zero concurrency"
          "concurrency must be positive" (planUpload 1024 zeroConcurrency)
        expectUploadOptionsFailure reporter "UP4 upload zero concurrency (missing file)"
          "concurrency must be positive"
          (← runUpload state object missingPath zeroConcurrency)
        expectOptionsFailure reporter "UP4 plan zero maxAttempts"
          "maxAttempts must be positive" (planUpload 1024 zeroAttempts)
        expectUploadOptionsFailure reporter "UP4 upload zero maxAttempts (missing file)"
          "maxAttempts must be positive"
          (← runUpload state object missingPath zeroAttempts)
        let planRefusalRepr :=
          "Blob.Transfer.Failure.uploadPlan (Blob.Transfer.UploadPlanError.partSizeTooSmall 4194304)"
        expectFailureRepr reporter "UP4 plan partSizeTooSmall" planRefusalRepr
          (planUpload totalSize planRefuse)
        expectUploadFailureRepr reporter "UP4 upload partSizeTooSmall" planRefusalRepr
          (← runUpload state object bigFile.toString planRefuse)
        let control ← runUpload state object smallFile.toString {}
        match ← expectUploadOk reporter "UP4 affirmative control upload" control with
        | none => pure ()
        | some value =>
            reporter.checkEq "UP4 affirmative control result"
              ({ bytesRead := 32, partCount := 1, etag := none } :
                Blob.Transfer.UploadResult) value
        let lines ← finishPeer reporter "UP4 peer records" peer
        match parseEvents lines with
        | .error detail => reporter.fail "UP4 peer records parse" detail
        | .ok events =>
            let requests := requestRecords events
            reporter.checkEq "UP4 peer recorded zero requests for the refusals"
              1 requests.size
            checkEndRecord reporter "UP4 peer" events requests.size
            match requests[0]? with
            | some request =>
                reporter.checkEq "UP4 affirmative control method" "PUT" request.method
                reporter.checkEq "UP4 affirmative control path" "/bucket/key" request.path
                reporter.checkEq "UP4 affirmative control query"
                  (#[] : Array (String × String)) request.query
                reporter.checkEq "UP4 affirmative control unsigned payload"
                  "UNSIGNED-PAYLOAD" request.sha256
                reporter.checkEq "UP4 affirmative control content length"
                  "32" request.contentLength
                match ← loadCapturedBody reporter "UP4 affirmative control" events
                    request.id with
                | some body =>
                    checkBytesEq reporter "UP4 affirmative control body" smallBytes body
                | none => pure ()
            | none =>
                reporter.fail "UP4 affirmative control PUT request"
                  "no request was recorded"
  finally
    try IO.FS.removeDirAll dir catch _ => pure ()

/-! ## UP5 — multipart upload from an unpinned caller over the default pooled transport -/

private def checkUp5 (reporter : Reporter) (executable artifactDir : String) : IO Unit := do
  let dir ← IO.FS.createTempDir
  try
    let totalSize := 6 * 1024 * 1024
    let partSize := 5 * 1024 * 1024
    let firstPartLength := partSize
    let secondPartLength := totalSize - partSize
    let sourceBytes := fixtureBytes totalSize
    let firstSlice := sourceBytes.extract 0 firstPartLength
    let secondSlice := sourceBytes.extract partSize totalSize
    let sourceFile := dir / "up5-source.bin"
    IO.FS.writeBinFile sourceFile sourceBytes
    let options : Blob.Transfer.UploadOptions :=
      { partSize := partSize, concurrency := 2, maxAttempts := 1, multipartThreshold := 0 }
    withPeer reporter "UP5 peer" executable "up5" artifactDir fun peer => do
      withSharedEnvSetup reporter "UP5 shared pool" peer.port 2 {} fun state => do
        let object : Blob.S3.ObjectRef := { bucket := "bucket", key := "key" }
        let result ← runUpload state object sourceFile.toString options
        let lines ← finishPeer reporter "UP5 peer records" peer
        match parseEvents lines with
        | .error detail => reporter.fail "UP5 peer records parse" detail
        | .ok events =>
            let requests := requestRecords events
            let creates := requests.filter fun request =>
              request.method == "POST" && request.path == "/bucket/key" &&
                sortQuery request.query == sortQuery #[("uploads", "")]
            reporter.checkEq "UP5 exactly one create request" 1 creates.size
            let uploadIds := uploadIdRecords events
            let uploadId? :=
              match creates[0]? with
              | some create =>
                  uploadIds.findSome? fun pair =>
                    if pair.1 == create.id then some pair.2 else none
              | none => none
            reporter.checkEq "UP5 create returned upload identifier"
              (some "upload-up5") uploadId?
            let uploadId := uploadId?.getD ""
            let partRequests := requests.filter fun request =>
              request.method == "PUT" && request.path == "/bucket/key" &&
                (queryValue? request "partNumber").isSome &&
                (queryValue? request "uploadId").isSome
            let part1 := (partRequests.filter fun request =>
              queryValue? request "partNumber" == some "1").qsort
                fun left right => left.id < right.id
            let part2 := (partRequests.filter fun request =>
              queryValue? request "partNumber" == some "2").qsort
                fun left right => left.id < right.id
            reporter.checkEq "UP5 part 1 request count" 1 part1.size
            reporter.checkEq "UP5 part 2 request count" 1 part2.size
            for record in part1 do
              checkPartRequest reporter "UP5 part 1" events uploadId
                (toString firstPartLength) record firstSlice
            for record in part2 do
              checkPartRequest reporter "UP5 part 2" events uploadId
                (toString secondPartLength) record secondSlice
            let maxima := maxConcurrentValues events
            let maxValue := maxima.foldl max 0
            if maxValue >= 2 then
              reporter.pass "UP5 both UploadPart requests overlap concurrently (MAX_CONCURRENT >= 2)"
            else
              reporter.fail "UP5 both UploadPart requests overlap concurrently (MAX_CONCURRENT >= 2)"
                s!"MAX_CONCURRENT was {maxValue} over {maxima.size} records"
            let etags := etagRecords events
            let etag1? := etags.findSome? fun record =>
              if record.partNumber == 1 then some record else none
            let etag2? := etags.findSome? fun record =>
              if record.partNumber == 2 then some record else none
            match etag1?, part1[0]? with
            | some record, some request =>
                reporter.checkEq "UP5 part 1 ETag names the part 1 request"
                  request.id record.id
                reporter.checkEq "UP5 part 1 ETag value" "\"etag-1\"" record.etag
            | _, _ =>
                reporter.fail "UP5 part 1 ETag record"
                  "no ETag record for part 1 or no part 1 request"
            match etag2?, part2[0]? with
            | some record, some request =>
                reporter.checkEq "UP5 part 2 ETag names the part 2 request"
                  request.id record.id
                reporter.checkEq "UP5 part 2 ETag value" "\"etag-2\"" record.etag
            | _, _ =>
                reporter.fail "UP5 part 2 ETag record"
                  "no ETag record for part 2 or no part 2 request"
            let completes := requests.filter fun request =>
              request.method == "POST" && request.path == "/bucket/key" &&
                sortQuery request.query == sortQuery #[("uploadId", uploadId)]
            reporter.checkEq "UP5 exactly one completion request" 1 completes.size
            match completes[0]? with
            | some complete =>
                reporter.checkEq "UP5 completion query binds the create upload id"
                  (some uploadId) (queryValue? complete "uploadId")
                match ← loadCapturedBody reporter "UP5 completion" events complete.id with
                | none => pure ()
                | some body =>
                    match completionParts body with
                    | .error detail => reporter.fail "UP5 completion document parses" detail
                    | .ok (root, parts) => do
                        reporter.checkEq "UP5 completion document root"
                          "CompleteMultipartUpload" root
                        let expectedParts : Array (Nat × String) :=
                          match etag1?, etag2? with
                          | some first, some second => #[(1, first.etag), (2, second.etag)]
                          | _, _ => #[]
                        reporter.checkEq "UP5 completion parts bind the peer ETags in order"
                          expectedParts parts
                        reporter.checkEq "UP5 completion part numbers ascend"
                          (#[1, 2] : Array Nat) (parts.map fun part => part.1)
            | none =>
                reporter.fail "UP5 completion request captured"
                  "no completion request was recorded"
            let abortRequests := requests.filter fun request => request.method == "DELETE"
            reporter.checkEq "UP5 no abort request" 0 abortRequests.size
            reporter.checkEq "UP5 no ABORT peer record" 0 (abortValues events).size
            reporter.checkEq "UP5 total request count" 4 requests.size
            checkEndRecord reporter "UP5 peer" events requests.size
        match ← expectUploadOk reporter "UP5 multipart upload" result with
        | none => pure ()
        | some value =>
            reporter.checkEq "UP5 multipart result"
              ({ bytesRead := totalSize, partCount := 2, etag := none } :
                Blob.Transfer.UploadResult) value
  finally
    try IO.FS.removeDirAll dir catch _ => pure ()

/-! ## Entry point -/

def run (args : List String) : IO UInt32 := do
  let (executable, artifactDir) ←
    match args with
    | [executable, artifactDir] => pure (executable, artifactDir)
    | _ => throw (IO.userError
      "usage: blob-transfer-leanin-upload-check <peer-executable> <artifact-directory>")
  let reporter ← Reporter.new
  try checkUp1 reporter executable artifactDir
  catch error => reporter.fail "UP1 setup" (toString error)
  try checkUp2 reporter executable artifactDir
  catch error => reporter.fail "UP2 setup" (toString error)
  try checkUp3 reporter executable artifactDir
  catch error => reporter.fail "UP3 setup" (toString error)
  try checkUp4 reporter executable artifactDir
  catch error => reporter.fail "UP4 setup" (toString error)
  try checkUp5 reporter executable artifactDir
  catch error => reporter.fail "UP5 setup" (toString error)
  let failures ← reporter.failures.get
  let total ← reporter.total.get
  if failures == 0 then
    IO.println s!"{total} checks passed"
    pure 0
  else do
    IO.println s!"{failures} of {total} checks failed"
    pure 1

end BlobTransferLeaninUploadContract

def main (args : List String) : IO UInt32 :=
  BlobTransferLeaninUploadContract.run args
