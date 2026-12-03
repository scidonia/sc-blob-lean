# sc-blob

A Lean 4 client for S3-compatible object storage, with client-side formal verification.

The target providers are AWS S3, Google Cloud Storage (XML API), Azure Blob, Cloudflare R2,
Backblaze B2, and Hetzner Object Storage. Five speak the S3 wire protocol; Azure does not, and
is a separate backend behind a shared interface.

**Status: spike.** The library currently contains the pure crypto primitives, the SigV4 signer,
S3 request builders, and the transport capability. `SPIKE.md` records what was measured, the
provider matrix, the verification plan, and the overlap with other Scidonia libraries.
`ROADMAP.md` is the dependency plan for the delivery items.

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

The package pins `sc-http-lean` at tag `v0.2.0`:

```lean
require http from git "https://github.com/scidonia/sc-http-lean.git" @ "v0.2.0"
```

`lake-manifest.json` records the peeled commit
`4dd0a6e1704892fc523855f64c47dae681872a6c`; the annotated tag object is
`b8f4693c7166e91d950b8309472c07f67f158575`.

XML parsing and the multipart completion writer use `scidonia/lexpat`, pinned at the
`dag/xml-writer` branch commit `5f9a8fb9b622670c67392866a3089c26f16edf3c` (the `v0.1.0` tag is
not yet published). The package does not carry its own XML parser or writer. Move to the tag when
available.

The library is standalone Lean at the blob layer: no Python dependency, no subprocess, and no
binding to `urlblob`. That project is reference reading only for provider URL patterns and
range semantics. It also does not depend on `scidonia-cloud-lean`; both clients sit on
`sc-http-lean`, and shared behavior belongs upstream there.

## Design constraints

- The core is pure: no `IO`, socket, clock, randomness, or TLS. A clock is an effect supplied by
  the caller through `Client.clock`.
- Operations produce `Http.Request` values; signing and decoding are pure transformations.
- The only runtime seam is `Blob.Transport`, with `buffered` and `streaming` capabilities, so
  `Std.Async` and LeanIn adapters live outside the core.
- `sc-http-lean` v0.2.0 carries request bodies either as a whole `ByteArray` or as a replayable
  `BodySource` with a declared length. The `Blob.S3` request builders still construct whole-body
  requests; source-backed builders land with the object and multipart work. A source-backed
  request must not silently sign the empty body: `signRequest` needs an explicit payload hash or
  `UNSIGNED-PAYLOAD` for that form.
- Common-format parsers are dependencies, not in-tree code. XML uses `lexpat`; JSON uses Lean's
  `Json` or a dedicated library. A minimal bounded serializer for one fixed protocol document is
  the only exception when no maintained writer exists.
