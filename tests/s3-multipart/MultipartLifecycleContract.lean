/-
  The signed multipart lifecycle behavior of `Blob.S3.Multipart`.

  A downstream consumer imports the public multipart module and the `Std.Async` adapter, builds
  a fixed-clock client, and calls `createMultipartUpload`, `uploadPart`, `uploadPartCopy`,
  `completeMultipartUpload`, `abortMultipartUpload`, and `listParts` over actual TCP loopback to
  the scripted peer in `peer.c`. The peer binds only `127.0.0.1` on an ephemeral port and writes
  a capture of the method, target, observed headers, and received body of every request it
  answers.

  Each case asserts the operation's observable result and, on that expected result, the request
  values bound to it: the decoded path, the exact query mapping (extra pairs rejected), and the
  received body bytes. The capture never carries the Authorization value, the signature, the
  credential, or a token, and the peer never observes those headers.
-/
import Blob.S3
import Blob.S3.Multipart
import Blob.Xml
import BlobTransportStd

open Blob
open Blob.S3.Multipart

namespace BlobS3MultipartLifecycleContract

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

/-! ## The local loopback peer -/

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
  /-- The lowercased field names the request's `SignedHeaders` carried. -/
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

/-! ## Client, peer values, and helpers -/

private def objectRef : S3.ObjectRef := { bucket := "bucket", key := "key" }

private def lifecycleClientAt (port : Nat) (timestamp : SigV4.Timestamp) :
    Blob.Client Blob.Transport.Std.StdM :=
  { endpoint :=
      { scheme := "http"
        host := "127.0.0.1"
        port := some port
        region := "test" }
    credentials :=
      { accessKeyId := "AKIDEXAMPLE"
        secretAccessKey := "contract-secret-value" }
    clock := pure timestamp }

private def lifecycleClient (port : Nat) : Blob.Client Blob.Transport.Std.StdM :=
  lifecycleClientAt port { date := "20240101", time := "000000" }

/-- The descriptor resolves and its endpoint is redirected to the loopback peer, keeping the
provider and capability values it was built with. Path style keeps a leaked request on
`127.0.0.1` for every provider. -/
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
read, so a refusal that returns before the clock leaves the counter at zero. -/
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

private def hexNibble? (digit : Char) : Option Nat :=
  if '0' ≤ digit && digit ≤ '9' then some (digit.toNat - '0'.toNat)
  else if 'a' ≤ digit && digit ≤ 'f' then some (digit.toNat - 'a'.toNat + 10)
  else if 'A' ≤ digit && digit ≤ 'F' then some (digit.toNat - 'A'.toNat + 10)
  else none

private def decodeHexFrom (digits : List Char) (bytes : ByteArray) : Option ByteArray :=
  match digits with
  | [] => some bytes
  | high :: low :: rest =>
      match hexNibble? high, hexNibble? low with
      | some highValue, some lowValue =>
          decodeHexFrom rest (bytes.push (UInt8.ofNat (highValue * 16 + lowValue)))
      | _, _ => none
  | [_] => none

