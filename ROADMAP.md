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

As of the completed sc-http-lean v0.30.0 H2 coalescing and batched-write milestone (`v0.6.0`):

- Bucket listing, object listing with prefix and continuation, object get/head/put/delete.
- Multipart uploads with a contiguous part plan.
- Presigned GET/PUT URLs with SigV4 query signing.
- One-key conditional writes: create-if-absent and version-token compare-and-set, with the new
  metadata token returned by the write; a lost race is a typed conflict or not-found outcome.
- S3-compatible signing with SigV4; Azure Shared Key and service SAS; Google generation
  preconditions on the S3-compatible path.
- Transport adapters for `Std.Async` and LeanIn behind the same `Blob.Transport` interface.
- Pure range transfer planning and shared transfer option, result, and failure types in
  `Blob.Transfer` and `Blob.Transfer.Plan`.
- Standalone sequential file download and upload over `Std.Async` in
  `Blob.Transfer.Std` / `packages/transfer-std`.
- Multi-worker LeanIn streaming transport over `TransportLeanin.Client` with defaulted
  `Pooled.Config.protocol` (HTTP/1.1 default; explicit HTTP/2 serves both retaining and
  non-retaining streaming; `.negotiate` selects cleartext h2c on `http` and TLS ALPN on
  `https`), defaulted `retainBody := false`, opt-in `coalesceChunkSize` for HTTP/2 DATA
  coalescing (default `none`, disabled), and optional shared `OriginPool`, plus the
  `BlobTransferLeanin` file-transfer foundation over `LeanIn.FS.File` in
  `packages/transport-leanin` and `packages/transfer-leanin`.
- LeanIn parallel range download to file (`BlobTransferLeanin.Download`) and concurrent
  multipart upload from file (`BlobTransferLeanin.Upload`), each with loopback contract suites.
- Lossless upload plan and part failure representation (`Blob.Transfer.UploadPlanError`,
  `Blob.Transfer.PartFailure`, `Failure.uploadPlan`, `Failure.part`) carried through
  `BlobTransferLeanin.uploadFile`.
- Reproducible transfer benchmark harness (loopback S3 default, opt-in GCS lane) under
  `tests/benchmark/` and comparison controls documented in `docs/benchmark.md`.

The client does not retry a lost conditional race; the caller owns retries. Multi-key atomic
batches and conditional delete are out of scope.

## Dependency pins

- `sc-http-lean` `v0.30.0`, annotated tag object
  `01b9ff80e9dc85755c6ed035df37d6139c906bf0`, peeled commit
  `03b56b41dd8a80ef58566ed564f51e43c2d3ef3d`, with LeanIn `v0.34.1` (commit
  `8fd028ee28d00368e40c2fcfad1c31258f4ef099`) and `sc_tls` `v0.9.0` (annotated tag object
  `784ccd30a9c99d6d81b90dce89d148e4ee5d7503`, commit
  `d6496a88f9a08288b9fb418a40144095175deb86`).
- `sc-crypto-ffi` `v0.1.0`, commit `1183ccc29997213aeccc631367b389e5e61ec031`; SHA-256 comes
  from OpenSSL through that package, while HMAC-SHA256, hex, and base64 are Lean.
- `lexpat` at commit `5f9a8fb9b622670c67392866a3089c26f16edf3c`; XML parsing and the multipart
  completion writer use that library.

The transport stack is at the `v0.30.0` pin, with multi-worker non-retaining `TransportLeanin.Client`
streaming, configurable response retention and protocol selection, opt-in HTTP/2 DATA coalescing,
batched LeanIn download writes, and paired H1/H2 coalescing and batching benchmark rows.

## Verification

The repository gate compiles the library, runs the check executable, audits the accepted axiom
set, exercises SigV4/IAM vectors, and runs the loopback suites. The local RustFS smoke is a
manual loopback exercise. Live provider rows are recorded only where the required credentials
and resources exist; unavailable providers are reported as gated rather than as passing
evidence.


## Work DAG: sc-http-lean v0.30.0 H2 DATA coalescing and batched file writes

This milestone upgrades the pin to `sc-http-lean` `v0.30.0` (annotated tag object
`01b9ff80`, peeled commit `03b56b41`; LeanIn `v0.34.1`, commit `8fd028ee`; `sc_tls` `v0.9.0`,
commit `d6496a88`), bringing #246 opt-in H2 DATA coalescing
(`StreamOptions.coalesceChunkSize : Option Nat := none`), #244 typed H2 retaining-budget refusal,
and the earlier #240/#241/#238 work. The follow-up work exposes the coalescing setting through the
pooled LeanIn transport, reduces the per-piece file-write handoff in the LeanIn download path, and
measures the coalescing and batching changes against the H1 baseline and the RustFS loopback smoke
where available.

