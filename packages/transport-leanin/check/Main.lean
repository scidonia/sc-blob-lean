/-
  Loopback conformance checks for the configured LeanIn transport.

  Every case goes through the application path: `Blob.Transport.buffered` or
  `Blob.Transport.streaming` in `Blob.Transport.Leanin.LeaninM`, run by `runLeanin` on the
  caller's executor. The existing cases use the shared `tests/peer/peer.c`; the bounded
  buffered-body case uses the package-local `check/bounded-peer.c`. Each peer is started by path,
  binds only 127.0.0.1, and serves one connection.
-/
import Blob.S3
import BlobTransportLeanin
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Clock
import LeanIn.Sched.Executor
import LeanIn.Task.Error

open Blob

namespace BlobTransportLeaninCheck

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
  let output := s!"{artifacts}/blob-transport-leanin-bounded-peer"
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

/-! ## Runtime -/

private abbrev CheckExecutor := LeanIn.Runtime.Executor 256

private def config (connectTimeoutMs : Nat := 5000) : TransportLeanin.Config :=
  { connectTimeout := Std.Time.Millisecond.Offset.ofNat connectTimeoutMs }

private def newStop : IO (LeanIn.Task.Task Unit) := do
  let cell ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let token ← LeanIn.Task.Cancel.new
  pure { cell, token }

/-- `Controls.readDeadline` is a relative bound on each carrier read, not an exchange-wide
budget; `some 500` therefore bounds the next read, not the whole exchange. The live clock is the
caller's, as the adapter requires. -/
private def liveControls (stop : LeanIn.Task.Task Unit)
    (readDeadline : Option Nat := none) : IO TransportLeanin.Controls := do
  let hooks ← LeanIn.Runtime.Hooks.new
  pure { hooks := hooks
         clock := LeanIn.Runtime.Clock.live hooks
         stop := stop
         readDeadline := readDeadline.map Std.Time.Millisecond.Offset.ofNat }

/-- Run one configured class action and bring an effect-level adapter failure back into the
value at this boundary. -/
private def runConfigured (executor : CheckExecutor) (controls : TransportLeanin.Controls)
    (action : Blob.Transport.Leanin.LeaninM α) : IO (Except TransportError α) := do
  match ← LeanIn.Runtime.run executor (Blob.Transport.Leanin.runLeanin (config) controls action) with
  | .ok value => pure (.ok value)
  | .error error => pure (.error (Blob.Transport.Leanin.errorOf error))

/-- Run a class method, whose value is itself `Except TransportError`, and flatten only the
effect-level failure at the boundary. -/
private def runValue (executor : CheckExecutor) (controls : TransportLeanin.Controls)
    (action : Blob.Transport.Leanin.LeaninM (Except TransportError α)) :
    IO (Except TransportError α) := do
  match ← runConfigured executor controls action with
  | .error error => pure (.error error)
  | .ok value => pure value

/-! ## Cases -/

private def checkBuffered (reporter : Reporter) (executor : CheckExecutor)
    (executable : String) : IO Unit :=
  withPeer reporter executable "normal" fun peer => do
    let request ← getRequest peer.port
    let controls ← liveControls (← newStop)
    match ← runValue executor controls (Blob.Transport.buffered request) with
    | .error error => reporter.fail "leanin buffered normal" (reprStr error)
    | .ok response => do
        reporter.checkEq "leanin buffered normal: status" 200 response.status.code
        reporter.checkEq "leanin buffered normal: content-type" (some "text/plain")
          (header? response.headers "content-type")
        reporter.checkEq "leanin buffered normal: body" "hello" (textOf response.body)

/-- An application caller of `Blob.Transport.buffered` in `Blob.Transport.Leanin.LeaninM`: under
a four-octet body bound, a peer that announces and delivers five octets must be refused with the
typed bound and never assembled into a response. -/
private def checkBounded (reporter : Reporter) (executor : CheckExecutor)
    (executable : String) : IO Unit :=
  withPeer reporter executable "bounded" fun peer => do
    let request ← getRequest peer.port
    let controls ← liveControls (← newStop)
    let bounded : TransportLeanin.Config := { limits := { maxBodyBytes := 4 } }
    let action : Blob.Transport.Leanin.LeaninM (Except TransportError Http.Response) :=
      Blob.Transport.buffered request
    match ← LeanIn.Runtime.run executor
        (Blob.Transport.Leanin.runLeanin bounded controls action) with
    | .error error =>
        reporter.fail "leanin buffered bound: over-limit body is refused"
          s!"expected .bodyTooLarge 4, got effect failure {reprStr (Blob.Transport.Leanin.errorOf error)}"
    | .ok (.ok _) =>
        reporter.fail "leanin buffered bound: over-limit body is refused"
          "the buffered route returned a response for a 5-octet body under a 4-octet bound"
    | .ok (.error (.protocol (.wire (.bodyTooLarge limit)))) =>
        reporter.checkEq "leanin buffered bound: over-limit body is refused" 4 limit
    | .ok (.error (.protocol (.wire other))) =>
        reporter.fail "leanin buffered bound: over-limit body is refused"
          s!"expected .bodyTooLarge 4, got wire {reprStr other}"
    | .ok (.error error) =>
        reporter.fail "leanin buffered bound: over-limit body is refused"
          s!"expected .bodyTooLarge 4, got {reprStr error}"

