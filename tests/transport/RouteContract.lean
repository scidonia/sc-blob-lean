/-
  The public-route contract for the two `Blob.Transport` adapters.

  A downstream consumer imports the published module roots `BlobTransportStd` and
  `BlobTransportLeanin` and reaches both adapters only through the runtime-free
  `Blob.Transport.buffered` and `Blob.Transport.streaming` class methods. Each adapter is driven
  over the shared `tests/peer/peer.c` scripted loopback peer:

  * a buffered exchange against the peer's `normal` response must yield the observable status,
    `Content-Type` header, and assembled body;
  * a streaming exchange against the peer's `chunked` response must yield the observable status
    and then the body piece and trailer section in engine order, ending after the trailer.

  The package's own checks already cover source-backed `PUT`; this contract does not repeat that.
  It exists so the advertised consumer route — import the package-local module root, call the
  class — is exercised from outside the adapter packages. The peer binds only `127.0.0.1`; no
  case resolves a name or contacts the public network.
-/
import Blob.S3
import BlobTransportStd
import BlobTransportLeanin
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Clock
import LeanIn.Runtime.Io
import LeanIn.Sched.Executor
import LeanIn.Task.Error

open Blob

namespace BlobTransportRouteCheck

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

/-! ## Requests and observed values -/

private def endpoint (port : Nat) : S3.Endpoint :=
  { scheme := "http", host := "127.0.0.1", port := some port, region := "test" }

private def objectRef : S3.ObjectRef := { bucket := "bucket", key := "key" }

private def expectRequest (request : Except String Http.Request) : IO Http.Request :=
  match request with
  | .ok value => pure value
  | .error detail => throw (IO.userError detail)

private def getRequest (port : Nat) : IO Http.Request :=
  expectRequest (S3.getObject (endpoint port) objectRef)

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

/-! ## The Std consumer route -/

/- `Blob.Transport.buffered` through the public `BlobTransportStd` import: the response head and
the assembled body are both observable at this boundary. -/
private def checkStdBuffered (reporter : Reporter) (executable : String) : IO Unit :=
  withPeer reporter executable "normal" fun peer => do
    let request ← getRequest peer.port
    match ← Blob.Transport.Std.runStd {} (Blob.Transport.buffered request) with
    | .error error => reporter.fail "std public buffered normal" (reprStr error)
    | .ok response => do
        reporter.checkEq "std public buffered normal: status" 200 response.status.code
        reporter.checkEq "std public buffered normal: content-type" (some "text/plain")
          (header? response.headers "content-type")
        reporter.checkEq "std public buffered normal: body" "hello" (textOf response.body)

private partial def drainStd (stream : Blob.Stream Blob.Transport.Std.StdM)
    (pieces : Array String) : IO (Except TransportError (Array String)) := do
  match ← Blob.Transport.Std.runStd {} stream.next with
  | .error error => pure (.error error)
  | .ok none => pure (.ok pieces)
  | .ok (some piece) => drainStd stream (pieces.push (pieceTag piece))

/- `Blob.Transport.streaming` through the same public root: the head is observable before the
first piece, and the body data and trailer section arrive in engine order. -/
private def checkStdStreamed (reporter : Reporter) (executable : String) : IO Unit :=
  withPeer reporter executable "chunked" fun peer => do
    let request ← getRequest peer.port
    match ← Blob.Transport.Std.runStd {} (Blob.Transport.streaming request) with
    | .error error => reporter.fail "std public streamed chunked" (reprStr error)
    | .ok stream => do
        reporter.checkEq "std public streamed chunked: status" 200 stream.response.status.code
        match ← drainStd stream #[] with
        | .error error => reporter.fail "std public streamed chunked: drain" (reprStr error)
        | .ok pieces =>
            reporter.checkEq "std public streamed chunked: data and trailer order"
              #["data:hello", "trailers:X-Trailer=yes"] pieces
        match ← Blob.Transport.Std.runStd {} stream.close with
        | _ => pure ()

/-! ## The LeanIn consumer route -/

private abbrev CheckExecutor := LeanIn.Runtime.Executor 256

private def leaninConfig : TransportLeanin.Config :=
  { connectTimeout := Std.Time.Millisecond.Offset.ofNat 5000 }

private def newStop : IO (LeanIn.Task.Task Unit) := do
  let cell ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let token ← LeanIn.Task.Cancel.new
  pure { cell, token }

private def liveControls (stop : LeanIn.Task.Task Unit) : IO TransportLeanin.Controls := do
  let hooks ← LeanIn.Runtime.Hooks.new
  pure { hooks := hooks
         clock := LeanIn.Runtime.Clock.live hooks
         stop := stop }

