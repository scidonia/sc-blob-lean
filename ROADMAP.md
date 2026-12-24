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
- Transport adapters for `Std.Async` and LeanIn behind the same `Blob.Transport` interface,
  pinned to `sc-http-lean` `v0.27.0`.
- Pure range transfer planning and shared transfer option, result, and failure types in
  `Blob.Transfer` and `Blob.Transfer.Plan`.
- Standalone sequential file download and upload over `Std.Async` in
  `Blob.Transfer.Std` / `packages/transfer-std`.
- Pooled LeanIn HTTP/1.1 streaming transport and the `BlobTransferLeanin` file-transfer
  foundation over `LeanIn.FS.File` in `packages/transport-leanin` and
  `packages/transfer-leanin`; multi-worker non-retaining HTTP/1.1 streaming tracks
  `sc-http-lean` issue #237.
- LeanIn parallel range download to file (`BlobTransferLeanin.Download`) and concurrent
  multipart upload from file (`BlobTransferLeanin.Upload`), each with loopback contract suites.

The client does not retry a lost conditional race; the caller owns retries. Multi-key atomic
batches and conditional delete are out of scope.

## Dependency pins

- `sc-http-lean` `v0.27.0`, commit `fba6003f499a8cd7fc6deeeb9bb158f2c369b27b`, with LeanIn
  `v0.34.0` (commit `49e73fd50da0d53ab2f9dbf07b659b24ef84397d`) and `sc_tls` `v0.8.0`
  (commit `766d720d0cc55416b634772b192f807265c2e6c2`).
- `sc-crypto-ffi` `v0.1.0`, commit `1183ccc29997213aeccc631367b389e5e61ec031`; SHA-256 comes
  from OpenSSL through that package, while HMAC-SHA256, hex, and base64 are Lean.
- `lexpat` at commit `5f9a8fb9b622670c67392866a3089c26f16edf3c`; XML parsing and the multipart
  completion writer use that library.

The H1 streaming and file-transfer milestone uses this pin; its remaining items and their
transfer surface are recorded in the Work DAG section below.

## Verification

The repository gate compiles the library, runs the check executable, audits the accepted axiom
set, exercises SigV4/IAM vectors, and runs the loopback suites. The local RustFS smoke is a
manual loopback exercise. Live provider rows are recorded only where the required credentials
and resources exist; unavailable providers are reported as gated rather than as passing
evidence.

## Work DAG: H1 streaming and file transfers

This milestone moves the client onto the current `sc-http-lean` client and adds streaming blob
transfers for both runtimes: a simple sequential `Std.Async` file download/upload mode, and a
pooled LeanIn HTTP/1.1 mode with parallel range download and concurrent multipart upload over
`LeanIn.FS.File`.

Kickoff parameters: collector `dag/h1-transfer` from
`c6a3e8bd48ac825eb097241d08fc1c5ee4e23a41`; merge method `merge`; default delivery `branch`;
CI policy `advisory`; default profile `Standard`, workflow `build-first`; repository gate
`nix develop path:$PWD -c tests/gate/run.sh`. The final pull request to `main` is not authorized
up front.

Upstream track: required `sc-http-lean` and LeanIn changes happen in their own repositories and
are coordinated with those owners rather than worked around in this package. `sc-http-lean` issue
#237 covers the additive non-retaining multi-worker H1 streaming mode on `TransportLeanin.Client`;
#236 covers TLS HTTP/2 multiplexing. This DAG uses the public `Http.Session.Pool.sendStream`
route over `TransportLeanin.Pool` for the non-retaining LeanIn HTTP/1.1 baseline (worker-0 pinned)
and records #237 as the dependency for a later multi-worker non-retaining adoption item. No
LeanIn primitive is currently missing: `LeanIn.FS.File` positional `readAt`/`writeAt`/
`writeAllAt` on a `BlockingPool` (v0.34.0) supplies the file side.

