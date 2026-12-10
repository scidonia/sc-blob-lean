/-
  The Azure client operation contract for `Blob.Azure.Client`.

  A downstream consumer package imports the Azure client and `BlobTransportStd`, then drives the
  caller-facing Put/Get/Head/Delete Blob operations, block upload, container create/list/delete,
  typed error mapping, fail-closed authorization forms, and the service-SAS URL path from a
  fixed-clock client over actual TCP loopback to the scripted peer in `peer.c`. The peer binds
  only `127.0.0.1` on an ephemeral port, records the parsed method, target, observed headers,
  declared and received body lengths, and the received body, and validates the expected
  Authorization in memory.

  The customer-provided-key PUT/GET cases run instead through a test-local `StateM` transport at
  an HTTPS endpoint: it records the request the operation actually built and returns a synthetic
  response, so those cases inspect the header and Authorization values in memory. A keyed
  non-success must answer with status alone: those cases make the fake's provider Message echo
  the key header and the Authorization the operation actually sent, so the failure and its
  `Repr` are checked against values the response demonstrably carried, while a no-key control
  shows the provider's own Code and Message still decode. The redaction case asserts the public
  key/options `Repr` and the returned failure representation; the non-HTTPS refusal case uses the
  same transport to prove that a keyed call is refused before dispatch while an unkeyed HTTP
  call still reaches it. None of these cases opens a socket.

  Each loopback case asserts the operation's observable result and, where a request is part of the
  outcome, the recorded field bound to it. The capture never carries Authorization, the
  credential, a SAS signature, or a complete signed URL: the peer reports only
  `AUTH exact|mismatch|absent`, redacts every `sig` query value, and receives expected
  Authorization and synthetic signature values over a private control pipe. Case labels
  name the operation and the assertion only.

  The synthetic signatures and the expected Authorization are test scaffolding, not a second
  transport. The direct-transport probe in the fail-closed cases proves that the same peer
  records and answers a request, so a zero count after the public call is affirmative evidence.
-/
import Blob.Azure.Client
import Blob.Azure.Facade
import Blob.Azure.Auth
import ScCrypto
import Http.Time
import BlobTransportStd

namespace BlobAzureContract

open Blob (TransportError)
open Blob.Azure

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

/-! ## Fixed test inputs -/

/-- The signer instant. `Http.Time.rfc1123` derives the `x-ms-date` the peer must observe. -/
private def fixedEpoch : Nat := 1435361952

private def expectedHttpDate : String := (Http.Time.rfc1123 fixedEpoch).getD ""

private def accountName : String := "contractaccount"

/-- The decoded octets of a fixed, non-production test key. -/
private def credentials : Blob.Azure.Auth.Credentials :=
  { accountName, accountKey := Blob.Azure.Auth.SecretKey.ofBytes "contract-shared-key".toUTF8 }

private def apiVersion : String := "2019-12-12"

/-- The synthetic raw signature the redaction fixtures echo, and the URL wire spelling derived
from it. Neither is printed. -/
private def sasRawOne : String := "wire+/sig=="
private def sasRawTwo : String := "wire-two+/sig=="
private def sasEncodedOne : String := Http.percentEncode sasRawOne
private def sasEncodedTwo : String := Http.percentEncode sasRawTwo

/-! ## Small value helpers -/

private def splitFirst (text : String) : String × String :=
  match text.splitOn " " with
  | [] => ("", "")
  | [one] => (one, "")
  | one :: rest => (one, String.intercalate " " rest)

private def appears (haystack needle : String) : Bool :=
  (haystack.splitOn needle).length > 1

private def targetPath (target : String) : String :=
  match target.splitOn "?" with
  | path :: _ => path
  | [] => target

private def queryValue? (target name : String) : Option String :=
  match target.splitOn "?" with
  | [_] => none
  | _path :: rest =>
      let query := String.intercalate "?" rest
      (query.splitOn "&").findSome? fun part =>
        match part.splitOn "=" with
        | [key, value] => if key == name then some value else none
        | [key] => if key == name then some "" else none
        | key :: more => if key == name then some (String.intercalate "=" more) else none
        | [] => none
  | [] => none

private def queryField? (url : Http.Url) (name : String) : Option String :=
  match url.query with
  | .empty => none
  | .params pairs => (pairs.find? fun pair => pair.1 == name).map (fun pair => pair.2)
  | .raw text =>
      if text.isEmpty then none
      else
        (text.splitOn "&").findSome? fun part =>
          match part.splitOn "=" with
          | [key, value] => if key == name then some value else none
          | [key] => if key == name then some "" else none
          | key :: more => if key == name then some (String.intercalate "=" more) else none
          | [] => none

private def hexValue? (c : Char) : Option UInt8 :=
  let n := c.toNat
  if 48 ≤ n && n ≤ 57 then some (UInt8.ofNat (n - 48))
  else if 65 ≤ n && n ≤ 70 then some (UInt8.ofNat (n - 55))
  else if 97 ≤ n && n ≤ 102 then some (UInt8.ofNat (n - 87))
  else none

private def percentDecode? (text : String) : Option String :=
  let rec go (chars : List Char) (out : Array UInt8) : Option (Array UInt8) :=
    match chars with
    | [] => some out
    | '%' :: high :: low :: rest =>
        match hexValue? high, hexValue? low with
        | some h, some l => go rest (out.push (h * 16 + l))
        | _, _ => none
    | '%' :: _ => none
    | c :: rest =>
        if c.toNat < 256 then go rest (out.push (UInt8.ofNat c.toNat)) else none
  match go text.toList #[] with
  | some bytes => String.fromUTF8? (ByteArray.mk bytes)
  | none => none

private def bytesOfHex? (text : String) : Option ByteArray :=
  let rec go (chars : List Char) (out : Array UInt8) : Option (Array UInt8) :=
    match chars with
    | [] => some out
    | high :: low :: rest =>
        match hexValue? high, hexValue? low with
        | some h, some l => go rest (out.push (h * 16 + l))
        | _, _ => none
    | _ => none
  match go text.toList #[] with
  | some bytes => some (ByteArray.mk bytes)
  | none => none

/-- Decode a committed BlockList body into its ordered `Latest` identifiers through the public
XML tree, checking the root element. The assertion binds these parsed identifiers to the staged
block identifiers; a token search over concatenated text would not establish that relation. -/
private def parsedLatestIds (body : ByteArray) : Except String (Array String) := do
  match Blob.Xml.parse body with
  | .error _ => throw "the committed body is not a parseable XML document"
  | .ok root =>
      if root.name != "BlockList" then
        throw "the committed document root is not BlockList"
      pure ((root.childrenNamed "Latest").map fun child => child.text)

private def substitute (template : String) (pairs : Array (String × String)) : String :=
  pairs.foldl (fun text pair => String.intercalate pair.2 (text.splitOn pair.1)) template

/-- The XML-entity spelling of the first synthetic signature: `+` and `/` as decimal character
references, exactly as the redaction fixture carries them. Derived from the raw value so the
fixture and the positive control cannot disagree. -/
private def sasEntityOne : String :=
  substitute sasRawOne #[("+", "&#43;"), ("/", "&#47;")]

/-- A valid mixed-case percent-encoding of the same raw signature, exactly as the redaction
fixture carries it. `percentDecode?` must reduce it to the raw value. -/
private def sasMixedOne : String := "wire%2b%2Fsig%3d%3D"

/-- The XML-entity spelling of the mixed percent value: every `%` as `&#37;`. It parses to
`sasMixedOne`, which then percent-decodes to the raw signature. -/
private def sasMixedEntityOne : String := substitute sasMixedOne #[("%", "&#37;")]

/-- The lower-case double encoding of the raw signature: percent-encoding the mixed spelling.
One decode yields `sasMixedOne`; two yield the raw signature. -/
private def sasDoubleOne : String := "wire%252b%252Fsig%253d%253D"

/-- The direct text of the first child element named `tag` under the parsed fixture root. The
control uses the shared codec, so it observes the same entity decoding the sanitizer must
protect. -/
private def parsedChildText? (document : ByteArray) (tag : String) : Option String :=
  match Blob.Xml.parse document with
  | .ok root => (root.child? tag).map (fun child => child.text)
  | .error _ => none

/-- One named `label:value` segment of the parsed Message, exact before percent decoding. -/
private def parsedSegment? (message label : String) : Option String :=
  (message.splitOn ";").findSome? fun part =>
    match part.splitOn ":" with
    | [key, value] => if key == label then some value else none
    | key :: rest =>
        if key == label then some (String.intercalate ":" rest) else none
    | [] => none

/-- Whether the parsed Message's named segment is exactly `expected`. -/
private def parsedMessageSegmentIs (document : ByteArray) (label expected : String) : Bool :=
  match (parsedChildText? document "Message").bind (fun message =>
      parsedSegment? message label) with
  | some value => value == expected
  | none => false

/-! ## The loopback peer -/

/-- The peer's `AUTH` observation as an explicit state: `absent` is affirmative, while a
missing or unrecognized record is `unknown`. -/
inductive AuthState where
  | exact
  | mismatch
  | absent
  | unknown
  deriving Repr, BEq

structure Capture where
  method : String := ""
  target : String := ""
  headers : Array (String × String) := #[]
  length : Nat := 0
  bodyHex : String := ""
  auth : AuthState := .unknown

private def header? (capture : Capture) (name : String) : Option String :=
  capture.headers.findSome? fun field =>
    if field.1 == name then some field.2 else none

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

private def startPeer (executable mode capturePath fixturesDir : String) : IO Peer := do
  let child : IO.Process.Child { stdin := .piped, stdout := .piped, stderr := .inherit } ←
    IO.Process.spawn {
      cmd := executable
      args := #[mode, capturePath, fixturesDir]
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

private def withPeer (reporter : Reporter) (executable mode capturePath fixturesDir : String)
    (body : Peer → IO Unit) : IO Unit := do
  try
    let peer ← startPeer executable mode capturePath fixturesDir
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

private def sendControl (peer : Peer) (text : String) : IO Unit := do
  peer.child.stdin.putStr (text ++ "\n")
  peer.child.stdin.flush

private def readControl (peer : Peer) (expected : String) : IO Unit := do
  let line ← readLineFrom peer.child.stdout 128
  let text := line.trimAscii.toString
  if text != expected then
    throw (IO.userError s!"the peer answered {reprStr text} instead of {expected}")

private def countRequests (peer : Peer) : IO Nat := do
  sendControl peer "COUNT"
  let line ← readLineFrom peer.child.stdout 128
  match (line.trimAscii.toString).splitOn " " with
  | ["COUNT", count] => pure (count.toNat?.getD 0)
  | _ => throw (IO.userError "the peer did not answer a request count")

private def resetCount (peer : Peer) : IO Unit := do
  sendControl peer "RESET"
  readControl peer "RESET"

private def finishPeer (peer : Peer) : IO Unit := do
  sendControl peer "FINISH"
  readControl peer "DONE"
  let code ← peer.child.wait
  if code != 0 then
    throw (IO.userError "the peer exited nonzero")

/-! ## Capture safety -/

/-- One forbidden marker and the safe label reported when it occurs. The label never repeats
the value, because two markers are synthetic bearer material. -/
structure Marker where
  label : String
  text : String

private def captureMarkers : Array Marker := #[
  { label := "an Authorization field", text := "SharedKey " },
  { label := "synthetic signature one", text := sasRawOne },
  { label := "synthetic signature one, encoded", text := sasEncodedOne },
  { label := "synthetic signature one, XML entity", text := sasEntityOne },
  { label := "synthetic signature one, mixed case", text := sasMixedOne },
  { label := "synthetic signature one, XML-entity percent", text := sasMixedEntityOne },
  { label := "synthetic signature one, double encoding", text := sasDoubleOne },
  { label := "synthetic signature two", text := sasRawTwo },
  { label := "synthetic signature two, encoded", text := sasEncodedTwo },
  { label := "the invalid-target sentinel", text := "sentinel" }]

private def forbiddenMarker? (text : String) : Option String :=
  captureMarkers.findSome? fun marker =>
    if appears text marker.text then some marker.label else none

private def checkCaptureDetectorControl (reporter : Reporter) : IO Unit := do
  for marker in captureMarkers do
    let sample := "prefix " ++ marker.text ++ " suffix"
    match forbiddenMarker? sample with
    | some found => reporter.checkEq s!"capture redaction control: {marker.label}" marker.label found
    | none =>
        reporter.fail s!"capture redaction control: {marker.label}" "the detector did not fire on its synthetic sample"

private def parseCaptures (text : String) : Array Capture :=
  Id.run do
    let mut records : Array Capture := #[]
    let mut current : Capture := {}
    let mut started := false
    for raw in text.splitOn "\n" do
      let line := raw.trimAscii.toString
      if !line.isEmpty then
        let (tag, rest) := splitFirst line
        match tag with
        | "REQUEST" => do
            if started then records := records.push current
            current := {}
            started := true
        | "METHOD" => current := { current with method := rest }
        | "TARGET" => current := { current with target := rest }
        | "HEADER" =>
            let (name, value) := splitFirst rest
            current := { current with headers := current.headers.push (name.toLower, value) }
        | "LENGTH" => current := { current with length := rest.toNat?.getD 0 }
        | "BODY" => current := { current with bodyHex := rest }
        | "AUTH" =>
            current := { current with
              auth := match rest with
                | "exact" => .exact
                | "mismatch" => .mismatch
                | "absent" => .absent
                | _ => .unknown }
        | _ => pure ()
    if started then records := records.push current
    records

private def readCaptures (path : String) : IO (Array Capture) := do
  let text ← IO.FS.readFile path
  match forbiddenMarker? text with
  | some label => throw (IO.userError s!"the peer capture exposed {label}")
  | none => pure (parseCaptures text)

/-! ## Clients, expected requests, and the probe -/

private def stdConfig : TransportStd.Config :=
  { deadline := some (Std.Time.Millisecond.Offset.ofNat 10000) }

private def runStd (action : Blob.Transport.Std.StdM α) : IO α :=
  Blob.Transport.Std.runStd stdConfig action

private def clientFor (port : Nat) (auth : Blob.Azure.Client.Auth) :
    Blob.Azure.Client.Client Blob.Transport.Std.StdM :=
  { endpoint := { scheme := "http", host := "127.0.0.1", port := some port }
    auth := auth
    clock := pure fixedEpoch }

private def httpUrl (port : Nat) (path : String) : Http.Url :=
  { scheme := "http", host := "127.0.0.1", port := some port, path }

private def blobRef (container blob : String) : Blob.Azure.Client.BlobRef :=
  { container := container, blob := blob }

private def requestOf (method : Http.Method) (url : Http.Url)
    (headers : Array (String × String)) (body : ByteArray := .empty) :
    Except String Http.Request := do
  let mut built : Array Http.Header := #[]
  for (name, value) in headers do
    match Http.Header.of? name value with
    | .ok header => built := built.push header
    | .error _ => throw s!"the contract produced an invalid test header {name}"
  pure { method := method, url := url, headers := built, body := body }

private def expectedAuth? (request : Http.Request) : Except String String := do
  match Blob.Azure.Auth.signSharedKey
      { request, credentials, epochSeconds := fixedEpoch } with
  | .error detail => throw s!"the expected signer refused the request: {detail}"
  | .ok signed =>
      match (Blob.Azure.Auth.SignedRequest.toHttpRequest signed).header? "Authorization" with
      | some value => pure value
      | none => throw "the expected signer produced no Authorization field"

private def expectAuth (peer : Peer) (request : Http.Request) : IO Unit := do
  match expectedAuth? request with
  | .error detail => throw (IO.userError detail)
  | .ok value => sendControl peer ("AUTH " ++ value)

private def expectAuthResult (peer : Peer) (request : Except String Http.Request) : IO Unit := do
  match request with
  | .error detail => throw (IO.userError detail)
  | .ok value => expectAuth peer value

/-- A direct-transport probe: the same peer records it, answers 204, and its count is reset.
Why: a later zero count must be an affirmative observation of that peer, not a listener that
never came up. -/
private def runProbe (reporter : Reporter) (peer : Peer) (label : String) : IO Unit := do
  let request : Http.Request :=
    { method := .get, url := httpUrl peer.port "/__contract_probe" }
  match ← runStd (Blob.Transport.buffered request :
      Blob.Transport.Std.StdM (Except Blob.TransportError Http.Response)) with
  | .error _ => reporter.fail s!"{label}: direct transport probe" "the probe exchange failed"
  | .ok response => reporter.checkEq s!"{label}: probe status" 204 response.status.code
  let before ← countRequests peer
  reporter.checkEq s!"{label}: peer recorded the probe" 1 before
  resetCount peer
  let after ← countRequests peer
  reporter.checkEq s!"{label}: peer count resets to zero" 0 after

private def expectNoRequest (reporter : Reporter) (label : String) (peer : Peer) : IO Unit := do
  let count ← countRequests peer
  reporter.checkEq s!"{label}: peer request count" 0 count
  resetCount peer

private def expectUnsupported (reporter : Reporter) (label : String)
    (expected : Blob.Azure.Client.Unsupported) {α : Type}
    (result : Except Blob.Azure.Client.Failure α) : IO Unit :=
  match result with
  | .error (.unsupported reason) => reporter.checkEq s!"{label}: exact constructor"
      expected reason
  | .error _ => reporter.fail label "the operation returned a different typed failure"
  | .ok _ => reporter.fail label "the operation succeeded"

/-! ## Stream helper -/

private partial def drain (stream : Blob.Stream Blob.Transport.Std.StdM)
    (pieces : Array String) : IO (Except TransportError (Array String)) := do
  match ← runStd stream.next with
  | .error error => pure (.error error)
  | .ok none => pure (.ok pieces)
  | .ok (some (.data bytes)) =>
      drain stream (pieces.push (String.fromUTF8? bytes |>.getD ""))
  | .ok (some (.trailers _)) => drain stream pieces

/-! ## C1 — blob operations -/

