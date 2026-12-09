/-
  Object operations: the four exchanges a client performs on one object.

  A request builder in `Blob.S3` describes an object operation but does not sign it, and the
  signing client in `Blob.Transport` adds the credential-derived headers. This module joins the
  two in an effect that supplies the clock and the carrier, so a caller names an operation and
  its options rather than assembling headers at each call site.

  Three properties are load-bearing:

  * A `GET` streams. It uses `Transport.streaming` and hands the caller the live body, so an
    object's bytes are never assembled by this module. A non-success status is the exception:
    the small error document is read from the stream, decoded, and returned as a typed service
    response.
  * A `PUT` carries either a whole `ByteArray` or an `Http.BodySource`. The source form selects
    the signer's `UNSIGNED-PAYLOAD` policy, because this module never opens, hashes, or
    materializes a source; the whole-body form lets the signer digest the array it already has.
  * Every header the operation adds is attached before signing, so `Range`, the conditional
    fields, the content type, and `x-amz-meta-*` are part of the canonical request. A `PUT` also
    forwards a caller-supplied `Content-MD5` verbatim; the module never computes one.

  The object and bucket ACL routes name the `?acl` subresource. The wire target is the bare
  `?acl` subresource the documented APIs show. SigV4 canonicalizes a value-less subresource as
  the pair `acl=`, so each request is signed in the constructing pair form and the signed
  request's target is then narrowed to that spelling. A read returns the provider's document
  verbatim; a write sends the caller's document verbatim. Both are decided by the descriptor's
  `.objectAcl` or `.bucketAcl` capability before any effect, and both use the descriptor's
  endpoint.

  Failure is one typed value: a provider capability this release refuses before any effect, a
  transport refusal, a builder or signer refusal, an undecodable error document, or the
  provider's own `<Error>` response with its class, code, and message preserved.
-/
import Blob.S3
import Blob.S3.Error
import Blob.Provider
import Http.Time
import Blob.Transport

namespace Blob.S3.Object

open Http

/-! ## Response values -/

/-- The metadata an object response carries. `etag` keeps its quotes, because it is echoed back
verbatim by a later multipart completion. `userMetadata` holds the `x-amz-meta-*` fields with the
prefix removed, in response order. -/
structure Metadata where
  etag : Option String := none
  contentType : Option String := none
  contentLength : Option Nat := none
  userMetadata : Array (String × String) := #[]
deriving Repr, BEq

/-- One object read, once its head has been received. `status` distinguishes a normal response
from `304 Not Modified`, which is a successful answer to a conditional read rather than an
error; either way `stream` is the live body, and a `304` has no body pieces. The caller owns that
stream: it pulls the pieces it wants to completion, or calls `close` when it abandons the read. -/
structure GetResult (m : Type → Type) where
  status : Http.Status
  metadata : Metadata
  stream : Blob.Stream m

/-- Why an object operation did not return a result. A provider error keeps the decoded class,
code, and message; everything else is an operation failure. -/
inductive Failure where
  /-- The provider descriptor refuses this operation, naming the provider, operation, and
  reason. The refusal is returned before the clock, request builder, signer, or transport. -/
  | unsupported (reason : Blob.Provider.Unsupported)
  /-- The carrier did not complete the exchange. -/
  | transport (cause : Blob.TransportError)
  /-- The operation produced a request this module refused to build. -/
  | build (detail : String)
  /-- The signer refused the request. -/
  | sign (detail : String)
  /-- A non-success response body was not an S3 `<Error>` document. -/
  | decode (cause : Blob.S3.Error.DecodeError)
  /-- The provider returned a typed S3 error. -/
  | service (response : Blob.S3.Error.Response)
deriving Repr

/-! ## Request options -/

/-- The optional headers a `GET` carries. A range is inclusive and one pair; the two date
conditionals are epoch seconds, formatted as RFC 1123 by `Http.Time`, so the header carries a
fixed spelling rather than host-dependent text. -/
structure GetOptions where
  range : Option (Nat × Nat) := none
  ifMatch : Option String := none
  ifNoneMatch : Option String := none
  ifModifiedSince : Option Nat := none
  ifUnmodifiedSince : Option Nat := none
deriving Repr

/-- The body of a `PUT`. `source` is never opened or buffered here; the transport pulls it one
piece at a time and the source's declared length supplies `Content-Length`. -/
inductive PutBody where
  | bytes (data : ByteArray)
  | source (source : Http.BodySource)

