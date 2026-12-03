/-
  The public-route contract for `Blob.Azure.Auth`.

  A downstream consumer imports the module root and reaches the signer only through its exported
  functions and explicit wire accessors. Each case below invokes one exported function on fixed
  values: no case reads a clock, opens a socket, or contacts Azure. The program prints one
  `PASS`/`FAIL` line per assertion and exits nonzero on a mismatch.

  The published strings are Microsoft's; their signatures are reference only because Microsoft
  does not publish the key. Each signature case therefore signs the exact published string with
  the published Azurite emulator key and asserts the base64 result. The key is test material and
  no failure line prints it, a signature, an error string, or a caller-controlled header value.
-/
import Lean
import Blob.Azure.Auth

open Blob.Azure
open Lean Elab Command

namespace BlobAzureAuthContract

/-! ## Compile-time opacity probe

`SecretKey`, `Signature`, and `SignedRequest` are public route types: their payloads must not be
reachable by a downstream `cases`/projection. Each probe elaborates a throwaway `example` that
tries to extract the payload at its wire type with an anonymous `cases` followed by
`assumption`: a public structure exposes its fields to that match, while a genuinely opaque type
rejects `cases` because it is not inductive. Naming no constructor and no field keeps the probe
from tripping over a private name instead of testing opacity. The elaboration diagnostics are
discarded and only a labelled result is printed, so no key, signature, or request value is ever
rendered.

The ordinary contract build reports a reachable payload as a warning and goes on to the runtime
assertions. The focused gate sets `AZURE_AUTH_OPACITY_STRICT=1`, which promotes a reachable
payload to an error, so the compiler's nonzero status is the gate. A missing public type or an
unrelated compiler diagnostic is always a setup error, never a pass. -/

/-- An opaque stand-in whose payload `cases` can never expose. It is the probe's positive control:
the expected-diagnostic admission must recognise a genuine rejection in the same run. -/
opaque OpaqueStandIn : Type

/-- How one extraction attempt was classified. -/
private inductive OpacityOutcome where
  | rejected
  | compiled
  | setup

/-- Elaborate one extraction attempt and report only whether the compiler rejected it with the
expected opacity diagnostic. A missing type or an unrelated compiler diagnostic is a setup
failure. Under `strict`, a reachable payload is an error instead of a warning. -/
private def probePayloadOpacity (strict : Bool) (label : String) (typeName : Name)
    (snippet : Syntax) : CommandElabM OpacityOutcome := do
  let env ← getEnv
  if env.find? typeName |>.isNone then
    logError m!"SETUP opacity probe {label}: the public type is missing"
    return .setup
  let saved ← get
  let (threw, thrown) ←
    try
      elabCommand snippet
      pure (false, "")
    catch error => do
      let text ← (Exception.toMessageData error).toString
      pure (true, text)
  let messages := (← get).messages
  let mut diagnostics : List String := []
  for message in messages.toList.drop saved.messages.toList.length do
    if message.severity == .error then
      diagnostics := diagnostics ++ [← message.toString]
  if !thrown.isEmpty then
    diagnostics := diagnostics ++ [thrown]
  modify fun state => { state with messages := saved.messages }
  if diagnostics.any fun text => text.contains "is not an inductive type" then
    logInfo m!"PASS opacity probe {label}: payload extraction is rejected"
    return .rejected
  else if diagnostics.isEmpty && !threw then
    if strict then
      logError m!"FAIL opacity probe {label}: payload extraction compiled"
    else
      logWarning m!"FAIL opacity probe {label}: payload extraction compiled"
    return .compiled
  else
    logError m!"SETUP opacity probe {label}: unexpected compiler diagnostic"
    return .setup