private def checkPutBlob (reporter : Reporter) (executable captureDir fixtures : String) : IO Unit :=
  withPeer reporter executable "put" (captureDir ++ "/put.txt") fixtures fun peer => do
    let body : ByteArray := "AZ13".toUTF8
    let blob := blobRef "photos" "cover.png"
    expectAuthResult peer (requestOf .put (httpUrl peer.port "/photos/cover.png")
      #[("x-ms-version", apiVersion), ("x-ms-blob-type", "BlockBlob"),
        ("Content-Length", toString body.size)] body)
    let result ← runStd (Blob.Azure.Client.putBlob (clientFor peer.port (.sharedKey credentials))
      blob body)
    finishPeer peer
    let captures ← readCaptures (captureDir ++ "/put.txt")
    match result with
    | .error _ => reporter.fail "AZC1a: Put Blob returns .ok ()" "the operation returned a failure"
    | .ok () => reporter.pass "AZC1a: Put Blob returns .ok ()"
    reporter.checkEq "AZC1a: one request" 1 captures.size
    match captures[0]? with
    | none => reporter.fail "AZC1a: request record" "the peer recorded no request"
    | some capture => do
        reporter.checkEq "AZC1a: method" "PUT" capture.method
        reporter.checkEq "AZC1a: target" "/photos/cover.png" capture.target
        reporter.checkEq "AZC1a: x-ms-version" (some apiVersion)
          (header? capture "x-ms-version")
        reporter.checkEq "AZC1a: x-ms-date" (some expectedHttpDate)
          (header? capture "x-ms-date")
        reporter.checkEq "AZC1a: x-ms-blob-type" (some "BlockBlob")
          (header? capture "x-ms-blob-type")
        reporter.checkEq "AZC1a: Content-Length" (some "4")
          (header? capture "content-length")
        reporter.checkEq "AZC1a: received body length" 4 capture.length
        reporter.checkEq "AZC1a: received body" "415a3133" capture.bodyHex
        reporter.checkEq "AZC1a: Authorization matches the independent signer"
          .exact capture.auth

