/-
  Azure Shared Key and service-SAS signing, as values over `Http.Request`.

  Azure signs a canonical string derived from the request rather than the request bytes. The
  Shared Key form has twelve positional lines (the method, eleven standard fields, and a blank
  `Date`), then every `x-ms-*` header in sorted order, then the canonicalized resource. Query
  names are lowercased, values sharing a name are grouped, sorted, and comma-joined, and the
  groups are ordered by name. The URI-derived resource path stays percent-encoded exactly as
  stored, and canonicalized header values collapse linear whitespace outside quoted strings.
  The service-SAS form is the six-field message used before 2013-08-15.

  The signer is pure: the caller supplies the key bytes and the request time, and nothing here
  reads a clock, a socket, or a credential file. Keys and signatures are bearer material, so
  `SecretKey`, `Signature`, and `SignedRequest` hide their backing values; only the explicit
  `Signature.toBase64` and `SignedRequest.toHttpRequest` accessors expose wire output, and every
  `Repr` omits key and signature text. Errors carry no caller-controlled value.
-/
import Http.Value
import Blob.Crypto
import Blob.Time

namespace Blob.Azure.Auth

open Http

/-! ## Secret-bearing values

The public route types are projections of a private opaque carrier. The carrier holds the
representation type and the operations the signer needs, so this module never unfolds it;
downstream `cases` on a public type meets a stuck projection instead of a constructor and cannot
recover a payload. A public structure would still export a recursor, even with a private
constructor and private fields, and anonymous `cases` could eliminate it. -/

private structure SecretKeyImpl where
  KeyType : Type
  ofBytes : ByteArray → KeyType
  toBytes : KeyType → ByteArray

private opaque secretKeyImpl : SecretKeyImpl :=
  { KeyType := ByteArray, ofBytes := id, toBytes := id }

/-- One Shared Key signing key. The decoded key octets are private; `ofBytes` is the only
constructor, and no public accessor returns them. -/
def SecretKey : Type := secretKeyImpl.KeyType

namespace SecretKey

/-- Construct a key from caller-supplied decoded octets. -/
def ofBytes (bytes : ByteArray) : SecretKey := secretKeyImpl.ofBytes bytes

/-- The decoded octets, available only to this signer. -/
private def toBytes (key : SecretKey) : ByteArray := secretKeyImpl.toBytes key

end SecretKey

instance : Repr SecretKey where
  reprPrec _ _ := "SecretKey(<redacted>)"

/-- A storage account name and its Shared Key. -/
structure Credentials where
  accountName : String
  accountKey : SecretKey

instance : Repr Credentials where
  reprPrec credentials _ :=
    "Credentials(" ++ reprStr credentials.accountName ++ ", accountKey := <redacted>)"

private structure SignatureImpl where
  ValueType : Type
  ofBase64 : String → ValueType
  toBase64 : ValueType → String

private opaque signatureImpl : SignatureImpl :=
  { ValueType := String, ofBase64 := id, toBase64 := id }

/-- The base64 HMAC-SHA256 output of a service SAS. -/
def Signature : Type := signatureImpl.ValueType

namespace Signature

/-- The base64 text, the only wire form this signer exposes. -/
def toBase64 (signature : Signature) : String := signatureImpl.toBase64 signature

/-- Wrap the HMAC output as a signature; construction stays inside this signer. -/
private def ofBase64 (text : String) : Signature := signatureImpl.ofBase64 text

end Signature

instance : Repr Signature where
  reprPrec _ _ := "Signature(<redacted>)"

private structure SignedRequestImpl where
  RequestType : Type
  ofRequest : Http.Request → RequestType
  toRequest : RequestType → Http.Request

private opaque signedRequestImpl : SignedRequestImpl :=
  { RequestType := Http.Request, ofRequest := id, toRequest := id }

/-- A request carrying `x-ms-date` and an `Authorization` field. The signature is reachable only
through `toHttpRequest`. -/
def SignedRequest : Type := signedRequestImpl.RequestType

