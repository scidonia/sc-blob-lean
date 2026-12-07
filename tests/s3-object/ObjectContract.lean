/-
  The B4 contract for `Blob.S3.Object`.

  A downstream consumer package imports `Blob.S3.Object` and `BlobTransportStd`, then drives
  `getObject`, `headObject`, `putObject`, and `deleteObject` from a fixed-clock client over
  actual TCP loopback to the scripted peer in `peer.c`. The peer binds only `127.0.0.1` on an
  ephemeral port, serves one request, and writes a capture of the method, target, observed
  headers, body bytes, and `SignedHeaders` names.

  Each scenario asserts the operation's observable result and, where a request header is part
  of the outcome, the captured value bound to that field and its presence in `SignedHeaders`.
  The capture never carries the Authorization value, the signature, the credential, or a token.
-/
import Blob.S3
import Blob.S3.Object
import Http.Time
import BlobTransportStd

open Blob

namespace BlobS3ObjectContract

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

/-! ## The B4-local loopback peer -/

structure Peer where
  port : Nat
  child : IO.Process.Child { stdin := .piped, stdout := .piped, stderr := .inherit }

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

private def startPeer (executable mode capturePath : String) : IO Peer := do
  let child : IO.Process.Child { stdin := .piped, stdout := .piped, stderr := .inherit } ←
    IO.Process.spawn {
      cmd := executable
      args := #[mode, capturePath]
      stdin := .piped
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

/-- Tell the peer that the consumer has observed the first streamed piece, so it may send the
second chunk. One pipe byte orders the pieces without any delay. -/
private def signalPeer (peer : Peer) : IO Unit := do
  peer.child.stdin.putStr "x"
  peer.child.stdin.flush

private def withPeer (reporter : Reporter) (executable mode capturePath : String)
    (body : Peer → IO Unit) : IO Unit := do
  try
    let peer ← startPeer executable mode capturePath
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

/-! ## Captured request -/

structure Capture where
  method : String := ""
  target : String := ""
  headers : Array (String × String) := #[]
  signed : Array String := #[]
  length : Nat := 0
  bodyHex : String := ""
deriving Repr

private def splitFirst (text : String) : String × String :=
  match text.splitOn " " with
  | [] => ("", "")
  | [one] => (one, "")
  | one :: rest => (one, String.intercalate " " rest)

private def parseCapture (text : String) : Capture :=
  Id.run do
    let mut capture : Capture := {}
    for raw in text.splitOn "\n" do
      let line := raw.trimAscii.toString
      if !line.isEmpty then
        let (tag, rest) := splitFirst line
        match tag with
        | "METHOD" => capture := { capture with method := rest }
        | "TARGET" => capture := { capture with target := rest }
        | "HEADER" =>
            let (name, value) := splitFirst rest
            capture := { capture with headers := capture.headers.push (name.toLower, value) }
        | "SIGNED" => capture := { capture with signed := capture.signed.push rest.toLower }
        | "LENGTH" => capture := { capture with length := rest.toNat?.getD 0 }
        | "BODY" => capture := { capture with bodyHex := rest }
        | _ => pure ()
    return capture

/-- The first forbidden capture marker present in `text`, or `none`. The detector is exercised
affirmatively below and then applied to every real capture before its fields are read. -/
private def forbiddenToken? (text : String) : Option String :=
  let lowered := text.toLower
  let markers := #["authorization", "signature=", "credential=", "akidexample",
                   "contract-secret-value"]
  markers.findSome? fun marker =>
    if (lowered.splitOn marker).length > 1 then some marker else none

/-- The detector's affirmative control: each marker in a synthetic capture must be found in this
same run, before any real capture is accepted. -/
private def checkDetectorControl (reporter : Reporter) : IO Unit := do
  let samples : Array (String × String) := #[
    ("prefix authorization marker", "authorization"),
    ("Signature=deadbeef", "signature="),
    ("Credential=scope", "credential="),
    ("AKIDEXAMPLE", "akidexample"),
    ("contract-secret-value", "contract-secret-value")]
  for (sample, expected) in samples do
    match forbiddenToken? sample with
    | some found =>
        reporter.checkEq s!"capture redaction control: {expected}" expected found
    | none =>
        reporter.fail s!"capture redaction control: {expected}"
          "the detector did not fire on its synthetic capture"

