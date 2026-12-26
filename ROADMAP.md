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

```json
{
  "version": 2,
  "collector": "dag/v030-h2-coalesce",
  "base": "b11120f4ce7c23dff3613b3a6c5d1170b33409a9",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop path:$PWD -c tests/gate/run.sh",
  "items": [
    {
      "id": "G1",
      "title": "Upgrade the transport stack to sc-http-lean v0.30.0",
      "outcome": "The root package, both transport adapters, transfer packages, examples, and every test package build and pass their existing checks against sc-http-lean v0.30.0 (LeanIn v0.34.1, sc_tls v0.9.0), with every manifest and lockfile resolved to those revisions; the new pin and sc_tls revision are recorded in the pin contract and reader-facing pin statements.",
      "dependsOn": [],
      "ownedPaths": [
        "lakefile.lean",
        "lake-manifest.json",
        "flake.nix",
        "AGENTS.md",
        "README.md",
        "SPIKE.md",
        "packages/transport-leanin/",
        "packages/transport-std/",
        "packages/transfer-leanin/",
        "packages/transfer-std/",
        "examples/azure/lake-manifest.json",
        "examples/s3/lake-manifest.json",
        "tests/transport/",
        "tests/transport-leanin-pooled/",
        "tests/benchmark/",
        "tests/transfer-leanin-download/",
        "tests/transfer-leanin-upload/",
        "tests/transfer-std/",
        "tests/live-leanin/",
        "tests/live/lake-manifest.json",
        "tests/azure-auth/lake-manifest.json",
        "tests/azure/lake-manifest.json",
        "tests/driver/lake-manifest.json",
        "tests/provider/lake-manifest.json",
        "tests/s3-list/lake-manifest.json",
        "tests/s3-multipart/lake-manifest.json",
        "tests/s3-object/lake-manifest.json",
        "tests/s3-smoke/lake-manifest.json"
      ],
      "overlap": "advisory",
      "overlapNote": "Manifests, tests/benchmark/, packages/transport-leanin/, packages/transfer-leanin/, and README.md are shared with G2-G4, all of which depend on G1 and land after it.",
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/g1-pin-v030",
      "evidence": [
        "nix develop path:$PWD -c tests/transport/manifest-pins.sh",
        "lake-manifest.json and every package/test manifest resolve sc-http-lean v0.30.0 (03b56b41), LeanIn v0.34.1 (8fd028ee), sc_tls v0.9.0 (d6496a88)",
        "nix develop path:$PWD -c tests/gate/run.sh"
      ],
      "commit": "deps: upgrade sc-http-lean to v0.30.0"
    },
    {
      "id": "G2",
      "title": "Expose H2 DATA coalescing and add coalescing benchmark lanes",
      "outcome": "Pooled.Config carries an opt-in H2 DATA coalescing setting defaulting to disabled, threads it into TransportLeanin.Client's StreamOptions.coalesceChunkSize, preserves byte totals/non-retaining/retaining/credit/cancel semantics, and the benchmark harness runs explicit H2 coalescing lanes over the public download path with pinned contracts and observed rows.",
      "dependsOn": ["G1"],
      "ownedPaths": [
        "packages/transport-leanin/",
        "tests/transport-leanin-pooled/",
        "tests/benchmark/",
        "docs/benchmark.md",
        "README.md"
      ],
      "overlap": "advisory",
      "overlapNote": "packages/transport-leanin/, tests/benchmark/, docs/benchmark.md, and README.md are shared with G1 (which lands first) and tests/benchmark/docs/README with G4 (which depends on G2).",
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/g2-h2-coalesce",
      "evidence": [
        "packages/transport-leanin/check",
        "tests/transport-leanin-pooled/run.sh",
        "tests/benchmark/protocol-contract.sh",
        "H2 coalescing on/off loopback rows recorded in docs/benchmark.md",
        "nix develop path:$PWD -c tests/gate/run.sh"
      ],
      "commit": "transport: expose H2 DATA coalescing and benchmark it"
    },
    {
      "id": "G3",
      "title": "Batch download file writes and amortize per-piece file handoff",
      "outcome": "LeanIn download buffers received stream pieces per active range and writes them in bounded larger batches (rather than one write per DATA piece), reuses the file execution path without per-piece blocking handoff where possible, preserves exact range/byte accounting, cancellation, cleanup and failure semantics, and the transfer download/upload suites and check executable pass with measured write-count and throughput improvement on the loopback H2 path.",
      "dependsOn": ["G1"],
      "ownedPaths": [
        "packages/transfer-leanin/",
        "tests/transfer-leanin-download/",
        "tests/transfer-leanin-upload/",
        "docs/transfer-leanin-download.md",
        "docs/transfer-leanin-upload.md",
        "docs/transfer-leanin.md"
      ],
      "overlap": "advisory",
      "overlapNote": "packages/transfer-leanin/ is shared with G1 (which lands first); G3 and G2 edit disjoint package/test/doc paths and may land concurrently after G1.",
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/g3-write-batching",
      "evidence": [
        "packages/transfer-leanin/check",
        "tests/transfer-leanin-download/run.sh",
        "tests/transfer-leanin-upload/run.sh",
        "pinned batching/write-count contracts and measured loopback H2/H1 rows",
        "nix develop path:$PWD -c tests/gate/run.sh"
      ],
      "commit": "transfer: batch download writes and amortize file handoff"
    },
    {
      "id": "G4",
      "title": "Measure coalescing and write batching against H1 and document results",
      "outcome": "The benchmark harness compares H1 baseline against H2 non-retaining with and without coalescing and with batched download writes in paired rows, records throughput, peak RSS, piece/write counts and limitations in docs/benchmark.md, keeps the GCS gate lane and existing contracts green, and updates reader-facing claims accordingly.",
      "dependsOn": ["G2", "G3"],
      "ownedPaths": [
        "tests/benchmark/",
        "docs/benchmark.md",
        "README.md"
      ],
      "overlap": "advisory",
      "overlapNote": "tests/benchmark/, docs/benchmark.md, and README.md are shared with G1/G2, both of which land before G4.",
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/g4-h2-batching-bench",
      "evidence": [
        "tests/benchmark/contract.sh, gcs-contract.sh, protocol-contract.sh",
        "paired H1/H2 coalescing/batching rows recorded in docs/benchmark.md",
        "nix develop path:$PWD -c tests/gate/run.sh"
      ],
      "commit": "tests: benchmark H2 coalescing and batched writes"
    }
  ]
}
```