/-- The optional headers a `PUT` carries. A metadata name is the suffix after `x-amz-meta-`; the
prefix is added here, so a caller cannot accidentally sign a header outside that namespace.

`contentMd5` is the caller's own `Content-MD5` field, forwarded verbatim: this module never
computes a digest, and a source-backed body is never opened to produce one. `ifNoneMatch` is
forwarded verbatim as well: `*` requests create-only semantics, while an entity-tag value is a
nonmatch precondition that the current tag must not match. The client never evaluates the
condition itself; both values join the canonical request because every header is added before
signing. -/
structure PutOptions where
  contentType : Option String := none
  metadata : Array (String × String) := #[]
  contentMd5 : Option String := none
  ifNoneMatch : Option String := none
deriving Repr

/-! ## Helpers -/

/-- A response status in the 2xx range. -/
private def isSuccess (status : Http.Status) : Bool :=
  200 ≤ status.code && status.code < 300

/-- A `GET` status that carries a successful answer: 2xx, or the `304` a satisfied conditional
read returns. -/
private def isGetSuccess (status : Http.Status) : Bool :=
  isSuccess status || status.code == 304

private def headerValue? (headers : Array Http.Header) (name : String) : Option String :=
  headers.findSome? fun header => if header.nameEq name then some header.value else none

/-- The object metadata carried by a response head. -/
private def metadataOfHeaders (headers : Array Http.Header) : Metadata :=
  let userMetadata := headers.foldl (fun fields header =>
    let name := header.name.toLower
    if name.startsWith "x-amz-meta-" then
      fields.push (name.drop 11 |>.toString, header.value)
    else
      fields) #[]
  { etag := headerValue? headers "etag"
    contentType := headerValue? headers "content-type"
    contentLength := (headerValue? headers "content-length").bind String.toNat?
    userMetadata }

/-- Add one header to a request under construction, refusing an invalid field instead of
letting a malformed value reach the wire. -/
private def addHeader (request : Http.Request) (name value : String) :
    Except Failure Http.Request :=
  match request.withHeader? name value with
  | .ok request => pure request
  | .error _ => throw (.build s!"the operation produced an invalid header {name}")

private def headerOfDate (name : String) (epochSeconds : Nat) :
    Except Failure (String × String) :=
  match Http.Time.rfc1123 epochSeconds with
  | some value => pure (name, value)
  | none =>
      throw (.build s!"{name} epoch {epochSeconds} is outside the supported UTC range")

/-- Refuse an operation the provider descriptor does not support. The refusal is decided from
pure capability data, before the clock is read or a request is built, signed, or sent. -/
private def checkProviderOperation (descriptor : Blob.Provider.Descriptor)
    (operation : Blob.Provider.Operation) : Except Failure Unit :=
  match descriptor.checkOperation operation with
  | .ok () => .ok ()
  | .error reason => .error (.unsupported reason)

/-- Sign one request, naming the payload policy explicitly. A whole body is digested by the
signer; a source selects `UNSIGNED-PAYLOAD`, because the signer never opens the source and this
module must not either. -/
private def signRequest (client : Blob.Client m) (endpoint : Blob.S3.Endpoint)
    (timestamp : Blob.SigV4.Timestamp)
    (request : Http.Request) (unsignedPayload : Bool) : Except Failure Http.Request :=
  match Blob.SigV4.signRequest
    { request
      credentials := client.credentials
      timestamp
      region := endpoint.region
      service := endpoint.service
      unsignedPayload } with
  | .ok request => pure request
  | .error detail => throw (.sign detail)

/-- Decode a non-success response body onto the provider's typed error, or report why the body
was not an S3 error document. -/
private def serviceFailure (body : ByteArray) : Failure :=
  match Blob.S3.Error.parse body with
  | .ok response => .service response
  | .error cause => .decode cause

/-- A buffered exchange succeeds only on a 2xx status; anything else carries an error document. -/
private def checkBuffered (response : Http.Response) : Except Failure Http.Response :=
  if isSuccess response.status then
    .ok response
  else
    .error (serviceFailure response.body)