private def readCapture (path : String) : IO Capture := do
  let raw ← IO.FS.readFile path
  match forbiddenToken? raw with
  | some token => throw (IO.userError s!"the peer capture exposed {token}")
  | none => pure (parseCapture raw)

private def header? (capture : Capture) (name : String) : Option String :=
  capture.headers.findSome? fun field =>
    if field.1 == name then some field.2 else none

private def signed? (capture : Capture) (name : String) : Bool :=
  capture.signed.any fun field => field == name

/-! ## Client, request values, and helpers -/

private def objectRef : S3.ObjectRef := { bucket := "bucket", key := "key" }

private def objectClient (port : Nat) : Blob.Client Blob.Transport.Std.StdM :=
  { endpoint :=
      { scheme := "http"
        host := "127.0.0.1"
        port := some port
        region := "test" }
    credentials :=
      { accessKeyId := "AKIDEXAMPLE"
        secretAccessKey := "contract-secret-value" }
    clock := pure { date := "20240101", time := "000000" } }

private def stdConfig : TransportStd.Config :=
  { deadline := some (Std.Time.Millisecond.Offset.ofNat 10000) }

private def runStd (action : Blob.Transport.Std.StdM α) : IO α :=
  Blob.Transport.Std.runStd stdConfig action

private def hexDigit (n : Nat) : Char :=
  if n < 10 then Char.ofNat (48 + n) else Char.ofNat (87 + n)

private def hexOf (bytes : ByteArray) : String :=
  String.join (bytes.toList.map fun byte =>
    let n := byte.toNat
    String.ofList [hexDigit (n / 16), hexDigit (n % 16)])

private def textOf (bytes : ByteArray) : String :=
  String.fromUTF8? bytes |>.getD s!"<{bytes.size} octets>"

private def dataPiece : Http.StreamPiece → Option String
  | .data bytes => some (textOf bytes)
  | .trailers _ => none

private partial def drain (stream : Blob.Stream Blob.Transport.Std.StdM)
    (pieces : Array String) : IO (Except Blob.TransportError (Array String)) := do
  match ← runStd stream.next with
  | .error error => pure (.error error)
  | .ok none => pure (.ok pieces)
  | .ok (some piece) =>
      match dataPiece piece with
      | some text => drain stream (pieces.push text)
      | none => drain stream pieces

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

private def etag : String := "\"abc123\""
private def epochSeconds : Nat := 1700000000
private def expectedHttpDate : String := (Http.Time.rfc1123 epochSeconds).getD ""
private def putBytes : ByteArray := "payload-one".toUTF8
private def sourcePieces : Array ByteArray := #["hello".toUTF8, "world".toUTF8]
private def sourceLength : Nat :=
  sourcePieces.foldl (fun total piece => total + piece.size) 0

/-! ## GET streams -/

/-- A GET hands back a live stream: the head is observable, two body pieces arrive in order,
and the stream reports completion without the module having assembled a response body.
Why: a caller must consume object bytes as they arrive rather than after a buffer. -/
private def checkGetStreams (reporter : Reporter) (executable captureDir : String) : IO Unit :=
  withPeer reporter executable "get" (captureDir ++ "/get.txt") fun peer => do
    let client := objectClient peer.port
    match ← runStd (S3.Object.getObject client objectRef) with
    | .error failure => reporter.fail "get: operation succeeds" (reprStr failure)
    | .ok result => do
        reporter.checkEq "get: status" 200 result.status.code
        let capture ← readCapture (captureDir ++ "/get.txt")
        reporter.checkEq "get: peer captured method" "GET" capture.method
        reporter.checkEq "get: peer captured target" "/bucket/key" capture.target
        match ← runStd result.stream.next with
        | .error error => reporter.fail "get: first data piece" (reprStr error)
        | .ok none =>
            reporter.fail "get: first data piece" "the stream ended before its first piece"
        | .ok (some (.trailers _)) =>
            reporter.fail "get: first data piece" "the first piece was a trailer section"
        | .ok (some (.data bytes)) => do
            let first := textOf bytes
            signalPeer peer
            match ← drain result.stream #[] with
            | .error error => reporter.fail "get: stream drain" (reprStr error)
            | .ok pieces =>
                reporter.checkEq "get: ordered two data pieces and completion"
                  #["alpha", "beta"] (#[first] ++ pieces)
        runStd result.stream.close

