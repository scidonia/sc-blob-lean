# Roadmap: a blob client in Lean

A Lean 4 client for S3-compatible object storage and Azure Blob Storage, layered over
`sc-http-lean`, with client-side formal verification and transport adapters for `Std.Async` and
LeanIn.

## Scope and providers

The explicit provider targets are:

- Amazon S3
- Google Cloud Storage (XML API)
- Azure Blob Storage (a separate backend, because it is not S3-compatible)

## Current surface

As of the sc-http-lean v0.33.0 milestone (`v0.8.0`):

- Bucket listing, object listing with prefix and continuation, object get/head/put/delete.
- Multipart uploads with a contiguous part plan.
- Presigned GET/PUT URLs with SigV4 query signing.
- One-key conditional writes with typed conflict and not-found outcomes.
- S3-compatible signing with SigV4; Azure Shared Key and service SAS; Google generation
  preconditions on the S3-compatible path.
- Transport adapters for `Std.Async` and LeanIn behind the same `Blob.Transport` interface.
- Pure range transfer planning and shared transfer option, result, and failure types in
  `Blob.Transfer` and `Blob.Transfer.Plan`.
- Standalone sequential file download and upload over `Std.Async` in
  `Blob.Transfer.Std` / `packages/transfer-std`.
- Multi-worker LeanIn streaming transport over `TransportLeanin.Client` with defaulted
  `Pooled.Config.protocol`, `retainBody := false`, opt-in `coalesceChunkSize`, and optional
  shared `OriginPool`, plus `BlobTransferLeanin` download and upload routes.
- Lossless upload plan and part failure representation in `Blob.Transfer`.
- Reproducible transfer benchmark harness (loopback S3 default, opt-in GCS lane) under
  `tests/benchmark/`, a live GCS benchmark with Std and LeanIn rows, and comparison controls
  documented in `docs/benchmark.md`.

## Dependency pins

- `sc-http-lean` `v0.33.0`, annotated tag object
  `f680641b1b3a249846be1c82561db15001bde656`, peeled commit
  `55ecb905da71ba356c24df17735f8a45f51f22c6`, with LeanIn `v0.34.1` (commit
  `8fd028ee28d00368e40c2fcfad1c31258f4ef099`) and `sc_tls` `v0.9.0` (annotated tag object
  `784ccd30a9c99d6d81b90dce89d148e4ee5d7503`, commit
  `d6496a88f9a08288b9fb418a40144095175deb86`).

## Work DAG: sc-http-lean v0.33.0 pin and live GCS benchmark with Std

This milestone upgrades the pin to `sc-http-lean` `v0.33.0` (annotated tag object
`f680641b1b3a249846be1c82561db15001bde656`, peeled commit
`55ecb905da71ba356c24df17735f8a45f51f22c6`), bringing #253 (TransportStd deferred HTTPS
BodySource upload hang fixed) with LeanIn `v0.34.1` and `sc_tls` `v0.9.0` unchanged. It then
reruns the live GCS benchmark with both Std and LeanIn modes included and records the observed
rows in `docs/benchmark.md`.

Kickoff parameters: collector `dag/v033-pin` from
`97ebbb2f5b8ce168a3804d681e7afeed14f3b9f3` (v0.7.0); merge method `merge`; default delivery
`branch`; CI policy `advisory`; default profile `Standard`, workflow `build-first`; repository
gate `nix develop path:$PWD -c tests/gate/run.sh`. No pull request to `main` is authorized up
front.

```json
{
  "version": 2,
  "collector": "dag/v033-pin",
  "base": "97ebbb2f5b8ce168a3804d681e7afeed14f3b9f3",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop path:$PWD -c tests/gate/run.sh",
  "items": [
    {
      "id": "K1",
      "title": "Pin sc-http-lean v0.33.0",
      "outcome": "Every manifest and lakefile pins sc-http-lean v0.33.0 (tag object f680641b, commit 55ecb905), LeanIn v0.34.1 and sc_tls v0.9.0 unchanged; the manifest-pin contract and the repository gate are green.",
      "dependsOn": [],
      "ownedPaths": [
        "lakefile.lean",
        "lake-manifest.json",
        "packages/",
        "tests/",
        "examples/"
      ],
      "overlap": "advisory",
      "overlapNote": "Pin manifests and tests; single item.",
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/k1-pin-v033",
      "evidence": [
        "tests/transport/manifest-pins.sh",
        "tests/transport/pin-contract.md and tests/transport/ManifestPins.lean",
        "nix develop path:$PWD -c tests/gate/run.sh"
      ],
      "commit": "build: pin sc-http-lean v0.33.0"
    },
    {
      "id": "K2",
      "title": "Record live GCS benchmark with Std included",
      "outcome": "Reader-facing docs are aligned to sc-http-lean v0.33.0, the stale unrun-GCS claim is removed, and docs/benchmark.md records the observed live GCS benchmark rows for both std and leanin modes with exact settings, revision, and limitations.",
      "dependsOn": ["K1"],
      "ownedPaths": [
        "docs/",
        "README.md",
        "AGENTS.md",
        "SPIKE.md"
      ],
      "overlap": "advisory",
      "overlapNote": "Documentation paths; single item, lands after K1.",
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/k2-gcs-std-docs",
      "evidence": [
        "live GCS benchmark run with BENCHMARK_MODES=std,leanin on a pre-created bucket",
        "docs/benchmark.md recorded rows with host, revision, settings, and limitations",
        "stale-claim grep against docs",
        "nix develop path:$PWD -c tests/gate/run.sh"
      ],
      "commit": "docs: record live GCS benchmark with Std"
    }
  ]
}
```