/-- A `DELETE` answer: a 2xx status is success, and so is the provider's absent-key answer, a
`404` whose document decodes to exactly `NoSuchKey`. Every other non-success keeps its decoded
provider failure, so `NoSuchBucket` stays a typed error even though it shares the `notFound`
class. -/
private def checkDeleteAnswer (response : Http.Response) : Except Failure Unit :=
  if isSuccess response.status then
    .ok ()
  else
    match serviceFailure response.body with
    | .service parsed =>
        if response.status.code == 404 && parsed.code == "NoSuchKey" then
          .ok ()
        else
          .error (.service parsed)
    | failure => .error failure

private def buildGet (client : Blob.Client m) (object : ObjectRef)
    (options : GetOptions) : Except Failure Http.Request := do
  let request ←
    match Blob.S3.getObject client.endpoint object options.range with
    | .ok request => pure request
    | .error detail => throw (.build detail)
  let mut request := request
  if let some value := options.ifMatch then
    request ← addHeader request "If-Match" value
  if let some value := options.ifNoneMatch then
    request ← addHeader request "If-None-Match" value
  if let some epochSeconds := options.ifModifiedSince then
    let (name, value) ← headerOfDate "If-Modified-Since" epochSeconds
    request ← addHeader request name value
  if let some epochSeconds := options.ifUnmodifiedSince then
    let (name, value) ← headerOfDate "If-Unmodified-Since" epochSeconds
    request ← addHeader request name value
  pure request

private def buildPut (client : Blob.Client m) (object : ObjectRef) (body : PutBody)
    (options : PutOptions) : Except Failure Http.Request := do
  let built :=
    match body with
    | .bytes data => Blob.S3.putObject client.endpoint object data options.contentType
    | .source _ => Blob.S3.putObject client.endpoint object .empty options.contentType
  let base ←
    match built with
    | .ok request => pure request
    | .error detail => throw (.build detail)
  let mut request :=
    match body with
    | .bytes _ => base
    | .source source => { base with bodySource := some source }
  for field in options.metadata do
    request ← addHeader request ("x-amz-meta-" ++ field.1) field.2
  if let some value := options.contentMd5 then
    request ← addHeader request "Content-MD5" value
  if let some value := options.ifNoneMatch then
    request ← addHeader request "If-None-Match" value
  pure request

/-- The ACL subresource in the constructing pair form the signer canonicalizes: the name `acl`
with an empty value, which SigV4 writes as `acl=`. -/
private def aclSigningUrl (url : Http.Url) : Http.Url :=
  Blob.S3.withParams url #[("acl", "")]

/-- Sign an ACL request and narrow its target to the bare `?acl` subresource the documented APIs
show. The signature was computed over the constructing pair `acl=`, which is how SigV4
canonicalizes a value-less subresource; only the wire spelling changes, so the canonical request
the provider reconstructs from the received target still matches. -/
private def signAclRequest (client : Blob.Client m) (endpoint : Blob.S3.Endpoint)
    (timestamp : Blob.SigV4.Timestamp) (request : Http.Request) :
    Except Failure Http.Request := do
  let signed ← signRequest client endpoint timestamp request false
  pure { signed with url := { signed.url with query := .raw "acl" } }

/-- A `GET ?acl` request: the ACL document's location, whose body is returned verbatim. The URL
is the constructing pair form the signer canonicalizes; `signAclRequest` narrows the signed
target to the bare subresource. -/
private def getAclRequest (url : Http.Url) : Http.Request :=
  { method := .get, url := aclSigningUrl url }

/-- A `PUT ?acl` request carrying the caller's ACL document as the whole body. The document is
sent verbatim; this module neither parses nor serializes it. The URL is the constructing pair
form the signer canonicalizes; `signAclRequest` narrows the signed target to the bare
subresource. -/
private def putAclRequest (url : Http.Url) (acl : ByteArray) :
    Except Failure Http.Request := do
  let header ←
    match Header.of? "Content-Type" "application/xml" with
    | .ok header => pure header
    | .error _ => throw (.build "the operation produced an invalid Content-Type header")
  pure
    { method := .put
      url := aclSigningUrl url
      headers := #[header]
      body := acl }

/-- Read an error response's stream to completion. The body of an `<Error>` document is small;
the only reason to read it here is to decode the provider's code and message. -/
private partial def readStreamBody {m : Type → Type} [Monad m] (stream : Blob.Stream m)
    (body : ByteArray) : m (Except Failure ByteArray) := do
  match ← stream.next with
  | .error cause => pure (.error (.transport cause))
  | .ok none => pure (.ok body)
  | .ok (some (.data bytes)) => readStreamBody stream (body.append bytes)
  | .ok (some (.trailers _)) => readStreamBody stream body