run_cmd do
  let strict := (← liftIO (IO.getEnv "AZURE_AUTH_OPACITY_STRICT")) == some "1"
  let control ← liftIO (IO.getEnv "AZURE_AUTH_OPACITY_CONTROL")
  let opaqueSnippet ← `(command| example (value : OpaqueStandIn) : True := by
    cases value
    assumption)
  if control == some "missing-type" then
    let absentType : Name :=
      Name.str (Name.str (Name.str (Name.str .anonymous "Blob") "Azure") "Auth")
        "AbsentPublicRoute"
    let snippet ← `(command| example (value : Blob.Azure.Auth.AbsentPublicRoute) : True := by
      cases value
      assumption)
    let _ ← probePayloadOpacity true "missing-type-control" absentType snippet
  else if control == some "unrelated-error" then
    let snippet ← `(command| example : (1 : Nat) = 2 := rfl)
    let _ ← probePayloadOpacity true "unrelated-error-control" ``Nat snippet
  else
    if control == some "opaque" then
      let _ ← probePayloadOpacity true "opaque-standin-control" ``OpaqueStandIn opaqueSnippet
    else
      let secretKeySnippet ←
        `(command| example (value : Blob.Azure.Auth.SecretKey) : ByteArray := by
          cases value
          assumption)
      let _ ← probePayloadOpacity strict "SecretKey"
        ``Blob.Azure.Auth.SecretKey secretKeySnippet
      let signatureSnippet ←
        `(command| example (value : Blob.Azure.Auth.Signature) : String := by
          cases value
          assumption)
      let _ ← probePayloadOpacity strict "Signature"
        ``Blob.Azure.Auth.Signature signatureSnippet
      let signedRequestSnippet ←
        `(command| example (value : Blob.Azure.Auth.SignedRequest) : Http.Request := by
          cases value
          assumption)
      let _ ← probePayloadOpacity strict "SignedRequest"
        ``Blob.Azure.Auth.SignedRequest signedRequestSnippet
      let _ ← probePayloadOpacity strict "opaque-standin-control"
        ``OpaqueStandIn opaqueSnippet

/-! ## The fixed fixture -/

/-- The published Azurite emulator key, base64-decoded. It is a test key only. -/
def azuriteAccountKey : ByteArray :=
  ByteArray.mk #[
    0x11, 0xbc, 0xbc, 0xbd, 0xd3, 0x34, 0xdb, 0x13,
    0x4e, 0x72, 0xa1, 0x65, 0xa9, 0x4c, 0x09, 0x3c,
    0xb9, 0x66, 0x12, 0xd9, 0x42, 0x0d, 0x72, 0x75,
    0x39, 0x4c, 0xc5, 0x4f, 0x9d, 0x2e, 0x49, 0x16,
    0x7a, 0x20, 0x5b, 0x2e, 0x16, 0xad, 0x94, 0x54,
    0x4a, 0xc2, 0xcf, 0x82, 0x3a, 0xb6, 0xaf, 0xca,
    0xd5, 0x26, 0x45, 0x3d, 0x33, 0xad, 0xaf, 0xf2,
    0x81, 0x1c, 0x17, 0xa4, 0xb2, 0x81, 0x8c, 0x1b
  ]

def accountName : String := "myaccount"

def credentials : Auth.Credentials :=
  { accountName, accountKey := Auth.SecretKey.ofBytes azuriteAccountKey }

/-- `Fri, 26 Jun 2015 23:39:12 GMT`, the published example's fixed request time. -/
def sharedEpochSeconds : Nat := 1435361952

def duplicateAlpha : String := "fixture-marker-alpha"
def duplicateBeta : String := "fixture-marker-beta"

/-! ## The exact published strings -/

def az1Expected : String :=
  String.intercalate "\n" [
    "GET", "", "", "", "", "", "", "", "", "", "", "",
    "x-ms-date:Fri, 26 Jun 2015 23:39:12 GMT",
    "x-ms-version:2015-02-21",
    "/myaccount/mycontainer",
    "comp:metadata",
    "restype:container",
    "timeout:20"
  ]

def az3Expected : String :=
  String.intercalate "\n" [
    "r", "2009-02-09", "2009-02-10",
    "/myaccount/pictures", "YWJjZGVmZw==", "2012-02-12"
  ]

def az7Expected : String :=
  String.intercalate "\n" [
    "PUT", "", "", "", "", "", "", "", "", "", "", "",
    "x-ms-date:Fri, 26 Jun 2015 23:39:12 GMT",
    "x-ms-version:2015-02-21",
    "/myaccount/mycontainer",
    "restype:container",
    "timeout:30"
  ]

def az8Expected : String :=
  String.intercalate "\n" [
    "PUT", "", "", "0", "", "", "", "", "", "", "", "",
    "x-ms-date:Fri, 26 Jun 2015 23:39:12 GMT",
    "x-ms-version:2014-02-14",
    "/myaccount/mycontainer",
    "restype:container",
    "timeout:30"
  ]

/-! ## Known-key signatures over the exact strings above -/

def az2Date : String := "Fri, 26 Jun 2015 23:39:12 GMT"
def az2Signature : String := "1u9lui2jDxj0+fpbHjQ5m5NnastJRSYM+PSmfi8TXx4="
/-- The whole Authorization field binds the account name to the signature field. -/
def az2Authorization : String := "SharedKey " ++ accountName ++ ":" ++ az2Signature
def az4Signature : String := "k3gmY4DHB1MIDV7twX0Qsuok4QAd9sVwASo2vGalUeA="
def az7Signature : String := "xGXG0xDZ4LffNUrgvdRqISw8BZe4MJz8EbGZmcCE038="
def az8Signature : String := "7JJ/LiI9u1vDLsJ4UgrHjPFQ7IpXmK7/BpVNtb+MoFA="