/-- An application caller of `Blob.Transport.buffered` in `Blob.Transport.Leanin.LeaninM`: under
a four-octet body bound, a peer announces six octets, delivers the first five `hello`, and holds
the connection open. The call must return the typed over-limit refusal and nothing else, and the
peer must observe the caller releasing the carrier before the sixth completion octet arrived: an
effect failure, a response, any other failure, and a close the peer forced by sending the
completion octet all fail the case. -/
private def checkEarlyRelease (reporter : Reporter) (executor : CheckExecutor)
    (executable : String) : IO Unit :=
  withPeer reporter executable "early-release" fun peer => do
    let request ← getRequest peer.port
    let controls ← liveControls (← newStop)
    let bounded : TransportLeanin.Config := { limits := { maxBodyBytes := 4 } }
    let action : Blob.Transport.Leanin.LeaninM (Except TransportError Http.Response) :=
      Blob.Transport.buffered request
    let outcome ← LeanIn.Runtime.run executor
      (Blob.Transport.Leanin.runLeanin bounded controls action)
    match outcome with
    | .ok (.error (.protocol (.wire (.bodyTooLarge 4)))) =>
        reporter.pass "leanin buffered early release: exact typed outcome"
    | .error error =>
        reporter.fail "leanin buffered early release: exact typed outcome"
          s!"expected .ok (.error (.protocol (.wire (.bodyTooLarge 4)))), got effect failure {reprStr (Blob.Transport.Leanin.errorOf error)}"
    | .ok (.ok response) =>
        reporter.fail "leanin buffered early release: exact typed outcome"
          s!"expected .ok (.error (.protocol (.wire (.bodyTooLarge 4)))), got a response with status {response.status.code}"
    | .ok (.error (.protocol (.wire other))) =>
        reporter.fail "leanin buffered early release: exact typed outcome"
          s!"expected .bodyTooLarge 4, got wire {reprStr other}"
    | .ok (.error error) =>
        reporter.fail "leanin buffered early release: exact typed outcome"
          s!"expected .bodyTooLarge 4, got {reprStr error}"
    let observation ← readLineFrom peer.child.stdout 128
    let report := observation.trimAscii.toString
    let expected := "closed-before-completion=true"
    if report == expected then
      reporter.pass "leanin buffered early release: peer observes close before completion"
    else
      reporter.fail "leanin buffered early release: peer observes close before completion"
        s!"expected {expected}, got {report}"

private partial def drain (executor : CheckExecutor) (controls : TransportLeanin.Controls)
    (stream : Blob.Stream Blob.Transport.Leanin.LeaninM) (pieces : Array String) :
    IO (Except TransportError (Array String)) := do
  match ← runValue executor controls stream.next with
  | .error error => pure (.error error)
  | .ok none => pure (.ok pieces)
  | .ok (some piece) => drain executor controls stream (pieces.push (pieceTag piece))

private def checkChunked (reporter : Reporter) (executor : CheckExecutor)
    (executable : String) : IO Unit :=
  withPeer reporter executable "chunked" fun peer => do
    let request ← getRequest peer.port
    let controls ← liveControls (← newStop)
    match ← runValue executor controls (Blob.Transport.streaming request) with
    | .error error => reporter.fail "leanin streamed chunked" (reprStr error)
    | .ok stream => do
        reporter.checkEq "leanin streamed chunked: status" 200 stream.response.status.code
        match ← drain executor controls stream #[] with
        | .error error => reporter.fail "leanin streamed chunked: drain" (reprStr error)
        | .ok pieces =>
            reporter.checkEq "leanin streamed chunked: piece order"
              #["data:hello", "trailers:X-Trailer=yes"] pieces
        match ← runConfigured executor controls stream.close with
        | .error error => reporter.fail "leanin stream close: first" (reprStr error)
        | .ok () =>
            match ← runConfigured executor controls stream.close with
            | .error error => reporter.fail "leanin stream close: second" (reprStr error)
            | .ok () => reporter.pass "leanin stream close: idempotent"

private def checkPut (reporter : Reporter) (executor : CheckExecutor)
    (executable : String) : IO Unit :=
  withPeer reporter executable "put" fun peer => do
    let request := putSourceRequest peer.port
    let controls ← liveControls (← newStop)
    match ← runValue executor controls (Blob.Transport.buffered request) with
    | .error error => reporter.fail "leanin source PUT" (reprStr error)
    | .ok response =>
        reporter.checkEq "leanin source PUT: peer-observed declared length and body"
          "CL=5 BODY=68656c6c6f" (textOf response.body)

