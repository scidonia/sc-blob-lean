/-
  Provider descriptors for the S3-compatible APIs this client speaks.

  A descriptor is pure data. It carries the provider's endpoint host pattern, how the SigV4
  scope region is chosen, which addressing styles the provider documents, the authentication
  scheme, the capability values for `ListBuckets`, bucket creation, multipart upload,
  `UploadPartCopy`, `ListMultipartUploads`, object version listing, presigning, ACLs, object
  tagging, and multi-object delete, the conditional-write capability and the version token kind
  it compares, the bucket-retention feature status, and the material quirks that qualify those
  values. Resolving a descriptor yields an existing `Blob.S3.Endpoint`, so the request builders
  in `Blob.S3` consume it without knowing which provider produced it.

  The capability values are this release's evidence-backed statement, not a claim about what
  the provider protocol can ever do. `Support.unverified` means the available evidence does not
  establish that this client can issue the operation: either the official documentation
  reviewed for this release does not establish it, or the request this client builds does not
  meet a documented requirement. It is refused and stays visible for a later evidence-backed
  change. `Support.unsupported` means the provider's S3-compatible API does not implement the
  operation: its documentation says so, or a recorded call was answered with a typed
  `NotImplemented`. A provider page that merely omits the operation is not that evidence. A
  refusal is typed by provider and operation or address style, and never reports an empty
  success.

  `Descriptor.conditionalWrite` is a write precondition's capability rather than an operation
  this client issues: it records whether the provider documents conditional writes and, when it
  does, which version token kind it compares. AWS S3 and the GCS XML API document them,
  comparing an ETag and a generation respectively; the GCS condition is
  `x-goog-if-generation-match`, not the `If-Match`/`If-None-Match` of a read. Cloudflare R2,
  Backblaze B2, and Hetzner Object Storage have no established evidence, so their value is
  `.unverified` and no token kind or mapping is offered. Azure's capability belongs to its own
  backend and is not represented here. A provider or token kind the capability cannot honor is
  refused by `Descriptor.preflight` before any request is built.

  `Capabilities.retention` is a provider-feature status rather than an operation this client
  issues. It records whether the provider's S3-compatible API offers bucket default retention;
  it does not state that this client can configure, inspect, or enforce a retention policy,
  because no such request builder exists here. A provider's separate native locking API is
  outside this status.

  Every descriptor uses SigV4 with service scope `s3` and an HTTPS endpoint on the default
  port. GCS's native JSON API, a separate endpoint form, request protocol, and OAuth
  2.0/Bearer authentication route, and Azure's Shared Key/SAS authentication are not
  represented here.

  ## Sources

  * AWS S3: regional endpoints <https://docs.aws.amazon.com/general/latest/gr/s3.html>,
    virtual hosting and path-style requests
    <https://docs.aws.amazon.com/AmazonS3/latest/userguide/VirtualHosting.html>,
    ListBuckets <https://docs.aws.amazon.com/AmazonS3/latest/API/API_ListBuckets.html>,
    CreateBucket <https://docs.aws.amazon.com/AmazonS3/latest/API/API_CreateBucket.html>,
    UploadPartCopy <https://docs.aws.amazon.com/AmazonS3/latest/API/API_UploadPartCopy.html>,
    ListMultipartUploads
    <https://docs.aws.amazon.com/AmazonS3/latest/API/API_ListMultipartUploads.html>,
    presigned URLs
    <https://docs.aws.amazon.com/AmazonS3/latest/userguide/using-presigned-url.html>,
    Object Ownership
    <https://docs.aws.amazon.com/AmazonS3/latest/userguide/about-object-ownership.html>,
    ListObjectVersions
    <https://docs.aws.amazon.com/AmazonS3/latest/API/API_ListObjectVersions.html>, Object
    Lock <https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html>.
  * GCS XML API: request endpoints
    <https://docs.cloud.google.com/storage/docs/request-endpoints>, credential scope
    <https://docs.cloud.google.com/storage/docs/authentication/signatures>, GET Service
    <https://docs.cloud.google.com/storage/docs/xml-api/get-service>, PUT Bucket creation
    <https://docs.cloud.google.com/storage/docs/xml-api/put-bucket-create>, XML API methods
    <https://docs.cloud.google.com/storage/docs/xml-api/reference-methods>, list multipart
    uploads <https://docs.cloud.google.com/storage/docs/xml-api/get-bucket-uploads>, multipart
    uploads <https://cloud.google.com/storage/docs/multipart-uploads>, the XML listing with
    `versions` <https://docs.cloud.google.com/storage/docs/xml-api/get-bucket-list>, bucket
    retention <https://docs.cloud.google.com/storage/docs/bucket-lock>,
    <https://docs.cloud.google.com/storage/docs/using-bucket-lock>, and the migration
    differences from Amazon S3 <https://cloud.google.com/storage/docs/migrating>.
  * Cloudflare R2: S3 API compatibility <https://developers.cloudflare.com/r2/api/s3/api/>,
    which lists `ListBuckets`, `CreateBucket`, `UploadPartCopy`, and `ListMultipartUploads` as
    implemented, presigned URLs
    <https://developers.cloudflare.com/r2/api/s3/presigned-urls/>. The
    SigV4 S3 API is distinct from the Bearer-token REST list route
    <https://developers.cloudflare.com/api/resources/r2/subresources/buckets/methods/list/>;
    R2's native bucket locks are a separate Cloudflare API, and the compatibility table records
    the S3 Object Lock surface as unimplemented.
  * Backblaze B2: S3-compatible API
    <https://www.backblaze.com/docs/cloud-storage-call-the-s3-compatible-api>, whose supported
    calls include `ListBuckets`, `Create Bucket` (`PUT`), and `List Multipart Uploads`, S3
    Upload Part Copy <https://www.backblaze.com/apidocs/s3-upload-part-copy>, ACL and presign
    constraints
    <https://www.backblaze.com/docs/cloud-storage-s3-compatible-api>, restricted-key
    `listAllBucketNames` mapping
    <https://www.backblaze.com/docs/cloud-storage-map-iam-policies-and-s3-acls-to-backblaze-b2-access-controls>,
    S3 List Object Versions <https://www.backblaze.com/apidocs/s3-list-object-versions>,
    default bucket retention
    <https://www.backblaze.com/docs/cloud-storage-object-lock>, and S3 Object Lock
    <https://www.backblaze.com/docs/cloud-storage-enable-object-lock-with-the-s3-compatible-api>.
  * Hetzner Object Storage: available endpoints
    <https://docs.hetzner.com/storage/object-storage/overview>, S3-compatible tools
    <https://docs.hetzner.com/storage/object-storage/getting-started/using-s3-api-tools/>,
    virtual-host library example
    <https://docs.hetzner.com/storage/object-storage/getting-started/using-libraries/>,
    supported actions and exceptions
    <https://docs.hetzner.com/storage/object-storage/supported-actions/>, which lists bucket
    `Create`, versioning
    <https://docs.hetzner.com/storage/object-storage/howto-protect-objects/protect-versioning/>,
    and Object Lock retention
    <https://docs.hetzner.com/storage/object-storage/howto-protect-objects/protect-object-lock-retention/>.
