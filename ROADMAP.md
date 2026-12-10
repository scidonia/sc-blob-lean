# Roadmap: a blob client in Lean

A Lean 4 client for S3-compatible object storage and Azure Blob Storage, layered over
`sc-http-lean`, with client-side formal verification and transport adapters for `Std.Async` and
LeanIn.

## Scope and providers

The explicit provider targets are:

- Amazon S3
- Google Cloud Storage (XML API)
- Azure Blob Storage (a separate backend, because it is not S3-compatible)

Other S3-compatible services are exercised as unnamed test targets. They are not named
compatibility promises; a provider that is not verified remains unverified and an unsupported
precondition pair is refused rather than silently ignored.

## Current surface

- Bucket listing, object listing with prefix and continuation, object get/head/put/delete.
- Multipart uploads with a contiguous part plan.
- Presigned GET/PUT URLs with SigV4 query signing.
- One-key conditional writes: create-if-absent and version-token compare-and-set, with the new
  metadata token returned by the write; a lost race is a typed conflict or not-found outcome.
- S3-compatible signing with SigV4; Azure Shared Key and service SAS; Google generation
  preconditions on the S3-compatible path.
- Transport adapters for `Std.Async` and LeanIn behind the same `Blob.Transport` interface.

The client does not retry a lost conditional race; the caller owns retries. Multi-key atomic
batches and conditional delete are out of scope.

## Dependency pins

- `sc-http-lean` `v0.15.1`, commit
  `337aec8f443c59efdffd8f7e5a10880b7bb1b4aa`, with LeanIn `0.9.2`.
- `sc-crypto-ffi` `v0.1.0`, commit `1183ccc29997213aeccc631367b389e5e61ec031`; SHA-256 comes
  from OpenSSL through that package, while HMAC-SHA256, hex, and base64 are Lean.
- `lexpat` at commit `5f9a8fb9b622670c67392866a3089c26f16edf3c`; XML parsing and the multipart
  completion writer use that library.

The next upstream runtime migration (LeanIn 0.10 / `sc-http-lean` v0.16) is a separate change;
this release remains on the documented `v0.15.1` pin.

## Verification

The repository gate compiles the library, runs the check executable, audits the accepted axiom
set, exercises SigV4/IAM vectors, and runs the loopback suites. The local RustFS smoke is a
manual loopback exercise. Live provider rows are recorded only where the required credentials
and resources exist; unavailable providers are reported as gated rather than as passing
evidence.