/-! ## HEAD metadata -/

/-- A HEAD exposes the response's exact ETag and its `x-amz-meta-*` field.
Why: a caller needs an object's identity and user metadata without reading its body. -/
private def checkHead (reporter : Reporter) (executable captureDir : String) : IO Unit :=
  withPeer reporter executable "head" (captureDir ++ "/head.txt") fun peer => do
    let client := objectClient peer.port
    match ← runStd (S3.Object.headObject client objectRef) with
    | .error failure => reporter.fail "head: operation succeeds" (reprStr failure)
    | .ok metadata => do
        let capture ← readCapture (captureDir ++ "/head.txt")
        reporter.checkEq "head: peer captured method" "HEAD" capture.method
        reporter.checkEq "head: peer captured target" "/bucket/key" capture.target
        reporter.checkEq "head: exact ETag" (some etag) metadata.etag
        reporter.checkEq "head: x-amz-meta-color" #[("color", "blue")]
          metadata.userMetadata

/-! ## Range GET -/

/-- A range GET carries the exact `Range` value, signs the `range` field, and returns the
response body bytes the peer sent.
Why: a partial read must be both requested and signed as the caller specified. -/
private def checkRange (reporter : Reporter) (executable captureDir : String) : IO Unit :=
  withPeer reporter executable "range" (captureDir ++ "/range.txt") fun peer => do
    let client := objectClient peer.port
    let options : S3.Object.GetOptions := { range := some (2, 5) }
    match ← runStd (S3.Object.getObject client objectRef options) with
    | .error failure => reporter.fail "range: operation succeeds" (reprStr failure)
    | .ok result => do
        reporter.checkEq "range: status" 206 result.status.code
        let capture ← readCapture (captureDir ++ "/range.txt")
        reporter.checkEq "range: peer captured method" "GET" capture.method
        reporter.checkEq "range: peer captured target" "/bucket/key" capture.target
        reporter.checkEq "range: peer captured Range value" (some "bytes=2-5")
          (header? capture "range")
        reporter.check "range: signed field range" (signed? capture "range")
        match ← drain result.stream #[] with
        | .error error => reporter.fail "range: stream drain" (reprStr error)
        | .ok pieces =>
            reporter.checkEq "range: response bytes" #["cdef"] pieces
        runStd result.stream.close

/-! ## Conditional GET -/

/-- One conditional GET: the configured field reaches the wire under its own header name with
the exact value, the same name is signed, and no other conditional header is present.
Why: each condition must bind to its own signed field, or a cache or consistency check silently
weakens into a different one. -/
private def checkConditional (reporter : Reporter) (executable captureDir : String)
    (label mode header value : String) (options : S3.Object.GetOptions) : IO Unit :=
  let capturePath := captureDir ++ "/" ++ label ++ ".txt"
  withPeer reporter executable mode capturePath fun peer => do
    let client := objectClient peer.port
    match ← runStd (S3.Object.getObject client objectRef options) with
    | .error failure => reporter.fail s!"{label}: operation succeeds" (reprStr failure)
    | .ok result => do
        reporter.checkEq s!"{label}: status" 200 result.status.code
        let capture ← readCapture capturePath
        reporter.checkEq s!"{label}: peer captured method" "GET" capture.method
        reporter.checkEq s!"{label}: peer captured target" "/bucket/key" capture.target
        reporter.checkEq s!"{label}: captured header value" (some value)
          (header? capture header)
        reporter.check s!"{label}: signed field {header}" (signed? capture header)
        for other in #["if-match", "if-none-match", "if-modified-since",
                        "if-unmodified-since"] do
          if other != header then
            reporter.check s!"{label}: no {other}" ((header? capture other).isNone)
        match ← drain result.stream #[] with
        | .error error => reporter.fail s!"{label}: stream drain" (reprStr error)
        | .ok pieces => reporter.checkEq s!"{label}: completion" #[] pieces
        runStd result.stream.close