/-! ## Reporting -/

/-- Substring test over text. -/
private def contains (text needle : String) : Bool :=
  (text.splitOn needle).length > 1

structure Reporter where
  failures : IO.Ref Nat
  total : IO.Ref Nat

namespace Reporter

def new : IO Reporter := do
  pure { failures := ← IO.mkRef 0, total := ← IO.mkRef 0 }

def pass (reporter : Reporter) (label : String) : IO Unit := do
  reporter.total.modify (· + 1)
  IO.println s!"PASS {label}"

def fail (reporter : Reporter) (label reason : String) : IO Unit := do
  reporter.total.modify (· + 1)
  reporter.failures.modify (· + 1)
  IO.println s!"FAIL {label}: {reason}"

def checkText (reporter : Reporter) (label expected actual : String) : IO Unit :=
  if expected == actual then reporter.pass label
  else reporter.fail label "expected text does not match"

def checkTexts (reporter : Reporter) (label : String)
    (expected actual : Array String) : IO Unit :=
  if expected == actual then reporter.pass label
  else reporter.fail label "expected fields do not match"

def checkNat (reporter : Reporter) (label : String) (expected actual : Nat) : IO Unit :=
  if expected == actual then reporter.pass label
  else reporter.fail label "expected number does not match"

def checkPresent (reporter : Reporter) (label needle haystack : String) : IO Unit :=
  if contains haystack needle then reporter.pass label
  else reporter.fail label "the positive-control marker is absent"

def checkAbsent (reporter : Reporter) (label needle haystack : String) : IO Unit :=
  if contains haystack needle then
    reporter.fail label "a private value appears in the rendered result"
  else reporter.pass label

/-- A one-string result compared as text. An error is an assertion failure of the same case. -/
def checkResult (reporter : Reporter) (label expected : String)
    (actual : Except String String) : IO Unit :=
  match actual with
  | .ok text => reporter.checkText label expected text
  | .error _ => reporter.fail label "unexpected error result"

end Reporter

/-! ## Request fixtures -/

private def headerIO (name value : String) : IO Http.Header :=
  match Http.Header.of? name value with
  | .ok header => pure header
  | .error _ => throw (IO.userError s!"invalid fixture header {name}")

private def requestIO (method : Http.Method) (path : String)
    (query : Array (String × String))
    (headers : Array (String × String)) : IO Http.Request := do
  let mut built : Array Http.Header := #[]
  for pair in headers do
    built := built.push (← headerIO pair.1 pair.2)
  pure { method
         url := { scheme := "https"
                  host := "myaccount.blob.core.windows.net"
                  path
                  query := .params query }
         headers := built }

private def headerValue? (request : Http.Request) (name : String) : Option String :=
  request.headers.findSome? fun header =>
    if header.nameEq name then some header.value else none

private def headerValues (request : Http.Request) (name : String) : Array String :=
  request.headers.filterMap fun header =>
    if header.nameEq name then some header.value else none

private def getBlobRequest : IO Http.Request :=
  requestIO .get "/mycontainer"
    #[("comp", "metadata"), ("restype", "container"), ("timeout", "20")]
    #[("x-ms-version", "2015-02-21")]

private def serviceSasInput : Auth.ServiceSasInput :=
  { credentials
    signedPermissions := "r"
    signedStart := "2009-02-09"
    signedExpiry := "2009-02-10"
    canonicalizedResource := "/myaccount/pictures"
    signedIdentifier := "YWJjZGVmZw=="
    signedVersion := "2012-02-12" }

/-- The Authorization field of a signed request. -/
private def authorization? (signed : Auth.SignedRequest) : Option String :=
  headerValue? signed.toHttpRequest "Authorization"

/-- Assert one header of the signed request as the exact field value. -/
private def checkSignedHeader (reporter : Reporter) (label expected : String)
    (signed : Auth.SignedRequest) (name : String) : IO Unit :=
  match headerValue? signed.toHttpRequest name with
  | none => reporter.fail label "the signed request has no such header"
  | some actual => reporter.checkText label expected actual

/-- The signature field of `SharedKey <account>:<signature>`. The account name is a caller
input, so only the bound signature field is asserted. -/
private def signatureField? (authorization : String) : Option String :=
  match authorization.splitOn ":" with
  | [_prefix, signature] => some signature
  | _ => none

