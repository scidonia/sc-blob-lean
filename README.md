# sc-blob

A Lean 4 client for S3-compatible object storage, with client-side formal verification.

The target providers are AWS S3, Google Cloud Storage (XML API), Azure Blob, Cloudflare R2,
Backblaze B2, and Hetzner Object Storage. Five speak the S3 wire protocol; Azure does not, and
is a separate backend behind a shared interface.

**Status: spike.** The library currently contains the pure crypto primitives, the SigV4 signer,
S3 request builders, and the transport capability. `SPIKE.md` records what was measured, the
provider matrix, the verification plan, and the overlap with other Scidonia libraries.

## Layout

```text
Blob/Crypto.lean      SHA-256, HMAC-SHA256, hex, base64
Blob/SigV4.lean       canonicalization, header signing, presigning
Blob/S3.lean          endpoints, URLs, operation request builders
Blob/Transport.lean   buffered/streaming transport capability, signing client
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

## Dependency

During the spike the package requires `sc-http-lean` by path:

```lean
require http from "../sc-http-lean"
```

The first delivery milestone replaces that with a pinned `require … from git` entry.

The library is standalone Lean at the blob layer: no Python dependency, no subprocess, and no
binding to `urlblob`. That project is reference reading only for provider URL patterns and
range semantics.

## Design constraints

- The core is pure: no `IO`, socket, clock, randomness, or TLS. A clock is an effect supplied by
  the caller through `Client.clock`.
- Operations produce `Http.Request` values; signing and decoding are pure transformations.
- The only runtime seam is `Blob.Transport`, with `buffered` and `streaming` capabilities, so
  `Std.Async` and LeanIn adapters live outside the core.
- `Http.Request.body` is a single `ByteArray`, so a request body is bounded by memory. Multipart
  parts are the intended large-object path until `sc-http-lean` can stream a request body.