/-! ## PUT -/

/-- A whole-body PUT carries the exact bytes, its Content-Type, and its `x-amz-meta-*` field;
the peer observes the declared length and the body together.
Why: a small upload must arrive byte-exact with the type and metadata its caller declared. -/
private def checkPutBytes (reporter : Reporter) (executable captureDir : String) : IO Unit :=
  withPeer reporter executable "put" (captureDir ++ "/put-bytes.txt") fun peer => do
    let client := objectClient peer.port
    let options : S3.Object.PutOptions :=
      { contentType := some "text/plain", metadata := #[("color", "blue")] }
    match ← runStd (S3.Object.putObject client objectRef (.bytes putBytes) options) with
    | .error failure => reporter.fail "put bytes: operation succeeds" (reprStr failure)
    | .ok () => do
        let capture ← readCapture (captureDir ++ "/put-bytes.txt")
        reporter.checkEq "put bytes: peer captured method" "PUT" capture.method
        reporter.checkEq "put bytes: peer captured target" "/bucket/key" capture.target
        reporter.checkEq "put bytes: Content-Type" (some "text/plain")
          (header? capture "content-type")
        reporter.checkEq "put bytes: x-amz-meta-color" (some "blue")
          (header? capture "x-amz-meta-color")
        reporter.checkEq "put bytes: declared Content-Length" (some (toString putBytes.size))
          (header? capture "content-length")
        reporter.checkEq "put bytes: captured body length" putBytes.size capture.length
        reporter.checkEq "put bytes: captured body" (hexOf putBytes) capture.bodyHex
        reporter.check "put bytes: signed content-type" (signed? capture "content-type")
        reporter.check "put bytes: signed x-amz-meta-color"
          (signed? capture "x-amz-meta-color")

/-- A source PUT pulls its two pieces into the exact captured body and declares the source's
length as Content-Length.
Why: a streamed upload must reach the wire without being materialized by the client. -/
private def checkPutSource (reporter : Reporter) (executable captureDir : String) : IO Unit :=
  withPeer reporter executable "put" (captureDir ++ "/put-source.txt") fun peer => do
    let client := objectClient peer.port
    let options : S3.Object.PutOptions :=
      { contentType := some "text/plain", metadata := #[("color", "green")] }
    let source := bytesSource sourcePieces
    match ← runStd (S3.Object.putObject client objectRef (.source source) options) with
    | .error failure => reporter.fail "put source: operation succeeds" (reprStr failure)
    | .ok () => do
        let capture ← readCapture (captureDir ++ "/put-source.txt")
        reporter.checkEq "put source: peer captured method" "PUT" capture.method
        reporter.checkEq "put source: peer captured target" "/bucket/key" capture.target
        reporter.checkEq "put source: Content-Type" (some "text/plain")
          (header? capture "content-type")
        reporter.checkEq "put source: x-amz-meta-color" (some "green")
          (header? capture "x-amz-meta-color")
        reporter.checkEq "put source: declared Content-Length"
          (some (toString sourceLength)) (header? capture "content-length")
        reporter.checkEq "put source: captured body length" sourceLength capture.length
        reporter.checkEq "put source: concatenated captured body"
          (hexOf ("helloworld".toUTF8)) capture.bodyHex
        reporter.check "put source: signed content-type" (signed? capture "content-type")
        reporter.check "put source: signed x-amz-meta-color"
          (signed? capture "x-amz-meta-color")

/-- A typed provider failure: the decoded class, code, and message are each bound to their own
field of the response, so a document that keeps one token while changing another fails.
Why: the response's class and its emitted code are separate promises to the caller. -/
private def expectService (reporter : Reporter) (label : String)
    (expectedClass : S3.Error.ResponseClass) (expectedCode expectedMessage : String)
    (result : Except S3.Object.Failure α) : IO Bool :=
  match result with
  | .error (.service response) => do
      reporter.checkEq s!"{label}: class" expectedClass response.«class»
      reporter.checkEq s!"{label}: code" expectedCode response.code
      reporter.checkEq s!"{label}: message" expectedMessage response.message
      pure true
  | .error failure => do
      reporter.fail s!"{label}: service failure" (reprStr failure)
      pure false
  | .ok _ => do
      reporter.fail s!"{label}: service failure" "the operation succeeded"
      pure false

/-! ## DELETE -/

/-- A DELETE reaches the peer as DELETE and a 2xx answer is the whole successful outcome.
Why: deletion must reach the named object and treat the provider's 2xx as success. -/
private def checkDelete (reporter : Reporter) (executable captureDir : String) : IO Unit :=
  withPeer reporter executable "delete" (captureDir ++ "/delete.txt") fun peer => do
    let client := objectClient peer.port
    match ← runStd (S3.Object.deleteObject client objectRef) with
    | .error failure => reporter.fail "delete: operation succeeds" (reprStr failure)
    | .ok () => do
        let capture ← readCapture (captureDir ++ "/delete.txt")
        reporter.checkEq "delete: peer captured method" "DELETE" capture.method
        reporter.checkEq "delete: peer captured target" "/bucket/key" capture.target

/-- A DELETE of an absent key is the operation succeeding: the provider's 404 `NoSuchKey`
answer is idempotent, and the peer observed the DELETE for the named object.
Why: repeating a delete must not be reported as a failure a caller has to reconcile. -/
private def checkDeleteNoSuchKey (reporter : Reporter) (executable captureDir : String) :
    IO Unit :=
  let capturePath := captureDir ++ "/delete-no-such-key.txt"
  withPeer reporter executable "error-404" capturePath fun peer => do
    let client := objectClient peer.port
    let result ← runStd (S3.Object.deleteObject client objectRef)
    let capture ← readCapture capturePath
    match result with
    | .error failure =>
        reporter.fail "delete absent key: operation succeeds" (reprStr failure)
    | .ok () => reporter.pass "delete absent key: operation succeeds"
    reporter.checkEq "delete absent key: peer captured method" "DELETE" capture.method
    reporter.checkEq "delete absent key: peer captured target" "/bucket/key" capture.target

/-- A DELETE refused because the bucket does not exist stays a typed service failure whose
parsed `NoSuchBucket` code and `notFound` class are preserved, and the peer observed the DELETE
for the named object.
Why: an absent bucket is a caller error, not the idempotent absent key a repeated delete
tolerates. -/
private def checkDeleteNoSuchBucket (reporter : Reporter) (executable captureDir : String) :
    IO Unit :=
  let capturePath := captureDir ++ "/delete-no-such-bucket.txt"
  withPeer reporter executable "error-404-no-such-bucket" capturePath fun peer => do
    let client := objectClient peer.port
    let result ← runStd (S3.Object.deleteObject client objectRef)
    let capture ← readCapture capturePath
    if ← expectService reporter "delete NoSuchBucket" .notFound "NoSuchBucket"
        "The specified bucket does not exist." result then
      reporter.checkEq "delete NoSuchBucket: peer captured method" "DELETE" capture.method
      reporter.checkEq "delete NoSuchBucket: peer captured target" "/bucket/key" capture.target

/-! ## Typed service failures -/

/-- A 404 `NoSuchKey` GET maps onto `notFound` with the provider's code and message, and the
peer-observed request is the GET that produced it.
Why: a missing key must surface as a typed not-found rather than a transport failure. -/
private def checkNotFound (reporter : Reporter) (executable captureDir : String) : IO Unit :=
  withPeer reporter executable "error-404" (captureDir ++ "/error-404.txt") fun peer => do
    let client := objectClient peer.port
    let result ← runStd (S3.Object.getObject client objectRef)
    if ← expectService reporter "404 NoSuchKey" .notFound "NoSuchKey"
        "The specified key does not exist." result then do
      let capture ← readCapture (captureDir ++ "/error-404.txt")
      reporter.checkEq "404 NoSuchKey: peer captured method" "GET" capture.method
      reporter.checkEq "404 NoSuchKey: peer captured target" "/bucket/key" capture.target

/-- A 403 `AccessDenied` GET maps onto `accessDenied` with the provider's code and message, and
the peer-observed request is the GET that produced it.
Why: a refused credential must surface as access denied with the provider's own code. -/
private def checkForbidden (reporter : Reporter) (executable captureDir : String) : IO Unit :=
  withPeer reporter executable "error-403" (captureDir ++ "/error-403.txt") fun peer => do
    let client := objectClient peer.port
    let result ← runStd (S3.Object.getObject client objectRef)
    if ← expectService reporter "403 AccessDenied" .accessDenied "AccessDenied"
        "Access Denied." result then do
      let capture ← readCapture (captureDir ++ "/error-403.txt")
      reporter.checkEq "403 AccessDenied: peer captured method" "GET" capture.method
      reporter.checkEq "403 AccessDenied: peer captured target" "/bucket/key" capture.target

/-- A 412 `PreconditionFailed` PUT maps onto `conflict` with the provider's code and message,
and the peer-observed request is the PUT that produced it.
Why: a lost precondition must surface as a conflict the caller can reconcile. -/
private def checkPrecondition (reporter : Reporter) (executable captureDir : String) : IO Unit :=
  withPeer reporter executable "error-412" (captureDir ++ "/error-412.txt") fun peer => do
    let client := objectClient peer.port
    let result ← runStd (S3.Object.putObject client objectRef (.bytes "payload".toUTF8))
    if ← expectService reporter "412 PreconditionFailed" .conflict "PreconditionFailed"
        "At least one of the pre-conditions you specified did not hold." result then do
      let capture ← readCapture (captureDir ++ "/error-412.txt")
      reporter.checkEq "412 PreconditionFailed: peer captured method" "PUT" capture.method
      reporter.checkEq "412 PreconditionFailed: peer captured target" "/bucket/key" capture.target

/-! ## Entry point -/

def run (args : List String) : IO UInt32 := do
  let executable ←
    match args.head? with
    | some path => pure path
    | none => throw (IO.userError
      "usage: blob-s3-object-contract <compiled peer> <capture-directory>")
  let captureDir ←
    match args.drop 1 |>.head? with
    | some path => pure path
    | none => throw (IO.userError
      "usage: blob-s3-object-contract <compiled peer> <capture-directory>")
  let reporter ← Reporter.new
  checkDetectorControl reporter
  checkGetStreams reporter executable captureDir
  checkHead reporter executable captureDir
  checkRange reporter executable captureDir
  -- Why: a stale write must be refused against the exact ETag version the caller named.
  checkConditional reporter executable captureDir
    "if-match" "if-match" "if-match" etag
    { ifMatch := some etag }
  -- Why: a cache hit must be recognized only for the exact ETag the caller already has.
  checkConditional reporter executable captureDir
    "if-none-match" "if-none-match" "if-none-match" etag
    { ifNoneMatch := some etag }
  -- Why: an unchanged object must be skipped using the exact date the caller sent.
  checkConditional reporter executable captureDir
    "if-modified-since" "if-modified-since" "if-modified-since" expectedHttpDate
    { ifModifiedSince := some epochSeconds }
  -- Why: an overwrite must be refused against the exact date the caller sent.
  checkConditional reporter executable captureDir
    "if-unmodified-since" "if-unmodified-since" "if-unmodified-since" expectedHttpDate
    { ifUnmodifiedSince := some epochSeconds }
  checkPutBytes reporter executable captureDir
  checkPutSource reporter executable captureDir
  checkDelete reporter executable captureDir
  checkDeleteNoSuchKey reporter executable captureDir
  checkDeleteNoSuchBucket reporter executable captureDir
  checkNotFound reporter executable captureDir
  checkForbidden reporter executable captureDir
  checkPrecondition reporter executable captureDir
  let failures ← reporter.failures.get
  let total ← reporter.total.get
  if failures == 0 then
    IO.println s!"{total} checks passed"
    pure 0
  else do
    IO.println s!"{failures} of {total} checks failed"
    pure 1

end BlobS3ObjectContract

def main (args : List String) : IO UInt32 :=
  BlobS3ObjectContract.run args
