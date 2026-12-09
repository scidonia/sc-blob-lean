# sc-blob-lean

A blob-storage client for Lean 4, built on `sc-http-lean` and independent of any particular
runtime.

- **S3-compatible core**: AWS S3, Google Cloud Storage (XML API), Cloudflare R2, Backblaze B2,
  and Hetzner Object Storage.
- **Azure Blob Storage**: a separate backend, because Azure is not S3-compatible. It covers
  Shared Key, service SAS, block blobs, and customer-provided keys.
- **Pure Lean crypto**: SHA-256, HMAC-SHA256, base64, and SigV4 signing/presigning implemented
  in this repository, with no native crypto dependency. The primitives are checked against
  published vectors; the kernel-checked theorems cover the signing and planning relations, not a
  refinement proof of the primitives.
- **Transport-agnostic**: operations are generic over `Blob.Transport`, with shipped adapters
  for `Std.Async` (`blob-transport-std`) and LeanIn (`blob-transport-leanin`). The core imports
  neither runtime. TLS in those adapters comes from `sc-http-lean`'s TLS session, implemented by
  `sc-tls-lean` as an OpenSSL binding; the blob core and the signing path do not link it.
- **Kernel-checked invariants**: client-side theorems about canonicalization, signing,
  presigning, and planning are checked by Lean's kernel, with an axiom audit limited to
  `propext`, `Classical.choice`, and `Quot.sound`.

## Status (v0.1.0)

| Provider | Protocol | Status |
| --- | --- | --- |
| AWS S3 | S3 | Descriptors and request surface; not live-verified in v0.1.0 |
| Google Cloud Storage | S3-compatible XML | Live-exercised for core operations; CSEK, multi-delete, and retention unverified |
| Cloudflare R2 | S3-compatible | Live-exercised for core operations |
| Backblaze B2 | S3-compatible | Descriptors and request surface; not live-verified in v0.1.0 |
| Hetzner Object Storage | S3-compatible | Descriptors and request surface; not live-verified in v0.1.0 |
| Azure Blob Storage | Native Azure REST | Live-exercised for blobs, containers, listing, SAS, and customer-provided keys |

### Verified

- Pure Lean SHA-256, HMAC-SHA256, and base64 implementations, checked against the published
  NIST/RFC vectors, and SigV4 signing/presigning against the published AWS vectors. The hash
  primitive itself has no kernel-checked refinement yet.
- The repository gate: `lake build`, the vector and request-render checks, both kernel axiom
  audits, and the scripted loopback contract suites.
- The manual loopback S3 smoke against RustFS: bucket create/list, object put/get/head/delete,
  prefix listing, multipart upload/complete/read, and presigned GET/PUT including an elapsed-link
  refusal (16/16 rows).
- Manual live exercises with real credentials: GCS XML and Cloudflare R2 for objects,
  listings, multipart, presigning, missing-key codes, tag and ACL refusal behavior, and
  region-scope behavior; Azure for blobs, containers, versioned listing, Shared Key, service SAS,
  delete-missing mapping, customer-provided keys (PUT/GET), and retention/immutability
  observations.

### Not verified

- AWS, Backblaze B2, and Hetzner have no live runs in v0.1.0. Capability values the provider
  documentation does not establish remain `unverified`.
- GCS customer-provided keys are `unverified`: the signature-valid PUT returns a generic 400
  `ExcessHeaderValues`, which establishes neither support nor refusal. Azure customer-provided
  keys are supported and verified.
- GCS multi-object delete is `unverified`; the provider refuses the documented request. R2 and B2
  are declared `supported`. R2's latest live attempt returned an authorization error on the
  supplied token, so that path is not re-verified here. AWS multi-object delete is `unverified`
  because the documented request needs a checksum header this client does not add.
- GCS bucket retention is an `unverified` provider-feature status: the policy is visible, but the
  S3 XML delete is not refused. Azure retention was observed working. Retention is a feature
  fact, not an operation this client issues.
- The adapters carry HTTP/1.1. `sc-http-lean` also provides one-shot HTTP/2 and TLS
  post-handshake authentication, which this library does not use yet.
- There is no CI workflow. The gate and the live harnesses are manual; the live harnesses need
  provider credentials.

## Features

- **Objects**: put (whole or replayable source body), get with a live body stream, head, delete;
  caller-supplied `Content-MD5` and `If-None-Match` on PUT.
- **Listings**: prefix, delimiter, continuation tokens, and version listing on S3 providers;
  Azure blob listing with version fields.
- **Multipart**: create, upload, complete, abort, and list parts; upload part copy; list
  multipart uploads. Operations that not every provider implements are descriptor-gated.
