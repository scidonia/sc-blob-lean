/-
  Presigned S3 URLs for one object.

  A presigned URL carries the authorization in its query string, so the party that receives the
  link needs no credential. The link is built once, from a credential and an explicit instant:
  nothing here reads a clock or opens a socket, and the caller supplies the epoch second the
  signature covers.

  The signature covers the method, the encoded path, the canonical query (without
  `X-Amz-Signature`), the selected headers, and the literal `UNSIGNED-PAYLOAD`. `host` is always
  signed, because the URL's authority is what the receiving server resolves. Any further header
  the caller selects joins `host` in canonical order; `Range` is the usual one for a ranged GET.

  The returned value is bearer material. `render` writes the complete link deliberately, while
  the `Repr` instance names the value and no query bytes, so a log or a failed check cannot
  disclose the access key or signature. Expiry, timestamp, and header refusals are typed and
  credential-free for the same reason.
-/
import Http.Value
import Blob.S3
import Blob.SigV4
import Blob.Time

namespace Blob.S3.Presign

open Http

/-! ## Refusals -/

/-- Why a presign request was refused. No constructor carries an access key, secret key, session
token, signing key, signature, or any caller-supplied header text, so printing an error or
returning it cannot leak one. -/
inductive Error where
  /-- The lifetime is outside S3's accepted `1..604800` seconds. -/
  | expiryOutOfRange (seconds : Nat)
  /-- The explicit instant is past the four-digit-year range the fixed spellings support. -/
  | timestampOutOfRange (epochSeconds : Nat)
  /-- A selected header name or value could not be written as a field. The offending text is
  deliberately not retained. -/
  | invalidHeader
  /-- Two selected headers name the same field, ignoring letter case. The name is deliberately
  not retained. -/
  | duplicateHeader
  /-- `host` is supplied by the presigner and cannot be selected a second time. -/
  | hostHeaderNotSelectable
deriving Repr, BEq, DecidableEq

/-! ## Credentials -/

/-- The credential a presigned link is built from. It is owned here rather than reusing the
signer's value so that the presign surface carries its own redacted `Repr`; the fields are
private and become a `SigV4.Credentials` only inside the signing step. Access key, secret key,
and session token are bearer material and never appear in `Repr`, a log line, or an error. -/
structure Credentials where
  private accessKeyId : String
  private secretAccessKey : String
  private sessionToken : Option String := none

namespace Credentials

/-- Build a credential from its secret parts. Supplying them is the caller's only use of the
material; the resulting value redacts itself in `Repr`. -/
def of (accessKeyId secretAccessKey : String) (sessionToken : Option String := none) :
    Credentials :=
  { accessKeyId, secretAccessKey, sessionToken }

/-- The signer's view, built at the point of use rather than stored on the public value. -/
private def toSigV4 (credentials : Credentials) : SigV4.Credentials :=
  { accessKeyId := credentials.accessKeyId
    secretAccessKey := credentials.secretAccessKey
    sessionToken := credentials.sessionToken }

/-- Access key, secret key, and session token are all bearer material; name the type only. -/
instance : Repr Credentials where
  reprPrec _ _ := "<presign-credentials redacted>"

end Credentials

/-! ## The result -/

/-- A presigned URL. The query carries the access key, the session token when there is one, and
the signature, so the value is bearer material. `render` writes the link deliberately; `Repr`
is redacted so an accidental log or a check that prints the value cannot disclose it. -/
structure PresignedUrl where
  private url : Http.Url

namespace PresignedUrl

/-- The complete URL text, including `X-Amz-Signature`. This is bearer material by design: give
it only to the party that must use the link. -/
def render (presigned : PresignedUrl) : String := presigned.url.render

/-- Bearer material stays out of `Repr`; `render` is the only way to obtain the link text. -/
instance : Repr PresignedUrl where
  reprPrec _ _ := "<presigned-url redacted>"

end PresignedUrl

/-! ## Building the link -/