-/
import Blob.Condition
import Blob.S3

namespace Blob.Provider

open Blob.Condition

/-! ## Provider and style identity -/

/-- One provider named by this module. `gcsXml` is the S3-compatible XML API; GCS's native
JSON API is a separate endpoint form, request protocol, and OAuth 2.0/Bearer authentication
route, not represented here. -/
inductive Provider where
  | aws
  | gcsXml
  | r2
  | b2
  | hetzner
deriving Repr, BEq, DecidableEq

/-- S3 request addressing. `path` addresses `/bucket/key` below the endpoint host;
`virtualHosted` addresses `bucket.endpoint-host/key`. -/
inductive AddressStyle where
  | path
  | virtualHosted
deriving Repr, BEq, DecidableEq

namespace AddressStyle

/-- Whether the style is `S3.Endpoint.pathStyle`. -/
def pathStyle : AddressStyle → Bool
  | .path => true
  | .virtualHosted => false

end AddressStyle

/-! ## Generic descriptor data -/

/-- The host pattern a provider serves. A fixed host serves every account; a parameterized
host is `before ++ input ++ after`, where the input is the caller's account id, region, or
location. -/
inductive HostTemplate where
  | fixed (host : String)
  | parameterized (before : String) (after : String)
deriving Repr, BEq, DecidableEq

namespace HostTemplate

/-- Substitute one caller value into the template. A fixed host ignores the value. -/
def render (template : HostTemplate) (value : String) : String :=
  match template with
  | .fixed host => host
  | .parameterized before after => before ++ value ++ after

end HostTemplate

/-- How the SigV4 credential scope region is chosen. -/
inductive RegionPolicy where
  /-- The caller supplies the scope region; the descriptor establishes no default. -/
  | callerSupplied
  /-- The provider documents this default plus any accepted aliases. -/
  | default (region : String) (aliases : Array String)
deriving Repr, BEq, DecidableEq

/-- The authentication scheme a descriptor uses. Only SigV4 over the `s3` service is in
scope here; GCS's native JSON API (OAuth 2.0/Bearer) and Azure Shared Key/SAS are not. -/
inductive Auth where
  /-- `algorithm` is the SigV4 identifier `AWS4-HMAC-SHA256`; `service` is the credential
  scope service. -/
  | sigV4 (algorithm : String) (service : String)
deriving Repr, BEq, DecidableEq

/-- This release's evidence for one capability. -/
inductive Support where
  /-- The provider documents the operation and this client can issue it. -/
  | supported
  /-- The provider documents the operation with a restriction recorded in `Quirks`. -/
  | limited
  /-- The provider's S3-compatible API does not implement the operation: its documentation says
  so, or a recorded call to the provider was answered with a typed `NotImplemented`. A provider
  page that merely omits the operation is not this evidence. -/
  | unsupported
  /-- The available evidence does not establish that this client can issue the operation: the
  provider documentation does not establish it, or a documented request requirement is not yet
  met here. The operation is refused and stays visible for a later evidence-backed change. -/
  | unverified
deriving Repr, BEq, DecidableEq

