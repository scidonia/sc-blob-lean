/-
  Downstream consumer contract for the standalone Std file transfer API.

  This executable imports only the public module roots `BlobTransferStd` and `BlobTransportStd`
  plus the runtime-free `Blob` modules. It drives `downloadObjectToFile` and
  `uploadFileToObject` over this package's scripted loopback peer and a temporary directory:

  * a download splits an object into planned ranges, requests them in ascending order, streams
    the pieces to a temporary file, renames it on commit, returns the result fields, and removes
    the temporary file;
  * a zero-length object creates an empty destination with no range GET;
  * option and zero-chunk refusals return their typed failures before any connection or file;
  * failed downloads map to typed failures, remove the temporary file, and never write the
    destination directly;
  * uploads send one streaming `PUT` with the file's declared length, `UNSIGNED-PAYLOAD`
    signing, and exact body bytes, and return `bytesRead`, `partCount = 1`, `etag = none`;
  * upload option and missing-file refusals return before any connection, and a provider error
    maps to `Failure.object` with one request.
-/
import Blob.S3
import Blob.Transfer
import Blob.Transfer.Plan
import BlobTransportStd
import BlobTransferStd

open Blob

namespace BlobTransferContract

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

/-! ## Loopback peer -/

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
  if finished then
    match ← IO.wait reader with
    | .error _ => pure none
    | .ok line => pure (some line)
  else pure none

