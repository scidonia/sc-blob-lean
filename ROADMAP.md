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

As of the completed sc-http-lean v0.28.0 client-adoption milestone (`v0.4.0`):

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
  `Pooled.Config.protocol` (HTTP/1.1 default), defaulted `retainBody := false` (retaining
  body streaming when `true`, permitting explicit HTTP/2 retaining streaming; explicit HTTP/2
  non-retaining streaming remains upstream `sc-http-lean` issue #240), and optional shared
  `OriginPool`, plus the `BlobTransferLeanin` file-transfer foundation over `LeanIn.FS.File` in
  `packages/transport-leanin` and `packages/transfer-leanin`.
- LeanIn parallel range download to file (`BlobTransferLeanin.Download`) and concurrent
  multipart upload from file (`BlobTransferLeanin.Upload`), each with loopback contract suites.
- Reproducible transfer benchmark harness (loopback S3 default, opt-in GCS lane) under
  `tests/benchmark/` and comparison controls documented in `docs/benchmark.md`.

The client does not retry a lost conditional race; the caller owns retries. Multi-key atomic
batches and conditional delete are out of scope.

## Dependency pins

- `sc-http-lean` `v0.28.0`, annotated tag object
  `d686161ad1564aa7f8488767d2a46011c7b78417`, peeled commit
  `bf55551a257b6e5f16b24fe1b19098efdf725bb9`, with LeanIn `v0.34.0` (commit
  `49e73fd50da0d53ab2f9dbf07b659b24ef84397d`) and `sc_tls` `v0.8.0` (commit
  `766d720d0cc55416b634772b192f807265c2e6c2`).
- `sc-crypto-ffi` `v0.1.0`, commit `1183ccc29997213aeccc631367b389e5e61ec031`; SHA-256 comes
  from OpenSSL through that package, while HMAC-SHA256, hex, and base64 are Lean.
- `lexpat` at commit `5f9a8fb9b622670c67392866a3089c26f16edf3c`; XML parsing and the multipart
  completion writer use that library.

The current work DAG moves the transport stack to this v0.28.0 pin, adopts the multi-worker
non-retaining `TransportLeanin.Client` streaming route that resolves `sc-http-lean` #237, and
adds configurable response retention and protocol benchmark lanes (`BENCHMARK_PROTOCOL` and
`BENCHMARK_RETAIN`).

## Verification

The repository gate compiles the library, runs the check executable, audits the accepted axiom
set, exercises SigV4/IAM vectors, and runs the loopback suites. The local RustFS smoke is a
manual loopback exercise. Live provider rows are recorded only where the required credentials
and resources exist; unavailable providers are reported as gated rather than as passing
evidence.

## Work DAG: sc-http-lean v0.29.0 H2 streaming and adaptive negotiation

This milestone upgrades the pin to `sc-http-lean` `v0.29.0` (annotated tag object
`8d976b36ebe74de3d1b070fb1168aefa09baea40`, peeled commit
`b3e08795ea06af0ec02ef3d3d0487270b57b829f`; LeanIn `v0.34.0` unchanged and `sc_tls` `v0.9.0`),
bringing #240 H2 non-retaining streaming, #241 adaptive HTTPS `.negotiate`, and #238 server TLS.
The follow-up benchmark work exercises the H2 `retainBody := false` multi-range and
backpressure/credit lane and adaptive `.negotiate` against the H1 baseline, records the
1024-frame retaining-response budget uncovered during the #240 scratch test, and keeps TLS
`negotiate` observations honest where no TLS/HTTPS peer or credentials are available.

Kickoff parameters: collector `dag/v029-h2` from
`253f60b263b577b33ca3b541f73bec3eed98014f` (v0.4.0); merge method `merge`; default delivery
`branch`; CI policy `advisory`; default profile `Standard`, workflow `build-first`; repository
gate `nix develop path:$PWD -c tests/gate/run.sh`. No pull request to `main` is authorized up
front; the version bump and release follow accepted DAG work.

```json
{
  "version": 2,
  "collector": "dag/v029-h2",
  "base": "253f60b263b577b33ca3b541f73bec3eed98014f",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop path:$PWD -c tests/gate/run.sh",
  "items": [
    {
      "id": "F1",
      "title": "Upgrade the transport stack to sc-http-lean v0.29.0",
      "outcome": "The root package, both transport adapters, transfer packages, examples, and every test package build and pass their existing checks against sc-http-lean v0.29.0 (LeanIn v0.34.0, sc_tls v0.9.0), with every manifest and lockfile resolved to those revisions; the new pin and sc_tls v0.9.0 are recorded in the pin contract and reader-facing pin statements.",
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
      "overlapNote": "tests/benchmark/ and README.md are shared with F2; F2 depends on F1 and edits after it lands.",
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/f1-pin-v029",
      "evidence": [
        "nix develop path:$PWD -c tests/transport/manifest-pins.sh",
        "lake-manifest.json and every package/test manifest resolve sc-http-lean v0.29.0 (b3e08795), LeanIn v0.34.0, sc_tls v0.9.0",
        "nix develop path:$PWD -c tests/gate/run.sh"
      ],
      "commit": "deps: upgrade sc-http-lean to v0.29.0"
    },
    {
      "id": "F2",
      "title": "Add H2 non-retaining and adaptive negotiation benchmark lanes",
      "outcome": "The transfer benchmark harness runs the H2 retain=false multi-range and backpressure/credit lane and adaptive `.negotiate` comparison against the H1 baseline where the loopback/TLS peer supports it, pins the observed H2 non-retaining behavior and retaining-budget limitation in contracts, records observed throughput/CPU/RSS and the 1024-frame retaining-response budget in docs/benchmark.md, and keeps the existing default/GCS lanes and gate green.",
      "dependsOn": ["F1"],
      "ownedPaths": [
        "tests/benchmark/",
        "docs/benchmark.md",
        "README.md"
      ],
      "overlap": "advisory",
      "overlapNote": "tests/benchmark/ and README.md are shared with F1, which lands first; F2 edits the benchmark and docs after F1.",
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/f2-h2-negotiate-lanes",
      "evidence": [
        "tests/benchmark/contract.sh, tests/benchmark/gcs-contract.sh, tests/benchmark/protocol-contract.sh",
        "H2 retain=false multi-range loopback rows and adaptive negotiate/limitation observations in docs/benchmark.md",
        "nix develop path:$PWD -c tests/gate/run.sh"
      ],
      "commit": "tests: benchmark H2 non-retaining and adaptive negotiation"
    }
  ]
}
```