/-! ## Operations -/

/-- `GET` an object. The head is available on success and the body is a live stream; a `304`
answer to a conditional read is also a success, with an empty body. A non-success status is
drained, decoded, and returned as a typed service failure. -/
def getObject (client : Blob.Client m) [Monad m] [Blob.Transport m] (object : ObjectRef)
    (options : GetOptions := {}) : m (Except Failure (GetResult m)) := do
  let timestamp ← client.clock
  match buildGet client object options with
  | .error failure => pure (.error failure)
  | .ok request =>
    match signRequest client client.endpoint timestamp request false with
    | .error failure => pure (.error failure)
    | .ok signed =>
      match ← Blob.Transport.streaming signed with
      | .error cause => pure (.error (.transport cause))
      | .ok stream =>
        if isGetSuccess stream.response.status then
          pure (.ok
            { status := stream.response.status
              metadata := metadataOfHeaders stream.response.headers
              stream })
        else
          match ← readStreamBody stream .empty with
          | .error failure =>
            stream.close
            pure (.error failure)
          | .ok body =>
            stream.close
            pure (.error (serviceFailure body))

/-- `HEAD` an object. The body is never read; a non-success head still carries the provider's
error document only when the carrier delivered one. -/
def headObject (client : Blob.Client m) [Monad m] [Blob.Transport m] (object : ObjectRef) :
    m (Except Failure Metadata) := do
  let timestamp ← client.clock
  match Blob.S3.headObject client.endpoint object with
  | .error detail => pure (.error (.build detail))
  | .ok request =>
    match signRequest client client.endpoint timestamp request false with
    | .error failure => pure (.error failure)
    | .ok signed =>
      match ← Blob.Transport.buffered signed with
      | .error cause => pure (.error (.transport cause))
      | .ok response =>
        match checkBuffered response with
        | .error failure => pure (.error failure)
        | .ok _ => pure (.ok (metadataOfHeaders response.headers))

/-- `PUT` an object from a whole body or a body source. The whole body is signed by its digest;
a source is signed with `UNSIGNED-PAYLOAD` and is never opened here. -/
def putObject (client : Blob.Client m) [Monad m] [Blob.Transport m] (object : ObjectRef)
    (body : PutBody) (options : PutOptions := {}) : m (Except Failure Unit) := do
  let timestamp ← client.clock
  match buildPut client object body options with
  | .error failure => pure (.error failure)
  | .ok request =>
    let unsignedPayload :=
      match body with
      | .bytes _ => false
      | .source _ => true
    match signRequest client client.endpoint timestamp request unsignedPayload with
    | .error failure => pure (.error failure)
    | .ok signed =>
      match ← Blob.Transport.buffered signed with
      | .error cause => pure (.error (.transport cause))
      | .ok response =>
        match checkBuffered response with
        | .error failure => pure (.error failure)
        | .ok _ => pure (.ok ())

/-- `HEAD` a bucket: a 2xx answer is the whole outcome. -/
def headBucket (client : Blob.Client m) [Monad m] [Blob.Transport m]
    (bucket : String) : m (Except Failure Unit) := do
  let timestamp ← client.clock
  match Blob.S3.headBucket client.endpoint bucket with
  | .error detail => pure (.error (.build detail))
  | .ok request =>
      match signRequest client client.endpoint timestamp request false with
      | .error failure => pure (.error failure)
      | .ok signed =>
          match ← Blob.Transport.buffered signed with
          | .error cause => pure (.error (.transport cause))
          | .ok response =>
              match checkBuffered response with
              | .error failure => pure (.error failure)
              | .ok _ => pure (.ok ())

/-- `GET` the bucket location document verbatim. -/
def getBucketLocation (client : Blob.Client m) [Monad m] [Blob.Transport m]
    (bucket : String) : m (Except Failure ByteArray) := do
  let timestamp ← client.clock
  match Blob.S3.getBucketLocation client.endpoint bucket with
  | .error detail => pure (.error (.build detail))
  | .ok request =>
      match signRequest client client.endpoint timestamp request false with
      | .error failure => pure (.error failure)
      | .ok signed =>
          match ← Blob.Transport.buffered signed with
          | .error cause => pure (.error (.transport cause))
          | .ok response =>
              match checkBuffered response with
              | .error failure => pure (.error failure)
              | .ok _ => pure (.ok response.body)

