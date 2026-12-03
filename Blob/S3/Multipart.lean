/-
  Multipart planning: the pure split of a declared input into part ranges.

  The plan is a value, not an upload. It names each part's one-based part number, its zero-based
  byte offset in the input, and the number of bytes it carries, so a later operation can hand
  the provider the same range without recomputing it. Planning never allocates or inspects the
  represented payload; only the part records are built, at most 10,000 of them.

  The S3 limits that shape a plan are the provider protocol's: a part is at most 5 GiB, every
  part except the final one is at least 5 MiB, an object is at most 5 TiB, and a part number is
  in 1..10,000. The selected part size is the size used for every part except the final one, so
  a declared length that does not divide evenly ends in a shorter part. A single part may be
  shorter than the minimum because it is also the final part.

  A request that cannot be split within those limits is refused with a typed `PlanError`; it is
  never truncated to fit, because dropping coverage would silently lose input bytes.

  The module also carries the signed lifecycle operations above the plan: create an upload,
  upload one part, complete the upload, abort the upload, and read one ListParts page. Each
  joins a request builder with the caller's signing client and the buffered transport, so the
  clock, the credential, and the carrier come from the caller. A completion document is
  serialized by the pinned `LexPat.Writer`, so its text is escaped and its size is bounded
  before the request is sent. A part body is either whole bytes, which the signer digests,
  or a replayable `Http.BodySource`, which is signed as `UNSIGNED-PAYLOAD` and is never opened or
  materialized here. Every failure stays typed: a build or signer refusal, a transport refusal,
  an undecodable error document or response document, or the provider's own error response.

  A ListParts result is one page. `isTruncated` with `nextPartNumberMarker` is that page's
  continuation state; this module does not iterate pages or retry requests on the caller's
  behalf.
-/
import Init.Data.List.Sort
import Blob.S3
import Blob.S3.Error
import Blob.S3.Xml
import Blob.Transport
import Blob.Xml
import LexPat.Writer

namespace Blob.S3.Multipart

open Http

/-- S3's minimum size for a part that is not the final part: 5 MiB. A single part, or the final
part of a longer upload, may be shorter. -/
def minimumPartSize : Nat := 5 * 1024 * 1024

/-- S3's maximum size for one part: 5 GiB. -/
def maximumPartSize : Nat := 5 * 1024 * 1024 * 1024

/-- S3 accepts part numbers 1 through 10,000. -/
def maximumPartCount : Nat := 10000

/-- S3's maximum object size: 5 TiB. -/
def maximumObjectSize : Nat := 5 * 1024 * 1024 * 1024 * 1024

/-- One part of a plan. `partNumber` is one-based, as the upload request carries it; `offset` is
the zero-based byte offset of the part's first input byte, and `length` is the number of input
bytes the part carries. -/
structure PlannedPart where
  partNumber : Nat
  offset : Nat
  length : Nat
deriving Repr, BEq, DecidableEq

/-- A complete split of a declared input. `partSize` is the selected size used for every part
except the final one, and `parts` is in ascending part-number order and covers `inputLength`
exactly. -/
structure Plan where
  inputLength : Nat
  partSize : Nat
  parts : Array PlannedPart
deriving Repr, BEq, DecidableEq

/-- Why a declared input length and selected part size cannot be planned. Each case names the
limit that the request would violate; an impossible request is reported, never shortened. -/
inductive PlanError where
  /-- A multipart upload must carry at least one input byte. -/
  | emptyInput
  /-- A part size of zero cannot make progress. -/
  | partSizeZero
  /-- A multi-part plan would need a non-final part below the 5 MiB minimum. -/
  | partSizeTooSmall (partSize : Nat)
  /-- A part would exceed the 5 GiB per-part maximum. -/
  | partTooLarge (largestPartSize : Nat)
  /-- The declared input exceeds the 5 TiB object maximum. -/
  | inputTooLarge (inputLength : Nat)
  /-- The split would need more than 10,000 parts. -/
  | tooManyParts (count : Nat)
deriving Repr, BEq, DecidableEq

/-- Build the parts from a remaining count, the next part number, and the next input offset.
The offset is accumulated from the lengths already emitted, so adjacent parts are contiguous by
construction. -/
def buildParts (inputLength partSize : Nat) :
    Nat → Nat → Nat → Array PlannedPart → Array PlannedPart
  | 0, _, _, parts => parts
  | count + 1, partNumber, offset, parts =>
    let length := min partSize (inputLength - offset)
    let part : PlannedPart := { partNumber, offset, length }
    buildParts inputLength partSize count (partNumber + 1) (offset + length) (parts.push part)

