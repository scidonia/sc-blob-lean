/-
  Azure Blob Storage operations over the runtime-free transport.

  A request builder in this module produces an `Http.Request`; the `Blob.Transport` instance
  carries it. Shared Key signing comes only from `Blob.Azure.Auth`: this module adds the
  `x-ms-version` field and the operation's own headers, then hands the request to the signer,
  which adds `x-ms-date` and `Authorization`. A service-SAS URL is bearer material that already
  carries its authorization; a blob operation may use one unchanged, but a container operation
  cannot, because service SAS does not authorize `List Containers`.

  The operations are Azure's own vocabulary, not S3's. A container is created, listed, and
  deleted at the service endpoint; a blob is read, written, inspected, deleted, listed one page
  at a time, or uploaded in blocks. `ListBuckets` is an S3 operation with no Azure equivalent, so
  asking this backend for one fails closed with `Unsupported` before any request is built. The
  same typed refusal covers authentication forms this client does not implement, so no request
  is guessed.

  Two properties are load-bearing:

  * A `GET` streams. It uses `Blob.Transport.streaming` and hands the caller the live body, so an
    object's bytes are never assembled by this module. A non-success status is the exception:
    the small error document is read from the stream and decoded. A Shared Key failure keeps the
    decoded document or its parse diagnostic unless the request carries a customer-provided key.
    A completed service-SAS non-success response
    withholds the provider's Code and Message and returns status alone after any applicable
    error-body read succeeds, even if the body parses as an `<Error>` document; an exchange or
    body-read failure returns the fixed redacted `transport` error. Scrubbing the document
    of the signature's wire and percent-encoded spellings, and of any mix of literal octets and
    `%HH` escapes spelling its decoded value, before decoding, then scrubbing decoded fields again
    so a character-reference spelling cannot survive parsing. This is defense-in-depth beside that
    status-only answer. A keyed (customer-provided-key) non-success answers with status alone as
    well: its body is drained and closed without being retained or parsed, so a provider document
    that echoes the key header or Authorization is never assembled by this module, and a carrier
    failure during that drain is not published either once the response head is received. A
    keyed `PUT` non-success takes the same status-only answer without decoding its buffered
    document. A signature the URL does not establish (none, empty, or more than one `sig`) stays
    fail-closed, so a failure carries no bearer material.
  * Every body-bearing request carries its exact `Content-Length`, and a block upload stages its
    blocks and commits the same identifiers against the same blob.

  A blob write or read can carry a customer-provided AES-256 key. Azure accepts that key only
  over HTTPS: a keyed read or write whose request target uses any other scheme is refused with
  `Failure.build "customer-provided keys require HTTPS"` before a request is built, signed, or
  sent. Over HTTPS the key's three headers are built from the caller's decoded octets while the
  request is assembled and before `authorize` runs, so the Shared Key signer covers them like
  every other `x-ms-*` field. The key value redacts its octets in `Repr`.

  A blob write can carry the shared compare-and-set precondition from `Blob.Condition`. Azure
  compares an ETag, so `createOnly` adds `If-None-Match: *` and `matches (.etag value)` adds
  `If-Match: value` before `authorize` signs the request; a token kind Azure does not compare is
  refused with `Failure.precondition` before the request is built. A conditional write's lost
  race is a typed outcome, not a retried exchange: `409` and `412` answer `Failure.conflict`, and
  a `.matches` write answered `404` (the blob was deleted after its token was read) answers
  `Failure.notFound`; each preserves the status and publishes no provider document. A read, a
  head, and a metadata-returning write carry the same quoted `ETag` again as an opaque `version`
  token, so a caller can chain the next `.matches` write with no intervening `HEAD`.

  Failure keeps the layer that refused: transport, request construction, signing, a non-success
  status with no error document, a decoded Azure `<Error>`, an undecodable error body, a
  malformed success document, a refused shared precondition, a conditional write's lost race, or
  a typed `Unsupported` outcome. No `Repr` or error value carries a key, signature, or
  service-SAS URL.
-/
import Http.Value
import Http.Wire
import Blob.Transport
import Blob.Condition
import Blob.Azure.Auth
import Blob.Azure.Csek
import Blob.Azure.Xml
import LexPat.Writer

namespace Blob.Azure.Client

open Http

/-! ## Constants -/

/-- The `x-ms-version` this client sends. It is a request-format version, independent of the
older `sv` a service SAS may carry. -/
def apiVersion : String := "2019-12-12"

/-- The only service-SAS schema this client signs. `Blob.Azure.Auth` implements this six-field
form and refuses every other version. -/
def serviceSasVersion : String := "2012-02-12"

/-! ## Endpoints and references -/

/-- Where one Azure Storage account's Blob service lives. `host` is the account's service host,
such as `account.blob.core.windows.net`; the account name used for signing comes from the
credential, not from the host text. -/
structure Endpoint where
  scheme : String := "https"
  host : String
  port : Option Nat := none
deriving Repr

/-- One blob inside one container. `blob` is the unencoded name; the builders encode it once
into the path, preserving `/` as a separator. -/
structure BlobRef where
  container : String
  blob : String
deriving Repr

/-- The credential a Shared Key request is signed with, re-exported so a caller need not name
the signing module's namespace. Its access key redacts itself in `Repr`. -/
abbrev Credentials := Blob.Azure.Auth.Credentials

/-! ## Authorization -/

/-- How a request claims its authorization. Only `.sharedKey` and a blob-scoped `.serviceSas` URL
are implemented; every other form fails closed with `Unsupported` before a request is built.
`accountSas`, `userDelegationSas`, and `bearer` retain their material so a caller can construct
the value, but their `Repr` names only the form, and no operation sends them. -/
inductive Auth where
  /-- Shared Key, signed by `Blob.Azure.Auth` with the client's clock. -/
  | sharedKey (credentials : Credentials)
  /-- A blob-scoped service-SAS URL in the supported `2012-02-12` form. Its query is bearer
  material and is used unchanged by a blob operation. -/
  | serviceSas (url : Http.Url)
  /-- Shared Key Lite is not implemented. -/
  | sharedKeyLite (credentials : Credentials)
  /-- Account SAS is not implemented; it is not accepted for container operations either. -/
  | accountSas (url : Http.Url)
  /-- User-delegation SAS is not implemented. -/
  | userDelegationSas (url : Http.Url)
  /-- An Entra bearer token is not implemented. -/
  | bearer (token : String)

/-- No key, token, or service-SAS query is rendered. The form and the non-secret account name
are the only facts `Repr` exposes. -/
instance : Repr Auth where
  reprPrec auth _ :=
    match auth with
    | .sharedKey credentials =>
        "Auth.sharedKey(" ++ reprStr credentials.accountName ++ ", <redacted>)"
    | .serviceSas _ => "Auth.serviceSas(<redacted>)"
    | .sharedKeyLite credentials =>
        "Auth.sharedKeyLite(" ++ reprStr credentials.accountName ++ ", <redacted>)"
    | .accountSas _ => "Auth.accountSas(<redacted>)"
    | .userDelegationSas _ => "Auth.userDelegationSas(<redacted>)"
    | .bearer _ => "Auth.bearer(<redacted>)"

/-- Why a request was not attempted. Each constructor names a distinct refusal, so a caller can
tell a missing implementation from a malformed request. -/
inductive Unsupported where
  /-- `ListBuckets` is an S3 operation; Azure has container listing instead. -/
  | bucketListing
  /-- A service SAS cannot authorize `List Containers` or another container operation. -/
  | containerServiceSas
  /-- The service-SAS URL names a version this client does not sign. The refusal carries no
  version text, because a query value can be bearer material. -/
  | serviceSasVersion
  /-- The service-SAS URL is not blob-scoped (`sr=b`). The refusal carries no resource text. -/
  | serviceSasResource
  /-- The service-SAS URL is missing a required query field. -/
  | serviceSasMissingField (name : String)
  /-- Shared Key Lite is not implemented. -/
  | sharedKeyLite
  /-- Account SAS is not implemented. -/
  | accountSas
  /-- User-delegation SAS is not implemented. -/
  | userDelegationSas
  /-- Entra bearer authentication is not implemented. -/
  | bearer
deriving Repr, BEq

/-- One runtime's Azure client: the service endpoint, the authorization form, and the clock
effect that supplies the epoch second Shared Key signs. -/
structure Client (m : Type → Type) where
  endpoint : Endpoint
  auth : Auth
  clock : m Nat

/-! ## Failures -/

