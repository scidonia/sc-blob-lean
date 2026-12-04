/-
  Focused integration check: the public listing operation preserves typed XML refusals.

  A downstream consumer calls `Blob.S3.List.listObjectsV2` through `BlobTransportStd` for one
  page. The scripted peer answers a well-formed HTTP 200 whose listing body is malformed (a
  mismatched closing tag) or truncated (ends after an opening `Contents` element). The operation
  must return the listing XML error, never a page and never an S3 `<Error>` response refusal: a
  successful-status body that is not a `ListBucketResult` belongs to the listing decoder, not to
  the error-document reader.

  The parser categories come from the same XML reader the decoder uses; this check adds only the
  propagation through the public one-page operation.
-/
import Blob.S3.List
import BlobTransportStd

open Blob

namespace S3ListDecodeErrors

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

def check (reporter : Reporter) (label : String) (condition : Bool)
    (detail : String) : IO Unit :=
  if condition then reporter.pass label
  else reporter.fail label detail

end Reporter

/-! ## The scripted loopback peer -/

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

/-- Reap a child that already exited on its own, or terminate and reap one that is still
running. An already-exited child is accepted only with exit status zero; a nonzero exit, an
unreadable status, a failed kill, or a failed wait is thrown so the caller reports it. A child
still running when cleanup starts is terminated, so the status reaped then is the consequence of
that termination rather than an exit the child chose: only status zero (a natural success that
won the race before the signal landed) or status 137 (the expected `SIGKILL`) is accepted, and a
natural failure's status is reported. -/
private def stopChild {cfg : IO.Process.StdioConfig} (child : IO.Process.Child cfg) : IO Unit := do
  match ← child.tryWait with
  | some status =>
      if status == 0 then pure ()
      else throw (IO.userError s!"the peer had already exited with status {status}")
  | none => do
      let killed ←
        try
          child.kill
          pure none
        catch error => pure (some error)
      match killed with
      | none => do
          let status ← child.wait
          if status == 0 || status == 137 then pure ()
          else throw (IO.userError
            s!"the peer exited with status {status} after termination")
      | some killError =>
          -- The child may have exited between the status check and the kill.
          match ← child.tryWait with
          | some status =>
              if status == 0 then pure ()
              else throw (IO.userError
                s!"the peer kill failed: {killError}; it had already exited with status {status}")
          | none => throw killError

private def stopPeer (peer : Peer) : IO Unit :=
  stopChild peer.child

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
      let stopped ←
        try
          stopChild child
          pure none
        catch error => pure (some error)
      match stopped with
      | none =>
          throw (IO.userError s!"the peer printed {reprStr text} instead of a port line")
      | some error =>
          throw (IO.userError
            s!"the peer printed {reprStr text} instead of a port line; stopping it failed: {error}")

private def withPeer (reporter : Reporter) (executable mode : String)
    (body : Peer → IO Unit) : IO Unit := do
  try
    let peer ← startPeer executable mode
    let outcome ←
      try
        body peer
        pure none
      catch error => pure (some error)
    let stopped ←
      try
        stopPeer peer
        pure none
      catch error => pure (some error)
    match stopped with
    | none => pure ()
    | some error => reporter.fail s!"peer {mode} stops" (toString error)
    match outcome with
    | none => pure ()
    | some error => reporter.fail s!"peer {mode}" (toString error)
  catch error => reporter.fail s!"peer {mode} starts" (toString error)

/-! ## The consumer's client -/

private def endpoint (port : Nat) : Blob.S3.Endpoint :=
  { scheme := "http", host := "127.0.0.1", port := some port, region := "test" }

private def fixedTimestamp : Blob.SigV4.Timestamp :=
  { date := "20260101", time := "000000" }

private def makeClient (port : Nat) : Blob.Client Blob.Transport.Std.StdM :=
  { endpoint := endpoint port
    credentials :=
      { accessKeyId := "contract-access", secretAccessKey := "contract-secret" }
    clock := pure fixedTimestamp }

private def contractOptions : Blob.S3.ListOptions :=
  { keyPrefix := some "photos/"
    delimiter := some "/"
    maxKeys := some 2 }

/-! ## Expected refusals -/

/-- The body is the listing decoder's malformed-document refusal. -/
private def isMalformedListing
    (result : Except Blob.S3.List.Error Blob.S3.ListPage) : Bool :=
  match result with
  | .error (.xml (.xml (.parse .tagMismatch _ _))) => true
  | _ => false

/-- The body is the listing decoder's truncated-document refusal. -/
private def isTruncatedListing
    (result : Except Blob.S3.List.Error Blob.S3.ListPage) : Bool :=
  match result with
  | .error (.xml (.xml (.parse .noElements _ _))) => true
  | _ => false

private def checkMode (reporter : Reporter) (executable mode label : String)
    (predicate : Except Blob.S3.List.Error Blob.S3.ListPage → Bool) : IO Unit :=
  withPeer reporter executable mode fun peer => do
    let client := makeClient peer.port
    let result ←
      Blob.Transport.Std.runStd {}
        (Blob.S3.List.listObjectsV2 client "bucket" contractOptions)
    reporter.check label (predicate result) (reprStr result)

/-! ## Entry point -/

def run (args : List String) : IO UInt32 := do
  let executable ←
    match args.head? with
    | some path => pure path
    | none => throw (IO.userError
      "usage: blob-s3-list-decode-errors <path to the compiled tests/s3-list peer>")
  let reporter ← Reporter.new
  checkMode reporter executable "malformed"
    "C3: a malformed listing body is the typed listing XML refusal" isMalformedListing
  checkMode reporter executable "truncated"
    "C3: a truncated listing body is the typed listing XML refusal" isTruncatedListing
  let failures ← reporter.failures.get
  let total ← reporter.total.get
  if failures == 0 then
    IO.println s!"{total} checks passed"
    pure 0
  else do
    IO.println s!"{failures} of {total} checks failed"
    pure 1

end S3ListDecodeErrors

def main (args : List String) : IO UInt32 :=
  S3ListDecodeErrors.run args