private def checkGetBlob (reporter : Reporter) (executable captureDir fixtures : String) : IO Unit :=
  withPeer reporter executable "get" (captureDir ++ "/get.txt") fixtures fun peer => do
    let blob := blobRef "photos" "cover.png"
    expectAuthResult peer (requestOf .get (httpUrl peer.port "/photos/cover.png")
      #[("x-ms-version", apiVersion)])
    let result ← runStd (Blob.Azure.Client.getBlob (clientFor peer.port (.sharedKey credentials))
      blob)
    finishPeer peer
    let captures ← readCaptures (captureDir ++ "/get.txt")
    match result with
    | .error _ => reporter.fail "AZC1b: Get Blob returns a 200 result" "the operation returned a failure"
    | .ok value => do
        reporter.checkEq "AZC1b: status" 200 value.status.code
        reporter.checkEq "AZC1b: exact ETag" (some "\"get-etag-1\"") value.metadata.etag
        reporter.checkEq "AZC1b: content length" (some 5) value.metadata.contentLength
        reporter.checkEq "AZC1b: content type" (some "application/octet-stream")
          value.metadata.contentType
        let piecesResult ← drain value.stream #[]
        match piecesResult with
        | .error _ => reporter.fail "AZC1b: stream yields hello" "the stream failed"
        | .ok pieces => reporter.checkEq "AZC1b: stream yields hello" "hello" (String.join pieces.toList)
        runStd value.stream.close
    reporter.checkEq "AZC1b: one request" 1 captures.size
    match captures[0]? with
    | none => reporter.fail "AZC1b: request record" "the peer recorded no request"
    | some capture => do
        reporter.checkEq "AZC1b: method" "GET" capture.method
        reporter.checkEq "AZC1b: target" "/photos/cover.png" capture.target
        reporter.checkEq "AZC1b: x-ms-version" (some apiVersion)
          (header? capture "x-ms-version")
        reporter.checkEq "AZC1b: x-ms-date" (some expectedHttpDate)
          (header? capture "x-ms-date")
        reporter.checkEq "AZC1b: Authorization matches the independent signer"
          .exact capture.auth

private def checkHeadBlob (reporter : Reporter) (executable captureDir fixtures : String) : IO Unit :=
  withPeer reporter executable "head" (captureDir ++ "/head.txt") fixtures fun peer => do
    let blob := blobRef "photos" "cover.png"
    expectAuthResult peer (requestOf .head (httpUrl peer.port "/photos/cover.png")
      #[("x-ms-version", apiVersion)])
    let result ← runStd (Blob.Azure.Client.headBlob (clientFor peer.port (.sharedKey credentials))
      blob)
    finishPeer peer
    let captures ← readCaptures (captureDir ++ "/head.txt")
    match result with
    | .error _ => reporter.fail "AZC1c: Head Blob returns metadata" "the operation returned a failure"
    | .ok metadata => do
        reporter.checkEq "AZC1c: exact ETag" (some "\"head-etag-1\"") metadata.etag
        reporter.checkEq "AZC1c: content length" (some 11) metadata.contentLength
        reporter.checkEq "AZC1c: content type" (some "application/octet-stream")
          metadata.contentType
    reporter.checkEq "AZC1c: one request" 1 captures.size
    match captures[0]? with
    | none => reporter.fail "AZC1c: request record" "the peer recorded no request"
    | some capture => do
        reporter.checkEq "AZC1c: method" "HEAD" capture.method
        reporter.checkEq "AZC1c: target" "/photos/cover.png" capture.target
        reporter.checkEq "AZC1c: x-ms-version" (some apiVersion)
          (header? capture "x-ms-version")
        reporter.checkEq "AZC1c: x-ms-date" (some expectedHttpDate)
          (header? capture "x-ms-date")
        reporter.checkEq "AZC1c: Authorization matches the independent signer"
          .exact capture.auth

private def checkDeleteBlob (reporter : Reporter) (executable captureDir fixtures : String) : IO Unit :=
  withPeer reporter executable "delete" (captureDir ++ "/delete.txt") fixtures fun peer => do
    let blob := blobRef "photos" "cover.png"
    expectAuthResult peer (requestOf .delete (httpUrl peer.port "/photos/cover.png")
      #[("x-ms-version", apiVersion)])
    let result ← runStd (Blob.Azure.Client.deleteBlob (clientFor peer.port (.sharedKey credentials))
      blob)
    finishPeer peer
    let captures ← readCaptures (captureDir ++ "/delete.txt")
    match result with
    | .error _ => reporter.fail "AZC1d: Delete Blob returns .ok ()" "the operation returned a failure"
    | .ok () => reporter.pass "AZC1d: Delete Blob returns .ok ()"
    reporter.checkEq "AZC1d: one request" 1 captures.size
    match captures[0]? with
    | none => reporter.fail "AZC1d: request record" "the peer recorded no request"
    | some capture => do
        reporter.checkEq "AZC1d: method" "DELETE" capture.method
        reporter.checkEq "AZC1d: target" "/photos/cover.png" capture.target
        reporter.checkEq "AZC1d: x-ms-version" (some apiVersion)
          (header? capture "x-ms-version")
        reporter.checkEq "AZC1d: x-ms-date" (some expectedHttpDate)
          (header? capture "x-ms-date")
        reporter.checkEq "AZC1d: Authorization matches the independent signer"
          .exact capture.auth

/-- A DELETE of an absent blob whose 404 carries the decoded `BlobNotFound` document keeps the
provider's document: the status, code, and message are each bound to their own field, and the
request is the DELETE for the named blob.
Why: a Shared Key non-success that carried an error document is exactly what the caller gets to
reconcile, so the provider's own Code and Message must survive. -/
private def checkDeleteBlobNotFound (reporter : Reporter) (executable captureDir fixtures : String) :
    IO Unit :=
  let capturePath := captureDir ++ "/delete-not-found.txt"
  withPeer reporter executable "error-404" capturePath fixtures fun peer => do
    let blob := blobRef "photos" "cover.png"
    expectAuthResult peer (requestOf .delete (httpUrl peer.port "/photos/cover.png")
      #[("x-ms-version", apiVersion)])
    let result ← runStd (Blob.Azure.Client.deleteBlob
      (clientFor peer.port (.sharedKey credentials)) blob)
    finishPeer peer
    let captures ← readCaptures capturePath
    match result with
    | .error (.service status response) => do
        reporter.checkEq "AZC1d-missing: status" 404 status.code
        reporter.checkEq "AZC1d-missing: code" "BlobNotFound" response.code
        reporter.checkEq "AZC1d-missing: message" "Blob fixture says missing." response.message
    | .error (.status status) =>
        reporter.fail "AZC1d-missing: decoded service failure"
          s!"the failure carried only status {status.code} instead of the provider document"
    | .error _ =>
        reporter.fail "AZC1d-missing: decoded service failure"
          "the operation returned a different typed failure"
    | .ok () =>
        reporter.fail "AZC1d-missing: decoded service failure" "the operation succeeded"
    reporter.checkEq "AZC1d-missing: one request" 1 captures.size
    match captures[0]? with
    | none => reporter.fail "AZC1d-missing: request record" "the peer recorded no request"
    | some capture => do
        reporter.checkEq "AZC1d-missing: method" "DELETE" capture.method
        reporter.checkEq "AZC1d-missing: target" "/photos/cover.png" capture.target
        reporter.checkEq "AZC1d-missing: x-ms-version" (some apiVersion)
          (header? capture "x-ms-version")
        reporter.checkEq "AZC1d-missing: x-ms-date" (some expectedHttpDate)
          (header? capture "x-ms-date")
        reporter.checkEq "AZC1d-missing: Authorization matches the independent signer"
          .exact capture.auth

/-- A DELETE of an absent blob whose 404 carries no provider document keeps the status-only
outcome: the caller sees the 404 status and no decoded document, and the request is the DELETE
for the named blob.
Why: an empty non-success body carries nothing to decode, so the status is the whole answer and
a parser diagnostic must not be invented. -/
private def checkDeleteBlobNotFoundEmpty (reporter : Reporter)
    (executable captureDir fixtures : String) : IO Unit :=
  let capturePath := captureDir ++ "/delete-not-found-empty.txt"
  withPeer reporter executable "error-404-empty" capturePath fixtures fun peer => do
    let blob := blobRef "photos" "cover.png"
    expectAuthResult peer (requestOf .delete (httpUrl peer.port "/photos/cover.png")
      #[("x-ms-version", apiVersion)])
    let result ← runStd (Blob.Azure.Client.deleteBlob
      (clientFor peer.port (.sharedKey credentials)) blob)
    finishPeer peer
    let captures ← readCaptures capturePath
    match result with
    | .error (.status status) =>
        reporter.checkEq "AZC1d-missing-empty: status-only failure" 404 status.code
    | .error (.service status response) =>
        reporter.fail "AZC1d-missing-empty: status-only failure"
          s!"the failure carried the provider code {reprStr response.code} at status {status.code}"
    | .error _ =>
        reporter.fail "AZC1d-missing-empty: status-only failure"
          "the operation returned a different typed failure"
    | .ok () =>
        reporter.fail "AZC1d-missing-empty: status-only failure" "the operation succeeded"
    reporter.checkEq "AZC1d-missing-empty: one request" 1 captures.size
    match captures[0]? with
    | none =>
        reporter.fail "AZC1d-missing-empty: request record" "the peer recorded no request"
    | some capture => do
        reporter.checkEq "AZC1d-missing-empty: method" "DELETE" capture.method
        reporter.checkEq "AZC1d-missing-empty: target" "/photos/cover.png" capture.target
        reporter.checkEq "AZC1d-missing-empty: x-ms-version" (some apiVersion)
          (header? capture "x-ms-version")
        reporter.checkEq "AZC1d-missing-empty: x-ms-date" (some expectedHttpDate)
          (header? capture "x-ms-date")
        reporter.checkEq "AZC1d-missing-empty: Authorization matches the independent signer"
          .exact capture.auth

/-! ## AZP — conditional writes -/

/-- The typed lost-race outcome a conditional write must report. -/
private inductive LostRace where
  | conflict
  | notFound

/-- A create-only `PUT Blob` through the Unit-returning entry point sends exactly
`If-None-Match: *`, covered by the Shared Key signature, and answers `.ok ()` from one request.
Why: a caller must be able to create if absent on Azure, and an unsigned condition would not be
the one the service checks. -/
private def checkCreateOnlyPut (reporter : Reporter) (executable captureDir fixtures : String) :
    IO Unit :=
  let capturePath := captureDir ++ "/azp1-create-only.txt"
  withPeer reporter executable "put" capturePath fixtures fun peer => do
    let body : ByteArray := "AZP1".toUTF8
    let blob := blobRef "photos" "cover.png"
    expectAuthResult peer (requestOf .put (httpUrl peer.port "/photos/cover.png")
      #[("x-ms-version", apiVersion), ("x-ms-blob-type", "BlockBlob"),
        ("If-None-Match", "*"), ("Content-Length", toString body.size)] body)
    let result ← runStd (Blob.Azure.Client.putBlob (clientFor peer.port (.sharedKey credentials))
      blob body { precondition := some .createOnly })
    finishPeer peer
    let captures ← readCaptures capturePath
    match result with
    | .error _ =>
        reporter.fail "AZP1: create-only put returns .ok ()" "the operation returned a failure"
    | .ok () => reporter.pass "AZP1: create-only put returns .ok ()"
    reporter.checkEq "AZP1: one request" 1 captures.size
    match captures[0]? with
    | none => reporter.fail "AZP1: request record" "the peer recorded no request"
    | some capture => do
        reporter.checkEq "AZP1: method" "PUT" capture.method
        reporter.checkEq "AZP1: target" "/photos/cover.png" capture.target
        reporter.checkEq "AZP1: exact If-None-Match" (some "*")
          (header? capture "if-none-match")
        reporter.check "AZP1: no If-Match field" (header? capture "if-match").isNone
        reporter.checkEq "AZP1: Authorization covers the conditional field" .exact capture.auth

/-- A matching `PUT Blob` sends `If-Match` with exactly the quoted ETag the caller held, covered
by the Shared Key signature, and returns response metadata from one request.
Why: replacing a known version must be conditioned on that exact token, not on a lookup of it. -/
private def checkMatchesPut (reporter : Reporter) (executable captureDir fixtures : String) :
    IO Unit :=
  let capturePath := captureDir ++ "/azp2-matches.txt"
  withPeer reporter executable "put" capturePath fixtures fun peer => do
    let body : ByteArray := "AZP2".toUTF8
    let etag := "\"azp2-held-etag\""
    let blob := blobRef "photos" "cover.png"
    expectAuthResult peer (requestOf .put (httpUrl peer.port "/photos/cover.png")
      #[("x-ms-version", apiVersion), ("x-ms-blob-type", "BlockBlob"),
        ("If-Match", etag), ("Content-Length", toString body.size)] body)
    let result ← runStd (Blob.Azure.Client.putBlobWithVersion
      (clientFor peer.port (.sharedKey credentials)) blob body
      { precondition := some (.matches (.etag etag)) })
    finishPeer peer
    let captures ← readCaptures capturePath
    match result with
    | .error _ =>
        reporter.fail "AZP2: matching put returns metadata" "the operation returned a failure"
    | .ok _ => reporter.pass "AZP2: matching put returns metadata"
    reporter.checkEq "AZP2: one request" 1 captures.size
    match captures[0]? with
    | none => reporter.fail "AZP2: request record" "the peer recorded no request"
    | some capture => do
        reporter.checkEq "AZP2: method" "PUT" capture.method
        reporter.checkEq "AZP2: target" "/photos/cover.png" capture.target
        reporter.checkEq "AZP2: exact If-Match" (some etag) (header? capture "if-match")
        reporter.check "AZP2: no If-None-Match field" (header? capture "if-none-match").isNone
        reporter.checkEq "AZP2: Authorization covers the conditional field" .exact capture.auth

/-- `GET Blob` exposes the response ETag again as the shared version token: the token is built
from the very `etag` field the caller receives, and that field is the peer's quoted value.
Why: a read must hand back the token a later `.matches` write compares, without a second
request. -/
private def checkGetVersion (reporter : Reporter) (executable captureDir fixtures : String) :
    IO Unit :=
  let capturePath := captureDir ++ "/azp3-get-version.txt"
  withPeer reporter executable "get" capturePath fixtures fun peer => do
    expectAuthResult peer (requestOf .get (httpUrl peer.port "/photos/cover.png")
      #[("x-ms-version", apiVersion)])
    let result ← runStd (Blob.Azure.Client.getBlob
      (clientFor peer.port (.sharedKey credentials)) (blobRef "photos" "cover.png"))
    finishPeer peer
    let captures ← readCaptures capturePath
    match result with
    | .error _ => reporter.fail "AZP3: get returns the version token" "the operation returned a failure"
    | .ok value => do
        reporter.checkEq "AZP3: status" 200 value.status.code
        match value.metadata.etag with
        | none =>
            reporter.fail "AZP3: version is the response ETag token"
              "the response metadata carried no ETag to bind"
        | some etag => do
            reporter.checkEq "AZP3: the ETag is the peer's quoted value" "\"get-etag-1\"" etag
            reporter.checkEq "AZP3: version is the response ETag token"
              (some (Blob.Condition.PreconditionToken.etag etag)) value.metadata.version
        let _ ← drain value.stream #[]
        runStd value.stream.close
    reporter.checkEq "AZP3: one request" 1 captures.size
    match captures[0]? with
    | none => reporter.fail "AZP3: request record" "the peer recorded no request"
    | some capture => do
        reporter.checkEq "AZP3: method" "GET" capture.method
        reporter.checkEq "AZP3: target" "/photos/cover.png" capture.target
        reporter.checkEq "AZP3: Authorization" .exact capture.auth

/-- `HEAD Blob` exposes the response ETag again as the shared version token, built from the
returned `etag` field itself.
Why: inspecting a blob must yield the same reusable token a read does. -/
private def checkHeadVersion (reporter : Reporter) (executable captureDir fixtures : String) :
    IO Unit :=
  let capturePath := captureDir ++ "/azp4-head-version.txt"
  withPeer reporter executable "head" capturePath fixtures fun peer => do
    expectAuthResult peer (requestOf .head (httpUrl peer.port "/photos/cover.png")
      #[("x-ms-version", apiVersion)])
    let result ← runStd (Blob.Azure.Client.headBlob
      (clientFor peer.port (.sharedKey credentials)) (blobRef "photos" "cover.png"))
    finishPeer peer
    let captures ← readCaptures capturePath
    match result with
    | .error _ => reporter.fail "AZP4: head returns the version token" "the operation returned a failure"
    | .ok metadata => do
        match metadata.etag with
        | none =>
            reporter.fail "AZP4: version is the response ETag token"
              "the response metadata carried no ETag to bind"
        | some etag => do
            reporter.checkEq "AZP4: the ETag is the peer's quoted value" "\"head-etag-1\"" etag
            reporter.checkEq "AZP4: version is the response ETag token"
              (some (Blob.Condition.PreconditionToken.etag etag)) metadata.version
    reporter.checkEq "AZP4: one request" 1 captures.size
    match captures[0]? with
    | none => reporter.fail "AZP4: request record" "the peer recorded no request"
    | some capture => do
        reporter.checkEq "AZP4: method" "HEAD" capture.method
        reporter.checkEq "AZP4: target" "/photos/cover.png" capture.target
        reporter.checkEq "AZP4: Authorization" .exact capture.auth

/-- A write returns its ETag as a shared version token, and that returned token drives the very
next conditional write: the second `PUT` carries the first response's ETag as `If-Match`, each
peer serves exactly one request, and no `HEAD` sits between the writes.
Why: chaining revisions must not need a second lookup of what the write already returned. -/
private def checkPutVersionChains (reporter : Reporter) (executable captureDir fixtures : String) :
    IO Unit :=
  let firstPath := captureDir ++ "/azp5-first.txt"
  withPeer reporter executable "put-etag" firstPath fixtures fun firstPeer => do
    let body : ByteArray := "AZP5a".toUTF8
    let blob := blobRef "photos" "cover.png"
    expectAuthResult firstPeer (requestOf .put (httpUrl firstPeer.port "/photos/cover.png")
      #[("x-ms-version", apiVersion), ("x-ms-blob-type", "BlockBlob"),
        ("Content-Length", toString body.size)] body)
    let first ← runStd (Blob.Azure.Client.putBlobWithVersion
      (clientFor firstPeer.port (.sharedKey credentials)) blob body)
    finishPeer firstPeer
    let firstCaptures ← readCaptures firstPath
    reporter.checkEq "AZP5: the first write is one PUT" 1 firstCaptures.size
    match firstCaptures[0]? with
    | none => reporter.fail "AZP5: first request record" "the peer recorded no request"
    | some capture => reporter.checkEq "AZP5: first method" "PUT" capture.method
    match first with
    | .error _ =>
        reporter.fail "AZP5: put returns its version token" "the first write returned a failure"
    | .ok metadata =>
        match metadata.etag with
        | none =>
            reporter.fail "AZP5: put returns its version token"
              "the first write's metadata carried no ETag to bind"
        | some etag => do
            reporter.checkEq "AZP5: the first ETag is the peer's quoted value"
              "\"put-etag-1\"" etag
            reporter.checkEq "AZP5: version is the first ETag token"
              (some (Blob.Condition.PreconditionToken.etag etag)) metadata.version
            match metadata.version with
            | none =>
                reporter.fail "AZP5: the returned version token drives the next write"
                  "the first write returned no version token to chain"
            | some token =>
                match token with
                | .generation _ =>
                    reporter.fail "AZP5: the returned version token drives the next write"
                      "the first write returned a generation token Azure cannot compare"
                | .etag held => do
                    let secondBody : ByteArray := "AZP5b".toUTF8
                    let secondPath := captureDir ++ "/azp5-second.txt"
                    withPeer reporter executable "put" secondPath fixtures fun secondPeer => do
                      expectAuthResult secondPeer
                        (requestOf .put (httpUrl secondPeer.port "/photos/cover.png")
                          #[("x-ms-version", apiVersion), ("x-ms-blob-type", "BlockBlob"),
                            ("If-Match", held),
                            ("Content-Length", toString secondBody.size)] secondBody)
                      let second ← runStd (Blob.Azure.Client.putBlobWithVersion
                        (clientFor secondPeer.port (.sharedKey credentials)) blob secondBody
                        { precondition := some (.matches token) })
                      finishPeer secondPeer
                      let secondCaptures ← readCaptures secondPath
                      match second with
                      | .error _ =>
                          reporter.fail "AZP5: the chained write succeeds"
                            "the second write returned a failure"
                      | .ok _ => reporter.pass "AZP5: the chained write succeeds"
                      reporter.checkEq "AZP5: the second write is one PUT" 1 secondCaptures.size
                      match secondCaptures[0]? with
                      | none =>
                          reporter.fail "AZP5: second request record"
                            "the peer recorded no request"
                      | some capture => do
                          reporter.checkEq "AZP5: second method" "PUT" capture.method
                          reporter.checkEq "AZP5: second target" "/photos/cover.png"
                            capture.target
                          reporter.checkEq "AZP5: If-Match is the returned token"
                            (some held) (header? capture "if-match")
                          reporter.checkEq "AZP5: second Authorization" .exact capture.auth

/-- A conditional write that loses its race answers with the typed outcome for the peer's
status, preserving that status, and the peer serves exactly one request.
Why: a lost race is returned to the caller, not retried and not flattened into a generic
status. -/
private def checkConditionalPutLostRace (reporter : Reporter) (executable captureDir fixtures
    label mode : String) (code : Nat) (kind : LostRace) : IO Unit :=
  let capturePath := captureDir ++ "/" ++ label ++ ".txt"
  withPeer reporter executable mode capturePath fixtures fun peer => do
    let body : ByteArray := "AZPRACE".toUTF8
    let held := "\"race-etag\""
    expectAuthResult peer (requestOf .put (httpUrl peer.port "/photos/cover.png")
      #[("x-ms-version", apiVersion), ("x-ms-blob-type", "BlockBlob"),
        ("If-Match", held), ("Content-Length", toString body.size)] body)
    let result ← runStd (Blob.Azure.Client.putBlob
      (clientFor peer.port (.sharedKey credentials)) (blobRef "photos" "cover.png") body
      { precondition := some (.matches (.etag held)) })
    finishPeer peer
    let captures ← readCaptures capturePath
    match kind with
    | .conflict =>
        match result with
        | .error (.conflict status) =>
            reporter.checkEq s!"{label}: conflict status" code status.code
        | .error _ =>
            reporter.fail s!"{label}: typed conflict"
              "the operation returned a different typed failure"
        | .ok () => reporter.fail s!"{label}: typed conflict" "the operation succeeded"
    | .notFound =>
        match result with
        | .error (.notFound status) =>
            reporter.checkEq s!"{label}: not-found status" code status.code
        | .error _ =>
            reporter.fail s!"{label}: typed not-found"
              "the operation returned a different typed failure"
        | .ok () => reporter.fail s!"{label}: typed not-found" "the operation succeeded"
    reporter.checkEq s!"{label}: one request" 1 captures.size
    match captures[0]? with
    | none => reporter.fail s!"{label}: request record" "the peer recorded no request"
    | some capture => do
        reporter.checkEq s!"{label}: method" "PUT" capture.method
        reporter.checkEq s!"{label}: target" "/photos/cover.png" capture.target
        reporter.checkEq s!"{label}: exact If-Match" (some held) (header? capture "if-match")
        reporter.checkEq s!"{label}: Authorization covers the conditional field" .exact capture.auth

/-- A `.matches` write carrying a generation token, which Azure cannot compare, is refused with
the shared token-kind refusal, and the peer serves nothing: the direct-transport probe proves
the same listener records and answers a request before the call, and the count is zero after
it.
Why: an unhonourable precondition is refused before an exchange, never silently dropped. -/
private def checkIncompatibleTokenRefused (reporter : Reporter)
    (executable captureDir fixtures : String) : IO Unit :=
  let capturePath := captureDir ++ "/azp9-refusal.txt"
  withPeer reporter executable "unsupported" capturePath fixtures fun peer => do
    runProbe reporter peer "AZP9"
    let body : ByteArray := "AZP9".toUTF8
    let result ← runStd (Blob.Azure.Client.putBlob
      (clientFor peer.port (.sharedKey credentials)) (blobRef "photos" "cover.png") body
      { precondition := some (.matches (.generation 7)) })
    match result with
    | .error (.precondition refusal) =>
        reporter.checkEq "AZP9: the shared token-kind refusal"
          (.tokenKind .etag .generation) refusal
    | .error _ =>
        reporter.fail "AZP9: the shared token-kind refusal"
          "the operation returned a different typed failure"
    | .ok () => reporter.fail "AZP9: the shared token-kind refusal" "the operation succeeded"
    expectNoRequest reporter "AZP9: an incompatible token" peer
    finishPeer peer
    let captures ← readCaptures capturePath
    reporter.checkEq "AZP9: only the direct-transport probe was recorded" 1 captures.size

/-! ## C2 — block upload -/

/-- The exact public request body for the block-list commit: a compact `BlockList` with the two
staged identifiers. It supplies the expected `Content-Length` and Authorization; the assertion
on the captured response body parses the tree rather than searching this text. -/
private def expectedBlockListBody : ByteArray :=
  "<BlockList><Latest>YmxvY2stMDAx</Latest><Latest>YmxvY2stMDAy</Latest></BlockList>".toUTF8

private def checkUploadBlocks (reporter : Reporter) (executable captureDir fixtures : String) :
    IO Unit :=
  withPeer reporter executable "blocks" (captureDir ++ "/blocks.txt") fixtures fun peer => do
    let blob := blobRef "archive" "report.bin"
    let blocks : Array Blob.Azure.Client.Block := #[
      { id := "YmxvY2stMDAx", data := "alpha".toUTF8 },
      { id := "YmxvY2stMDAy", data := "beta".toUTF8 }]
    let stageOneUrl := (httpUrl peer.port "/archive/report.bin").withQuery "comp" "block"
      |>.withQuery "blockid" "YmxvY2stMDAx"
    let stageTwoUrl := (httpUrl peer.port "/archive/report.bin").withQuery "comp" "block"
      |>.withQuery "blockid" "YmxvY2stMDAy"
    expectAuthResult peer (requestOf .put stageOneUrl
      #[("x-ms-version", apiVersion), ("Content-Length", "5")] "alpha".toUTF8)
    expectAuthResult peer (requestOf .put stageTwoUrl
      #[("x-ms-version", apiVersion), ("Content-Length", "4")] "beta".toUTF8)
    expectAuthResult peer (requestOf .put
      ((httpUrl peer.port "/archive/report.bin").withQuery "comp" "blocklist")
      #[("x-ms-version", apiVersion), ("Content-Type", "application/xml"),
        ("Content-Length", toString expectedBlockListBody.size)]
      expectedBlockListBody)
    let result ← runStd (Blob.Azure.Client.uploadBlocks
      (clientFor peer.port (.sharedKey credentials)) blob blocks)
    finishPeer peer
    let captures ← readCaptures (captureDir ++ "/blocks.txt")
    match result with
    | .error _ => reporter.fail "AZC2: uploadBlocks returns .ok ()" "the operation returned a failure"
    | .ok () => reporter.pass "AZC2: uploadBlocks returns .ok ()"
    reporter.checkEq "AZC2: three ordered requests" 3 captures.size
    match captures[0]?, captures[1]?, captures[2]? with
    | some stageOne, some stageTwo, some commit => do
        reporter.checkEq "AZC2: first stage method" "PUT" stageOne.method
        reporter.checkEq "AZC2: first stage x-ms-version" (some apiVersion)
          (header? stageOne "x-ms-version")
        reporter.checkEq "AZC2: first stage x-ms-date" (some expectedHttpDate)
          (header? stageOne "x-ms-date")
        reporter.checkEq "AZC2: first stage path" "/archive/report.bin"
          (targetPath stageOne.target)
        reporter.checkEq "AZC2: first stage comp" (some "block")
          (queryValue? stageOne.target "comp")
        reporter.checkEq "AZC2: first stage blockid" (some "YmxvY2stMDAx")
          (queryValue? stageOne.target "blockid")
        reporter.checkEq "AZC2: first stage declared length" (some "5")
          (header? stageOne "content-length")
        reporter.checkEq "AZC2: first stage received body length" 5 stageOne.length
        reporter.checkEq "AZC2: first stage body" "616c706861" stageOne.bodyHex
        reporter.checkEq "AZC2: first stage Authorization" .exact stageOne.auth
        reporter.checkEq "AZC2: second stage method" "PUT" stageTwo.method
        reporter.checkEq "AZC2: second stage x-ms-version" (some apiVersion)
          (header? stageTwo "x-ms-version")
        reporter.checkEq "AZC2: second stage x-ms-date" (some expectedHttpDate)
          (header? stageTwo "x-ms-date")
        reporter.checkEq "AZC2: second stage path" "/archive/report.bin"
          (targetPath stageTwo.target)
        reporter.checkEq "AZC2: second stage comp" (some "block")
          (queryValue? stageTwo.target "comp")
        reporter.checkEq "AZC2: second stage blockid" (some "YmxvY2stMDAy")
          (queryValue? stageTwo.target "blockid")
        reporter.checkEq "AZC2: second stage declared length" (some "4")
          (header? stageTwo "content-length")
        reporter.checkEq "AZC2: second stage received body length" 4 stageTwo.length
        reporter.checkEq "AZC2: second stage body" "62657461" stageTwo.bodyHex
        reporter.checkEq "AZC2: second stage Authorization" .exact stageTwo.auth
        reporter.checkEq "AZC2: commit method" "PUT" commit.method
        reporter.checkEq "AZC2: commit x-ms-version" (some apiVersion)
          (header? commit "x-ms-version")
        reporter.checkEq "AZC2: commit x-ms-date" (some expectedHttpDate)
          (header? commit "x-ms-date")
        reporter.checkEq "AZC2: commit path" "/archive/report.bin"
          (targetPath commit.target)
        reporter.checkEq "AZC2: commit comp" (some "blocklist")
          (queryValue? commit.target "comp")
        reporter.checkEq "AZC2: commit content type" (some "application/xml")
          (header? commit "content-type")
        reporter.checkEq "AZC2: commit declared length equals the received body"
          (some (toString commit.length)) (header? commit "content-length")
        reporter.check "AZC2: commit Content-Length equals the expected BlockList length"
          (header? commit "content-length" == some (toString expectedBlockListBody.size))
        reporter.checkEq "AZC2: commit Authorization matches the independent signer"
          .exact commit.auth
        match bytesOfHex? commit.bodyHex with
        | none =>
            reporter.fail "AZC2: committed BlockList parses" "the captured commit body was not hexadecimal"
        | some bytes =>
            reporter.check "AZC2: commit body equals the expected BlockList document"
              (bytes == expectedBlockListBody)
            match parsedLatestIds bytes with
            | .error detail =>
                reporter.fail "AZC2: committed BlockList parses" detail
            | .ok ids => do
                reporter.checkEq "AZC2: committed block IDs in upload order"
                  #["YmxvY2stMDAx", "YmxvY2stMDAy"] ids
                reporter.checkEq "AZC2: first staged path is the commit path"
                  (targetPath commit.target) (targetPath stageOne.target)
                reporter.checkEq "AZC2: second staged path is the commit path"
                  (targetPath commit.target) (targetPath stageTwo.target)
                reporter.checkEq "AZC2: first staged blockid is the first committed ID"
                  (queryValue? stageOne.target "blockid") ids[0]?
                reporter.checkEq "AZC2: second staged blockid is the second committed ID"
                  (queryValue? stageTwo.target "blockid") ids[1]?
    | _, _, _ =>
        reporter.fail "AZC2: three ordered request records" "the peer did not record three requests"

/-! ## C3 — container operations -/

private def checkCreateContainer (reporter : Reporter) (executable captureDir fixtures : String) :
    IO Unit :=
  withPeer reporter executable "create" (captureDir ++ "/create.txt") fixtures fun peer => do
    expectAuthResult peer (requestOf .put
      ((httpUrl peer.port "/assets").withQuery "restype" "container")
      #[("x-ms-version", apiVersion)])
    let result ← runStd (Blob.Azure.Client.createContainer
      (clientFor peer.port (.sharedKey credentials)) "assets")
    finishPeer peer
    let captures ← readCaptures (captureDir ++ "/create.txt")
    match result with
    | .error _ => reporter.fail "AZC3a: Create Container returns .ok ()" "the operation returned a failure"
    | .ok () => reporter.pass "AZC3a: Create Container returns .ok ()"
    reporter.checkEq "AZC3a: one request" 1 captures.size
    match captures[0]? with
    | none => reporter.fail "AZC3a: request record" "the peer recorded no request"
    | some capture => do
        reporter.checkEq "AZC3a: method" "PUT" capture.method
        reporter.checkEq "AZC3a: target" "/assets?restype=container" capture.target
        reporter.checkEq "AZC3a: x-ms-version" (some apiVersion)
          (header? capture "x-ms-version")
        reporter.checkEq "AZC3a: x-ms-date" (some expectedHttpDate)
          (header? capture "x-ms-date")
        reporter.checkEq "AZC3a: renderer zero-body framing" (some "0")
          (header? capture "content-length")
        reporter.checkEq "AZC3a: received zero body length" 0 capture.length
        reporter.checkEq "AZC3a: Authorization matches the independent signer"
          .exact capture.auth

private def checkListContainers (reporter : Reporter) (executable captureDir fixtures : String) :
    IO Unit :=
  withPeer reporter executable "list" (captureDir ++ "/list.txt") fixtures fun peer => do
    let firstUrl := (httpUrl peer.port "/").withQuery "comp" "list"
      |>.withQuery "prefix" "photos-"
    expectAuthResult peer (requestOf .get firstUrl #[("x-ms-version", apiVersion)])
    match ← runStd (Blob.Azure.Client.listContainers
        (clientFor peer.port (.sharedKey credentials)) { namePrefix := some "photos-" }) with
    | .error _ => do
        reporter.fail "AZC3b: first page parses" "the first call returned a failure"
        finishPeer peer
        let captures ← readCaptures (captureDir ++ "/list.txt")
        reporter.checkEq "AZC3b: one request" 1 captures.size
    | .ok firstPage => do
        reporter.checkEq "AZC3b: first page contains photos-a"
          #[{ name := "photos-a" }] firstPage.containers
        reporter.checkEq "AZC3b: first page returns cursor-A"
          (some "cursor-A") firstPage.nextMarker
        match firstPage.nextMarker with
        | none => do
            reporter.fail "AZC3b: first page returns a continuation marker" "the first page carried no marker"
            finishPeer peer
        | some marker => do
            let secondUrl := (httpUrl peer.port "/").withQuery "comp" "list"
              |>.withQuery "prefix" "photos-"
              |>.withQuery "marker" marker
            expectAuthResult peer (requestOf .get secondUrl #[("x-ms-version", apiVersion)])
            let secondResult ← runStd (Blob.Azure.Client.listContainers
                (clientFor peer.port (.sharedKey credentials))
                { namePrefix := some "photos-", marker := some marker })
            match secondResult with
            | .error _ => reporter.fail "AZC3b: second page parses" "the second call returned a failure"
            | .ok secondPage => do
                reporter.checkEq "AZC3b: second page contains photos-b"
                  #[{ name := "photos-b" }] secondPage.containers
                reporter.checkEq "AZC3b: second page has no continuation marker"
                  none secondPage.nextMarker
            finishPeer peer
            let captures ← readCaptures (captureDir ++ "/list.txt")
            reporter.checkEq "AZC3b: two requests" 2 captures.size
            match captures[0]?, captures[1]? with
            | some first, some second => do
                reporter.checkEq "AZC3b: first request method" "GET" first.method
                reporter.checkEq "AZC3b: first request x-ms-version" (some apiVersion)
                  (header? first "x-ms-version")
                reporter.checkEq "AZC3b: first request x-ms-date" (some expectedHttpDate)
                  (header? first "x-ms-date")
                reporter.checkEq "AZC3b: first request target"
                  "/?comp=list&prefix=photos-" first.target
                reporter.checkEq "AZC3b: first request has no marker" none
                  (queryValue? first.target "marker")
                reporter.checkEq "AZC3b: first request Authorization"
                  .exact first.auth
                reporter.checkEq "AZC3b: second request method" "GET" second.method
                reporter.checkEq "AZC3b: second request x-ms-version" (some apiVersion)
                  (header? second "x-ms-version")
                reporter.checkEq "AZC3b: second request x-ms-date" (some expectedHttpDate)
                  (header? second "x-ms-date")
                reporter.checkEq "AZC3b: second request target"
                  "/?comp=list&prefix=photos-&marker=cursor-A" second.target
                reporter.checkEq "AZC3b: second request prefix" (some "photos-")
                  (queryValue? second.target "prefix")
                reporter.checkEq "AZC3b: second request marker is the first page marker"
                  firstPage.nextMarker (queryValue? second.target "marker")
                reporter.checkEq "AZC3b: second request Authorization"
                  .exact second.auth
            | _, _ => reporter.fail "AZC3b: two request records" "the peer did not record two requests"

private def checkDeleteContainer (reporter : Reporter) (executable captureDir fixtures : String) :
    IO Unit :=
  withPeer reporter executable "delete-container"
      (captureDir ++ "/delete-container.txt") fixtures fun peer => do
    expectAuthResult peer (requestOf .delete
      ((httpUrl peer.port "/assets").withQuery "restype" "container")
      #[("x-ms-version", apiVersion)])
    let result ← runStd (Blob.Azure.Client.deleteContainer
      (clientFor peer.port (.sharedKey credentials)) "assets")
    finishPeer peer
    let captures ← readCaptures (captureDir ++ "/delete-container.txt")
    match result with
    | .error _ => reporter.fail "AZC3c: Delete Container returns .ok ()" "the operation returned a failure"
    | .ok () => reporter.pass "AZC3c: Delete Container returns .ok ()"
    reporter.checkEq "AZC3c: one request" 1 captures.size
    match captures[0]? with
    | none => reporter.fail "AZC3c: request record" "the peer recorded no request"
    | some capture => do
        reporter.checkEq "AZC3c: method" "DELETE" capture.method
        reporter.checkEq "AZC3c: target" "/assets?restype=container" capture.target
        reporter.checkEq "AZC3c: x-ms-version" (some apiVersion)
          (header? capture "x-ms-version")
        reporter.checkEq "AZC3c: x-ms-date" (some expectedHttpDate)
          (header? capture "x-ms-date")
        reporter.checkEq "AZC3c: Authorization matches the independent signer"
          .exact capture.auth

/-! ## C4 — typed failures and fail-closed operations -/

private def checkServiceError (reporter : Reporter) (executable captureDir fixtures : String) :
    IO Unit :=
  withPeer reporter executable "error-404" (captureDir ++ "/error-404.txt") fixtures fun peer => do
    expectAuthResult peer (requestOf .get (httpUrl peer.port "/photos/cover.png")
      #[("x-ms-version", apiVersion)])
    let result ← runStd (Blob.Azure.Client.getBlob
      (clientFor peer.port (.sharedKey credentials)) (blobRef "photos" "cover.png"))
    finishPeer peer
    let captures ← readCaptures (captureDir ++ "/error-404.txt")
    match result with
    | .error (.service status response) => do
        reporter.checkEq "AZC4a: status" 404 status.code
        reporter.checkEq "AZC4a: code" "BlobNotFound" response.code
        reporter.checkEq "AZC4a: message" "Blob fixture says missing." response.message
    | .error _ => reporter.fail "AZC4a: typed service failure" "the failure was not a decoded service response"
    | .ok value => do
        reporter.fail "AZC4a: typed service failure" "the operation succeeded"
        runStd value.stream.close
    reporter.checkEq "AZC4a: one request" 1 captures.size
    match captures[0]? with
    | none => reporter.fail "AZC4a: request record" "the peer recorded no request"
    | some capture => do
        reporter.checkEq "AZC4a: method" "GET" capture.method
        reporter.checkEq "AZC4a: target" "/photos/cover.png" capture.target
        reporter.checkEq "AZC4a: x-ms-version" (some apiVersion)
          (header? capture "x-ms-version")
        reporter.checkEq "AZC4a: x-ms-date" (some expectedHttpDate)
          (header? capture "x-ms-date")
        reporter.checkEq "AZC4a: Authorization matches the independent signer"
          .exact capture.auth

private def checkTransportFailure (reporter : Reporter) (executable captureDir fixtures : String) :
    IO Unit :=
  withPeer reporter executable "close" (captureDir ++ "/close.txt") fixtures fun peer => do
    expectAuthResult peer (requestOf .head (httpUrl peer.port "/photos/cover.png")
      #[("x-ms-version", apiVersion)])
    let result ← runStd (Blob.Azure.Client.headBlob
      (clientFor peer.port (.sharedKey credentials)) (blobRef "photos" "cover.png"))
    finishPeer peer
    let captures ← readCaptures (captureDir ++ "/close.txt")
    match result with
    | .error (.transport _) => reporter.pass "AZC4b: Head Blob returns a transport failure"
    | .error _ => reporter.fail "AZC4b: Head Blob returns a transport failure" "the failure was not a transport failure"
    | .ok _ => reporter.fail "AZC4b: Head Blob returns a transport failure" "the operation succeeded"
    reporter.checkEq "AZC4b: one request" 1 captures.size
    match captures[0]? with
    | none => reporter.fail "AZC4b: request record" "the peer recorded no request"
    | some capture => do
        reporter.checkEq "AZC4b: method" "HEAD" capture.method
        reporter.checkEq "AZC4b: target" "/photos/cover.png" capture.target
        reporter.checkEq "AZC4b: x-ms-version" (some apiVersion)
          (header? capture "x-ms-version")
        reporter.checkEq "AZC4b: x-ms-date" (some expectedHttpDate)
          (header? capture "x-ms-date")
        reporter.checkEq "AZC4b: Authorization matches the independent signer"
          .exact capture.auth

private def serviceSasUrlWith (port : Nat) (fields : Array (String × String)) : Http.Url :=
  { scheme := "http", host := "127.0.0.1", port := some port, path := "/photos/cover.png"
    query := .params fields }

/-- The complete caller URL text for a blob-scoped service-SAS request. The `sig` value is the
percent-encoded synthetic signature the operation must carry. -/
private def serviceSasCallerUrlText (port : Nat) (path encodedSignature : String) : String :=
  "http://127.0.0.1:" ++ toString port ++ path ++
    "?sv=2012-02-12&sr=b&sp=r&se=2030-01-02T00%3A00%3A00Z&sig=" ++ encodedSignature

/-- Parse the caller's service-SAS URL text into the exact `Http.Url` the operation receives. -/
private def parseCallerUrl (text : String) : IO Http.Url :=
  match Http.Url.parse? text with
  | some url => pure url
  | none => throw (IO.userError "the service-SAS caller URL did not parse")

private def checkUnsupportedAuth (reporter : Reporter) (executable captureDir fixtures : String) :
    IO Unit :=
  withPeer reporter executable "unsupported" (captureDir ++ "/unsupported.txt") fixtures
      fun peer => do
    runProbe reporter peer "AZC4c"
    let blob := blobRef "photos" "cover.png"
    let validSas := serviceSasUrlWith peer.port #[
      ("sv", "2012-02-12"), ("sr", "b"), ("sp", "r"),
      ("se", "2030-01-02T00:00:00Z"), ("sig", "synthetic-signature")]
    let unsupportedVersion := serviceSasUrlWith peer.port #[
      ("sv", "2013-08-15"), ("sr", "b"), ("sp", "r"),
      ("se", "2030-01-02T00:00:00Z"), ("sig", "synthetic-signature")]
    let unsupportedResource := serviceSasUrlWith peer.port #[
      ("sv", "2012-02-12"), ("sr", "c"), ("sp", "r"),
      ("se", "2030-01-02T00:00:00Z"), ("sig", "synthetic-signature")]
    expectUnsupported reporter "AZC4c: Shared Key Lite"
      (.sharedKeyLite)
      (← runStd (Blob.Azure.Client.headBlob
        (clientFor peer.port (.sharedKeyLite credentials)) blob))
    expectNoRequest reporter "AZC4c: Shared Key Lite" peer
    expectUnsupported reporter "AZC4c: account SAS"
      (.accountSas)
      (← runStd (Blob.Azure.Client.headBlob
        (clientFor peer.port (.accountSas validSas)) blob))
    expectNoRequest reporter "AZC4c: account SAS" peer
    expectUnsupported reporter "AZC4c: user-delegation SAS"
      (.userDelegationSas)
      (← runStd (Blob.Azure.Client.headBlob
        (clientFor peer.port (.userDelegationSas validSas)) blob))
    expectNoRequest reporter "AZC4c: user-delegation SAS" peer
    expectUnsupported reporter "AZC4c: bearer"
      (.bearer)
      (← runStd (Blob.Azure.Client.headBlob
        (clientFor peer.port (.bearer "contract-bearer-sentinel")) blob))
    expectNoRequest reporter "AZC4c: bearer" peer
    expectUnsupported reporter "AZC4c: service SAS on a container operation"
      (.containerServiceSas)
      (← runStd (Blob.Azure.Client.createContainer
        (clientFor peer.port (.serviceSas validSas)) "assets"))
    expectNoRequest reporter "AZC4c: service SAS on a container operation" peer
    expectUnsupported reporter "AZC4c: service SAS on List Containers"
      (.containerServiceSas)
      (← runStd (Blob.Azure.Client.listContainers
        (clientFor peer.port (.serviceSas validSas))))
    expectNoRequest reporter "AZC4c: service SAS on List Containers" peer
    expectUnsupported reporter "AZC4c: unsupported service-SAS version"
      (.serviceSasVersion)
      (← runStd (Blob.Azure.Client.headBlob
        (clientFor peer.port (.serviceSas unsupportedVersion)) blob))
    expectNoRequest reporter "AZC4c: unsupported service-SAS version" peer
    expectUnsupported reporter "AZC4c: unsupported service-SAS resource"
      (.serviceSasResource)
      (← runStd (Blob.Azure.Client.headBlob
        (clientFor peer.port (.serviceSas unsupportedResource)) blob))
    expectNoRequest reporter "AZC4c: unsupported service-SAS resource" peer
    let endpoint : Blob.Azure.Client.Endpoint :=
      { scheme := "https", host := "contractaccount.blob.core.windows.net" }
    let builderOptions : Blob.Azure.Client.ServiceSasOptions :=
      { signedPermissions := "r"
        signedExpiry := "2030-01-02T00:00:00Z"
        signedVersion := "2013-08-15" }
    match Blob.Azure.Client.blobServiceSasUrl endpoint blob credentials builderOptions with
    | .error (.unsupported .serviceSasVersion) =>
        reporter.pass "AZC4c: service-SAS builder refuses an unsupported version"
    | .error _ => reporter.fail "AZC4c: service-SAS builder refuses an unsupported version" "the builder returned a different failure"
    | .ok _ => reporter.fail "AZC4c: service-SAS builder refuses an unsupported version" "the builder returned a URL"
    finishPeer peer
    let captures ← readCaptures (captureDir ++ "/unsupported.txt")
    reporter.checkEq "AZC4c: only the direct-transport probe was recorded" 1 captures.size

private def checkListBuckets (reporter : Reporter) (executable captureDir fixtures : String) :
    IO Unit :=
  withPeer reporter executable "listbuckets" (captureDir ++ "/listbuckets.txt") fixtures
      fun peer => do
    runProbe reporter peer "AZC4d"
    let result ← runStd (Blob.Azure.Client.listBuckets
      (clientFor peer.port (.sharedKey credentials)))
    expectUnsupported reporter "AZC4d: ListBuckets" (.bucketListing) result
    expectNoRequest reporter "AZC4d: ListBuckets" peer
    finishPeer peer
    let captures ← readCaptures (captureDir ++ "/listbuckets.txt")
    reporter.checkEq "AZC4d: only the direct-transport probe was recorded" 1 captures.size

/-! ## C5 — service-SAS URL, canonical signature, and redaction -/

private def checkSasRoundTrip (reporter : Reporter) : IO Unit := do
  let endpoint : Blob.Azure.Client.Endpoint :=
    { scheme := "https", host := "contractaccount.blob.core.windows.net" }
  let blob := blobRef "archive" "2026/report.csv"
  let options : Blob.Azure.Client.ServiceSasOptions :=
    { signedPermissions := "r"
      signedStart := "2030-01-01T00:00:00Z"
      signedExpiry := "2030-01-02T00:00:00Z"
      signedIdentifier := "policy-7"
      signedVersion := "2012-02-12" }
  match Blob.Azure.Client.blobServiceSasUrl endpoint blob credentials options with
  | .error _ => reporter.fail "AZC5a: blobServiceSasUrl returns a value" "the call returned a failure"
  | .ok sas => do
      reporter.pass "AZC5a: blobServiceSasUrl returns a value"
      let rendered := Blob.Azure.Client.SasUrl.render sas
      match Http.Url.parse? rendered with
      | none => reporter.fail "AZC5a: the rendered SAS parses" "the rendered value did not parse"
      | some url => do
          reporter.checkEq "AZC5a: scheme" "https" url.scheme
          reporter.checkEq "AZC5a: authority" "contractaccount.blob.core.windows.net"
            url.host
          reporter.checkEq "AZC5a: encoded path unchanged" "/archive/2026/report.csv"
            url.path
          reporter.checkEq "AZC5a: sv round-trips" (some "2012-02-12")
            (queryField? url "sv")
          reporter.checkEq "AZC5a: sr round-trips" (some "b") (queryField? url "sr")
          reporter.checkEq "AZC5a: sp round-trips" (some "r") (queryField? url "sp")
          reporter.checkEq "AZC5a: st round-trips" (some "2030-01-01T00:00:00Z")
            ((queryField? url "st").bind percentDecode?)
          reporter.checkEq "AZC5a: se round-trips" (some "2030-01-02T00:00:00Z")
            ((queryField? url "se").bind percentDecode?)
          reporter.checkEq "AZC5a: si round-trips" (some "policy-7")
            ((queryField? url "si").bind percentDecode?)
          let canonical := "/" ++ accountName ++ "/" ++ blob.container ++ "/" ++ blob.blob
          reporter.checkEq "AZC5a: canonical resource binds account, container, and blob"
            "/contractaccount/archive/2026/report.csv" canonical
          match Blob.Azure.Auth.serviceSasSignature
              { credentials
                signedPermissions := options.signedPermissions
                signedStart := options.signedStart
                signedExpiry := options.signedExpiry
                canonicalizedResource := canonical
                signedIdentifier := options.signedIdentifier
                signedVersion := options.signedVersion } with
          | .error _ => reporter.fail "AZC5a: the canonical signature recomputes" "the signer returned a failure"
          | .ok signature => do
              let expectedSignature := Blob.Azure.Auth.Signature.toBase64 signature
              let encodedSignature := Http.percentEncode expectedSignature
              let decodedSig? := (queryField? url "sig").bind percentDecode?
              reporter.check "AZC5a: parsed sig equals the recomputed signature"
                (decodedSig? == some expectedSignature)
              let serviceSasAuth : Blob.Azure.Client.Auth := .serviceSas url
              match decodedSig? with
              | some decodedSig => do
                  reporter.check "AZC5a: the same detector finds the URL-derived raw signature in the recomputed signer output"
                    (appears expectedSignature decodedSig)
                  reporter.check "AZC5a: render carries the percent-encoded signature"
                    (appears rendered encodedSignature)
                  reporter.check "AZC5a: SasUrl Repr omits the signature"
                    (!appears (reprStr sas) decodedSig)
                  reporter.check "AZC5a: SasUrl Repr omits the encoded signature"
                    (!appears (reprStr sas) encodedSignature)
                  reporter.check "AZC5a: Auth.serviceSas Repr omits the signature"
                    (!appears (reprStr serviceSasAuth) decodedSig)
                  reporter.check "AZC5a: Auth.serviceSas Repr omits the encoded signature"
                    (!appears (reprStr serviceSasAuth) encodedSignature)
              | none =>
                  reporter.fail "AZC5a: the same detector finds the URL-derived raw signature in the recomputed signer output"
                    "the parsed URL carries no decodable sig value"

private def checkBufferedSasRedaction (reporter : Reporter) (executable captureDir fixtures : String) :
    IO Unit :=
  withPeer reporter executable "sas-error" (captureDir ++ "/sas-error.txt") fixtures
      fun peer => do
    sendControl peer ("SIGRAW1 " ++ sasRawOne)
    sendControl peer ("SIGENC1 " ++ sasEncodedOne)
    sendControl peer ("SIGMIX1 " ++ sasMixedOne)
    sendControl peer ("SIGENT1 " ++ sasEntityOne)
    sendControl peer ("SIGMIXENT1 " ++ sasMixedEntityOne)
    sendControl peer ("SIGDOUBLE1 " ++ sasDoubleOne)
    let callerUrlText := serviceSasCallerUrlText peer.port "/photos/cover.png" sasEncodedOne
    let url ← parseCallerUrl callerUrlText
    reporter.check "AZC5c: the caller URL contains the rendered parsed URL"
      (appears callerUrlText url.render)
    let template ← IO.FS.readFile (fixtures ++ "/authorization-error.xml")
    let unsanitized := substitute template #[
      ("@RAW1@", sasRawOne), ("@ENC1@", sasEncodedOne), ("@ENT1@", sasEntityOne),
      ("@MIX1@", sasMixedOne), ("@MIXENT1@", sasMixedEntityOne), ("@DOUBLE1@", sasDoubleOne)]
    for (label, marker) in #[
        ("raw", sasRawOne), ("canonical", sasEncodedOne), ("entity-raw", sasEntityOne),
        ("mixed", sasMixedOne), ("entity-percent", sasMixedEntityOne),
        ("double", sasDoubleOne)] do
      reporter.check s!"AZC5c: detector finds the {label} spelling"
        (appears unsanitized marker)
    reporter.check "AZC5c: the mixed spelling percent-decodes to the raw signature"
      (percentDecode? sasMixedOne == some sasRawOne)
    reporter.check "AZC5c: the double encoding percent-decodes once to the mixed spelling"
      (percentDecode? sasDoubleOne == some sasMixedOne)
    reporter.check "AZC5c: the double encoding percent-decodes twice to the raw signature"
      ((percentDecode? sasDoubleOne).bind percentDecode? == some sasRawOne)
    let parsedCode := parsedChildText? unsanitized.toUTF8 "Code"
    reporter.check "AZC5c: parsed Code is exactly the entity-raw decode"
      (parsedCode == some ("AuthorizationFailure-" ++ sasRawOne))
    reporter.check "AZC5c: parsed before segment is exactly the raw spelling"
      (parsedMessageSegmentIs unsanitized.toUTF8 "before" sasRawOne)
    reporter.check "AZC5c: parsed middle segment is exactly the canonical spelling"
      (parsedMessageSegmentIs unsanitized.toUTF8 "middle" sasEncodedOne)
    reporter.check "AZC5c: parsed entity segment is exactly the raw spelling"
      (parsedMessageSegmentIs unsanitized.toUTF8 "entity" sasRawOne)
    reporter.check "AZC5c: parsed mixed segment is exactly the mixed spelling"
      (parsedMessageSegmentIs unsanitized.toUTF8 "mixed" sasMixedOne)
    reporter.check "AZC5c: parsed entity-mixed segment is exactly the mixed spelling"
      (parsedMessageSegmentIs unsanitized.toUTF8 "entity-mixed" sasMixedOne)
    reporter.check "AZC5c: parsed double segment is exactly the double encoding"
      (parsedMessageSegmentIs unsanitized.toUTF8 "double" sasDoubleOne)
    let result ← runStd (Blob.Azure.Client.deleteBlob
      (clientFor peer.port (.serviceSas url)) (blobRef "photos" "cover.png"))
    finishPeer peer
    let captures ← readCaptures (captureDir ++ "/sas-error.txt")
    match result with
    | .error failure@(.status status) => do
        reporter.checkEq "AZC5c: status" 403 status.code
        for (label, marker) in #[
            ("raw", sasRawOne), ("canonical", sasEncodedOne), ("entity-raw", sasEntityOne),
            ("mixed", sasMixedOne), ("entity-percent", sasMixedEntityOne),
            ("double", sasDoubleOne)] do
          reporter.check s!"AZC5c: Repr omits the {label} spelling"
            (!appears (reprStr failure) marker)
        reporter.check "AZC5c: Repr omits the full signed URL"
          (!appears (reprStr failure) url.render)
    | .error _ => reporter.fail "AZC5c: exact status-only failure" "the operation returned a different typed failure"
    | .ok _ => reporter.fail "AZC5c: exact status-only failure" "the operation succeeded"
    reporter.checkEq "AZC5c: one request" 1 captures.size
    match captures[0]? with
    | none => reporter.fail "AZC5c: request record" "the peer recorded no request"
    | some capture => do
        reporter.checkEq "AZC5c: method" "DELETE" capture.method
        reporter.checkEq "AZC5c: path" "/photos/cover.png" (targetPath capture.target)
        reporter.checkEq "AZC5c: x-ms-version" (some apiVersion)
          (header? capture "x-ms-version")
        reporter.check "AZC5c: captured target redacts the signature"
          (queryValue? capture.target "sig" == some "<redacted>")
        reporter.check "AZC5c: no Authorization field was sent"
          (capture.auth == .absent)

private def checkStreamedSasRedaction (reporter : Reporter) (executable captureDir fixtures : String) :
    IO Unit :=
  withPeer reporter executable "sas-stream" (captureDir ++ "/sas-stream.txt") fixtures
      fun peer => do
    sendControl peer ("SIGRAW1 " ++ sasRawOne)
    sendControl peer ("SIGENC1 " ++ sasEncodedOne)
    sendControl peer ("SIGMIX1 " ++ sasMixedOne)
    sendControl peer ("SIGENT1 " ++ sasEntityOne)
    sendControl peer ("SIGMIXENT1 " ++ sasMixedEntityOne)
    sendControl peer ("SIGDOUBLE1 " ++ sasDoubleOne)
    let callerUrlText := serviceSasCallerUrlText peer.port "/photos/cover.png" sasEncodedOne
    let url ← parseCallerUrl callerUrlText
    reporter.check "AZC5d: the caller URL contains the rendered parsed URL"
      (appears callerUrlText url.render)
    let template ← IO.FS.readFile (fixtures ++ "/authorization-error.xml")
    let unsanitized := substitute template #[
      ("@RAW1@", sasRawOne), ("@ENC1@", sasEncodedOne), ("@ENT1@", sasEntityOne),
      ("@MIX1@", sasMixedOne), ("@MIXENT1@", sasMixedEntityOne), ("@DOUBLE1@", sasDoubleOne)]
    for (label, marker) in #[
        ("raw", sasRawOne), ("canonical", sasEncodedOne), ("entity-raw", sasEntityOne),
        ("mixed", sasMixedOne), ("entity-percent", sasMixedEntityOne),
        ("double", sasDoubleOne)] do
      reporter.check s!"AZC5d: detector finds the {label} spelling"
        (appears unsanitized marker)
    reporter.check "AZC5d: the mixed spelling percent-decodes to the raw signature"
      (percentDecode? sasMixedOne == some sasRawOne)
    reporter.check "AZC5d: the double encoding percent-decodes once to the mixed spelling"
      (percentDecode? sasDoubleOne == some sasMixedOne)
    reporter.check "AZC5d: the double encoding percent-decodes twice to the raw signature"
      ((percentDecode? sasDoubleOne).bind percentDecode? == some sasRawOne)
    let parsedCode := parsedChildText? unsanitized.toUTF8 "Code"
    reporter.check "AZC5d: parsed Code is exactly the entity-raw decode"
      (parsedCode == some ("AuthorizationFailure-" ++ sasRawOne))
    reporter.check "AZC5d: parsed before segment is exactly the raw spelling"
      (parsedMessageSegmentIs unsanitized.toUTF8 "before" sasRawOne)
    reporter.check "AZC5d: parsed middle segment is exactly the canonical spelling"
      (parsedMessageSegmentIs unsanitized.toUTF8 "middle" sasEncodedOne)
    reporter.check "AZC5d: parsed entity segment is exactly the raw spelling"
      (parsedMessageSegmentIs unsanitized.toUTF8 "entity" sasRawOne)
    reporter.check "AZC5d: parsed mixed segment is exactly the mixed spelling"
      (parsedMessageSegmentIs unsanitized.toUTF8 "mixed" sasMixedOne)
    reporter.check "AZC5d: parsed entity-mixed segment is exactly the mixed spelling"
      (parsedMessageSegmentIs unsanitized.toUTF8 "entity-mixed" sasMixedOne)
    reporter.check "AZC5d: parsed double segment is exactly the double encoding"
      (parsedMessageSegmentIs unsanitized.toUTF8 "double" sasDoubleOne)
    let result ← runStd (Blob.Azure.Client.getBlob
      (clientFor peer.port (.serviceSas url)) (blobRef "photos" "cover.png"))
    finishPeer peer
    let captures ← readCaptures (captureDir ++ "/sas-stream.txt")
    match result with
    | .error failure@(.status status) => do
        reporter.checkEq "AZC5d: status" 403 status.code
        for (label, marker) in #[
            ("raw", sasRawOne), ("canonical", sasEncodedOne), ("entity-raw", sasEntityOne),
            ("mixed", sasMixedOne), ("entity-percent", sasMixedEntityOne),
            ("double", sasDoubleOne)] do
          reporter.check s!"AZC5d: Repr omits the {label} spelling"
            (!appears (reprStr failure) marker)
        reporter.check "AZC5d: Repr omits the full signed URL"
          (!appears (reprStr failure) url.render)
    | .error _ => reporter.fail "AZC5d: exact status-only failure" "the operation returned a different typed failure"
    | .ok value => do
        reporter.fail "AZC5d: exact status-only failure" "the operation succeeded"
        runStd value.stream.close
    reporter.checkEq "AZC5d: one request" 1 captures.size
    match captures[0]? with
    | none => reporter.fail "AZC5d: request record" "the peer recorded no request"
    | some capture => do
        reporter.checkEq "AZC5d: method" "GET" capture.method
        reporter.checkEq "AZC5d: path" "/photos/cover.png" (targetPath capture.target)
        reporter.checkEq "AZC5d: x-ms-version" (some apiVersion)
          (header? capture "x-ms-version")
        reporter.check "AZC5d: captured target redacts the signature"
          (queryValue? capture.target "sig" == some "<redacted>")
        reporter.check "AZC5d: no Authorization field was sent"
          (capture.auth == .absent)

