/-
  The B4 contract for `Blob.S3.Object`.

  A downstream consumer package imports `Blob.S3.Object` and `BlobTransportStd`, then drives
  `getObject`, `headObject`, `putObject`, and `deleteObject` from a fixed-clock client over
  actual TCP loopback to the scripted peer in `peer.c`. The peer binds only `127.0.0.1` on an
  ephemeral port, serves one request, and writes a capture of the method, target, observed
  headers, body bytes, and `SignedHeaders` names.

  Each scenario asserts the operation's observable result and, where a request header is part
  of the outcome, the captured value bound to that field and its presence in `SignedHeaders`.
  The capture never carries the Authorization value, the signature, the credential, or a token:
  the peer reduces the credential scope to three match booleans without writing it, comparing
  the scope region against both the caller's configured request region and the provider's own
  region. The refusal cases and the multi-delete control give their client the same loopback
  endpoint as the descriptor, so a request that reaches the peer is the request the descriptor
  names. The two supported AWS tagging routes instead point their client at a second decoy
  peer; both peers capture the request, so a request that followed the client instead of the
  descriptor is observable.
-/
import Blob.S3
import Blob.S3.Object
import Blob.Provider
import Http.Time
import Http.Wire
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

private def startPeer (executable mode capturePath : String)
    (scope : Option (String × String × String)) : IO Peer := do
  let args :=
    match scope with
    | some (requestRegion, providerRegion, service) =>
        #[mode, capturePath, requestRegion, providerRegion, service]
    | none => #[mode, capturePath]
  let child : IO.Process.Child { stdin := .piped, stdout := .piped, stderr := .inherit } ←
    IO.Process.spawn {
      cmd := executable
      args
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

/-- Run one scenario against a freshly started peer that is told the request region the caller
configures, the region the provider serves the bucket from, and the service to expect. The peer
emits only the three match booleans; it never writes the scope. -/
private def withPeerScoped (reporter : Reporter) (executable mode capturePath : String)
    (scope : Option (String × String × String)) (body : Peer → IO Unit) : IO Unit := do
  try
    let peer ← startPeer executable mode capturePath scope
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

private def withPeer (reporter : Reporter) (executable mode capturePath : String)
    (body : Peer → IO Unit) : IO Unit :=
  withPeerScoped reporter executable mode capturePath none body

/-! ## Captured request -/

structure Capture where
  method : String := ""
  target : String := ""
  headers : Array (String × String) := #[]
  signed : Array String := #[]
  /-- Whether the request's credential scope region matched the caller's configured request
  region the peer was told to expect; `none` when the peer was given no expectation. -/
  scopeMatchesRequestRegion : Option Bool := none
  /-- Whether the request's credential scope region matched the region the provider serves the
  bucket from, which the peer was told to expect separately. -/
  scopeMatchesProviderRegion : Option Bool := none
  /-- Whether the request's credential scope service matched the peer's expectation. -/
  scopeMatchesService : Option Bool := none
  length : Nat := 0
  bodyHex : String := ""
  /-- How many requests the peer accepted and answered on its listener. -/
  requests : Nat := 0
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
        | "SCOPE_MATCHES_REQUEST_REGION" =>
            capture := { capture with scopeMatchesRequestRegion := some (rest == "true") }
        | "SCOPE_MATCHES_PROVIDER_REGION" =>
            capture := { capture with scopeMatchesProviderRegion := some (rest == "true") }
        | "SCOPE_MATCHES_SERVICE" =>
            capture := { capture with scopeMatchesService := some (rest == "true") }
        | "LENGTH" => capture := { capture with length := rest.toNat?.getD 0 }
        | "BODY" => capture := { capture with bodyHex := rest }
        | "REQUESTS" => capture := { capture with requests := rest.toNat?.getD 0 }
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

/-- The concatenation the source yields in order, so the expected body is derived from the
pieces the source delivers rather than retyped. -/
private def sourceBytes : ByteArray :=
  sourcePieces.foldl (fun bytes piece => bytes.append piece) ByteArray.empty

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

/-! ## Caller-supplied PUT conditions -/

/-- The caller's own `Content-MD5` value. It is deliberately not the digest of the body the PUT
carries, so a module that computed or replaced the field could not forward this value.
Why: the contract must distinguish forwarding from computation. -/
private def callerMd5 : String := "ZGVhZGJlZWY="

/-- The caller's own `If-None-Match` value, kept exactly as supplied. -/
private def callerIfNoneMatch : String := "\"etag-not-on-the-wire\""

/-- A replayable body that counts the reader it opens. -/
private def countingBytesSource (opens : IO.Ref Nat) (pieces : Array ByteArray) : Http.BodySource :=
  { length := some (pieces.foldl (fun total piece => total + piece.size) 0)
    openReader := do
      opens.modify (· + 1)
      let index ← IO.mkRef 0
      pure { next := do
        let i ← index.get
        if h : i < pieces.size then
          index.set (i + 1)
          pure (.piece pieces[i])
        else
          pure .end } }

/-- One PUT forwards the caller's `Content-MD5` and `If-None-Match` values verbatim, and both
names join the signed headers. The caller's Content-MD5 is not the body's digest: forwarding it
unchanged is the observable outcome, so a module that computed a digest would fail.
Why: an integrity field and an ETag nonmatch precondition are only meaningful when the exact
values the caller supplied reach the signed request. -/
private def checkPutCallerConditions (reporter : Reporter) (executable captureDir : String) :
    IO Unit :=
  let capturePath := captureDir ++ "/put-conditions.txt"
  withPeer reporter executable "put" capturePath fun peer => do
    let client := objectClient peer.port
    let options : S3.Object.PutOptions :=
      { contentMd5 := some callerMd5, ifNoneMatch := some callerIfNoneMatch }
    match ← runStd (S3.Object.putObject client objectRef (.bytes putBytes) options) with
    | .error failure =>
        reporter.fail "put conditions: operation succeeds" (reprStr failure)
    | .ok () => do
        let capture ← readCapture capturePath
        reporter.checkEq "put conditions: peer captured method" "PUT" capture.method
        reporter.checkEq "put conditions: peer captured target" "/bucket/key" capture.target
        reporter.checkEq "put conditions: exact caller Content-MD5"
          (some callerMd5) (header? capture "content-md5")
        reporter.checkEq "put conditions: exact caller If-None-Match"
          (some callerIfNoneMatch) (header? capture "if-none-match")
        reporter.check "put conditions: signed content-md5"
          (signed? capture "content-md5")
        reporter.check "put conditions: signed if-none-match"
          (signed? capture "if-none-match")
        reporter.checkEq "put conditions: captured body" (hexOf putBytes) capture.bodyHex

/-- A create-only precondition is the wildcard `*`, a distinct caller value from the entity-tag
nonmatch precondition above. It reaches the signed PUT exactly, alongside the same caller-supplied
integrity field and body, and joins the signed headers with it.
Why: wildcard create-only semantics are only requested when the exact value the caller supplied
reaches the signed request, and it must not be replaced by the ETag case. -/
private def checkPutWildcardCondition (reporter : Reporter) (executable captureDir : String) :
    IO Unit :=
  let capturePath := captureDir ++ "/put-wildcard-conditions.txt"
  withPeer reporter executable "put" capturePath fun peer => do
    let client := objectClient peer.port
    let options : S3.Object.PutOptions :=
      { contentMd5 := some callerMd5, ifNoneMatch := some "*" }
    match ← runStd (S3.Object.putObject client objectRef (.bytes putBytes) options) with
    | .error failure =>
        reporter.fail "put wildcard conditions: operation succeeds" (reprStr failure)
    | .ok () => do
        let capture ← readCapture capturePath
        reporter.checkEq "put wildcard conditions: peer captured method" "PUT" capture.method
        reporter.checkEq "put wildcard conditions: peer captured target" "/bucket/key"
          capture.target
        reporter.checkEq "put wildcard conditions: exact caller Content-MD5"
          (some callerMd5) (header? capture "content-md5")
        reporter.checkEq "put wildcard conditions: exact If-None-Match wildcard"
          (some "*") (header? capture "if-none-match")
        reporter.check "put wildcard conditions: signed content-md5"
          (signed? capture "content-md5")
        reporter.check "put wildcard conditions: signed if-none-match"
          (signed? capture "if-none-match")
        reporter.checkEq "put wildcard conditions: captured body"
          (hexOf putBytes) capture.bodyHex

/-- A source-backed PUT forwards the same two caller values without opening the source to hash
it: the source is opened once for the send, the body is signed `UNSIGNED-PAYLOAD`, and the exact
caller bytes arrive.
Why: a streamed upload must not be read a second time just to compute a digest, and the caller's
declared condition must survive the source form. -/
private def checkSourcePutCallerConditions (reporter : Reporter) (executable captureDir : String) :
    IO Unit :=
  let capturePath := captureDir ++ "/put-source-conditions.txt"
  withPeer reporter executable "put" capturePath fun peer => do
    let client := objectClient peer.port
    let opens ← IO.mkRef 0
    let options : S3.Object.PutOptions :=
      { contentMd5 := some callerMd5, ifNoneMatch := some callerIfNoneMatch }
    match ← runStd
        (S3.Object.putObject client objectRef
          (.source (countingBytesSource opens sourcePieces)) options) with
    | .error failure =>
        reporter.fail "source put conditions: operation succeeds" (reprStr failure)
    | .ok () => do
        let capture ← readCapture capturePath
        reporter.checkEq "source put conditions: peer captured method" "PUT" capture.method
        reporter.checkEq "source put conditions: exact caller Content-MD5"
          (some callerMd5) (header? capture "content-md5")
        reporter.checkEq "source put conditions: exact caller If-None-Match"
          (some callerIfNoneMatch) (header? capture "if-none-match")
        reporter.check "source put conditions: signed content-md5"
          (signed? capture "content-md5")
        reporter.check "source put conditions: signed if-none-match"
          (signed? capture "if-none-match")
        reporter.checkEq "source put conditions: unsigned payload"
          (some "UNSIGNED-PAYLOAD") (header? capture "x-amz-content-sha256")
        reporter.checkEq "source put conditions: one source open" 1 (← opens.get)
        reporter.checkEq "source put conditions: captured body"
          (hexOf sourceBytes) capture.bodyHex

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

/-- The fixed provider-shaped refusal code a wrong-region request is answered with. The code is
the document's own text; which provider answers this way is the live rows' observation, not this
peer's claim. -/
private def wrongRegionCode : String := "PermanentRedirect"

/-- The fixed message carried by that refusal. The peer contacts no provider, so this text is
this contract's own fixed answer rather than a provider's wording. -/
private def wrongRegionMessage : String :=
  "The bucket is not served from this region; use its region endpoint."

/-- The region the caller configures on its endpoint for this scenario, and the region it
therefore signs the request for. -/
private def configuredRegion : String := "us-east-1"

/-- The region the bucket's provider serves it from, which differs from the caller's configured
`us-east-1`; the peer compares the request's scope region against each one separately. -/
private def providerRegion : String := "auto"

/-- A caller whose endpoint names `us-east-1` signs the PUT for that scope, and the peer — which
expects the caller's `us-east-1` request region, the bucket's provider region `auto`, and
service `s3` — answers with a provider-shaped 301 `PermanentRedirect`. On the same captured
request, the peer reports the scope region matching the request region (`true`), matching the
provider region (`false`), and the service matching `s3` (`true`); the exact refusal code and
message arrive as `.service` for the PUT to `/bucket/key`.
Why: a caller must see the provider's own refusal for a region the bucket does not use, and the
scope on the wire is the one the configured endpoint names. -/
private def checkWrongRegionRedirect (reporter : Reporter) (executable captureDir : String) :
    IO Unit :=
  let capturePath := captureDir ++ "/wrong-region-redirect.txt"
  withPeerScoped reporter executable "error-301-permanent-redirect" capturePath
      (some (configuredRegion, providerRegion, "s3")) fun peer => do
    let base := objectClient peer.port
    let client := { base with endpoint := { base.endpoint with region := configuredRegion } }
    let result ← runStd (S3.Object.putObject client objectRef (.bytes putBytes))
    let capture ← readCapture capturePath
    reporter.checkEq "wrong region: peer captured method" "PUT" capture.method
    reporter.checkEq "wrong region: peer captured target" "/bucket/key" capture.target
    reporter.checkEq "wrong region: credential scope region equals the configured us-east-1"
      (some true) capture.scopeMatchesRequestRegion
    reporter.checkEq "wrong region: credential scope region differs from the provider auto"
      (some false) capture.scopeMatchesProviderRegion
    reporter.checkEq "wrong region: credential scope service matches s3"
      (some true) capture.scopeMatchesService
    match result with
    | .error (.service response) => do
        reporter.checkEq "wrong region: exact provider code" wrongRegionCode response.code
        reporter.checkEq "wrong region: exact provider message" wrongRegionMessage
          response.message
    | .error failure =>
        reporter.fail "wrong region: provider refusal" (reprStr failure)
    | .ok () =>
        reporter.fail "wrong region: provider refusal" "the operation succeeded"

/-! ## Provider capability refusals -/

/-- The descriptor resolves and its endpoint is redirected to the loopback peer, keeping the
provider and capability values the descriptor was built with. Path style keeps a leaked request
on `127.0.0.1` for every provider. -/
private def loopbackDescriptor (descriptor : Blob.Provider.Descriptor) (port : Nat) :
    Blob.Provider.Descriptor :=
  { descriptor with
    endpoint :=
      { descriptor.endpoint with
        scheme := "http"
        host := "127.0.0.1"
        port := some port
        pathStyle := true } }

/-- A client over `endpoint` whose credential and clock are the caller's: the clock counts each
read, so a refusal that returns before the clock leaves the counter at zero. The refusal cases
and the multi-delete control pass the descriptor's own loopback endpoint; the AWS tagging routes
pass a decoy endpoint, so a request that follows the client rather than the descriptor lands on
the decoy peer where it is observable. -/
private def countingClockClient (endpoint : Blob.S3.Endpoint) (reads : IO.Ref Nat) :
    Blob.Client Blob.Transport.Std.StdM :=
  { endpoint := endpoint
    credentials :=
      { accessKeyId := "AKIDEXAMPLE"
        secretAccessKey := "contract-secret-value" }
    clock := do
      reads.modify (· + 1)
      pure { date := "20240101", time := "000000" } }

/-- Whether the peer wrote a capture at `path`. A missing file is the only absence: any other
read failure is rethrown rather than reported as "the peer captured nothing". -/
private def fileExists (path : String) : IO Bool := do
  try
    let _ ← IO.FS.readFile path
    pure true
  catch error =>
    match error with
    | .noFileOrDirectory .. => pure false
    | _ => throw error

private def controlBucket : String := "bucket"
private def controlKeys : Array String := #["one.txt", "two.txt"]

/-- The target a multi-object delete writes on the wire: the bucket path followed by the
empty-valued `delete` sub-resource pair, which the query renderer spells `delete=`. -/
private def expectedDeleteTarget : String := "/bucket?delete="

/-- The `Host` authority the production builder renders for the same request: the descriptor
endpoint's host and port, in the form the request head writes. -/
private def expectedDeleteHost (endpoint : Blob.S3.Endpoint) : String :=
  match Blob.S3.deleteObjects endpoint controlBucket controlKeys with
  | .ok request => Http.Wire.requestAuthority request.url
  | .error _ => ""

/-- The affirmative control for both detectors: an R2 multi-object delete reaches the loopback
peer, gets its 2xx answer, and reads the clock exactly once, with the client and the descriptor
naming the same endpoint so the pass-through compatibility shim reaches this peer too. The
captured target, `Host`, and credential scope are bound to the descriptor endpoint. Until this
passes, an absent clock read or request on a refusal proves nothing.
Why: the refusal cases below rely on this same peer and counter to observe effects. -/
private def checkMultiDeleteControl (reporter : Reporter) (executable captureDir : String) :
    IO Unit :=
  let capturePath := captureDir ++ "/control-r2-multi-delete.txt"
  match Blob.Provider.r2 "contract-account" .path with
  | .error refusal =>
      reporter.fail "R2 multi-delete control: descriptor resolves" (reprStr refusal)
  | .ok resolved => do
      let scope := some (resolved.endpoint.region, resolved.endpoint.region,
        resolved.endpoint.service)
      withPeerScoped reporter executable "delete-objects" capturePath scope fun peer => do
        let reads ← IO.mkRef 0
        let descriptor := loopbackDescriptor resolved peer.port
        let client := countingClockClient descriptor.endpoint reads
        match ← runStd (S3.Object.deleteObjects client descriptor controlBucket controlKeys) with
        | .error failure =>
            reporter.fail "R2 multi-delete control: operation succeeds" (reprStr failure)
        | .ok () => do
            reporter.pass "R2 multi-delete control: operation succeeds"
            reporter.check "R2 multi-delete control: peer capture present"
              (← fileExists capturePath)
            let capture ← readCapture capturePath
            reporter.checkEq "R2 multi-delete control: peer captured method" "POST" capture.method
            reporter.checkEq "R2 multi-delete control: peer captured target"
              expectedDeleteTarget capture.target
            reporter.checkEq "R2 multi-delete control: Host binds the descriptor endpoint"
              (some (expectedDeleteHost descriptor.endpoint)) (header? capture "host")
            reporter.check "R2 multi-delete control: signed field host"
              (signed? capture "host")
            reporter.checkEq "R2 multi-delete control: credential scope region matches descriptor"
              (some true) capture.scopeMatchesRequestRegion
            reporter.checkEq "R2 multi-delete control: credential scope service matches descriptor"
              (some true) capture.scopeMatchesService
            reporter.checkEq "R2 multi-delete control: captured body"
              (hexOf (Blob.S3.deleteObjectsBody controlKeys).toUTF8) capture.bodyHex
            reporter.checkEq "R2 multi-delete control: clock read once" 1 (← reads.get)

/-- A refused operation binds the exact provider, operation, and reason, and leaves no clock
read and no request for the same peer that the control proved observable. The peer answers any
request that reaches it with a 501 `NotImplemented` document, the answer an unimplemented
operation receives from the service.
Why: a provider's documented absence or unestablished support must be a typed refusal before
any effect, not a request that fails later. -/
private def checkRefused {α : Type} (reporter : Reporter) (executable captureDir : String)
    (label captureName : String)
    (resolved : Except Blob.Provider.Unsupported Blob.Provider.Descriptor)
    (expected : Blob.Provider.Unsupported)
    (action : Blob.Client Blob.Transport.Std.StdM → Blob.Provider.Descriptor →
      Blob.Transport.Std.StdM (Except S3.Object.Failure α)) : IO Unit :=
  let capturePath := captureDir ++ "/" ++ captureName ++ ".txt"
  withPeer reporter executable "error-501" capturePath fun peer => do
    match resolved with
    | .error refusal =>
        reporter.fail s!"{label}: descriptor resolves" (reprStr refusal)
    | .ok descriptor => do
        let reads ← IO.mkRef 0
        let descriptor := loopbackDescriptor descriptor peer.port
        let client := countingClockClient descriptor.endpoint reads
        let outcome ← runStd (action client descriptor)
        let _ ←
          match outcome with
          | .error (.unsupported refusal) => do
              reporter.checkEq s!"{label}: exact provider, operation, and reason"
                expected refusal
              pure true
          | .error failure => do
              reporter.fail s!"{label}: typed unsupported refusal" (reprStr failure)
              pure false
          | .ok _ => do
              reporter.fail s!"{label}: typed unsupported refusal" "the operation succeeded"
              pure false
        reporter.checkEq s!"{label}: clock untouched" 0 (← reads.get)
        reporter.check s!"{label}: no request reached the peer" (!(← fileExists capturePath))

/-! ## Version-bearing writes and reads -/

/-- The string a version token compares on the wire. -/
private def tokenValue : Blob.Condition.PreconditionToken → String
  | .etag value => value
  | .generation value => toString value

/-- An ETag version token, kept exactly as the provider sent it. -/
private def etagVersion (value : String) : Blob.Condition.PreconditionToken := .etag value

/-- A GCS object generation version token. -/
private def generationVersion (value : Nat) : Blob.Condition.PreconditionToken :=
  .generation value

/-- A write that applies only when the current ETag is `value`. -/
private def etagPrecondition (value : String) : Blob.Condition.Precondition :=
  .matches (.etag value)

/-- A write that applies only when the current GCS generation is `value`. -/
private def generationPrecondition (value : Nat) : Blob.Condition.Precondition :=
  .matches (.generation value)

/-- Whether `haystack` carries `needle` as one of its separator-delimited parts. -/
private def mentions (needle haystack : String) : Bool :=
  (haystack.splitOn needle).length > 1

/-- The capture at `path`, or an empty capture when the peer wrote none, so each field check
reports its own outcome instead of a missing file stopping the scenario. -/
private def captureIfPresent (path : String) : IO Capture := do
  if ← fileExists path then readCapture path else pure {}

/-- The header names one signed request's `Authorization` value lists in `SignedHeaders`. -/
private def signedHeaderNames (request : Http.Request) : Array String :=
  Id.run do
    let mut names : Array String := #[]
    match request.header? "authorization" with
    | none => pure ()
    | some authorization =>
        match (authorization.splitOn "SignedHeaders=").drop 1 with
        | [] => pure ()
        | rest :: _ =>
            let segment := (rest.splitOn ",").head?.getD rest
            for name in segment.splitOn ";" do
              if !name.isEmpty then
                names := names.push name.toLower
    return names

/-- The GCS XML endpoint a signing-only scenario names. -/
private def gcsSigningEndpoint : Blob.S3.Endpoint :=
  { scheme := "https", host := "storage.googleapis.com", region := "us", pathStyle := true }

/-- A GCS XML `PUT` request carrying the exact generation condition, built in memory. -/
private def generationSignedRequest : Except String Http.Request := do
  let base ← Blob.S3.putObject gcsSigningEndpoint objectRef putBytes
  match base.withHeader? "x-goog-if-generation-match" "41" with
  | .ok request => pure request
  | .error _ => throw "the generation condition could not be attached"

/-- A GCS XML generation condition is part of the signed header set, not merely a field the
request carries: the signed request's `SignedHeaders` names the exact field.
Why: the provider reconstructs the signature from the headers it is asked to sign, so a
condition outside `SignedHeaders` is not authenticated. -/
private def checkGenerationIsSigned (reporter : Reporter) : IO Unit := do
  match generationSignedRequest with
  | .error detail => reporter.fail "conditional put signing: request carries the field" detail
  | .ok request =>
      match Blob.SigV4.signRequest
          { request
            credentials :=
              { accessKeyId := "AKIDEXAMPLE"
                secretAccessKey := "contract-secret-value" }
            timestamp := { date := "20240101", time := "000000" }
            region := "us" } with
      | .error detail => reporter.fail "conditional put signing: request is signed" detail
      | .ok signed =>
          reporter.check
            "conditional put signing: SignedHeaders names x-goog-if-generation-match"
            ((signedHeaderNames signed).contains "x-goog-if-generation-match")

/-- Two writes chained from the first result's token through distinct loopback peers: the token
the first response returns is the exact `If-Match` the second request carries, and the second
response returns its own token. Neither write performs a HEAD.
Why: a read-modify-write loop needs the write result itself to carry the next version. -/
private def checkPutChain (reporter : Reporter) (executable captureDir : String) : IO Unit := do
  let firstPath := captureDir ++ "/put-chain-first.txt"
  let secondPath := captureDir ++ "/put-chain-second.txt"
  match Blob.Provider.aws "us-east-1" .path with
  | .error refusal =>
      reporter.fail "conditional put chain: descriptor resolves" (reprStr refusal)
  | .ok resolved =>
      withPeer reporter executable "put-version-one" firstPath fun firstPeer => do
        let firstDescriptor := loopbackDescriptor resolved firstPeer.port
        let firstClient := objectClient firstPeer.port
        let first ← runStd
          (S3.Object.putObjectWithVersion firstClient firstDescriptor objectRef (.bytes putBytes))
        reporter.check "conditional put chain: first peer capture present"
          (← fileExists firstPath)
        match first with
        | .error failure => do
            reporter.fail "conditional put chain: first write succeeds" (reprStr failure)
            reporter.fail "conditional put chain: first result token"
              "the write returned no result"
            reporter.fail "conditional put chain: second write" "not attempted"
        | .ok firstMetadata => do
            let firstCapture ← readCapture firstPath
            reporter.checkEq "conditional put chain: first write is a PUT" "PUT"
              firstCapture.method
            reporter.checkEq "conditional put chain: first result token"
              (some (etagVersion "\"version-one\"")) firstMetadata.version
            match firstMetadata.version with
            | none =>
                reporter.fail "conditional put chain: chained token"
                  "the first result carried no version token"
            | some token => do
                let options : S3.Object.PutOptions :=
                  { precondition := some (.matches token) }
                withPeer reporter executable "put-version-two" secondPath fun secondPeer => do
                  let secondDescriptor := loopbackDescriptor resolved secondPeer.port
                  let secondClient := objectClient secondPeer.port
                  let second ← runStd
                    (S3.Object.putObjectWithVersion secondClient secondDescriptor objectRef
                      (.bytes putBytes) options)
                  reporter.check "conditional put chain: second peer capture present"
                    (← fileExists secondPath)
                  match second with
                  | .error failure =>
                      reporter.fail "conditional put chain: second write succeeds"
                        (reprStr failure)
                  | .ok secondMetadata => do
                      let secondCapture ← readCapture secondPath
                      reporter.checkEq "conditional put chain: second write is a PUT" "PUT"
                        secondCapture.method
                      reporter.checkEq "conditional put chain: chained If-Match"
                        (some (tokenValue token)) (header? secondCapture "if-match")
                      reporter.check "conditional put chain: signed chained If-Match"
                        (signed? secondCapture "if-match")
                      reporter.checkEq "conditional put chain: second result token"
                        (some (etagVersion "\"version-two\"")) secondMetadata.version

/-- Run one scenario against a descriptor peer that answers, plus a decoy peer the client's
endpoint names. Both peers capture, so where the request arrived is observable. -/
private def withDescriptorAndDecoy (reporter : Reporter) (executable : String)
    (descriptorMode decoyMode : String) (descriptorPath decoyPath : String)
    (scope : Option (String × String × String)) (body : Peer → Peer → IO Unit) : IO Unit :=
  withPeerScoped reporter executable decoyMode decoyPath none fun decoy =>
    withPeerScoped reporter executable descriptorMode descriptorPath scope fun descriptor =>
      body descriptor decoy

/-- The descriptor's endpoint is the write target even when the client names another endpoint
that would answer the same way.
Why: the descriptor carries the provider and endpoint a conditional write is validated and
signed against. -/
private def checkDescriptorEndpointWrite (reporter : Reporter) (executable captureDir : String) :
    IO Unit := do
  let descriptorPath := captureDir ++ "/put-descriptor-endpoint.txt"
  let decoyPath := captureDir ++ "/put-descriptor-decoy.txt"
  match Blob.Provider.aws "us-east-1" .path with
  | .error refusal =>
      reporter.fail "conditional put endpoint: descriptor resolves" (reprStr refusal)
  | .ok resolved => do
      let scope := some (resolved.endpoint.region, resolved.endpoint.region,
        resolved.endpoint.service)
      withDescriptorAndDecoy reporter executable "put" "put" descriptorPath decoyPath scope
        fun descriptorPeer decoy => do
          let descriptor := loopbackDescriptor resolved descriptorPeer.port
          let client := objectClient decoy.port
          match ← runStd
              (S3.Object.putObjectWithVersion client descriptor objectRef (.bytes putBytes)) with
          | .error failure =>
              reporter.fail "conditional put endpoint: operation succeeds" (reprStr failure)
          | .ok _ => reporter.pass "conditional put endpoint: operation succeeds"
          reporter.check "conditional put endpoint: descriptor peer capture present"
            (← fileExists descriptorPath)
          let capture ← captureIfPresent descriptorPath
          reporter.checkEq "conditional put endpoint: descriptor peer captured method" "PUT"
            capture.method
          reporter.check "conditional put endpoint: decoy peer captured nothing"
            (!(← fileExists decoyPath))

/-- An ETag precondition reaches the signed request as the exact caller value, and the response
token is the provider's response ETag.
Why: an ETag compare is only a compare-and-set when the caller's token is the one signed. -/
private def checkEtagMatch (reporter : Reporter) (executable captureDir : String) : IO Unit := do
  let inputTag := "\"input-version\""
  let responseTag := "\"response-one\""
  let capturePath := captureDir ++ "/put-etag-match.txt"
  match Blob.Provider.aws "us-east-1" .path with
  | .error refusal =>
      reporter.fail "conditional put ETag: descriptor resolves" (reprStr refusal)
  | .ok resolved =>
      withPeer reporter executable "put-response-etag" capturePath fun peer => do
        let descriptor := loopbackDescriptor resolved peer.port
        let client := objectClient peer.port
        let options : S3.Object.PutOptions :=
          { precondition := some (etagPrecondition inputTag) }
        match ← runStd
            (S3.Object.putObjectWithVersion client descriptor objectRef (.bytes putBytes)
              options) with
        | .error failure =>
            reporter.fail "conditional put ETag: operation succeeds" (reprStr failure)
        | .ok metadata => do
            let capture ← readCapture capturePath
            reporter.checkEq "conditional put ETag: captured If-Match" (some inputTag)
              (header? capture "if-match")
            reporter.check "conditional put ETag: signed If-Match"
              (signed? capture "if-match")
            reporter.checkEq "conditional put ETag: response ETag preserved"
              (some responseTag) metadata.etag
            reporter.checkEq "conditional put ETag: result token"
              (some (etagVersion responseTag)) metadata.version

/-- A GCS generation precondition is signed as the generation condition, and the result carries
the response generation while the response ETag stays a separate field.
Why: the GCS XML API compares a write against a generation, not against an ETag. -/
private def checkGenerationMatch (reporter : Reporter) (executable captureDir : String) :
    IO Unit := do
  let inputGeneration := 41
  let responseGeneration := 42
  let responseTag := "\"gcs-etag\""
  let capturePath := captureDir ++ "/put-generation-match.txt"
  match Blob.Provider.gcsXml "us" .path with
  | .error refusal =>
      reporter.fail "conditional put generation: descriptor resolves" (reprStr refusal)
  | .ok resolved =>
      withPeer reporter executable "put-gcs-generation" capturePath fun peer => do
        let descriptor := loopbackDescriptor resolved peer.port
        let client := objectClient peer.port
        let options : S3.Object.PutOptions :=
          { precondition := some (generationPrecondition inputGeneration) }
        match ← runStd
            (S3.Object.putObjectWithVersion client descriptor objectRef (.bytes putBytes)
              options) with
        | .error failure =>
            reporter.fail "conditional put generation: operation succeeds" (reprStr failure)
        | .ok metadata => do
            let capture ← readCapture capturePath
            reporter.checkEq "conditional put generation: captured generation condition"
              (some (toString inputGeneration))
              (header? capture "x-goog-if-generation-match")
            reporter.check "conditional put generation: signed generation condition"
              (signed? capture "x-goog-if-generation-match")
            reporter.checkEq "conditional put generation: response ETag preserved"
              (some responseTag) metadata.etag
            reporter.checkEq "conditional put generation: result token"
              (some (generationVersion responseGeneration)) metadata.version

/-- A create-only precondition on the GCS XML API is generation `0`, signed as the same field.
Why: create-only is the reserved generation zero, not the read-side `If-None-Match`. -/
private def checkGenerationCreateOnly (reporter : Reporter) (executable captureDir : String) :
    IO Unit := do
  let capturePath := captureDir ++ "/put-generation-create-only.txt"
  match Blob.Provider.gcsXml "us" .path with
  | .error refusal =>
      reporter.fail "conditional put create only: descriptor resolves" (reprStr refusal)
  | .ok resolved =>
      withPeer reporter executable "put" capturePath fun peer => do
        let descriptor := loopbackDescriptor resolved peer.port
        let client := objectClient peer.port
        let options : S3.Object.PutOptions := { precondition := some (.createOnly) }
        match ← runStd
            (S3.Object.putObjectWithVersion client descriptor objectRef (.bytes putBytes)
              options) with
        | .error failure =>
            reporter.fail "conditional put create only: operation succeeds" (reprStr failure)
        | .ok _ =>
            let capture ← readCapture capturePath
            reporter.checkEq "conditional put create only: captured generation zero" (some "0")
              (header? capture "x-goog-if-generation-match")
            reporter.check "conditional put create only: signed generation condition"
              (signed? capture "x-goog-if-generation-match")

/-- A provider whose conditional-write support is not established is refused before the clock,
the request builder, the signer, or the transport, naming the provider and the reason.
Why: a write must never drop a condition it cannot honor. -/
private def checkUnsupportedConditionalWrite (reporter : Reporter) (executable captureDir :
    String) : IO Unit := do
  let capturePath := captureDir ++ "/put-unsupported.txt"
  match Blob.Provider.r2 "contract-account" .path with
  | .error refusal =>
      reporter.fail "conditional put refusal: descriptor resolves" (reprStr refusal)
  | .ok resolved =>
      withPeer reporter executable "put" capturePath fun peer => do
        let descriptor := loopbackDescriptor resolved peer.port
        let reads ← IO.mkRef 0
        let client := countingClockClient descriptor.endpoint reads
        let options : S3.Object.PutOptions := { precondition := some (.createOnly) }
        match ← runStd
            (S3.Object.putObjectWithVersion client descriptor objectRef (.bytes putBytes)
              options) with
        | .error (.unsupported refusal) =>
            reporter.checkEq "conditional put refusal: exact provider, capability, and reason"
              (Blob.Provider.Unsupported.conditionalWrite .r2 .unverified) refusal
        | .error failure =>
            reporter.fail "conditional put refusal: typed unsupported refusal"
              (reprStr failure)
        | .ok _ =>
            reporter.fail "conditional put refusal: typed unsupported refusal"
              "the operation succeeded"
        reporter.checkEq "conditional put refusal: clock untouched" 0 (← reads.get)
        reporter.check "conditional put refusal: no request reached the peer"
          (!(← fileExists capturePath))

/-- The compatibility `putObject` route refuses a shared precondition with an actionable build
failure naming the result-bearing route, before the clock or the wire.
Why: the descriptor-less route cannot honor a condition, so it must not silently drop one. -/
private def checkLegacyPreconditionRefusal (reporter : Reporter) (executable captureDir : String) :
    IO Unit := do
  let capturePath := captureDir ++ "/put-legacy-precondition.txt"
  withPeer reporter executable "put" capturePath fun peer => do
    let endpoint : Blob.S3.Endpoint :=
      { scheme := "http", host := "127.0.0.1", port := some peer.port, region := "test" }
    let reads ← IO.mkRef 0
    let client := countingClockClient endpoint reads
    let options : S3.Object.PutOptions :=
      { precondition := some (etagPrecondition "\"stale-version\"") }
    match ← runStd (S3.Object.putObject client objectRef (.bytes putBytes) options) with
    | .error (.build detail) =>
        reporter.check "legacy conditional put: refusal names the result-bearing route"
          (mentions "putObjectWithVersion" detail)
    | .error failure =>
        reporter.fail "legacy conditional put: build refusal" (reprStr failure)
    | .ok () =>
        reporter.fail "legacy conditional put: build refusal" "the operation succeeded"
    reporter.checkEq "legacy conditional put: clock untouched" 0 (← reads.get)
    reporter.check "legacy conditional put: no request reached the peer"
      (!(← fileExists capturePath))

/-- One `GET` response's metadata binds the ETag field and the version token to the same fixed
answer.
Why: a caller chains a write from the token a read returned. -/
private def checkGetVersion (reporter : Reporter) (executable capturePath label mode : String)
    (expectedEtag : String) (expectedVersion : Blob.Condition.PreconditionToken) : IO Unit :=
  withPeer reporter executable mode capturePath fun peer => do
    let client := objectClient peer.port
    match ← runStd (S3.Object.getObject client objectRef) with
    | .error failure => reporter.fail s!"{label}: operation succeeds" (reprStr failure)
    | .ok result => do
        reporter.checkEq s!"{label}: status" 200 result.status.code
        reporter.checkEq s!"{label}: exact ETag" (some expectedEtag) result.metadata.etag
        reporter.checkEq s!"{label}: version token" (some expectedVersion)
          result.metadata.version
        match ← drain result.stream #[] with
        | .error error => reporter.fail s!"{label}: stream drain" (reprStr error)
        | .ok _ => reporter.pass s!"{label}: stream completes"
        runStd result.stream.close

/-- One `HEAD` response's metadata binds the ETag field and the version token to the same fixed
answer, without reading a body.
Why: a caller chains a write from the token a HEAD returned. -/
private def checkHeadVersion (reporter : Reporter) (executable capturePath label mode : String)
    (expectedEtag : String) (expectedVersion : Blob.Condition.PreconditionToken) : IO Unit :=
  withPeer reporter executable mode capturePath fun peer => do
    let client := objectClient peer.port
    match ← runStd (S3.Object.headObject client objectRef) with
    | .error failure => reporter.fail s!"{label}: operation succeeds" (reprStr failure)
    | .ok metadata => do
        reporter.checkEq s!"{label}: exact ETag" (some expectedEtag) metadata.etag
        reporter.checkEq s!"{label}: version token" (some expectedVersion) metadata.version

/-- One conditional write's typed service answer, its provider fields, and the conditional
request that produced it.
Why: a lost race and an absent conditioned key are different caller decisions, so the class,
code, and message must each survive. -/
private def checkConditionalPutService (reporter : Reporter) (executable captureDir : String)
    (label captureName mode : String) (expectedClass : S3.Error.ResponseClass)
    (expectedCode expectedMessage condition : String) : IO Unit :=
  let capturePath := captureDir ++ "/" ++ captureName ++ ".txt"
  match Blob.Provider.aws "us-east-1" .path with
  | .error refusal => reporter.fail s!"{label}: descriptor resolves" (reprStr refusal)
  | .ok resolved =>
      withPeer reporter executable mode capturePath fun peer => do
        let descriptor := loopbackDescriptor resolved peer.port
        let client := objectClient peer.port
        let options : S3.Object.PutOptions :=
          { precondition := some (etagPrecondition condition) }
        let result ← runStd
          (S3.Object.putObjectWithVersion client descriptor objectRef (.bytes putBytes) options)
        if ← expectService reporter label expectedClass expectedCode expectedMessage result then do
          let capture ← readCapture capturePath
          reporter.checkEq s!"{label}: peer captured method" "PUT" capture.method
          reporter.checkEq s!"{label}: peer captured target" "/bucket/key" capture.target
          reporter.checkEq s!"{label}: captured conditional If-Match" (some condition)
            (header? capture "if-match")
          reporter.check s!"{label}: signed conditional If-Match" (signed? capture "if-match")

/-- A lost race is returned after exactly one exchange: the peer answers 412 and stays
listening until the caller stops it, so any synchronous retry would be counted.
Why: the caller, not the client, decides whether to re-read or re-create. -/
private def checkSingleExchange (reporter : Reporter) (executable captureDir : String) :
    IO Unit := do
  let capturePath := captureDir ++ "/put-single-exchange.txt"
  let condition := "\"raced-version\""
  match Blob.Provider.aws "us-east-1" .path with
  | .error refusal =>
      reporter.fail "single exchange put: descriptor resolves" (reprStr refusal)
  | .ok resolved =>
      withPeer reporter executable "put-count-412" capturePath fun peer => do
        let descriptor := loopbackDescriptor resolved peer.port
        let client := objectClient peer.port
        let options : S3.Object.PutOptions :=
          { precondition := some (etagPrecondition condition) }
        let result ← runStd
          (S3.Object.putObjectWithVersion client descriptor objectRef (.bytes putBytes) options)
        let _ ← expectService reporter "single exchange put" .conflict "PreconditionFailed"
          "At least one of the pre-conditions you specified did not hold." result
        signalPeer peer
        let _ ← peer.child.wait
        let capture ← readCapture capturePath
        reporter.checkEq "single exchange put: one request observed" 1 capture.requests

/-! ## Supported AWS object tagging routes -/

private def taggingTags : Array (String × String) := #[("color", "blue")]

/-- The fixed `<Tagging>` document the descriptor peer answers a tagging `GET` with. -/
private def taggingResponse : String :=
  "<Tagging><TagSet><Tag><Key>color</Key><Value>blue</Value></Tag></TagSet></Tagging>"

/-- The exact tag-set document a supported PUT must carry: a single `<Tag>` binding `color` to
`blue` inside the nested `<Tagging><TagSet>` form. -/
private def expectedTaggingBody : String :=
  "<Tagging><TagSet><Tag><Key>color</Key><Value>blue</Value></Tag></TagSet></Tagging>"

/-- The target a tagging PUT writes on the wire: the object path followed by the empty-valued
`tagging` sub-resource pair, which the query renderer spells `tagging=`. -/
private def expectedPutTaggingTarget : String := "/bucket/key?tagging="

/-- The target a tagging GET writes on the wire: the object path followed by the empty-valued
`tagging` sub-resource pair. -/
private def expectedGetTaggingTarget : String := "/bucket/key?tagging="

/-- The `Host` authority the production builder renders for a tagging request: the descriptor
endpoint's host and port, in the form the request head writes. -/
private def expectedTaggingHost (endpoint : Blob.S3.Endpoint) : String :=
  match Blob.S3.putObjectTagging endpoint objectRef taggingTags with
  | .ok request => Http.Wire.requestAuthority request.url
  | .error _ => ""

/-- The endpoint the tagging clients name: a loopback peer distinct from the descriptor's, with
region and service values the descriptor peer never expects. A request that followed the client
instead of the descriptor lands there and is captured. -/
private def decoyEndpoint (port : Nat) : Blob.S3.Endpoint :=
  { scheme := "http"
    host := "127.0.0.1"
    port := some port
    region := "decoy-region"
    service := "decoy-service" }

/-- Run one tagging scenario against the descriptor peer, which answers and captures, and a
decoy peer that captures any request the client's endpoint diverts to it. -/
private def withTaggingPeers (reporter : Reporter) (executable descriptorMode : String)
    (descriptorPath decoyPath : String) (scope : Option (String × String × String))
    (body : Peer → Peer → IO Unit) : IO Unit :=
  withPeerScoped reporter executable "error-501" decoyPath none fun decoy =>
    withPeerScoped reporter executable descriptorMode descriptorPath scope fun descriptor =>
      body descriptor decoy

/-- The capture at `path`, or an empty capture when the peer wrote none, so each field check
reports its own failure rather than the scenario stopping at a missing file. -/
private def captureAt (path : String) : IO Capture := do
  if ← fileExists path then readCapture path else pure {}

/-- A supported AWS tagging PUT follows the descriptor, not the client's endpoint: the
descriptor peer observes `PUT ?tagging` carrying exactly one `color=blue` tag, the descriptor
`Host`, and the descriptor credential scope; the decoy peer the client names receives nothing,
and the clock is read once.
Why: an AWS-supported route must reach the provider the descriptor names. -/
private def checkAwsPutTagging (reporter : Reporter) (executable captureDir : String) :
    IO Unit := do
  let descriptorPath := captureDir ++ "/aws-put-tagging-descriptor.txt"
  let decoyPath := captureDir ++ "/aws-put-tagging-decoy.txt"
  match Blob.Provider.aws "us-east-1" .path with
  | .error refusal =>
      reporter.fail "AWS tagging PUT: descriptor resolves" (reprStr refusal)
  | .ok resolved => do
      let scope := some (resolved.endpoint.region, resolved.endpoint.region,
        resolved.endpoint.service)
      withTaggingPeers reporter executable "put-tagging" descriptorPath decoyPath scope
        fun descriptorPeer decoy => do
          let descriptor := loopbackDescriptor resolved descriptorPeer.port
          let reads ← IO.mkRef 0
          let client := countingClockClient (decoyEndpoint decoy.port) reads
          match ← runStd
              (S3.Object.putObjectTagging client descriptor objectRef taggingTags) with
          | .error failure =>
              reporter.fail "AWS tagging PUT: operation succeeds" (reprStr failure)
          | .ok () => reporter.pass "AWS tagging PUT: operation succeeds"
          reporter.check "AWS tagging PUT: descriptor peer capture present"
            (← fileExists descriptorPath)
          let capture ← captureAt descriptorPath
          reporter.checkEq "AWS tagging PUT: peer captured method" "PUT" capture.method
          reporter.checkEq "AWS tagging PUT: peer captured target"
            expectedPutTaggingTarget capture.target
          reporter.checkEq "AWS tagging PUT: Host binds the descriptor endpoint"
            (some (expectedTaggingHost descriptor.endpoint)) (header? capture "host")
          reporter.check "AWS tagging PUT: signed field host" (signed? capture "host")
          reporter.checkEq "AWS tagging PUT: credential scope region matches descriptor"
            (some true) capture.scopeMatchesRequestRegion
          reporter.checkEq "AWS tagging PUT: credential scope service matches descriptor"
            (some true) capture.scopeMatchesService
          reporter.checkEq "AWS tagging PUT: body carries exactly one color=blue tag"
            (hexOf expectedTaggingBody.toUTF8) capture.bodyHex
          reporter.check "AWS tagging PUT: decoy peer captured nothing"
            (!(← fileExists decoyPath))
          reporter.checkEq "AWS tagging PUT: clock read once" 1 (← reads.get)

/-- A supported AWS tagging GET follows the descriptor, not the client's endpoint: the
descriptor peer observes `GET ?tagging`, the descriptor `Host`, and the descriptor credential
scope, and the response bytes are the tag document the descriptor peer answered with; the decoy
peer the client names receives nothing, and the clock is read once.
Why: an AWS-supported route must read the provider the descriptor names. -/
private def checkAwsGetTagging (reporter : Reporter) (executable captureDir : String) :
    IO Unit := do
  let descriptorPath := captureDir ++ "/aws-get-tagging-descriptor.txt"
  let decoyPath := captureDir ++ "/aws-get-tagging-decoy.txt"
  match Blob.Provider.aws "us-east-1" .path with
  | .error refusal =>
      reporter.fail "AWS tagging GET: descriptor resolves" (reprStr refusal)
  | .ok resolved => do
      let scope := some (resolved.endpoint.region, resolved.endpoint.region,
        resolved.endpoint.service)
      withTaggingPeers reporter executable "get-tagging" descriptorPath decoyPath scope
        fun descriptorPeer decoy => do
          let descriptor := loopbackDescriptor resolved descriptorPeer.port
          let reads ← IO.mkRef 0
          let client := countingClockClient (decoyEndpoint decoy.port) reads
          match ← runStd (S3.Object.getObjectTagging client descriptor objectRef) with
          | .error failure =>
              reporter.fail "AWS tagging GET: operation succeeds" (reprStr failure)
          | .ok body => do
              reporter.checkEq "AWS tagging GET: response bytes"
                taggingResponse (textOf body)
          reporter.check "AWS tagging GET: descriptor peer capture present"
            (← fileExists descriptorPath)
          let capture ← captureAt descriptorPath
          reporter.checkEq "AWS tagging GET: peer captured method" "GET" capture.method
          reporter.checkEq "AWS tagging GET: peer captured target"
            expectedGetTaggingTarget capture.target
          reporter.checkEq "AWS tagging GET: Host binds the descriptor endpoint"
            (some (expectedTaggingHost descriptor.endpoint)) (header? capture "host")
          reporter.check "AWS tagging GET: signed field host" (signed? capture "host")
          reporter.checkEq "AWS tagging GET: credential scope region matches descriptor"
            (some true) capture.scopeMatchesRequestRegion
          reporter.checkEq "AWS tagging GET: credential scope service matches descriptor"
            (some true) capture.scopeMatchesService
          reporter.check "AWS tagging GET: decoy peer captured nothing"
            (!(← fileExists decoyPath))
          reporter.checkEq "AWS tagging GET: clock read once" 1 (← reads.get)

/-! ## Object and bucket ACLs -/

/-- The fixed ACL document the descriptor peer returns verbatim for either ACL read. -/
private def aclDocument : String :=
  "<AccessControlPolicy><Owner><ID>owner-id</ID></Owner>"
    ++ "<AccessControlList><Grant><Grantee><ID>grantee-id</ID></Grantee>"
    ++ "<Permission>READ</Permission></Grant></AccessControlList>"
    ++ "</AccessControlPolicy>"

/-- The caller's own ACL document, which a write must send byte for byte. -/
private def callerAclDocument : String :=
  "<AccessControlPolicy><Owner><ID>caller-owner</ID></Owner></AccessControlPolicy>"

/-- The target an object ACL operation writes: the object path followed by the bare `acl`
sub-resource the documented APIs show, with no `=`. -/
private def expectedObjectAclTarget : String := "/bucket/key?acl"

/-- The target a bucket ACL operation writes: the bucket path followed by the bare `acl`
sub-resource. -/
private def expectedBucketAclTarget : String := "/bucket?acl"

/-- The object `?acl` URL in the constructing-pair form the request is signed over; the wire
target narrows it to the bare subresource. Its authority is the `Host` the request binds. -/
private def objectAclUrl (endpoint : Blob.S3.Endpoint) : Http.Url :=
  Blob.S3.withParams (Blob.S3.objectUrl endpoint objectRef) #[("acl", "")]

/-- The bucket `?acl` URL in the constructing-pair form the request is signed over. -/
private def bucketAclUrl (endpoint : Blob.S3.Endpoint) : Http.Url :=
  Blob.S3.withParams (Blob.S3.bucketUrl endpoint controlBucket) #[("acl", "")]

/-- The ACL subresource's canonical signing form, and the signer's refusal of raw query text.
The wire target is the bare subresource while the signature is computed over the constructing
pair, which SigV4 canonicalizes as `acl=`; the signer cannot sign the bare form directly, so a
signed request whose wire target is bare can only come from signing the pair form first.
Why: the documented APIs name the bare subresource on the wire, while the signature must still
match what a provider reconstructs from it. -/
private def checkAclCanonicalSigning (reporter : Reporter) (label : String) : IO Unit := do
  reporter.checkEq s!"{label}: canonical subresource query" "acl="
    (Blob.SigV4.canonicalQuery #[("acl", "")])
  reporter.check s!"{label}: raw query text is not signable"
    (match Blob.SigV4.queryPairs (Http.Query.raw "acl") with
     | .error _ => true
     | .ok _ => false)

/-- One supported ACL read follows the descriptor's endpoint, names the `?acl` subresource,
returns the provider's document verbatim, and reads the clock once; the decoy endpoint the
client names receives nothing.
Why: the ACL document must be read from the provider the descriptor names, and a read must not
be diverted to the client's endpoint. -/
private def checkAclRead (reporter : Reporter) (executable captureDir : String)
    (resolved : Except Blob.Provider.Unsupported Blob.Provider.Descriptor)
    (label captureName expectedTarget : String) (urlOf : Blob.S3.Endpoint → Http.Url)
    (action : Blob.Client Blob.Transport.Std.StdM → Blob.Provider.Descriptor →
      Blob.Transport.Std.StdM (Except S3.Object.Failure ByteArray)) : IO Unit := do
  let descriptorPath := captureDir ++ "/" ++ captureName ++ "-descriptor.txt"
  let decoyPath := captureDir ++ "/" ++ captureName ++ "-decoy.txt"
  match resolved with
  | .error refusal => reporter.fail s!"{label}: descriptor resolves" (reprStr refusal)
  | .ok resolved => do
      let scope := some (resolved.endpoint.region, resolved.endpoint.region,
        resolved.endpoint.service)
      withTaggingPeers reporter executable "get-acl" descriptorPath decoyPath scope
        fun descriptorPeer decoy => do
          let descriptor := loopbackDescriptor resolved descriptorPeer.port
          let reads ← IO.mkRef 0
          let client := countingClockClient (decoyEndpoint decoy.port) reads
          match ← runStd (action client descriptor) with
          | .error failure =>
              reporter.fail s!"{label}: operation succeeds" (reprStr failure)
          | .ok body =>
              reporter.checkEq s!"{label}: provider document verbatim"
                aclDocument (textOf body)
          reporter.check s!"{label}: descriptor peer capture present"
            (← fileExists descriptorPath)
          let capture ← captureAt descriptorPath
          reporter.checkEq s!"{label}: peer captured method" "GET" capture.method
          reporter.checkEq s!"{label}: peer captured target" expectedTarget capture.target
          checkAclCanonicalSigning reporter label
          reporter.checkEq s!"{label}: Host binds the descriptor endpoint"
            (some (Http.Wire.requestAuthority (urlOf descriptor.endpoint)))
            (header? capture "host")
          reporter.check s!"{label}: signed field host" (signed? capture "host")
          reporter.checkEq s!"{label}: credential scope region matches descriptor"
            (some true) capture.scopeMatchesRequestRegion
          reporter.checkEq s!"{label}: credential scope service matches descriptor"
            (some true) capture.scopeMatchesService
          reporter.check s!"{label}: decoy peer captured nothing"
            (!(← fileExists decoyPath))
          reporter.checkEq s!"{label}: clock read once" 1 (← reads.get)

/-- One supported ACL write follows the descriptor's endpoint, names the `?acl` subresource,
sends the caller's document byte for byte as `application/xml` on the signed request, and reads
the clock once; the decoy endpoint the client names receives nothing.
Why: the provider named by the descriptor must receive the caller's exact document, and the
write must not be diverted to the client's endpoint. -/
private def checkAclWrite (reporter : Reporter) (executable captureDir : String)
    (resolved : Except Blob.Provider.Unsupported Blob.Provider.Descriptor)
    (label captureName expectedTarget : String) (urlOf : Blob.S3.Endpoint → Http.Url)
    (action : Blob.Client Blob.Transport.Std.StdM → Blob.Provider.Descriptor →
      Blob.Transport.Std.StdM (Except S3.Object.Failure Unit)) : IO Unit := do
  let descriptorPath := captureDir ++ "/" ++ captureName ++ "-descriptor.txt"
  let decoyPath := captureDir ++ "/" ++ captureName ++ "-decoy.txt"
  match resolved with
  | .error refusal => reporter.fail s!"{label}: descriptor resolves" (reprStr refusal)
  | .ok resolved => do
      let scope := some (resolved.endpoint.region, resolved.endpoint.region,
        resolved.endpoint.service)
      withTaggingPeers reporter executable "put" descriptorPath decoyPath scope
        fun descriptorPeer decoy => do
          let descriptor := loopbackDescriptor resolved descriptorPeer.port
          let reads ← IO.mkRef 0
          let client := countingClockClient (decoyEndpoint decoy.port) reads
          match ← runStd (action client descriptor) with
          | .error failure =>
              reporter.fail s!"{label}: operation succeeds" (reprStr failure)
          | .ok () => reporter.pass s!"{label}: operation succeeds"
          reporter.check s!"{label}: descriptor peer capture present"
            (← fileExists descriptorPath)
          let capture ← captureAt descriptorPath
          reporter.checkEq s!"{label}: peer captured method" "PUT" capture.method
          reporter.checkEq s!"{label}: peer captured target" expectedTarget capture.target
          checkAclCanonicalSigning reporter label
          reporter.checkEq s!"{label}: Content-Type" (some "application/xml")
            (header? capture "content-type")
          reporter.check s!"{label}: signed content-type"
            (signed? capture "content-type")
          reporter.checkEq s!"{label}: Host binds the descriptor endpoint"
            (some (Http.Wire.requestAuthority (urlOf descriptor.endpoint)))
            (header? capture "host")
          reporter.check s!"{label}: signed field host" (signed? capture "host")
          reporter.checkEq s!"{label}: credential scope region matches descriptor"
            (some true) capture.scopeMatchesRequestRegion
          reporter.checkEq s!"{label}: credential scope service matches descriptor"
            (some true) capture.scopeMatchesService
          reporter.checkEq s!"{label}: caller document verbatim"
            (hexOf callerAclDocument.toUTF8) capture.bodyHex
          reporter.check s!"{label}: decoy peer captured nothing"
            (!(← fileExists decoyPath))
          reporter.checkEq s!"{label}: clock read once" 1 (← reads.get)

/-! ## Object version listing -/

/-- The fixed `<ListVersionsResult>` document both peers answer a version-list `GET` with: two
versions of the same key, each binding its `Key` to its own opaque `VersionId`, so the returned
document is asserted whole rather than by token presence. -/
private def versionListDocument : String :=
  "<ListVersionsResult><Version><Key>versioned.txt</Key>"
    ++ "<VersionId>opaque-version-b</VersionId><IsLatest>true</IsLatest></Version>"
    ++ "<Version><Key>versioned.txt</Key><VersionId>opaque-version-a</VersionId>"
    ++ "<IsLatest>false</IsLatest></Version></ListVersionsResult>"

/-- The target a version-list request writes on the wire: the bucket path followed by the
empty-valued `versions` sub-resource pair, which the query renderer spells `versions=`. -/
private def expectedVersionTarget : String := "/bucket?versions="

/-- Run one version-listing scenario against the descriptor peer, which answers and captures a
successful version-list document, and a decoy peer the client's endpoint names. Both peers would
serve the same document, so only where the request arrived tells a descriptor-bound call from a
client-bound one. -/
private def withVersionPeers (reporter : Reporter) (executable : String)
    (descriptorPath decoyPath : String) (scope : Option (String × String × String))
    (body : Peer → Peer → IO Unit) : IO Unit :=
  withPeerScoped reporter executable "get-versions" decoyPath none fun decoy =>
    withPeerScoped reporter executable "get-versions" descriptorPath scope fun descriptor =>
      body descriptor decoy

/-- GCS XML documents the bucket `GET ?versions` listing, so a downstream caller reads the
provider's document verbatim from the descriptor's endpoint: the descriptor peer observes
`GET /bucket?versions=` and answers the fixed document, while the decoy endpoint the client
names receives nothing, and the clock is read once.
Why: the version-list route must reach the provider the descriptor names, and the response is
the provider's document rather than a parsed projection. -/
private def checkGcsVersionListing (reporter : Reporter) (executable captureDir : String) :
    IO Unit := do
  let descriptorPath := captureDir ++ "/gcs-versions-descriptor.txt"
  let decoyPath := captureDir ++ "/gcs-versions-decoy.txt"
  match Blob.Provider.gcsXml "us" .path with
  | .error refusal =>
      reporter.fail "GCS version listing: descriptor resolves" (reprStr refusal)
  | .ok resolved => do
      let scope := some (resolved.endpoint.region, resolved.endpoint.region,
        resolved.endpoint.service)
      withVersionPeers reporter executable descriptorPath decoyPath scope
        fun descriptorPeer decoy => do
          let descriptor := loopbackDescriptor resolved descriptorPeer.port
          let reads ← IO.mkRef 0
          let client := countingClockClient (decoyEndpoint decoy.port) reads
          match ← runStd
              (S3.Object.listObjectVersions client descriptor controlBucket) with
          | .error failure =>
              reporter.fail "GCS version listing: operation succeeds" (reprStr failure)
          | .ok body =>
              reporter.checkEq "GCS version listing: response document verbatim"
                versionListDocument (textOf body)
          reporter.check "GCS version listing: descriptor peer capture present"
            (← fileExists descriptorPath)
          let capture ← captureAt descriptorPath
          reporter.checkEq "GCS version listing: peer captured method" "GET" capture.method
          reporter.checkEq "GCS version listing: peer captured target"
            expectedVersionTarget capture.target
          reporter.check "GCS version listing: decoy peer captured nothing"
            (!(← fileExists decoyPath))
          reporter.checkEq "GCS version listing: clock read once" 1 (← reads.get)

/-- R2 records its S3 endpoint's answer to the version listing as a typed `NotImplemented`, so
the call is refused before the clock is read or a request is built.
Why: an unimplemented provider route must fail closed rather than send a request the provider
would answer with an error. -/
private def checkR2VersionListingRefused (reporter : Reporter) (executable captureDir : String) :
    IO Unit :=
  checkRefused reporter executable captureDir
    "R2 version listing refused" "refuse-r2-versions"
    (Blob.Provider.r2 "contract-account" .path)
    (.operation .r2 .listObjectVersions .notImplemented)
    fun client descriptor => S3.Object.listObjectVersions client descriptor controlBucket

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
  -- Why: the caller's integrity field and ETag nonmatch precondition must reach the signed request.
  checkPutCallerConditions reporter executable captureDir
  -- Why: the create-only wildcard is a distinct caller value that must reach the signed request.
  checkPutWildcardCondition reporter executable captureDir
  checkSourcePutCallerConditions reporter executable captureDir
  checkDelete reporter executable captureDir
  checkDeleteNoSuchKey reporter executable captureDir
  checkDeleteNoSuchBucket reporter executable captureDir
  checkNotFound reporter executable captureDir
  checkForbidden reporter executable captureDir
  checkPrecondition reporter executable captureDir
  checkWrongRegionRedirect reporter executable captureDir
  -- Why: the control proves the peer and clock observe effects before any refusal is read.
  checkMultiDeleteControl reporter executable captureDir
  -- Why: GCS XML documents the version listing, so the call must follow the descriptor's
  -- endpoint and return the provider's exact document.
  checkGcsVersionListing reporter executable captureDir
  -- Why: R2 records a typed `NotImplemented` for the version listing, so the call is refused
  -- before any clock read or request.
  checkR2VersionListingRefused reporter executable captureDir
  -- Why: AWS documents object tagging, so both calls must reach the descriptor's endpoint.
  checkAwsPutTagging reporter executable captureDir
  checkAwsGetTagging reporter executable captureDir
  -- Why: GCS XML documents no object-tagging operation, so both tagging calls are refused.
  checkRefused reporter executable captureDir
    "GCS XML object tagging PUT refused" "refuse-gcs-tag-put"
    (Blob.Provider.gcsXml "us" .path)
    (.operation .gcsXml .objectTagging .notImplemented)
    fun client descriptor =>
      S3.Object.putObjectTagging client descriptor objectRef #[("color", "blue")]
  checkRefused reporter executable captureDir
    "GCS XML object tagging GET refused" "refuse-gcs-tag-get"
    (Blob.Provider.gcsXml "us" .path)
    (.operation .gcsXml .objectTagging .notImplemented)
    fun client descriptor => S3.Object.getObjectTagging client descriptor objectRef
  -- Why: R2 lists object tagging among its unimplemented object operations.
  checkRefused reporter executable captureDir
    "R2 object tagging PUT refused" "refuse-r2-tag-put"
    (Blob.Provider.r2 "contract-account" .path)
    (.operation .r2 .objectTagging .notImplemented)
    fun client descriptor =>
      S3.Object.putObjectTagging client descriptor objectRef #[("color", "blue")]
  checkRefused reporter executable captureDir
    "R2 object tagging GET refused" "refuse-r2-tag-get"
    (Blob.Provider.r2 "contract-account" .path)
    (.operation .r2 .objectTagging .notImplemented)
    fun client descriptor => S3.Object.getObjectTagging client descriptor objectRef
  -- Why: B2 lists object tagging among its unsupported features.
  checkRefused reporter executable captureDir
    "B2 object tagging PUT refused" "refuse-b2-tag-put"
    (Blob.Provider.b2 "us-west-000" .path)
    (.operation .b2 .objectTagging .notImplemented)
    fun client descriptor =>
      S3.Object.putObjectTagging client descriptor objectRef #[("color", "blue")]
  checkRefused reporter executable captureDir
    "B2 object tagging GET refused" "refuse-b2-tag-get"
    (Blob.Provider.b2 "us-west-000" .path)
    (.operation .b2 .objectTagging .notImplemented)
    fun client descriptor => S3.Object.getObjectTagging client descriptor objectRef
  -- Why: Hetzner does not establish object tagging, so the capability fails closed.
  checkRefused reporter executable captureDir
    "Hetzner object tagging PUT refused" "refuse-hetzner-tag-put"
    (Blob.Provider.hetzner "fsn1" .virtualHosted)
    (.operation .hetzner .objectTagging .unverified)
    fun client descriptor =>
      S3.Object.putObjectTagging client descriptor objectRef #[("color", "blue")]
  checkRefused reporter executable captureDir
    "Hetzner object tagging GET refused" "refuse-hetzner-tag-get"
    (Blob.Provider.hetzner "fsn1" .virtualHosted)
    (.operation .hetzner .objectTagging .unverified)
    fun client descriptor => S3.Object.getObjectTagging client descriptor objectRef
  -- Why: AWS multi-object delete needs a request field this client does not add, so it fails
  -- closed rather than issuing a request the provider would reject.
  checkRefused reporter executable captureDir
    "AWS multi-object delete refused" "refuse-aws-delete-objects"
    (Blob.Provider.aws "us-east-1" .path)
    (.operation .aws .multiObjectDelete .unverified)
    fun client descriptor => S3.Object.deleteObjects client descriptor controlBucket controlKeys
  -- Why: conflicting evidence leaves the GCS XML multi-object delete unestablished.
  checkRefused reporter executable captureDir
    "GCS XML multi-object delete refused" "refuse-gcs-delete-objects"
    (Blob.Provider.gcsXml "us" .path)
    (.operation .gcsXml .multiObjectDelete .unverified)
    fun client descriptor => S3.Object.deleteObjects client descriptor controlBucket controlKeys
  -- Why: Hetzner documents no multi-object delete action, so the capability fails closed.
  checkRefused reporter executable captureDir
    "Hetzner multi-object delete refused" "refuse-hetzner-delete-objects"
    (Blob.Provider.hetzner "fsn1" .virtualHosted)
    (.operation .hetzner .multiObjectDelete .unverified)
    fun client descriptor => S3.Object.deleteObjects client descriptor controlBucket controlKeys
  -- Why: AWS documents bucket and object ACLs, so both read and write reach its descriptor
  -- endpoint with the `?acl` subresource and the caller's own document.
  checkAclRead reporter executable captureDir
    (Blob.Provider.aws "us-east-1" .path)
    "AWS object ACL GET" "aws-object-acl-get" expectedObjectAclTarget objectAclUrl
    fun client descriptor => S3.Object.getObjectAcl client descriptor objectRef
  checkAclWrite reporter executable captureDir
    (Blob.Provider.aws "us-east-1" .path)
    "AWS object ACL PUT" "aws-object-acl-put" expectedObjectAclTarget objectAclUrl
    fun client descriptor =>
      S3.Object.putObjectAcl client descriptor objectRef callerAclDocument.toUTF8
  checkAclRead reporter executable captureDir
    (Blob.Provider.aws "us-east-1" .path)
    "AWS bucket ACL GET" "aws-bucket-acl-get" expectedBucketAclTarget bucketAclUrl
    fun client descriptor => S3.Object.getBucketAcl client descriptor controlBucket
  checkAclWrite reporter executable captureDir
    (Blob.Provider.aws "us-east-1" .path)
    "AWS bucket ACL PUT" "aws-bucket-acl-put" expectedBucketAclTarget bucketAclUrl
    fun client descriptor =>
      S3.Object.putBucketAcl client descriptor controlBucket callerAclDocument.toUTF8
  -- Why: B2's bucket ACL is limited while its object ACL is unsupported. The bucket route must
  -- still be built, addressed to the descriptor's endpoint, and signed; the object route must be
  -- refused before any effect, so exchanging the two capability fields is observable.
  checkAclRead reporter executable captureDir
    (Blob.Provider.b2 "us-west-000" .path)
    "B2 bucket ACL GET" "b2-bucket-acl-get" expectedBucketAclTarget bucketAclUrl
    fun client descriptor => S3.Object.getBucketAcl client descriptor controlBucket
  checkAclWrite reporter executable captureDir
    (Blob.Provider.b2 "us-west-000" .path)
    "B2 bucket ACL PUT" "b2-bucket-acl-put" expectedBucketAclTarget bucketAclUrl
    fun client descriptor =>
      S3.Object.putBucketAcl client descriptor controlBucket callerAclDocument.toUTF8
  -- Why: R2 records no ACL implementation, so both object ACL routes fail closed before any
  -- clock read or request.
  checkRefused reporter executable captureDir
    "R2 object ACL GET refused" "refuse-r2-object-acl-get"
    (Blob.Provider.r2 "contract-account" .path)
    (.operation .r2 .objectAcl .notImplemented)
    fun client descriptor => S3.Object.getObjectAcl client descriptor objectRef
  checkRefused reporter executable captureDir
    "R2 object ACL PUT refused" "refuse-r2-object-acl-put"
    (Blob.Provider.r2 "contract-account" .path)
    (.operation .r2 .objectAcl .notImplemented)
    fun client descriptor =>
      S3.Object.putObjectAcl client descriptor objectRef callerAclDocument.toUTF8
  -- Why: B2 records an object ACL as unsupported even though its bucket ACL is limited, so both
  -- object routes fail closed before any clock read or request.
  checkRefused reporter executable captureDir
    "B2 object ACL GET refused" "refuse-b2-object-acl-get"
    (Blob.Provider.b2 "us-west-000" .path)
    (.operation .b2 .objectAcl .notImplemented)
    fun client descriptor => S3.Object.getObjectAcl client descriptor objectRef
  checkRefused reporter executable captureDir
    "B2 object ACL PUT refused" "refuse-b2-object-acl-put"
    (Blob.Provider.b2 "us-west-000" .path)
    (.operation .b2 .objectAcl .notImplemented)
    fun client descriptor =>
      S3.Object.putObjectAcl client descriptor objectRef callerAclDocument.toUTF8
  -- Why: Hetzner does not establish ACL support, so both bucket ACL routes fail closed before
  -- any clock read or request.
  checkRefused reporter executable captureDir
    "Hetzner bucket ACL GET refused" "refuse-hetzner-bucket-acl-get"
    (Blob.Provider.hetzner "fsn1" .virtualHosted)
    (.operation .hetzner .bucketAcl .unverified)
    fun client descriptor => S3.Object.getBucketAcl client descriptor controlBucket
  checkRefused reporter executable captureDir
    "Hetzner bucket ACL PUT refused" "refuse-hetzner-bucket-acl-put"
    (Blob.Provider.hetzner "fsn1" .virtualHosted)
    (.operation .hetzner .bucketAcl .unverified)
    fun client descriptor =>
      S3.Object.putBucketAcl client descriptor controlBucket callerAclDocument.toUTF8
  -- Why: the GCS generation condition must be within the signed header set.
  checkGenerationIsSigned reporter
  -- Why: the first result's token is the positive control for the chained write and for the
  -- refusal cases below, which rely on the same capture detector.
  checkPutChain reporter executable captureDir
  -- Why: a conditional write must target the descriptor's endpoint, not the client's.
  checkDescriptorEndpointWrite reporter executable captureDir
  -- Why: an ETag compare binds the caller's token to the signed If-Match.
  checkEtagMatch reporter executable captureDir
  -- Why: the GCS XML write condition is the signed generation field, never a read condition.
  checkGenerationMatch reporter executable captureDir
  checkGenerationCreateOnly reporter executable captureDir
  -- Why: a provider with unestablished conditional writes is refused before any effect.
  checkUnsupportedConditionalWrite reporter executable captureDir
  -- Why: the descriptor-less route must refuse a supplied condition rather than drop it.
  checkLegacyPreconditionRefusal reporter executable captureDir
  -- Why: a read's metadata carries the token a later write compares.
  checkGetVersion reporter executable (captureDir ++ "/get-etag-metadata.txt")
    "GET ETag metadata" "get-etag" "\"get-version\"" (etagVersion "\"get-version\"")
  checkHeadVersion reporter executable (captureDir ++ "/head-etag-metadata.txt")
    "HEAD ETag metadata" "head-etag" "\"head-version\"" (etagVersion "\"head-version\"")
  checkGetVersion reporter executable (captureDir ++ "/get-generation-metadata.txt")
    "GET generation metadata" "get-generation" "\"get-etag-control\""
    (generationVersion 42)
  checkHeadVersion reporter executable (captureDir ++ "/head-generation-metadata.txt")
    "HEAD generation metadata" "head-generation" "\"head-etag-control\""
    (generationVersion 42)
  -- Why: each lost-race or absent-key answer keeps its typed class and provider fields.
  checkConditionalPutService reporter executable captureDir
    "conditional put 412" "put-412" "error-412" .conflict "PreconditionFailed"
    "At least one of the pre-conditions you specified did not hold." "\"held-version\""
  checkConditionalPutService reporter executable captureDir
    "conditional put 409" "put-409" "error-409" .conflict "ConditionalRequestConflict"
    "The conditional request conflicted with another request." "\"held-version\""
  checkConditionalPutService reporter executable captureDir
    "conditional put 404" "put-404" "error-404" .notFound "NoSuchKey"
    "The specified key does not exist." "\"held-version\""
  -- Why: the lost race is returned after one exchange, never retried inside the client.
  checkSingleExchange reporter executable captureDir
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
