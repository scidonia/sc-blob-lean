# Azure Blob client facade

`Blob.Azure.Facade` is the Azure-native high-level surface over the landed
`Blob.Azure.Client`. A downstream application imports it directly:

```lean
import Blob.Azure.Facade
```

The facade forwards each operation to the landed Azure client, so the arguments, result types,
and typed `Failure` and `Unsupported` outcomes are that operation's own. It adds no retry,
redirect, timeout, provider branch, clock, or error conversion, and it renames nothing into S3
compatibility. The root `Blob` barrel does not re-export the module, so an Azure consumer names
`Blob.Azure.Facade` explicitly.

## Runtime-neutral boundary

The module imports only `Blob.Azure.Client` and `Blob.Azure.Xml`. It names no runtime adapter,
and the core library stays pure. Every operation is polymorphic in the effect `m` with
`[Monad m] [Blob.Transport m]`; the caller supplies both the transport instance and a
`Facade.Client m` value with three fields:

- `endpoint`: where the account's Blob service lives, as `scheme`, `host`, and an optional
  `port`.
- `auth`: `.sharedKey credentials` or a blob-scoped `.serviceSas` URL.
- `clock`: the effect that produces the epoch second Shared Key signing uses.

Choosing the runtime adapter is the downstream package's job. The example under
`examples/azure/` uses the `Std.Async` adapter from the separate `blob-transport-std` package,
imported as `BlobTransportStd` (the namespace is `Blob.Transport.Std`). The root library never
imports that adapter.

```lean
example {m : Type → Type} [Monad m] [Blob.Transport m]
    (client : Blob.Azure.Facade.Client m) (blob : Blob.Azure.Facade.BlobRef)
    (body : ByteArray) : m (Except Blob.Azure.Facade.Failure Unit) :=
  Blob.Azure.Facade.putBlob client blob body
```

## Supported operations

All names below are entries of `Blob.Azure.Facade`.

| Entry | Azure request it drives |
| --- | --- |
| `getBlob` | `GET` a blob. On success the body is a live `Blob.Stream m` the caller owns; the result also carries the status and metadata. An error leaves a typed failure. |
| `headBlob` | `HEAD` a blob and return its metadata. |
| `putBlob` | `PUT` a block blob in one request, with the whole body and its exact byte count as `Content-Length`. |
| `deleteBlob` | `DELETE` a blob. |
| `uploadBlocks` | Stage each `Block` with `Put Block`, then commit the same identifiers with `Put Block List` against the same blob. A failed stage stops before the commit. |
| `createContainer` | `PUT` the container with `restype=container`. Requires Shared Key authorization. |
| `deleteContainer` | `DELETE` the container with `restype=container`. Requires Shared Key authorization. |
| `listContainers` | One page of `List Containers` (`GET /?comp=list`), with an optional name prefix and continuation marker. |
| `listBlobs` | One page of `List Blobs` (`GET /<container>?restype=container&comp=list`), with an optional name prefix, delimiter, and continuation marker; `include=versions` is added when the options request versions. Requires Shared Key authorization. |
| `blobServiceSasUrl` | Build a blob-scoped service-SAS URL in the one supported schema, `2012-02-12`. Pure: it reads no clock and sends nothing. |
| `SasUrl.render` | Produce the complete link text from a built `SasUrl` value. |

`listContainers` returns a `Blob.Azure.Xml.ListContainersPage`: the containers the page reports
plus the server's `nextMarker`, which is `none` when the listing is complete. Pass that value
back as the next request's `marker`. `listBlobs` returns a `Blob.Azure.Xml.ListBlobsPage`: the
`Blob.Azure.Xml.BlobSummary` rows, the common prefixes a delimiter produced, and the same
`nextMarker` convention. The facade also publishes the client's constants:
`apiVersion` (`2019-12-12`, the request-format version) and `serviceSasVersion`
(`2012-02-12`, the only service-SAS schema it signs).

### Listing containers and blobs

`listContainers` lists containers and `listBlobs` lists the blobs one container holds; neither is
a bucket listing. The Azure backend has no `ListBuckets` equivalent and no multipart upload, and
the facade exposes no entry for them. This is Azure's own vocabulary, not S3 compatibility:

- `listBlobs` takes a container name and `ListBlobsOptions`. `namePrefix` is sent as the `prefix`
  query field, `delimiter` as `delimiter`, and `marker` as `marker`. With a delimiter, names the
  service groups come back in `commonPrefixes` rather than as rows.
