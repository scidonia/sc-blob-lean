/-
  The runnable S3 facade example.

  It drives the public `Blob.S3.Client` through one `Blob.Client` over the `Std.Async` adapter:
  PUT the example body, GET it back and compare the bytes, LIST the bucket and bind the returned
  key and size to the same object, then render explicit-instant presigned GET and PUT links.

  The only network is the scripted peer in `peer.c`, bound to `127.0.0.1` on an ephemeral port.
  The peer stores the PUT bytes and serves those same bytes to GET and a matching listing
  response. The presigned links are rendered but never sent, and their bearer text is never
  printed: a failure names the operation, not the URL.
-/
import Blob
import BlobTransportStd

open Blob

namespace S3Example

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

/-! ## The loopback peer -/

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

private def startPeer (executable : String) : IO Peer := do
  let child : IO.Process.Child { stdin := .null, stdout := .piped, stderr := .inherit } ←
    IO.Process.spawn {
      cmd := executable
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

private def withPeer (reporter : Reporter) (executable : String)
    (body : Nat → IO Unit) : IO Unit := do
  try
    let peer ← startPeer executable
    let outcome ←
      try
        body peer.port
        pure none
      catch error => pure (some error)
    stopPeer peer
    match outcome with
    | none => pure ()
    | some error => reporter.fail "peer" (toString error)
  catch error => reporter.fail "peer starts" (toString error)

/-! ## Client and helpers -/

private def exampleBucket : String := "bucket"
private def exampleKey : String := "example.txt"
private def exampleBodyText : String := "facade round-trip body"
private def exampleBody : ByteArray := exampleBodyText.toUTF8
private def exampleObject : Blob.S3.ObjectRef := { bucket := exampleBucket, key := exampleKey }

/-- The explicit instant both presigned links cover: 2023-11-14T22:13:20Z. -/
private def exampleEpoch : Nat := 1700000000

private def exampleClient (port : Nat) : Blob.Client Blob.Transport.Std.StdM :=
  { endpoint :=
      { scheme := "http"
        host := "127.0.0.1"
        port := some port
        region := "test" }
    credentials :=
      { accessKeyId := "AKIDEXAMPLE"
        secretAccessKey := "example-secret-value" }
    clock := pure { date := "20231203", time := "120000" } }

private def stdConfig : TransportStd.Config :=
  { deadline := some (Std.Time.Millisecond.Offset.ofNat 10000) }

private def runStd (action : Blob.Transport.Std.StdM α) : IO α :=
  Blob.Transport.Std.runStd stdConfig action

private def textOf (bytes : ByteArray) : String :=
  String.fromUTF8? bytes |>.getD s!"<{bytes.size} non-UTF-8 octets>"

private partial def drainStream (stream : Blob.Stream Blob.Transport.Std.StdM)
    (body : ByteArray) : IO (Except Blob.TransportError ByteArray) := do
  match ← runStd stream.next with
  | .error error => pure (.error error)
  | .ok none => pure (.ok body)
  | .ok (some (.data bytes)) => drainStream stream (body.append bytes)
  | .ok (some (.trailers _)) => drainStream stream body

/-- Whether `text` contains the literal `part`. The presign checks use this instead of printing
the bearer URL. -/
private def hasSubstring (text part : String) : Bool :=
  (text.splitOn part).length > 1

/-! ## The facade round trip -/

private def checkPut (reporter : Reporter)
    (client : Blob.Client Blob.Transport.Std.StdM) : IO Unit := do
  match ← runStd (Blob.S3.Client.putObject client exampleObject (.bytes exampleBody)) with
  | .error failure => reporter.fail "put: object accepted" (reprStr failure)
  | .ok () => reporter.pass "put: object accepted"

private def checkGet (reporter : Reporter)
    (client : Blob.Client Blob.Transport.Std.StdM) : IO Unit := do
  match ← runStd (Blob.S3.Client.getObject client exampleObject) with
  | .error failure => reporter.fail "get: object read" (reprStr failure)
  | .ok result => do
      reporter.checkEq "get: status" 200 result.status.code
      match ← drainStream result.stream .empty with
      | .error error => reporter.fail "get: body stream" (reprStr error)
      | .ok body =>
          reporter.checkEq "get: body equals the PUT body" exampleBodyText (textOf body)
      runStd result.stream.close

private def checkList (reporter : Reporter)
    (client : Blob.Client Blob.Transport.Std.StdM) : IO Unit := do
  match ← runStd (Blob.S3.Client.listObjectsV2 client exampleBucket) with
  | .error error => reporter.fail "list: page decoded" (reprStr error)
  | .ok page => do
      reporter.checkEq "list: one complete page" false page.isTruncated
      reporter.checkEq "list: key names the PUT object" (some exampleKey)
        (page.objects.findSome? fun object =>
          if object.key == exampleKey then some object.key else none)
      reporter.checkEq "list: size equals the PUT body" (some exampleBody.size)
        (page.objects.findSome? fun object =>
          if object.key == exampleKey then some object.size else none)

private def checkPresign (reporter : Reporter)
    (client : Blob.Client Blob.Transport.Std.StdM) (port : Nat) : IO Unit := do
  match (Blob.S3.Client.presignGet client exampleObject exampleEpoch,
         Blob.S3.Client.presignPut client exampleObject exampleEpoch) with
  | (.ok getUrl, .ok putUrl) => do
      let getText := Blob.S3.Presign.PresignedUrl.render getUrl
      let putText := Blob.S3.Presign.PresignedUrl.render putUrl
      let urlPrefix := s!"http://127.0.0.1:{port}/bucket/{exampleKey}?"
      reporter.check "presign get: loopback object URL" (getText.startsWith urlPrefix)
      reporter.check "presign get: algorithm"
        (hasSubstring getText "X-Amz-Algorithm=AWS4-HMAC-SHA256")
      reporter.check "presign get: explicit instant"
        (hasSubstring getText "X-Amz-Date=20231114T221320Z")
      reporter.check "presign get: signature present"
        (hasSubstring getText "X-Amz-Signature=")
      reporter.check "presign put: loopback object URL" (putText.startsWith urlPrefix)
      reporter.check "presign put: signature present"
        (hasSubstring putText "X-Amz-Signature=")
      reporter.check "presign: method is covered by the signature" (getText != putText)
  | (.error error, _) => reporter.fail "presign get: rendered" (reprStr error)
  | (_, .error error) => reporter.fail "presign put: rendered" (reprStr error)

/-! ## Entry point -/

def run (args : List String) : IO UInt32 := do
  let executable ←
    match args.head? with
    | some path => pure path
    | none => throw (IO.userError "usage: blob-s3-example <compiled loopback peer>")
  let reporter ← Reporter.new
  withPeer reporter executable fun port => do
    let client := exampleClient port
    checkPut reporter client
    checkGet reporter client
    checkList reporter client
    checkPresign reporter client port
  let failures ← reporter.failures.get
  let total ← reporter.total.get
  if failures == 0 then
    IO.println s!"PASS all {total} example checks"
    pure 0
  else
    IO.println s!"FAIL {failures} of {total} example checks"
    pure 1

end S3Example

def main (args : List String) : IO UInt32 :=
  S3Example.run args