/-- Decode the peer's captured body hex onto the bytes it received. An odd length or a non-hex
character is `none`, so a malformed capture is reported rather than silently truncated. -/
private def bytesOfHex? (text : String) : Option ByteArray :=
  decodeHexFrom text.toList (ByteArray.mk #[])

/-- Split a request target into its path and its decoded-by-construction query pairs. The peer
captures the rendered target, so an empty value renders as a trailing `=`. -/
private def splitTarget (target : String) : String × Array (String × String) :=
  match target.splitOn "?" with
  | [path] => (path, #[])
  | path :: query :: _ =>
      (path, (query.splitOn "&").toArray.filterMap fun pair =>
        if pair.isEmpty then none
        else
          match pair.splitOn "=" with
          | [name, value] => some (name, value)
          | [name] => some (name, "")
          | name :: rest => some (name, String.intercalate "=" rest)
          | [] => none)
  | [] => ("", #[])

private def sortPairs (pairs : Array (String × String)) : Array (String × String) :=
  pairs.qsort fun a b => a.1 < b.1 || (a.1 == b.1 && a.2 < b.2)

/-- Assert the captured request's method, path, and exact query mapping. Extra or reordered
pairs do not pass: the mapping is compared as a whole, not searched for expected tokens. -/
private def checkRequest (reporter : Reporter) (label : String) (capture : Capture)
    (expectedMethod expectedPath : String) (expectedQuery : Array (String × String)) :
    IO Unit := do
  reporter.checkEq s!"{label}: request method" expectedMethod capture.method
  let (path, query) := splitTarget capture.target
  reporter.checkEq s!"{label}: request path" expectedPath path
  reporter.checkEq s!"{label}: request query" (sortPairs expectedQuery) (sortPairs query)

private def checkEmptyBody (reporter : Reporter) (label : String) (capture : Capture) :
    IO Unit := do
  reporter.checkEq s!"{label}: empty request body length" 0 capture.length
  reporter.checkEq s!"{label}: empty request body" "" capture.bodyHex

/-- Assert the typed service failure's class, code, and message, reporting the actual failure
otherwise. Returns `true` only when the result was that typed service failure. -/
private def expectService (reporter : Reporter) (label : String)
    (expectedClass : S3.Error.ResponseClass) (expectedCode expectedMessage : String)
    (result : Except Failure α) : IO Bool :=
  match result with
  | .error (.service response) => do
      reporter.checkEq s!"{label}: class" expectedClass response.«class»
      reporter.checkEq s!"{label}: code" expectedCode response.code
      reporter.checkEq s!"{label}: message" expectedMessage response.message
      pure true
  | .error failure => do
      reporter.fail s!"{label}: exact typed service error" (reprStr failure)
      pure false
  | .ok _ => do
      reporter.fail s!"{label}: exact typed service error" "the operation succeeded"
      pure false

/-- A replayable body that opens a fresh cursor per exchange attempt and counts the opens. -/
private def countingSource (opens : IO.Ref Nat) (data : ByteArray) : Http.BodySource :=
  { length := some data.size
    openReader := do
      opens.modify (· + 1)
      let sent ← IO.mkRef false
      pure { next := do
        let already ← sent.get
        if already then pure .end
        else do
          sent.set true
          pure (.piece data) } }

/-! ## Create -/

/-- A successful Create returns the provider's upload identifier and sends `POST` to the object
with the single `uploads` parameter, the declared content type, and no body.
Why: every later operation needs the identifier the provider minted, and the request must name
the upload operation rather than some other POST. -/
private def checkCreateSuccess (reporter : Reporter)
    (executable captureDir : String) : IO Unit :=
  withPeer reporter executable "create" (captureDir ++ "/create.txt") fun peer => do
    let client := lifecycleClient peer.port
    let result ←
      runStd (createMultipartUpload client objectRef
        (contentType := some "application/octet-stream"))
    match result with
    | .error failure =>
        reporter.fail "create: exact upload identifier"
          s!"expected .ok \"upload-123\", got error {reprStr failure}"
    | .ok uploadId => do
        reporter.checkEq "create: exact upload identifier" "upload-123" uploadId
        if uploadId == "upload-123" then do
          let capture ← readCapture (captureDir ++ "/create.txt")
          checkRequest reporter "create" capture "POST" "/bucket/key" #[("uploads", "")]
          checkEmptyBody reporter "create" capture
          reporter.checkEq "create: content type" (some "application/octet-stream")
            (header? capture "content-type")

/-- A provider error on Create keeps the decoded class, code, and message, and the request that
caused it is the same Create request.
Why: a temporary provider failure must not be reported as a minted identifier. -/
private def checkCreateProviderFailure (reporter : Reporter)
    (executable captureDir : String) : IO Unit :=
  withPeer reporter executable "create-error" (captureDir ++ "/create-error.txt")
    fun peer => do
      let client := lifecycleClient peer.port
      let result ←
        runStd (createMultipartUpload client objectRef
          (contentType := some "application/octet-stream"))
      if ← expectService reporter "create failure" .retryable "InternalError"
          "temporary create failure" result then do
        let capture ← readCapture (captureDir ++ "/create-error.txt")
        checkRequest reporter "create failure" capture "POST" "/bucket/key"
          #[("uploads", "")]
        checkEmptyBody reporter "create failure" capture

/-- A content type that cannot be written as a header value is refused before transport.
Why: a header injection must surface as a build refusal, not be sent or silently dropped. -/
private def checkCreateBuildRefusal (reporter : Reporter) : IO Unit := do
  let client := lifecycleClient 0
  let result ←
    runStd (createMultipartUpload client objectRef
      (contentType := some "application/octet-stream\r\nX-Injected: 1"))
  match result with
  | .error (.build _) =>
      reporter.pass "create build refusal: exact build failure"
  | .error failure =>
      reporter.fail "create build refusal: exact build failure" (reprStr failure)
  | .ok uploadId =>
      reporter.fail "create build refusal: exact build failure"
        s!"the operation returned {repr uploadId}"

/-- A signing date that cannot be written as a header value makes the signer refuse.
Why: a malformed signing instant must surface as a signing refusal, never as an unsigned send. -/
private def checkCreateSignRefusal (reporter : Reporter) : IO Unit := do
  let client := lifecycleClientAt 0
    { date := "20240101\r\nX-Injected: 1", time := "000000" }
  let result ← runStd (createMultipartUpload client objectRef)
  match result with
  | .error (.sign _) =>
      reporter.pass "create sign refusal: exact sign failure"
  | .error failure =>
      reporter.fail "create sign refusal: exact sign failure" (reprStr failure)
  | .ok uploadId =>
      reporter.fail "create sign refusal: exact sign failure"
        s!"the operation returned {repr uploadId}"

/-- A carrier that cannot connect is a transport failure, not an upload identifier.
Why: a dead endpoint must never be mistaken for a started upload. -/
private def checkCreateTransportRefusal (reporter : Reporter) : IO Unit := do
  let client := lifecycleClient 0
  let result ← runStd (createMultipartUpload client objectRef)
  match result with
  | .error (.transport _) =>
      reporter.pass "create transport refusal: exact transport failure"
  | .error failure =>
      reporter.fail "create transport refusal: exact transport failure" (reprStr failure)
  | .ok uploadId =>
      reporter.fail "create transport refusal: exact transport failure"
        s!"the operation returned {repr uploadId}"

/-! ## Upload a part -/

/-- An UploadPart sends the part bytes, binds the part number and upload identifier in the
query, and returns the response ETag exactly as received, quotes included.
Why: the ETag a later completion sends back must be the provider's own string. -/
private def checkUploadPart (reporter : Reporter)
    (executable captureDir : String) : IO Unit :=
  withPeer reporter executable "upload" (captureDir ++ "/upload.txt") fun peer => do
    let client := lifecycleClient peer.port
    let result ←
      runStd (uploadPart client objectRef "upload-123" 7 (.bytes "part-seven".toUTF8))
    match result with
    | .error failure =>
        reporter.fail "upload part: exact quoted ETag"
          s!"expected .ok \"\\\"etag-part-7\\\"\", got error {reprStr failure}"
    | .ok etag => do
        reporter.checkEq "upload part: exact quoted ETag" "\"etag-part-7\"" etag
        if etag == "\"etag-part-7\"" then do
          let capture ← readCapture (captureDir ++ "/upload.txt")
          checkRequest reporter "upload part" capture "PUT" "/bucket/key"
            #[("partNumber", "7"), ("uploadId", "upload-123")]
          reporter.checkEq "upload part: captured body length" "part-seven".toUTF8.size
            capture.length
          reporter.checkEq "upload part: captured body"
            (hexOf "part-seven".toUTF8) capture.bodyHex

/-- A failed source-backed part reports the typed service error; the caller then invokes the
same operation again with the same source. The second attempt succeeds, each attempt opens a
fresh cursor, and each request is bound to part 8 with `UNSIGNED-PAYLOAD`.
Why: retry is the caller's explicit decision, and a replayable source must be signed and sent
without the module materializing or silently emptying it. -/
private def checkRetriedSourcePart (reporter : Reporter)
    (executable captureDir : String) : IO Unit := do
  let opens ← IO.mkRef 0
  let source := countingSource opens "source-part".toUTF8
  let capturePath := captureDir ++ "/upload-retry.txt"
  withPeer reporter executable "upload-retry" capturePath fun peer => do
    let client := lifecycleClient peer.port
    let first ←
      runStd (uploadPart client objectRef "upload-123" 8 (.source source))
    let firstMatched ←
      expectService reporter "retried part: first result" .retryable "InternalError"
        "temporary part failure" first
    let second ←
      runStd (uploadPart client objectRef "upload-123" 8 (.source source))
    let secondMatched ←
      match second with
      | .error failure => do
          reporter.fail "retried part: second result exact quoted ETag"
            s!"expected .ok \"\\\"etag-part-8\\\"\", got error {reprStr failure}"
          pure false
      | .ok etag => do
          reporter.checkEq "retried part: second result exact quoted ETag"
            "\"etag-part-8\"" etag
          pure (etag == "\"etag-part-8\"")
    let checkAttempt (label attemptPath : String) : IO Unit := do
      let capture ← readCapture attemptPath
      checkRequest reporter label capture "PUT" "/bucket/key"
        #[("partNumber", "8"), ("uploadId", "upload-123")]
      reporter.checkEq s!"{label}: captured body length" "source-part".toUTF8.size
        capture.length
      reporter.checkEq s!"{label}: captured body" (hexOf "source-part".toUTF8)
        capture.bodyHex
      reporter.checkEq s!"{label}: unsigned payload"
        (some "UNSIGNED-PAYLOAD") (header? capture "x-amz-content-sha256")
    if firstMatched then checkAttempt "retried part: first request" (capturePath ++ ".1")
    if secondMatched then checkAttempt "retried part: second request" (capturePath ++ ".2")
    if firstMatched && secondMatched then do
      reporter.checkEq "retried part: two source opens" 2 (← opens.get)
      let captures ←
        try
          pure #[← IO.FS.readFile (capturePath ++ ".1"),
                 ← IO.FS.readFile (capturePath ++ ".2")]
        catch error => throw error
      reporter.checkEq "retried part: two requests captured" 2 captures.size

/-! ## Complete -/

/-- The local part of an element name: `s3:Part` has local name `Part`. The completion document
is matched on local names, so a prefix on an otherwise correct document does not change the
outcome. -/
private def localName (name : String) : String :=
  match name.splitOn ":" with
  | [_prefix, part] => part
  | _ => name

/-- The direct child elements whose local name is `name`, in document order. Only direct
children count, so a nested element cannot supply a Part's value. -/
private def directChildrenNamed (element : Blob.Xml.Element) (name : String) :
    Array Blob.Xml.Element :=
  element.children.filterMap fun content =>
    match content with
    | .element child => if localName child.name == name then some child else none
    | .text _ => none

/-- Decode the Parts of a `CompleteMultipartUpload` document in document order. Every direct
Part must carry exactly one direct PartNumber and one direct ETag, and both values belong to
that Part: a missing, duplicated, or unparseable field is reported rather than skipped. -/
private def completionParts (root : Blob.Xml.Element) :
    Except String (Array (Nat × String)) := do
  let parts := directChildrenNamed root "Part"
  let mut decoded : Array (Nat × String) := #[]
  for index in List.range parts.size do
    let part := parts[index]!
    let numbers := directChildrenNamed part "PartNumber"
    let etags := directChildrenNamed part "ETag"
    if numbers.size != 1 then
      throw s!"part {index} carries {numbers.size} PartNumber elements, expected exactly one"
    if etags.size != 1 then
      throw s!"part {index} carries {etags.size} ETag elements, expected exactly one"
    let rawNumber := numbers[0]!.text
    let number ←
      match rawNumber.trimAscii.toString.toNat? with
      | some value => pure value
      | none =>
          throw s!"part {index} has the unparseable PartNumber {repr rawNumber}"
    decoded := decoded.push (number, etags[0]!.text)
  pure decoded

/-- A successful Complete is exactly the unit result. The request is `POST` to the object with
the single `uploadId` query and the completion content type, and its body is a
`CompleteMultipartUpload` document carrying every input part exactly once, in ascending
part-number order, with each quoted ETag still paired to its own part.
Why: the provider joins parts in document order, so an unsorted or mispaired document would
complete the object from the wrong pieces. -/
private def checkComplete (reporter : Reporter)
    (executable captureDir : String) : IO Unit :=
  withPeer reporter executable "complete" (captureDir ++ "/complete.txt") fun peer => do
    let client := lifecycleClient peer.port
    let parts : Array (Nat × String) :=
      #[(7, "\"etag-part-7\""), (2, "\"etag-part-2\""), (5, "\"etag-part-5\"")]
    let result ← runStd (completeMultipartUpload client objectRef "upload-123" parts)
    match result with
    | .error failure =>
        reporter.fail "complete: exact ok unit"
          s!"expected .ok (), got error {reprStr failure}"
    | .ok () => do
        reporter.pass "complete: exact ok unit"
        let capture ← readCapture (captureDir ++ "/complete.txt")
        checkRequest reporter "complete" capture "POST" "/bucket/key"
          #[("uploadId", "upload-123")]
        reporter.checkEq "complete: content type" (some "application/xml")
          (header? capture "content-type")
        match bytesOfHex? capture.bodyHex with
        | none =>
            reporter.fail "complete: completion document parses"
              s!"the capture body is not hexadecimal: {repr capture.bodyHex}"
        | some body =>
            match Blob.Xml.parse body with
            | .error error =>
                reporter.fail "complete: completion document parses" (reprStr error)
            | .ok root =>
                reporter.checkEq "complete: completion document root"
                  "CompleteMultipartUpload" (localName root.name)
                if localName root.name == "CompleteMultipartUpload" then
                  match completionParts root with
                  | .error detail =>
                      reporter.fail
                        "complete: each direct Part carries exactly one PartNumber and ETag"
                        detail
                  | .ok decoded =>
                      reporter.pass
                        "complete: each direct Part carries exactly one PartNumber and ETag"
                      reporter.checkEq "complete: ordered (partNumber, etag) parts"
                        #[(2, "\"etag-part-2\""), (5, "\"etag-part-5\""),
                          (7, "\"etag-part-7\"")]
                        decoded

/-! ## Abort -/

/-- A successful Abort is exactly the unit result, sent as `DELETE` with the upload identifier.
Why: aborting an identified upload is the only operation that releases its stored parts. -/
private def checkAbort (reporter : Reporter)
    (executable captureDir : String) : IO Unit :=
  withPeer reporter executable "abort" (captureDir ++ "/abort.txt") fun peer => do
    let client := lifecycleClient peer.port
    let result ← runStd (abortMultipartUpload client objectRef "upload-123")
    match result with
    | .error failure =>
        reporter.fail "abort: exact ok unit"
          s!"expected .ok (), got error {reprStr failure}"
    | .ok () => do
        reporter.pass "abort: exact ok unit"
        let capture ← readCapture (captureDir ++ "/abort.txt")
        checkRequest reporter "abort" capture "DELETE" "/bucket/key"
          #[("uploadId", "upload-123")]
        checkEmptyBody reporter "abort" capture

/-- A provider failure on Abort keeps its typed class, code, and message.
Why: a missing upload must not be reported as an aborted one. -/
private def checkAbortProviderFailure (reporter : Reporter)
    (executable captureDir : String) : IO Unit :=
  withPeer reporter executable "abort-error" (captureDir ++ "/abort-error.txt")
    fun peer => do
      let client := lifecycleClient peer.port
      let result ← runStd (abortMultipartUpload client objectRef "upload-123")
      if ← expectService reporter "abort failure" .notFound "NoSuchUpload"
          "The specified upload does not exist." result then do
        let capture ← readCapture (captureDir ++ "/abort-error.txt")
        checkRequest reporter "abort failure" capture "DELETE" "/bucket/key"
          #[("uploadId", "upload-123")]
        checkEmptyBody reporter "abort failure" capture

/-! ## ListParts -/

private def pageOptions : ListPartsOptions :=
  { partNumberMarker := some 2, maxParts := some 2 }

private def orderedPartRecords (page : PartsPage) : Array (Nat × String × Nat × String) :=
  page.parts.map fun part => (part.partNumber, part.etag, part.size, part.lastModified)

/-- One ListParts page carries both markers and both parts with their quoted ETags and the raw
provider `LastModified` strings, and the request binds the same two markers it decodes.
Why: a page's continuation state belongs with the page, and each part record belongs to its
part number. -/
private def checkListPartsPage (reporter : Reporter)
    (executable captureDir : String) : IO Unit :=
  withPeer reporter executable "list-parts" (captureDir ++ "/list-parts.txt") fun peer => do
    let client := lifecycleClient peer.port
    let result ← runStd (listParts client objectRef "upload-123" pageOptions)
    match result with
    | .error failure =>
        reporter.fail "list parts: truncated page"
          s!"expected one truncated page, got error {reprStr failure}"
    | .ok page => do
        let expected : Array (Nat × String × Nat × String) := #[
          (3, "\"etag-part-3\"", 5242880, "2024-01-02T03:04:05.000Z"),
          (4, "\"etag-part-4\"", 17, "2024-01-02T03:04:06.000Z")]
        reporter.checkEq "list parts: isTruncated" true page.isTruncated
        reporter.checkEq "list parts: nextPartNumberMarker" (some 4)
          page.nextPartNumberMarker
        reporter.checkEq "list parts: ordered (partNumber, etag, size, lastModified) records"
          expected (orderedPartRecords page)
        if page.isTruncated && page.nextPartNumberMarker == some 4 &&
            orderedPartRecords page == expected then do
          let capture ← readCapture (captureDir ++ "/list-parts.txt")
          checkRequest reporter "list parts" capture "GET" "/bucket/key"
            #[("uploadId", "upload-123"), ("part-number-marker", "2"), ("max-parts", "2")]
          checkEmptyBody reporter "list parts" capture