/-- Why an Azure operation did not return a result. Each constructor preserves the layer that
refused; none of them rewrites a failure into a successful value. -/
inductive Failure where
  /-- The carrier failed during the exchange or while reading a response body. -/
  | transport (cause : Blob.TransportError)
  /-- The operation produced a request this module refused to build. -/
  | build (detail : String)
  /-- The Shared Key signer refused the request. -/
  | sign (detail : String)
  /-- A completed HTTP non-success response with no decoded provider error. For service-SAS this
  is the whole answer once any applicable response body has been read successfully, even if it
  parses as an Azure `<Error>`; a customer-provided-key `PUT` or `GET` non-success is always this
  constructor, whether or not its body would have decoded or its drain reports a carrier
  failure. For Shared Key it also covers a response without an error document (as a `HEAD`
  answer often does). Exchange or body-read failures use `transport`. -/
  | status (status : Http.Status)
  /-- A conditional blob write lost its race: the service answered `409` or `412` because the
  precondition no longer held. The status is preserved and no provider document is decoded,
  because the caller's next move follows from the lost race rather than from the body. -/
  | conflict (status : Http.Status)
  /-- A `.matches` conditional blob write answered `404`: the blob was deleted after the caller
  read its token, so the caller re-creates rather than re-reads. The status is preserved and no
  provider document is decoded. -/
  | notFound (status : Http.Status)
  /-- A completed Shared Key non-success response whose body decoded as an Azure `<Error>`
  document; its provider Code and Message are in `response`. A completed service-SAS non-success
  response, and any customer-provided-key non-success, uses `status` instead. -/
  | service (status : Http.Status) (response : Blob.Azure.Xml.ErrorResponse)
  /-- A completed Shared Key non-success response whose body did not parse as an Azure `<Error>`
  document; `error` is the parse diagnostic. A completed service-SAS non-success response, and any
  customer-provided-key non-success, uses `status` instead; exchange or body-read failures use
  `transport`. -/
  | responseDecode (status : Http.Status) (error : Blob.Azure.Xml.Error)
  /-- A successful status's body was not the expected Azure document. -/
  | xml (status : Http.Status) (error : Blob.Azure.Xml.Error)
  /-- The shared write precondition was refused before a request was built: the capability, the
  token kind, or the combination of condition sources cannot be honored. -/
  | precondition (refusal : Blob.Condition.Refusal)
  /-- The operation or its authorization form is not implemented. -/
  | unsupported (reason : Unsupported)
deriving Repr

/-! ## Response values -/

/-- The metadata a blob response carries. `etag` keeps its quotes, because Azure echoes it
verbatim. `version` is that same response `ETag` as the shared opaque token, so a caller can
pass it to a `.matches` precondition without a second request; both fields come from the one
header, which makes `version` exactly `some (.etag etag)` when an ETag was sent.
`userMetadata` holds the `x-ms-meta-*` fields with the prefix removed, in response order. -/
structure Metadata where
  etag : Option String := none
  /-- The same `ETag` as a shared version token, or `none` when the response carried none. -/
  version : Option Blob.Condition.PreconditionToken := none
  contentType : Option String := none
  contentLength : Option Nat := none
  lastModified : Option String := none
  blobType : Option String := none
  userMetadata : Array (String × String) := #[]
deriving Repr, BEq

/-- One blob read, once its head has been received. `stream` is the live body and the caller
owns it: pull the pieces it wants to completion, or call `close` when abandoning the read. -/
structure GetResult (m : Type → Type) where
  status : Http.Status
  metadata : Metadata
  stream : Blob.Stream m

/-- One block in a block-blob upload. `id` is the protocol's block identifier text, supplied
unchanged; stage and commit use exactly the same value for the same blob. Azure requires the
identifier to be base64 text, but this layer neither re-encodes nor rewrites it. -/
structure Block where
  id : String
  data : ByteArray

/-- The options of a `List Containers` request. `namePrefix` is sent as the `prefix` query
field, and `marker` is the `nextMarker` a previous page returned. -/
structure ListContainersOptions where
  namePrefix : Option String := none
  marker : Option String := none
deriving Repr

/-- The options of a `List Blobs` request. `namePrefix` narrows the names and is sent as the
`prefix` query field, `delimiter` groups them into common prefixes, and `marker` is the
`nextMarker` a previous page returned; each is sent under its own query field. `includeVersions`
sends `include=versions`, so the page carries the blob versions the account has enabled, not
only the current one. -/
structure ListBlobsOptions where
  namePrefix : Option String := none
  delimiter : Option String := none
  marker : Option String := none
  includeVersions : Bool := false
deriving Repr

/-! ## Service-SAS URLs -/

/-- The fields of the supported `2012-02-12` blob service SAS. Start and expiry are supplied in
the protocol's own date spelling; an empty start is omitted, as is an empty identifier. -/
structure ServiceSasOptions where
  signedPermissions : String
  signedStart : String := ""
  signedExpiry : String
  signedIdentifier : String := ""
  signedVersion : String := serviceSasVersion
deriving Repr

private structure SasUrlImpl where
  UrlType : Type
  ofUrl : Http.Url → UrlType
  toUrl : UrlType → Http.Url

private opaque sasUrlImpl : SasUrlImpl :=
  { UrlType := Http.Url, ofUrl := id, toUrl := id }

/-- A blob service-SAS URL. The query carries the signature, so the value is bearer material:
`render` writes the complete link deliberately, while `Repr` names only the value. The public type
is a projection of a private opaque carrier, so this module never unfolds it and downstream
`cases` on `SasUrl` meets a stuck projection instead of a constructor; a public structure would
still export a recursor that anonymous `cases` could eliminate. -/
def SasUrl : Type := sasUrlImpl.UrlType

namespace SasUrl

/-- The complete URL text, including `sig`. Give it only to the party that must use the link. -/
def render (sas : SasUrl) : String := (sasUrlImpl.toUrl sas).render

/-- Wrap the finished URL; construction stays inside this module. -/
private def ofUrl (url : Http.Url) : SasUrl := sasUrlImpl.ofUrl url

end SasUrl

/-- Bearer material stays out of `Repr`; `render` is the only way to obtain the link text. -/
instance : Repr SasUrl where
  reprPrec _ _ := "<azure-service-sas redacted>"

/-! ## Capability declaration -/

/-- What this Azure backend implements and what it refuses. The flags agree with the typed
`Unsupported` outcomes: a `false` flag names an operation or authorization form that returns
`Failure.unsupported` rather than attempting a guessed request. This is Azure's own capability
set; it does not claim S3 compatibility. -/
structure Capabilities where
  putBlob : Bool := true
  getBlob : Bool := true
  headBlob : Bool := true
  deleteBlob : Bool := true
  uploadBlocks : Bool := true
  createContainer : Bool := true
  listContainers : Bool := true
  listBlobs : Bool := true
  deleteContainer : Bool := true
  listBuckets : Bool := false
  sharedKey : Bool := true
  serviceSas : Bool := true
  containerServiceSas : Bool := false
  sharedKeyLite : Bool := false
  accountSas : Bool := false
  userDelegationSas : Bool := false
  bearer : Bool := false
deriving Repr, BEq

/-- The capability set of this backend. -/
def capabilities : Capabilities := {}

/-! ## URL construction -/

/-- The container's URL. -/
def containerUrl (endpoint : Endpoint) (container : String) : Url :=
  { scheme := endpoint.scheme
    host := endpoint.host
    port := endpoint.port
    path := "/" ++ encodePathSegment container }

/-- The blob's URL. The blob name is encoded from UTF-8 with `/` preserved as a separator, so a
nested blob name keeps its path structure and is encoded exactly once. -/
def blobUrl (endpoint : Endpoint) (blob : BlobRef) : Url :=
  { scheme := endpoint.scheme
    host := endpoint.host
    port := endpoint.port
    path := "/" ++ encodePathSegment blob.container ++ "/" ++ encodePath blob.blob }

/-- The service root, where container listing lives. -/
private def serviceUrl (endpoint : Endpoint) : Url :=
  { scheme := endpoint.scheme, host := endpoint.host, port := endpoint.port, path := "/" }

/-! ## Request construction -/

/-- Build one request and add `x-ms-version`. A header that cannot be written is a build
failure rather than a malformed request on the wire. -/
private def buildRequest (method : Method) (url : Url)
    (headers : Array (String × String)) (body : ByteArray := .empty) :
    Except Failure Request := do
  let mut built : Array Header := #[]
  for (name, value) in #[("x-ms-version", apiVersion)] ++ headers do
    match Header.of? name value with
    | .ok header => built := built.push header
    | .error _ => throw (.build s!"the operation produced an invalid header {name}")
  pure { method, url, headers := built, body }

private def contentLengthHeader (size : Nat) : String × String :=
  ("Content-Length", toString size)

