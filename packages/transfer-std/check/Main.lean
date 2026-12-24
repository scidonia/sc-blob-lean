/-
  Loopback conformance checks for the standalone Std file transfer API.

  Every case drives `Blob.Transfer.Std.downloadObjectToFile` or
  `Blob.Transfer.Std.uploadFileToObject` through `Blob.Transport.Std.runStd` with a fixed-clock
  `Blob.Client`, a temporary directory, and this package's `check/peer.c` loopback peer. Each
  case prints one PASS or FAIL line and the process exits nonzero on a mismatch.
-/
import Blob.S3
import Blob.Transfer
import BlobTransportStd
import BlobTransferStd

open Blob

namespace BlobTransferStdCheck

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

private def readTraceLine (reporter : Reporter) (label : String) (peer : Peer) :
    IO (Option String) := do
  match ← readLineFrom peer.child.stdout 8192 5000 with
  | some line => pure (some (line.trimAscii.toString))
  | none =>
      reporter.fail label "the peer printed no trace line within 5000 ms"
      pure none

private def checkTrace (reporter : Reporter) (label : String) (peer : Peer)
    (expected : Array String) : IO Unit := do
  for i in List.range expected.size do
    match ← readTraceLine reporter s!"{label}: request {i}" peer with
    | some line => reporter.checkEq s!"{label}: request {i}" expected[i]! line
    | none => pure ()

private def expectNoTrace (reporter : Reporter) (label : String) (peer : Peer) : IO Unit := do
  match ← readLineFrom peer.child.stdout 8192 200 with
  | some line =>
      reporter.fail label s!"unexpected extra request trace {reprStr (line.trimAscii.toString)}"
  | none => reporter.pass label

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

/-! ## Client and operation helpers -/

private def fixedClient (port : Nat) : Blob.Client Blob.Transport.Std.StdM :=
  { endpoint :=
      { scheme := "http", host := "127.0.0.1", port := some port, region := "test" }
    credentials := { accessKeyId := "test-access", secretAccessKey := "test-secret" }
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

private def expectIofailure (reporter : Reporter) (label : String) :
    Except Blob.Transfer.Failure α → IO Unit
  | .ok _ => reporter.fail label "expected an io refusal, got success"
  | .error (.io _) => reporter.pass label
  | .error failure => reporter.fail label s!"expected .io, got {reprStr failure}"

private def expectTransportFailure (reporter : Reporter) (label : String) :
    Except Blob.Transfer.Failure α → IO Unit
  | .ok _ => reporter.fail label "expected a transport refusal, got success"
  | .error (.transport _) => reporter.pass label
  | .error failure => reporter.fail label s!"expected .transport, got {reprStr failure}"

private def expectServiceFailure (reporter : Reporter) (label : String)
    (expectedCode : String) :
    Except Blob.Transfer.Failure α → IO Unit
  | .ok _ => reporter.fail label "expected an object failure, got success"
  | .error (.object (.service response)) =>
      reporter.checkEq s!"{label}: service code" expectedCode response.code
  | .error failure => reporter.fail label s!"expected .object .service, got {reprStr failure}"

private def expectObjectFailure (reporter : Reporter) (label : String) :
    Except Blob.Transfer.Failure α → IO Unit
  | .ok _ => reporter.fail label "expected an object failure, got success"
  | .error (.object _) => reporter.pass label
  | .error failure => reporter.fail label s!"expected .object, got {reprStr failure}"

private def emptySha : String :=
  "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

/-! ## Cases -/

private def checkDownloadRoundTrip (reporter : Reporter) (executable : String) : IO Unit :=
  withPeer reporter executable #["download", "11"] fun peer =>
    withTempDir reporter "download round trip" fun dir => do
      let destination := System.FilePath.mk s!"{dir}/object.bin"
      match ← download peer.port destination { chunkSize := 4 } with
      | .error failure =>
          reporter.fail "download round trip" s!"expected success, got {reprStr failure}"
      | .ok result => do
          reporter.checkEq "download round trip: bytesWritten" 11 result.bytesWritten
          reporter.checkEq "download round trip: rangeCount" 3 result.rangeCount
          reporter.checkEq "download round trip: etag" (some "\"std-etag\"") result.etag
          let bytes ← IO.FS.readBinFile destination
          reporter.check "download round trip: destination bytes"
            ("abcdefghijk".toUTF8 == bytes)
          let tempExists ←
            System.FilePath.pathExists (System.FilePath.mk s!"{destination}.part")
          reporter.check "download round trip: temporary file removed" (!tempExists)
          checkTrace reporter "download round trip" peer #[
            s!"REQ HEAD /bucket/key RANGE=NONE CL=NONE SHA={emptySha}",
            s!"REQ GET /bucket/key RANGE=bytes=0-3 CL=NONE SHA={emptySha}",
            s!"REQ GET /bucket/key RANGE=bytes=4-7 CL=NONE SHA={emptySha}",
            s!"REQ GET /bucket/key RANGE=bytes=8-10 CL=NONE SHA={emptySha}"]