/-- A truncated page without a continuation marker is refused with the exact document error,
not returned as if complete; the request is the same bounded ListParts call.
Why: silently treating a truncated listing as complete would hide the remaining parts. -/
private def checkListPartsMissingMarker (reporter : Reporter)
    (executable captureDir : String) : IO Unit :=
  withPeer reporter executable "list-parts-missing-marker"
    (captureDir ++ "/list-parts-missing-marker.txt") fun peer => do
      let client := lifecycleClient peer.port
      let result ← runStd (listParts client objectRef "upload-123" pageOptions)
      match result with
      | .error (.document (.missingField name)) => do
          reporter.checkEq
            "list parts truncated without marker: exact document failure"
            "NextPartNumberMarker" name
          if name == "NextPartNumberMarker" then do
            let capture ← readCapture (captureDir ++ "/list-parts-missing-marker.txt")
            checkRequest reporter "list parts truncated without marker" capture "GET"
              "/bucket/key"
              #[("uploadId", "upload-123"), ("part-number-marker", "2"),
                ("max-parts", "2")]
            checkEmptyBody reporter "list parts truncated without marker" capture
      | .error failure =>
          reporter.fail "list parts truncated without marker: exact document failure"
            (reprStr failure)
      | .ok page =>
          reporter.fail "list parts truncated without marker: exact document failure"
            s!"the operation returned the page {repr page}"

