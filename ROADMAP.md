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

## Work DAG: sc-http-lean v0.28.0 client adoption and benchmark lanes

This milestone upgrades the pin to `sc-http-lean` `v0.28.0` and replaces the worker-0-pinned
`Http.Session.Pool` LeanIn transport with the multi-worker `TransportLeanin.Client` facade using
`.streaming` with defaulted `StreamOptions.retainBody := false`. The benchmark harness accepts
explicit protocol and retain settings (`BENCHMARK_PROTOCOL`, `BENCHMARK_RETAIN`): H1
non-retaining and retained rows are measured on loopback, explicit HTTP/2 retaining streaming is
recorded where the server carries it, and HTTP/2 non-retaining large-body streaming remains an
upstream follow-up (#240) recorded rather than assumed. The JSON item outcomes below are the
original plan of record; E3's additive `Pooled.Config.retainBody` supersedes the E2
"buffered-only" wording for explicit HTTP/2 retaining streaming. The v0.4.0 version bump records
the accepted DAG work.

Kickoff parameters: collector `dag/v028-client` from
`67c02ec433ad941032fe2f8c21cd1fd4dc5d98f8` (v0.3.0); merge method `merge`; default delivery
`branch`; CI policy `advisory`; default profile `Standard`, workflow `build-first`; repository
gate `nix develop path:$PWD -c tests/gate/run.sh`. The collector worktree is the current
checkout on `dag/v028-client`; no separate worktree move is made, and the final pull request to
`main` is not authorized up front.

Upstream track: required `sc-http-lean` and LeanIn changes remain in their own repositories and
are coordinated with their owners. `sc-http-lean` v0.28.0 carries #237 (non-retaining H1
`Client` streaming) and #236 (verified TLS H2 on pooled/multiplexed `TransportLeanin` routes).
Large-body non-retaining H2 streaming is a separate upstream follow-up; this DAG keeps the blob
large-body path on H1 and records the H2 limitation where the benchmark is documented.

```json
{
  "version": 2,
  "collector": "dag/v028-client",
  "base": "67c02ec433ad941032fe2f8c21cd1fd4dc5d98f8",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop path:$PWD -c tests/gate/run.sh",
  "interfaces": [
    {
      "id": "LEANIN-POOL",
      "name": "multi-worker LeanIn Blob.Transport streaming instance",
      "owner": "E2",
      "surface": [
        "packages/transport-leanin/BlobTransportLeanin.lean",
        "packages/transport-leanin/BlobTransportLeanin/Pooled.lean"
      ]
    }
  ],
  "settlements": [],
  "items": [
    {
      "id": "E1",
      "title": "Upgrade the transport stack to sc-http-lean v0.28.0",
      "outcome": "The root package, both transport adapters, transfer packages, examples, and every test package build and pass their existing checks against sc-http-lean v0.28.0 (LeanIn v0.34.0, sc_tls v0.8.0), with every manifest and lockfile resolved to those revisions; the new pin is recorded in the pin contract and reader-facing pin statements.",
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
      "overlapNote": "README.md, AGENTS.md, and package manifests are shared with E2/E3; they depend on E1 and edit separate sections after it lands.",
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/e1-pin-v028",
      "evidence": [
        "nix develop path:$PWD -c tests/transport/manifest-pins.sh",
        "lake-manifest.json and every package/test manifest resolve sc-http-lean v0.28.0 (bf55551a), LeanIn v0.34.0, sc_tls v0.8.0",
        "nix develop path:$PWD -c tests/gate/run.sh"
      ],
      "commit": "deps: upgrade sc-http-lean to v0.28.0"
    },
    {
      "id": "E2",
      "title": "Adopt multi-worker non-retaining LeanIn Client transport",
      "outcome": "The LeanIn Blob.Transport is backed by the multi-worker TransportLeanin.Client facade with optional shared OriginPool, HTTP/1.1 streaming opened with StreamOptions.retainBody := false, typed error mapping, lifecycle close/sweep, and configurable protocol preference (HTTP/1.1 default; explicit TLS H2 allowed only where the response is buffered); parallel range download and multipart upload run on worker lanes without worker-0 pinning, and loopback checks cover multi-worker reuse, non-retaining delivery, close-on-abandon, and the transfer suites.",
      "dependsOn": ["E1"],
      "consumes": ["LEANIN-POOL"],
      "ownedPaths": [
        "packages/transport-leanin/",
        "packages/transfer-leanin/",
        "tests/transport-leanin-pooled/",
        "tests/transfer-leanin-download/",
        "tests/transfer-leanin-upload/",
        "tests/benchmark/",
        "docs/transfer-leanin.md",
        "docs/transfer-leanin-download.md",
        "docs/transfer-leanin-upload.md",
        "README.md"
      ],
      "overlap": "advisory",
      "overlapNote": "README.md and docs/benchmark.md share benchmark and LeanIn sections with E3; E3 depends on E2 and edits after it lands.",
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/e2-client-streaming",
      "evidence": [
        "loopback multi-worker Client/OriginPool streaming contract with retainBody := false, head/data/trailers/end, close-on-abandon and reuse",
        "tests/transport-leanin-pooled, tests/transfer-leanin-download, tests/transfer-leanin-upload suites",
        "nix develop path:$PWD -c tests/gate/run.sh"
      ],
      "commit": "transport-leanin: use multi-worker non-retaining client"
    },
    {
      "id": "E3",
      "title": "Add protocol benchmark lanes and record H1/H2 results",
      "outcome": "The transfer benchmark harness accepts an explicit LeanIn protocol/retain setting, runs loopback rows for H1 non-retaining, H1 retained baseline, and the verified TLS H2 client route where its buffering restriction permits, records observed throughput/CPU/RSS results and limitations in docs/benchmark.md, and keeps the GCS lane opt-in and reproducible.",
      "dependsOn": ["E2"],
      "consumes": ["LEANIN-POOL"],
      "ownedPaths": [
        "tests/benchmark/",
        "docs/benchmark.md",
        "README.md"
      ],
      "overlap": "advisory",
      "overlapNote": "README.md benchmark paragraph is shared with E1/E2; E3 edits after they land and the conductor merges textual glue.",
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/e3-benchmark-protocol",
      "evidence": [
        "tests/benchmark/contract.sh and tests/benchmark/gcs-contract.sh",
        "loopback benchmark rows for H1 non-retaining vs retained and TLS H2 buffered limitation recorded in docs/benchmark.md",
        "nix develop path:$PWD -c tests/gate/run.sh"
      ],
      "commit": "tests: add protocol lanes to transfer benchmark"
    }
  ]
}
```