/-- `PUT` an empty bucket. -/
def createBucket (client : Blob.Client m) [Monad m] [Blob.Transport m]
    (bucket : String) : m (Except Failure Unit) := do
  let timestamp ← client.clock
  match Blob.S3.createBucket client.endpoint bucket with
  | .error detail => pure (.error (.build detail))
  | .ok request =>
      match signRequest client client.endpoint timestamp request false with
      | .error failure => pure (.error failure)
      | .ok signed =>
          match ← Blob.Transport.buffered signed with
          | .error cause => pure (.error (.transport cause))
          | .ok response =>
              match checkBuffered response with
              | .error failure => pure (.error failure)
              | .ok _ => pure (.ok ())

/-- `DELETE` an empty bucket. -/
def deleteBucket (client : Blob.Client m) [Monad m] [Blob.Transport m]
    (bucket : String) : m (Except Failure Unit) := do
  let timestamp ← client.clock
  match Blob.S3.deleteBucket client.endpoint bucket with
  | .error detail => pure (.error (.build detail))
  | .ok request =>
      match signRequest client client.endpoint timestamp request false with
      | .error failure => pure (.error failure)
      | .ok signed =>
          match ← Blob.Transport.buffered signed with
          | .error cause => pure (.error (.transport cause))
          | .ok response =>
              match checkBuffered response with
              | .error failure => pure (.error failure)
              | .ok _ => pure (.ok ())

/-- `GET /<bucket>?versions`: list object versions and delete markers, returning the provider's
document verbatim. The descriptor must support `ListObjectVersions`; an unsupported or
unverified provider returns its typed refusal before the clock is read or a request is built.
The descriptor's endpoint is the request and signing target. The body is the document as the
provider sent it: nothing here parses versions or delete markers, and the GCS XML API reports a
`VersionId` only in its interop-format response, which this route does not request. -/
def listObjectVersions (client : Blob.Client m) (descriptor : Blob.Provider.Descriptor)
    [Monad m] [Blob.Transport m]
    (bucket : String) : m (Except Failure ByteArray) := do
  match checkProviderOperation descriptor .listObjectVersions with
  | .error failure => pure (.error failure)
  | .ok () => do
      let timestamp ← client.clock
      match Blob.S3.listObjectVersions descriptor.endpoint bucket with
      | .error detail => pure (.error (.build detail))
      | .ok request =>
          match signRequest client descriptor.endpoint timestamp request false with
          | .error failure => pure (.error failure)
          | .ok signed =>
              match ← Blob.Transport.buffered signed with
              | .error cause => pure (.error (.transport cause))
              | .ok response =>
                  match checkBuffered response with
                  | .error failure => pure (.error failure)
                  | .ok _ => pure (.ok response.body)

/-- The V1 listing document verbatim. -/
def listObjectsV1 (client : Blob.Client m) [Monad m] [Blob.Transport m]
    (bucket : String) (options : ListOptions := {}) : m (Except Failure ByteArray) := do
  let timestamp ← client.clock
  match Blob.S3.listObjectsV1 client.endpoint bucket options with
  | .error detail => pure (.error (.build detail))
  | .ok request =>
      match signRequest client client.endpoint timestamp request false with
      | .error failure => pure (.error failure)
      | .ok signed =>
          match ← Blob.Transport.buffered signed with
          | .error cause => pure (.error (.transport cause))
          | .ok response =>
              match checkBuffered response with
              | .error failure => pure (.error failure)
              | .ok _ => pure (.ok response.body)

/-- `PUT ?tagging`: replace an object's tag set. The descriptor must support object tagging;
  otherwise the typed refusal returns before the clock is read or a request is built. The
  descriptor's endpoint is the request and signing target. A 2xx answer is the whole outcome. -/
def putObjectTagging (client : Blob.Client m) (descriptor : Blob.Provider.Descriptor)
    [Monad m] [Blob.Transport m]
    (object : ObjectRef) (tags : Array (String × String)) : m (Except Failure Unit) := do
  match checkProviderOperation descriptor .objectTagging with
  | .error failure => pure (.error failure)
  | .ok () => do
      let timestamp ← client.clock
      match Blob.S3.putObjectTagging descriptor.endpoint object tags with
      | .error detail => pure (.error (.build detail))
      | .ok request =>
          match signRequest client descriptor.endpoint timestamp request false with
          | .error failure => pure (.error failure)
          | .ok signed =>
              match ← Blob.Transport.buffered signed with
              | .error cause => pure (.error (.transport cause))
              | .ok response =>
                  match checkBuffered response with
                  | .error failure => pure (.error failure)
                  | .ok _ => pure (.ok ())

