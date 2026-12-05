/-
  Loopback conformance checks for the configured Std transport.

  Every case goes through the application path: `Blob.Transport.buffered` or
  `Blob.Transport.streaming` in `Blob.Transport.Std.StdM`, run by `runStd` with an explicit
  `TransportStd.Config`. The existing cases use the shared `tests/peer/peer.c`; the bounded
  buffered-body case uses the package-local `check/bounded-peer.c`. Each peer is started by path,
  binds only 127.0.0.1, and serves one connection.
-/
import Blob.S3
import BlobTransportStd

open Blob

namespace BlobTransportStdCheck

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

/-! ## The shared loopback peer -/

structure Peer where
  port : Nat
  child : IO.Process.Child { stdin := .null, stdout := .piped, stderr := .inherit }

private def readLineFrom (handle : IO.FS.Handle) (limit : Nat) : IO String := do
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

private def stopPeer (peer : Peer) : IO Unit := do
  try peer.child.kill catch _ => pure ()
  try let _ ← peer.child.wait catch _ => pure ()

private def startPeer (executable mode : String) : IO Peer := do
  let child : IO.Process.Child { stdin := .null, stdout := .piped, stderr := .inherit } ←
    IO.Process.spawn {
      cmd := executable
      args := #[mode]
      stdin := .null
      stdout := .piped
      stderr := .inherit }
  let line ← readLineFrom child.stdout 128
  let text := line.trimAscii.toString
  let port? : Option Nat :=
    if text.startsWith "PORT " then (text.drop 5).toString.toNat? else none
  match port? with
  | some port => pure { port, child }
  | none => do
      try child.kill catch _ => pure ()
      throw (IO.userError s!"the peer printed {reprStr text} instead of a port line")

private def withPeer (reporter : Reporter) (executable mode : String)
    (body : Peer → IO Unit) : IO Unit := do
  try
    let peer ← startPeer executable mode
    let outcome ←
      try
        body peer
        pure none
      catch error => pure (some error)
    stopPeer peer
    match outcome with
    | none => pure ()
    | some error => reporter.fail s!"peer {mode}" (toString error)
  catch error => reporter.fail s!"peer {mode} starts" (toString error)