/-- Run a class action under the consumer's configuration and controls on the caller-owned
carrier loop, flattening only an effect-level adapter failure at this boundary. -/
private def runLeaninValue (lp : LeanIn.Runtime.Io.CarrierLoop) (executor : CheckExecutor)
    (controls : TransportLeanin.Controls)
    (action : Blob.Transport.Leanin.LeaninM (Except TransportError α)) :
    IO (Except TransportError α) := do
  match ← LeanIn.Runtime.runOn lp executor
      (Blob.Transport.Leanin.runLeanin leaninConfig controls action) with
  | .error error => pure (.error (Blob.Transport.Leanin.errorOf error))
  | .ok value => pure value

private def runLeaninConfigured (lp : LeanIn.Runtime.Io.CarrierLoop)
    (executor : CheckExecutor) (controls : TransportLeanin.Controls)
    (action : Blob.Transport.Leanin.LeaninM α) :
    IO (Except TransportError α) := do
  match ← LeanIn.Runtime.runOn lp executor
      (Blob.Transport.Leanin.runLeanin leaninConfig controls action) with
  | .error error => pure (.error (Blob.Transport.Leanin.errorOf error))
  | .ok value => pure (.ok value)

private def checkLeaninBuffered (reporter : Reporter) (lp : LeanIn.Runtime.Io.CarrierLoop)
    (executor : CheckExecutor) (executable : String) : IO Unit :=
  withPeer reporter executable "normal" fun peer => do
    let request ← getRequest peer.port
    let controls ← liveControls (← newStop)
    match ← runLeaninValue lp executor controls (Blob.Transport.buffered request) with
    | .error error => reporter.fail "leanin public buffered normal" (reprStr error)
    | .ok response => do
        reporter.checkEq "leanin public buffered normal: status" 200 response.status.code
        reporter.checkEq "leanin public buffered normal: content-type" (some "text/plain")
          (header? response.headers "content-type")
        reporter.checkEq "leanin public buffered normal: body" "hello" (textOf response.body)

private partial def drainLeanin (lp : LeanIn.Runtime.Io.CarrierLoop) (executor : CheckExecutor)
    (controls : TransportLeanin.Controls) (stream : Blob.Stream Blob.Transport.Leanin.LeaninM)
    (pieces : Array String) : IO (Except TransportError (Array String)) := do
  match ← runLeaninValue lp executor controls stream.next with
  | .error error => pure (.error error)
  | .ok none => pure (.ok pieces)
  | .ok (some piece) => drainLeanin lp executor controls stream (pieces.push (pieceTag piece))

private def checkLeaninStreamed (reporter : Reporter) (lp : LeanIn.Runtime.Io.CarrierLoop)
    (executor : CheckExecutor) (executable : String) : IO Unit :=
  withPeer reporter executable "chunked" fun peer => do
    let request ← getRequest peer.port
    let controls ← liveControls (← newStop)
    match ← runLeaninValue lp executor controls (Blob.Transport.streaming request) with
    | .error error => reporter.fail "leanin public streamed chunked" (reprStr error)
    | .ok stream => do
        reporter.checkEq "leanin public streamed chunked: status" 200 stream.response.status.code
        match ← drainLeanin lp executor controls stream #[] with
        | .error error => reporter.fail "leanin public streamed chunked: drain" (reprStr error)
        | .ok pieces =>
            reporter.checkEq "leanin public streamed chunked: data and trailer order"
              #["data:hello", "trailers:X-Trailer=yes"] pieces
        match ← runLeaninConfigured lp executor controls stream.close with
        | _ => pure ()

/-! ## Entry point -/

def run (args : List String) : IO UInt32 := do
  let executable ←
    match args.head? with
    | some path => pure path
    | none => throw (IO.userError
      "usage: blob-transport-route-check <path to the compiled tests/peer peer>")
  let reporter ← Reporter.new
  checkStdBuffered reporter executable
  checkStdStreamed reporter executable
  let executor ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  -- The default pinned TCP client is owner-affine, so each LeanIn route gets one caller-owned
  -- carrier loop across its stream's open, pull, and close operations.
  LeanIn.Runtime.withCarrierLoop fun lp => checkLeaninBuffered reporter lp executor executable
  LeanIn.Runtime.withCarrierLoop fun lp => checkLeaninStreamed reporter lp executor executable
  let failures ← reporter.failures.get
  let total ← reporter.total.get
  if failures == 0 then
    IO.println s!"{total} checks passed"
    pure 0
  else do
    IO.println s!"{failures} of {total} checks failed"
    pure 1

end BlobTransportRouteCheck

def main (args : List String) : IO UInt32 :=
  BlobTransportRouteCheck.run args