private def checkDownloadZeroLength (reporter : Reporter) (executable : String) : IO Unit :=
  withPeer reporter executable #["download", "0"] fun peer =>
    withTempDir reporter "download zero length" fun dir => do
      let destination := System.FilePath.mk s!"{dir}/empty.bin"
      match ← download peer.port destination { chunkSize := 4 } with
      | .error failure =>
          reporter.fail "download zero length" s!"expected success, got {reprStr failure}"
      | .ok result => do
          reporter.checkEq "download zero length: bytesWritten" 0 result.bytesWritten
          reporter.checkEq "download zero length: rangeCount" 0 result.rangeCount
          reporter.checkEq "download zero length: etag" (some "\"std-etag\"") result.etag
          let bytes ← IO.FS.readBinFile destination
          reporter.check "download zero length: destination is empty" (bytes.size == 0)
          let tempExists ←
            System.FilePath.pathExists (System.FilePath.mk s!"{destination}.part")
          reporter.check "download zero length: temporary file removed" (!tempExists)
          checkTrace reporter "download zero length" peer #[
            s!"REQ HEAD /bucket/key RANGE=NONE CL=NONE SHA={emptySha}"]

private def checkOptionRefusals (reporter : Reporter) (executable : String) : IO Unit :=
  withTempDir reporter "option refusals" fun dir => do
    let destination := System.FilePath.mk s!"{dir}/never.bin"
    withPeer reporter executable #["refuse-probe"] fun peer => do
      let outcome ← download peer.port destination { concurrency := 0 }
      expectOptionsFailure reporter "download zero concurrency" "concurrency must be positive"
        outcome
      match ← readTraceLine reporter "download zero concurrency" peer with
      | some line => reporter.checkEq "download zero concurrency: no connection" "SEEN 0" line
      | none => pure ()
    withPeer reporter executable #["refuse-probe"] fun peer => do
      let outcome ← download peer.port destination { temporarySuffix := "" }
      expectOptionsFailure reporter "download empty suffix" "temporarySuffix must be non-empty"
        outcome
      match ← readTraceLine reporter "download empty suffix" peer with
      | some line => reporter.checkEq "download empty suffix: no connection" "SEEN 0" line
      | none => pure ()
    withPeer reporter executable #["refuse-probe"] fun peer => do
      let outcome ← download peer.port destination { chunkSize := 0 }
      expectPlanChunkSizeZero reporter "download zero chunk" outcome
      match ← readTraceLine reporter "download zero chunk" peer with
      | some line => reporter.checkEq "download zero chunk: no connection" "SEEN 0" line
      | none => pure ()
    let source := System.FilePath.mk s!"{dir}/source.bin"
    withPeer reporter executable #["refuse-probe"] fun peer => do
      let outcome ← upload peer.port source { partSize := 0 }
      expectOptionsFailure reporter "upload zero part size" "partSize must be positive" outcome
      match ← readTraceLine reporter "upload zero part size" peer with
      | some line => reporter.checkEq "upload zero part size: no connection" "SEEN 0" line
      | none => pure ()
    withPeer reporter executable #["refuse-probe"] fun peer => do
      let outcome ← upload peer.port source
      expectIofailure reporter "upload missing source" outcome
      match ← readTraceLine reporter "upload missing source" peer with
      | some line => reporter.checkEq "upload missing source: no connection" "SEEN 0" line
      | none => pure ()