/-- Compile this package's `check/bounded-peer.c` into the artifact directory the runner derives
from the shared peer path it passes, so the source tree stays untouched. -/
private def compileBoundedPeer (sharedPeer : String) : IO String := do
  let artifacts :=
    match (System.FilePath.mk sharedPeer).parent with
    | some directory => directory.toString
    | none => "."
  let output := s!"{artifacts}/blob-transport-std-bounded-peer"
  let build ← IO.Process.output {
    cmd := "cc"
    args := #["-O2", "-std=c11", "-Wall", "-Wextra", "-o", output, "check/bounded-peer.c"] }
  if build.exitCode != 0 then
    throw (IO.userError s!"the bounded peer did not compile: {build.stderr}")
  pure output

/-! ## Requests and values -/

private def endpoint (port : Nat) : S3.Endpoint :=
  { scheme := "http", host := "127.0.0.1", port := some port, region := "test" }

private def objectRef : S3.ObjectRef := { bucket := "bucket", key := "key" }

private def expectRequest (request : Except String Http.Request) : IO Http.Request :=
  match request with
  | .ok value => pure value
  | .error detail => throw (IO.userError detail)

private def getRequest (port : Nat) : IO Http.Request :=
  expectRequest (S3.getObject (endpoint port) objectRef)

private def bytesSource (pieces : Array ByteArray) : Http.BodySource :=
  { length := some (pieces.foldl (fun total piece => total + piece.size) 0)
    openReader := do
      let index ← IO.mkRef 0
      pure { next := do
        let i ← index.get
        if h : i < pieces.size then
          index.set (i + 1)
          pure (.piece pieces[i])
        else
          pure .end } }

private def putSourceRequest (port : Nat) : Http.Request :=
  { method := .put
    url := S3.objectUrl (endpoint port) objectRef
    bodySource := some (bytesSource #[ "hello".toUTF8 ]) }

private def textOf (bytes : ByteArray) : String :=
  String.fromUTF8? bytes |>.getD s!"<{bytes.size} octets>"

private def header? (headers : Array Http.Header) (name : String) : Option String :=
  headers.findSome? fun header =>
    if header.nameEq name then some header.value else none

private def pieceTag : Http.StreamPiece → String
  | .data bytes => "data:" ++ textOf bytes
  | .trailers fields =>
      "trailers:" ++ String.intercalate ","
        (fields.toList.map fun field => field.name ++ "=" ++ field.value)

private def pieceResultText :
    Except TransportError (Option Http.StreamPiece) → String
  | .error error => reprStr error
  | .ok none => "none"
  | .ok (some piece) => reprStr (pieceTag piece)

/-- `TransportStd.Config.deadline` is the exchange-wide budget from the moment `exchange` starts;
the adapter converts it to an absolute monotonic instant. `some 500` is therefore half a second,
not the absolute uptime number 500. -/
private def stdConfig (deadline : Option Nat := none)
    (cancel : Option TransportStd.Cancel := none) : TransportStd.Config :=
  { deadline := deadline.map Std.Time.Millisecond.Offset.ofNat, cancel }

/-! ## Cases -/

private def checkBuffered (reporter : Reporter) (executable : String) : IO Unit :=
  withPeer reporter executable "normal" fun peer => do
    let request ← getRequest peer.port
    match ← Blob.Transport.Std.runStd (stdConfig) (Blob.Transport.buffered request) with
    | .error error => reporter.fail "std buffered normal" (reprStr error)
    | .ok response => do
        reporter.checkEq "std buffered normal: status" 200 response.status.code
        reporter.checkEq "std buffered normal: content-type" (some "text/plain")
          (header? response.headers "content-type")
        reporter.checkEq "std buffered normal: body" "hello" (textOf response.body)

/-- An application caller of `Blob.Transport.buffered` in `Blob.Transport.Std.StdM`: under a
four-octet body bound, a peer that announces and delivers five octets must be refused with the
typed bound and never assembled into a response. -/
private def checkBounded (reporter : Reporter) (executable : String) : IO Unit :=
  withPeer reporter executable "bounded" fun peer => do
    let request ← getRequest peer.port
    let config : TransportStd.Config := { limits := { maxBodyBytes := 4 } }
    match ← Blob.Transport.Std.runStd config (Blob.Transport.buffered request) with
    | .ok _ =>
        reporter.fail "std buffered bound: over-limit body is refused"
          "the buffered route returned a response for a 5-octet body under a 4-octet bound"
    | .error (.protocol (.wire (.bodyTooLarge limit))) =>
        reporter.checkEq "std buffered bound: over-limit body is refused" 4 limit
    | .error (.protocol (.wire other)) =>
        reporter.fail "std buffered bound: over-limit body is refused"
          s!"expected .bodyTooLarge 4, got wire {reprStr other}"
    | .error error =>
        reporter.fail "std buffered bound: over-limit body is refused"
          s!"expected .bodyTooLarge 4, got {reprStr error}"

private partial def drain (config : TransportStd.Config)
    (stream : Blob.Stream Blob.Transport.Std.StdM) (pieces : Array String) :
    IO (Except TransportError (Array String)) := do
  match ← Blob.Transport.Std.runStd config stream.next with
  | .error error => pure (.error error)
  | .ok none => pure (.ok pieces)
  | .ok (some piece) => drain config stream (pieces.push (pieceTag piece))

private def checkChunked (reporter : Reporter) (executable : String) : IO Unit :=
  withPeer reporter executable "chunked" fun peer => do
    let request ← getRequest peer.port
    match ← Blob.Transport.Std.runStd (stdConfig) (Blob.Transport.streaming request) with
    | .error error => reporter.fail "std streamed chunked" (reprStr error)
    | .ok stream => do
        reporter.checkEq "std streamed chunked: status" 200 stream.response.status.code
        match ← drain (stdConfig) stream #[] with
        | .error error => reporter.fail "std streamed chunked: drain" (reprStr error)
        | .ok pieces =>
            reporter.checkEq "std streamed chunked: piece order"
              #["data:hello", "trailers:X-Trailer=yes"] pieces
        match ← Blob.Transport.Std.runStd (stdConfig) stream.close with
        | _ => pure ()
        match ← Blob.Transport.Std.runStd (stdConfig) stream.close with
        | _ => reporter.pass "std stream close: idempotent"

private def checkPut (reporter : Reporter) (executable : String) : IO Unit :=
  withPeer reporter executable "put" fun peer => do
    let request := putSourceRequest peer.port
    match ← Blob.Transport.Std.runStd (stdConfig) (Blob.Transport.buffered request) with
    | .error error => reporter.fail "std source PUT" (reprStr error)
    | .ok response =>
        reporter.checkEq "std source PUT: peer-observed declared length and body"
          "CL=5 BODY=68656c6c6f" (textOf response.body)

private def checkDeadline (reporter : Reporter) (executable : String) : IO Unit :=
  withPeer reporter executable "hold" fun peer => do
    let request ← getRequest peer.port
    let config := stdConfig (deadline := some 500)
    match ← Blob.Transport.Std.runStd config (Blob.Transport.streaming request) with
    | .error error => reporter.fail "std deadline: opens" (reprStr error)
    | .ok stream => do
        match ← Blob.Transport.Std.runStd config stream.next with
        | .ok (some (.data _)) =>
            match ← Blob.Transport.Std.runStd config stream.next with
            | .error (.protocol .deadlineExpired) =>
                reporter.pass "std deadline: parked read is deadlineExpired"
            | .error error =>
                reporter.fail "std deadline" s!"expected deadlineExpired, got {reprStr error}"
            | .ok _ =>
                reporter.fail "std deadline" "the parked read returned a piece instead of a failure"
        | other =>
            reporter.fail "std deadline: first piece" (pieceResultText other)

private def checkCancellation (reporter : Reporter) (executable : String) : IO Unit :=
  withPeer reporter executable "hold" fun peer => do
    let request ← getRequest peer.port
    let cancel ← TransportStd.Cancel.new
    let config := stdConfig (cancel := some cancel)
    match ← Blob.Transport.Std.runStd config (Blob.Transport.streaming request) with
    | .error error => reporter.fail "std cancellation: opens" (reprStr error)
    | .ok stream => do
        match ← Blob.Transport.Std.runStd config stream.next with
        | .ok (some (.data _)) => do
            let _ ← IO.asTask (do
              IO.sleep 100
              TransportStd.Cancel.signal cancel) _root_.Task.Priority.dedicated
            match ← Blob.Transport.Std.runStd config stream.next with
            | .error (.protocol .cancelled) =>
                reporter.pass "std cancellation: parked read is cancelled"
            | .error error =>
                reporter.fail "std cancellation" s!"expected cancelled, got {reprStr error}"
            | .ok _ =>
                reporter.fail "std cancellation" "the parked read returned a piece instead of a failure"
        | other =>
            reporter.fail "std cancellation: first piece" (pieceResultText other)

private def checkCloseLive (reporter : Reporter) (executable : String) : IO Unit :=
  withPeer reporter executable "hold" fun peer => do
    let request ← getRequest peer.port
    match ← Blob.Transport.Std.runStd (stdConfig) (Blob.Transport.streaming request) with
    | .error error => reporter.fail "std live close: opens" (reprStr error)
    | .ok stream => do
        match ← Blob.Transport.Std.runStd (stdConfig) stream.next with
        | .ok (some (.data _)) => do
            match ← Blob.Transport.Std.runStd (stdConfig) stream.close with
            | _ => pure ()
            match ← Blob.Transport.Std.runStd (stdConfig) stream.close with
            | _ => reporter.pass "std live close: idempotent best-effort release"
        | other => reporter.fail "std live close: first piece" (pieceResultText other)

private def sentinelRequest : IO Http.Request := do
  let header ←
    match Http.Header.of? "Authorization" "AWS4-HMAC-SHA256 Credential=SENTINEL-ACCESS-KEY" with
    | .ok header => pure header
    | .error _ => throw (IO.userError "the sentinel header is invalid")
  pure { method := .get
         url := { scheme := "ftp", host := "127.0.0.1", path := "/" }
         headers := #[header] }

private def checkDetail (reporter : Reporter) : IO Unit := do
  let request ← sentinelRequest
  match ← Blob.Transport.Std.runStd {} (Blob.Transport.buffered request) with
  | .ok _ => reporter.fail "std failure detail" "the unsupported scheme carried an exchange"
  | .error error =>
      reporter.check "std failure detail: no bearer material"
        (!(reprStr error).contains "SENTINEL-ACCESS-KEY")

def run (args : List String) : IO UInt32 := do
  let executable ←
    match args.head? with
    | some path => pure path
    | none => throw (IO.userError "usage: blob-transport-std-check <path to tests/peer peer>")
  let reporter ← Reporter.new
  let boundedPeer ← compileBoundedPeer executable
  checkBuffered reporter executable
  checkBounded reporter boundedPeer
  checkChunked reporter executable
  checkPut reporter executable
  checkDeadline reporter executable
  checkCancellation reporter executable
  checkCloseLive reporter executable
  checkDetail reporter
  let failures ← reporter.failures.get
  let total ← reporter.total.get
  if failures == 0 then
    IO.println s!"{total} checks passed"
    pure 0
  else do
    IO.println s!"{failures} of {total} checks failed"
    pure 1

end BlobTransportStdCheck

def main (args : List String) : IO UInt32 :=
  BlobTransportStdCheck.run args
