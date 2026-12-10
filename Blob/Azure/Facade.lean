/-
  The high-level Azure Blob Storage client surface.

  This module names, through one facade over `Blob.Azure.Client.Client m`, the Azure-native
  operations the backend implements: block-blob get, head, put, delete, list, and block upload;
  container create, delete, and list; and the supported blob service-SAS URL builder. Every
  operation forwards to the landed `Blob.Azure.Client` operation, so its result type, its typed
  `Failure` and `Unsupported` outcomes, and the layers those outcomes preserve are exactly
  that operation's. A completed service-SAS non-success response retains only status; transport
  or response-body read failures remain the backend's fixed, redacted transport failure. Nothing
  is retried, redirected, timed, retyped, or decoded a second time.

  The caller still supplies the service endpoint, the authorization form, the clock effect
  Shared Key signs with, and the `Blob.Transport` instance. The blob read and write take the
  client's per-operation options with defaults, so a call that supplies none is unchanged; a
  supplied customer-provided AES-256 key becomes that operation's `x-ms-encryption-*` headers
  only when the request target is HTTPS, and any other scheme is refused with the typed
  `Failure.build "customer-provided keys require HTTPS"` before a request is built. The key
  value redacts its octets in `Repr`. A service-SAS URL is bearer material: it redacts itself in
  `Repr`, and `SasUrl.render` is the only way to obtain the link text.

  `Blob.Azure.Client.putBlobWithVersion` is the conditional/version-token route. It sends one
  `PUT Blob` carrying at most one shared `Blob.Condition` precondition on the one key it names:
  create-only, or a match against the version token the caller holds. Its result carries the
  response's quoted `ETag` as `Metadata.version`, so a same-key revision chain needs no `HEAD`.
  The facade's `putBlob` forwards the same request but returns the client's `Unit` result: it
  returns no metadata and no token, and the facade publishes no metadata-returning write, so a
  caller that needs the response's token names the client method. Nothing here retries: a lost
  race is the backend's typed outcome — `409` and `412` as `Failure.conflict`, and a `.matches`
  write answered `404` as `Failure.notFound` — and the caller chooses whether to re-read,
  re-create, or stop.

  The names here are Azure's own vocabulary, not S3 compatibility. The S3-only operations have
  no entry: there is no `ListBuckets` or multipart upload. Blob listing is the Azure `listBlobs`
  operation, one page at a time with the server's continuation marker. The landed capability
  value still records container listing as the bucket-listing replacement and `ListBuckets` as
  refused, and asking the backend directly for the S3 operation returns the typed `Unsupported`
  outcome.

  The module imports only the runtime-neutral Azure client and its XML result types. It names
  no runtime adapter, so the transport stays caller-supplied.
-/
import Blob.Azure.Client
import Blob.Azure.Xml

namespace Blob.Azure.Facade

/-! ## Client values and public data -/

/-- Where one Azure Storage account's Blob service lives. -/
abbrev Endpoint := Blob.Azure.Client.Endpoint

/-- One blob inside one container. The names are unencoded; a builder encodes them once. -/
abbrev BlobRef := Blob.Azure.Client.BlobRef

/-- The Shared Key credential. Its access key redacts itself in `Repr`. -/
abbrev Credentials := Blob.Azure.Client.Credentials

/-- How a request claims its authorization. Only `.sharedKey` and a blob-scoped `.serviceSas`
URL are implemented; every other form fails closed with `Unsupported`. -/
abbrev Auth := Blob.Azure.Client.Auth

/-- One runtime's Azure client: the service endpoint, the authorization form, and the clock
effect that supplies the epoch second Shared Key signs. -/
abbrev Client (m : Type → Type) := Blob.Azure.Client.Client m

/-- Why an Azure operation did not return a result. -/
abbrev Failure := Blob.Azure.Client.Failure

/-- Why a request was not attempted. -/
abbrev Unsupported := Blob.Azure.Client.Unsupported

/-- The metadata a blob response carries. -/
abbrev Metadata := Blob.Azure.Client.Metadata

/-- One blob read, once its head has been received. `stream` is the live body the caller owns. -/
abbrev GetResult (m : Type → Type) := Blob.Azure.Client.GetResult m

/-- One block in a block-blob upload. `id` is the protocol's identifier text, used unchanged by
the stage and the commit. -/
abbrev Block := Blob.Azure.Client.Block

/-- One AES-256 customer-provided encryption key. Its decoded octets are private and `Repr`
names only the value. -/
abbrev CustomerProvidedKey := Blob.Azure.Client.CustomerProvidedKey

namespace CustomerProvidedKey

/-- Construct a key from its 32 decoded octets. -/
def ofBytes (bytes : ByteArray) : Except String CustomerProvidedKey :=
  Blob.Azure.Client.CustomerProvidedKey.ofBytes bytes

end CustomerProvidedKey