private def checkAuthorization (reporter : Reporter) (label expectedSignature : String)
    (signed : Except String Auth.SignedRequest) : IO Unit :=
  match signed with
  | .error _ => reporter.fail label "unexpected error result"
  | .ok value =>
      match authorization? value with
      | none => reporter.fail label "the signed request has no Authorization header"
      | some authorization =>
          match signatureField? authorization with
          | none => reporter.fail label "the Authorization header has no signature field"
          | some signature => reporter.checkText label expectedSignature signature

/-- A distinctive slice of the key's decimal rendering. It contains no newline, so it is
detectable in both a raw value rendering and a rendering embedded in a quoted string. -/
private def keyMarker : String :=
  String.intercalate ", " ((azuriteAccountKey.toList.drop 2).take 4 |>.map toString)

/-- A witness whose derived representation carries the key marker, proving the detector works. -/
private structure Leaky where
  value : String
deriving Repr

/-! ## AZ1 — Published Shared Key string-to-sign -/

private def checkAz1 (reporter : Reporter) : IO Unit := do
  let request ← getBlobRequest
  reporter.checkResult "AZ1 exact 144-byte Shared Key string-to-sign" az1Expected
    (Auth.sharedKeyStringToSign
      { request, credentials, epochSeconds := sharedEpochSeconds })

/-! ## AZ2 — Shared Key signature -/

private def checkAz2 (reporter : Reporter) : IO Unit := do
  let request ← getBlobRequest
  match Auth.signSharedKey
      { request, credentials, epochSeconds := sharedEpochSeconds } with
  | .error _ =>
      reporter.fail "AZ2 exact Authorization header" "unexpected error result"
  | .ok signed => do
      checkSignedHeader reporter "AZ2 x-ms-date header" az2Date signed "x-ms-date"
      checkSignedHeader reporter "AZ2 exact Authorization header" az2Authorization signed
        "Authorization"
      match authorization? signed with
      | none => pure ()
      | some authorization =>
          reporter.checkPresent "AZ2 signature marker control" az2Signature authorization
      reporter.checkAbsent "AZ2 SignedRequest Repr omits the signature" az2Signature (reprStr signed)
      reporter.checkAbsent "AZ2 SignedRequest Repr omits the key" keyMarker (reprStr signed)

/-! ## AZ3 — Published service-SAS string-to-sign -/

private def checkAz3 (reporter : Reporter) : IO Unit :=
  reporter.checkResult "AZ3 exact 67-byte service-SAS string-to-sign" az3Expected
    (Auth.serviceSasStringToSign serviceSasInput)

/-! ## AZ4 — Service-SAS signature -/

private def checkAz4 (reporter : Reporter) : IO Unit :=
  match Auth.serviceSasSignature serviceSasInput with
  | .error _ => reporter.fail "AZ4 Azurite-key service-SAS signature" "unexpected error result"
  | .ok signature => do
      reporter.checkText "AZ4 Azurite-key service-SAS signature" az4Signature signature.toBase64
      reporter.checkPresent "AZ4 signature marker control" az4Signature signature.toBase64
      reporter.checkAbsent "AZ4 Signature Repr omits the signature" az4Signature (reprStr signature)

/-! ## AZ5 — Duplicate canonicalized header -/

private def checkAz5 (reporter : Reporter) : IO Unit := do
  let request ← requestIO .get "/mycontainer" #[]
    #[("x-ms-version", "2015-02-21"),
      ("x-ms-meta-name", duplicateAlpha),
      ("x-ms-meta-name", duplicateBeta)]
  reporter.checkTexts "AZ5 positive control: both x-ms-meta-name values are present"
    #[duplicateAlpha, duplicateBeta] (headerValues request "x-ms-meta-name")
  match Auth.sharedKeyStringToSign
      { request, credentials, epochSeconds := sharedEpochSeconds } with
  | .ok _ =>
      reporter.fail "AZ5 repeated signed x-ms header is refused" "expected the generic duplicate-header error"
  | .error message => do
      reporter.checkText "AZ5 repeated signed x-ms header is refused" "duplicate signed header" message
      reporter.checkPresent "AZ5 first value marker is detectable" duplicateAlpha
        ("positive-control:" ++ duplicateAlpha)
      reporter.checkAbsent "AZ5 duplicate error omits the first header value" duplicateAlpha message
      reporter.checkPresent "AZ5 second value marker is detectable" duplicateBeta
        ("positive-control:" ++ duplicateBeta)
      reporter.checkAbsent "AZ5 duplicate error omits the second header value" duplicateBeta message