- **Presigned URLs**: presigned GET and PUT with an explicit instant and lifetime.
- **Tags, ACLs, and multi-object delete**: descriptor-gated, with typed refusals where a provider
  does not support the operation.
- **Azure**: containers and blobs, block upload, listing with versions, Shared Key and service
  SAS authentication, and customer-provided keys over HTTPS.
- **Typed failures**: transport, build, signing, decode, service, and unsupported-operation
  failures stay distinguishable; a capability check refuses before a request is sent.

## Build

Every command runs through the flake; no activated shell is needed.

```bash
nix develop path:$PWD -c lake build
nix develop path:$PWD -c bash -c 'lake build blob-spike-check && lake exe blob-spike-check'
nix develop path:$PWD -c tests/gate/run.sh
```

`lake build` compiles the library and its theorems. The check executable prints one `PASS`/`FAIL`
line per case and exits nonzero on a mismatch. The gate adds both axiom audits, the IAM and
SigV4 vectors, and the loopback contract suites.

The manual loopback exercise against a real S3-compatible server (RustFS, temporary data,
non-production credentials, no cloud endpoint) is separate:

```bash
nix develop path:$PWD -c tests/s3-smoke/run.sh
```

## Use

Depend on the library from a Lake package:

```lean
require blob from git "https://github.com/scidonia/sc-blob-lean.git" @ "v0.1.0"

-- One transport adapter, in the package that runs the client:
require «blob-transport-std» from git "https://github.com/scidonia/sc-blob-lean.git" @ "v0.1.0" / "packages/transport-std"
```

Use `packages/transport-leanin` instead of `packages/transport-std` for the LeanIn adapter. The
core package itself imports no adapter.

The compiled `examples/s3` and `examples/azure` packages show the wiring: a facade conformance
check, a loopback PUT/GET/LIST round trip, rendered presigned links, and the Azure facade route.
They build with the same flake:

```bash
nix develop path:$PWD -c bash -c 'cd examples/s3 && lake build'
nix develop path:$PWD -c examples/s3/run.sh
```

## Modules

```text
Blob/Crypto.lean        SHA-256, HMAC-SHA256, hex, base64
Blob/SigV4.lean         canonical request, header signing, presigning
Blob/Provider.lean      provider descriptors: endpoint, capability values, feature status
Blob/Transport.lean     buffered/streaming transport seam and signing client
Blob/S3.lean            endpoints, URLs, operation request builders
Blob/S3/                object, list, multipart, presign, XML decoding, errors
Blob/Client.lean        high-level S3 client facade
Blob/Azure/             native Azure Blob backend: client, facade, XML, CSEK, auth
Blob/Driver.lean        retry and redirect decisions
Blob/Proof/             kernel-checked invariants and axiom-audited theorems
packages/               Std.Async and LeanIn transport adapters
```

## Design constraints

- The core is pure: no `IO`, socket, clock, randomness, or TLS. A clock is an effect supplied by
  the caller through the signing client.
- Operations produce `Http.Request` values; signing and response decoding are pure
  transformations.
- The only runtime seam is `Blob.Transport`, with `buffered` and `streaming` capabilities. The
  adapters own every effect, including TLS, which the shipped adapters delegate to
  `sc-tls-lean`'s OpenSSL binding.
- An S3 object PUT and a multipart part upload accept either a whole `ByteArray` or a replayable
  body source with a declared length. A source is signed as `UNSIGNED-PAYLOAD` and its declared
  length supplies `Content-Length`; the signer refuses a source without an explicit payload hash
  or `UNSIGNED-PAYLOAD`.
- Common-format parsers are dependencies, not in-tree code. XML uses `lexpat`; JSON uses Lean's
  `Json` or a dedicated library.

## Dependencies

The package pins `sc-http-lean` at tag `v0.12.0`:

```lean
require http from git "https://github.com/scidonia/sc-http-lean.git" @ "v0.12.0"
```

`lake-manifest.json` records the peeled commit
`d58f3c419be5b82794a45f9854973884f56051c0`; the annotated tag object is
`b7dbbe322f46a56cff6462dab8514259f6152ecb`.

The transport adapters use that package's TLS session, which requires `sc-tls-lean`. That
project binds OpenSSL; the native link is confined to the adapter and test executables. The blob
core, `Blob.Crypto`, `Blob.SigV4`, and the Azure signer are pure Lean and link no native crypto.

XML parsing and the multipart completion writer use `scidonia/lexpat`, pinned at the
`dag/xml-writer` branch commit `5f9a8fb9b622670c67392866a3089c26f16edf3c` (the `v0.1.0` tag is
not yet published).

The library is standalone Lean at the blob layer: no Python dependency, no subprocess, and no
binding to a Python blob library.

## License

Apache License 2.0. See `LICENSE` and `NOTICE`; the copyright holder is Scidonia Limited.