/-- This release's evidence for a provider feature that this client does not issue as an
operation. `Capabilities.retention` is the bucket-retention case: it records this release's
evidence about the provider's S3-compatible bucket retention, not that this client can
configure, inspect, or enforce a retention policy, because no retention request builder exists
here. A provider's separate native locking API is outside this status. -/
inductive FeatureSupport where
  /-- The provider documents S3 Object Lock and bucket default retention. -/
  | supported
  /-- The provider documents the feature only under a recorded precondition; the precondition
  is stated where the value is assigned. -/
  | limited
  /-- The provider's S3-compatible API does not implement S3 Object Lock. A separate native
  locking feature is outside this status. -/
  | unsupported
  /-- The available evidence does not establish the provider's behavior. -/
  | unverified
deriving Repr, BEq, DecidableEq

/-- The reasons a capability or style can be refused. -/
inductive RefusalReason where
  /-- The provider documents, or a recorded call reported with a typed `NotImplemented`, that
  the capability is not implemented. -/
  | notImplemented
  /-- The available evidence does not establish that this client can issue the capability;
  fail closed. -/
  | unverified
deriving Repr, BEq, DecidableEq

/-- One operation whose provider support is recorded. Bucket and object ACLs are separate
because providers differ in whether an object ACL is independent of the bucket ACL. Object
tagging is the object `?tagging` subresource read and write; multi-object delete is the
bucket `POST ?delete` request. `UploadPartCopy` is separate from the multipart lifecycle
because providers differ in whether a part can be copied from a source object, and a provider
that supports multipart upload need not support copying into a part. `ListMultipartUploads` is
the bucket `GET ?uploads` listing of in-progress uploads, separate again because a provider
that supports the lifecycle need not support listing what is in progress. `ListObjectVersions`
is the bucket `GET ?versions` listing of object versions and delete markers. -/
inductive Operation where
  | listBuckets
  | createBucket
  | multipartUpload
  | uploadPartCopy
  | listMultipartUploads
  | listObjectVersions
  | presignGet
  | presignPut
  | bucketAcl
  | objectAcl
  | objectTagging
  | multiObjectDelete
deriving Repr, BEq, DecidableEq

/-- A typed refusal naming the provider and the capability it will not provide. -/
inductive Unsupported where
  | operation (provider : Provider) (operation : Operation) (reason : RefusalReason)
  | addressStyle (provider : Provider) (style : AddressStyle) (reason : RefusalReason)
  /-- The provider's conditional-write capability does not honor conditional writes; `reason`
  separates a documented absence from unverified support. -/
  | conditionalWrite (provider : Provider) (reason : RefusalReason)
  /-- The provider's conditional-write capability compares another token kind. `accepted` is
  the kind it honors and `found` is the kind the precondition carries. -/
  | conditionalWriteToken (provider : Provider) (accepted found : TokenKind)
  /-- One write supplied both the legacy `ifNoneMatch` and a shared precondition. -/
  | ifNoneMatchWithPrecondition (provider : Provider)
deriving Repr, BEq, DecidableEq

/-- The capability values for the operations in scope, and the provider-feature statuses that
are not operations this client issues. -/
structure Capabilities where
  listBuckets : Support := .unverified
  createBucket : Support := .unverified
  multipartUpload : Support := .unverified
  uploadPartCopy : Support := .unverified
  listMultipartUploads : Support := .unverified
  listObjectVersions : Support := .unverified
  presignGet : Support := .unverified
  presignPut : Support := .unverified
  bucketAcl : Support := .unverified
  objectAcl : Support := .unverified
  objectTagging : Support := .unverified
  multiObjectDelete : Support := .unverified
  /-- Bucket default retention on the provider's S3-compatible API, as a provider feature.
  There is no retention request builder here, so this value never means the client can
  configure or enforce it. A provider's separate native locking API is outside this status. -/
  retention : FeatureSupport := .unverified
deriving Repr, BEq, DecidableEq

namespace Capabilities

/-- Look up one operation's capability. -/
def support (capabilities : Capabilities) : Operation → Support
  | .listBuckets => capabilities.listBuckets
  | .createBucket => capabilities.createBucket
  | .multipartUpload => capabilities.multipartUpload
  | .uploadPartCopy => capabilities.uploadPartCopy
  | .listMultipartUploads => capabilities.listMultipartUploads
  | .listObjectVersions => capabilities.listObjectVersions
  | .presignGet => capabilities.presignGet
  | .presignPut => capabilities.presignPut
  | .bucketAcl => capabilities.bucketAcl
  | .objectAcl => capabilities.objectAcl
  | .objectTagging => capabilities.objectTagging
  | .multiObjectDelete => capabilities.multiObjectDelete

end Capabilities

/-- Which addressing styles a provider documents, and the style a caller gets when it does
not choose explicitly. -/
structure StylePolicy where
  path : Support := .unverified
  virtualHosted : Support := .unverified
  /-- `none` means the caller must choose explicitly; the provider documents no default. -/
  default : Option AddressStyle := none
deriving Repr, BEq, DecidableEq

namespace StylePolicy

/-- Look up one style's support. -/
def support (policy : StylePolicy) : AddressStyle → Support
  | .path => policy.path
  | .virtualHosted => policy.virtualHosted

/-- Whether the style is documented as supported or limited. -/
def accepts (policy : StylePolicy) (style : AddressStyle) : Bool :=
  match policy.support style with
  | .supported => true
  | .limited => true
  | .unsupported => false
  | .unverified => false

