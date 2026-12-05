/-
  The S3 operation surface, built as `Http.Request` values.

  An operation is a pure function from an endpoint and its arguments to a request. It does not
  know which runtime sends it, and it does not sign: `Blob.SigV4.signRequest` adds the
  credential-derived headers afterwards. Keeping the two apart is what lets the request shape be
  checked on its own, and what lets one signed request be carried by either adapter.

  Endpoint style is a provider decision, not a protocol one. A path-style endpoint addresses
  `https://host/bucket/key`; a virtual-host endpoint addresses `https://bucket.host/key`. Both
  are S3; providers differ in which they accept, and a bucket name with a dot is the usual
  reason to choose path style over TLS.
-/
import Http.Value
import Blob.SigV4

namespace Blob.S3

open Http

/-! ## Endpoints and references -/

/-- Where one provider's S3-compatible API lives. `region` is the SigV4 credential scope (AWS
uses real regions; R2 uses `auto`; B2 and Hetzner use their cluster or location code). -/
structure Endpoint where
  scheme : String := "https"
  host : String
  port : Option Nat := none
  region : String
  /-- `true` addresses `/bucket/key`; `false` addresses `bucket.host/key`. -/
  pathStyle : Bool := true
  service : String := "s3"
deriving Repr

/-- One bucket. A virtual-host endpoint requires a DNS-compatible name; path style does not. -/
structure Bucket where
  name : String
deriving Repr

/-- One object. `key` is the unencoded name; the builders encode it once into the path. -/
structure ObjectRef where
  bucket : String
  key : String
deriving Repr

/-! ## URL construction -/

/-- The bucket's URL. A path-style bucket sits at `/bucket`; a virtual-host bucket is the host
prefix and sits at `/`. -/
def bucketUrl (endpoint : Endpoint) (bucket : String) : Url :=
  if endpoint.pathStyle then
    { scheme := endpoint.scheme
      host := endpoint.host
      port := endpoint.port
      path := "/" ++ Http.encodePathSegment bucket }
  else
    { scheme := endpoint.scheme
      host := bucket ++ "." ++ endpoint.host
      port := endpoint.port
      path := "/" }

/-- The object's URL. The key is encoded from UTF-8 with `/` preserved as a separator, which is
exactly the S3 canonical URI rule: encoded once, never twice. -/
def objectUrl (endpoint : Endpoint) (object : ObjectRef) : Url :=
  let bucketPart :=
    if endpoint.pathStyle then "/" ++ Http.encodePathSegment object.bucket else ""
  let host :=
    if endpoint.pathStyle then endpoint.host else object.bucket ++ "." ++ endpoint.host
  { scheme := endpoint.scheme
    host
    port := endpoint.port
    path := bucketPart ++ "/" ++ Http.encodePath object.key }

/-- Add constructing query parameters. -/
def withParams (url : Url) (pairs : Array (String × String)) : Url :=
  { url with query := .params pairs }

/-! ## Requests -/

/-- Build a request, refusing a header name or value that could not be written. -/
private def buildRequest (method : Method) (url : Url)
    (headers : Array (String × String)) (body : ByteArray) : Except String Request := do
  let mut built : Array Header := #[]
  for (name, value) in headers do
    match Header.of? name value with
    | .ok header => built := built.push header
    | .error _ => throw s!"the operation produced an invalid header {name}"

  pure { method, url, headers := built, body }

/-- `GET` an object. `range` is an inclusive `(first, last)` byte range. -/
def getObject (endpoint : Endpoint) (object : ObjectRef)
    (range : Option (Nat × Nat) := none) : Except String Request := do
  let headers :=
    match range with
    | some (first, last) => #[("Range", "bytes=" ++ toString first ++ "-" ++ toString last)]
    | none => #[]
  buildRequest .get (objectUrl endpoint object) headers .empty

/-- `HEAD` an object: metadata without a body. -/
def headObject (endpoint : Endpoint) (object : ObjectRef) : Except String Request :=
  buildRequest .head (objectUrl endpoint object) #[] .empty

/-- `PUT` an object in one request. The body is carried whole by `Http.Request`; a body larger
than memory is a multipart upload. -/
def putObject (endpoint : Endpoint) (object : ObjectRef) (body : ByteArray)
    (contentType : Option String := none) : Except String Request :=
  let headers :=
    match contentType with
    | some value => #[("Content-Type", value)]
    | none => #[]
  buildRequest .put (objectUrl endpoint object) headers body

/-- `DELETE` an object. S3 reports success for an absent key. -/
def deleteObject (endpoint : Endpoint) (object : ObjectRef) : Except String Request :=
  buildRequest .delete (objectUrl endpoint object) #[] .empty