/-- A provider failure on ListParts keeps its typed class, code, and message; the request is
the same bounded ListParts call. -/
private def checkListPartsProviderFailure (reporter : Reporter)
    (executable captureDir : String) : IO Unit :=
  withPeer reporter executable "list-parts-error"
    (captureDir ++ "/list-parts-error.txt") fun peer => do
      let client := lifecycleClient peer.port
      let result ← runStd (listParts client objectRef "upload-123" pageOptions)
      if ← expectService reporter "list parts failure" .notFound "NoSuchUpload"
          "The specified upload does not exist." result then do
        let capture ← readCapture (captureDir ++ "/list-parts-error.txt")
        checkRequest reporter "list parts failure" capture "GET" "/bucket/key"
          #[("uploadId", "upload-123"), ("part-number-marker", "2"), ("max-parts", "2")]
        checkEmptyBody reporter "list parts failure" capture

/-! ## Upload a copied part -/

/-- The source object a copied part names. Its key carries a space and a separator, so the
single encoding the header requires is observable. -/
private def copySourceObject : S3.ObjectRef :=
  { bucket := "source-bucket", key := "source key/copy.txt" }

/-- The encoded `x-amz-copy-source` value, derived from the same public encoding the copy rule
uses: the bucket as one path segment and the key as a path. -/
private def expectedCopySource : String :=
  "/" ++ Http.encodePathSegment copySourceObject.bucket ++ "/"
    ++ Http.encodePath copySourceObject.key