end StylePolicy

/-- The material facts that qualify a provider's capability values. Each field is `false`,
`none`, or empty when the cited documentation does not establish it. -/
structure Quirks where
  /-- `GET Service` returns at most this many buckets (GCS XML API: 1,000). -/
  listBucketsMaxResults : Option Nat := none
  /-- A restricted `ListBuckets` key additionally needs this permission (B2:
  `listAllBucketNames`). -/
  listBucketsRestrictedKeyPermission : Option String := none
  /-- The S3-compatible `ListBuckets` is distinct from a separate REST route that
  authenticates with a Bearer API token (R2). -/
  listBucketsDiffersFromRestBearerRoute : Bool := false
  /-- The maximum documented presigned-URL lifetime in seconds (AWS: 604,800). -/
  presignMaxLifetimeSeconds : Option Nat := none
  /-- Reusing a multipart part number replaces the earlier part, and a failed replacement
  can lose it (R2). -/
  reusedMultipartPartReplaces : Bool := false
  /-- The provider's documented multipart limits apply (Hetzner). -/
  multipartLimitsApply : Bool := false
  /-- The provider documents that form-POST upload is absent (R2, B2 presigned POST). Absence
  of this flag does not assert support; it means the cited pages do not record it. -/
  formPostUploadUnsupported : Bool := false
  /-- The bucket-level ACL values the provider documents (B2: `private`, `public-read`). -/
  bucketAclValues : Array String := #[]
  /-- The provider documents that an object ACL is not independent of its bucket ACL (B2). -/
  objectAclNotIndependent : Bool := false
  /-- Bucket-creation ACL values are documented, but that alone does not establish a general
  ACL-operation API (Hetzner: `private`, `public-read`). -/
  bucketCreationAclValues : Array String := #[]
  /-- Virtual-hosted HTTPS with a dotted bucket name can fail the provider's wildcard
  certificate; choose path style (AWS). -/
  dottedBucketVirtualHostTlsRisk : Bool := false
  /-- Domain-named buckets cannot use virtual-hosted style (GCS). -/
  domainNamedBucketVirtualHostUnsupported : Bool := false
  /-- The provider also exposes a native JSON API with a separate endpoint form, request
  protocol, and authentication route; this descriptor covers only the S3-compatible XML API
  (GCS: XML API with HMAC/SigV4 versus native JSON API with OAuth 2.0/Bearer). Both routes
  are documented at <https://docs.cloud.google.com/storage/docs/request-endpoints> and
  <https://docs.cloud.google.com/storage/docs/authentication/signatures>. -/
  nativeJsonApiSeparateEndpointProtocolAuth : Bool := false
  /-- ACL behavior depends on bucket ownership or configuration, so the descriptor's ACL
  capability is provider-level only, not a promise for every bucket (AWS Object Ownership). -/
  aclDependsOnBucketOwnership : Bool := false
  /-- The SigV4 scope region matching the endpoint region is an inference, not a statement
  of the cited provider page (B2). -/
  scopeRegionMatchesEndpointInferred : Bool := false
deriving Repr, BEq, DecidableEq

/-! ## The descriptor -/

/-- A resolved provider descriptor. `endpoint` is the value the existing `Blob.S3` request
builders consume; the remaining fields explain how it was chosen and what the provider
documents. -/
structure Descriptor where
  provider : Provider
  /-- The template that produced `endpoint.host`. -/
  hostTemplate : HostTemplate
  /-- The caller value substituted into a parameterized template; `none` for a fixed host. -/
  hostInput : Option String := none
  /-- How `endpoint.region` was chosen. -/
  regionPolicy : RegionPolicy
  /-- The resolved endpoint, on HTTPS and the default port. -/
  endpoint : S3.Endpoint
  auth : Auth
  styles : StylePolicy
  capabilities : Capabilities
  /-- The provider's conditional-write evidence and the token kind it compares, separate from
  `capabilities` because a conditional write is a precondition on one write, not an operation
  this module issues. `unverified` is the fail-closed default. -/
  conditionalWrite : ConditionalWrite := .unverified
  quirks : Quirks
deriving Repr

namespace Descriptor

/-- One operation's capability. -/
def support (descriptor : Descriptor) (operation : Operation) : Support :=
  descriptor.capabilities.support operation

/-- Refuse an operation this release does not support for the provider. A supported or
limited operation succeeds; an unsupported or unverified one returns the typed refusal. -/
def checkOperation (descriptor : Descriptor) (operation : Operation) :
    Except Unsupported Unit :=
  match descriptor.support operation with
  | .supported => .ok ()
  | .limited => .ok ()
  | .unsupported => .error (.operation descriptor.provider operation .notImplemented)
  | .unverified => .error (.operation descriptor.provider operation .unverified)

/-- Refuse an address style this release does not support for the provider. -/
def checkStyle (descriptor : Descriptor) (style : AddressStyle) : Except Unsupported Unit :=
  match descriptor.styles.support style with
  | .supported => .ok ()
  | .limited => .ok ()
  | .unsupported => .error (.addressStyle descriptor.provider style .notImplemented)
  | .unverified => .error (.addressStyle descriptor.provider style .unverified)