/-- `GET ?tagging`: read an object's tag document verbatim. The descriptor must support object
tagging; otherwise the typed refusal returns before the clock is read or a request is built. The
descriptor's endpoint is the request and signing target. -/
def getObjectTagging (client : Blob.Client m) (descriptor : Blob.Provider.Descriptor)
    [Monad m] [Blob.Transport m]
    (object : ObjectRef) : m (Except Failure ByteArray) := do
  match checkProviderOperation descriptor .objectTagging with
  | .error failure => pure (.error failure)
  | .ok () => do
      let timestamp ← client.clock
      match Blob.S3.getObjectTagging descriptor.endpoint object with
      | .error detail => pure (.error (.build detail))
      | .ok request =>
          match signRequest client descriptor.endpoint timestamp request false with
          | .error failure => pure (.error failure)
          | .ok signed =>
              match ← Blob.Transport.buffered signed with
              | .error cause => pure (.error (.transport cause))
              | .ok response =>
                  match checkBuffered response with
                  | .error failure => pure (.error failure)
                  | .ok _ => pure (.ok response.body)

/-- `GET ?acl` on an object: the ACL document verbatim. The descriptor must support object
ACLs; otherwise the typed refusal returns before the clock is read or a request is built. The
descriptor's endpoint is the request and signing target. -/
def getObjectAcl (client : Blob.Client m) (descriptor : Blob.Provider.Descriptor)
    [Monad m] [Blob.Transport m] (object : ObjectRef) : m (Except Failure ByteArray) := do
  match checkProviderOperation descriptor .objectAcl with
  | .error failure => pure (.error failure)
  | .ok () => do
      let timestamp ← client.clock
      let request := getAclRequest (Blob.S3.objectUrl descriptor.endpoint object)
      match signAclRequest client descriptor.endpoint timestamp request with
      | .error failure => pure (.error failure)
      | .ok signed =>
          match ← Blob.Transport.buffered signed with
          | .error cause => pure (.error (.transport cause))
          | .ok response =>
              match checkBuffered response with
              | .error failure => pure (.error failure)
              | .ok _ => pure (.ok response.body)

/-- `PUT ?acl` on an object: replace its ACL from the caller's document. The body is sent
verbatim, because its structure is the provider's; nothing here parses, validates, or rewrites
it. The descriptor must support object ACLs; otherwise the typed refusal returns before the
clock is read or a request is built. The descriptor's endpoint is the request and signing
target. A 2xx answer is the whole outcome. -/
def putObjectAcl (client : Blob.Client m) (descriptor : Blob.Provider.Descriptor)
    [Monad m] [Blob.Transport m] (object : ObjectRef) (acl : ByteArray) :
    m (Except Failure Unit) := do
  match checkProviderOperation descriptor .objectAcl with
  | .error failure => pure (.error failure)
  | .ok () => do
      match putAclRequest (Blob.S3.objectUrl descriptor.endpoint object) acl with
      | .error failure => pure (.error failure)
      | .ok request => do
          let timestamp ← client.clock
          match signAclRequest client descriptor.endpoint timestamp request with
          | .error failure => pure (.error failure)
          | .ok signed =>
              match ← Blob.Transport.buffered signed with
              | .error cause => pure (.error (.transport cause))
              | .ok response =>
                  match checkBuffered response with
                  | .error failure => pure (.error failure)
                  | .ok _ => pure (.ok ())

/-- `GET ?acl` on a bucket: the ACL document verbatim. The descriptor must support bucket ACLs;
otherwise the typed refusal returns before the clock is read or a request is built. The
descriptor's endpoint is the request and signing target. -/
def getBucketAcl (client : Blob.Client m) (descriptor : Blob.Provider.Descriptor)
    [Monad m] [Blob.Transport m] (bucket : String) : m (Except Failure ByteArray) := do
  match checkProviderOperation descriptor .bucketAcl with
  | .error failure => pure (.error failure)
  | .ok () => do
      let timestamp ← client.clock
      let request := getAclRequest (Blob.S3.bucketUrl descriptor.endpoint bucket)
      match signAclRequest client descriptor.endpoint timestamp request with
      | .error failure => pure (.error failure)
      | .ok signed =>
          match ← Blob.Transport.buffered signed with
          | .error cause => pure (.error (.transport cause))
          | .ok response =>
              match checkBuffered response with
              | .error failure => pure (.error failure)
              | .ok _ => pure (.ok response.body)