/-- UploadPartCopy binds the source in the encoded `x-amz-copy-source` header and the target
part in its upload identifier and part number; both reach the signed request. The returned ETag
is the XML document's value, quotes included, not the differing ETag response header. The AWS
descriptor supports the operation, so the request follows the descriptor's endpoint and reads
the clock once, which also shows the same peer and counter a refusal case reports on are
observable when an effect does occur.
Why: a copied part must be attributed to the right source and target part, and its ETag must be
the one a later completion echoes. -/
private def checkUploadPartCopy (reporter : Reporter) (executable captureDir : String) :
    IO Unit :=
  let capturePath := captureDir ++ "/upload-part-copy.txt"
  match Blob.Provider.aws "us-east-1" .path with
  | .error refusal =>
      reporter.fail "copy part: descriptor resolves" (reprStr refusal)
  | .ok resolved =>
      withPeer reporter executable "upload-part-copy" capturePath fun peer => do
        let descriptor := loopbackDescriptor resolved peer.port
        let reads ← IO.mkRef 0
        let client := countingClockClient descriptor.endpoint reads
        match ← runStd
            (uploadPartCopy client descriptor objectRef "upload-123" 3 copySourceObject) with
        | .error failure =>
            reporter.fail "copy part: exact quoted XML ETag"
              s!"expected .ok \"\\\"etag-copy-part-3\\\"\", got error {reprStr failure}"
        | .ok etag => do
            reporter.check "copy part: peer capture present" (← fileExists capturePath)
            let capture ← readCapture capturePath
            reporter.checkEq "copy part: exact quoted XML ETag" "\"etag-copy-part-3\"" etag
            checkRequest reporter "copy part" capture "PUT" "/bucket/key"
              #[("partNumber", "3"), ("uploadId", "upload-123")]
            reporter.checkEq "copy part: encoded x-amz-copy-source"
              (some expectedCopySource) (header? capture "x-amz-copy-source")
            reporter.check "copy part: signed x-amz-copy-source"
              (signed? capture "x-amz-copy-source")
            reporter.check "copy part: signed host" (signed? capture "host")
            checkEmptyBody reporter "copy part" capture
            reporter.checkEq "copy part: clock read once" 1 (← reads.get)

/-- A GCS descriptor records `UploadPartCopy` as not implemented, so the copy returns that exact
typed refusal before the clock is read or a request is built. The counter and the peer are the
same ones the AWS case in this file shows respond to a copy, so an untouched clock and an absent
capture are observations rather than assumptions.
Why: a provider that does not implement a part copy must fail closed with its own typed reason
instead of sending a request another provider would accept. -/
private def checkUploadPartCopyRefused (reporter : Reporter) (executable captureDir : String) :
    IO Unit :=
  let capturePath := captureDir ++ "/upload-part-copy-refused.txt"
  match Blob.Provider.gcsXml "europe-west1" .path with
  | .error refusal =>
      reporter.fail "copy part refused: descriptor resolves" (reprStr refusal)
  | .ok resolved =>
      withPeer reporter executable "error-501" capturePath fun peer => do
        let descriptor := loopbackDescriptor resolved peer.port
        let reads ← IO.mkRef 0
        let client := countingClockClient descriptor.endpoint reads
        let outcome ← runStd
          (uploadPartCopy client descriptor objectRef "upload-123" 3 copySourceObject)
        let expected : Blob.Provider.Unsupported :=
          .operation .gcsXml .uploadPartCopy .notImplemented
        match outcome with
        | .error (.unsupported refusal) =>
            reporter.checkEq "copy part refused: exact provider, operation, and reason"
              expected refusal
        | .error failure =>
            reporter.fail "copy part refused: typed unsupported refusal" (reprStr failure)
        | .ok _ =>
            reporter.fail "copy part refused: typed unsupported refusal"
              "the operation succeeded"
        reporter.checkEq "copy part refused: clock untouched" 0 (← reads.get)
        reporter.check "copy part refused: no request reached the peer"
          (!(← fileExists capturePath))

/-! ## List uploads -/