/-- Validate the caller's selected headers. Each name and value must be writable as a field,
`host` is reserved by the presigner, and a field may appear only once regardless of case.
The caller's bytes are kept; canonicalization lowercases and collapses them for signing. -/
private def selectedHeaders (headers : Array (String × String)) :
    Except Error (Array (String × String)) := do
  let mut seen : Array String := #[]
  let mut out : Array (String × String) := #[]
  for (name, value) in headers do
    let lower := name.toLower
    if lower == "host" then
      throw .hostHeaderNotSelectable
    if seen.contains lower then
      throw .duplicateHeader
    match Header.of? name value with
    | .error _ => throw .invalidHeader
    | .ok header =>
      seen := seen.push lower
      out := out.push (header.name, header.value)
  pure out

/-- The shared construction: one method, one object, and the selected signed headers. -/
private def presignWith (endpoint : S3.Endpoint) (object : S3.ObjectRef)
    (method : Http.Method) (credentials : Credentials) (epochSeconds : Nat)
    (expiresSeconds : Nat) (headers : Array (String × String)) :
    Except Error PresignedUrl := do
  if expiresSeconds == 0 || expiresSeconds > 604800 then
    throw (.expiryOutOfRange expiresSeconds)
  let date ←
    match Blob.Time.dateStamp epochSeconds with
    | some date => pure date
    | none => throw (.timestampOutOfRange epochSeconds)
  let time ←
    match Blob.Time.timeStamp epochSeconds with
    | some time => pure time
    | none => throw (.timestampOutOfRange epochSeconds)
  let timestamp : SigV4.Timestamp := { date, time }
  let selected ← selectedHeaders headers
  let signerCredentials := credentials.toSigV4
  let url := S3.objectUrl endpoint object
  let mut signedPairs : Array (String × String) := #[("host", SigV4.authority url)]
  for pair in selected do
    signedPairs := signedPairs.push pair
  let (headersBlock, signedNames) := SigV4.canonicalHeaders signedPairs
  let mut pairs : Array (String × String) := #[
    ("X-Amz-Algorithm", "AWS4-HMAC-SHA256"),
    ("X-Amz-Credential", signerCredentials.accessKeyId ++ "/" ++
      SigV4.scope timestamp endpoint.region endpoint.service),
    ("X-Amz-Date", timestamp.amzDate),
    ("X-Amz-Expires", toString expiresSeconds),
    ("X-Amz-SignedHeaders", signedNames)]
  match signerCredentials.sessionToken with
  | some token => pairs := pairs.push ("X-Amz-Security-Token", token)
  | none => pure ()
  let query := SigV4.canonicalQuery pairs
  let uri := if url.path.isEmpty then "/" else url.path
  let canonical := SigV4.canonicalRequest method.toString uri query headersBlock signedNames
    "UNSIGNED-PAYLOAD"
  let signatureText :=
    SigV4.signature signerCredentials timestamp endpoint.region endpoint.service canonical
  pure ⟨{ url with query := .raw (query ++ "&X-Amz-Signature=" ++ signatureText) }⟩

/-- Presign a `GET` for one object. `expiresSeconds` is the link lifetime; S3 accepts
`1..604800`. `headers` are the additional headers the link signs, and `host` is always signed:
selecting `("Range", "bytes=0-9")` yields `SignedHeaders=host;range`. -/
def presignGet (endpoint : S3.Endpoint) (object : S3.ObjectRef)
    (credentials : Credentials) (epochSeconds : Nat) (expiresSeconds : Nat := 3600)
    (headers : Array (String × String) := #[]) : Except Error PresignedUrl :=
  presignWith endpoint object .get credentials epochSeconds expiresSeconds headers

/-- Presign a `PUT` for one object. The method is part of the canonical request, so the same
object, credential, instant, lifetime, and headers produce a different signature from a `GET`.
Select `("Content-Type", type)` when the upload must match a fixed media type. -/
def presignPut (endpoint : S3.Endpoint) (object : S3.ObjectRef)
    (credentials : Credentials) (epochSeconds : Nat) (expiresSeconds : Nat := 3600)
    (headers : Array (String × String) := #[]) : Except Error PresignedUrl :=
  presignWith endpoint object .put credentials epochSeconds expiresSeconds headers

end Blob.S3.Presign