```json
{
  "version": 2,
  "collector": "dag/h1-transfer",
  "base": "c6a3e8bd48ac825eb097241d08fc1c5ee4e23a41",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop path:$PWD -c tests/gate/run.sh",
  "interfaces": [
    {
      "id": "XFER",
      "name": "core transfer range plan and shared transfer types",
      "owner": "D2",
      "surface": ["Blob/Transfer.lean", "Blob/Transfer/Plan.lean"]
    },
    {
      "id": "LEANIN-POOL",
      "name": "pooled LeanIn Blob.Transport streaming instance",
      "owner": "D4",
      "surface": [
        "packages/transport-leanin/BlobTransportLeanin.lean",
        "packages/transport-leanin/BlobTransportLeanin/Pooled.lean"
      ]
    },
    {
      "id": "LEANIN-XFER",
      "name": "LeanIn transfer package common types and helpers",
      "owner": "D4",
      "surface": ["packages/transfer-leanin/BlobTransferLeanin/Common.lean"]
    }
  ],
  "settlements": [],
  "items": [
    {
      "id": "D1",
      "title": "Upgrade the transport stack to sc-http-lean v0.27.0",
      "outcome": "The root package, both transport adapters, examples, and test packages build against sc-http-lean v0.27.0 (LeanIn v0.34.0, sc_tls v0.8.0), with every manifest and lockfile resolved to those revisions, and the repository gate and existing transport checks pass.",
      "dependsOn": [],
      "ownedPaths": [
        "lakefile.lean",
        "lake-manifest.json",
        "flake.nix",
        "AGENTS.md",
        "README.md",
        "SPIKE.md",
        "Blob/Transport.lean",
        "Blob/S3/Object.lean",
        "Blob/Azure/Client.lean",
        "packages/transport-leanin/",
        "packages/transport-std/",
        "examples/azure/lake-manifest.json",
        "examples/s3/lake-manifest.json",
        "tests/azure-auth/lake-manifest.json",
        "tests/azure/lake-manifest.json",
        "tests/driver/lake-manifest.json",
        "tests/live-leanin/",
        "tests/live/lake-manifest.json",
        "tests/provider/lake-manifest.json",
        "tests/s3-list/lake-manifest.json",
        "tests/s3-multipart/lake-manifest.json",
        "tests/s3-object/lake-manifest.json",
        "tests/s3-smoke/lake-manifest.json",
        "tests/transport/"
      ],
      "overlap": "advisory",
      "overlapNote": "README.md pins and surface text are shared with later items; edits target separate sections and the conductor merges textual glue and re-gates.",
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/d1-pin",
      "evidence": [
        "nix develop path:$PWD -c tests/gate/run.sh",
        "lake-manifest.json and adapter manifests resolve sc-http-lean v0.27.0, LeanIn v0.34.0, and sc_tls v0.8.0",
        "packages/transport-leanin and packages/transport-std loopback checks"
      ],
      "commit": "deps: upgrade sc-http-lean to v0.27.0"
    },
    {
      "id": "D2",
      "title": "Add pure range transfer planning and shared transfer types",
      "outcome": "A runtime-free Blob.Transfer module plans contiguous, non-overlapping byte ranges covering a declared length and defines the shared download and upload option, result, and failure types used by the Std and LeanIn transfer modes, with kernel-checked plan invariants.",
      "dependsOn": [],
      "ownedPaths": [
        "Blob/Transfer.lean",
        "Blob/Transfer/",
        "Blob/Proof/Transfer.lean",
        "tests/transfer-plan/",
        "docs/transfer-plan.md",
        "README.md"
      ],
      "overlap": "advisory",
      "overlapNote": "README.md gains a transfer-plan section shared with later items; the conductor merges textual glue and re-gates.",
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/d2-transfer-plan",
      "evidence": [
        "lake build with kernel-checked transfer-plan theorems and clean axiom audit",
        "tests/transfer-plan suite",
        "nix develop path:$PWD -c tests/gate/run.sh"
      ],
      "commit": "blob: add pure range transfer planning"
    },
    {
      "id": "D3",
      "title": "Add standalone Std file download and upload",
      "outcome": "A caller using the Std.Async adapter can download an object to a local file and upload a local file through a simple sequential transfer API, using streaming reads and writes, a temporary-file commit on download, and a file-backed streaming request body on upload, without importing LeanIn.",
      "dependsOn": ["D1", "D2"],
      "consumes": ["XFER"],
      "ownedPaths": [
        "packages/transfer-std/",
        "tests/transfer-std/",
        "docs/transfer-std.md",
        "README.md"
      ],
      "overlap": "advisory",
      "overlapNote": "README.md feature list is shared with later items; edits target separate sections and the conductor merges textual glue and re-gates.",
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/d3-transfer-std",
      "evidence": [
        "packages/transfer-std check against the loopback peer",
        "tests/transfer-std contract suite",
        "nix develop path:$PWD -c tests/gate/run.sh"
      ],
      "commit": "blob: add standalone Std file transfers"
    },
    {
      "id": "D4",
      "title": "Add pooled LeanIn H1 streaming transport and transfer package foundation",
      "outcome": "The LeanIn adapter exposes a pooled HTTP/1.1 Blob.Transport whose streaming exchange returns incremental non-retaining body pieces with close-on-abandon and keep-alive reuse over the public sc-http-lean v0.27.0 pool route, and the LeanIn transfer package provides the shared file-transfer types and helpers over LeanIn.FS.File; the transport documents worker-0 pinning and the sc-http-lean #237 dependency for multi-worker non-retaining streams.",
      "dependsOn": ["D1", "D2"],
      "consumes": ["XFER"],
      "ownedPaths": [
        "packages/transport-leanin/",
        "packages/transfer-leanin/lakefile.lean",
        "packages/transfer-leanin/lake-manifest.json",
        "packages/transfer-leanin/lean-toolchain",
        "packages/transfer-leanin/README.md",
        "packages/transfer-leanin/BlobTransferLeanin.lean",
        "packages/transfer-leanin/BlobTransferLeanin/Common.lean",
        "packages/transfer-leanin/check/",
        "tests/transport-leanin-pooled/",
        "docs/transfer-leanin.md",
        "README.md"
      ],
      "overlap": "advisory",
      "overlapNote": "README.md LeanIn transfer section is shared with later items; edits target separate sections and the conductor merges textual glue and re-gates.",
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/d4-leanin-pool",
      "evidence": [
        "loopback streaming contract for head/data/trailers/end, close-on-abandon, and carrier reuse",
        "packages/transfer-leanin check compiling with LeanIn.FS.File",
        "nix develop path:$PWD -c tests/gate/run.sh"
      ],
      "commit": "transport-leanin: add pooled H1 streaming transport"
    },
    {
      "id": "D5",
      "title": "Add LeanIn parallel range download to file",
      "outcome": "A caller using the LeanIn transfer API can download a blob to a local file through the pooled HTTP/1.1 transport, splitting the object into a declared range plan, writing each received piece at its offset through LeanIn.FS.File on a BlockingPool, committing through a temporary-file rename, bounding memory by the configured concurrency, and returning typed per-range failures and cancellation.",
      "dependsOn": ["D4"],
      "consumes": ["XFER", "LEANIN-POOL", "LEANIN-XFER"],
      "ownedPaths": [
        "packages/transfer-leanin/BlobTransferLeanin/Download.lean",
        "tests/transfer-leanin-download/",
        "docs/transfer-leanin-download.md",
        "README.md"
      ],
      "overlap": "advisory",
      "overlapNote": "README.md download section is shared with later items; edits target separate sections and the conductor merges textual glue and re-gates.",
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/d5-leanin-download",
      "evidence": [
        "loopback range-download contract with contiguous coverage and temporary-file rename",
        "tests/transfer-leanin-download suite",
        "nix develop path:$PWD -c tests/gate/run.sh"
      ],
      "commit": "blob: add LeanIn range file download"
    },
    {
      "id": "D6",
      "title": "Add LeanIn concurrent multipart upload from file",
      "outcome": "A caller using the LeanIn transfer API can upload a local file through the pooled HTTP/1.1 transport, choosing a single streaming PUT or a multipart upload from a declared plan, reading each part's bytes from LeanIn.FS.File at its offset through a streaming BodySource, uploading parts concurrently with bounded memory, retrying failed parts, and completing or aborting the upload with typed errors.",
      "dependsOn": ["D4"],
      "consumes": ["XFER", "LEANIN-POOL", "LEANIN-XFER"],
      "ownedPaths": [
        "packages/transfer-leanin/BlobTransferLeanin/Upload.lean",
        "tests/transfer-leanin-upload/",
        "docs/transfer-leanin-upload.md",
        "README.md"
      ],
      "overlap": "advisory",
      "overlapNote": "README.md upload section is shared with later items; edits target separate sections and the conductor merges textual glue and re-gates.",
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/d6-leanin-upload",
      "evidence": [
        "loopback multipart-upload contract with streaming part bodies and complete-or-abort behavior",
        "tests/transfer-leanin-upload suite",
        "nix develop path:$PWD -c tests/gate/run.sh"
      ],
      "commit": "blob: add LeanIn multipart file upload"
    },
    {
      "id": "D7",
      "title": "Add transfer benchmark harness and gate integration",
      "outcome": "A reproducible benchmark program and script measure download and upload throughput, CPU, memory, and latency for the Std and LeanIn transfer modes against a local loopback S3 service and an optionally gated GCS run, with documented comparison controls for rclone, s5cmd, the AWS CLI, and gcloud storage, and the repository gate runs the transfer suites.",
      "dependsOn": ["D3", "D5", "D6"],
      "ownedPaths": [
        "tests/benchmark/",
        "tests/gate/run.sh",
        "docs/benchmark.md",
        "README.md"
      ],
      "overlap": "advisory",
      "overlapNote": "README.md test and benchmark sections are shared with later items; edits target separate sections and the conductor merges textual glue and re-gates.",
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/d7-benchmark",
      "evidence": [
        "tests/benchmark/run.sh against loopback S3 producing throughput, CPU, and memory rows",
        "nix develop path:$PWD -c tests/gate/run.sh",
        "docs/benchmark.md comparison matrix and GCS gating instructions"
      ],
      "commit": "tests: add transfer benchmark harness"
    }
  ]
}
```