/-- `HEAD /<bucket>`: whether the bucket exists and the caller may access it. -/
def headBucket (endpoint : Endpoint) (bucket : String) : Except String Request :=
  buildRequest .head (bucketUrl endpoint bucket) #[] .empty

/-- `GET /<bucket>?location`: the bucket's region constraint. -/
def getBucketLocation (endpoint : Endpoint) (bucket : String) : Except String Request :=
  buildRequest .get (withParams (bucketUrl endpoint bucket) #[("location", "")]) #[] .empty

/-- `PUT /<bucket>`: create a bucket. -/
def createBucket (endpoint : Endpoint) (bucket : String) : Except String Request :=
  buildRequest .put (bucketUrl endpoint bucket) #[] .empty

/-- `DELETE /<bucket>`: delete an empty bucket. -/
def deleteBucket (endpoint : Endpoint) (bucket : String) : Except String Request :=
  buildRequest .delete (bucketUrl endpoint bucket) #[] .empty

/-- `PUT` a copy from `source` to `target` in the same bucket. S3 names the source by
`x-amz-copy-source` and copies synchronously. -/
def copyObject (endpoint : Endpoint) (source target : ObjectRef) : Except String Request :=
  buildRequest .put (objectUrl endpoint target)
    #[("x-amz-copy-source",
        "/" ++ Http.encodePathSegment source.bucket ++ "/" ++ Http.encodePath source.key)]
    .empty

/-- `GET /?list-type=2` on the bucket. -/
structure ListOptions where
  keyPrefix : Option String := none
  delimiter : Option String := none
  continuationToken : Option String := none
  startAfter : Option String := none
  maxKeys : Option Nat := none
  fetchOwner : Bool := false
deriving Repr

private def pushSome (pairs : Array (String × String)) (name : String) :
    Option String → Array (String × String)
  | some value => pairs.push (name, value)
  | none => pairs

/-- List a bucket's objects with S3's V2 listing. `delimiter` with `prefix` is how a
directory-like hierarchy is requested; the response carries both keys and common prefixes. -/
def listObjectsV2 (endpoint : Endpoint) (bucket : String)
    (options : ListOptions := {}) : Except String Request := do
  let mut pairs : Array (String × String) := #[("list-type", "2")]
  pairs := pushSome pairs "prefix" options.keyPrefix
  pairs := pushSome pairs "delimiter" options.delimiter
  pairs := pushSome pairs "continuation-token" options.continuationToken
  pairs := pushSome pairs "start-after" options.startAfter
  pairs := pushSome pairs "max-keys" (options.maxKeys.map toString)
  if options.fetchOwner then pairs := pairs.push ("fetch-owner", "true")
  buildRequest .get (withParams (bucketUrl endpoint bucket) pairs) #[] .empty

/-- The V1 listing request (no `list-type`), for providers that still answer it. -/
def listObjectsV1 (endpoint : Endpoint) (bucket : String)
    (options : ListOptions := {}) : Except String Request := do
  let mut pairs : Array (String × String) := #[]
  match options.keyPrefix with
  | some value => pairs := pairs.push ("prefix", value)
  | none => pure ()
  match options.delimiter with
  | some value => pairs := pairs.push ("delimiter", value)
  | none => pure ()
  match options.continuationToken with
  | some value => pairs := pairs.push ("marker", value)
  | none => pure ()
  match options.maxKeys with
  | some value => pairs := pairs.push ("max-keys", toString value)
  | none => pure ()
  buildRequest .get (withParams (bucketUrl endpoint bucket) pairs) #[] .empty

