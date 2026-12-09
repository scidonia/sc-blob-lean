# sc-blob-lean

A Lean 4 client for S3-compatible object storage, with client-side formal verification.

The target providers are AWS S3, Google Cloud Storage (XML API), Azure Blob, Cloudflare R2,
Backblaze B2, and Hetzner Object Storage. Five speak the S3 wire protocol; Azure does not, and
is a separate backend behind a shared interface.

**Status: client surface in progress.** The library contains the pure crypto primitives, the
SigV4 signer, S3 request builders, the transport capability, the object/list/multipart
operations, and the high-level `Blob.S3.Client` facade. The retry/redirect decisions (roadmap
B8) and the provider descriptors (roadmap B9) have landed as pure modules, but the facade does
not claim either; Azure (roadmap B13/B15) is a separate backend. `SPIKE.md` records what was measured, the
provider matrix, the verification plan, and the overlap with other Scidonia libraries.
`ROADMAP.md` is the dependency plan for the delivery items.

## Layout

```text
Blob/Crypto.lean      SHA-256, HMAC-SHA256, hex, base64
Blob/SigV4.lean       canonicalization, header signing, presigning
Blob/S3.lean          endpoints, URLs, operation request builders
Blob/S3/              object, list, multipart, presign, and response decoding
Blob/Transport.lean   buffered/streaming transport capability, signing client
Blob/Provider.lean    provider descriptors: endpoint, capability values, retention status
Blob/Driver.lean      retry/redirect decisions
Blob/Client.lean      high-level S3 client facade over the operation modules
examples/s3/          facade conformance check and loopback example
check/SpikeCheck.lean vectors and request-render checks
SPIKE.md              findings, design, provider matrix, verification plan
```

## Build and check

Every command runs through the flake; no activated shell is required.

```bash
nix develop path:$PWD -c lake build
nix develop path:$PWD -c bash -c 'lake build blob-spike-check && lake exe blob-spike-check'
```

`lake build` compiles the library and its theorems. The check executable is not a default
target; it prints one `PASS`/`FAIL` line per case and exits nonzero on a mismatch.

## S3 client facade and example

`Blob.S3.Client` is the high-level surface over the landed operations. Its object
(`getObject`, `headObject`, `putObject`, `deleteObject`), listing (`listObjectsV2`,
`startCursor`, `nextPage`), and multipart (`planMultipart`, `createMultipartUpload`,
`uploadPart`, `completeMultipartUpload`, `abortMultipartUpload`, `listParts`) entries are the
landed functions under one namespace, with the same signatures and typed errors. `presignGet`
and `presignPut` build a link from the client's endpoint and credential and an explicit epoch
second; they read no clock and send nothing.

The caller supplies the `Blob.Client` (endpoint including region, credential, clock effect) and
the `Blob.Transport` instance. The facade adds no retry, redirect policy, provider branch,
hidden clock, or error conversion. `Blob.lean` re-exports the module, and the root library still
imports no adapter.

The `examples/s3` package is a separate downstream Lake package. `FacadeConformance.lean`
imports only `Blob` and checks at compile time that each facade entry is definitionally its
landed operation with the same result and error types. `Client.lean` runs a PUT, GET, and LIST
round trip for one object through the facade, then renders explicit-instant presigned GET and
PUT links. Its only network is the scripted peer in `peer.c`, bound to `127.0.0.1` on an
ephemeral port; the peer stores the PUT bytes and serves them to GET and a matching listing. The
presigned links are rendered but never sent or printed.

Build the conformance check and the example, then run the loopback round trip:

```bash
nix develop path:$PWD -c bash -c 'cd examples/s3 && lake build'
nix develop path:$PWD -c examples/s3/run.sh
```

The retry/redirect decisions (roadmap B8) and provider descriptors (roadmap B9) have landed as
pure modules; they remain roadmap dependencies of the full B14 outcome and are not claimed by
this facade. The facade delegates only
to the landed B4–B7 operations; it carries no retry or provider behavior, and this slice does not
represent the full roadmap outcome as delivered.

## Manual local S3 smoke

The `tests/s3-smoke` package is a manual end-to-end exercise against RustFS 1.0.1 from the locked
nixpkgs input. It runs the service on loopback with temporary data and non-production test
credentials; S3 traffic goes only to that local server. It uses no cloud credentials and is not
part of the default `lake build` or CI.

Run it from the repository root:

```bash
nix develop path:$PWD -c tests/s3-smoke/run.sh
```

## Dependency

The package pins `sc-http-lean` at tag `v0.12.0`:

```lean
require http from git "https://github.com/scidonia/sc-http-lean.git" @ "v0.12.0"
```

`lake-manifest.json` records the peeled commit
`d58f3c419be5b82794a45f9854973884f56051c0`; the annotated tag object is
`b7dbbe322f46a56cff6462dab8514259f6152ecb`. The pin keeps the v0.5.1 `sc_tls` v0.3.0 TLS change
and upstream #53's early-response exchange, and adds one-shot HTTP/2 and TLS post-handshake
authentication; the blob client does not adopt the early response, HTTP/2, or post-handshake
authentication yet.

XML parsing and the multipart completion writer use `scidonia/lexpat`, pinned at the
`dag/xml-writer` branch commit `5f9a8fb9b622670c67392866a3089c26f16edf3c` (the `v0.1.0` tag is
not yet published). The package does not carry its own XML parser or writer. Move to the tag when
available.

The library is standalone Lean at the blob layer: no Python dependency, no subprocess, and no
binding to a Python blob library. Such an implementation is reference reading only for provider
URL patterns and range semantics. It also does not depend on the organization's cloud-client
package; both clients sit on `sc-http-lean`, and shared behavior belongs upstream there.

## Design constraints

- The core is pure: no `IO`, socket, clock, randomness, or TLS. A clock is an effect supplied by
  the caller through `Client.clock`.
- Operations produce `Http.Request` values; signing and decoding are pure transformations.
- The only runtime seam is `Blob.Transport`, with `buffered` and `streaming` capabilities, so
  `Std.Async` and LeanIn adapters live outside the core.
- `sc-http-lean` v0.12.0 carries request bodies either as a whole `ByteArray` or as a replayable
  `BodySource` with a declared length. The S3 object PUT (`PutBody`) and multipart part upload
  (`PartBody`) accept either form; other S3 operations remain whole-body only. A whole body is
  digested by the signer, while a source is left unopened and unhashed: its declared length
  supplies `Content-Length` and the request is signed as `UNSIGNED-PAYLOAD`. A source-taking
  operation must select that policy explicitly, because `signRequest` refuses a source without an
  explicit payload hash or `UNSIGNED-PAYLOAD` and must not silently sign the empty body.
- Common-format parsers are dependencies, not in-tree code. XML uses `lexpat`; JSON uses Lean's
  `Json` or a dedicated library. A minimal bounded serializer for one fixed protocol document is
  the only exception when no maintained writer exists.