/-! ## AZ6 — Duplicate signed standard header -/

private def checkAz6 (reporter : Reporter) : IO Unit := do
  let request ← requestIO .get "/mycontainer" #[]
    #[("x-ms-version", "2015-02-21"),
      ("Content-Type", "text/plain"),
      ("Content-Type", "application/octet-stream")]
  reporter.checkTexts "AZ6 positive control: both Content-Type values are present"
    #["text/plain", "application/octet-stream"] (headerValues request "Content-Type")
  match Auth.sharedKeyStringToSign
      { request, credentials, epochSeconds := sharedEpochSeconds } with
  | .ok _ =>
      reporter.fail "AZ6 repeated signed Content-Type is refused" "expected the generic duplicate-header error"
  | .error message => do
      reporter.checkText "AZ6 repeated signed Content-Type is refused" "duplicate signed header" message
      reporter.checkPresent "AZ6 first value marker is detectable" "text/plain"
        ("positive-control:" ++ "text/plain")
      reporter.checkAbsent "AZ6 duplicate error omits the first header value" "text/plain" message
      reporter.checkPresent "AZ6 second value marker is detectable" "application/octet-stream"
        ("positive-control:" ++ "application/octet-stream")
      reporter.checkAbsent "AZ6 duplicate error omits the second header value" "application/octet-stream" message

/-! ## AZ7 — Modern zero-length PUT -/

private def checkAz7 (reporter : Reporter) : IO Unit := do
  let request ← requestIO .put "/mycontainer"
    #[("restype", "container"), ("timeout", "30")]
    #[("x-ms-version", "2015-02-21")]
  let input : Auth.SharedKeyInput :=
    { request, credentials, epochSeconds := sharedEpochSeconds }
  reporter.checkResult "AZ7 exact modern zero-length string-to-sign" az7Expected
    (Auth.sharedKeyStringToSign input)
  checkAuthorization reporter "AZ7 modern zero-length Azurite-key signature" az7Signature
    (Auth.signSharedKey input)

/-! ## AZ8 — Legacy zero-length PUT -/

private def checkAz8 (reporter : Reporter) : IO Unit := do
  let request ← requestIO .put "/mycontainer"
    #[("restype", "container"), ("timeout", "30")]
    #[("x-ms-version", "2014-02-14")]
  let input : Auth.SharedKeyInput :=
    { request, credentials, epochSeconds := sharedEpochSeconds }
  reporter.checkResult "AZ8 exact legacy zero-length string-to-sign" az8Expected
    (Auth.sharedKeyStringToSign input)
  checkAuthorization reporter "AZ8 legacy zero-length Azurite-key signature" az8Signature
    (Auth.signSharedKey input)

/-! ## AZ9 — Credential and diagnostic secrecy -/