Kickoff parameters: collector `dag/v030-h2-coalesce` from
`b11120f4ce7c23dff3613b3a6c5d1170b33409a9` (v0.5.0); merge method `merge`; default delivery
`branch`; CI policy `advisory`; default profile `Standard`, workflow `build-first`; repository
gate `nix develop path:$PWD -c tests/gate/run.sh`. No pull request to `main` is authorized up
front; the version bump and release follow accepted DAG work.


## Work DAG: GCS benchmark lane against a pre-created bucket

The live GCS lane currently calls `createBucket` without a GCS project id, which GCS rejects with `InvalidArgument` even when the bucket exists. This milestone makes the GCS lane use a pre-created bucket (skipping bucket creation) with contract coverage, and records live GCS benchmark rows in `docs/benchmark.md`.

Kickoff parameters: collector `dag/gcs-live-benchmark` from `4b5c863ab0dc8e831193395866ea64a3e74cff46` (v0.6.0); merge method `merge`; default delivery `branch`; CI policy `advisory`; default profile `Standard`, workflow `build-first`; repository gate `nix develop path:$PWD -c tests/gate/run.sh`.

## Work DAG: lossless upload failure and multipart plan error

This milestone adds lossless multipart/upload plan error and part-scoped upload failure representation to `Blob.Transfer` and uses it in `Blob.Transfer.Leanin.uploadFile`, removing the lossy `.options` string flattening and dropped part number identified during the earlier upload work. Download, range failure, and single-PUT behavior remain unchanged.

Kickoff parameters: collector `dag/upload-part-failure` from `4b5c863ab0dc8e831193395866ea64a3e74cff46` (v0.6.0); merge method `merge`; default delivery `branch`; CI policy `advisory`; default profile `Standard`, workflow `build-first`; repository gate `nix develop path:$PWD -c tests/gate/run.sh`. No pull request to `main` is authorized up front.

```json
{
  "version": 2,
  "collector": "main",
  "base": "4b5c863ab0dc8e831193395866ea64a3e74cff46",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop path:$PWD -c tests/gate/run.sh",
  "items": [
    {
      "id": "J1",
      "title": "Make the GCS benchmark lane use a pre-created bucket",
      "outcome": "The BENCHMARK_GCS=1 lane no longer calls createBucket (GCS XML createBucket without a project id returns InvalidArgument); instead it requires the configured bucket to pre-exist and fails loudly with a typed message when the bucket or object preparation fails. Existing loopback and GCS refusal contracts remain green, and the GCS lane docs explain the pre-created bucket requirement.",
      "dependsOn": [],
      "ownedPaths": [
        "tests/benchmark/",
        "docs/benchmark.md",
        "README.md"
      ],
      "overlap": "advisory",
      "overlapNote": "Shared benchmark and docs paths; single item.",
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/j1-gcs-precreated-bucket",
      "evidence": [
        "tests/benchmark/contract.sh",
        "tests/benchmark/gcs-contract.sh",
        "tests/benchmark/protocol-contract.sh",
        "pinned GCS pre-created bucket contract red/green",
        "nix develop path:$PWD -c tests/gate/run.sh"
      ],
      "commit": "tests: make GCS benchmark lane use a pre-created bucket"
    },
    {
      "id": "H1",
      "title": "Represent upload plan and part failures losslessly",
      "outcome": "Blob.Transfer exposes typed multipart/upload plan errors and a part-scoped upload failure carrying the failing part identity/range plus the underlying Failure, and LeanIn uploadFile maps S3 multipart plan errors and part failures into those types without lossy .options string flattening or dropped part numbers; existing download, range-failure, and single streaming PUT semantics and suites remain unchanged.",
      "dependsOn": [],
      "ownedPaths": [
        "Blob/Transfer.lean",
        "Blob/Transfer/Plan.lean",
        "packages/transfer-leanin/",
        "packages/transfer-std/",
        "tests/transfer-leanin-upload/",
        "tests/transfer-leanin-download/",
        "tests/transfer-plan/",
        "tests/transfer-std/",
        "docs/transfer-leanin-upload.md",
        "docs/transfer-leanin-download.md",
        "docs/transfer-leanin.md",
        "docs/transfer-plan.md",
        "docs/transfer-std.md",
        "README.md"
      ],
      "overlap": "advisory",
      "overlapNote": "Shared transfer/docs paths are owned by the single item; no sibling item is concurrent.",
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/h1-upload-part-failure",
      "evidence": [
        "tests/transfer-plan/run.sh",
        "packages/transfer-leanin/check/run.sh",
        "tests/transfer-leanin-upload/run.sh",
        "tests/transfer-leanin-download/run.sh",
        "tests/transfer-std/run.sh",
        "pinned upload-plan and part-failure contracts red/green",
        "nix develop path:$PWD -c tests/gate/run.sh"
      ],
      "commit": "transfer: represent upload plan and part failures losslessly"
    }
  ]
}
```