private def checkSasGetSuccess (reporter : Reporter) (executable captureDir fixtures : String) :
    IO Unit :=
  withPeer reporter executable "get" (captureDir ++ "/sas-get.txt") fixtures fun peer => do
    let callerUrlText := serviceSasCallerUrlText peer.port "/photos/cover.png" sasEncodedOne
    let url ← parseCallerUrl callerUrlText
    let result ← runStd (Blob.Azure.Client.getBlob
      (clientFor peer.port (.serviceSas url)) (blobRef "photos" "cover.png"))
    finishPeer peer
    let captures ← readCaptures (captureDir ++ "/sas-get.txt")
    match result with
    | .error _ => reporter.fail "AZC5k: Get Blob returns a service-SAS 200 result" "the operation returned a failure"
    | .ok value => do
        reporter.checkEq "AZC5k: status" 200 value.status.code
        let piecesResult ← drain value.stream #[]
        match piecesResult with
        | .error _ => reporter.fail "AZC5k: stream yields hello" "the stream failed"
        | .ok pieces =>
            reporter.checkEq "AZC5k: stream yields hello" "hello" (String.join pieces.toList)
        runStd value.stream.close
    reporter.checkEq "AZC5k: one request" 1 captures.size
    match captures[0]? with
    | none => reporter.fail "AZC5k: request record" "the peer recorded no request"
    | some capture => do
        reporter.checkEq "AZC5k: method" "GET" capture.method
        reporter.checkEq "AZC5k: target path is the signed URL path" url.path
          (targetPath capture.target)
        reporter.check "AZC5k: x-ms-version is present"
          (header? capture "x-ms-version").isSome
        reporter.check "AZC5k: captured target redacts the signature"
          (queryValue? capture.target "sig" == some "<redacted>")
        reporter.check "AZC5k: no Authorization field was sent"
          (capture.auth == .absent)