/-- Validate one write's conditional sources against this descriptor and render the header the
request builder must add. A provider that does not honor conditional writes, a token kind it
does not compare, and a write that supplies both the legacy `ifNoneMatch` and a shared
precondition are refused here, from pure capability data, before the clock is read or a request
is built, signed, or sent. With no shared precondition the result is `none`, so a lone
`ifNoneMatch` stays on the caller's existing request path. -/
def preflight (descriptor : Descriptor) (ifNoneMatch : Option String)
    (precondition : Option Precondition) : Except Unsupported (Option ConditionalHeader) :=
  match descriptor.conditionalWrite.preflight ifNoneMatch precondition with
  | .ok header => .ok header
  | .error .unsupported => .error (.conditionalWrite descriptor.provider .notImplemented)
  | .error .unverified => .error (.conditionalWrite descriptor.provider .unverified)
  | .error (.tokenKind accepted found) =>
      .error (.conditionalWriteToken descriptor.provider accepted found)
  | .error .ifNoneMatchWithPrecondition =>
      .error (.ifNoneMatchWithPrecondition descriptor.provider)

end Descriptor

/-! ## Construction -/

/-- The SigV4 authentication every descriptor in this module uses. -/
def sigV4S3 : Auth := .sigV4 "AWS4-HMAC-SHA256" "s3"

/-- Build a descriptor for one provider and selected address style. The only construction
failure is a style the provider does not document, which is typed and fail-closed. -/
private def build (provider : Provider) (hostTemplate : HostTemplate)
    (hostInput : Option String) (regionPolicy : RegionPolicy) (region : String)
    (styles : StylePolicy) (capabilities : Capabilities)
    (conditionalWrite : ConditionalWrite) (quirks : Quirks)
    (style : AddressStyle) : Except Unsupported Descriptor := do
  match styles.support style with
  | .supported | .limited =>
      pure
        { provider
          hostTemplate
          hostInput
          regionPolicy
          endpoint :=
            { scheme := "https"
              host := hostTemplate.render (hostInput.getD "")
              port := none
              region
              pathStyle := style.pathStyle
              service := "s3" }
          auth := sigV4S3
          styles
          capabilities
          conditionalWrite
          quirks }
  | .unsupported => throw (.addressStyle provider style .notImplemented)
  | .unverified => throw (.addressStyle provider style .unverified)

/-! ### AWS S3 -/

/-- AWS S3 in an explicit bucket region. The host is `s3.<region>.amazonaws.com`
<https://docs.aws.amazon.com/general/latest/gr/s3.html>. Both path-style and virtual-hosted
addressing are documented
<https://docs.aws.amazon.com/AmazonS3/latest/userguide/VirtualHosting.html>; the style is an
explicit argument because neither is a universal default. A dotted bucket name addressed
virtual-hosted over HTTPS can fail the wildcard certificate, so such a caller selects path
style. `ListBuckets` is supported
<https://docs.aws.amazon.com/AmazonS3/latest/API/API_ListBuckets.html>, and `CreateBucket`
is supported <https://docs.aws.amazon.com/AmazonS3/latest/API/API_CreateBucket.html>;
multipart operations, including `UploadPartCopy` and `ListMultipartUploads`, are part of the S3
API <https://docs.aws.amazon.com/AmazonS3/latest/API/API_CreateMultipartUpload.html>,
<https://docs.aws.amazon.com/AmazonS3/latest/API/API_UploadPartCopy.html>,
<https://docs.aws.amazon.com/AmazonS3/latest/API/API_ListMultipartUploads.html>. Presigned
URLs have a seven-day maximum
<https://docs.aws.amazon.com/AmazonS3/latest/userguide/using-presigned-url.html>. ACLs are
supported by the provider API, but Object Ownership or bucket configuration can disable them,
so the capability is provider-level only
<https://docs.aws.amazon.com/AmazonS3/latest/userguide/about-object-ownership.html>. Object
tagging is supported on general-purpose buckets
<https://docs.aws.amazon.com/AmazonS3/latest/API/API_PutObjectTagging.html>; directory buckets
are outside this descriptor. `DeleteObjects` is documented
<https://docs.aws.amazon.com/AmazonS3/latest/API/API_DeleteObjects.html>, but a general-purpose
bucket requires `Content-MD5` on the request, which this client does not add. The capability is
therefore `.unverified` and the operation fails closed until the client can issue it. The
`ListObjectVersions` operation returns metadata about all versions and is issued as
`GET ?versions` <https://docs.aws.amazon.com/AmazonS3/latest/API/API_ListObjectVersions.html>;
it is `.supported` for the general-purpose buckets this descriptor covers. Bucket default
retention and Object Lock are documented
<https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html>; Object Lock requires
versioning and is enabled at bucket creation, so `retention` is `.supported` as a provider
feature. A conditional write compares the ETag: create-only is `If-None-Match: *` and a match
is `If-Match: <ETag>`
<https://docs.aws.amazon.com/AmazonS3/latest/userguide/conditional-writes.html>, so
`conditionalWrite` is `.supported .etag`. -/
def aws (region : String) (style : AddressStyle) : Except Unsupported Descriptor :=
  build .aws (.parameterized "s3." ".amazonaws.com") (some region) .callerSupplied region
    { path := .supported, virtualHosted := .supported, default := none }
    { listBuckets := .supported
      createBucket := .supported
      multipartUpload := .supported
      uploadPartCopy := .supported
      listMultipartUploads := .supported
      listObjectVersions := .supported
      presignGet := .supported
      presignPut := .supported
      bucketAcl := .supported
      objectAcl := .supported
      objectTagging := .supported
      multiObjectDelete := .unverified
      retention := .supported }
    (.supported .etag)
    { presignMaxLifetimeSeconds := some 604800
      dottedBucketVirtualHostTlsRisk := true
      aclDependsOnBucketOwnership := true }
    style