private def checkDeadline (reporter : Reporter) (executor : CheckExecutor)
    (executable : String) : IO Unit :=
  withPeer reporter executable "hold" fun peer => do
    let request ← getRequest peer.port
    let controls ← liveControls (← newStop) (readDeadline := some 500)
    match ← runValue executor controls (Blob.Transport.streaming request) with
    | .error error => reporter.fail "leanin read deadline: opens" (reprStr error)
    | .ok stream => do
        match ← runValue executor controls stream.next with
        | .ok (some (.data _)) =>
            match ← runValue executor controls stream.next with
            | .error (.protocol .deadlineExpired) =>
                reporter.pass "leanin read deadline: per-read bound is deadlineExpired"
            | .error error =>
                reporter.fail "leanin read deadline" s!"expected deadlineExpired, got {reprStr error}"
            | .ok _ =>
                reporter.fail "leanin read deadline" "the bounded read returned a piece"
        | other =>
            reporter.fail "leanin read deadline: first piece" (pieceResultText other)

private def checkCancellation (reporter : Reporter) (executor : CheckExecutor)
    (executable : String) : IO Unit :=
  withPeer reporter executable "hold" fun peer => do
    let request ← getRequest peer.port
    let stop ← newStop
    let controls ← liveControls stop
    match ← runValue executor controls (Blob.Transport.streaming request) with
    | .error error => reporter.fail "leanin cancellation: opens" (reprStr error)
    | .ok stream => do
        match ← runValue executor controls stream.next with
        | .ok (some (.data _)) => do
            let _ ← IO.asTask (do
              IO.sleep 100
              stop.token.set
              LeanIn.Task.Join.resolveFirst stop.cell
                (LeanIn.Runtime.sharedPush executor) ()) _root_.Task.Priority.dedicated
            match ← runValue executor controls stream.next with
            | .error (.protocol .cancelled) =>
                reporter.pass "leanin cancellation: parked read is cancelled"
            | .error error =>
                reporter.fail "leanin cancellation" s!"expected cancelled, got {reprStr error}"
            | .ok _ =>
                reporter.fail "leanin cancellation" "the parked read returned a piece"
        | other =>
            reporter.fail "leanin cancellation: first piece" (pieceResultText other)

private def checkCloseLive (reporter : Reporter) (executor : CheckExecutor)
    (executable : String) : IO Unit :=
  withPeer reporter executable "hold" fun peer => do
    let request ← getRequest peer.port
    let controls ← liveControls (← newStop)
    match ← runValue executor controls (Blob.Transport.streaming request) with
    | .error error => reporter.fail "leanin live close: opens" (reprStr error)
    | .ok stream => do
        match ← runValue executor controls stream.next with
        | .ok (some (.data _)) => do
            match ← runConfigured executor controls stream.close with
            | .error error => reporter.fail "leanin live close: first" (reprStr error)
            | .ok () =>
                match ← runConfigured executor controls stream.close with
                | .error error => reporter.fail "leanin live close: second" (reprStr error)
                | .ok () => reporter.pass "leanin live close: releases carrier and is idempotent"
        | other => reporter.fail "leanin live close: first piece" (pieceResultText other)

private def sentinelRequest : IO Http.Request := do
  let header ←
    match Http.Header.of? "Authorization" "AWS4-HMAC-SHA256 Credential=SENTINEL-ACCESS-KEY" with
    | .ok header => pure header
    | .error _ => throw (IO.userError "the sentinel header is invalid")
  pure { method := .get
         url := { scheme := "ftp", host := "127.0.0.1", path := "/" }
         headers := #[header] }

private def checkDetail (reporter : Reporter) (executor : CheckExecutor) : IO Unit := do
  let request ← sentinelRequest
  let controls ← liveControls (← newStop)
  match ← runValue executor controls (Blob.Transport.buffered request) with
  | .ok _ => reporter.fail "leanin failure detail" "the unsupported scheme carried an exchange"
  | .error error =>
      reporter.check "leanin failure detail: no bearer material"
        (!(reprStr error).contains "SENTINEL-ACCESS-KEY")

def run (args : List String) : IO UInt32 := do
  let executable ←
    match args.head? with
    | some path => pure path
    | none => throw (IO.userError "usage: blob-transport-leanin-check <path to tests/peer peer>")
  let reporter ← Reporter.new
  let executor ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let boundedPeer ← compileBoundedPeer executable
  checkBuffered reporter executor executable
  checkBounded reporter executor boundedPeer
  checkEarlyRelease reporter executor boundedPeer
  checkChunked reporter executor executable
  checkPut reporter executor executable
  checkDeadline reporter executor executable
  checkCancellation reporter executor executable
  checkCloseLive reporter executor executable
  checkDetail reporter executor
  let failures ← reporter.failures.get
  let total ← reporter.total.get
  if failures == 0 then
    IO.println s!"{total} checks passed"
    pure 0
  else do
    IO.println s!"{failures} of {total} checks failed"
    pure 1

end BlobTransportLeaninCheck

def main (args : List String) : IO UInt32 :=
  BlobTransportLeaninCheck.run args