/-- The raw query components of the captured target, exactly as they reached the wire, or
`none` when the target carried no `?` at all. Unlike `splitTarget`, nothing is normalized: the
constructing-pair spelling stays `name=`. -/
private def rawQueryComponents (target : String) : Option (Array String) :=
  match target.splitOn "?" with
  | [] => none
  | [_path] => some #[]
  | _path :: query :: _ => some (query.splitOn "&").toArray

/-- The raw query components that name the `uploads` subresource. A bare subresource is the
single component `uploads`; the constructing-pair spelling `uploads=`, an encoded value, or a
duplicate is a different component list, so the whole list is what the check compares. -/
private def uploadsWireComponents (target : String) : Array String :=
  match rawQueryComponents target with
  | none => #[]
  | some components =>
      components.filter fun component =>
        match component.splitOn "=" with
        | name :: _ => name == "uploads"
        | [] => false

private def listUploadsOptions : ListMultipartUploadsOptions :=
  { keyPrefix := some "prefix"
    delimiter := some "."
    keyMarker := some "after-key"
    uploadIdMarker := some "after-upload"
    maxUploads := some 7 }

private def expectedUpload : UploadSummary :=
  { key := "prefix.item"
    uploadId := "upload-42"
    initiated := "2024-01-02T03:04:05.000Z"
    storageClass := some "STANDARD" }

/-- One ListMultipartUploads page carries the single in-progress upload with its exact
identifier, raw `Initiated` timestamp and storage class, the common prefix, both continuation
markers and the truncated flag. The descriptor's capability permits the operation, so the
signed GET names the bucket and binds each of the five options to its own query field, sends
no body, and the raw target spells the subresource as the bare component `uploads`. The AWS
descriptor reads the clock once and the peer capture exists, the same two detectors the
refusal case below reports on.
Why: a page's continuation state and grouped keys belong to the page, and the documented
`GET /?uploads` subresource must not be sent as `uploads=`. -/
private def checkListUploadsPage (reporter : Reporter) (executable captureDir : String) :
    IO Unit :=
  let capturePath := captureDir ++ "/list-uploads.txt"
  match Blob.Provider.aws "us-east-1" .path with
  | .error refusal =>
      reporter.fail "list uploads: descriptor resolves" (reprStr refusal)
  | .ok resolved =>
      withPeer reporter executable "list-uploads" capturePath fun peer => do
        let descriptor := loopbackDescriptor resolved peer.port
        let reads ← IO.mkRef 0
        let client := countingClockClient descriptor.endpoint reads
        match ← runStd
            (listMultipartUploads client descriptor "bucket" listUploadsOptions) with
        | .error failure =>
            reporter.fail "list uploads: exact truncated page"
              s!"expected the truncated page, got error {reprStr failure}"
        | .ok page => do
            reporter.check "list uploads: peer capture present" (← fileExists capturePath)
            reporter.checkEq "list uploads: isTruncated" true page.isTruncated
            reporter.checkEq "list uploads: nextKeyMarker" (some "next-key")
              page.nextKeyMarker
            reporter.checkEq "list uploads: nextUploadIdMarker" (some "next-upload")
              page.nextUploadIdMarker
            reporter.checkEq "list uploads: common prefixes" #["prefix.group."]
              page.commonPrefixes
            reporter.checkEq "list uploads: upload records" #[expectedUpload] page.uploads
            let capture ← readCapture capturePath
            checkRequest reporter "list uploads" capture "GET" "/bucket"
              #[("uploads", ""), ("prefix", "prefix"), ("delimiter", "."),
                ("key-marker", "after-key"), ("upload-id-marker", "after-upload"),
                ("max-uploads", "7")]
            checkEmptyBody reporter "list uploads" capture
            reporter.checkEq "list uploads: raw uploads subresource is bare" #["uploads"]
              (uploadsWireComponents capture.target)
            reporter.checkEq "list uploads: clock read once" 1 (← reads.get)

/-- A truncated uploads page without `NextKeyMarker` is refused with the exact document error
naming that field, not returned as a page whose continuation is unusable.
Why: silently returning a truncated listing without the key continuation would stop a caller
that follows the markers. -/
private def checkListUploadsMissingKeyMarker (reporter : Reporter)
    (executable captureDir : String) : IO Unit :=
  let capturePath := captureDir ++ "/list-uploads-missing-next-key.txt"
  match Blob.Provider.aws "us-east-1" .path with
  | .error refusal =>
      reporter.fail "list uploads truncated without key marker: descriptor resolves"
        (reprStr refusal)
  | .ok resolved =>
      withPeer reporter executable "list-uploads-missing-next-key" capturePath fun peer => do
        let descriptor := loopbackDescriptor resolved peer.port
        let reads ← IO.mkRef 0
        let client := countingClockClient descriptor.endpoint reads
        match ← runStd (listMultipartUploads client descriptor "bucket" listUploadsOptions) with
        | .error (.document (.missingField name)) =>
            reporter.checkEq
              "list uploads truncated without key marker: exact document failure"
              "NextKeyMarker" name
        | .error failure =>
            reporter.fail "list uploads truncated without key marker: exact document failure"
              (reprStr failure)
        | .ok page =>
            reporter.fail "list uploads truncated without key marker: exact document failure"
              s!"the operation returned the page {repr page}"