private def checkAz9 (reporter : Reporter) : IO Unit := do
  let request ← getBlobRequest
  let sharedInput : Auth.SharedKeyInput :=
    { request, credentials, epochSeconds := sharedEpochSeconds }
  let leaky : Leaky := { value := keyMarker }
  reporter.checkPresent "AZ9 key marker control" keyMarker (reprStr leaky)
  let leakySharedSignature : Leaky := { value := az2Signature }
  reporter.checkPresent "AZ9 Shared Key signature marker control" az2Signature
    (reprStr leakySharedSignature)
  let leakySasSignature : Leaky := { value := az4Signature }
  reporter.checkPresent "AZ9 service-SAS signature marker control" az4Signature
    (reprStr leakySasSignature)
  let secretKey := Auth.SecretKey.ofBytes azuriteAccountKey
  reporter.checkAbsent "AZ9 SecretKey Repr omits the key" keyMarker (reprStr secretKey)
  reporter.checkAbsent "AZ9 Credentials Repr omits the key" keyMarker (reprStr credentials)
  reporter.checkAbsent "AZ9 SharedKeyInput Repr omits the key" keyMarker (reprStr sharedInput)
  reporter.checkAbsent "AZ9 ServiceSasInput Repr omits the key" keyMarker
    (reprStr serviceSasInput)
  -- A successful result cannot be represented by a signer that refuses every call; the
  -- success-only representations are asserted whenever the signer produces one.
  match Auth.serviceSasSignature serviceSasInput with
  | .error _ =>
      reporter.fail "AZ9 Signature Repr omits the signature"
        "the signer produced no successful result"
  | .ok signature => do
      reporter.checkPresent "AZ9 signature marker control" az4Signature signature.toBase64
      reporter.checkAbsent "AZ9 Signature Repr omits the signature" az4Signature (reprStr signature)
      reporter.checkAbsent "AZ9 Signature Repr omits the key" keyMarker (reprStr signature)
  match Auth.signSharedKey sharedInput with
  | .error _ =>
      reporter.fail "AZ9 SignedRequest Repr omits the signature"
        "the signer produced no successful result"
  | .ok signed =>
      match authorization? signed with
      | none =>
          reporter.fail "AZ9 SignedRequest Repr omits the signature" "the signed request has no Authorization header"
      | some authorization => do
          reporter.checkPresent "AZ9 SignedRequest signature marker control" az2Signature authorization
          reporter.checkAbsent "AZ9 SignedRequest Repr omits the signature" az2Signature (reprStr signed)
          reporter.checkAbsent "AZ9 SignedRequest Repr omits the key" keyMarker (reprStr signed)
  let duplicateRequest ← requestIO .get "/mycontainer" #[]
    #[("x-ms-version", "2015-02-21"),
      ("x-ms-meta-name", duplicateAlpha),
      ("x-ms-meta-name", duplicateBeta)]
  reporter.checkTexts "AZ9 positive control: the duplicate request carries both values"
    #[duplicateAlpha, duplicateBeta] (headerValues duplicateRequest "x-ms-meta-name")
  match Auth.sharedKeyStringToSign
      { request := duplicateRequest, credentials, epochSeconds := sharedEpochSeconds } with
  | .ok _ =>
      reporter.fail "AZ9 duplicate-header error omits caller values" "expected the duplicate-header error"
  | .error message => do
      reporter.checkAbsent "AZ9 duplicate-header error omits the key" keyMarker message
      reporter.checkAbsent "AZ9 duplicate-header error omits the Shared Key signature" az2Signature
        message
      reporter.checkAbsent "AZ9 duplicate-header error omits the service-SAS signature"
        az4Signature message
      reporter.checkPresent "AZ9 duplicate first value marker is detectable" duplicateAlpha
        ("positive-control:" ++ duplicateAlpha)
      reporter.checkAbsent "AZ9 duplicate-header error omits the first header value" duplicateAlpha message
      reporter.checkPresent "AZ9 duplicate second value marker is detectable" duplicateBeta
        ("positive-control:" ++ duplicateBeta)
      reporter.checkAbsent "AZ9 duplicate-header error omits the second header value" duplicateBeta message

/-! ## AZ10 — Encoded resource path and sorted query -/

/-- The AZ1 string with the request URI's encoded path preserved after the account name. -/
def az10Expected : String :=
  String.intercalate "\n" [
    "GET", "", "", "", "", "", "", "", "", "", "", "",
    "x-ms-date:Fri, 26 Jun 2015 23:39:12 GMT",
    "x-ms-version:2015-02-21",
    "/myaccount/my%63ontainer",
    "comp:metadata",
    "restype:container",
    "timeout:20"
  ]

private def checkAz10 (reporter : Reporter) : IO Unit := do
  let request ← requestIO .get "/my%63ontainer"
    #[("timeout", "20"), ("comp", "metadata"), ("restype", "container")]
    #[("x-ms-version", "2015-02-21")]
  reporter.checkResult "AZ10 encoded path is preserved with sorted query" az10Expected
    (Auth.sharedKeyStringToSign
      { request, credentials, epochSeconds := sharedEpochSeconds })

/-! ## AZ11 — Unsupported service-SAS version is refused -/

/-- The AZ3 published input with only its version field changed to a stamp this signer does not
support. -/
private def unsupportedVersionInput : Auth.ServiceSasInput :=
  { serviceSasInput with signedVersion := "2013-08-15" }

/-- The signer refuses an unsupported service-SAS version with exactly the generic error. The
failure line names neither the input nor the error text. -/
private def checkUnsupportedVersionRefusal (reporter : Reporter) (label : String)
    (actual : Except String α) : IO Unit :=
  match actual with
  | .ok _ => reporter.fail label "expected the unsupported-version error"
  | .error message =>
      reporter.checkText label "unsupported service SAS version" message

private def checkAz11 (reporter : Reporter) : IO Unit := do
  checkUnsupportedVersionRefusal reporter
    "AZ11 string-to-sign refuses an unsupported service-SAS version"
    (Auth.serviceSasStringToSign unsupportedVersionInput)
  checkUnsupportedVersionRefusal reporter
    "AZ11 signature refuses an unsupported service-SAS version"
    (Auth.serviceSasSignature unsupportedVersionInput)

/-! ## AZ12 — Case-folded repeated query names -/