private def checkUnexpectedRoot (reporter : Reporter) (executable captureDir fixtures : String) :
    IO Unit :=
  withPeer reporter executable "unexpected-root"
      (captureDir ++ "/unexpected-root.txt") fixtures fun peer => do
    let fixture ← IO.FS.readFile (fixtures ++ "/unexpected-root.xml")
    match Blob.Azure.Xml.parseErrorResponse fixture.toUTF8 with
    | .error error => do
        reporter.check "AZC5f: the fixture is a non-Error document"
          (error == .unexpectedRoot "Error" "ProviderRootMarker")
        reporter.check "AZC5f: the parser diagnostic names the root"
          (appears (reprStr error) "ProviderRootMarker")
    | .ok _ => reporter.fail "AZC5f: the fixture is a non-Error document" "the fixture parsed as an Error document"
    let callerUrlText := serviceSasCallerUrlText peer.port "/photos/cover.png" sasEncodedOne
    let url ← parseCallerUrl callerUrlText
    reporter.check "AZC5f: the caller URL contains the rendered parsed URL"
      (appears callerUrlText url.render)
    let result ← runStd (Blob.Azure.Client.getBlob
      (clientFor peer.port (.serviceSas url)) (blobRef "photos" "cover.png"))
    finishPeer peer
    let captures ← readCaptures (captureDir ++ "/unexpected-root.txt")
    match result with
    | .error failure@(.status status) => do
        reporter.checkEq "AZC5f: status" 403 status.code
        reporter.check "AZC5f: Repr omits the parser diagnostic"
          (!appears (reprStr failure) "ProviderRootMarker")
        reporter.check "AZC5f: Repr omits the raw signature"
          (!appears (reprStr failure) sasRawOne)
        reporter.check "AZC5f: Repr omits the canonical encoded signature"
          (!appears (reprStr failure) sasEncodedOne)
        reporter.check "AZC5f: Repr omits the full signed URL"
          (!appears (reprStr failure) url.render)
    | .error _ => reporter.fail "AZC5f: exact status-only failure" "the operation returned a different typed failure"
    | .ok value => do
        reporter.fail "AZC5f: exact status-only failure" "the operation succeeded"
        runStd value.stream.close
    reporter.checkEq "AZC5f: one request" 1 captures.size
    match captures[0]? with
    | none => reporter.fail "AZC5f: request record" "the peer recorded no request"
    | some capture => do
        reporter.checkEq "AZC5f: method" "GET" capture.method
        reporter.checkEq "AZC5f: path" "/photos/cover.png" (targetPath capture.target)
        reporter.checkEq "AZC5f: x-ms-version" (some apiVersion)
          (header? capture "x-ms-version")
        reporter.check "AZC5f: captured target redacts the signature"
          (queryValue? capture.target "sig" == some "<redacted>")
        reporter.check "AZC5f: no Authorization field was sent"
          (capture.auth == .absent)

private def expectSasTransport (reporter : Reporter) (label : String) {α : Type}
    (result : Except Blob.Azure.Client.Failure α) (urlText : String) : IO Unit :=
  match result with
  | .error failure@(.transport (.failed detail)) => do
      reporter.check s!"{label}: exact fixed transport detail"
        (detail == "service SAS transport failed")
      for (name, marker) in #[
          ("raw", sasRawOne), ("canonical", sasEncodedOne), ("entity-raw", sasEntityOne),
          ("mixed", sasMixedOne), ("entity-percent", sasMixedEntityOne),
          ("double", sasDoubleOne)] do
        reporter.check s!"{label}: Repr omits the {name} spelling"
          (!appears (reprStr failure) marker)
      reporter.check s!"{label}: Repr omits the full signed URL"
        (!appears (reprStr failure) urlText)
  | .error _ => reporter.fail s!"{label}: normalized transport failure" "the operation returned a different typed failure"
  | .ok _ => reporter.fail s!"{label}: normalized transport failure" "the operation succeeded"

private def checkSasTransport (reporter : Reporter) (executable captureDir fixtures : String) :
    IO Unit :=
  withPeer reporter executable "sas-transport" (captureDir ++ "/sas-transport.txt") fixtures
      fun peer => do
    sendControl peer ("SIGRAW1 " ++ sasRawOne)
    let callerUrlText := serviceSasCallerUrlText peer.port "/photos/cover.png" sasEncodedOne
    let url ← parseCallerUrl callerUrlText
    reporter.check "AZC5g: the caller URL contains the rendered parsed URL"
      (appears callerUrlText url.render)
    let badHead := "HTTP/1.1 4O3 " ++ sasRawOne ++ "\r\n\r\n"
    let badChunk := sasRawOne ++ "\r\n"
    reporter.check "AZC5g: the malformed head control contains the raw signature"
      (appears badHead sasRawOne)
    reporter.check "AZC5g: the malformed chunk control contains the raw signature"
      (appears badChunk sasRawOne)
    reporter.check "AZC5g: the rendered service-SAS URL contains the wire signature"
      (appears url.render sasEncodedOne)
    let buffered ← runStd (Blob.Azure.Client.headBlob
      (clientFor peer.port (.serviceSas url)) (blobRef "photos" "cover.png"))
    let streamed ← runStd (Blob.Azure.Client.getBlob
      (clientFor peer.port (.serviceSas url)) (blobRef "photos" "cover.png"))
    let chunkDrain ← runStd (Blob.Azure.Client.getBlob
      (clientFor peer.port (.serviceSas url)) (blobRef "photos" "cover.png"))
    finishPeer peer
    let captures ← readCaptures (captureDir ++ "/sas-transport.txt")
    expectSasTransport reporter "AZC5g: buffered malformed head" buffered url.render
    expectSasTransport reporter "AZC5g: streamed malformed head" streamed url.render
    expectSasTransport reporter "AZC5g: malformed chunk drain" chunkDrain url.render
    reporter.checkEq "AZC5g: three requests" 3 captures.size
    match captures[0]?, captures[1]?, captures[2]? with
    | some first, some second, some third => do
        reporter.checkEq "AZC5g: first method" "HEAD" first.method
        reporter.checkEq "AZC5g: second method" "GET" second.method
        reporter.checkEq "AZC5g: third method" "GET" third.method
        for (capture, label) in #[(first, "first"), (second, "second"),
            (third, "third")] do
          reporter.checkEq s!"AZC5g: {label} path" "/photos/cover.png"
            (targetPath capture.target)
          reporter.checkEq s!"AZC5g: {label} x-ms-version" (some apiVersion)
            (header? capture "x-ms-version")
          reporter.check s!"AZC5g: {label} captured target redacts the signature"
            (queryValue? capture.target "sig" == some "<redacted>")
          reporter.check s!"AZC5g: {label} request has no Authorization field"
            (capture.auth == .absent)
    | _, _, _ => reporter.fail "AZC5g: three request records" "the peer did not record three requests"

/-- Read the peer's request count, consuming any preceding bounded write reports. The COUNT
request guarantees a terminating response, so a zero-request shim run cannot block here. -/
private def countAndReports (reporter : Reporter) (peer : Peer) : IO (Nat × Array String) := do
  sendControl peer "COUNT"
  let mut reports : Array String := #[]
  let mut count := 0
  let mut done := false
  let mut attempts := 0
  while !done && attempts < 16 do
    attempts := attempts + 1
    let line ← readLineFrom peer.child.stdout 128
    let text := line.trimAscii.toString
    match text.splitOn " " with
    | ["COUNT", value] =>
        count := value.toNat?.getD 0
        done := true
    | _ =>
        if !text.isEmpty then reports := reports.push text
  if !done then
    reporter.fail "AZC5h: peer request count" "the peer did not answer the count request"
  pure (count, reports)

/-- One finite write report: `WROTE limit + 1` is the full-write assertion; `WRITE-FAILED` is a
finite failed-write report; anything else is a harness failure. -/
private def checkWriteReport (reporter : Reporter) (label : String) (limit : Nat)
    (report : String) : IO Unit :=
  match report.splitOn " " with
  | ["WROTE", value] =>
      reporter.checkEq s!"{label}: peer wrote limit + 1 body bytes" (limit + 1)
        (value.toNat?.getD 0)
  | ["WRITE-FAILED", _] =>
      reporter.fail s!"{label}: peer write failed before the full body" "the peer reported a finite write failure"
  | _ => reporter.fail s!"{label}: peer write report" "the peer reported neither a full write nor a write failure"