/-- Why the block-list document could not be produced. The writer refuses a name, a character,
a repeated attribute, or a document past its byte limit; each refusal is a request this module
could not build. -/
private def writerFailure (error : LexPat.Writer.Error) : Failure :=
  match error with
  | .invalidName name =>
      .build s!"the block-list document name {repr name} is not an XML name"
  | .invalidChar scalar =>
      .build s!"the block-list document carries the character U+{scalar} outside XML 1.0"
  | .duplicateAttribute name =>
      .build s!"the block-list document repeats the attribute {repr name}"
  | .limitExceeded limit =>
      .build s!"the block-list document exceeds the {limit}-byte limit"

/-- The `Put Block List` document: one `Latest` entry per staged identifier, in upload order.
Text escaping and the byte bound are the pinned `LexPat.Writer`'s, using the same fixed limit
this client applies to the XML documents it accepts. -/
private def blockListBody (blockIds : Array String) : Except Failure ByteArray :=
  let root : LexPat.Writer.Element :=
    { name := "BlockList"
      children := blockIds.map fun id =>
        .element { name := "Latest", children := #[.text id] } }
  match LexPat.Writer.serialize Blob.Xml.maxDocumentBytes root with
  | .ok body => .ok body
  | .error error => .error (writerFailure error)

/-! ## Response helpers -/

/-- A response status in the 2xx range. -/
private def isSuccess (status : Status) : Bool :=
  200 ≤ status.code && status.code < 300

private def headerValue? (headers : Array Header) (name : String) : Option String :=
  headers.findSome? fun header => if header.nameEq name then some header.value else none

/-- The blob metadata carried by a response head, including the `x-ms-meta-*` fields with their
prefix removed. -/
private def metadataOfHeaders (headers : Array Header) : Metadata :=
  let etag := headerValue? headers "etag"
  let userMetadata := headers.foldl (fun fields header =>
    let name := header.name.toLower
    if name.startsWith "x-ms-meta-" then
      fields.push (name.drop 10 |>.toString, header.value)
    else
      fields) #[]
  { etag := etag
    version := etag.map Blob.Condition.PreconditionToken.etag
    contentType := headerValue? headers "content-type"
    contentLength := (headerValue? headers "content-length").bind String.toNat?
    lastModified := headerValue? headers "last-modified"
    blobType := headerValue? headers "x-ms-blob-type"
    userMetadata }

/-- Decode a non-success response body onto the provider's typed error, or report why the body
was not an Azure error document. An empty body, which `HEAD` failures commonly carry, keeps the
status alone. -/
private def failureFromBody (status : Status) (body : ByteArray) : Failure :=
  if body.size == 0 then
    .status status
  else
    match Blob.Azure.Xml.parseErrorResponse body with
    | .ok response => .service status response
    | .error error => .responseDecode status error

/-- One hexadecimal digit's value, or none when `digit` is not a digit. -/
private def hexDigitOfNat? (digit : Nat) : Option UInt8 :=
  if 48 ≤ digit && digit ≤ 57 then some (UInt8.ofNat (digit - 48))
  else if 65 ≤ digit && digit ≤ 70 then some (UInt8.ofNat (digit - 55))
  else if 97 ≤ digit && digit ≤ 102 then some (UInt8.ofNat (digit - 87))
  else none

/-- One hexadecimal character's value, or none when `c` is not a digit. -/
private def hexDigitValue? (c : Char) : Option UInt8 :=
  hexDigitOfNat? c.toNat

/-- One hexadecimal octet's value, or none when `byte` is not a digit. -/
private def hexDigitByteValue? (byte : UInt8) : Option UInt8 :=
  hexDigitOfNat? byte.toNat

/-- Decode the percent escapes of a raw query value into the bytes they denote. A malformed
escape or a character outside one octet returns none, because a partial decoding would not name
every spelling of the value. -/
private def percentDecodeBytes? (text : String) : Option ByteArray :=
  let rec go (chars : List Char) (out : Array UInt8) : Option (Array UInt8) :=
    match chars with
    | [] => some out
    | '%' :: high :: low :: rest =>
        match hexDigitValue? high, hexDigitValue? low with
        | some h, some l => go rest (out.push (h * 16 + l))
        | _, _ => none
    | '%' :: _ => none
    | c :: rest =>
        if c.toNat < 256 then go rest (out.push (UInt8.ofNat c.toNat))
        else none
  (go text.toList #[]).map ByteArray.mk

/-- The signature spellings of one raw query value: the wire text itself, its percent-encoded
form, and the decoded text it denotes. An empty value, or one whose escapes cannot be decoded
fully, yields none because a partial decoding would not name every spelling. -/
private def rawSignatureSpellings (value : String) : Option (Array ByteArray) :=
  if value.isEmpty then
    none
  else
    match percentDecodeBytes? value with
    | none => none
    | some decoded =>
        some #[String.toUTF8 (Http.percentEncode value), String.toUTF8 value, decoded]

/-- The spellings a service-SAS signature takes in a request target. Exactly one `sig` field
carrying a value must be present: none, a bare or empty one, or more than one field is ambiguous,
so its spellings are unknown and no set is returned. A decoded pair is scrubbed in its plain
form, its wire form, and the form in which an echoed URL encodes the wire value again; a raw
query is scrubbed in its wire form, that form's percent encoding, and the decoded text. The
decoded value is appended last, so the same array also names the octets whose literal and `%HH`
mixes the scrubber matches. -/
private def serviceSasSignatureSpellings (url : Url) : Option (Array ByteArray) :=
  match url.query with
  | .empty => none
  | .params pairs =>
      match (pairs.filter (fun pair => pair.1 == "sig")).toList with
      | [(_, value)] =>
          if value.isEmpty then
            none
          else
            some #[String.toUTF8 (Http.percentEncode (Http.percentEncode value)),
                   String.toUTF8 (Http.percentEncode value),
                   String.toUTF8 value]
      | _ => none
  | .raw _ =>
      match (Http.Query.encodedPairs url.query).filter (fun pair => pair.1 == "sig") |>.toList with
      | [(_, some value)] => rawSignatureSpellings value
      | _ => none

/-- The decoded signature octets the spellings denote. `serviceSasSignatureSpellings` appends the
decoded value last in either query form, so its last entry is the octet string every literal and
`%HH` mix represents. An empty entry yields none, because it would name no signature at all. -/
private def decodedSignatureBytes (spellings : Array ByteArray) : Option ByteArray :=
  match spellings[spellings.size - 1]? with
  | some raw => if raw.isEmpty then none else some raw
  | none => none

/-- Whether `needle` occurs in `hay` at `start`, compared one byte at a time. -/
private partial def bytesMatchFrom (hay needle : ByteArray) (start offset : Nat) : Bool :=
  if offset < needle.size then
    start + offset < hay.size &&
      hay.data.getD (start + offset) 0 == needle.data.getD offset 0 &&
      bytesMatchFrom hay needle start (offset + 1)
  else
    true

/-- Whether `needle` occurs in `hay` at `start`. -/
private def bytesMatchAt (hay needle : ByteArray) (start : Nat) : Bool :=
  start + needle.size ≤ hay.size && bytesMatchFrom hay needle start 0

/-- The octet a `%HH` escape at `index` denotes, or none when those bytes do not form one. Hex
digits are accepted in either case, as the URI grammar allows. -/
private def percentByteAt? (body : ByteArray) (index : Nat) : Option UInt8 :=
  if body.data.getD index 0 != (0x25 : UInt8) then
    none
  else
    match hexDigitByteValue? (body.data.getD (index + 1) 0),
        hexDigitByteValue? (body.data.getD (index + 2) 0) with
    | some high, some low => some (high * 16 + low)
    | _, _ => none

/-- The end of a mixed representation of `raw` that starts at `bodyPos`, or none when the bytes
there do not spell the whole signature. A valid `%HH` escape is only ever its decoded octet: if
that octet is not the expected one, or the rest of the signature does not follow it, there is no
match rather than a reinterpretation of its leading `%` as a literal signature octet. Literal
matching is used where the `%` does not begin a valid escape, and the exact spellings still cover
a literal appearance of the decoded signature text. -/
private partial def rawMatchFrom (body raw : ByteArray) (bodyPos rawPos : Nat) :
    Option Nat :=
  if rawPos ≥ raw.size then
    some bodyPos
  else if bodyPos ≥ body.size then
    none
  else
    let byte := raw.data.getD rawPos 0
    match percentByteAt? body bodyPos with
    | some escaped =>
        if escaped == byte then
          rawMatchFrom body raw (bodyPos + 3) (rawPos + 1)
        else
          none
    | none =>
        if body.data.getD bodyPos 0 == byte then
          rawMatchFrom body raw (bodyPos + 1) (rawPos + 1)
        else
          none

/-- Read one byte at encoding depth `depth` from `body` starting at `pos`, with the source
position after the unit that produced it. At depth zero the source byte is the byte. At a deeper
level, when the byte read from the previous level is `%` and the next two previous-level bytes
are hex digits, the three denote that escape's octet; otherwise the `%` stands alone and the
position advances only past the unit that produced it. -/
private partial def decodedByteAt (body : ByteArray) (pos depth : Nat) :
    Option (UInt8 × Nat) :=
  if depth == 0 then
    if pos < body.size then
      some (body.data.getD pos 0, pos + 1)
    else
      none
  else
    match decodedByteAt body pos (depth - 1) with
    | none => none
    | some (first, afterFirst) =>
        if first == (0x25 : UInt8) then
          match decodedByteAt body afterFirst (depth - 1) with
          | some (high, afterHigh) =>
              match decodedByteAt body afterHigh (depth - 1) with
              | some (low, afterLow) =>
                  match hexDigitByteValue? high, hexDigitByteValue? low with
                  | some highValue, some lowValue =>
                      some (highValue * 16 + lowValue, afterLow)
                  | _, _ => some ((0x25 : UInt8), afterFirst)
              | none => some ((0x25 : UInt8), afterFirst)
          | none => some ((0x25 : UInt8), afterFirst)
        else
          some (first, afterFirst)

/-- Compare successive bytes decoded at one depth from `body` against `raw`, from `pos` and
`rawPos`; return the original source position after the last consumed unit. -/
private partial def rawMatchAtDepthFrom (body raw : ByteArray) (depth pos rawPos : Nat) :
    Option Nat :=
  if rawPos == raw.size then
    some pos
  else
    match decodedByteAt body pos depth with
    | some (byte, next) =>
        if byte == raw.data.getD rawPos 0 then
          rawMatchAtDepthFrom body raw depth next (rawPos + 1)
        else
          none
    | none => none

/-- Match `raw` against `body` decoded through `depth` percent layers, returning the source end. -/
private def rawMatchAtDepth (body raw : ByteArray) (start depth : Nat) : Option Nat :=
  if raw.isEmpty then none else rawMatchAtDepthFrom body raw depth start 0

/-- The longer of two optional source ends. -/
private def longest? : Option Nat → Option Nat → Option Nat
  | some first, some second => some (if first < second then second else first)
  | some endPos, none => some endPos
  | none, some endPos => some endPos
  | none, none => none

/-- The longest source end among the decoded-byte depths `depth` through `maximum`, carried
forward with the best end so far. Tail recursive, so a scan position builds no depth list. -/
private partial def layeredMatchBest (body raw : ByteArray) (start maximum depth : Nat)
    (best : Option Nat) : Option Nat :=
  if depth > maximum then
    best
  else
    let best :=
      match rawMatchAtDepth body raw start depth with
      | some endPos => longest? best (some endPos)
      | none => best
    layeredMatchBest body raw start maximum (depth + 1) best

/-- The end of the longest signature representation that begins at `start`, or none when the
document carries none there. An exact wire or encoded spelling is matched by its own bytes; every
spelling is also matched by a mixed literal/`%HH` rendering, and the raw signature is matched
through each bounded percent-decoding depth, so a nested escape with varied hex case is caught. -/
private def signatureMatchEnd? (body raw : ByteArray) (spellings : Array ByteArray)
    (start : Nat) : Option Nat :=
  let exactBest : Option Nat :=
    spellings.foldl (fun best needle =>
      if !needle.isEmpty && bytesMatchAt body needle start then
        let candidate := start + needle.size
        match best with
        | some current => some (if current < candidate then candidate else current)
        | none => some candidate
      else
        best) none
  let mixedBest : Option Nat :=
    spellings.foldl (fun best needle =>
      if needle.isEmpty then
        best
      else
        match rawMatchFrom body needle start 0 with
        | some endPos =>
            match best with
            | some current => some (if current < endPos then endPos else current)
            | none => some endPos
        | none => best)
      (if raw.isEmpty then none else rawMatchFrom body raw start 0)
  let layeredBest : Option Nat :=
    layeredMatchBest body raw start spellings.size 0 none
  let best := longest? (longest? exactBest mixedBest) layeredBest
  match best with
  | some endPos => if start < endPos then some endPos else none
  | none => none

/-- Whether any representation of the signature occurs from `start` onward. -/
private partial def containsSignatureFrom (body raw : ByteArray)
    (spellings : Array ByteArray) (start : Nat) : Bool :=
  if start < body.size then
    match signatureMatchEnd? body raw spellings start with
    | some _ => true
    | none => containsSignatureFrom body raw spellings (start + 1)
  else
    false

/-- Drop each occurrence of a signature representation, copying every other byte unchanged. A
match is skipped by its own end, so no byte of it survives and no surrounding byte is removed. -/
private partial def scrubSignatureFrom (body raw : ByteArray)
    (spellings : Array ByteArray) (start : Nat) (out : Array UInt8) : Array UInt8 :=
  if h : start < body.size then
    match signatureMatchEnd? body raw spellings start with
    | some endPos => scrubSignatureFrom body raw spellings endPos out
    | none => scrubSignatureFrom body raw spellings (start + 1) (out.push (body.get start h))
  else
    out

/-- Scrub the signature's exact spellings and their mixed literal/`%HH` representations from an
error document, leaving every other byte as it arrived. A document that carries no representation
is returned unchanged rather than copied. -/
private def scrubServiceSasBody (body raw : ByteArray) (spellings : Array ByteArray) :
    ByteArray :=
  if containsSignatureFrom body raw spellings 0 then
    ByteArray.mk (scrubSignatureFrom body raw spellings 0 #[])
  else
    body

/-- The decoded-document text each spelling denotes. A spelling that is not valid UTF-8 cannot
denote text in a parsed document, so it yields none and the caller withholds the document rather
than publishing fields that might still carry the signature. -/
private partial def textSpellingsFrom (spellings : Array ByteArray) (index : Nat)
    (out : Array String) : Option (Array String) :=
  if index < spellings.size then
    match String.fromUTF8? spellings[index]! with
    | none => none
    | some text =>
        if text.isEmpty then
          textSpellingsFrom spellings (index + 1) out
        else
          textSpellingsFrom spellings (index + 1) (out.push text)
  else
    some out

/-- Whether `needle` is a prefix of `hay`. -/
private partial def textStartsWith (hay needle : List Char) : Bool :=
  match needle with
  | [] => true
  | c :: cs =>
      match hay with
      | [] => false
      | d :: ds => c == d && textStartsWith ds cs

/-- Whether any needle's text starts at the head of `chars`. -/
private def textAt (chars : List Char) (needles : Array String) : Bool :=
  needles.any fun needle => !needle.isEmpty && textStartsWith chars needle.toList

/-- Whether any needle's text occurs anywhere in `chars`. -/
private partial def textContainsFrom (chars : List Char) (needles : Array String) : Bool :=
  match chars with
  | [] => false
  | _ :: rest => if textAt chars needles then true else textContainsFrom rest needles

/-- Drop each occurrence of a needle's text, copying every other character unchanged. The
spellings arrive longest first, so a match is skipped by its own length. -/
private partial def scrubTextFrom (chars : List Char) (needles : Array String)
    (out : List Char) : List Char :=
  match chars with
  | [] => out.reverse
  | c :: rest =>
      match needles.findSome? (fun needle =>
          if needle.isEmpty then none
          else if textStartsWith chars needle.toList then some needle else none) with
      | some needle => scrubTextFrom (chars.drop needle.toList.length) needles out
      | none => scrubTextFrom rest needles (c :: out)

/-- Remove every occurrence of a needle's text, repeating until none remains so a removal cannot
expose a new spelling across the join. A pass that fails to shorten the text yields none, which
keeps the caller from publishing a field that was not fully scrubbed. -/
private partial def scrubTextFixpoint (chars : List Char) (needles : Array String) :
    Option (List Char) :=
  let scrubbed := scrubTextFrom chars needles []
  if textContainsFrom scrubbed needles then
    if scrubbed.length < chars.length then
      scrubTextFixpoint scrubbed needles
    else
      none
  else
    some scrubbed

/-- Scrub the signature spellings from one decoded provider field. Every unrelated character is
kept; a field that cannot be scrubbed fully yields none. -/
private def scrubServiceSasText (text : String) (needles : Array String) : Option String :=
  (scrubTextFixpoint text.toList needles).map String.ofList

/-- Remove every representation of the signature from a byte sequence, repeating until none
remains so a removal cannot expose a new representation across the join. A pass that fails to
shorten the bytes yields none, which keeps the caller from publishing a field that was not fully
scrubbed. -/
private partial def scrubSignatureFixpoint (bytes raw : ByteArray)
    (spellings : Array ByteArray) : Option ByteArray :=
  let scrubbed := scrubServiceSasBody bytes raw spellings
  if containsSignatureFrom scrubbed raw spellings 0 then
    if scrubbed.size < bytes.size then
      scrubSignatureFixpoint scrubbed raw spellings
    else
      none
  else
    some scrubbed

/-- Scrub the signature from one decoded provider field with the same matcher the document bytes
use. The field is matched as its UTF-8 bytes, so an escape spelling that arrived through a
character reference is removed alongside the exact spellings; a result that is not valid UTF-8
yields none, and the document is withheld. -/
private def scrubServiceSasDecodedText (text : String) (raw : ByteArray)
    (spellings : Array ByteArray) : Option String :=
  match scrubSignatureFixpoint (String.toUTF8 text) raw spellings with
  | some scrubbed => String.fromUTF8? scrubbed
  | none => none

/-- Scrub the signature spellings from a decoded provider error. The pre-parse byte scrub cannot
see a spelling the document expresses as a character reference, so both fields are scrubbed
again after parsing: first as exact text needles, then as UTF-8 bytes with the same percent-aware
matcher, until no representation remains. If that cannot be done, the document is withheld. -/
private def scrubServiceSasResponse (response : Blob.Azure.Xml.ErrorResponse)
    (raw : ByteArray) (spellings : Array ByteArray) :
    Option Blob.Azure.Xml.ErrorResponse := do
  let needles ← textSpellingsFrom spellings 0 #[]
  let code ← scrubServiceSasText response.code needles
  let message ← scrubServiceSasText response.message needles
  let code ← scrubServiceSasDecodedText code raw spellings
  let message ← scrubServiceSasDecodedText message raw spellings
  pure { code, message }

/-- A non-success body stands in for the provider's own failure. For a service-SAS exchange the
provider's document is never published: the pre-parse byte scrub and the decoded Code/Message
scrub run as defense-in-depth, but the answer is always the status alone, whether or not those
passes complete. A body that does not decode to an Azure `<Error>` takes the same status-only
path, so a parser diagnostic is never returned either. Shared Key failures keep the decoded
provider document. A customer-provided-key request never reaches this function: its operation
takes the status-only branch before any body read or decode. -/
private def failureFromResponse (serviceSas : Bool) (url : Url) (status : Status)
    (body : ByteArray) : Failure :=
  if !serviceSas then
    failureFromBody status body
  else
    match serviceSasSignatureSpellings url with
    | none => .status status
    | some spellings =>
        match decodedSignatureBytes spellings with
        | none => .status status
        | some raw =>
            match failureFromBody status (scrubServiceSasBody body raw spellings) with
            | .service _ response =>
                match scrubServiceSasResponse response raw spellings with
                | some _ => .status status
                | none => .status status
            | _ => .status status

/-- A buffered exchange succeeds only on a 2xx status; anything else carries an error document
or nothing. A status-only exchange (a customer-provided-key request) answers with the status
alone and never decodes its body. A service-SAS failure is scrubbed of the signature before it
is decoded. -/
private def checkBuffered (serviceSas statusOnly : Bool) (url : Url) (response : Response) :
    Except Failure Response :=
  if isSuccess response.status then
    .ok response
  else if statusOnly then
    .error (.status response.status)
  else
    .error (failureFromResponse serviceSas url response.status response.body)

/-! ## Authorization planning -/

/-- The implemented authorization forms an operation can use. -/
private inductive Mode where
  | sharedKey (credentials : Credentials)
  | serviceSas

/-- Whether this form is the service SAS, whose failure documents carry the signature. -/
private def Mode.isServiceSas : Mode → Bool
  | .serviceSas => true
  | .sharedKey _ => false

/-- One operation's target URL and the authorization form that will be applied after the
request is fully built. -/
private structure BlobPlan where
  mode : Mode
  url : Url

/-- The query value of `name`, in either the constructing form's decoded pairs or the received
form's encoded text. The received form is read through the shared `Http.Query.encodedPairs`,
which keeps the wire spelling, order, duplicates, and a value's first `=`. The first matching
pair is the one read, so a bare field has no value here even when a later duplicate carries one.
The service-SAS fields this client inspects (`sv`, `sr`, `sig`) keep their plain spelling through
either representation. -/
private def queryField? (url : Url) (name : String) : Option String :=
  match url.query with
  | .empty => none
  | .params pairs => (pairs.find? (fun pair => pair.1 == name)).map (fun pair => pair.2)
  | .raw _ =>
      ((Http.Query.encodedPairs url.query).find? fun pair => pair.1 == name).bind
        (fun pair => pair.2)

/-- Whether the URL renders to an origin-form request target `Http.Wire` will accept: one
starting with `/`, with no literal `#`, and made only of characters in `0x21` through `0x7E`.
Percent-encoded data such as `%23` is ordinary ASCII and stays accepted. -/
private def hasOriginFormTarget (url : Url) : Bool :=
  let target := Http.Wire.requestTarget url
  target.startsWith "/" &&
    !target.toList.any (fun c => c == '#') &&
    target.toList.all (fun c => decide (0x21 ≤ c.toNat ∧ c.toNat ≤ 0x7E))

/-- Validate a blob-scoped service-SAS URL and make it the operation's target. The URL must
render to an origin-form request target, carry `sv=2012-02-12`, `sr=b`, and a nonempty `sig`, and
its path must address the requested blob; anything else is refused without a request. A service
SAS URL is bearer material, and `Http.Wire`'s malformed-target refusal carries the whole target,
so an unusable target is refused here first with a fixed detail that names no part of the URL. -/
private def serviceSasPlan (url : Url) (blob : BlobRef) (endpoint : Endpoint) :
    Except Failure BlobPlan := do
  if !hasOriginFormTarget url then
    throw (.build "the service SAS URL has an invalid request target")
  match queryField? url "sv" with
  | none => throw (.unsupported (.serviceSasMissingField "sv"))
  | some version =>
      if version != serviceSasVersion then
        throw (.unsupported .serviceSasVersion)
  match queryField? url "sr" with
  | none => throw (.unsupported (.serviceSasMissingField "sr"))
  | some resource =>
      if resource != "b" then
        throw (.unsupported .serviceSasResource)
  match queryField? url "sp" with
  | none => throw (.unsupported (.serviceSasMissingField "sp"))
  | some permissions =>
      if permissions.isEmpty then
        throw (.unsupported (.serviceSasMissingField "sp"))
  match queryField? url "se" with
  | none => throw (.unsupported (.serviceSasMissingField "se"))
  | some expiry =>
      if expiry.isEmpty then
        throw (.unsupported (.serviceSasMissingField "se"))
  match queryField? url "sig" with
  | none => throw (.unsupported (.serviceSasMissingField "sig"))
  | some signature =>
      if signature.isEmpty then
        throw (.unsupported (.serviceSasMissingField "sig"))
  if url.path != (blobUrl endpoint blob).path then
    throw (.build "the service SAS URL does not address the requested blob")
  pure { mode := .serviceSas, url }

/-- Choose the target and authorization form for a blob operation. -/
private def blobPlan (client : Client m) (blob : BlobRef) : Except Failure BlobPlan :=
  match client.auth with
  | .sharedKey credentials =>
      .ok { mode := .sharedKey credentials, url := blobUrl client.endpoint blob }
  | .serviceSas url => serviceSasPlan url blob client.endpoint
  | .sharedKeyLite _ => .error (.unsupported .sharedKeyLite)
  | .accountSas _ => .error (.unsupported .accountSas)
  | .userDelegationSas _ => .error (.unsupported .userDelegationSas)
  | .bearer _ => .error (.unsupported .bearer)

/-- Choose the authorization form for a container operation. Container operations require
Shared Key; every other form, including service SAS, is refused. -/
private def containerMode (client : Client m) : Except Failure Mode :=
  match client.auth with
  | .sharedKey credentials => .ok (.sharedKey credentials)
  | .serviceSas _ => .error (.unsupported .containerServiceSas)
  | .sharedKeyLite _ => .error (.unsupported .sharedKeyLite)
  | .accountSas _ => .error (.unsupported .accountSas)
  | .userDelegationSas _ => .error (.unsupported .userDelegationSas)
  | .bearer _ => .error (.unsupported .bearer)

/-! ## Sending -/

/-- Apply the plan's authorization. Shared Key reads the client's clock and signs; a service-SAS
request already carries its authorization and is sent unchanged. -/
private def authorize {m : Type → Type} [Monad m] (client : Client m) (mode : Mode)
    (request : Request) : m (Except Failure Request) := do
  match mode with
  | .serviceSas => pure (.ok request)
  | .sharedKey credentials =>
      let timestamp ← client.clock
      match Blob.Azure.Auth.signSharedKey
          { request, credentials, epochSeconds := timestamp } with
      | .ok signed =>
          pure (.ok (Blob.Azure.Auth.SignedRequest.toHttpRequest signed))
      | .error detail => pure (.error (.sign detail))

/-- A transport failure for one exchange. A service-SAS request carries its authorization in the
target URL, so a runtime diagnostic could quote bearer material; its cause is replaced by a
fixed detail. Every other form keeps the cause unchanged. -/
private def transportFailure (serviceSas : Bool) (cause : Blob.TransportError) : Failure :=
  if serviceSas then
    .transport (.failed "service SAS transport failed")
  else
    .transport cause

/-- The typed lost-race outcome of one conditional blob write, decided from the status alone. A
`409` or `412` means the service refused the condition. A `404` answers a `.matches` write whose
blob was deleted after the caller read its token, so the caller re-creates instead of
re-reading. Any other status, and any write without a precondition, keeps the operation's
ordinary failure handling. -/
private def conditionalPutFailure (precondition : Blob.Condition.Precondition) (status : Status) :
    Option Failure :=
  match precondition, status.code with
  | _, 409 => some (.conflict status)
  | _, 412 => some (.conflict status)
  | .matches _, 404 => some (.notFound status)
  | _, _ => none

/-- A buffered exchange, with the operation's authorization applied first. A success is
returned; a non-success is decoded from its body onto the typed failure, unless the caller asks
for the status alone. A conditional write's lost-race status answers with its typed outcome
before any body is decoded. -/
private def sendBuffered {m : Type → Type} [Monad m] [Blob.Transport m]
    (client : Client m) (mode : Mode) (request : Request) (statusOnly : Bool := false)
    (conditional : Option Blob.Condition.Precondition := none) :
    m (Except Failure Response) := do
  match ← authorize client mode request with
  | .error failure => pure (.error failure)
  | .ok authorized =>
      match ← Blob.Transport.buffered authorized with
      | .error cause => pure (.error (transportFailure mode.isServiceSas cause))
      | .ok response =>
          match conditional.bind
              (fun precondition => conditionalPutFailure precondition response.status) with
          | some failure => pure (.error failure)
          | none => pure (checkBuffered mode.isServiceSas statusOnly authorized.url response)

/-- A streaming exchange, with authorization applied first. The returned stream is the live
body; a non-success is read and decoded by the caller. -/
private def sendStreaming {m : Type → Type} [Monad m] [Blob.Transport m]
    (client : Client m) (mode : Mode) (request : Request) :
    m (Except Failure (Blob.Stream m)) := do
  match ← authorize client mode request with
  | .error failure => pure (.error failure)
  | .ok authorized =>
      match ← Blob.Transport.streaming authorized with
      | .error cause => pure (.error (transportFailure mode.isServiceSas cause))
      | .ok stream => pure (.ok stream)

/-- The outcome of draining a streamed non-success body. A body within the document bound is
retained; a larger one is reported by its total size instead of being assembled. -/
private inductive DrainedBody where
  /-- The body did not exceed `Blob.Xml.maxDocumentBytes`. -/
  | complete (body : ByteArray)
  /-- The body exceeded `Blob.Xml.maxDocumentBytes`; `actual` is its full byte count. -/
  | overLimit (actual : Nat)
deriving Inhabited

/-- A value of the partial drain's result type exists for every monad, so its recursion needs no
extra constraint on the transport or monad API. -/
private instance drainResultNonempty {m : Type → Type} [Monad m] :
    Nonempty (m (Except Failure DrainedBody)) :=
  ⟨pure (.ok (.complete ByteArray.empty))⟩

/-- Read a streamed response body to completion, retaining at most the XML document bound. Only
an error document is read this way; an object body is handed to the caller as the live stream.
The accumulated bytes are dropped when the bound is crossed, but the drain continues so the
carrier is consumed; the final result reports the full byte count. A service-SAS drain cannot
expose a runtime's transport diagnostic, because that diagnostic could quote the bearer target. -/
private partial def readStreamBody {m : Type → Type} [Monad m] (serviceSas : Bool)
    (stream : Blob.Stream m) (retained : ByteArray) (total : Nat) (exceeded : Bool) :
    m (Except Failure DrainedBody) := do
  match ← stream.next with
  | .error cause => pure (.error (transportFailure serviceSas cause))
  | .ok none =>
      if exceeded then
        pure (.ok (.overLimit total))
      else
        pure (.ok (.complete retained))
  | .ok (some (.data bytes)) =>
      let total := total + bytes.size
      if exceeded then
        readStreamBody serviceSas stream ByteArray.empty total true
      else if total ≤ Blob.Xml.maxDocumentBytes then
        readStreamBody serviceSas stream (retained.append bytes) total false
      else
        readStreamBody serviceSas stream ByteArray.empty total true
  | .ok (some (.trailers _)) =>
      readStreamBody serviceSas stream
        (if exceeded then ByteArray.empty else retained) total exceeded

/-- Read a streamed non-success body without retaining any of it. A customer-provided-key
refusal is answered with the status alone, so its provider document is neither assembled nor
parsed, and a carrier failure during the drain is not published either: once the response head
is received, its status is the whole answer. The drain still consumes the carrier while the body
is readable, which keeps the ordinary close behavior and lets a live transport observer record
what the provider sent. -/
private partial def discardStreamBody {m : Type → Type} [Monad m]
    (stream : Blob.Stream m) : m Unit := do
  match ← stream.next with
  | .error _ => pure ()
  | .ok none => pure ()
  | .ok (some (.data _)) => discardStreamBody stream
  | .ok (some (.trailers _)) => discardStreamBody stream

/-! ## Customer-provided keys -/

/-- One AES-256 customer-provided encryption key, re-exported so an option need not name the key
module. Its decoded octets are private and `Repr` names only the value. -/
abbrev CustomerProvidedKey := Blob.Azure.Csek.CustomerProvidedKey

namespace CustomerProvidedKey

/-- Construct a key from its 32 decoded octets. -/
def ofBytes (bytes : ByteArray) : Except String CustomerProvidedKey :=
  Blob.Azure.Csek.CustomerProvidedKey.ofBytes bytes

end CustomerProvidedKey

/-- A customer-provided key may travel only over HTTPS. The scheme is compared in its
case-insensitive URI spelling, so `HTTPS` is accepted. The refusal is the exact `Failure.build`
detail this module returns for a keyed operation on any other scheme; it runs before a request
is built, so the key never reaches a plaintext transport. -/
private def csekHttpsGuard (url : Url) (key : Option CustomerProvidedKey) : Except Failure Unit :=
  match key with
  | none => .ok ()
  | some _ =>
      if url.scheme.toLower == "https" then
        .ok ()
      else
        .error (.build "customer-provided keys require HTTPS")

/-! ## Blob operations -/

/-- The optional headers a `GET Blob` carries. The range is inclusive; the conditionals use the
standard HTTP spellings. A supplied customer-provided key is sent as this read's
`x-ms-encryption-*` headers only when the request target is HTTPS; any other scheme is refused
with `Failure.build "customer-provided keys require HTTPS"` before a request is built. -/
structure GetBlobOptions where
  range : Option (Nat × Nat) := none
  ifMatch : Option String := none
  ifNoneMatch : Option String := none
  ifModifiedSince : Option Nat := none
  ifUnmodifiedSince : Option Nat := none
  /-- The AES-256 customer-provided key this read must use. -/
  customerProvidedKey : Option CustomerProvidedKey := none
deriving Repr

/-- The optional headers a `PUT Blob` carries. A metadata name is the suffix after `x-ms-meta-`;
the prefix is added here. `precondition` is the shared compare-and-set condition, rendered to
its Azure header (`If-None-Match: *` or `If-Match: <etag>`) while the request is built and
before `authorize` signs it; a token kind Azure does not compare is refused with
`Failure.precondition` before a request is built. A supplied customer-provided key is sent as
this write's `x-ms-encryption-*` headers only when the request target is HTTPS; any other scheme
is refused with `Failure.build "customer-provided keys require HTTPS"` before a request is
built. -/
structure PutBlobOptions where
  contentType : Option String := none
  metadata : Array (String × String) := #[]
  /-- The compare-and-set condition this write applies, or `none` for an unconditional write. -/
  precondition : Option Blob.Condition.Precondition := none
  /-- The AES-256 customer-provided key this write must use. -/
  customerProvidedKey : Option CustomerProvidedKey := none
deriving Repr

/-- The customer-provided key headers a request carries. Each name starts with `x-ms-`, so the
Shared Key signer's canonicalized-header lines include it; the headers are added while the
request is built, before `authorize` signs. -/
private def csekHeaders (key : Option CustomerProvidedKey) : Array (String × String) :=
  match key with
  | some key => Blob.Azure.Csek.CustomerProvidedKey.headers key
  | none => #[]

private def getBlobHeaders (options : GetBlobOptions) : Array (String × String) := Id.run do
  let mut headers : Array (String × String) := csekHeaders options.customerProvidedKey
  match options.range with
  | some (first, last) => headers := headers.push ("x-ms-range", s!"bytes={first}-{last}")
  | none => pure ()
  match options.ifMatch with
  | some value => headers := headers.push ("If-Match", value)
  | none => pure ()
  match options.ifNoneMatch with
  | some value => headers := headers.push ("If-None-Match", value)
  | none => pure ()
  match options.ifModifiedSince with
  | some epoch => headers := headers.push ("If-Modified-Since", (Http.Time.rfc1123 epoch).getD "")
  | none => pure ()
  match options.ifUnmodifiedSince with
  | some epoch => headers := headers.push ("If-Unmodified-Since", (Http.Time.rfc1123 epoch).getD "")
  | none => pure ()
  pure headers

/-- `GET` a blob. The head is available on success and the body is a live stream; a `304` answer
to a conditional read is also a success, with an empty body. A supplied customer-provided key
contributes its three `x-ms-encryption-*` headers when the request target is HTTPS; on any other
scheme the read is refused with `Failure.build "customer-provided keys require HTTPS"` before a
request is built. A non-success status is drained, decoded, and returned as a typed service
failure; a keyed non-success is drained and closed without being retained or parsed, and answers
with `Failure.status` alone even when the drain reports a carrier failure. -/
def getBlob {m : Type → Type} [Monad m] [Blob.Transport m] (client : Client m)
    (blob : BlobRef) (options : GetBlobOptions := {}) : m (Except Failure (GetResult m)) := do
  match blobPlan client blob with
  | .error failure => pure (.error failure)
  | .ok plan =>
      match csekHttpsGuard plan.url options.customerProvidedKey with
      | .error failure => pure (.error failure)
      | .ok () =>
          match buildRequest .get plan.url (getBlobHeaders options) with
          | .error failure => pure (.error failure)
          | .ok request =>
              match ← sendStreaming client plan.mode request with
              | .error failure => pure (.error failure)
              | .ok stream =>
                  if isSuccess stream.response.status || stream.response.status.code == 304 then
                    pure (.ok
                      { status := stream.response.status
                        metadata := metadataOfHeaders stream.response.headers
                        stream })
                  else if options.customerProvidedKey.isSome then
                    discardStreamBody stream
                    stream.close
                    pure (.error (.status stream.response.status))
                  else
                    match ← readStreamBody plan.mode.isServiceSas stream ByteArray.empty 0 false with
                    | .error failure =>
                        stream.close
                        pure (.error failure)
                    | .ok drained =>
                        stream.close
                        let status := stream.response.status
                        match drained with
                        | .complete body =>
                            pure (.error
                              (failureFromResponse plan.mode.isServiceSas plan.url status body))
                        | .overLimit actual =>
                            if plan.mode.isServiceSas then
                              pure (.error (.status status))
                            else
                              pure (.error
                                (.responseDecode status
                                  (.xml (.tooLarge Blob.Xml.maxDocumentBytes actual))))

/-- `HEAD` a blob. The body is never read; a non-success head still carries the provider's
error document only when the carrier delivered one, otherwise the status alone. -/
def headBlob {m : Type → Type} [Monad m] [Blob.Transport m] (client : Client m)
    (blob : BlobRef) : m (Except Failure Metadata) := do
  match blobPlan client blob with
  | .error failure => pure (.error failure)
  | .ok plan =>
      match buildRequest .head plan.url #[] with
      | .error failure => pure (.error failure)
      | .ok request =>
          match ← sendBuffered client plan.mode request with
          | .error failure => pure (.error failure)
          | .ok response => pure (.ok (metadataOfHeaders response.headers))

/-- The request-building and exchange half of a `PUT Blob`, shared by the `Unit`-returning
compatibility entry point and the metadata-returning one. The body is carried whole, and
`Content-Length` names its exact byte count. The shared precondition is rendered to its Azure
conditional header from the capability data before the request is built, then added before
`authorize` signs, so the signature covers it. A supplied customer-provided key contributes its
three `x-ms-encryption-*` headers when the request target is HTTPS; on any other scheme the
write is refused with `Failure.build "customer-provided keys require HTTPS"` before a request is
built. A keyed non-success answers with `Failure.status` alone and never decodes its buffered
document; a conditional write's lost race answers with its typed outcome and no body. -/
private def putBlobBuffered {m : Type → Type} [Monad m] [Blob.Transport m]
    (client : Client m) (blob : BlobRef) (body : ByteArray) (options : PutBlobOptions) :
    m (Except Failure Response) := do
  match Blob.Condition.ConditionalWrite.preflight (.supported .etag) none options.precondition with
  | .error refusal => pure (.error (.precondition refusal))
  | .ok conditional =>
      match blobPlan client blob with
      | .error failure => pure (.error failure)
      | .ok plan =>
          match csekHttpsGuard plan.url options.customerProvidedKey with
          | .error failure => pure (.error failure)
          | .ok () =>
              let mut headers : Array (String × String) :=
                #[("x-ms-blob-type", "BlockBlob"), contentLengthHeader body.size]
              match options.contentType with
              | some value => headers := headers.push ("Content-Type", value)
              | none => pure ()
              for (name, value) in options.metadata do
                headers := headers.push ("x-ms-meta-" ++ name, value)
              match conditional with
              | some header => headers := headers.push (header.name, header.value)
              | none => pure ()
              headers := headers ++ csekHeaders options.customerProvidedKey
              match buildRequest .put plan.url headers body with
              | .error failure => pure (.error failure)
              | .ok request =>
                  sendBuffered client plan.mode request
                    (statusOnly := options.customerProvidedKey.isSome)
                    (conditional := options.precondition)

/-- `PUT` a blob in one request and return the metadata the response carried. `Metadata.version`
is the same quoted `ETag` as `Metadata.etag`, as a shared token, so a caller can chain the next
`.matches` write without a `HEAD`. Body, precondition, customer-provided key, and lost-race
handling are the ones `putBlob` has. -/
def putBlobWithVersion {m : Type → Type} [Monad m] [Blob.Transport m] (client : Client m)
    (blob : BlobRef) (body : ByteArray) (options : PutBlobOptions := {}) :
    m (Except Failure Metadata) := do
  match ← putBlobBuffered client blob body options with
  | .error failure => pure (.error failure)
  | .ok response => pure (.ok (metadataOfHeaders response.headers))

/-- `PUT` a blob in one request. The body is carried whole, and `Content-Length` names its exact
byte count. A supplied precondition is applied as `putBlobWithVersion` applies it; this entry
point keeps the `Unit` result for existing callers. A supplied customer-provided key contributes
its three `x-ms-encryption-*` headers when the request target is HTTPS; on any other scheme the
write is refused with `Failure.build "customer-provided keys require HTTPS"` before a request is
built. A keyed non-success answers with `Failure.status` alone and never decodes its buffered
document. -/
def putBlob {m : Type → Type} [Monad m] [Blob.Transport m] (client : Client m)
    (blob : BlobRef) (body : ByteArray) (options : PutBlobOptions := {}) :
    m (Except Failure Unit) := do
  match ← putBlobBuffered client blob body options with
  | .error failure => pure (.error failure)
  | .ok _ => pure (.ok ())

/-- `PUT` a copy of `source` to `target`. The source is named by `x-ms-copy-source`; the supplied
SAS query authenticates that read. Azure copies asynchronously: the accepted answer carries a
copy id, and progress is observed through `HEAD` (`x-ms-copy-status`). -/
def copyBlob {m : Type → Type} [Monad m] [Blob.Transport m] (client : Client m)
    (source target : BlobRef) (sourceSas : String) : m (Except Failure Unit) := do
  match blobPlan client target with
  | .error failure => pure (.error failure)
  | .ok plan =>
      let sourceUrl := (blobUrl client.endpoint source).render
      let copySource := sourceUrl ++ "?" ++ sourceSas
      match buildRequest .put plan.url #[("x-ms-copy-source", copySource)] with
      | .error failure => pure (.error failure)
      | .ok request =>
          match ← sendBuffered client plan.mode request with
          | .error failure => pure (.error failure)
          | .ok _ => pure (.ok ())

/-- `DELETE` a blob. A 2xx answer is the whole outcome; an absent blob is the provider's typed
error, not this module's guess. -/
def deleteBlob {m : Type → Type} [Monad m] [Blob.Transport m] (client : Client m)
    (blob : BlobRef) : m (Except Failure Unit) := do
  match blobPlan client blob with
  | .error failure => pure (.error failure)
  | .ok plan =>
      match buildRequest .delete plan.url #[] with
      | .error failure => pure (.error failure)
      | .ok request =>
          match ← sendBuffered client plan.mode request with
          | .error failure => pure (.error failure)
          | .ok _ => pure (.ok ())

/-! ## Block upload -/

/-- Stage one block and then the next. The URL and authorization plan are fixed for the whole
upload, so every stage addresses the same blob. -/
private partial def stageBlocks {m : Type → Type} [Monad m] [Blob.Transport m]
    (client : Client m) (plan : BlobPlan) (blocks : Array Block) (index : Nat) :
    m (Except Failure Unit) := do
  if index < blocks.size then
    match blocks[index]? with
    | none => pure (.ok ())
    | some block =>
        let url := (plan.url.withQuery "comp" "block").withQuery "blockid" block.id
        match buildRequest .put url #[contentLengthHeader block.data.size] block.data with
        | .error failure => pure (.error failure)
        | .ok request =>
            match ← sendBuffered client plan.mode request with
            | .error failure => pure (.error failure)
            | .ok _ => stageBlocks client plan blocks (index + 1)
  else
    pure (.ok ())

/-- Upload a blob as blocks: each block is staged with `Put Block`, then the same identifiers
are committed with `Put Block List` against the same blob. A failed stage stops before the
commit; no partial block list is committed. Both request kinds carry their exact
`Content-Length`. -/
def uploadBlocks {m : Type → Type} [Monad m] [Blob.Transport m] (client : Client m)
    (blob : BlobRef) (blocks : Array Block) : m (Except Failure Unit) := do
  match blobPlan client blob with
  | .error failure => pure (.error failure)
  | .ok plan =>
      match ← stageBlocks client plan blocks 0 with
      | .error failure => pure (.error failure)
      | .ok () =>
          match blockListBody (blocks.map fun block => block.id) with
          | .error failure => pure (.error failure)
          | .ok body =>
              let url := plan.url.withQuery "comp" "blocklist"
              match buildRequest .put url
                  #[("Content-Type", "application/xml"), contentLengthHeader body.size] body with
              | .error failure => pure (.error failure)
              | .ok request =>
                  match ← sendBuffered client plan.mode request with
                  | .error failure => pure (.error failure)
                  | .ok _ => pure (.ok ())

/-! ## Container operations -/

/-- Create a container with `PUT /<container>?restype=container`. -/
def createContainer {m : Type → Type} [Monad m] [Blob.Transport m] (client : Client m)
    (container : String) : m (Except Failure Unit) := do
  match containerMode client with
  | .error failure => pure (.error failure)
  | .ok mode =>
      let url := (containerUrl client.endpoint container).withQuery "restype" "container"
      match buildRequest .put url #[] with
      | .error failure => pure (.error failure)
      | .ok request =>
          match ← sendBuffered client mode request with
          | .error failure => pure (.error failure)
          | .ok _ => pure (.ok ())

/-- Delete a container with `DELETE /<container>?restype=container`. -/
def deleteContainer {m : Type → Type} [Monad m] [Blob.Transport m] (client : Client m)
    (container : String) : m (Except Failure Unit) := do
  match containerMode client with
  | .error failure => pure (.error failure)
  | .ok mode =>
      let url := (containerUrl client.endpoint container).withQuery "restype" "container"
      match buildRequest .delete url #[] with
      | .error failure => pure (.error failure)
      | .ok request =>
          match ← sendBuffered client mode request with
          | .error failure => pure (.error failure)
          | .ok _ => pure (.ok ())

/-- One page of `List Containers`, `GET /?comp=list`. `prefix` and `marker` are sent as query
fields; the returned `nextMarker` is the value for the next page's `marker`. Container
operations require Shared Key, so a service-SAS client is refused before a request is built. -/
def listContainers {m : Type → Type} [Monad m] [Blob.Transport m] (client : Client m)
    (options : ListContainersOptions := {}) :
    m (Except Failure Blob.Azure.Xml.ListContainersPage) := do
  match containerMode client with
  | .error failure => pure (.error failure)
  | .ok mode =>
      let mut url := (serviceUrl client.endpoint).withQuery "comp" "list"
      if let some namePrefix := options.namePrefix then
        url := url.withQuery "prefix" namePrefix
      if let some marker := options.marker then
        url := url.withQuery "marker" marker
      match buildRequest .get url #[] with
      | .error failure => pure (.error failure)
      | .ok request =>
          match ← sendBuffered client mode request with
          | .error failure => pure (.error failure)
          | .ok response =>
              match Blob.Azure.Xml.parseListContainers response.body with
              | .ok page => pure (.ok page)
              | .error error => pure (.error (.xml response.status error))

/-- One page of `List Blobs`, `GET /<container>?restype=container&comp=list`. `prefix`,
`delimiter`, and `marker` are sent under those query fields, and `include=versions` is added
when the caller requests versions. The returned `nextMarker` is the value for the next page's
`marker`; this operation sends one page and never follows the marker itself. The response's
`<Blob>` rows and `<BlobPrefix>` names are decoded separately, because the service promises no
order between the two. Container operations require Shared Key, so a service-SAS client is
refused before a request is built. -/
def listBlobs {m : Type → Type} [Monad m] [Blob.Transport m] (client : Client m)
    (container : String) (options : ListBlobsOptions := {}) :
    m (Except Failure Blob.Azure.Xml.ListBlobsPage) := do
  match containerMode client with
  | .error failure => pure (.error failure)
  | .ok mode =>
      let mut url := (containerUrl client.endpoint container).withQuery "restype" "container"
      url := url.withQuery "comp" "list"
      if let some namePrefix := options.namePrefix then
        url := url.withQuery "prefix" namePrefix
      if let some delimiter := options.delimiter then
        url := url.withQuery "delimiter" delimiter
      if let some marker := options.marker then
        url := url.withQuery "marker" marker
      if options.includeVersions then
        url := url.withQuery "include" "versions"
      match buildRequest .get url #[] with
      | .error failure => pure (.error failure)
      | .ok request =>
          match ← sendBuffered client mode request with
          | .error failure => pure (.error failure)
          | .ok response =>
              match Blob.Azure.Xml.parseListBlobs response.body with
              | .ok page => pure (.ok page)
              | .error error => pure (.error (.xml response.status error))

/-- `ListBuckets` is an S3 operation with no Azure equivalent. Asking this backend for one fails
closed with `Unsupported`; no request is built or sent. -/
def listBuckets {m : Type → Type} [Monad m] (_client : Client m) :
    m (Except Failure (Array String)) :=
  pure (.error (.unsupported .bucketListing))

/-! ## Service-SAS URL construction -/

/-- Build a blob-scoped service-SAS URL in the supported `2012-02-12` form. The canonicalized
resource is `/<account>/<container>/<blob>` with the names as supplied and no additional `/blob`
segment. The query carries `sv`, `sr=b`, `sp`, optional `st`, `se`, optional `si`, and `sig`;
the returned value redacts itself in `Repr`. -/
def blobServiceSasUrl (endpoint : Endpoint) (blob : BlobRef) (credentials : Credentials)
    (options : ServiceSasOptions) : Except Failure SasUrl := do
  if options.signedVersion != serviceSasVersion then
    throw (.unsupported .serviceSasVersion)
  if options.signedPermissions.isEmpty then
    throw (.build "service SAS permissions are empty")
  if options.signedExpiry.isEmpty then
    throw (.build "service SAS expiry is empty")
  let canonicalizedResource :=
    "/" ++ credentials.accountName ++ "/" ++ blob.container ++ "/" ++ blob.blob
  let signature ←
    match Blob.Azure.Auth.serviceSasSignature
        { credentials
          signedPermissions := options.signedPermissions
          signedStart := options.signedStart
          signedExpiry := options.signedExpiry
          canonicalizedResource
          signedIdentifier := options.signedIdentifier
          signedVersion := options.signedVersion } with
    | .ok signature => pure signature
    | .error detail => throw (.sign detail)
  let mut pairs : Array (String × String) := #[
    ("sv", options.signedVersion),
    ("sr", "b"),
    ("sp", options.signedPermissions)]
  if !options.signedStart.isEmpty then
    pairs := pairs.push ("st", options.signedStart)
  pairs := pairs.push ("se", options.signedExpiry)
  if !options.signedIdentifier.isEmpty then
    pairs := pairs.push ("si", options.signedIdentifier)
  pairs := pairs.push ("sig", Blob.Azure.Auth.Signature.toBase64 signature)
  let baseUrl := blobUrl endpoint blob
  pure (SasUrl.ofUrl { baseUrl with query := .params pairs })

end Blob.Azure.Client