/-- The AZ1 request with only its parsed query pairs replaced: mixed-case names and a repeated
`comp` name whose values arrive out of order. -/
private def mixedCaseQueryRequest : IO Http.Request :=
  requestIO .get "/mycontainer"
    #[("Comp", "z"), ("comp", "a"), ("RESTYPE", "container"), ("TIMEOUT", "20")]
    #[("x-ms-version", "2015-02-21")]

/-- The AZ1 string with its query lines canonicalized: the two `comp` values are grouped after
case folding, sorted, and comma-joined; names are lowercased and sorted. -/
def az12Expected : String :=
  String.intercalate "\n" [
    "GET", "", "", "", "", "", "", "", "", "", "", "",
    "x-ms-date:Fri, 26 Jun 2015 23:39:12 GMT",
    "x-ms-version:2015-02-21",
    "/myaccount/mycontainer",
    "comp:a,z",
    "restype:container",
    "timeout:20"
  ]

private def checkAz12 (reporter : Reporter) : IO Unit := do
  let request ← mixedCaseQueryRequest
  reporter.checkResult "AZ12 exact mixed-case grouped query string-to-sign" az12Expected
    (Auth.sharedKeyStringToSign
      { request, credentials, epochSeconds := sharedEpochSeconds })

/-! ## AZ13 — Source-backed body length and conflict -/

/-- A body source that declares a fixed length, carries an in-memory reader, and counts every
`openReader` call. The signer needs only the declared count, so the reader is never expected to
run. -/
private def countedBodySource (length : Option Nat) (counter : IO.Ref Nat) : Http.BodySource :=
  { length
    openReader := do
      counter.modify (· + 1)
      pure { next := pure (.error "the signer opened the body source reader") } }

/-- The AZ7 source-backed PUT shape with the given declared source length and reader counter. -/
private def sourceBackedPutRequest (length : Option Nat) (counter : IO.Ref Nat) :
    IO Http.Request := do
  let base ← requestIO .put "/mycontainer"
    #[("restype", "container"), ("timeout", "30")]
    #[("x-ms-version", "2015-02-21")]
  pure { base with bodySource := some (countedBodySource length counter) }

/-- The AZ7 string with the declared source length `5` in the Content-Length field. -/
def az13KnownLengthExpected : String :=
  String.intercalate "\n" [
    "PUT", "", "", "5", "", "", "", "", "", "", "", "",
    "x-ms-date:Fri, 26 Jun 2015 23:39:12 GMT",
    "x-ms-version:2015-02-21",
    "/myaccount/mycontainer",
    "restype:container",
    "timeout:30"
  ]

/-- An exact fixed error result compared as text; an `.ok` is a failure of the same case. -/
private def checkExactError (reporter : Reporter) (label expected : String)
    (actual : Except String α) : IO Unit :=
  match actual with
  | .ok _ => reporter.fail label "expected the fixed error"
  | .error message => reporter.checkText label expected message

private def checkAz13 (reporter : Reporter) : IO Unit := do
  let knownCounter ← IO.mkRef 0
  let knownRequest ← sourceBackedPutRequest (some 5) knownCounter
  match knownRequest.bodySource with
  | none =>
      reporter.fail "AZ13 openReader positive control increments the counter"
        "the fixture carries no body source"
  | some source => do
      let _ ← source.openReader
      reporter.checkNat "AZ13 openReader positive control increments the counter" 1
        (← knownCounter.get)
      knownCounter.set 0
      reporter.checkResult "AZ13 declared source length supplies Content-Length"
        az13KnownLengthExpected
        (Auth.sharedKeyStringToSign
          { request := knownRequest, credentials, epochSeconds := sharedEpochSeconds })
      reporter.checkNat "AZ13 signer leaves the known-length reader unopened" 0
        (← knownCounter.get)
  let unknownCounter ← IO.mkRef 0
  let unknownRequest ← sourceBackedPutRequest none unknownCounter
  checkExactError reporter "AZ13 unknown source length is refused"
    "source-backed request length is unknown"
    (Auth.sharedKeyStringToSign
      { request := unknownRequest, credentials, epochSeconds := sharedEpochSeconds })
  let conflictCounter ← IO.mkRef 0
  let conflictBase ← sourceBackedPutRequest (some 5) conflictCounter
  let conflictingRequest := { conflictBase with body := "fixture-body".toUTF8 }
  match Http.Request.bodyConflict? conflictingRequest with
  | none =>
      reporter.fail "AZ13 whole-body and source conflict is refused"
        "the fixture carries no body conflict"
  | some expectedConflict => do
      reporter.checkText "AZ13 conflict fixture carries the fixed conflict text"
        "the request carries both whole-body bytes and a body source" expectedConflict
      checkExactError reporter "AZ13 whole-body and source conflict is refused"
        expectedConflict
        (Auth.sharedKeyStringToSign
          { request := conflictingRequest, credentials, epochSeconds := sharedEpochSeconds })