/-- The optional headers a `GET Blob` carries: range, conditionals, and a customer-provided key.
The key is accepted only when the request target is HTTPS. -/
abbrev GetBlobOptions := Blob.Azure.Client.GetBlobOptions

/-- The optional headers a `PUT Blob` carries, taken unchanged from the client: content type,
metadata, at most one shared compare-and-set precondition, and a customer-provided key. The
precondition is the single `Blob.Condition.Precondition` the write applies — Azure compares an
ETag, so a generation token is refused with `Failure.precondition` before a request is built.
`Blob.Azure.Client.putBlobWithVersion` is the conditional/version-token route that returns the
token; `Blob.Azure.Facade.putBlob` keeps the `Unit` result and returns none. The key is accepted
only when the request target is HTTPS. -/
abbrev PutBlobOptions := Blob.Azure.Client.PutBlobOptions

/-- The options of a `List Containers` request: an optional name prefix and continuation
marker. -/
abbrev ListContainersOptions := Blob.Azure.Client.ListContainersOptions

/-- One container a `List Containers` page reports. -/
abbrev ContainerSummary := Blob.Azure.Xml.ContainerSummary

/-- One page of `List Containers`. `nextMarker` is the server's continuation marker: send it
back as `marker` for the next page; its absence means the listing is complete. -/
abbrev ListContainersPage := Blob.Azure.Xml.ListContainersPage

/-- The options of a `List Blobs` request: an optional prefix, delimiter, and continuation
marker, plus whether the page includes blob versions. -/
abbrev ListBlobsOptions := Blob.Azure.Client.ListBlobsOptions

/-- One blob a `List Blobs` page reports, with its optional version identifier and currentness
flag. -/
abbrev BlobSummary := Blob.Azure.Xml.BlobSummary

/-- One page of `List Blobs`: the `<Blob>` rows, the `<BlobPrefix>` names the delimiter
produced, and the server's continuation marker. -/
abbrev ListBlobsPage := Blob.Azure.Xml.ListBlobsPage

/-- The fields of the supported `2012-02-12` blob service SAS. -/
abbrev ServiceSasOptions := Blob.Azure.Client.ServiceSasOptions

/-- What this Azure backend implements and what it refuses. A `false` flag names an operation
or authorization form that returns `Failure.unsupported` rather than attempting a guessed
request. -/
abbrev Capabilities := Blob.Azure.Client.Capabilities

/-- The `x-ms-version` this client sends. -/
abbrev apiVersion : String := Blob.Azure.Client.apiVersion

/-- The only service-SAS schema this client signs. -/
abbrev serviceSasVersion : String := Blob.Azure.Client.serviceSasVersion

/-- The capability set of this backend. -/
abbrev capabilities : Blob.Azure.Client.Capabilities := Blob.Azure.Client.capabilities

/-- A blob service-SAS URL. The query carries the signature, so the value is bearer material:
`Repr` names only the value, while `render` writes the complete link deliberately. -/
abbrev SasUrl := Blob.Azure.Client.SasUrl

namespace SasUrl

/-- The complete URL text, including `sig`. Give it only to the party that must use the link. -/
def render (sas : Blob.Azure.Client.SasUrl) : String :=
  Blob.Azure.Client.SasUrl.render sas

end SasUrl

/-! ## Blob operations -/

/-- `GET` a blob. On success the body is a live stream the caller owns. A supplied
customer-provided key contributes its three `x-ms-encryption-*` headers when the request target
is HTTPS; on any other scheme the read is refused with the typed
`Failure.build "customer-provided keys require HTTPS"` before a request is built. A completed
service-SAS non-success returns only status; transport or error-body read failures remain the
backend's fixed, redacted transport failure. -/
def getBlob {m : Type → Type} [Monad m] [Blob.Transport m]
    (client : Blob.Azure.Client.Client m) (blob : Blob.Azure.Client.BlobRef)
    (options : Blob.Azure.Client.GetBlobOptions := {}) :
    m (Except Blob.Azure.Client.Failure (Blob.Azure.Client.GetResult m)) :=
  Blob.Azure.Client.getBlob client blob options

/-- `HEAD` a blob. A Shared Key non-success keeps the provider's error document only when the
response carried one; otherwise it is the status alone. A completed service-SAS non-success is
status-only; an exchange failure remains a typed transport failure. -/
def headBlob {m : Type → Type} [Monad m] [Blob.Transport m]
    (client : Blob.Azure.Client.Client m) (blob : Blob.Azure.Client.BlobRef) :
    m (Except Blob.Azure.Client.Failure Blob.Azure.Client.Metadata) :=
  Blob.Azure.Client.headBlob client blob