/-- Split `inputLength` bytes into parts whose non-final size is `partSize`.

The result is contiguous, non-overlapping, and covers the declared input exactly. A multi-part
request whose selected size is below 5 MiB, whose largest part is above 5 GiB, or whose split
needs more than 10,000 parts is refused rather than truncated; an empty input is refused as
well. A single part may be shorter than 5 MiB, and the final part of a multi-part request may be
shorter than the selected size. -/
def plan (inputLength partSize : Nat) : Except PlanError Plan := do
  if inputLength == 0 then
    throw .emptyInput
  if partSize == 0 then
    throw .partSizeZero
  if inputLength > maximumObjectSize then
    throw (.inputTooLarge inputLength)
  if inputLength > partSize then
    -- More than one part: every part but the final one has the selected size.
    if partSize < minimumPartSize then
      throw (.partSizeTooSmall partSize)
  let largestPartSize := min partSize inputLength
  if largestPartSize > maximumPartSize then
    throw (.partTooLarge largestPartSize)
  let partCount := (inputLength + partSize - 1) / partSize
  if partCount > maximumPartCount then
    throw (.tooManyParts partCount)
  pure
    { inputLength
      partSize
      parts := buildParts inputLength partSize partCount 1 0 #[] }

/-! ## Lifecycle values -/

/-- One part as a ListParts page reports it. The ETag is kept exactly as received, quotes
included, because a later completion sends it back that way. -/
structure PartSummary where
  partNumber : Nat
  etag : String
  size : Nat
  lastModified : String
deriving Repr, BEq

/-- One ListParts response page. `isTruncated` with `nextPartNumberMarker` is the only correct
continuation state; an empty page is not. This value is one page, not an iterator. -/
structure PartsPage where
  parts : Array PartSummary := #[]
  isTruncated : Bool := false
  nextPartNumberMarker : Option Nat := none
deriving Repr, BEq

/-- The optional range a ListParts request asks for. `partNumberMarker` names the last part the
previous page returned; `maxParts` bounds the page. -/
structure ListPartsOptions where
  partNumberMarker : Option Nat := none
  maxParts : Option Nat := none
deriving Repr, BEq, DecidableEq

/-- The body of an UploadPart request. `bytes` is digested by the signer. `source` is replayable
and is never opened, hashed, or materialized by this module; it is signed as `UNSIGNED-PAYLOAD`
so the provider authenticates the request without the client reading the body. -/
inductive PartBody where
  | bytes (data : ByteArray)
  | source (source : Http.BodySource)

/-- Why a multipart operation did not return a result. A provider error keeps the decoded class,
code, and message; a document failure names the response the module could not decode. -/
inductive Failure where
  /-- The carrier did not complete the exchange. -/
  | transport (cause : Blob.TransportError)
  /-- The operation produced a request this module refused to build. -/
  | build (detail : String)
  /-- The signer refused the request. -/
  | sign (detail : String)
  /-- The provider returned a typed S3 error. -/
  | service (response : Blob.S3.Error.Response)
  /-- A non-success response body was not an S3 `<Error>` document. -/
  | decode (cause : Blob.S3.Error.DecodeError)
  /-- A successful response body was not the expected S3 document. -/
  | document (cause : Blob.S3.Xml.Error)
  /-- A successful response omitted a field the operation needs. -/
  | response (detail : String)
deriving Repr

/-! ## Response decoding -/

/-- The local part of a name: `s3:UploadId` has local name `UploadId`. Matching on it decodes a
prefixed document like the default-namespace form; an unprefixed name is its own local part. -/
private def localName (name : String) : String :=
  match name.splitOn ":" with
  | [_prefix, part] => part
  | _ => name

private def isNamed (element : Blob.Xml.Element) (name : String) : Bool :=
  localName element.name == name

private def firstChildFrom (children : Array Blob.Xml.Content) (index : Nat)
    (name : String) : Option Blob.Xml.Element :=
  if index < children.size then
    match children[index]! with
    | .element child =>
      if isNamed child name then
        some child
      else
        firstChildFrom children (index + 1) name
    | .text _ => firstChildFrom children (index + 1) name
  else
    none

/-- The first direct child element with the given local name, in document order. -/
private def firstChild (element : Blob.Xml.Element) (name : String) :
    Option Blob.Xml.Element :=
  firstChildFrom element.children 0 name

private def requireText (parent : Blob.Xml.Element) (name : String) :
    Except Blob.S3.Xml.Error String :=
  match firstChild parent name with
  | some child => .ok child.text
  | none => .error (.missingField name)

/-- A required unsigned decimal field. Surrounding XML whitespace is not part of the value, so
it is removed before conversion; anything else must be all decimal digits. -/
private def requireNat (parent : Blob.Xml.Element) (name : String) :
    Except Blob.S3.Xml.Error Nat := do
  let raw ← requireText parent name
  match raw.trimAscii.toString.toNat? with
  | some value => pure value
  | none => throw (.invalidField name raw "expected a non-negative decimal integer")

/-- A required `true`/`false` field, the only boolean spelling S3 emits. -/
private def requireBool (parent : Blob.Xml.Element) (name : String) :
    Except Blob.S3.Xml.Error Bool := do
  let raw ← requireText parent name
  match raw.trimAscii.toString with
  | "true" => pure true
  | "false" => pure false
  | _ => throw (.invalidField name raw "expected 'true' or 'false'")

private def liftXml (result : Except Blob.Xml.Error α) :
    Except Blob.S3.Xml.Error α :=
  match result with
  | .ok value => .ok value
  | .error error => .error (.xml error)

/-- Decode a CreateMultipartUpload response onto its provider upload identifier. -/
private def parseInitiateMultipartUploadResult (body : ByteArray) :
    Except Blob.S3.Xml.Error String := do
  let root ← liftXml (Blob.Xml.parse body)
  if !isNamed root "InitiateMultipartUploadResult" then
    throw (.unexpectedRoot "InitiateMultipartUploadResult" root.name)
  let uploadId ← requireText root "UploadId"
  if uploadId.isEmpty then
    throw (.invalidField "UploadId" uploadId
      "expected a non-empty upload identifier")
  pure uploadId

private def parsePartSummary (element : Blob.Xml.Element) :
    Except Blob.S3.Xml.Error PartSummary := do
  let partNumber ← requireNat element "PartNumber"
  let etag ← requireText element "ETag"
  let size ← requireNat element "Size"
  let lastModified ← requireText element "LastModified"
  pure { partNumber, etag, size, lastModified }

private def collectPartsFrom (children : Array Blob.Xml.Content) (index : Nat)
    (result : Array PartSummary) : Except Blob.S3.Xml.Error (Array PartSummary) :=
  if index < children.size then
    match children[index]! with
    | .element child =>
      if isNamed child "Part" then
        match parsePartSummary child with
        | .error error => .error error
        | .ok part => collectPartsFrom children (index + 1) (result.push part)
      else
        collectPartsFrom children (index + 1) result
    | .text _ => collectPartsFrom children (index + 1) result
  else
    .ok result

/-- The `NextPartNumberMarker` value. An empty element counts as absent, because it cannot
continue a listing; a present non-numeric value is malformed. -/
private def parseNextPartNumberMarker (root : Blob.Xml.Element) :
    Except Blob.S3.Xml.Error (Option Nat) := do
  match firstChild root "NextPartNumberMarker" with
  | none => pure none
  | some child =>
    let raw := child.text
    if raw.trimAscii.toString.isEmpty then
      pure none
    else
      match raw.trimAscii.toString.toNat? with
      | some value => pure (some value)
      | none =>
          throw (.invalidField "NextPartNumberMarker" raw
            "expected a non-negative decimal integer")

/-- Decode a ListParts response onto one page. `IsTruncated` is required, and a truncated page
must carry a `NextPartNumberMarker`: without it the page cannot be continued, and treating the
listing as complete would silently stop short. `Bucket`, `Key`, `UploadId`,
`PartNumberMarker`, `MaxParts`, and fields a provider adds are ignored. -/
private def parseListPartsResult (body : ByteArray) :
    Except Blob.S3.Xml.Error PartsPage := do
  let root ← liftXml (Blob.Xml.parse body)
  if !isNamed root "ListPartsResult" then
    throw (.unexpectedRoot "ListPartsResult" root.name)
  let parts ← collectPartsFrom root.children 0 #[]
  let isTruncated ← requireBool root "IsTruncated"
  let nextPartNumberMarker ← parseNextPartNumberMarker root
  if isTruncated && nextPartNumberMarker.isNone then
    throw (.missingField "NextPartNumberMarker")
  pure { parts, isTruncated, nextPartNumberMarker }

private def uploadIdOf (body : ByteArray) : Except Failure String :=
  match parseInitiateMultipartUploadResult body with
  | .ok uploadId => .ok uploadId
  | .error cause => .error (.document cause)

/-- The UploadPart ETag exactly as the response carried it, quotes included. A missing or empty
ETag is a malformed success response, not an empty result. -/
private def etagOf (response : Http.Response) : Except Failure String :=
  match response.header? "etag" with
  | some value =>
      if value.isEmpty then
        .error (.response "the UploadPart response carried an empty ETag")
      else
        .ok value
  | none => .error (.response "the UploadPart response did not carry an ETag header")

private def pageOf (response : Http.Response) : Except Failure PartsPage :=
  match parseListPartsResult response.body with
  | .ok page => .ok page
  | .error cause => .error (.document cause)

/-! ## Request, signing, and transport -/

/-- A response status in the 2xx range. -/
private def isSuccess (status : Http.Status) : Bool :=
  200 ≤ status.code && status.code < 300

/-- Sign one request, naming the payload policy explicitly. A whole body is digested by the
signer; a source selects `UNSIGNED-PAYLOAD`, because the signer never opens the source and this
module must not either. -/
private def signRequest (client : Blob.Client m) (timestamp : Blob.SigV4.Timestamp)
    (request : Http.Request) (unsignedPayload : Bool) : Except Failure Http.Request :=
  match Blob.SigV4.signRequest
    { request
      credentials := client.credentials
      timestamp
      region := client.endpoint.region
      service := client.endpoint.service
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

/-- Sign and carry one buffered request, then hand the successful response to `handle`. A build
refusal is handled by the operation before this point; every remaining failure is typed here. -/
private def bufferedExchange (client : Blob.Client m) [Monad m] [Blob.Transport m]
    (request : Http.Request) (unsignedPayload : Bool)
    (handle : Http.Response → Except Failure α) : m (Except Failure α) := do
  let timestamp ← client.clock
  match signRequest client timestamp request unsignedPayload with
  | .error failure => pure (.error failure)
  | .ok signed =>
    match ← Blob.Transport.buffered signed with
    | .error cause => pure (.error (.transport cause))
    | .ok response =>
      match checkBuffered response with
      | .error failure => pure (.error failure)
      | .ok response => pure (handle response)

/-- The ListParts request. S3 has no shared builder for this operation, so the request is
constructed here from the object URL, constructing query pairs, and the HTTP request value. -/
private def listPartsRequest (endpoint : Endpoint) (object : ObjectRef) (uploadId : String)
    (options : ListPartsOptions) : Http.Request :=
  let pairs : Array (String × String) :=
    #[("uploadId", uploadId)] ++
      (match options.partNumberMarker with
       | some marker => #[("part-number-marker", toString marker)]
       | none => #[]) ++
      (match options.maxParts with
       | some maxParts => #[("max-parts", toString maxParts)]
       | none => #[])
  { method := .get
    url := Blob.S3.withParams (Blob.S3.objectUrl endpoint object) pairs }

/-- Why the completion document could not be produced. The writer refuses a name, a character,
a repeated attribute, or a document past its byte limit; each refusal is a request this module
could not build. -/
private def writerFailure (error : LexPat.Writer.Error) : Failure :=
  match error with
  | .invalidName name =>
      .build s!"the completion document name {repr name} is not an XML name"
  | .invalidChar scalar =>
      .build s!"the completion document carries the character U+{scalar} outside XML 1.0"
  | .duplicateAttribute name =>
      .build s!"the completion document repeats the attribute {repr name}"
  | .limitExceeded limit =>
      .build s!"the completion document exceeds the {limit}-byte limit"

/-- Order completion parts by nondecreasing part number. Every supplied `(partNumber, etag)`
pair is kept exactly once; among parts with the same part number the emitted order is
unspecified. -/
def orderedParts (parts : Array (Nat × String)) : Array (Nat × String) :=
  (parts.toList.mergeSort
    (fun left right => decide (left.1 ≤ right.1))).toArray

/-- The CompleteMultipartUpload document. Parts are sorted by ascending part number, because the
provider joins them in document order; among parts with the same part number the emitted order
is unspecified. Each ETag is emitted exactly as supplied, quotes included. Text escaping and the
byte bound are the pinned `LexPat.Writer`'s; the bound is the same fixed limit this client
applies to the XML documents it accepts. -/
private def completeMultipartUploadBody (parts : Array (Nat × String)) :
    Except Failure ByteArray :=
  let ordered := orderedParts parts
  let partNode (partNumber : Nat) (etag : String) : LexPat.Writer.Node :=
    .element
      { name := "Part"
        children := #[
          .element { name := "PartNumber", children := #[.text (toString partNumber)] },
          .element { name := "ETag", children := #[.text etag] }] }
  let root : LexPat.Writer.Element :=
    { name := "CompleteMultipartUpload"
      children := ordered.map fun part => partNode part.1 part.2 }
  match LexPat.Writer.serialize Blob.Xml.maxDocumentBytes root with
  | .ok body => .ok body
  | .error error => .error (writerFailure error)

/-- The CompleteMultipartUpload request. The completion document comes from the pinned
`LexPat.Writer`; the request itself is constructed here from the object URL, the upload
identifier, and the completion content type. -/
private def completeMultipartUploadRequest (endpoint : Endpoint) (object : ObjectRef)
    (uploadId : String) (parts : Array (Nat × String)) : Except Failure Http.Request := do
  let body ← completeMultipartUploadBody parts
  let header ←
    match Header.of? "Content-Type" "application/xml" with
    | .ok header => pure header
    | .error _ => throw (.build "the operation produced an invalid Content-Type header")
  pure
    { method := .post
      url := Blob.S3.withParams (Blob.S3.objectUrl endpoint object) #[("uploadId", uploadId)]
      headers := #[header]
      body }

/-! ## Operations -/

/-- Start a multipart upload and return the provider's upload identifier. The identifier is
required by every later operation on this upload. -/
def createMultipartUpload (client : Blob.Client m) [Monad m] [Blob.Transport m]
    (object : ObjectRef) (contentType : Option String := none) :
    m (Except Failure String) := do
  match Blob.S3.createMultipartUpload client.endpoint object contentType with
  | .error detail => pure (.error (.build detail))
  | .ok request =>
      bufferedExchange client request false fun response => uploadIdOf response.body

/-- Upload one part. The ETag is returned exactly as received, quotes included. There is no
automatic retry: a caller retries a failed part by invoking this operation again, and a
source-backed body can be replayed because the transport opens a fresh cursor per attempt. -/
def uploadPart (client : Blob.Client m) [Monad m] [Blob.Transport m]
    (object : ObjectRef) (uploadId : String) (partNumber : Nat) (body : PartBody) :
    m (Except Failure String) := do
  match body with
  | .bytes data =>
      match Blob.S3.uploadPart client.endpoint object uploadId partNumber data with
      | .error detail => pure (.error (.build detail))
      | .ok request => bufferedExchange client request false etagOf
  | .source source =>
      match Blob.S3.uploadPart client.endpoint object uploadId partNumber .empty with
      | .error detail => pure (.error (.build detail))
      | .ok request =>
          bufferedExchange client { request with bodySource := some source } true etagOf

/-- Complete the identified multipart upload. The parts are sent sorted by ascending part
number, because the provider joins them in document order, and every ETag is sent exactly as
supplied, quotes included. Only a 2xx provider response is success. -/
def completeMultipartUpload (client : Blob.Client m) [Monad m] [Blob.Transport m]
    (object : ObjectRef) (uploadId : String) (parts : Array (Nat × String)) :
    m (Except Failure Unit) := do
  match completeMultipartUploadRequest client.endpoint object uploadId parts with
  | .error failure => pure (.error failure)
  | .ok request => bufferedExchange client request false fun _ => .ok ()

/-- Abort the identified multipart upload. Only a 2xx provider response is success. -/
def abortMultipartUpload (client : Blob.Client m) [Monad m] [Blob.Transport m]
    (object : ObjectRef) (uploadId : String) : m (Except Failure Unit) := do
  match Blob.S3.abortMultipartUpload client.endpoint object uploadId with
  | .error detail => pure (.error (.build detail))
  | .ok request => bufferedExchange client request false fun _ => .ok ()

/-- Request one ListParts page. The result is that page alone: a truncated page reports
`isTruncated` and `nextPartNumberMarker` for the caller, and this operation does not fetch the
next one. -/
def listParts (client : Blob.Client m) [Monad m] [Blob.Transport m]
    (object : ObjectRef) (uploadId : String) (options : ListPartsOptions := {}) :
    m (Except Failure PartsPage) := do
  bufferedExchange client
    (listPartsRequest client.endpoint object uploadId options) false pageOf

end Blob.S3.Multipart