private def startPeer (executable : String) (args : Array String) : IO Peer := do
  let child : IO.Process.Child { stdin := .piped, stdout := .piped, stderr := .inherit } ←
    IO.Process.spawn {
      cmd := executable
      args := args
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
      try let _ ← child.wait catch _ => pure ()
      throw (IO.userError s!"the peer printed {reprStr text} instead of a port line")

private def stopPeer (peer : Peer) : IO Unit := do
  try peer.child.kill catch _ => pure ()
  try let _ ← peer.child.wait catch _ => pure ()

private def withPeer (reporter : Reporter) (executable : String) (args : Array String)
    (body : Peer → IO Unit) : IO Unit := do
  try
    let peer ← startPeer executable args
    let outcome ←
      try
        body peer
        pure none
      catch error => pure (some error)
    stopPeer peer
    match outcome with
    | none => pure ()
    | some error => reporter.fail s!"peer {args}" (toString error)
  catch error => reporter.fail s!"peer {args} starts" (toString error)

private def withTempDir (reporter : Reporter) (label : String)
    (body : System.FilePath → IO Unit) : IO Unit := do
  let dir ← IO.FS.createTempDir
  let outcome ←
    try
      body dir
      pure none
    catch error => pure (some error)
  try IO.FS.removeDirAll dir catch _ => pure ()
  match outcome with
  | none => pure ()
  | some error => reporter.fail s!"{label}: temporary directory" (toString error)

/-! ## Parsing the peer trace and capture -/

private def afterPrefix (mark text : String) : Option String :=
  if text.startsWith mark then some ((text.drop mark.length).toString) else none

private def optionField (mark token : String) : Option String :=
  match afterPrefix mark token with
  | some value => if value == "NONE" then none else some value
  | none => none

/-- One parsed `REQ <method> <target> RANGE=<...> CL=<...> SHA=<...>` trace line. -/
private structure TraceLine where
  method : String
  target : String
  range : Option String
  contentLength : Option String
  sha : Option String

private def parseTraceLine (text : String) : Option TraceLine := do
  let tokens := (text.splitOn " ").filter (fun token => token != "")
  match tokens with
  | ["REQ", method, target, rangeToken, clToken, shaToken] =>
      if rangeToken.startsWith "RANGE=" && clToken.startsWith "CL=" &&
          shaToken.startsWith "SHA=" then
        pure
          { method, target
            range := optionField "RANGE=" rangeToken
            contentLength := optionField "CL=" clToken
            sha := optionField "SHA=" shaToken }
      else none
  | _ => none

private def readTrace (reporter : Reporter) (label : String) (peer : Peer) :
    IO (Option TraceLine) := do
  match ← readLineFrom peer.child.stdout 8192 5000 with
  | none =>
      reporter.fail label "the peer printed no request trace line within 5000 ms"
      pure none
  | some line => do
      let text := line.trimAscii.toString
      match parseTraceLine text with
      | some trace => pure (some trace)
      | none =>
          reporter.fail label s!"the peer trace line did not parse: {reprStr text}"
          pure none

private def expectNoTrace (reporter : Reporter) (label : String) (peer : Peer) : IO Unit := do
  match ← readLineFrom peer.child.stdout 8192 300 with
  | some line =>
      reporter.fail label s!"unexpected extra request trace {reprStr (line.trimAscii.toString)}"
  | none => reporter.pass label

/-- Parse a `bytes=<start>-<stop>` Range header value into its inclusive endpoints. -/
private def parseRange (text : String) : Option (Nat × Nat) := do
  let body ← afterPrefix "bytes=" text
  match body.splitOn "-" with
  | [first, last] =>
      let start ← first.toNat?
      let stop ← last.toNat?
      if start <= stop then pure (start, stop) else none
  | _ => none

private def checkTraceHead (reporter : Reporter) (label : String)
    (trace : TraceLine) : IO Unit := do
  reporter.checkEq s!"{label}: method" "HEAD" trace.method
  reporter.checkEq s!"{label}: target" "/bucket/key" trace.target

private def checkTraceGet (reporter : Reporter) (label : String)
    (trace : TraceLine) (expected : Nat × Nat) : IO Unit := do
  reporter.checkEq s!"{label}: method" "GET" trace.method
  reporter.checkEq s!"{label}: target" "/bucket/key" trace.target
  match trace.range with
  | none => reporter.fail s!"{label}: Range" "the GET trace carried no Range header"
  | some text =>
      match parseRange text with
      | some (start, stop) => do
          reporter.checkEq s!"{label}: range start" expected.1 start
          reporter.checkEq s!"{label}: range stop" expected.2 stop
      | none =>
          reporter.fail s!"{label}: Range" s!"the Range header {reprStr text} did not parse"

private def checkTracePut (reporter : Reporter) (label : String)
    (trace : TraceLine) (expectedContentLength : Nat) : IO Unit := do
  reporter.checkEq s!"{label}: method" "PUT" trace.method
  reporter.checkEq s!"{label}: target" "/bucket/key" trace.target
  match trace.contentLength with
  | none => reporter.fail s!"{label}: CL" "the PUT trace carried no Content-Length"
  | some text =>
      match text.toNat? with
      | some value => reporter.checkEq s!"{label}: CL" expectedContentLength value
      | none => reporter.fail s!"{label}: CL" s!"the Content-Length {reprStr text} did not parse"
  match trace.sha with
  | none => reporter.fail s!"{label}: SHA" "the PUT trace carried no payload hash header"
  | some value => reporter.checkEq s!"{label}: SHA" "UNSIGNED-PAYLOAD" value

private def hexNibble (c : Char) : Option UInt8 :=
  let n := c.toNat
  if n >= 48 && n <= 57 then some (UInt8.ofNat (n - 48))
  else if n >= 97 && n <= 102 then some (UInt8.ofNat (n - 97 + 10))
  else if n >= 65 && n <= 70 then some (UInt8.ofNat (n - 65 + 10))
  else none

private partial def decodeHexAux (chars : Array Char) (index : Nat) (acc : Array UInt8) :
    Option (Array UInt8) :=
  if index >= chars.size then some acc
  else
    match hexNibble chars[index]!, hexNibble chars[index + 1]! with
    | some high, some low =>
        let byte := UInt8.ofNat (high.toNat * 16 + low.toNat)
        decodeHexAux chars (index + 2) (acc.push byte)
    | _, _ => none

private def decodeHex (text : String) : Option ByteArray := do
  let chars := text.toList.toArray
  if chars.size % 2 != 0 then none
  let bytes ← decodeHexAux chars 0 #[]
  pure (ByteArray.mk bytes)

/-- One parsed `METHOD=... TARGET=... CL=... SHA=... BODY=<hex>` peer capture. -/
private structure Capture where
  method : String
  target : String
  contentLength : Nat
  sha : String
  body : ByteArray

private def parseCapture (text : String) : Option Capture := do
  let tokens := (text.splitOn " ").filter (fun token => token != "")
  let methodToken ← tokens.find? (fun token => token.startsWith "METHOD=")
  let methodName ← afterPrefix "METHOD=" methodToken
  let targetToken ← tokens.find? (fun token => token.startsWith "TARGET=")
  let targetName ← afterPrefix "TARGET=" targetToken
  let clToken ← tokens.find? (fun token => token.startsWith "CL=")
  let clText ← afterPrefix "CL=" clToken
  let clValue ← clText.toNat?
  let shaToken ← tokens.find? (fun token => token.startsWith "SHA=")
  let shaValue ← afterPrefix "SHA=" shaToken
  let bodyToken ← tokens.find? (fun token => token.startsWith "BODY=")
  let bodyText ← afterPrefix "BODY=" bodyToken
  let body ← decodeHex bodyText
  pure { method := methodName, target := targetName, contentLength := clValue,
         sha := shaValue, body }

private def checkCapture (reporter : Reporter) (label : String) (text : String)
    (expectedMethod expectedTarget expectedSha : String) (expectedContentLength : Nat)
    (expectedBody : ByteArray) : IO Unit := do
  match parseCapture text with
  | none => reporter.fail label s!"the peer capture did not parse: {reprStr text}"
  | some capture => do
      reporter.checkEq s!"{label}: METHOD" expectedMethod capture.method
      reporter.checkEq s!"{label}: TARGET" expectedTarget capture.target
      reporter.checkEq s!"{label}: CL" expectedContentLength capture.contentLength
      reporter.checkEq s!"{label}: SHA" expectedSha capture.sha
      reporter.check s!"{label}: BODY decoded bytes" (expectedBody == capture.body)

/-! ## Deterministic object bytes and planned ranges -/

private def patternBytes (size : Nat) : ByteArray :=
  ByteArray.mk ((List.range size).toArray.map fun i => UInt8.ofNat (97 + i % 26))

private def plannedRanges (inputLength chunkSize : Nat) : IO (Array (Nat × Nat)) := do
  match Blob.Transfer.Plan.planRanges inputLength chunkSize with
  | .ok plan =>
      pure (plan.ranges.map fun range =>
        (range.offset, range.offset + range.length - 1))
  | .error error =>
      throw (IO.userError
        s!"planRanges {inputLength} {chunkSize} was refused: {repr error}")

/-! ## Client and operation helpers -/

private def fixedClient (port : Nat) : Blob.Client Blob.Transport.Std.StdM :=
  { endpoint :=
      { scheme := "http", host := "127.0.0.1", port := some port, region := "test" }
    credentials := { accessKeyId := "contract-access", secretAccessKey := "contract-secret" }
    clock := pure { date := "20200101", time := "000000" } }

private def objectRef : Blob.S3.ObjectRef := { bucket := "bucket", key := "key" }

private def download (port : Nat) (destination : System.FilePath)
    (options : Blob.Transfer.DownloadOptions := {}) :
    IO (Except Blob.Transfer.Failure Blob.Transfer.DownloadResult) :=
  Blob.Transport.Std.runStd {}
    (Blob.Transfer.Std.downloadObjectToFile (fixedClient port) objectRef destination options)

private def upload (port : Nat) (source : System.FilePath)
    (options : Blob.Transfer.UploadOptions := {}) :
    IO (Except Blob.Transfer.Failure Blob.Transfer.UploadResult) :=
  Blob.Transport.Std.runStd {}
    (Blob.Transfer.Std.uploadFileToObject (fixedClient port) objectRef source options)

private def expectOptionsFailure (reporter : Reporter) (label : String)
    (expectedDetail : String) :
    Except Blob.Transfer.Failure α → IO Unit
  | .ok _ => reporter.fail label "expected an options refusal, got success"
  | .error (.options detail) =>
      reporter.checkEq s!"{label}: options detail" expectedDetail detail
  | .error failure =>
      reporter.fail label s!"expected .options, got {reprStr failure}"

private def expectPlanChunkSizeZero (reporter : Reporter) (label : String) :
    Except Blob.Transfer.Failure α → IO Unit
  | .ok _ => reporter.fail label "expected a plan refusal, got success"
  | .error (.plan .chunkSizeZero) => reporter.pass label
  | .error failure => reporter.fail label s!"expected .plan .chunkSizeZero, got {reprStr failure}"

private def expectIoFailure (reporter : Reporter) (label : String) :
    Except Blob.Transfer.Failure α → IO Unit
  | .ok _ => reporter.fail label "expected an io failure, got success"
  | .error (.io _) => reporter.pass label
  | .error failure => reporter.fail label s!"expected .io, got {reprStr failure}"

private def expectTransportFailure (reporter : Reporter) (label : String) :
    Except Blob.Transfer.Failure α → IO Unit
  | .ok _ => reporter.fail label "expected a transport failure, got success"
  | .error (.transport _) => reporter.pass label
  | .error failure => reporter.fail label s!"expected .transport, got {reprStr failure}"

private def expectObjectFailure (reporter : Reporter) (label : String) :
    Except Blob.Transfer.Failure α → IO Unit
  | .ok _ => reporter.fail label "expected an object failure, got success"
  | .error (.object _) => reporter.pass label
  | .error failure => reporter.fail label s!"expected .object, got {reprStr failure}"

private def expectServiceFailure (reporter : Reporter) (label : String)
    (expectedCode : String) :
    Except Blob.Transfer.Failure α → IO Unit
  | .ok _ => reporter.fail label "expected an object failure, got success"
  | .error (.object (.service response)) =>
      reporter.checkEq s!"{label}: service code" expectedCode response.code
  | .error failure => reporter.fail label s!"expected .object .service, got {reprStr failure}"

private def expectSeen (reporter : Reporter) (label : String) (peer : Peer)
    (expected : String) : IO Unit := do
  match ← readLineFrom peer.child.stdout 128 5000 with
  | some line =>
      reporter.checkEq label expected (line.trimAscii.toString)
  | none =>
      reporter.fail label "the peer printed no SEEN line within 5000 ms"

/-- Affirmative control for the path-existence detector used by the temporary-file checks:
a file created at the probed path is reported present, then removal makes it absent. -/
private def checkPathExistsControl (reporter : Reporter) (label : String)
    (path : System.FilePath) : IO Unit := do
  IO.FS.writeFile path "probe"
  let present ← System.FilePath.pathExists path
  reporter.check s!"{label}: path-existence detector control present" present
  IO.FS.removeFile path
  let gone ← System.FilePath.pathExists path
  reporter.check s!"{label}: path-existence detector control removed" (!gone)

/-! ## FT1 — Download streams planned ranges, commits by rename, returns the result -/

private def checkDownloadRoundTrip (reporter : Reporter) (executable : String) : IO Unit :=
  withPeer reporter executable #["download", "17"] fun peer =>
    withTempDir reporter "FT1 download round trip" fun dir => do
      let destination := System.FilePath.mk s!"{dir}/object.bin"
      let tempPath := System.FilePath.mk s!"{destination}.part"
      match ← download peer.port destination { chunkSize := 6 } with
      | .error failure =>
          reporter.fail "FT1: result" s!"expected success, got {reprStr failure}"
      | .ok result => do
          reporter.checkEq "FT1: result bytesWritten" 17 result.bytesWritten
          reporter.checkEq "FT1: result rangeCount" 3 result.rangeCount
          reporter.checkEq "FT1: result etag" (some "\"std-etag\"") result.etag
          let bytes ← IO.FS.readBinFile destination
          reporter.check "FT1: destination bytes equal served stream"
            (patternBytes 17 == bytes)
          let tempExists ← System.FilePath.pathExists tempPath
          reporter.check "FT1: temporary file absent after rename" (!tempExists)
          checkPathExistsControl reporter "FT1" tempPath
          let expected ← plannedRanges 17 6
          reporter.checkEq "FT1: planned range count" 3 expected.size
          match ← readTrace reporter "FT1: request 0" peer with
          | some head => checkTraceHead reporter "FT1: request 0" head
          | none => pure ()
          for index in List.range expected.size do
            match ← readTrace reporter s!"FT1: request {index + 1}" peer with
            | some get =>
                checkTraceGet reporter s!"FT1: request {index + 1}" get expected[index]!
            | none => pure ()
          expectNoTrace reporter "FT1: no fifth request within timeout" peer

/-! ## FT2 — Download of a zero-length object creates an empty destination with no GET -/

private def checkDownloadZeroLength (reporter : Reporter) (executable : String) : IO Unit :=
  withPeer reporter executable #["download", "0"] fun peer =>
    withTempDir reporter "FT2 download zero length" fun dir => do
      let destination := System.FilePath.mk s!"{dir}/empty.bin"
      let tempPath := System.FilePath.mk s!"{destination}.part"
      match ← download peer.port destination { chunkSize := 4 } with
      | .error failure =>
          reporter.fail "FT2: result" s!"expected success, got {reprStr failure}"
      | .ok result => do
          reporter.checkEq "FT2: result bytesWritten" 0 result.bytesWritten
          reporter.checkEq "FT2: result rangeCount" 0 result.rangeCount
          reporter.checkEq "FT2: result etag" (some "\"std-etag\"") result.etag
          let destinationExists ← System.FilePath.pathExists destination
          reporter.check "FT2: destination exists" destinationExists
          let bytes ← IO.FS.readBinFile destination
          reporter.checkEq "FT2: destination length" 0 bytes.size
          let tempExists ← System.FilePath.pathExists tempPath
          reporter.check "FT2: temporary file absent after rename" (!tempExists)
          checkPathExistsControl reporter "FT2" tempPath
          match ← readTrace reporter "FT2: request 0" peer with
          | some head => checkTraceHead reporter "FT2: request 0" head
          | none => pure ()
          expectNoTrace reporter "FT2: no GET request" peer

/-! ## FT3 — Download refusals happen before any connection or file effect -/

private def checkDownloadRefusals (reporter : Reporter) (executable : String) : IO Unit :=
  withTempDir reporter "FT3 download refusals" fun dir => do
    let destination := System.FilePath.mk s!"{dir}/never.bin"
    let tempPath := System.FilePath.mk s!"{destination}.part"
    withPeer reporter executable #["refuse-probe"] fun peer => do
      let outcome ← download peer.port destination { chunkSize := 0 }
      expectPlanChunkSizeZero reporter "FT3: chunkSize 0 returns .plan .chunkSizeZero" outcome
      expectSeen reporter "FT3: chunkSize 0 peer saw no connection" peer "SEEN 0"
      let destinationExists ← System.FilePath.pathExists destination
      let tempExists ← System.FilePath.pathExists tempPath
      reporter.check "FT3: chunkSize 0 destination absent" (!destinationExists)
      reporter.check "FT3: chunkSize 0 temporary path absent" (!tempExists)
    withPeer reporter executable #["refuse-probe"] fun peer => do
      let outcome ← download peer.port destination { concurrency := 0 }
      expectOptionsFailure reporter "FT3: concurrency 0 returns .options"
        "concurrency must be positive" outcome
      expectSeen reporter "FT3: concurrency 0 peer saw no connection" peer "SEEN 0"
      let destinationExists ← System.FilePath.pathExists destination
      let tempExists ← System.FilePath.pathExists tempPath
      reporter.check "FT3: concurrency 0 destination absent" (!destinationExists)
      reporter.check "FT3: concurrency 0 temporary path absent" (!tempExists)
    withPeer reporter executable #["refuse-probe"] fun peer => do
      let outcome ← download peer.port destination { temporarySuffix := "" }
      expectOptionsFailure reporter "FT3: empty suffix returns .options"
        "temporarySuffix must be non-empty" outcome
      expectSeen reporter "FT3: empty suffix peer saw no connection" peer "SEEN 0"
      let destinationExists ← System.FilePath.pathExists destination
      reporter.check "FT3: empty suffix destination absent" (!destinationExists)
    withPeer reporter executable #["refuse-probe"] fun peer => do
      let _ ← download peer.port destination { chunkSize := 4 }
      expectSeen reporter "FT3: connection detector control" peer "SEEN 1"

/-! ## FT4 — Download failures map to typed failures, preserve the destination, remove temp -/

private inductive FailureKind where
  | io
  | transport
  | service (code : String)
  | objectAny

private def checkFailureKind (reporter : Reporter) (label : String) (kind : FailureKind) :
    Except Blob.Transfer.Failure α → IO Unit
  | .ok _ => reporter.fail label "expected a failure, got success"
  | .error failure =>
      match kind with
      | .io =>
          expectIoFailure reporter label
            (Except.error failure : Except Blob.Transfer.Failure Unit)
      | .transport =>
          expectTransportFailure reporter label
            (Except.error failure : Except Blob.Transfer.Failure Unit)
      | .service code =>
          expectServiceFailure reporter label code
            (Except.error failure : Except Blob.Transfer.Failure Unit)
      | .objectAny =>
          expectObjectFailure reporter label
            (Except.error failure : Except Blob.Transfer.Failure Unit)

private def checkDownloadFailureCase (reporter : Reporter) (executable : String)
    (label mode : String) (size chunkSize : Nat) (seedDestination : Bool)
    (kind : FailureKind) (expectGet : Bool) : IO Unit :=
  withPeer reporter executable #[mode, toString size] fun peer =>
    withTempDir reporter label fun dir => do
      let destination := System.FilePath.mk s!"{dir}/object.bin"
      let tempPath := System.FilePath.mk s!"{destination}.part"
      if seedDestination then
        IO.FS.writeFile destination "keep"
        let before ← IO.FS.readFile destination
        reporter.checkEq s!"{label}: destination reader control" "keep" before
      match ← download peer.port destination { chunkSize := chunkSize } with
      | .ok _ => reporter.fail s!"{label}: result" "expected a failure, got success"
      | .error failure =>
          checkFailureKind reporter s!"{label}: result" kind
            (Except.error failure : Except Blob.Transfer.Failure Unit)
      if seedDestination then
        let bytes ← IO.FS.readFile destination
        reporter.checkEq s!"{label}: destination untouched" "keep" bytes
      else
        let destinationExists ← System.FilePath.pathExists destination
        reporter.check s!"{label}: destination absent" (!destinationExists)
      let tempExists ← System.FilePath.pathExists tempPath
      reporter.check s!"{label}: temporary file absent" (!tempExists)
      checkPathExistsControl reporter label tempPath
      let expected ← plannedRanges size chunkSize
      let firstRange ←
        match expected.toList.head? with
        | some range => pure range
        | none =>
            throw (IO.userError
              s!"planRanges {size} {chunkSize} produced no ranges")
      match ← readTrace reporter s!"{label}: request 0" peer with
      | some head =>
          reporter.checkEq s!"{label}: request 0 method" "HEAD" head.method
          reporter.checkEq s!"{label}: request 0 target" "/bucket/key" head.target
      | none => pure ()
      if expectGet then
        match ← readTrace reporter s!"{label}: request 1" peer with
        | some get => checkTraceGet reporter s!"{label}: request 1" get firstRange
        | none => pure ()
      expectNoTrace reporter s!"{label}: no further request" peer

private def checkDownloadFailures (reporter : Reporter) (executable : String) : IO Unit := do
  checkDownloadFailureCase reporter executable
    "FT4: download-bad-status 5" "download-bad-status" 5 5 true .io true
  checkDownloadFailureCase reporter executable
    "FT4: download-short 5" "download-short" 5 5 true .io true
  checkDownloadFailureCase reporter executable
    "FT4: download-cut 5" "download-cut" 5 5 true .transport true
  checkDownloadFailureCase reporter executable
    "FT4: get-error 5" "get-error" 5 5 true (.service "InternalError") true
  checkDownloadFailureCase reporter executable
    "FT4: head-error 5" "head-error" 5 5 false .objectAny false

/-! ## FT5 — Upload sends the file as one streaming PUT bound to its bytes and length -/

private def checkUploadStreaming (reporter : Reporter) (executable : String) : IO Unit :=
  withTempDir reporter "FT5 upload streaming" fun dir => do
    let size := 65537
    let body := patternBytes size
    let source := System.FilePath.mk s!"{dir}/source.bin"
    let capturePath := System.FilePath.mk s!"{dir}/capture.txt"
    IO.FS.writeBinFile source body
    let sourceSize := (← System.FilePath.metadata source).byteSize.toNat
    let sourceBytes ← IO.FS.readBinFile source
    reporter.checkEq "FT5: source size fixture" size sourceSize
    reporter.check "FT5: source bytes fixture" (sourceBytes == body)
    withPeer reporter executable #["put", capturePath.toString] fun peer => do
      match ← upload peer.port source with
      | .error failure =>
          reporter.fail "FT5: result" s!"expected success, got {reprStr failure}"
      | .ok result => do
          reporter.checkEq "FT5: result bytesRead" size result.bytesRead
          reporter.checkEq "FT5: result partCount" 1 result.partCount
          reporter.checkEq "FT5: result etag" (none : Option String) result.etag
          let captured ← IO.FS.readFile capturePath
          checkCapture reporter "FT5: capture" captured "PUT" "/bucket/key"
            "UNSIGNED-PAYLOAD" sourceSize sourceBytes
          match ← readTrace reporter "FT5: request 0" peer with
          | some put => checkTracePut reporter "FT5: request 0" put sourceSize
          | none => pure ()
          expectNoTrace reporter "FT5: no second request within timeout" peer

/-! ## FT6 — Upload of an empty file sends one zero-length PUT and returns partCount = 1 -/

private def checkUploadEmpty (reporter : Reporter) (executable : String) : IO Unit :=
  withTempDir reporter "FT6 upload empty" fun dir => do
    let source := System.FilePath.mk s!"{dir}/empty.bin"
    let capturePath := System.FilePath.mk s!"{dir}/capture.txt"
    IO.FS.writeBinFile source (patternBytes 0)
    let sourceSize := (← System.FilePath.metadata source).byteSize.toNat
    reporter.checkEq "FT6: source size fixture" 0 sourceSize
    withPeer reporter executable #["put", capturePath.toString] fun peer => do
      match ← upload peer.port source with
      | .error failure =>
          reporter.fail "FT6: result" s!"expected success, got {reprStr failure}"
      | .ok result => do
          reporter.checkEq "FT6: result bytesRead" 0 result.bytesRead
          reporter.checkEq "FT6: result partCount" 1 result.partCount
          reporter.checkEq "FT6: result etag" (none : Option String) result.etag
          let captured ← IO.FS.readFile capturePath
          checkCapture reporter "FT6: capture" captured "PUT" "/bucket/key"
            "UNSIGNED-PAYLOAD" 0 (patternBytes 0)
          match ← readTrace reporter "FT6: request 0" peer with
          | some put => checkTracePut reporter "FT6: request 0" put 0
          | none => pure ()
          expectNoTrace reporter "FT6: no second request within timeout" peer

/-! ## FT7 — Upload refusals happen before any connection -/

private def checkUploadRefusals (reporter : Reporter) (executable : String) : IO Unit := do
  withTempDir reporter "FT7 upload refusals" fun dir => do
    let missing := System.FilePath.mk s!"{dir}/missing.bin"
    withPeer reporter executable #["refuse-probe"] fun peer => do
      let outcome ← upload peer.port missing { partSize := 0 }
      expectOptionsFailure reporter "FT7: partSize 0 returns .options"
        "partSize must be positive" outcome
      expectSeen reporter "FT7: partSize 0 peer saw no connection" peer "SEEN 0"
    withPeer reporter executable #["refuse-probe"] fun peer => do
      let outcome ← upload peer.port missing { concurrency := 0 }
      expectOptionsFailure reporter "FT7: concurrency 0 returns .options"
        "concurrency must be positive" outcome
      expectSeen reporter "FT7: concurrency 0 peer saw no connection" peer "SEEN 0"
    withPeer reporter executable #["refuse-probe"] fun peer => do
      let outcome ← upload peer.port missing { maxAttempts := 0 }
      expectOptionsFailure reporter "FT7: maxAttempts 0 returns .options"
        "maxAttempts must be positive" outcome
      expectSeen reporter "FT7: maxAttempts 0 peer saw no connection" peer "SEEN 0"
    withPeer reporter executable #["refuse-probe"] fun peer => do
      let outcome ← upload peer.port missing
      expectIoFailure reporter "FT7: missing source returns .io" outcome
      expectSeen reporter "FT7: missing source peer saw no connection" peer "SEEN 0"
    let source := System.FilePath.mk s!"{dir}/source.bin"
    IO.FS.writeFile source "hello"
    withPeer reporter executable #["refuse-probe"] fun peer => do
      let _ ← upload peer.port source
      expectSeen reporter "FT7: connection detector control" peer "SEEN 1"

/-! ## FT8 — Upload provider failure maps to a typed object failure with one request -/

private def checkUploadError (reporter : Reporter) (executable : String) : IO Unit :=
  withTempDir reporter "FT8 upload provider failure" fun dir => do
    let source := System.FilePath.mk s!"{dir}/source.bin"
    IO.FS.writeFile source "hello"
    let sourceSize := (← System.FilePath.metadata source).byteSize.toNat
    reporter.checkEq "FT8: source size fixture" 5 sourceSize
    withPeer reporter executable #["put-error"] fun peer => do
      match ← upload peer.port source with
      | .ok _ => reporter.fail "FT8: result" "expected a failure, got success"
      | .error failure =>
          expectServiceFailure reporter "FT8: result" "InternalError"
            (Except.error failure : Except Blob.Transfer.Failure Unit)
      match ← readTrace reporter "FT8: request 0" peer with
      | some put => checkTracePut reporter "FT8: request 0" put sourceSize
      | none => pure ()
      expectNoTrace reporter "FT8: no second attempt within timeout" peer

/-! ## Entry point -/

def run (args : List String) : IO UInt32 := do
  let executable ←
    match args.head? with
    | some path => pure path
    | none => throw (IO.userError
      "usage: blob-transfer-contract <path to the compiled contract peer>")
  let reporter ← Reporter.new
  checkDownloadRoundTrip reporter executable
  checkDownloadZeroLength reporter executable
  checkDownloadRefusals reporter executable
  checkDownloadFailures reporter executable
  checkUploadStreaming reporter executable
  checkUploadEmpty reporter executable
  checkUploadRefusals reporter executable
  checkUploadError reporter executable
  let failures ← reporter.failures.get
  let total ← reporter.total.get
  if failures == 0 then
    IO.println s!"{total} checks passed"
    pure 0
  else do
    IO.println s!"{failures} of {total} checks failed"
    pure 1

end BlobTransferContract

def main (args : List String) : IO UInt32 :=
  BlobTransferContract.run args