private def checkDownloadShortRange (reporter : Reporter) (executable : String) : IO Unit :=
  withPeer reporter executable #["download-short", "5"] fun peer =>
    withTempDir reporter "download short range" fun dir => do
      let destination := System.FilePath.mk s!"{dir}/object.bin"
      IO.FS.writeFile destination "old"
      match ← download peer.port destination { chunkSize := 3 } with
      | .ok _ =>
          reporter.fail "download short range" "expected a failure, got success"
      | .error failure => do
          expectIofailure reporter "download short range: failure"
            (Except.error failure : Except Blob.Transfer.Failure Unit)
          let bytes ← IO.FS.readFile destination
          reporter.checkEq "download short range: destination untouched" "old" bytes
          let tempExists ←
            System.FilePath.pathExists (System.FilePath.mk s!"{destination}.part")
          reporter.check "download short range: temporary file removed" (!tempExists)
          checkTrace reporter "download short range" peer #[
            s!"REQ HEAD /bucket/key RANGE=NONE CL=NONE SHA={emptySha}",
            s!"REQ GET /bucket/key RANGE=bytes=0-2 CL=NONE SHA={emptySha}"]

private def checkDownloadStatusMismatch (reporter : Reporter) (executable : String) : IO Unit :=
  withPeer reporter executable #["download-bad-status", "5"] fun peer =>
    withTempDir reporter "download status mismatch" fun dir => do
      let destination := System.FilePath.mk s!"{dir}/object.bin"
      match ← download peer.port destination { chunkSize := 5 } with
      | .ok _ =>
          reporter.fail "download status mismatch" "expected a failure, got success"
      | .error failure => do
          expectIofailure reporter "download status mismatch: failure"
            (Except.error failure : Except Blob.Transfer.Failure Unit)
          let destinationExists ← System.FilePath.pathExists destination
          reporter.check "download status mismatch: destination not created"
            (!destinationExists)
          let tempExists ←
            System.FilePath.pathExists (System.FilePath.mk s!"{destination}.part")
          reporter.check "download status mismatch: temporary file removed" (!tempExists)

private def checkDownloadTruncated (reporter : Reporter) (executable : String) : IO Unit :=
  withPeer reporter executable #["download-cut", "5"] fun peer =>
    withTempDir reporter "download truncated" fun dir => do
      let destination := System.FilePath.mk s!"{dir}/object.bin"
      match ← download peer.port destination { chunkSize := 5 } with
      | .ok _ =>
          reporter.fail "download truncated" "expected a failure, got success"
      | .error failure => do
          expectTransportFailure reporter "download truncated: failure"
            (Except.error failure : Except Blob.Transfer.Failure Unit)
          let destinationExists ← System.FilePath.pathExists destination
          reporter.check "download truncated: destination not created" (!destinationExists)
          let tempExists ←
            System.FilePath.pathExists (System.FilePath.mk s!"{destination}.part")
          reporter.check "download truncated: temporary file removed" (!tempExists)

private def checkDownloadObjectFailures (reporter : Reporter) (executable : String) : IO Unit :=
  withTempDir reporter "download object failures" fun dir => do
    let destination := System.FilePath.mk s!"{dir}/object.bin"
    withPeer reporter executable #["head-error", "5"] fun peer => do
      match ← download peer.port destination { chunkSize := 5 } with
      | .ok _ => reporter.fail "download head failure" "expected a failure, got success"
      | .error failure =>
          expectObjectFailure reporter "download head failure: failure"
            (Except.error failure : Except Blob.Transfer.Failure Unit)
      let destinationExists ← System.FilePath.pathExists destination
      reporter.check "download head failure: destination not created" (!destinationExists)
    withPeer reporter executable #["get-error", "5"] fun peer => do
      match ← download peer.port destination { chunkSize := 5 } with
      | .ok _ => reporter.fail "download get failure" "expected a failure, got success"
      | .error failure =>
          expectServiceFailure reporter "download get failure: failure" "InternalError"
            (Except.error failure : Except Blob.Transfer.Failure Unit)
      let tempExists ←
        System.FilePath.pathExists (System.FilePath.mk s!"{destination}.part")
      reporter.check "download get failure: temporary file removed" (!tempExists)