private def checkBoundedDrain (reporter : Reporter) (executable captureDir fixtures : String) :
    IO Unit :=
  withPeer reporter executable "bounded-drain" (captureDir ++ "/bounded-drain.txt") fixtures
      fun peer => do
    let limit := Blob.Xml.maxDocumentBytes
    let blob := blobRef "photos" "cover.png"
    expectAuthResult peer (requestOf .get (httpUrl peer.port "/photos/cover.png")
      #[("x-ms-version", apiVersion)])
    let shared ← runStd (Blob.Azure.Client.getBlob
      (clientFor peer.port (.sharedKey credentials)) blob)
    let url := serviceSasUrlWith peer.port #[
      ("sv", "2012-02-12"), ("sr", "b"), ("sp", "r"),
      ("se", "2030-01-02T00:00:00Z"), ("sig", sasRawOne)]
    let sas ← runStd (Blob.Azure.Client.getBlob
      (clientFor peer.port (.serviceSas url)) blob)
    let (served, reports) ← countAndReports reporter peer
    let mut reportIndex := 0
    for report in reports do
      let label := if reportIndex == 0 then "AZC5h: Shared Key"
                   else if reportIndex == 1 then "AZC5h: service SAS"
                   else "AZC5h: extra request"
      checkWriteReport reporter label limit report
      reportIndex := reportIndex + 1
    reporter.checkEq "AZC5h: peer request count" 2 served
    reporter.checkEq "AZC5h: one write report per served request" served reports.size
    finishPeer peer
    let captures ← readCaptures (captureDir ++ "/bounded-drain.txt")
    match shared with
    | .error (.responseDecode status error) => do
        reporter.checkEq "AZC5h: Shared Key status" 403 status.code
        reporter.check "AZC5h: Shared Key typed cap error"
          (error == .xml (.tooLarge limit (limit + 1)))
    | .error _ => reporter.fail "AZC5h: Shared Key typed cap error" "the operation returned a different typed failure"
    | .ok value => do
        reporter.fail "AZC5h: Shared Key typed cap error" "the operation succeeded"
        runStd value.stream.close
    match sas with
    | .error (.status status) =>
        reporter.checkEq "AZC5h: service SAS status" 403 status.code
    | .error _ => reporter.fail "AZC5h: service SAS status-only failure" "the operation returned a different typed failure"
    | .ok value => do
        reporter.fail "AZC5h: service SAS status-only failure" "the operation succeeded"
        runStd value.stream.close
    reporter.checkEq "AZC5h: two requests" 2 captures.size
    match captures[0]?, captures[1]? with
    | some first, some second => do
        reporter.checkEq "AZC5h: first method" "GET" first.method
        reporter.checkEq "AZC5h: second method" "GET" second.method
        reporter.checkEq "AZC5h: first path" "/photos/cover.png"
          (targetPath first.target)
        reporter.checkEq "AZC5h: second path" "/photos/cover.png"
          (targetPath second.target)
        reporter.checkEq "AZC5h: first x-ms-version" (some apiVersion)
          (header? first "x-ms-version")
        reporter.checkEq "AZC5h: second x-ms-version" (some apiVersion)
          (header? second "x-ms-version")
        reporter.check "AZC5h: second captured target redacts the signature"
          (queryValue? second.target "sig" == some "<redacted>")
        reporter.checkEq "AZC5h: Shared Key Authorization matches the independent signer"
          .exact first.auth
        reporter.check "AZC5h: service SAS request has no Authorization field"
          (second.auth == .absent)
    | _, _ => reporter.fail "AZC5h: two request records" "the peer did not record two requests"

private def hexString (bytes : ByteArray) : String :=
  let digits := "0123456789abcdef".toList
  bytes.foldl (fun acc byte =>
    let hi := digits.toArray.getD (byte.toNat / 16) '0'
    let lo := digits.toArray.getD (byte.toNat % 16) '0' 
    (acc.push hi).push lo) ""

private def checkAmbiguousSas (reporter : Reporter) (executable captureDir fixtures : String) :
    IO Unit :=
  withPeer reporter executable "sas-ambiguous" (captureDir ++ "/sas-ambiguous.txt") fixtures
      fun peer => do
    let url := serviceSasUrlWith peer.port #[
      ("sv", "2012-02-12"), ("sr", "b"), ("sp", "r"),
      ("se", "2030-01-02T00:00:00Z"), ("sig", sasRawOne), ("sig", sasRawTwo)]
    let template ← IO.FS.readFile (fixtures ++ "/authorization-ambiguous-error.xml")
    let preparedBody := substitute template #[
      ("@RAW1@", sasRawOne), ("@ENC1@", sasEncodedOne),
      ("@RAW2@", sasRawTwo), ("@ENC2@", sasEncodedTwo)]
    let providerCode := "AuthorizationFailure"
    for (label, marker) in #[("provider code", providerCode),
        ("raw signature one", sasRawOne),
        ("encoded signature one", sasEncodedOne),
        ("raw signature two", sasRawTwo),
        ("encoded signature two", sasEncodedTwo)] do
      reporter.check s!"AZC5e: detector finds {label} in the response document"
        (appears preparedBody marker)
    sendControl peer ("BODYHEX " ++ hexString preparedBody.toUTF8)
    let result ← runStd (Blob.Azure.Client.deleteBlob
      (clientFor peer.port (.serviceSas url)) (blobRef "photos" "cover.png"))
    finishPeer peer
    let captures ← readCaptures (captureDir ++ "/sas-ambiguous.txt")
    match result with
    | .error failure@(.status status) => do
        reporter.checkEq "AZC5e: status-only failure" 403 status.code
        reporter.check "AZC5e: Repr omits the provider code"
          (!appears (reprStr failure) providerCode)
        reporter.check "AZC5e: Repr omits raw signature one"
          (!appears (reprStr failure) sasRawOne)
        reporter.check "AZC5e: Repr omits encoded signature one"
          (!appears (reprStr failure) sasEncodedOne)
        reporter.check "AZC5e: Repr omits raw signature two"
          (!appears (reprStr failure) sasRawTwo)
        reporter.check "AZC5e: Repr omits encoded signature two"
          (!appears (reprStr failure) sasEncodedTwo)
    | .error _ => reporter.fail "AZC5e: deleteBlob fails with the status only" "the operation returned a different typed failure"
    | .ok _ => reporter.fail "AZC5e: deleteBlob fails with the status only" "the operation succeeded"
    reporter.checkEq "AZC5e: one request" 1 captures.size
    match captures[0]? with
    | none => reporter.fail "AZC5e: request record" "the peer recorded no request"
    | some capture => do
        reporter.checkEq "AZC5e: method" "DELETE" capture.method
        reporter.checkEq "AZC5e: path" "/photos/cover.png" (targetPath capture.target)
        reporter.checkEq "AZC5e: x-ms-version" (some apiVersion)
          (header? capture "x-ms-version")
        reporter.check "AZC5e: captured target redacts the signature"
          (queryValue? capture.target "sig" == some "<redacted>")
        reporter.check "AZC5e: no Authorization field was sent"
          (capture.auth == .absent)

private def checkInvalidSasTarget (reporter : Reporter) (executable captureDir fixtures : String) :
    IO Unit :=
  withPeer reporter executable "sas-invalid" (captureDir ++ "/sas-invalid.txt") fixtures
      fun peer => do
    runProbe reporter peer "AZC5b"
    let text := s!"http://127.0.0.1:{peer.port}/photos/cover.png" ++
      "?sv=2012-02-12&sr=b&sp=r&se=2030-01-02T00%3A00%3A00Z&sig=sentinel#fragment"
    reporter.check "AZC5b: detector finds the sentinel in the input URL"
      (appears text "sentinel")
    match Http.Url.parse? text with
    | none => reporter.fail "AZC5b: the invalid-target URL parses" "the URL parser refused the fixture"
    | some url => do
        let result ← runStd (Blob.Azure.Client.headBlob
          (clientFor peer.port (.serviceSas url)) (blobRef "photos" "cover.png"))
        match result with
        | .error failure@(.build detail) => do
            reporter.check "AZC5b: exact fixed refusal"
              (detail == "the service SAS URL has an invalid request target")
            reporter.check "AZC5b: refusal Repr omits the sentinel"
              (!appears (reprStr failure) "sentinel")
        | .error _ => reporter.fail "AZC5b: exact fixed refusal" "the operation returned a different typed failure"
        | .ok _ => reporter.fail "AZC5b: exact fixed refusal" "the operation succeeded"
        expectNoRequest reporter "AZC5b: invalid target" peer
    finishPeer peer
    let captures ← readCaptures (captureDir ++ "/sas-invalid.txt")
    reporter.checkEq "AZC5b: only the direct-transport probe was recorded" 1 captures.size

/-- The raw received-query `sig` spellings the Azure reader admits and refuses. A bare `sig` and
an explicit `sig=` name no signature, so the plan is refused before any request; a duplicate
pair admits the first nonempty value, so the delete proceeds. The direct-transport probe proves
the peer records and answers, which makes each zero count an affirmative observation. -/
private def checkRawQuerySasPresence (reporter : Reporter)
    (executable captureDir fixtures : String) : IO Unit :=
  withPeer reporter executable "sas-invalid"
      (captureDir ++ "/raw-sas-presence.txt") fixtures fun peer => do
    runProbe reporter peer "AZC5j"
    let blob := blobRef "photos" "cover.png"
    let callerBase := s!"http://127.0.0.1:{peer.port}/photos/cover.png" ++
      "?sv=2012-02-12&sr=b&sp=r&se=2030-01-02T00%3A00%3A00Z"
    let bare ← parseCallerUrl (callerBase ++ "&sig")
    expectUnsupported reporter "AZC5j: a bare sig carries no value"
      (.serviceSasMissingField "sig")
      (← runStd (Blob.Azure.Client.deleteBlob
        (clientFor peer.port (.serviceSas bare)) blob))
    expectNoRequest reporter "AZC5j: a bare sig" peer
    let explicitEmpty ← parseCallerUrl (callerBase ++ "&sig=")
    expectUnsupported reporter "AZC5j: an explicit sig= is an empty value"
      (.serviceSasMissingField "sig")
      (← runStd (Blob.Azure.Client.deleteBlob
        (clientFor peer.port (.serviceSas explicitEmpty)) blob))
    expectNoRequest reporter "AZC5j: an explicit sig=" peer
    let bareThenValid ← parseCallerUrl (callerBase ++ "&sig&sig=" ++ sasEncodedOne)
    expectUnsupported reporter "AZC5j: a bare first sig refuses despite a later valid sig"
      (.serviceSasMissingField "sig")
      (← runStd (Blob.Azure.Client.deleteBlob
        (clientFor peer.port (.serviceSas bareThenValid)) blob))
    expectNoRequest reporter "AZC5j: a bare first sig before a valid duplicate" peer
    let duplicate ← parseCallerUrl (callerBase ++ "&sig=" ++ sasEncodedOne ++ "&sig=")
    match ← runStd (Blob.Azure.Client.deleteBlob
        (clientFor peer.port (.serviceSas duplicate)) blob) with
    | .error _ =>
        reporter.fail "AZC5j: a duplicate sig admits the first value"
          "the delete returned a failure"
    | .ok () => reporter.pass "AZC5j: a duplicate sig admits the first value"
    let issued ← countRequests peer
    reporter.checkEq "AZC5j: the admitted duplicate issues one operation request" 1 issued
    resetCount peer
    finishPeer peer
    let captures ← readCaptures (captureDir ++ "/raw-sas-presence.txt")
    reporter.checkEq "AZC5j: the probe and the one delete were recorded" 2 captures.size
    match captures[1]? with
    | none =>
        reporter.fail "AZC5j: delete request record" "the peer recorded no delete request"
    | some capture => do
        reporter.checkEq "AZC5j: method" "DELETE" capture.method
        reporter.checkEq "AZC5j: path" "/photos/cover.png" (targetPath capture.target)

private def checkGatedGet (reporter : Reporter) (executable captureDir fixtures : String) :
    IO Unit :=
  withPeer reporter executable "get-gated" (captureDir ++ "/gated-get.txt") fixtures
      fun peer => do
    expectAuthResult peer (requestOf .get (httpUrl peer.port "/photos/cover.png")
      #[("x-ms-version", apiVersion)])
    let result ← runStd (Blob.Azure.Client.getBlob
      (clientFor peer.port (.sharedKey credentials)) (blobRef "photos" "cover.png"))
    match result with
    | .error _ =>
        reporter.fail "AZC1e: Get Blob returns before the body completes"
          "the operation returned a failure"
    | .ok value => do
        let firstPull ← runStd value.stream.next
        let first :=
          match firstPull with
          | .ok (some (.data bytes)) => String.fromUTF8? bytes |>.getD ""
          | _ => ""
        reporter.checkEq "AZC1e: first stream pull is A" "A" first
        let ready ← readLineFrom peer.child.stdout 64
        let readyText := ready.trimAscii.toString
        reporter.checkEq "AZC1e: the peer reported the gate ready" "GATE-READY" readyText
        if readyText == "GATE-READY" then do
          sendControl peer "RELEASE-REMAINDER"
          let released ← readLineFrom peer.child.stdout 64
          reporter.checkEq "AZC1e: the gate released" "GATE-RELEASED"
            released.trimAscii.toString
          let piecesResult ← drain value.stream #[]
          match piecesResult with
          | .error _ => reporter.fail "AZC1e: the stream completes" "the stream failed"
          | .ok pieces =>
              reporter.checkEq "AZC1e: complete body" "AZ13" ("A" ++ String.join pieces.toList)
        runStd value.stream.close
        finishPeer peer
        let captures ← readCaptures (captureDir ++ "/gated-get.txt")
        reporter.checkEq "AZC1e: one request" 1 captures.size
        match captures[0]? with
        | none => reporter.fail "AZC1e: request record" "the peer recorded no request"
        | some capture => do
            reporter.checkEq "AZC1e: method" "GET" capture.method
            reporter.checkEq "AZC1e: path" "/photos/cover.png" (targetPath capture.target)
            reporter.checkEq "AZC1e: x-ms-version" (some apiVersion)
              (header? capture "x-ms-version")
            reporter.checkEq "AZC1e: Authorization matches the independent signer"
              .exact capture.auth

private def xmlEscape (text : String) : String :=
  text.toList.foldl (fun acc c =>
    match c with
    | '&' => acc ++ "&amp;"
    | '<' => acc ++ "&lt;"
    | '>' => acc ++ "&gt;"
    | '"' => acc ++ "&quot;"
    | '\'' => acc ++ "&apos;"
    | _ => acc.push c) ""

private def utf16leBytes (text : String) : ByteArray :=
  text.toUTF8.foldl (fun acc byte => (acc.push byte).push 0) ByteArray.empty

private partial def findBytes (haystack needle : ByteArray) : Option Nat :=
  if needle.size == 0 then some 0
  else
    let rec go (i : Nat) : Option Nat :=
      if i + needle.size > haystack.size then none
      else if (List.range needle.size).all (fun j => haystack.get! (i + j) == needle.get! j)
      then some i
      else go (i + 1)
    go 0

private def substituteBytes (template needle value : ByteArray) : Except String ByteArray :=
  match findBytes template needle with
  | none => .error "the UTF-16 placeholder is absent"
  | some pos =>
      .ok ((template.extract 0 pos).append value |>.append
        (template.extract (pos + needle.size) template.size))

private def checkUtf16SasError (reporter : Reporter) (executable captureDir fixtures : String) :
    IO Unit :=
  withPeer reporter executable "sas-utf16-error" (captureDir ++ "/sas-utf16.txt") fixtures
      fun peer => do
    let baseUrl := serviceSasUrlWith peer.port #[("sv", "2012-02-12"), ("sr", "b"),
      ("sp", "r"), ("se", "2030-01-02T00:00:00Z"), ("sig", sasRawOne)]
    let url := { baseUrl with path := "/archive/2026/report.csv" }
    let template ← IO.FS.readBinFile (fixtures ++ "/service-sas-utf16-error.xml")
    let prepared ←
      match substituteBytes template (utf16leBytes "__SIGNED_URL__")
          (utf16leBytes (xmlEscape url.render)) with
      | .ok body => pure body
      | .error detail => throw (IO.userError detail)
    let control ←
      match Blob.Azure.Xml.parseErrorResponse prepared with
      | .ok value => pure value
      | .error _ =>
          throw (IO.userError "the prepared UTF-16 body did not parse")
    let codeMarker := "UTF16AuthorizationFailure"
    let messageMarker := "UTF16 provider message marker"
    reporter.checkEq "AZC5i: parser control Code" codeMarker control.code
    reporter.check "AZC5i: parser control Message prefix"
      (control.message.startsWith (messageMarker ++ ": "))
    reporter.check "AZC5i: detector finds the Code marker in the parsed control"
      (appears control.code codeMarker)
    reporter.check "AZC5i: detector finds the Message marker in the parsed control"
      (appears control.message messageMarker)
    reporter.check "AZC5i: detector finds the full signed URL in the decoded Message"
      (appears control.message url.render)
    reporter.check "AZC5i: detector finds the encoded signature in the decoded Message"
      (appears control.message sasEncodedOne)
    reporter.check "AZC5i: detector finds the encoded signature in the rendered URL"
      (appears url.render sasEncodedOne)
    sendControl peer ("BODYHEX " ++ hexString prepared)
    let result ← runStd (Blob.Azure.Client.deleteBlob
      (clientFor peer.port (.serviceSas url)) (blobRef "archive" "2026/report.csv"))
    finishPeer peer
    let captures ← readCaptures (captureDir ++ "/sas-utf16.txt")
    match result with
    | .error failure@(.status status) => do
        reporter.checkEq "AZC5i: status-only failure" 403 status.code
        reporter.check "AZC5i: Repr omits the Code marker"
          (!appears (reprStr failure) codeMarker)
        reporter.check "AZC5i: Repr omits the Message marker"
          (!appears (reprStr failure) messageMarker)
        reporter.check "AZC5i: Repr omits the full signed URL"
          (!appears (reprStr failure) url.render)
        reporter.check "AZC5i: Repr omits the raw signature"
          (!appears (reprStr failure) sasRawOne)
        reporter.check "AZC5i: Repr omits the encoded signature"
          (!appears (reprStr failure) sasEncodedOne)
    | .error _ => reporter.fail "AZC5i: exact status-only failure" "the operation returned a different typed failure"
    | .ok _ => reporter.fail "AZC5i: exact status-only failure" "the operation succeeded"
    reporter.checkEq "AZC5i: one request" 1 captures.size
    match captures[0]? with
    | none => reporter.fail "AZC5i: request record" "the peer recorded no request"
    | some capture => do
        reporter.checkEq "AZC5i: method" "DELETE" capture.method
        reporter.checkEq "AZC5i: path" "/archive/2026/report.csv" (targetPath capture.target)
        reporter.checkEq "AZC5i: x-ms-version" (some apiVersion)
          (header? capture "x-ms-version")
        reporter.check "AZC5i: captured target redacts the signature"
          (queryValue? capture.target "sig" == some "<redacted>")
        reporter.check "AZC5i: no Authorization field was sent"
          (capture.auth == .absent)

/-! ## CSEK — customer-provided AES-256 keys -/

/-- The synthetic key text: a 32-character phrase, so the constructor accepts it as one AES-256
key. It is not a credential. -/
private def csekKeyText : String := "CSEK-SENTINEL-0123456789ABCDEFXY"