/-! ### Google Cloud Storage XML API -/

/-- Google Cloud Storage's S3-compatible XML API. The host is fixed at
`storage.googleapis.com`, and both path-style and virtual-hosted endpoints are documented
<https://docs.cloud.google.com/storage/docs/request-endpoints>; a domain-named bucket cannot
use virtual-hosted style, which the quirk records. The caller supplies the SigV4 scope
location (the bucket's resource location is recommended); the documentation permits any
scope location, so there is no universal default. Authentication for this XML API is an HMAC
key signed with `AWS4-HMAC-SHA256` and service `s3`. GCS's native JSON API is a separate
endpoint form, request protocol, and OAuth 2.0/Bearer authentication route, not represented
by this descriptor
<https://docs.cloud.google.com/storage/docs/request-endpoints>,
<https://docs.cloud.google.com/storage/docs/authentication/signatures>. XML `GET Service`
lists at most 1,000 buckets
<https://docs.cloud.google.com/storage/docs/xml-api/get-service>, and a `PUT` request to the
bucket creates it <https://docs.cloud.google.com/storage/docs/xml-api/put-bucket-create>;
the XML API ACL methods are
documented <https://docs.cloud.google.com/storage/docs/xml-api/reference-methods>. S3-compatible
XML multipart uploads interoperate with Amazon S3
<https://cloud.google.com/storage/docs/multipart-uploads>; signed URLs are usable only through
XML API endpoints <https://cloud.google.com/storage/docs/access-control/signed-urls>.
`UploadPartCopy` is `.unsupported`: the XML API does not implement it, Google documents that a
tool switching from single-part copy to it fails with `NotImplemented`
<https://cloud.google.com/storage/docs/migrating>, and a live XML API call answered with that
error code. `ListMultipartUploads` is `.supported`: the XML API documents listing a bucket's
in-progress multipart uploads
<https://docs.cloud.google.com/storage/docs/xml-api/get-bucket-uploads>, and the XML multipart
uploads interoperate with Amazon S3
<https://cloud.google.com/storage/docs/multipart-uploads>. Object
tagging is `.unsupported`: the XML API method list has no object-tagging operation, its `tagging`
parameter is documented for bucket labels, and Cloud Storage states that tags cannot be applied
to objects <https://docs.cloud.google.com/storage/docs/xml-api/reference-methods>,
<https://docs.cloud.google.com/storage/docs/xml-api/reference-headers>,
<https://docs.cloud.google.com/storage/docs/tags-and-labels>. The XML API documents
multi-object delete through `POST Bucket` with `?delete`
<https://docs.cloud.google.com/storage/docs/xml-api/post-bucket>, but a live call to the XML
endpoint is refused. The conflicting evidence leaves the operation `.unverified`, and it fails
closed rather than claiming either outcome. The XML listing with `versions` returns all object
versions on a versioned bucket
<https://docs.cloud.google.com/storage/docs/xml-api/get-bucket-list>, so `ListObjectVersions` is
`.supported`; the response carries a `VersionId` only in the XML interop format, and this route
returns the document verbatim rather than claiming a parsed version projection. Bucket
retention policy and enforcement are documented
<https://docs.cloud.google.com/storage/docs/bucket-lock>,
<https://docs.cloud.google.com/storage/docs/using-bucket-lock>, but a live XML `DELETE` of an
object inside a retained bucket succeeded (issue #13), so the available evidence does not
establish that retention is enforced on this route and `retention` is `.unverified`. A
conditional write compares `x-goog-if-generation-match`, with `0` meaning create-only, and the
XML API's `If-Match` and `If-None-Match` condition a read
<https://docs.cloud.google.com/storage/docs/request-preconditions>, so `conditionalWrite` is
`.supported .generation`. -/
def gcsXml (location : String) (style : AddressStyle) : Except Unsupported Descriptor :=
  build .gcsXml (.fixed "storage.googleapis.com") none .callerSupplied location
    { path := .supported, virtualHosted := .supported, default := none }
    { listBuckets := .limited
      createBucket := .supported
      multipartUpload := .supported
      uploadPartCopy := .unsupported
      listMultipartUploads := .supported
      listObjectVersions := .supported
      presignGet := .supported
      presignPut := .supported
      bucketAcl := .supported
      objectAcl := .supported
      objectTagging := .unsupported
      multiObjectDelete := .unverified
      retention := .unverified }
    (.supported .generation)
    { listBucketsMaxResults := some 1000
      domainNamedBucketVirtualHostUnsupported := true
      nativeJsonApiSeparateEndpointProtocolAuth := true }
    style

/-! ### Cloudflare R2 -/

/-- Cloudflare R2. The host is `<account-id>.r2.cloudflarestorage.com`, and the signing
region defaults to `auto`; the empty string and `us-east-1` are documented aliases, while the
descriptor's output stays `auto` <https://developers.cloudflare.com/r2/api/s3/api/>. Both
virtual-hosted (`<bucket>.<account-id>.r2.cloudflarestorage.com/<key>`) and path-style
(`<account-id>.r2.cloudflarestorage.com/<bucket>/<key>`) addressing are documented, with
virtual-hosted the default
<https://developers.cloudflare.com/r2/api/s3/presigned-urls/>. `ListBuckets`, multipart
upload, ACL status, and `CreateBucket` come from the S3 API compatibility table
<https://developers.cloudflare.com/r2/api/s3/api/>; the table records `UploadPartCopy` and
`ListMultipartUploads` as implemented, and a live row completed the copy; the table records
that the ACL and
Object Lock headers on `CreateBucket` are not implemented, and the bare `PUT` this client
issues sends none of them. GET/PUT presigning uses AWS SigV4
<https://developers.cloudflare.com/r2/api/s3/presigned-urls/>. The separate REST `GET
/accounts/{account_id}/r2/buckets` route uses an API token/Bearer
<https://developers.cloudflare.com/api/resources/r2/subresources/buckets/methods/list/>.
Reusing a multipart part number replaces the earlier part, and a failed replacement can lose
that part <https://developers.cloudflare.com/r2/api/s3/api/>. Form-POST uploads are not
supported <https://developers.cloudflare.com/r2/api/s3/presigned-urls/>. The compatibility
table lists `GetObjectTagging`, `PutObjectTagging`, and `DeleteObjectTagging` under
unimplemented object-level operations, so object tagging is `.unsupported`; `DeleteObjects` is
implemented and is `.supported`
<https://developers.cloudflare.com/r2/api/s3/api/>. The compatibility table does not list
`ListObjectVersions` for either implemented or unimplemented operations, but it does mark the
bucket-versioning control operations unimplemented, and a recorded call to the S3 endpoint was
answered with a typed `NotImplemented`; the listing is therefore `.unsupported` from that
observation rather than from the omission. R2's own bucket locks are a separate Cloudflare API,
while the S3 Object Lock surface is recorded as unimplemented (the `CreateBucket` Object Lock
headers included), so `retention` is `.unsupported` for the S3 Object Lock surface; this says
nothing about the native locking API. The cited compatibility page does not establish
conditional-write behavior, so `conditionalWrite` is `.unverified`: no token kind is accepted
and no mapping is offered. -/
def r2 (accountId : String) (style : AddressStyle := .virtualHosted) :
    Except Unsupported Descriptor :=
  build .r2 (.parameterized "" ".r2.cloudflarestorage.com") (some accountId)
    (.default "auto" #["", "us-east-1"]) "auto"
    { path := .supported, virtualHosted := .supported, default := some .virtualHosted }
    { listBuckets := .supported
      createBucket := .supported
      multipartUpload := .supported
      uploadPartCopy := .supported
      listMultipartUploads := .supported
      listObjectVersions := .unsupported
      presignGet := .supported
      presignPut := .supported
      bucketAcl := .unsupported
      objectAcl := .unsupported
      objectTagging := .unsupported
      multiObjectDelete := .supported
      retention := .unsupported }
    (.unverified)
    { listBucketsDiffersFromRestBearerRoute := true
      reusedMultipartPartReplaces := true
      formPostUploadUnsupported := true }
    style

/-! ### Backblaze B2 -/

/-- Backblaze B2's S3-compatible API. The host is `s3.<region>.backblazeb2.com` and the caller
supplies the cluster/endpoint region. Matching the SigV4 scope region to the endpoint region
is an **inference** from the endpoint form, not an explicit statement on the cited
authentication page, so the descriptor's quirk labels it as inferred
<https://www.backblaze.com/docs/cloud-storage-call-the-s3-compatible-api>. Path and
virtual-host addressing are documented. `Create Bucket` (`PUT`) is listed among the
supported calls <https://www.backblaze.com/docs/cloud-storage-call-the-s3-compatible-api>.
`ListBuckets` is supported, but a restricted
application key additionally needs the `listAllBucketNames` capability
<https://www.backblaze.com/docs/cloud-storage-map-iam-policies-and-s3-acls-to-backblaze-b2-access-controls>.
Multipart upload, `List Multipart Uploads`, and GET/PUT presigning are supported; presigned POST
is not <https://www.backblaze.com/docs/cloud-storage-call-the-s3-compatible-api>. S3 Upload Part
Copy is documented <https://www.backblaze.com/apidocs/s3-upload-part-copy>. ACLs are limited to
the bucket-level `private`/`public-read` values, and an object ACL is not independent of the
bucket ACL <https://www.backblaze.com/docs/cloud-storage-s3-compatible-api>.
Object tagging is listed among the unsupported features, so it is `.unsupported`
<https://www.backblaze.com/docs/cloud-storage-s3-compatible-api>. `Delete Objects` (`POST`) is
among the supported calls, so multi-object delete is `.supported`
<https://www.backblaze.com/docs/cloud-storage-call-the-s3-compatible-api>. `GET ...?versions`
lists object versions with their metadata
<https://www.backblaze.com/apidocs/s3-list-object-versions>, so `ListObjectVersions` is
`.supported`. Default bucket retention and S3 Object Lock are documented, with default retention
requiring Object Lock when the bucket is created
<https://www.backblaze.com/docs/cloud-storage-object-lock>,
<https://www.backblaze.com/docs/cloud-storage-enable-object-lock-with-the-s3-compatible-api>,
so `retention` is `.limited`: Object Lock must be enabled when the bucket is created, and this
client does not issue that request. The cited S3-compatible pages do not state conditional-write
behavior, so `conditionalWrite` is `.unverified`: no token kind is accepted and no mapping is
offered. -/
def b2 (region : String) (style : AddressStyle) : Except Unsupported Descriptor :=
  build .b2 (.parameterized "s3." ".backblazeb2.com") (some region) .callerSupplied region
    { path := .supported, virtualHosted := .supported, default := none }
    { listBuckets := .supported
      createBucket := .supported
      multipartUpload := .supported
      uploadPartCopy := .supported
      listMultipartUploads := .supported
      listObjectVersions := .supported
      presignGet := .supported
      presignPut := .supported
      bucketAcl := .limited
      objectAcl := .unsupported
      objectTagging := .unsupported
      multiObjectDelete := .supported
      retention := .limited }
    (.unverified)
    { listBucketsRestrictedKeyPermission := some "listAllBucketNames"
      formPostUploadUnsupported := true
      bucketAclValues := #["private", "public-read"]
      objectAclNotIndependent := true
      scopeRegionMatchesEndpointInferred := true }
    style

/-! ### Hetzner Object Storage -/

/-- Hetzner Object Storage. The host is `<location>.your-objectstorage.com` and the location
identifier (`fsn1`, `nbg1`, `hel1`, ...) is also the signing region
<https://docs.hetzner.com/storage/object-storage/overview>. Virtual-host addressing is
documented and is the default
<https://docs.hetzner.com/storage/object-storage/getting-started/using-libraries/>; path-style
support is **unverified**: the S3-compatible tools guide's example sets `path: off`, which
does not establish path-style addressing, so such a request is refused instead of advertised.
Multipart upload is supported under the provider's documented limits: up to 5 GB per part and
10,000 parts <https://docs.hetzner.com/storage/object-storage/overview/>. `ListBuckets` is
supported: the official S3-compatible tools guide lists all buckets through the configured
keys and endpoint, instructing `mc ls <alias_name>` and `s3cmd ls`
<https://docs.hetzner.com/storage/object-storage/getting-started/using-s3-api-tools/>.
Bucket `Create` is supported under the documented request limitations, which restrict the
optional headers and XML body and do not affect the bare `PUT` this client issues
<https://docs.hetzner.com/storage/object-storage/supported-actions/>. Presigning and general
ACL operations are **unverified** in the provider's operation
documentation and fail closed
<https://docs.hetzner.com/storage/object-storage/supported-actions/>. The bucket-creation ACL
values `private` and `public-read` do not establish a complete ACL API, so they are recorded
as a creation-only quirk, not as ACL support
<https://docs.hetzner.com/storage/object-storage/supported-actions/>. The supported-actions
page lists `CopyObject` only within the same bucket and does not mention `UploadPartCopy`, so
that capability is `.unverified`
<https://docs.hetzner.com/storage/object-storage/supported-actions/>. The supported-actions
page does not mention `ListMultipartUploads`, so that capability is `.unverified` and fails
closed rather than being advertised
<https://docs.hetzner.com/storage/object-storage/supported-actions/>. The same page records
bucket `Tagging` as a notable exception and does not mention object tagging or a
multi-object delete action. Neither capability is established for objects, so both are
`.unverified` and fail closed
<https://docs.hetzner.com/storage/object-storage/supported-actions/>. The versioning guide
documents listing object versions with `aws s3api list-object-versions`, so
`ListObjectVersions` is `.supported`
<https://docs.hetzner.com/storage/object-storage/howto-protect-objects/protect-versioning/>.
Default retention is documented, and Object Lock must be enabled at bucket creation
<https://docs.hetzner.com/storage/object-storage/howto-protect-objects/protect-object-lock-retention/>,
so `retention` is `.limited`: Object Lock must be enabled when the bucket is created, and this
client does not issue that request. The supported-actions page does not state conditional-write
behavior, so `conditionalWrite` is `.unverified`: no token kind is accepted and no mapping is
offered. -/
def hetzner (location : String) (style : AddressStyle := .virtualHosted) :
    Except Unsupported Descriptor :=
  build .hetzner (.parameterized "" ".your-objectstorage.com") (some location)
    .callerSupplied location
    { path := .unverified, virtualHosted := .supported, default := some .virtualHosted }
    { listBuckets := .supported
      createBucket := .supported
      multipartUpload := .supported
      uploadPartCopy := .unverified
      listMultipartUploads := .unverified
      listObjectVersions := .supported
      presignGet := .unverified
      presignPut := .unverified
      bucketAcl := .unverified
      objectAcl := .unverified
      objectTagging := .unverified
      multiObjectDelete := .unverified
      retention := .limited }
    (.unverified)
    { multipartLimitsApply := true
      bucketCreationAclValues := #["private", "public-read"] }
    style

end Blob.Provider