/-- `PUT ?acl` on a bucket: replace its ACL from the caller's document. The body is sent
verbatim, because its structure is the provider's; nothing here parses, validates, or rewrites
it. The descriptor must support bucket ACLs; otherwise the typed refusal returns before the
clock is read or a request is built. The descriptor's endpoint is the request and signing
target. A 2xx answer is the whole outcome. -/
def putBucketAcl (client : Blob.Client m) (descriptor : Blob.Provider.Descriptor)
    [Monad m] [Blob.Transport m] (bucket : String) (acl : ByteArray) :
    m (Except Failure Unit) := do
  match checkProviderOperation descriptor .bucketAcl with
  | .error failure => pure (.error failure)
  | .ok () => do
      match putAclRequest (Blob.S3.bucketUrl descriptor.endpoint bucket) acl with
      | .error failure => pure (.error failure)
      | .ok request => do
          let timestamp ← client.clock
          match signAclRequest client descriptor.endpoint timestamp request with
          | .error failure => pure (.error failure)
          | .ok signed =>
              match ← Blob.Transport.buffered signed with
              | .error cause => pure (.error (.transport cause))
              | .ok response =>
                  match checkBuffered response with
                  | .error failure => pure (.error failure)
                  | .ok _ => pure (.ok ())

/-- `POST ?delete`: delete several keys in one request. The descriptor must support
multi-object delete; otherwise the typed refusal returns before the clock is read or a request is
built. The descriptor's endpoint is the request and signing target. A 2xx answer is the whole
outcome. -/
def deleteObjects (client : Blob.Client m) (descriptor : Blob.Provider.Descriptor)
    [Monad m] [Blob.Transport m]
    (bucket : String) (keys : Array String) : m (Except Failure Unit) := do
  match checkProviderOperation descriptor .multiObjectDelete with
  | .error failure => pure (.error failure)
  | .ok () => do
      let timestamp ← client.clock
      match Blob.S3.deleteObjects descriptor.endpoint bucket keys with
      | .error detail => pure (.error (.build detail))
      | .ok request =>
          match signRequest client descriptor.endpoint timestamp request false with
          | .error failure => pure (.error failure)
          | .ok signed =>
              match ← Blob.Transport.buffered signed with
              | .error cause => pure (.error (.transport cause))
              | .ok response =>
                  match checkBuffered response with
                  | .error failure => pure (.error failure)
                  | .ok _ => pure (.ok ())

/-- `PUT` a copy from `source` to `target` in the same bucket. S3 copies synchronously; a 2xx
answer is the whole outcome. -/
def copyObject (client : Blob.Client m) [Monad m] [Blob.Transport m]
    (source target : ObjectRef) : m (Except Failure Unit) := do
  let timestamp ← client.clock
  match Blob.S3.copyObject client.endpoint source target with
  | .error detail => pure (.error (.build detail))
  | .ok request =>
      match signRequest client client.endpoint timestamp request false with
      | .error failure => pure (.error failure)
      | .ok signed =>
          match ← Blob.Transport.buffered signed with
          | .error cause => pure (.error (.transport cause))
          | .ok response =>
              match checkBuffered response with
              | .error failure => pure (.error failure)
              | .ok _ => pure (.ok ())

/-- `DELETE` an object. A 2xx answer is success, and so is the absent-key answer some providers
give, a `404` whose document decodes to `NoSuchKey`: repeating a delete is idempotent. A refused
delete, including `NoSuchBucket`, stays the typed provider failure it is. -/
def deleteObject (client : Blob.Client m) [Monad m] [Blob.Transport m]
    (object : ObjectRef) : m (Except Failure Unit) := do
  let timestamp ← client.clock
  match Blob.S3.deleteObject client.endpoint object with
  | .error detail => pure (.error (.build detail))
  | .ok request =>
    match signRequest client client.endpoint timestamp request false with
    | .error failure => pure (.error failure)
    | .ok signed =>
      match ← Blob.Transport.buffered signed with
      | .error cause => pure (.error (.transport cause))
      | .ok response => pure (checkDeleteAnswer response)

end Blob.S3.Object