/-- `PUT` a blob in one request, with the body carried whole and its exact byte count in
`Content-Length`. A supplied customer-provided key contributes its three `x-ms-encryption-*`
headers when the request target is HTTPS; on any other scheme the write is refused with the typed
`Failure.build "customer-provided keys require HTTPS"` before a request is built. This entry
forwards its options to `Blob.Azure.Client.putBlob` and keeps the `Unit` result: it returns no
metadata and no token, so the conditional/version-token route is
`Blob.Azure.Client.putBlobWithVersion`, whose `Metadata.version` is the response's quoted `ETag`
and lets a caller chain the next same-key `.matches` write without a `HEAD`. A lost race is
`Failure.conflict` for `409` or `412` and `Failure.notFound` for a `.matches` write answered
`404`, each preserving the status and decoding no provider document; nothing is retried here. -/
def putBlob {m : Type → Type} [Monad m] [Blob.Transport m]
    (client : Blob.Azure.Client.Client m) (blob : Blob.Azure.Client.BlobRef)
    (body : ByteArray) (options : Blob.Azure.Client.PutBlobOptions := {}) :
    m (Except Blob.Azure.Client.Failure Unit) :=
  Blob.Azure.Client.putBlob client blob body options

/-- `DELETE` a blob. A 2xx answer is the whole outcome; an absent blob is the provider's typed
error, not this module's guess. -/
def deleteBlob {m : Type → Type} [Monad m] [Blob.Transport m]
    (client : Blob.Azure.Client.Client m) (blob : Blob.Azure.Client.BlobRef) :
    m (Except Blob.Azure.Client.Failure Unit) :=
  Blob.Azure.Client.deleteBlob client blob

/-! ## Block upload -/

/-- Upload a blob as blocks: each block is staged with `Put Block`, then the same identifiers
are committed with `Put Block List` against the same blob. A failed stage stops before the
commit, and no partial block list is committed. -/
def uploadBlocks {m : Type → Type} [Monad m] [Blob.Transport m]
    (client : Blob.Azure.Client.Client m) (blob : Blob.Azure.Client.BlobRef)
    (blocks : Array Blob.Azure.Client.Block) :
    m (Except Blob.Azure.Client.Failure Unit) :=
  Blob.Azure.Client.uploadBlocks client blob blocks

/-! ## Container operations -/

/-- Create a container with `PUT /<container>?restype=container`. Container operations require
Shared Key, so a service-SAS client is refused before a request is built. -/
def createContainer {m : Type → Type} [Monad m] [Blob.Transport m]
    (client : Blob.Azure.Client.Client m) (container : String) :
    m (Except Blob.Azure.Client.Failure Unit) :=
  Blob.Azure.Client.createContainer client container

/-- Delete a container with `DELETE /<container>?restype=container`. -/
def deleteContainer {m : Type → Type} [Monad m] [Blob.Transport m]
    (client : Blob.Azure.Client.Client m) (container : String) :
    m (Except Blob.Azure.Client.Failure Unit) :=
  Blob.Azure.Client.deleteContainer client container

/-- One page of `List Containers`, `GET /?comp=list`. `namePrefix` and `marker` are sent as
query fields; the returned `nextMarker` is the value for the next page's `marker`. A service-SAS
client is refused with `Unsupported.containerServiceSas` before a request is built, because a
service SAS does not authorize container operations. -/
def listContainers {m : Type → Type} [Monad m] [Blob.Transport m]
    (client : Blob.Azure.Client.Client m)
    (options : Blob.Azure.Client.ListContainersOptions := {}) :
    m (Except Blob.Azure.Client.Failure Blob.Azure.Xml.ListContainersPage) :=
  Blob.Azure.Client.listContainers client options

/-- One page of `List Blobs`, `GET /<container>?restype=container&comp=list`. `prefix`,
`delimiter`, and `marker` are sent under those query fields, and `include=versions` is added when
the options request versions. The returned `nextMarker` is the value for the next page's
`marker`; this operation sends one page and never follows it. The page keeps the `<Blob>` rows
and the `<BlobPrefix>` names separate, because the service promises no order between them. A
service-SAS client is refused with `Unsupported.containerServiceSas` before a request is built,
because a service SAS does not authorize container operations. -/
def listBlobs {m : Type → Type} [Monad m] [Blob.Transport m]
    (client : Blob.Azure.Client.Client m) (container : String)
    (options : Blob.Azure.Client.ListBlobsOptions := {}) :
    m (Except Blob.Azure.Client.Failure Blob.Azure.Xml.ListBlobsPage) :=
  Blob.Azure.Client.listBlobs client container options

/-! ## Service-SAS URL construction -/

/-- Build a blob-scoped service-SAS URL in the supported `2012-02-12` form. The returned value
redacts itself in `Repr`; `SasUrl.render` is the only way to obtain the link text. -/
def blobServiceSasUrl (endpoint : Blob.Azure.Client.Endpoint)
    (blob : Blob.Azure.Client.BlobRef) (credentials : Blob.Azure.Client.Credentials)
    (options : Blob.Azure.Client.ServiceSasOptions) :
    Except Blob.Azure.Client.Failure Blob.Azure.Client.SasUrl :=
  Blob.Azure.Client.blobServiceSasUrl endpoint blob credentials options

end Blob.Azure.Facade