private def checkUploadRoundTrip (reporter : Reporter) (executable : String) : IO Unit :=
  withTempDir reporter "upload round trip" fun dir => do
    let source := System.FilePath.mk s!"{dir}/source.bin"
    let capture := System.FilePath.mk s!"{dir}/capture.txt"
    IO.FS.writeFile source "hello"
    withPeer reporter executable #["put", capture.toString] fun peer => do
      match ← upload peer.port source with
      | .error failure =>
          reporter.fail "upload round trip" s!"expected success, got {reprStr failure}"
      | .ok result => do
          reporter.checkEq "upload round trip: bytesRead" 5 result.bytesRead
          reporter.checkEq "upload round trip: partCount" 1 result.partCount
          reporter.checkEq "upload round trip: etag" (none : Option String) result.etag
          let captured ← IO.FS.readFile capture
          reporter.checkEq "upload round trip: peer capture"
            "METHOD=PUT TARGET=/bucket/key CL=5 SHA=UNSIGNED-PAYLOAD BODY=68656c6c6f"
            captured
          checkTrace reporter "upload round trip" peer #[
            "REQ PUT /bucket/key RANGE=NONE CL=5 SHA=UNSIGNED-PAYLOAD"]
          expectNoTrace reporter "upload round trip: single request" peer

private def checkUploadEmpty (reporter : Reporter) (executable : String) : IO Unit :=
  withTempDir reporter "upload empty" fun dir => do
    let source := System.FilePath.mk s!"{dir}/empty.bin"
    let capture := System.FilePath.mk s!"{dir}/capture.txt"
    IO.FS.writeBinFile source ByteArray.empty
    withPeer reporter executable #["put", capture.toString] fun peer => do
      match ← upload peer.port source with
      | .error failure =>
          reporter.fail "upload empty" s!"expected success, got {reprStr failure}"
      | .ok result => do
          reporter.checkEq "upload empty: bytesRead" 0 result.bytesRead
          reporter.checkEq "upload empty: partCount" 1 result.partCount
          reporter.checkEq "upload empty: etag" (none : Option String) result.etag
          let captured ← IO.FS.readFile capture
          reporter.checkEq "upload empty: peer capture"
            "METHOD=PUT TARGET=/bucket/key CL=0 SHA=UNSIGNED-PAYLOAD BODY=" captured

private def checkUploadFailure (reporter : Reporter) (executable : String) : IO Unit :=
  withTempDir reporter "upload failure" fun dir => do
    let source := System.FilePath.mk s!"{dir}/source.bin"
    IO.FS.writeFile source "hello"
    withPeer reporter executable #["put-error"] fun peer => do
      match ← upload peer.port source with
      | .ok _ => reporter.fail "upload failure" "expected a failure, got success"
      | .error failure =>
          expectServiceFailure reporter "upload failure: failure" "InternalError"
            (Except.error failure : Except Blob.Transfer.Failure Unit)

/-! ## Entry point -/

def run (args : List String) : IO UInt32 := do
  let executable ←
    match args.head? with
    | some path => pure path
    | none => throw (IO.userError
      "usage: blob-transfer-std-check <path to the compiled check peer>")
  let reporter ← Reporter.new
  checkDownloadRoundTrip reporter executable
  checkDownloadZeroLength reporter executable
  checkOptionRefusals reporter executable
  checkDownloadShortRange reporter executable
  checkDownloadStatusMismatch reporter executable
  checkDownloadTruncated reporter executable
  checkDownloadObjectFailures reporter executable
  checkUploadRoundTrip reporter executable
  checkUploadEmpty reporter executable
  checkUploadFailure reporter executable
  let failures ← reporter.failures.get
  let total ← reporter.total.get
  if failures == 0 then
    IO.println s!"{total} checks passed"
    pure 0
  else do
    IO.println s!"{failures} of {total} checks failed"
    pure 1

end BlobTransferStdCheck

def main (args : List String) : IO UInt32 :=
  BlobTransferStdCheck.run args