/-- A truncated uploads page without `NextUploadIdMarker` is refused with the exact document
error naming that field, not returned as a page whose continuation is unusable.
Why: the upload-identifier marker is half the continuation pair, and a page missing it cannot
be followed. -/
private def checkListUploadsMissingUploadIdMarker (reporter : Reporter)
    (executable captureDir : String) : IO Unit :=
  let capturePath := captureDir ++ "/list-uploads-missing-next-upload-id.txt"
  match Blob.Provider.aws "us-east-1" .path with
  | .error refusal =>
      reporter.fail "list uploads truncated without upload id marker: descriptor resolves"
        (reprStr refusal)
  | .ok resolved =>
      withPeer reporter executable "list-uploads-missing-next-upload-id" capturePath
        fun peer => do
          let descriptor := loopbackDescriptor resolved peer.port
          let reads ← IO.mkRef 0
          let client := countingClockClient descriptor.endpoint reads
          match ← runStd
              (listMultipartUploads client descriptor "bucket" listUploadsOptions) with
          | .error (.document (.missingField name)) =>
              reporter.checkEq
                "list uploads truncated without upload id marker: exact document failure"
                "NextUploadIdMarker" name
          | .error failure =>
              reporter.fail
                "list uploads truncated without upload id marker: exact document failure"
                (reprStr failure)
          | .ok page =>
              reporter.fail
                "list uploads truncated without upload id marker: exact document failure"
                s!"the operation returned the page {repr page}"

/-- A truncated page whose `NextKeyMarker` is the single character `" "` must return that
marker exactly: a nonempty object-key marker is continuation data even when its only character
is a space, and trimming it would turn a continuable page into one whose continuation state is
unusable.
Why: a caller that follows the returned markers would otherwise stop at a page the provider
marked as truncated. -/
private def checkListUploadsSpaceOnlyKeyMarker (reporter : Reporter)
    (executable captureDir : String) : IO Unit :=
  let capturePath := captureDir ++ "/list-uploads-space-only-next-key.txt"
  match Blob.Provider.aws "us-east-1" .path with
  | .error refusal =>
      reporter.fail "list uploads space-only key marker: descriptor resolves"
        (reprStr refusal)
  | .ok resolved =>
      withPeer reporter executable "list-uploads-space-only-next-key" capturePath
        fun peer => do
          let descriptor := loopbackDescriptor resolved peer.port
          let reads ← IO.mkRef 0
          let client := countingClockClient descriptor.endpoint reads
          match ← runStd
              (listMultipartUploads client descriptor "bucket" listUploadsOptions) with
          | .error failure =>
              reporter.fail "list uploads space-only key marker: nextKeyMarker"
                s!"expected some \" \", got error {reprStr failure}"
          | .ok page => do
              reporter.checkEq "list uploads space-only key marker: isTruncated" true
                page.isTruncated
              reporter.checkEq "list uploads space-only key marker: nextKeyMarker"
                (some " ") page.nextKeyMarker
              reporter.checkEq "list uploads space-only key marker: nextUploadIdMarker"
                (some "next-upload") page.nextUploadIdMarker
              reporter.checkEq "list uploads space-only key marker: upload records"
                #[expectedUpload] page.uploads
              reporter.checkEq "list uploads space-only key marker: clock read once" 1
                (← reads.get)

/-- A truncated page whose `NextUploadIdMarker` is the single character `" "` must return that
marker exactly: the upload-identifier marker is nonempty continuation data and must not be
normalized away.
Why: the marker pair is the page's continuation state, so dropping half of it stops a caller
that the provider said should continue. -/
private def checkListUploadsSpaceOnlyUploadIdMarker (reporter : Reporter)
    (executable captureDir : String) : IO Unit :=
  let capturePath := captureDir ++ "/list-uploads-space-only-next-upload-id.txt"
  match Blob.Provider.aws "us-east-1" .path with
  | .error refusal =>
      reporter.fail "list uploads space-only upload id marker: descriptor resolves"
        (reprStr refusal)
  | .ok resolved =>
      withPeer reporter executable "list-uploads-space-only-next-upload-id" capturePath
        fun peer => do
          let descriptor := loopbackDescriptor resolved peer.port
          let reads ← IO.mkRef 0
          let client := countingClockClient descriptor.endpoint reads
          match ← runStd
              (listMultipartUploads client descriptor "bucket" listUploadsOptions) with
          | .error failure =>
              reporter.fail "list uploads space-only upload id marker: nextUploadIdMarker"
                s!"expected some \" \", got error {reprStr failure}"
          | .ok page => do
              reporter.checkEq "list uploads space-only upload id marker: isTruncated" true
                page.isTruncated
              reporter.checkEq "list uploads space-only upload id marker: nextKeyMarker"
                (some "next-key") page.nextKeyMarker
              reporter.checkEq "list uploads space-only upload id marker: nextUploadIdMarker"
                (some " ") page.nextUploadIdMarker
              reporter.checkEq "list uploads space-only upload id marker: upload records"
                #[expectedUpload] page.uploads
              reporter.checkEq "list uploads space-only upload id marker: clock read once" 1
                (← reads.get)

/-- A complete page that omits both continuation-marker elements is still a valid page: the
provider reporting `IsTruncated=false` makes the absent markers decode as `none`, and the
operation returns the page rather than refusing it.
Why: the marker pair is the continuation state of a truncated page, so a complete page must not
be rejected only because a provider left the optional elements out. -/
private def checkListUploadsNonTruncatedMissingMarkers (reporter : Reporter)
    (executable captureDir : String) : IO Unit :=
  let capturePath := captureDir ++ "/list-uploads-nontruncated-missing-markers.txt"
  match Blob.Provider.aws "us-east-1" .path with
  | .error refusal =>
      reporter.fail "list uploads non-truncated missing markers: descriptor resolves"
        (reprStr refusal)
  | .ok resolved =>
      withPeer reporter executable "list-uploads-nontruncated-missing-markers" capturePath
        fun peer => do
          let descriptor := loopbackDescriptor resolved peer.port
          let reads ← IO.mkRef 0
          let client := countingClockClient descriptor.endpoint reads
          match ← runStd
              (listMultipartUploads client descriptor "bucket" listUploadsOptions) with
          | .error failure =>
              reporter.fail "list uploads non-truncated missing markers: exact complete page"
                s!"expected the non-truncated page, got error {reprStr failure}"
          | .ok page => do
              reporter.checkEq "list uploads non-truncated missing markers: isTruncated" false
                page.isTruncated
              reporter.checkEq "list uploads non-truncated missing markers: nextKeyMarker"
                (none : Option String) page.nextKeyMarker
              reporter.checkEq "list uploads non-truncated missing markers: nextUploadIdMarker"
                (none : Option String) page.nextUploadIdMarker