/-- `GET /<bucket>?versions`: list object versions and delete markers. -/
def listObjectVersions (endpoint : Endpoint) (bucket : String) : Except String Request :=
  buildRequest .get (withParams (bucketUrl endpoint bucket) #[("versions", "")]) #[] .empty

/-- List the buckets the credential can see. AWS S3 and the S3-compatible providers that
implement `ListBuckets` answer this; a provider that does not is a capability, not a failure of
the request builder. -/
def listBuckets (endpoint : Endpoint) : Except String Request :=
  buildRequest .get
    { scheme := endpoint.scheme, host := endpoint.host, port := endpoint.port, path := "/" }
    #[] .empty

/-! ## Multipart upload -/

/-- Start a multipart upload. -/
def createMultipartUpload (endpoint : Endpoint) (object : ObjectRef)
    (contentType : Option String := none) : Except String Request :=
  let headers :=
    match contentType with
    | some value => #[("Content-Type", value)]
    | none => #[]
  buildRequest .post (withParams (objectUrl endpoint object) #[("uploads", "")]) headers .empty

/-- Upload one part. `partNumber` is one-based; S3 accepts 1 through 10,000. -/
def uploadPart (endpoint : Endpoint) (object : ObjectRef) (uploadId : String)
    (partNumber : Nat) (body : ByteArray) : Except String Request :=
  if partNumber == 0 || partNumber > 10000 then
    .error s!"part number {partNumber} is outside 1..10000"
  else
    let pairs : Array (String × String) :=
      #[("partNumber", toString partNumber), ("uploadId", uploadId)]
    buildRequest .put (withParams (objectUrl endpoint object) pairs) #[] body

/-- Escape one XML text node. Object keys and ETags reach the completion document, so a key
containing `&` or `<` must not break the document. -/
def xmlEscape (text : String) : String :=
  String.join (text.toList.map fun c =>
    match c with
    | '&' => "&amp;"
    | '<' => "&lt;"
    | '>' => "&gt;"
    | '"' => "&quot;"
    | '\'' => "&apos;"
    | other => String.singleton other)

/-- The `<Tagging>` body for an object. Keys and values are escaped once. -/
def taggingBody (tags : Array (String × String)) : String := Id.run do
  let mut body := "<Tagging><TagSet>"
  for (key, value) in tags do
    body := body ++ "<Tag><Key>" ++ xmlEscape key ++ "</Key><Value>" ++ xmlEscape value ++ "</Value></Tag>"
  pure (body ++ "</TagSet></Tagging>")

/-- `PUT ?tagging` on an object. -/
def putObjectTagging (endpoint : Endpoint) (object : ObjectRef)
    (tags : Array (String × String)) : Except String Request :=
  let body := (taggingBody tags).toUTF8
  buildRequest .put (withParams (objectUrl endpoint object) #[("tagging", "")])
    #[("Content-Type", "application/xml")] body

/-- `GET ?tagging` on an object. -/
def getObjectTagging (endpoint : Endpoint) (object : ObjectRef) : Except String Request :=
  buildRequest .get (withParams (objectUrl endpoint object) #[("tagging", "")]) #[] .empty

/-- The `<Delete>` body for a multi-object delete. -/
def deleteObjectsBody (keys : Array String) : String := Id.run do
  let mut body := "<Delete>"
  for key in keys do
    body := body ++ "<Object><Key>" ++ xmlEscape key ++ "</Key></Object>"
  pure (body ++ "</Delete>")

/-- `POST ?delete` on a bucket: delete several objects in one request. -/
def deleteObjects (endpoint : Endpoint) (bucket : String) (keys : Array String) :
    Except String Request :=
  let body := (deleteObjectsBody keys).toUTF8
  buildRequest .post (withParams (bucketUrl endpoint bucket) #[("delete", "")])
    #[("Content-Type", "application/xml")] body

/-- The completion document: one `Part` per uploaded part, in the order supplied. S3 requires
ascending part numbers; callers get that from the upload plan rather than from an accident of
array order. The document is checked by the vector suite against a hand-written expectation. -/
def completeMultipartUploadBody (parts : Array (Nat × String)) : String :=
  let partXml := String.join (parts.toList.map fun (number, etag) =>
    "<Part><PartNumber>" ++ toString number ++ "</PartNumber><ETag>" ++
      xmlEscape etag ++ "</ETag></Part>")
  "<CompleteMultipartUpload>" ++ partXml ++ "</CompleteMultipartUpload>"

/-- Complete a multipart upload. -/
def completeMultipartUpload (endpoint : Endpoint) (object : ObjectRef) (uploadId : String)
    (parts : Array (Nat × String)) : Except String Request :=
  buildRequest .post (withParams (objectUrl endpoint object) #[("uploadId", uploadId)])
    #[("Content-Type", "application/xml")] (completeMultipartUploadBody parts).toUTF8

/-- Abort a multipart upload. -/
def abortMultipartUpload (endpoint : Endpoint) (object : ObjectRef)
    (uploadId : String) : Except String Request :=
  buildRequest .delete (withParams (objectUrl endpoint object) #[("uploadId", uploadId)])
    #[] .empty

/-! ## Response values -/

/-- One object as a listing reports it. The ETag is retained with its quotes, because a
multipart completion sends it back exactly as received. -/
structure ObjectSummary where
  key : String
  etag : String
  size : Nat
  lastModified : String
deriving Repr

/-- One page of a V2 listing. `isTruncated` with `nextContinuationToken` is the only correct
stop condition; an empty page is not. -/
structure ListPage where
  objects : Array ObjectSummary := #[]
  commonPrefixes : Array String := #[]
  isTruncated : Bool := false
  nextContinuationToken : Option String := none
deriving Repr

/-- One in-progress multipart upload. -/
structure MultipartUpload where
  bucket : String
  key : String
  uploadId : String
deriving Repr

end Blob.S3