/-- The decoded key octets the public constructor receives. -/
private def csekKeyBytes : ByteArray := csekKeyText.toUTF8

/-- The base64 key text a customer-provided-key header carries, derived from the octets so the
expected request and the fixture cannot disagree. -/
private def csekBase64Key : String := ScCrypto.base64 csekKeyBytes

/-- The base64 SHA-256 digest a customer-provided-key header carries, derived from the same
octets. -/
private def csekBase64Digest : String := ScCrypto.base64 (ScCrypto.sha256 csekKeyBytes)

/-- The three `x-ms-encryption-*` headers a request for this key carries. -/
private def csekHeaders : Array (String × String) :=
  #[("x-ms-encryption-key", csekBase64Key),
    ("x-ms-encryption-key-sha256", csekBase64Digest),
    ("x-ms-encryption-algorithm", "AES256")]

/-- The synthetic payload C4 writes, C5's fake returns, and C5 asserts. It is not key material. -/
private def csekPayload : String := "hello"

/-- The in-memory exchange log of the customer-provided-key cases. It carries the requests the
operations actually built and the synthetic response the fake returns; nothing here opens a
socket or serializes a request. `echo`, when present, builds the response body from the request
the exchange just recorded, so a refusal case can answer with the exact key and Authorization
values the operation sent; `delivered` records the body the fake actually handed to the client. -/
structure RequestLog where
  requests : Array Http.Request := #[]
  status : Nat := 200
  body : ByteArray := .empty
  streamed : Bool := false
  echo : Option (Http.Request → ByteArray) := none
  delivered : Option ByteArray := none
  /-- A fixed drain failure: when present, the delivered head is followed by this error from
  `next` instead of the body. -/
  drainError : Option TransportError := none
  /-- How many times the fake stream's `close` ran. -/
  closed : Nat := 0

private def emptyLog (status : Nat := 200) (body : ByteArray := .empty) : RequestLog :=
  { status, body }

/-- The body one exchange answers with: the log's fixed body, or the document `echo` derives
from the request being recorded. -/
private def responseBody (log : RequestLog) (request : Http.Request) : ByteArray :=
  match log.echo with
  | some build => build request
  | none => log.body

/-- The test-local transport. `buffered` and `streaming` record the exact request the operation
built, then answer with the log's synthetic response; `next` yields the configured body once,
then ends. It makes no socket call. -/
private instance : Blob.Transport (StateM RequestLog) where
  buffered request := do
    let state ← get
    let body := responseBody state request
    set { state with requests := state.requests.push request, delivered := some body }
    pure (.ok { status := { code := state.status }, body })
  streaming request := do
    let state ← get
    let body := responseBody state request
    set { state with requests := state.requests.push request, delivered := some body }
    pure (.ok
      { response := { status := { code := state.status } }
        next := do
          let state ← get
          match state.drainError with
          | some cause => pure (.error cause)
          | none =>
              if state.streamed || body.isEmpty then
                pure (.ok none)
              else do
                set { state with streamed := true }
                pure (.ok (some (Http.StreamPiece.data body)))
        close := do
          let state ← get
          set { state with closed := state.closed + 1 } })

/-- Run one action against the in-memory transport and return its result with the exchange log. -/
private def runFake {α : Type} (initial : RequestLog) (action : StateM RequestLog α) :
    α × RequestLog :=
  action initial

/-- Drain a fake stream the way the client drains a live one. -/
private partial def drainFake (stream : Blob.Stream (StateM RequestLog))
    (pieces : Array String) : StateM RequestLog (Except TransportError (Array String)) := do
  match ← stream.next with
  | .error error => pure (.error error)
  | .ok none => pure (.ok pieces)
  | .ok (some (.data bytes)) =>
      drainFake stream (pieces.push (String.fromUTF8? bytes |>.getD ""))
  | .ok (some (.trailers _)) => drainFake stream pieces

/-- A fixed-clock client on the named endpoint scheme, carried by the in-memory transport. -/
private def fakeClient (scheme : String) : Blob.Azure.Client.Client (StateM RequestLog) :=
  { endpoint := { scheme, host := "127.0.0.1" }
    auth := .sharedKey credentials
    clock := pure fixedEpoch }

private def fakeUrl (scheme : String) (path : String) : Http.Url :=
  { scheme, host := "127.0.0.1", path }

/-- A built expectation or the failure that stopped it. -/
private def requireRequest (request : Except String Http.Request) : IO Http.Request :=
  match request with
  | .ok value => pure value
  | .error detail => throw (IO.userError detail)

/-- The signature text of a rendered Shared Key `Authorization` value. -/
private def authorizationSignature? (text : String) : Option String :=
  match text.splitOn ":" with
  | _scheme :: signature :: _ => some signature
  | _ => none

/-- The text with ASCII whitespace removed. A rendered array wraps at the printer's width, so
the line breaks of a byte sequence depend on where the value sits; comparing the compacted
texts binds the same octets regardless of that layout. -/
private def withoutSpacing (text : String) : String :=
  String.mk (text.toList.filter fun c => c != ' ' && c != '\n' && c != '\t' && c != '\r')

/-- A `PUT Blob` at an HTTPS endpoint with a customer-provided AES-256 key carries the key text,
the base64 text of its SHA-256 digest, `AES256`, and an Authorization that covers those exact
fields.
Why: Azure recomputes the digest from the key it receives, so a write that sends a key without
its matching digest — or signs only part of the set — is refused by the service. -/
private def checkPutBlobCsek (reporter : Reporter) : IO Unit := do
  let body : ByteArray := csekPayload.toUTF8
  let blob := blobRef "photos" "cover.png"
  reporter.check "CSEK-PUT: the synthetic key is 32 bytes" (csekKeyBytes.size == 32)
  let plainRequest ← requireRequest (requestOf .put (fakeUrl "https" "/photos/cover.png")
    #[("x-ms-version", apiVersion), ("x-ms-blob-type", "BlockBlob"),
      ("Content-Length", toString body.size)] body)
  let keyRequest ← requireRequest (requestOf .put (fakeUrl "https" "/photos/cover.png")
    (#[("x-ms-version", apiVersion), ("x-ms-blob-type", "BlockBlob"),
      ("Content-Length", toString body.size)] ++ csekHeaders) body)
  match expectedAuth? plainRequest, expectedAuth? keyRequest with
  | .ok withoutKey, .ok withKey =>
      reporter.check "CSEK-PUT: the key fields change the signed Authorization"
        (withoutKey != withKey)
  | _, _ =>
      reporter.fail "CSEK-PUT: the key fields change the signed Authorization"
        "the expected Authorization from the existing signer was not produced"
  match Blob.Azure.Facade.CustomerProvidedKey.ofBytes csekKeyBytes with
  | .error _ =>
      reporter.fail "CSEK-PUT: the public constructor accepts a 32-byte key"
        "the constructor refused the synthetic key"
  | .ok key => do
      let options : Blob.Azure.Facade.PutBlobOptions := { customerProvidedKey := some key }
      let (result, log) := runFake (emptyLog 201) (Blob.Azure.Facade.putBlob
        (fakeClient "https") blob body options)
      match result with
      | .error _ =>
          reporter.fail "CSEK-PUT: Put Blob returns .ok ()" "the operation returned a failure"
      | .ok () => reporter.pass "CSEK-PUT: Put Blob returns .ok ()"
      reporter.checkEq "CSEK-PUT: one request" 1 log.requests.size
      match log.requests[0]? with
      | none => reporter.fail "CSEK-PUT: request record" "the fake recorded no request"
      | some request => do
          reporter.checkEq "CSEK-PUT: method" "PUT" request.method.toString
          reporter.checkEq "CSEK-PUT: scheme" "https" request.url.scheme
          reporter.checkEq "CSEK-PUT: target" "/photos/cover.png" request.url.path
          reporter.check "CSEK-PUT: the request body equals the supplied payload bytes"
            (request.body == body)
          reporter.check "CSEK-PUT: x-ms-encryption-key equals the derived base64 key"
            (request.header? "x-ms-encryption-key" == some csekBase64Key)
          reporter.check "CSEK-PUT: x-ms-encryption-key-sha256 equals the derived digest"
            (request.header? "x-ms-encryption-key-sha256" == some csekBase64Digest)
          reporter.check "CSEK-PUT: x-ms-encryption-algorithm equals AES256"
            (request.header? "x-ms-encryption-algorithm" == some "AES256")
          match expectedAuth? keyRequest with
          | .error _ =>
              reporter.fail "CSEK-PUT: Authorization matches the expected Authorization from the existing signer"
                "the expected Authorization from the existing signer was not produced"
          | .ok expected => do
              match request.header? "Authorization" with
              | some actual =>
                  reporter.check "CSEK-PUT: Authorization matches the expected Authorization from the existing signer"
                    (actual == expected)
              | none =>
                  reporter.fail "CSEK-PUT: Authorization matches the expected Authorization from the existing signer"
                    "the request carried no Authorization field"