- Each page's `nextMarker` is opaque: pass it back unchanged as the next request's `marker`, and
  `none` means the listing is complete. The operation sends one page per call and never follows
  the marker itself.
- `includeVersions` sends `include=versions`, so the page reports the account's enabled blob
  versions and not only the current one. Each row keeps its name, an optional `VersionId`, and an
  optional `IsCurrentVersion` flag, which is absent when the service did not send it.
- The `Capabilities` value enables the container and blob operations and marks `listBuckets`
  false. Asking the backend for `ListBuckets` directly returns the typed
  `Unsupported.bucketListing` outcome before any request is built.
- Container operations, including both listings, require Shared Key. A client authorized with a
  blob-scoped service SAS is refused with `Unsupported.containerServiceSas` before a request is
  built, because a service SAS does not authorize container operations.
- Shared Key Lite, account SAS, user-delegation SAS, and Entra bearer tokens are not implemented
  and are refused with their own typed `Unsupported` reasons. No request is guessed for them.

## Errors

`Facade.Failure` is exactly the Azure backend's `Failure`, and `Facade.Unsupported` is its
`Unsupported`; neither is converted to an S3 error or to a success value. `Failure` preserves the
layer that refused:

- `transport` for a carrier that did not complete the exchange,
- `build` for a request the module refused to build,
- `sign` for a Shared Key signing refusal,
- `status` for a non-success response with no provider details,
- `service` for a Shared Key non-success whose error document decoded,
- `responseDecode` for a Shared Key non-success whose body did not decode as an Azure error,
- `xml` for a successful status whose body was not the expected document,
- `unsupported` for an operation or authorization form that is not implemented.

A completed service-SAS HTTP non-success response is represented as `status` alone; provider
`Code` and `Message` are withheld even when a successfully read body is an error document that
would parse. If the exchange or error-body read fails, the backend returns its fixed, redacted
`transport` failure instead. The facade does not re-expose provider text for completed responses.
A Shared Key non-success keeps the decoded document only when the response actually carried one,
which a `HEAD` answer often does not.

## Service-SAS URLs are bearer material

`blobServiceSasUrl` accepts the endpoint, a `BlobRef`, credentials, and `ServiceSasOptions`
(`signedPermissions`, an optional `signedStart`, `signedExpiry`, an optional `signedIdentifier`,
and `signedVersion`). The returned `SasUrl` carries the signature in its query, so it is bearer
material:

- `SasUrl` redacts itself in `Repr`; `SasUrl.render` is the only way to obtain the link text.
- The access key in `Credentials` and `Auth` also redacts itself in `Repr`.
- No `Failure` value, log line, or error string may carry a key, a signature, or a complete
  signed URL.
- Give a rendered link only to the party that must use it. Do not print it, log it, paste it into
  a document, or send it anywhere it is not required.

## The example

`examples/azure/` is a separate downstream Lake package. It requires the root `blob` package
and the `blob-transport-std` adapter package, and drives only the public facade:

- `Client.lean` PUTs fixed bytes to the `media` container's `hero.png`, GETs the same `BlobRef`,
  drains the returned stream, and requires the bytes to equal the PUT input byte for byte. It
  then lists containers with the `media` prefix and requires the page to report that container
  and the continuation marker returned by the response. Finally it builds the supported service
  SAS and checks its parsed fields without sending or printing the link.
- `peer.c` is a scripted loopback peer bound to `127.0.0.1` on an ephemeral port. It stores the
  PUT body and returns those same bytes to the GET of the same target; fixed fixtures supply the
  container page and a refused service-SAS response.
- The only network traffic is to that loopback peer. There is no cloud endpoint, no live Azure
  call, and no public network dependency. The credentials and clock in the example are synthetic
  and non-production: they exercise this local example and are not production credentials.

`FacadeConformance.lean` is a compile-only check that each facade entry is definitionally its
`Blob.Azure.Client` operation with the same result and error types. It sends no request.

## Build and run

Run both commands from the repository root:

```bash
nix develop path:$PWD -c bash -c 'cd examples/azure && lake build'
GIT_ALLOW_PROTOCOL=file nix develop path:$PWD -c examples/azure/run.sh
```

The first builds the package's default targets: the compile-only conformance module and the
example executable. The second builds the package, compiles the loopback peer, and runs the
round trip; it prints one `PASS` line per check and exits nonzero on a mismatch. `run.sh` exports
`GIT_ALLOW_PROTOCOL=file` itself so Lake resolves the local path dependencies without a remote
fetch.