namespace SignedRequest

/-- The rendered request, including the signed headers. -/
def toHttpRequest (signed : SignedRequest) : Http.Request :=
  signedRequestImpl.toRequest signed

/-- Wrap the finished request; construction stays inside this signer. -/
private def ofRequest (request : Http.Request) : SignedRequest :=
  signedRequestImpl.ofRequest request

end SignedRequest

instance : Repr SignedRequest where
  reprPrec _ _ := "SignedRequest(<redacted>)"

/-! ## Inputs -/

/-- A request to sign with Shared Key. `epochSeconds` is the caller's request instant; the signer
formats it itself and reads no clock. -/
structure SharedKeyInput where
  request : Http.Request
  credentials : Credentials
  epochSeconds : Nat

instance : Repr SharedKeyInput where
  reprPrec input _ :=
    "SharedKeyInput(credentials := " ++ reprStr input.credentials ++
      ", epochSeconds := " ++ toString input.epochSeconds ++ ")"

/-- The six fields of the pre-2013-08-15 service-SAS message. Start and expiry are supplied in
the protocol's own date spelling. -/
structure ServiceSasInput where
  credentials : Credentials
  signedPermissions : String
  signedStart : String
  signedExpiry : String
  canonicalizedResource : String
  signedIdentifier : String
  signedVersion : String

instance : Repr ServiceSasInput where
  reprPrec input _ :=
    "ServiceSasInput(credentials := " ++ reprStr input.credentials ++
      ", signedPermissions := " ++ reprStr input.signedPermissions ++
      ", signedVersion := " ++ reprStr input.signedVersion ++ ")"

/-! ## Shared Key canonicalization -/

/-- The standard fields the signature carries, in the order the signature writes them. `Date` is
not looked up: `x-ms-date` is generated and the positional line stays blank. -/
private def standardSignedFields : List String :=
  ["content-encoding", "content-language", "content-length", "content-md5",
   "content-type", "date", "if-modified-since", "if-match", "if-none-match",
   "if-unmodified-since", "range"]

/-- Whether a header name participates in the Shared Key signature. `x-ms-*` names and the
standard fields are signed; everything else travels unsigned. -/
private def isSignedHeaderName (name : String) : Bool :=
  let name := name.toLower
  name.startsWith "x-ms-" || standardSignedFields.elem name

/-- Whether any signed header name occurs more than once. Microsoft does not define how repeated
values are joined or ordered, so a repeated signed field is refused instead of guessed. -/
private def hasDuplicateSignedHeader (request : Http.Request) : Bool :=
  let rec go (seen : List String) : List Http.Header → Bool
    | [] => false
    | header :: rest =>
        let name := header.name.toLower
        if isSignedHeaderName name then
          if seen.elem name then true else go (name :: seen) rest
        else go seen rest
  go [] request.headers.toList

/-- The parsed query pairs, or a refusal for received query text. Raw query text cannot be
canonicalized without changing its bytes, so the signer does not attempt to parse it. -/
private def queryPairs (query : Http.Query) : Except String (Array (String × String)) :=
  match query with
  | .empty => .ok #[]
  | .params pairs => .ok pairs
  | .raw _ =>
      .error "a signed request must carry constructing query parameters; raw query text cannot \
        be canonicalized without changing its bytes"

/-- Canonical order for canonicalized headers and resource query lines: name, then value. -/
private def pairLt (a b : String × String) : Bool :=
  match compare a.1 b.1 with
  | .lt => true
  | .gt => false
  | .eq => (compare a.2 b.2) == .lt

/-- Insert one pair into an already ordered list. -/
private def insertPair (pair : String × String) :
    List (String × String) → List (String × String)
  | [] => [pair]
  | head :: rest =>
      if pairLt pair head then pair :: head :: rest else head :: insertPair pair rest

/-- Stable insertion sort over canonical pair order. -/
private def sortPairs : List (String × String) → List (String × String)
  | [] => []
  | pair :: rest => insertPair pair (sortPairs rest)