/-- A `GET Blob` at an HTTPS endpoint with the same customer-provided AES-256 key carries the
same three headers, its Authorization covers them, and the returned bytes are the fake's
synthetic payload.
Why: an encrypted write is only readable when the read names the same key, and the caller must
get back exactly what was stored. -/
private def checkGetBlobCsek (reporter : Reporter) : IO Unit := do
  let blob := blobRef "photos" "cover.png"
  let plainRequest ← requireRequest (requestOf .get (fakeUrl "https" "/photos/cover.png")
    #[("x-ms-version", apiVersion)])
  let keyRequest ← requireRequest (requestOf .get (fakeUrl "https" "/photos/cover.png")
    (#[("x-ms-version", apiVersion)] ++ csekHeaders))
  match expectedAuth? plainRequest, expectedAuth? keyRequest with
  | .ok withoutKey, .ok withKey =>
      reporter.check "CSEK-GET: the key fields change the signed Authorization"
        (withoutKey != withKey)
  | _, _ =>
      reporter.fail "CSEK-GET: the key fields change the signed Authorization"
        "the expected Authorization from the existing signer was not produced"
  match Blob.Azure.Facade.CustomerProvidedKey.ofBytes csekKeyBytes with
  | .error _ =>
      reporter.fail "CSEK-GET: the public constructor accepts a 32-byte key"
        "the constructor refused the synthetic key"
  | .ok key => do
      let options : Blob.Azure.Facade.GetBlobOptions := { customerProvidedKey := some key }
      let (result, log) := runFake (emptyLog 200 csekPayload.toUTF8)
        (Blob.Azure.Facade.getBlob (fakeClient "https") blob options)
      match result with
      | .error _ =>
          reporter.fail "CSEK-GET: Get Blob returns a 200 result"
            "the operation returned a failure"
      | .ok value => do
          reporter.checkEq "CSEK-GET: status" 200 value.status.code
          let (piecesResult, afterDrain) := runFake log (drainFake value.stream #[])
          let _ := runFake afterDrain value.stream.close
          match piecesResult with
          | .error _ =>
              reporter.fail "CSEK-GET: stream yields the seeded payload" "the stream failed"
          | .ok pieces =>
              reporter.checkEq "CSEK-GET: stream yields the seeded payload" csekPayload
                (String.join pieces.toList)
      reporter.checkEq "CSEK-GET: one request" 1 log.requests.size
      match log.requests[0]? with
      | none => reporter.fail "CSEK-GET: request record" "the fake recorded no request"
      | some request => do
          reporter.checkEq "CSEK-GET: method" "GET" request.method.toString
          reporter.checkEq "CSEK-GET: scheme" "https" request.url.scheme
          reporter.checkEq "CSEK-GET: target" "/photos/cover.png" request.url.path
          reporter.check "CSEK-GET: x-ms-encryption-key equals the derived base64 key"
            (request.header? "x-ms-encryption-key" == some csekBase64Key)
          reporter.check "CSEK-GET: x-ms-encryption-key-sha256 equals the derived digest"
            (request.header? "x-ms-encryption-key-sha256" == some csekBase64Digest)
          reporter.check "CSEK-GET: x-ms-encryption-algorithm equals AES256"
            (request.header? "x-ms-encryption-algorithm" == some "AES256")
          match expectedAuth? keyRequest with
          | .error _ =>
              reporter.fail "CSEK-GET: Authorization matches the expected Authorization from the existing signer"
                "the expected Authorization from the existing signer was not produced"
          | .ok expected => do
              match request.header? "Authorization" with
              | some actual =>
                  reporter.check "CSEK-GET: Authorization matches the expected Authorization from the existing signer"
                    (actual == expected)
              | none =>
                  reporter.fail "CSEK-GET: Authorization matches the expected Authorization from the existing signer"
                    "the request carried no Authorization field"

/-- The key, its derived digest, and the signature stay out of the public key and options
`Repr` and out of the returned failure representation, while a same-run control shows each
marker is detectable in the input. The in-memory transport only triggers the failure; it makes
no socket call.
Why: key material is bearer material, so a key-bearing `Repr` or failure detail would expose
it. -/
private def checkCsekRedaction (reporter : Reporter) (fixtures : String) : IO Unit := do
  let errorBody ← IO.FS.readFile (fixtures ++ "/blob-not-found.xml")
  let rawMarker := withoutSpacing (reprStr csekKeyBytes.data)
  let rawTextMarker := csekKeyText
  let keyRequest ← requireRequest (requestOf .get (fakeUrl "https" "/photos/cover.png")
    (#[("x-ms-version", apiVersion)] ++ csekHeaders))
  let signature? :=
    match expectedAuth? keyRequest with
    | .ok value => authorizationSignature? value
    | .error _ => none
  let leakedBytes := withoutSpacing (reprStr (some csekKeyBytes.data))
  let leakedText := "the representation " ++ rawTextMarker ++ " renders the key"
  let leakedKeyHeader := "x-ms-encryption-key: " ++ csekBase64Key
  let leakedDigestHeader := "x-ms-encryption-key-sha256: " ++ csekBase64Digest
  let leakedAuthorization :=
    match expectedAuth? keyRequest with
    | .ok value => value
    | .error _ => ""
  reporter.check "CSEK-REDACT: the raw-octet detector finds the sentinel octets"
    (appears leakedBytes rawMarker)
  reporter.check "CSEK-REDACT: the raw-key-text detector finds the sentinel text"
    (appears leakedText rawTextMarker)
  reporter.check "CSEK-REDACT: the base64 detector finds the sentinel key text"
    (appears leakedKeyHeader csekBase64Key)
  reporter.check "CSEK-REDACT: the digest detector finds the sentinel digest text"
    (appears leakedDigestHeader csekBase64Digest)
  match signature? with
  | some signature =>
      reporter.check "CSEK-REDACT: the signature detector finds the rendered signature"
        (appears leakedAuthorization signature)
  | none =>
      reporter.fail "CSEK-REDACT: the signature detector finds the rendered signature"
        "the existing signer produced no signature"
  match Blob.Azure.Facade.CustomerProvidedKey.ofBytes csekKeyBytes with
  | .error _ =>
      reporter.fail "CSEK-REDACT: the public constructor accepts a 32-byte key"
        "the constructor refused the synthetic key"
  | .ok key => do
      let options : Blob.Azure.Facade.GetBlobOptions := { customerProvidedKey := some key }
      let putOptions : Blob.Azure.Facade.PutBlobOptions := { customerProvidedKey := some key }
      let keyRepr := reprStr key
      let optionsRepr := reprStr options
      let putOptionsRepr := reprStr putOptions
      reporter.check "CSEK-REDACT: key Repr omits the raw octets"
        (!appears (withoutSpacing keyRepr) rawMarker)
      reporter.check "CSEK-REDACT: key Repr omits the raw key text"
        (!appears keyRepr rawTextMarker)
      reporter.check "CSEK-REDACT: key Repr omits the base64 key"
        (!appears keyRepr csekBase64Key)
      reporter.check "CSEK-REDACT: key Repr omits the digest"
        (!appears keyRepr csekBase64Digest)
      reporter.check "CSEK-REDACT: GetBlobOptions Repr omits the raw octets"
        (!appears (withoutSpacing optionsRepr) rawMarker)
      reporter.check "CSEK-REDACT: GetBlobOptions Repr omits the raw key text"
        (!appears optionsRepr rawTextMarker)
      reporter.check "CSEK-REDACT: GetBlobOptions Repr omits the base64 key"
        (!appears optionsRepr csekBase64Key)
      reporter.check "CSEK-REDACT: GetBlobOptions Repr omits the digest"
        (!appears optionsRepr csekBase64Digest)
      reporter.check "CSEK-REDACT: PutBlobOptions Repr omits the raw octets"
        (!appears (withoutSpacing putOptionsRepr) rawMarker)
      reporter.check "CSEK-REDACT: PutBlobOptions Repr omits the raw key text"
        (!appears putOptionsRepr rawTextMarker)
      reporter.check "CSEK-REDACT: PutBlobOptions Repr omits the base64 key"
        (!appears putOptionsRepr csekBase64Key)
      reporter.check "CSEK-REDACT: PutBlobOptions Repr omits the digest"
        (!appears putOptionsRepr csekBase64Digest)
      match signature? with
      | some signature => do
          reporter.check "CSEK-REDACT: key Repr omits the signature"
            (!appears keyRepr signature)
          reporter.check "CSEK-REDACT: GetBlobOptions Repr omits the signature"
            (!appears optionsRepr signature)
          reporter.check "CSEK-REDACT: PutBlobOptions Repr omits the signature"
            (!appears putOptionsRepr signature)
      | none => pure ()
      let (result, log) := runFake (emptyLog 404 errorBody.toUTF8)
        (Blob.Azure.Facade.getBlob (fakeClient "https") (blobRef "photos" "cover.png") options)
      match result with
      | .error failure => do
          let failureRepr := reprStr failure
          reporter.check "CSEK-REDACT: failure Repr omits the raw octets"
            (!appears (withoutSpacing failureRepr) rawMarker)
          reporter.check "CSEK-REDACT: failure Repr omits the raw key text"
            (!appears failureRepr rawTextMarker)
          reporter.check "CSEK-REDACT: failure Repr omits the base64 key"
            (!appears failureRepr csekBase64Key)
          reporter.check "CSEK-REDACT: failure Repr omits the digest"
            (!appears failureRepr csekBase64Digest)
          match signature? with
          | some signature =>
              reporter.check "CSEK-REDACT: failure Repr omits the signature"
                (!appears failureRepr signature)
          | none => pure ()
      | .ok value => do
          reporter.fail "CSEK-REDACT: the provider refusal is a typed failure"
            "the operation succeeded"
          let (_, afterDrain) := runFake log (drainFake value.stream #[])
          let _ := runFake afterDrain value.stream.close
          pure ()

/-- A customer-provided key on a non-HTTPS endpoint is refused with the exact build failure
before any transport dispatch, while an unkeyed HTTP call still reaches the fake.
Why: Azure requires CSEK over HTTPS, and refusing before the transport is what keeps a key off
a plaintext request; the unkeyed call is the positive control that HTTP itself stays usable. -/
private def checkCsekNonHttps (reporter : Reporter) : IO Unit := do
  let body : ByteArray := "AZCE".toUTF8
  let blob := blobRef "photos" "cover.png"
  match Blob.Azure.Facade.CustomerProvidedKey.ofBytes csekKeyBytes with
  | .error _ =>
      reporter.fail "AZC6d: the public constructor accepts a 32-byte key"
        "the constructor refused the synthetic key"
  | .ok key => do
      let putOptions : Blob.Azure.Facade.PutBlobOptions := { customerProvidedKey := some key }
      let getOptions : Blob.Azure.Facade.GetBlobOptions := { customerProvidedKey := some key }
      let (putResult, putLog) := runFake (emptyLog 201) (Blob.Azure.Facade.putBlob
        (fakeClient "http") blob body putOptions)
      match putResult with
      | .error (.build detail) =>
          reporter.checkEq "AZC6d: CSEK PUT on http returns the exact HTTPS refusal"
            "customer-provided keys require HTTPS" detail
      | .error _ =>
          reporter.fail "AZC6d: CSEK PUT on http returns the exact HTTPS refusal"
            "the operation returned a different typed failure"
      | .ok () =>
          reporter.fail "AZC6d: CSEK PUT on http returns the exact HTTPS refusal"
            "the operation succeeded"
      reporter.checkEq "AZC6d: CSEK PUT on http dispatches zero requests"
        0 putLog.requests.size
      let (getResult, getLog) := runFake (emptyLog 200 "hello".toUTF8)
        (Blob.Azure.Facade.getBlob (fakeClient "ftp") blob getOptions)
      match getResult with
      | .error (.build detail) =>
          reporter.checkEq "AZC6d: CSEK GET on ftp returns the exact HTTPS refusal"
            "customer-provided keys require HTTPS" detail
      | .error _ =>
          reporter.fail "AZC6d: CSEK GET on ftp returns the exact HTTPS refusal"
            "the operation returned a different typed failure"
      | .ok value => do
          reporter.fail "AZC6d: CSEK GET on ftp returns the exact HTTPS refusal"
            "the operation succeeded"
          let (_, afterDrain) := runFake getLog (drainFake value.stream #[])
          let _ := runFake afterDrain value.stream.close
          pure ()
      reporter.checkEq "AZC6d: CSEK GET on ftp dispatches zero requests"
        0 getLog.requests.size
      let (plainResult, plainLog) := runFake (emptyLog 201)
        (Blob.Azure.Facade.putBlob (fakeClient "http") blob body)
      match plainResult with
      | .error _ =>
          reporter.fail "AZC6d: non-CSEK HTTP PUT succeeds" "the operation returned a failure"
      | .ok () => reporter.pass "AZC6d: non-CSEK HTTP PUT succeeds"
      reporter.checkEq "AZC6d: non-CSEK HTTP PUT reaches the fake once"
        1 plainLog.requests.size
      match plainLog.requests[0]? with
      | none =>
          reporter.fail "AZC6d: non-CSEK HTTP PUT request record"
            "the fake recorded no request"
      | some request =>
          reporter.checkEq "AZC6d: non-CSEK HTTP PUT scheme" "http" request.url.scheme

/-! ## CSEK — a keyed non-success returns status alone -/

/-- The provider Code a keyed refusal fixture answers with. A fixed, non-secret sentinel, so a
failure that republishes the provider document is detectable without printing it. -/
private def csekRefusalCode : String := "CsekProviderRefused"

/-- The provider document a keyed refusal answers with. Its Message names the customer-provided
key header and the Authorization the request actually carried, so the fake's response contains
the exact values a leaked failure would publish; the assertions that the returned failure
carries neither are therefore not vacuous. The document exists in memory only. -/
private def keyedRefusalBody (request : Http.Request) : ByteArray :=
  let keyValue :=
    match request.header? "x-ms-encryption-key" with
    | some value => value
    | none => ""
  let authorization :=
    match request.header? "Authorization" with
    | some value => value
    | none => ""
  ("<Error><Code>" ++ csekRefusalCode ++ "</Code><Message>the provider refused " ++
    keyValue ++ " " ++ authorization ++ "</Message></Error>").toUTF8

/-- A keyed non-success is exactly `.status status`, and the provider Code, the
customer-provided key header, and the Authorization the request carried are absent from the
returned failure and its `Repr`. The two detector controls prove each marker is present in the
response the fake actually delivered, so the absence is evidence rather than a marker the fake
never sent. Every detail is a fixed phrase; no captured value is printed. -/
private def checkKeyedRefusal (reporter : Reporter) (label : String)
    (result : Except Blob.Azure.Facade.Failure Unit) (expectedStatus : Nat)
    (request? : Option Http.Request) (delivered? : Option ByteArray) : IO Unit := do
  let keyValue? := request?.bind fun request => request.header? "x-ms-encryption-key"
  let authorization? := request?.bind fun request => request.header? "Authorization"
  let deliveredText :=
    match delivered? with
    | some body => String.fromUTF8? body |>.getD ""
    | none => ""
  reporter.check s!"{label}: the fake response carries the key header the request sent"
    (match keyValue? with
      | some value => appears deliveredText value
      | none => false)
  reporter.check s!"{label}: the fake response carries the Authorization the request sent"
    (match authorization? with
      | some value => appears deliveredText value
      | none => false)
  match result with
  | .error failure => do
      match failure with
      | .status received => reporter.checkEq s!"{label}: exact status" expectedStatus received.code
      | .service _ response => do
          reporter.fail s!"{label}: the failure is exactly .status"
            "the operation returned the decoded provider error"
          reporter.check s!"{label}: the provider Message carries no key header"
            (match keyValue? with
              | some value => !appears response.message value
              | none => false)
          reporter.check s!"{label}: the provider Message carries no Authorization"
            (match authorization? with
              | some value => !appears response.message value
              | none => false)
      | _ => reporter.fail s!"{label}: the failure is exactly .status"
               "the operation returned a different typed failure"
      let failureRepr := reprStr failure
      reporter.check s!"{label}: the failure carries no provider Code"
        (!appears failureRepr csekRefusalCode)
      reporter.check s!"{label}: the failure carries no key header"
        (match keyValue? with
          | some value => !appears failureRepr value
          | none => false)
      reporter.check s!"{label}: the failure carries no Authorization"
        (match authorization? with
          | some value => !appears failureRepr value
          | none => false)
  | .ok () =>
      reporter.fail s!"{label}: the failure is exactly .status" "the operation succeeded"

/-- A `PUT Blob` that carries a customer-provided key and receives a provider refusal returns
status alone. The fake answers with a document whose Message echoes the key header and the
Authorization the operation actually sent, and the case checks a request was recorded, so the
failure representation is compared against values the response demonstrably carried.
Why: a key is bearer material, and a provider document echoed onto a failure would republish the
key and the signature that authenticates the account. -/
private def checkPutBlobCsekRefusal (reporter : Reporter) : IO Unit := do
  let body : ByteArray := csekPayload.toUTF8
  match Blob.Azure.Facade.CustomerProvidedKey.ofBytes csekKeyBytes with
  | .error _ =>
      reporter.fail "CSEK-PUT-REFUSAL: the public constructor accepts a 32-byte key"
        "the constructor refused the synthetic key"
  | .ok key => do
      let options : Blob.Azure.Facade.PutBlobOptions := { customerProvidedKey := some key }
      let (result, log) := runFake
        ({ status := 409, echo := some keyedRefusalBody } : RequestLog)
        (Blob.Azure.Facade.putBlob (fakeClient "https") (blobRef "photos" "cover.png") body
          options)
      reporter.checkEq "CSEK-PUT-REFUSAL: one request" 1 log.requests.size
      checkKeyedRefusal reporter "CSEK-PUT-REFUSAL" result 409 log.requests[0]? log.delivered

/-- A `GET Blob` that carries a customer-provided key and receives a provider refusal returns
status alone, and the refusal body never reaches the caller.
Why: the read path decodes a provider error document, so a keyed refusal there is the one place
a provider Message could travel back to the caller. -/
private def checkGetBlobCsekRefusal (reporter : Reporter) : IO Unit := do
  match Blob.Azure.Facade.CustomerProvidedKey.ofBytes csekKeyBytes with
  | .error _ =>
      reporter.fail "CSEK-GET-REFUSAL: the public constructor accepts a 32-byte key"
        "the constructor refused the synthetic key"
  | .ok key => do
      let options : Blob.Azure.Facade.GetBlobOptions := { customerProvidedKey := some key }
      let (result, log) := runFake
        ({ status := 404, echo := some keyedRefusalBody } : RequestLog)
        (Blob.Azure.Facade.getBlob (fakeClient "https") (blobRef "photos" "cover.png") options)
      reporter.checkEq "CSEK-GET-REFUSAL: one request" 1 log.requests.size
      match result with
      | .error failure =>
          checkKeyedRefusal reporter "CSEK-GET-REFUSAL" (.error failure) 404
            log.requests[0]? log.delivered
      | .ok value => do
          let (_, afterDrain) := runFake log (drainFake value.stream #[])
          let _ := runFake afterDrain value.stream.close
          checkKeyedRefusal reporter "CSEK-GET-REFUSAL" (.ok ()) 404
            log.requests[0]? log.delivered

/-- A non-success response to a request that carries no customer-provided key still decodes the
provider's Code and Message, so the status-only answer is scoped to keyed requests rather than
replacing ordinary error parsing.
Why: a redaction that also hid ordinary failures would cost every caller the provider's
diagnosis. -/
private def checkCsekNoKeyControl (reporter : Reporter) (fixtures : String) : IO Unit := do
  let errorBody ← IO.FS.readFile (fixtures ++ "/blob-not-found.xml")
  let (result, log) := runFake (emptyLog 404 errorBody.toUTF8)
    (Blob.Azure.Facade.getBlob (fakeClient "https") (blobRef "photos" "cover.png"))
  match result with
  | .error (.service status response) => do
      reporter.checkEq "CSEK-NOKEY: status" 404 status.code
      reporter.checkEq "CSEK-NOKEY: provider Code" "BlobNotFound" response.code
      reporter.checkEq "CSEK-NOKEY: provider Message" "Blob fixture says missing." response.message
  | .error _ =>
      reporter.fail "CSEK-NOKEY: the detailed provider failure"
        "the failure was not a decoded service response"
  | .ok value => do
      reporter.fail "CSEK-NOKEY: the detailed provider failure" "the operation succeeded"
      let (_, afterDrain) := runFake log (drainFake value.stream #[])
      let _ := runFake afterDrain value.stream.close
  reporter.checkEq "CSEK-NOKEY: one request" 1 log.requests.size
  match log.requests[0]? with
  | none => reporter.fail "CSEK-NOKEY: request record" "the fake recorded no request"
  | some request =>
      reporter.check "CSEK-NOKEY: the request carries no customer-provided key header"
        (request.header? "x-ms-encryption-key").isNone

/-- The fixed synthetic detail the drain fake reports. A non-secret sentinel: a case asserts it
is present in the synthetic error and absent from a status-only result without printing it. -/
private def drainFailureDetail : String := "drain-failure-sentinel"

/-- A keyed `GET Blob` that receives a non-success head and then a body stream that fails while
draining answers with exactly the status alone: the received status is authoritative, the fixed
drain detail is absent from the returned failure and its `Repr`, and the stream is still
closed. A keyless call over the same fake is the positive control: its transport failure and the
same detail still reach the caller, and its stream is closed too.
Why: once the response head is received, a body-stream diagnostic is arbitrary runtime detail
that the keyed status-only boundary must not publish, while an unkeyed caller still needs it. -/
private def checkCsekDrainFailure (reporter : Reporter) : IO Unit := do
  let drainError : TransportError := .failed drainFailureDetail
  reporter.check "CSEK-DRAIN: the synthetic drain error carries the fixed detail"
    (appears (reprStr drainError) drainFailureDetail)
  match Blob.Azure.Facade.CustomerProvidedKey.ofBytes csekKeyBytes with
  | .error _ =>
      reporter.fail "CSEK-DRAIN: the public constructor accepts a 32-byte key"
        "the constructor refused the synthetic key"
  | .ok key => do
      let options : Blob.Azure.Facade.GetBlobOptions := { customerProvidedKey := some key }
      let (result, log) := runFake
        ({ status := 409, drainError := some drainError } : RequestLog)
        (Blob.Azure.Facade.getBlob (fakeClient "https") (blobRef "photos" "cover.png") options)
      reporter.checkEq "CSEK-DRAIN: one keyed request" 1 log.requests.size
      reporter.check "CSEK-DRAIN: the keyed request carries the key supplied through the public option"
        ((log.requests[0]?).bind (fun request => request.header? "x-ms-encryption-key")
          == some csekBase64Key)
      match result with
      | .error failure => do
          match failure with
          | .status received => reporter.checkEq "CSEK-DRAIN: exact status" 409 received.code
          | _ =>
              reporter.fail "CSEK-DRAIN: the failure is exactly .status"
                "the operation returned a different typed failure"
          reporter.check "CSEK-DRAIN: the failure Repr omits the drain detail"
            (!appears (reprStr failure) drainFailureDetail)
      | .ok _ =>
          reporter.fail "CSEK-DRAIN: the failure is exactly .status" "the operation succeeded"
      reporter.checkEq "CSEK-DRAIN: the keyed stream closes once" 1 log.closed
      let (keyless, keylessLog) := runFake
        ({ status := 409, drainError := some drainError } : RequestLog)
        (Blob.Azure.Facade.getBlob (fakeClient "https") (blobRef "photos" "cover.png"))
      reporter.checkEq "CSEK-DRAIN: one keyless request" 1 keylessLog.requests.size
      match keyless with
      | .error (.transport (.failed detail)) => do
          reporter.pass "CSEK-DRAIN: keyless keeps the transport failure"
          reporter.check "CSEK-DRAIN: keyless keeps the transport detail"
            (detail == drainFailureDetail)
      | .error _ =>
          reporter.fail "CSEK-DRAIN: keyless keeps the transport failure"
            "the operation returned a different typed failure"
      | .ok _ =>
          reporter.fail "CSEK-DRAIN: keyless keeps the transport failure"
            "the operation succeeded"
      reporter.checkEq "CSEK-DRAIN: the keyless stream closes once" 1 keylessLog.closed

private def checkCapabilities (reporter : Reporter) : IO Unit := do
  let expected : Blob.Azure.Client.Capabilities :=
    { putBlob := true, getBlob := true, headBlob := true, deleteBlob := true,
      uploadBlocks := true, createContainer := true, listContainers := true,
      deleteContainer := true, listBuckets := false, sharedKey := true,
      serviceSas := true, containerServiceSas := false, sharedKeyLite := false,
      accountSas := false, userDelegationSas := false, bearer := false }
  reporter.check "AZC7a: capabilities match operations and refusals"
    (Blob.Azure.Client.capabilities == expected)

/-! ## Entry point -/

def run (args : List String) : IO UInt32 := do
  let executable ←
    match args.head? with
    | some path => pure path
    | none => throw (IO.userError
      "usage: blob-azure-contract <compiled peer> <capture-directory> <fixture-directory>")
  let captureDir ←
    match args.drop 1 |>.head? with
    | some path => pure path
    | none => throw (IO.userError
      "usage: blob-azure-contract <compiled peer> <capture-directory> <fixture-directory>")
  let fixtures ←
    match args.drop 2 |>.head? with
    | some path => pure path
    | none => throw (IO.userError
      "usage: blob-azure-contract <compiled peer> <capture-directory> <fixture-directory>")
  let reporter ← Reporter.new
  checkCaptureDetectorControl reporter
  checkSasRoundTrip reporter
  checkPutBlob reporter executable captureDir fixtures
  checkGetBlob reporter executable captureDir fixtures
  checkPutBlobCsek reporter
  checkGetBlobCsek reporter
  checkHeadBlob reporter executable captureDir fixtures
  checkDeleteBlob reporter executable captureDir fixtures
  checkDeleteBlobNotFound reporter executable captureDir fixtures
  checkDeleteBlobNotFoundEmpty reporter executable captureDir fixtures
  checkCreateOnlyPut reporter executable captureDir fixtures
  checkMatchesPut reporter executable captureDir fixtures
  checkGetVersion reporter executable captureDir fixtures
  checkHeadVersion reporter executable captureDir fixtures
  checkPutVersionChains reporter executable captureDir fixtures
  checkConditionalPutLostRace reporter executable captureDir fixtures
    "AZP6" "error-412-empty" 412 .conflict
  checkConditionalPutLostRace reporter executable captureDir fixtures
    "AZP7" "error-409-empty" 409 .conflict
  checkConditionalPutLostRace reporter executable captureDir fixtures
    "AZP8" "error-404-empty" 404 .notFound
  checkIncompatibleTokenRefused reporter executable captureDir fixtures
  checkGatedGet reporter executable captureDir fixtures
  checkUploadBlocks reporter executable captureDir fixtures
  checkCreateContainer reporter executable captureDir fixtures
  checkListContainers reporter executable captureDir fixtures
  checkDeleteContainer reporter executable captureDir fixtures
  checkServiceError reporter executable captureDir fixtures
  checkTransportFailure reporter executable captureDir fixtures
  checkUnsupportedAuth reporter executable captureDir fixtures
  checkListBuckets reporter executable captureDir fixtures
  checkBufferedSasRedaction reporter executable captureDir fixtures
  checkStreamedSasRedaction reporter executable captureDir fixtures
  checkSasGetSuccess reporter executable captureDir fixtures
  checkAmbiguousSas reporter executable captureDir fixtures
  checkUnexpectedRoot reporter executable captureDir fixtures
  checkSasTransport reporter executable captureDir fixtures
  checkBoundedDrain reporter executable captureDir fixtures
  checkInvalidSasTarget reporter executable captureDir fixtures
  checkRawQuerySasPresence reporter executable captureDir fixtures
  checkUtf16SasError reporter executable captureDir fixtures
  checkCsekRedaction reporter fixtures
  checkCsekNonHttps reporter
  checkPutBlobCsekRefusal reporter
  checkGetBlobCsekRefusal reporter
  checkCsekNoKeyControl reporter fixtures
  checkCsekDrainFailure reporter
  checkCapabilities reporter
  let failures ← reporter.failures.get
  let total ← reporter.total.get
  if failures == 0 then
    IO.println s!"{total} checks passed"
    pure 0
  else do
    IO.println s!"{failures} of {total} checks failed"
    pure 1

end BlobAzureContract

def main (args : List String) : IO UInt32 :=
  BlobAzureContract.run args
