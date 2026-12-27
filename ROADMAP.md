# Roadmap: a blob client in Lean

A Lean 4 client for S3-compatible object storage and Azure Blob Storage, layered over
`sc-http-lean`, with client-side formal verification and transport adapters for `Std.Async` and
LeanIn.

## Scope and providers

- Amazon S3
- Google Cloud Storage (XML API)
- Azure Blob Storage (a separate backend)

## Current surface

As of the sc-http-lean v0.33.0 milestone (`v0.8.0`):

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
- Reproducible transfer benchmark harness (loopback default, opt-in GCS lane with recorded live Std/LeanIn rows).

## Dependency pins

- `sc-http-lean` `v0.33.0` (`f680641b` / `55ecb905`), LeanIn `v0.34.1` (`8fd028ee`), `sc_tls` `v0.9.0` (`d6496a88`).

## Work DAG: async client-backed Blob transport on a caller-owned runtime

The current pooled LeanIn adapter is blocking (`PooledM = ReaderT Pooled IO`), routes through a
blocking `runLaneIO` bridge, and refuses calls from lanes of its own executor; the native
`Blob.Transport.Leanin` effect runs over the low-level HTTP/1.1 exchange path. A program running on
one LeanIn Executor with N lanes/carriers needs a Blob transport that schedules directly on that
existing runtime with no sc-blob-owned runtime, carrier loop, executor, background task, or
blocking bridge. `TransportLeanin.Client.run`/`openStream` and stream handles are already async and
owner-lane aware; this DAG exposes them through an async `Blob.Transport` surface and proves the
shared-runtime usage.

Kickoff parameters: collector `dag/async-client` from
`97ebbb2f5b8ce168a3804d681e7afeed14f3b9f3` (v0.7.0); merge method `merge`; default delivery
`branch`; CI policy `advisory`; default profile `Standard`, workflow `build-first`; repository
gate `nix develop path:$PWD -c tests/gate/run.sh`. No pull request to `main` is authorized up
front.

```json
{
  "version": 2,
  "collector": "dag/async-client",
  "base": "97ebbb2f5b8ce168a3804d681e7afeed14f3b9f3",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop path:$PWD -c tests/gate/run.sh",
  "items": [
    {
      "id": "L1",
      "title": "Add async client-backed Blob transport on a caller Executor",
      "outcome": "A public async Blob.Transport surface wraps TransportLeanin.Client over a caller-supplied LeanIn Executor: create takes Client config (protocol, TLS/limits, recvChunkSize, connectTimeout, resolver, maxBodyBytes, retainBody, coalesceChunkSize, maxConnections, pendingLimit, drainDeadlineMs, OriginPool), starts no runtime/carrier loop/executor/background task, and exposes a Task.EAsync Blob effect whose buffered and streaming calls invoke Client.run/Client.openStream on the caller's current lane; stream handles are driven and closed on their opening lane, close is callable from an unpinned task, and lane-owned concurrency works for H1 maxConnections pools and H2 multiplexing without any blocking bridge.",
      "dependsOn": [],
      "ownedPaths": [
        "packages/transport-leanin/",
        "tests/transport-leanin-async/"
      ],
      "overlap": "advisory",
      "overlapNote": "Transport package and its async test suite; single item.",
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/l1-async-client",
      "evidence": [
        "packages/transport-leanin check",
        "tests/transport-leanin-async/run.sh contract suite",
        "contracts: same-executor tasks, concurrent H1 maxConnections, h2c/TLS-H2 concurrent lanes, retain=false large stream, coalesce, unpinned close, no-runtime-start",
        "nix develop path:$PWD -c tests/gate/run.sh"
      ],
      "commit": "leanin: add async client-backed Blob transport"
    },
    {
      "id": "L2",
      "title": "Document and prove the shared-Executor runtime shape",
      "outcome": "Reader-facing docs describe the async client-backed Blob surface, its lane-owned stream rules, H1 maxConnections vs H2 multiplexing behavior, no sc-blob-owned runtime/background-task guarantee, and usage with one shared Executor; a contract exercises Blob and REST-style requests together on one caller Executor with N lanes.",
      "dependsOn": ["L1"],
      "ownedPaths": [
        "docs/",
        "README.md",
        "packages/transport-leanin/README.md",
        "tests/transport-leanin-async/"
      ],
      "overlap": "advisory",
      "overlapNote": "Documentation and shared-runtime contract; dependsOn L1.",
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/l2-async-runtime-docs",
      "evidence": [
        "shared-Executor Blob + REST contract on one Executor with N lanes",
        "docs claims checked against code and contracts",
        "nix develop path:$PWD -c tests/gate/run.sh"
      ],
      "commit": "docs: document async client runtime surface"
    }
  ]
}
```
