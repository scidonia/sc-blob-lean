# Roadmap: a blob client in Lean

A Lean 4 client for S3-compatible object storage and Azure Blob Storage, layered over
`sc-http-lean`, with client-side formal verification and transport adapters for `Std.Async` and
LeanIn.

## Scope and providers

- Amazon S3
- Google Cloud Storage (XML API)
- Azure Blob Storage (a separate backend)

## Current surface

As of the sc-http-lean v0.34.2 / LeanIn v0.35.0 milestone (`v0.9.0`, including the async
client-backed Blob transport):

- Bucket/object operations, multipart uploads, presigned URLs, one-key conditional writes.
- S3-compatible SigV4, Azure Shared Key/service SAS, Google generation preconditions.
- Transport adapters for `Std.Async` and LeanIn behind `Blob.Transport`.
- Pure transfer planning and shared transfer types in `Blob.Transfer` and `Blob.Transfer.Plan`.
- Standalone sequential Std transfer in `Blob.Transfer.Std`.
- Multi-worker LeanIn streaming `Pooled` transport over `TransportLeanin.Client` with protocol,
  retainBody, coalesceChunkSize, maxConnections, pendingLimit, and OriginPool config.
- Async client-backed `Blob.Transport.Leanin.Async` over `TransportLeanin.Client` on a
  caller-supplied Executor: lane-owned streams, no sc-blob-owned runtime/carrier loop/executor/
  background task/blocking bridge, and the same protocol/retain/coalesce/maxConnections/
  pendingLimit/OriginPool config.
- LeanIn parallel download and concurrent multipart upload, lossless upload failure types.
- Reproducible transfer benchmark harness (loopback default, opt-in GCS lane with recorded live
  Std/LeanIn rows).

## Work DAG: pin sc-http-lean v0.34.2 and LeanIn v0.35.0 for v0.9.0

A second pin step, N1, moves the stack to sc-http-lean v0.34.2 (tag object `38defa33`, commit
`705c54b8`) and LeanIn v0.35.0 (commit `919801f4`) with no public API or behavior change from
v0.34.1, matching leanin-fuse v0.6.2 for the v0.9.0 release.

Upstream sc-http-lean v0.34.1 pins and validates LeanIn v0.34.2 (#332 IoSource cross-carrier
wake) with sc_tls v0.9.0 unchanged and the v0.34.0 feature surface (#255 H2 receive-window
scaling, #256 incremental retaining maxBodyBytes, #257 async embedding helpers, #258 typed
stream protocol errors, #259 HTTPS H2 contracts). This milestone updates every materialized
manifest and Lake pin, including the new `tests/transport-leanin-async` manifest added with the
async Blob transport, and extends the manifest-pin contract to cover it.

Kickoff parameters: collector `dag/v09-pin` from
`c8cb24c` (dag/async-client tip after L1/L2); merge method `merge`; default delivery `branch`; CI
policy `advisory`; default profile `Standard`, workflow `build-first`; repository gate
`nix develop path:$PWD -c tests/gate/run.sh`. No pull request to `main` is authorized up front.

```json
{
  "version": 2,
  "collector": "dag/v09-pin",
  "base": "c8cb24c",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop path:$PWD -c tests/gate/run.sh",
  "items": [
    {
      "id": "M1",
      "title": "Pin sc-http-lean v0.34.1 and LeanIn v0.34.2",
      "outcome": "Every materialized manifest (24 manifests, including tests/transport-leanin-async/lake-manifest.json) and declaring lakefile pins sc-http-lean v0.34.1 (tag object 996d98ba, commit f461ebf7), LeanIn v0.34.2 (commit 10af664b), and sc_tls v0.9.0 (commit d6496a88); tests/transport/ManifestPins.lean and pin-contract cover all 24 manifests; manifest-pins contract and full repository gate are green.",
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
      "branch": "wi/m1-pin-v0341",
      "evidence": [
        "tests/transport/manifest-pins.sh",
        "tests/transport/pin-contract.md and tests/transport/ManifestPins.lean",
        "nix develop path:$PWD -c tests/gate/run.sh"
      ],
      "commit": "build: pin sc-http-lean v0.34.1 and LeanIn v0.34.2"
    },
    {
      "id": "N1",
      "title": "Pin sc-http-lean v0.34.2 and LeanIn v0.35.0",
      "outcome": "Every materialized manifest (24 manifests) and declaring lakefile pins sc-http-lean v0.34.2 (tag object 38defa33, commit 705c54b8), LeanIn v0.35.0 (commit 919801f4), and sc_tls v0.9.0 (commit d6496a88); tests/transport/ManifestPins.lean and pin-contract cover all 24 manifests; manifest-pins contract and full repository gate are green.",
      "dependsOn": ["M1"],
      "ownedPaths": [
        "lakefile.lean",
        "lake-manifest.json",
        "packages/",
        "tests/",
        "examples/"
      ],
      "overlap": "serialize",
      "order": 2,
      "overlapNote": "Pin manifests and tests shared with M1, which lands first; pin bumps cannot merge concurrently.",
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/n1-pin-v0342",
      "evidence": [
        "tests/transport/manifest-pins.sh",
        "tests/transport/pin-contract.md and tests/transport/ManifestPins.lean",
        "nix develop path:$PWD -c tests/gate/run.sh"
      ],
      "commit": "build: pin sc-http-lean v0.34.2 and LeanIn v0.35.0"
    }
  ]
}
```