/-- Canonicalized query lines: each name is lowercased, values sharing a lowercased name are
grouped, each group's values are sorted and comma-joined, and the groups are ordered by name.
The pairs are ordered by name then value first, so one pass groups equal names and leaves each
group's values in sorted order. -/
private def canonicalQueryLines (pairs : Array (String × String)) : List String :=
  let sorted := sortPairs (pairs.toList.map fun pair => (pair.1.toLower, pair.2))
  let groups : List (String × List String) :=
    sorted.foldr
      (fun pair acc =>
        match acc with
        | (name', values) :: rest =>
            if pair.1 == name' then (pair.1, pair.2 :: values) :: rest
            else (pair.1, [pair.2]) :: acc
        | [] => [(pair.1, [pair.2])])
      []
  groups.map fun group => group.1 ++ ":" ++ String.intercalate "," group.2

/-- The canonicalized resource: the account name once, then the request path exactly as the URI
stores it, still percent-encoded. The query lines are produced separately from the parsed pairs,
with lowercased names and grouped values. -/
private def canonicalizedResource (credentials : Credentials) (url : Url) : String :=
  "/" ++ credentials.accountName ++ (if url.path.isEmpty then "/" else url.path)

/-- The caller's request instant in the RFC 1123 spelling `x-ms-date` carries. -/
private def signedDate (epochSeconds : Nat) : Except String String :=
  match Blob.Time.rfc1123 epochSeconds with
  | some date => .ok date
  | none => .error "the request time is outside the supported format range"

/-- Whether the request version selects the legacy zero-length form. Versions are ISO date
stamps, so text order is date order. -/
private def legacyZeroLength (version : Option String) : Bool :=
  match version with
  | some version => version ≤ "2014-02-14"
  | none => false

/-- The body's declared length. A source-backed request supplies its own count and the source's
reader is never opened; a source that declares no length is refused because the signature has no
value to write. Whole-body bytes alongside a source are refused with the request's own conflict
text. -/
private def declaredBodyLength (request : Http.Request) : Except String Nat := do
  match request.bodyConflict? with
  | some conflict => throw conflict
  | none => pure ()
  match request.bodySource with
  | some source =>
      match source.length with
      | some length => pure length
      | none => throw "source-backed request length is unknown"
  | none => pure request.body.size

/-- The `Content-Length` field. A zero-length body is blank for versions later than
2014-02-14 and `0` at or before it; a nonempty body contributes its byte count. -/
private def contentLengthField (request : Http.Request) : Except String String := do
  let length ← declaredBodyLength request
  if length == 0 then
    pure (if legacyZeroLength (request.header? "x-ms-version") then "0" else "")
  else
    pure (toString length)

/-- Collapse each run of space or horizontal-tab linear whitespace outside a double-quoted
string to one ASCII space. Text inside quotes is copied byte for byte, and a backslash escapes
the next character there so an escaped quote does not end the quoted region. -/
private def collapseOutsideQuotes (value : String) : String :=
  let rec go (quoted escaped pendingSpace : Bool) (acc : List Char) :
      List Char → List Char
    | [] => if pendingSpace then ' ' :: acc else acc
    | char :: rest =>
        if quoted then
          if escaped then
            go true false false (char :: acc) rest
          else if char == '\\' then
            go true true false (char :: acc) rest
          else if char == '"' then
            go false false false (char :: acc) rest
          else
            go true false false (char :: acc) rest
        else if char == ' ' || char == '\t' then
          go false false true acc rest
        else
          let acc := if pendingSpace then ' ' :: acc else acc
          if char == '"' then
            go true false false (char :: acc) rest
          else
            go false false false (char :: acc) rest
  String.ofList (go false false false [] value.toList).reverse

/-- The canonicalized `x-ms-*` headers, with the generated `x-ms-date` included and sorted. A
caller-supplied `x-ms-date` is replaced by the generated one; a repeated `x-ms-*` name was
already refused. Each value is trimmed and its linear-whitespace runs outside quoted strings are
collapsed. -/
private def canonicalHeaderLines (request : Http.Request) (date : String) :
    List String :=
  let supplied := request.headers.toList.filterMap fun header =>
    let name := header.name.toLower
    if name.startsWith "x-ms-" && name != "x-ms-date" then
      some (name, collapseOutsideQuotes header.value.trimAscii.toString)
    else
      none
  let pairs := sortPairs (("x-ms-date", date) :: supplied)
  pairs.map fun pair => pair.1 ++ ":" ++ pair.2

/-! ## Shared Key signing -/

/-- The exact Shared Key string-to-sign for a request. Positional fields come from the request,
`Date` stays blank because `x-ms-date` carries the time, canonicalized headers are lowercased
and sorted, and the resource carries the account name and the canonicalized query lines. -/
def sharedKeyStringToSign (input : SharedKeyInput) : Except String String := do
  if hasDuplicateSignedHeader input.request then
    throw "duplicate signed header"
  let pairs ← queryPairs input.request.url.query
  let date ← signedDate input.epochSeconds
  let resource := canonicalizedResource input.credentials input.request.url
  let contentLength ← contentLengthField input.request
  let standard :=
    [ input.request.header? "Content-Encoding" |>.getD "",
      input.request.header? "Content-Language" |>.getD "",
      contentLength,
      input.request.header? "Content-MD5" |>.getD "",
      input.request.header? "Content-Type" |>.getD "",
      "",
      input.request.header? "If-Modified-Since" |>.getD "",
      input.request.header? "If-Match" |>.getD "",
      input.request.header? "If-None-Match" |>.getD "",
      input.request.header? "If-Unmodified-Since" |>.getD "",
      input.request.header? "Range" |>.getD "" ]
  let queryLines := canonicalQueryLines pairs
  let fields := input.request.method.toString :: standard ++
    canonicalHeaderLines input.request date ++ [resource] ++ queryLines
  pure (String.intercalate "\n" fields)

/-- Sign a request with Shared Key. The returned request carries the generated `x-ms-date` and
`Authorization: SharedKey <account>:<base64 HMAC>` fields; every other header is preserved. -/
def signSharedKey (input : SharedKeyInput) : Except String SignedRequest := do
  let toSign ← sharedKeyStringToSign input
  let date ← signedDate input.epochSeconds
  let signature :=
    Blob.Crypto.base64
      (Blob.Crypto.hmacSha256 (SecretKey.toBytes input.credentials.accountKey)
        toSign.toUTF8)
  let authorization :=
    "SharedKey " ++ input.credentials.accountName ++ ":" ++ signature
  let request ←
    match input.request.withHeader? "x-ms-date" date with
    | .ok request => pure request
    | .error _ => throw "the signer produced an invalid header"
  let request ←
    match request.withHeader? "Authorization" authorization with
    | .ok request => pure request
    | .error _ => throw "the signer produced an invalid header"
  pure (SignedRequest.ofRequest request)

/-! ## Service SAS -/

/-- The six-field service-SAS string-to-sign for the supported `2012-02-12` form. Any other
`signedVersion` is refused, because this signer implements no other schema; the caller supplies
the protocol-formatted start and expiry stamps. -/
def serviceSasStringToSign (input : ServiceSasInput) : Except String String := do
  if input.signedVersion != "2012-02-12" then
    throw "unsupported service SAS version"
  pure (String.intercalate "\n"
    [ input.signedPermissions, input.signedStart, input.signedExpiry,
      input.canonicalizedResource, input.signedIdentifier, input.signedVersion ])

/-- Sign the six-field service-SAS message with HMAC-SHA256 and base64. -/
def serviceSasSignature (input : ServiceSasInput) : Except String Signature := do
  let toSign ← serviceSasStringToSign input
  pure (Signature.ofBase64
    (Blob.Crypto.base64
      (Blob.Crypto.hmacSha256 (SecretKey.toBytes input.credentials.accountKey)
        toSign.toUTF8)))

end Blob.Azure.Auth