/-! ## AZ14 — Raw query text is refused -/

/-- The fixed refusal for a request whose query is already-encoded text. -/
def az14ExpectedError : String :=
  "a signed request must carry constructing query parameters; raw query text cannot " ++
    "be canonicalized without changing its bytes"

private def rawQueryMarker : String := "fixture-raw-query-marker"

/-- A request whose query is raw text, not constructing pairs. -/
private def rawQueryRequest : IO Http.Request := do
  let request ← requestIO .get "/mycontainer" #[]
    #[("x-ms-version", "2015-02-21")]
  pure { request with
         url := { request.url with query := .raw ("sig=" ++ rawQueryMarker) } }

private def checkAz14 (reporter : Reporter) : IO Unit := do
  let request ← rawQueryRequest
  checkExactError reporter "AZ14 sharedKeyStringToSign refuses raw query text"
    az14ExpectedError
    (Auth.sharedKeyStringToSign
      { request, credentials, epochSeconds := sharedEpochSeconds })
  checkExactError reporter "AZ14 signSharedKey refuses raw query text"
    az14ExpectedError
    (Auth.signSharedKey
      { request, credentials, epochSeconds := sharedEpochSeconds })

/-! ## AZ15 — Canonicalized header LWS collapse and quoted whitespace -/

/-- An `x-ms-meta-lws` value with space/tab LWS runs outside a quoted string and whitespace
inside one. `Http.Header.of?` refuses CR and LF, so the public boundary carries only SP/HT LWS. -/
def az15HeaderValue : String :=
  "left \t \t right; note=\"inside \t  quoted\""

/-- The AZ1 string with the header's LWS runs collapsed and its quoted whitespace preserved. -/
def az15Expected : String :=
  String.intercalate "\n" [
    "GET", "", "", "", "", "", "", "", "", "", "", "",
    "x-ms-date:Fri, 26 Jun 2015 23:39:12 GMT",
    "x-ms-meta-lws:left right; note=\"inside \t  quoted\"",
    "x-ms-version:2015-02-21",
    "/myaccount/mycontainer",
    "comp:metadata",
    "restype:container",
    "timeout:20"
  ]

private def az15Request : IO Http.Request :=
  requestIO .get "/mycontainer"
    #[("comp", "metadata"), ("restype", "container"), ("timeout", "20")]
    #[("x-ms-version", "2015-02-21"), ("x-ms-meta-lws", az15HeaderValue)]

private def checkAz15 (reporter : Reporter) : IO Unit := do
  let request ← az15Request
  reporter.checkResult "AZ15 exact collapsed-LWS canonicalized header string-to-sign"
    az15Expected
    (Auth.sharedKeyStringToSign
      { request, credentials, epochSeconds := sharedEpochSeconds })

/-! ## Entry point -/

def run : IO UInt32 := do
  let reporter ← Reporter.new
  -- The published strings' own byte lengths, so a mistyped fixture cannot stand in for the
  -- published text.
  reporter.checkNat "fixture AZ1 string is 144 bytes" 144 az1Expected.toUTF8.size
  reporter.checkNat "fixture AZ3 string is 67 bytes" 67 az3Expected.toUTF8.size
  reporter.checkNat "fixture AZ7 string is 130 bytes" 130 az7Expected.toUTF8.size
  reporter.checkNat "fixture AZ8 string is 131 bytes" 131 az8Expected.toUTF8.size
  reporter.checkNat "fixture AZ12 string is 139 bytes" 139 az12Expected.toUTF8.size
  reporter.checkNat "fixture AZ13 string is 131 bytes" 131 az13KnownLengthExpected.toUTF8.size
  checkAz1 reporter
  checkAz2 reporter
  checkAz3 reporter
  checkAz4 reporter
  checkAz5 reporter
  checkAz6 reporter
  checkAz7 reporter
  checkAz8 reporter
  checkAz9 reporter
  checkAz10 reporter
  checkAz11 reporter
  checkAz12 reporter
  checkAz13 reporter
  checkAz14 reporter
  checkAz15 reporter
  let failures ← reporter.failures.get
  let total ← reporter.total.get
  if failures == 0 then
    IO.println s!"{total} checks passed"
    pure 0
  else do
    IO.println s!"{failures} of {total} checks failed"
    pure 1

end BlobAzureAuthContract

def main (_args : List String) : IO UInt32 :=
  BlobAzureAuthContract.run