/-- A complete page whose continuation-marker elements are present but explicitly empty carries
no continuation state: both markers decode as `none`, not as the empty string.
Why: an element with no text names no continuation position, so treating it as a value would
hand a caller a marker it cannot use. -/
private def checkListUploadsNonTruncatedEmptyMarkers (reporter : Reporter)
    (executable captureDir : String) : IO Unit :=
  let capturePath := captureDir ++ "/list-uploads-nontruncated-empty-markers.txt"
  match Blob.Provider.aws "us-east-1" .path with
  | .error refusal =>
      reporter.fail "list uploads non-truncated empty markers: descriptor resolves"
        (reprStr refusal)
  | .ok resolved =>
      withPeer reporter executable "list-uploads-nontruncated-empty-markers" capturePath
        fun peer => do
          let descriptor := loopbackDescriptor resolved peer.port
          let reads ← IO.mkRef 0
          let client := countingClockClient descriptor.endpoint reads
          match ← runStd
              (listMultipartUploads client descriptor "bucket" listUploadsOptions) with
          | .error failure =>
              reporter.fail "list uploads non-truncated empty markers: exact complete page"
                s!"expected the non-truncated page, got error {reprStr failure}"
          | .ok page => do
              reporter.checkEq "list uploads non-truncated empty markers: isTruncated" false
                page.isTruncated
              reporter.checkEq "list uploads non-truncated empty markers: nextKeyMarker"
                (none : Option String) page.nextKeyMarker
              reporter.checkEq "list uploads non-truncated empty markers: nextUploadIdMarker"
                (none : Option String) page.nextUploadIdMarker

/-- A Hetzner descriptor records `ListMultipartUploads` as unverified, so the listing returns
that exact typed refusal before the clock is read or a request is built. The valid-response
peer and the counted clock are the ones the AWS case in this file shows respond to the same
call, so an untouched clock and an absent capture are observations rather than assumptions.
Why: a provider whose documentation does not establish the operation must fail closed with its
own typed reason instead of sending a request another provider would accept. -/
private def checkListUploadsRefused (reporter : Reporter) (executable captureDir : String) :
    IO Unit :=
  let capturePath := captureDir ++ "/list-uploads-refused.txt"
  match Blob.Provider.hetzner "fsn1" with
  | .error refusal =>
      reporter.fail "list uploads refused: descriptor resolves" (reprStr refusal)
  | .ok resolved =>
      withPeer reporter executable "list-uploads" capturePath fun peer => do
        let descriptor := loopbackDescriptor resolved peer.port
        let reads ← IO.mkRef 0
        let client := countingClockClient descriptor.endpoint reads
        let outcome ← runStd
          (listMultipartUploads client descriptor "bucket" listUploadsOptions)
        let expected : Blob.Provider.Unsupported :=
          .operation .hetzner .listMultipartUploads .unverified
        match outcome with
        | .error (.unsupported refusal) =>
            reporter.checkEq "list uploads refused: exact provider, operation, and reason"
              expected refusal
        | .error failure =>
            reporter.fail "list uploads refused: typed unsupported refusal" (reprStr failure)
        | .ok _ =>
            reporter.fail "list uploads refused: typed unsupported refusal"
              "the operation succeeded"
        reporter.checkEq "list uploads refused: clock untouched" 0 (← reads.get)
        reporter.check "list uploads refused: no request reached the peer"
          (!(← fileExists capturePath))

/-! ## Entry point -/

def run (args : List String) : IO UInt32 := do
  let executable ←
    match args.head? with
    | some path => pure path
    | none => throw (IO.userError
      "usage: blob-s3-multipart-lifecycle <compiled peer> <capture-directory>")
  let captureDir ←
    match args.drop 1 |>.head? with
    | some path => pure path
    | none => throw (IO.userError
      "usage: blob-s3-multipart-lifecycle <compiled peer> <capture-directory>")
  let reporter ← Reporter.new
  checkDetectorControl reporter
  checkCreateSuccess reporter executable captureDir
  checkCreateProviderFailure reporter executable captureDir
  checkCreateBuildRefusal reporter
  checkCreateSignRefusal reporter
  checkCreateTransportRefusal reporter
  checkUploadPart reporter executable captureDir
  checkRetriedSourcePart reporter executable captureDir
  checkComplete reporter executable captureDir
  checkAbort reporter executable captureDir
  checkAbortProviderFailure reporter executable captureDir
  checkListPartsPage reporter executable captureDir
  checkListPartsMissingMarker reporter executable captureDir
  checkListPartsProviderFailure reporter executable captureDir
  checkUploadPartCopy reporter executable captureDir
  checkUploadPartCopyRefused reporter executable captureDir
  checkListUploadsPage reporter executable captureDir
  checkListUploadsMissingKeyMarker reporter executable captureDir
  checkListUploadsMissingUploadIdMarker reporter executable captureDir
  checkListUploadsSpaceOnlyKeyMarker reporter executable captureDir
  checkListUploadsSpaceOnlyUploadIdMarker reporter executable captureDir
  checkListUploadsNonTruncatedMissingMarkers reporter executable captureDir
  checkListUploadsNonTruncatedEmptyMarkers reporter executable captureDir
  checkListUploadsRefused reporter executable captureDir
  let failures ← reporter.failures.get
  let total ← reporter.total.get
  if failures == 0 then
    IO.println s!"{total} checks passed"
    pure 0
  else do
    IO.println s!"{failures} of {total} checks failed"
    pure 1

end BlobS3MultipartLifecycleContract

def main (args : List String) : IO UInt32 :=
  BlobS3MultipartLifecycleContract.run args
