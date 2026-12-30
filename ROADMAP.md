# Roadmap: a blob client in Lean

A Lean 4 client for S3-compatible object storage and Azure Blob Storage, layered over
`sc-http-lean`, with client-side formal verification and transport adapters for `Std.Async` and
LeanIn.

## Scope and providers

- Amazon S3
- Google Cloud Storage (XML API)
- Azure Blob Storage (a separate backend)

## Current surface

As of the sc-http-lean v0.36.0 / LeanIn v0.36.0 milestone (`v0.10.0`, including the async
client-backed Blob transport and the telemetry seams):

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
- HTTP telemetry passthrough on the pooled and async LeanIn transport configs: `telemetry :
  Http.Telemetry.Observer := {}` and `destinationRole : Option Http.Telemetry.DestinationRole`
  forwarded into `TransportLeanin.Client` config and per-call options, with ambient
  `Task.Local` parenting; Std and legacy direct routes stay untelemetried.
- Separate runtime-agnostic `Blob.Telemetry` observer seam, inert by default, with pooled LeanIn
  download and upload transfer observations (start/complete, range/part attempts, retries,
  payload bytes, failure class) parenting the HTTP attempts; async transport carries HTTP
  telemetry only.
- Reproducible transfer benchmark harness (loopback default, opt-in GCS lane with recorded live
  Std/LeanIn rows).

## Work DAG: sc-http-lean v0.36.0 pin, telemetry passthrough, and Blob telemetry seam

This milestone moves the stack to sc-http-lean v0.36.0 (tag object `2b4cad14`, commit
`fa1034d2`), LeanIn v0.36.0 (commit `02b5feb5`), and sc_tls v0.9.0 (commit `d6496a88`). It
adopts the upstream telemetry seam in two steps:

- **P1** pins all 24 manifests and the manifest-pin contract to the v0.36.0 stack.
- **A1** adds the telemetry passthrough to `BlobTransportLeanin.Pooled.Config` and
  `Async.Config`: `telemetry : Http.Telemetry.Observer := {}` forwarded into
  `TransportLeanin.Client.Config`, and `destinationRole : Option Http.Telemetry.DestinationRole`
  forwarded into every `TransportLeanin.Client.CallOptions`. Ambient `Task.Local` parenting is
  the upstream capture path; `TransportStd` and legacy direct `openExchange`/`openStream` routes
  stay untelemetried.
- **B1** adds a separate `Blob.Telemetry` observer seam in the root package (runtime-agnostic,
  inert by default) and emits transfer-level observations from the existing pooled LeanIn
  download and upload paths (there are no async transfer routes at this base; async transport
  keeps the A1 HTTP telemetry): transfer start/complete, per-range/part attempts, retries,
  payload bytes, protocol, and failure class. Transfer observations parent the HTTP attempts
  through the additive `Pooled.withParent`/`Pooled.destinationRole` API (conductor scope grant
  extending B1 to `packages/transport-leanin/`).

Kickoff parameters: collector `dag/v010-telemetry` from
`f7644c6` (main, v0.9.0); merge method `merge`; default delivery `branch`; CI policy
`advisory`; default profile `Standard`, workflow `build-first`; repository gate
`nix develop path:$PWD -c tests/gate/run.sh`. No pull request to `main` is authorized up front.

```json
{
  "version": 2,
  "collector": "dag/v010-telemetry",
  "base": "f7644c6",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop path:$PWD -c tests/gate/run.sh",
  "items": [
    {
      "id": "P1",
      "title": "Pin sc-http-lean v0.36.0 and LeanIn v0.36.0",
      "outcome": "Every materialized manifest (24 manifests) and declaring lakefile pins sc-http-lean v0.36.0 (tag object 2b4cad14, commit fa1034d2), LeanIn v0.36.0 (commit 02b5feb5), and sc_tls v0.9.0 (commit d6496a88); tests/transport/ManifestPins.lean and pin-contract cover all 24 manifests; manifest-pins contract and full repository gate are green; package and release docs state the current pins.",
      "dependsOn": [],
      "ownedPaths": [
        "lakefile.lean",
        "lake-manifest.json",
        "packages/",
        "tests/",
        "examples/",
        "docs/",
        "README.md",
        "AGENTS.md",
        "SPIKE.md"
      ],
      "overlap": "serialize",
      "order": 1,
      "overlapNote": "P1 owns every manifest/lakefile under packages/ and tests/, which prefix-overlaps A1 and B1; landing order P1 then A1 then B1 is required by consumption edges anyway.",
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/p1-pin-v0360",
      "evidence": [
        "tests/transport/manifest-pins.sh",
        "tests/transport/pin-contract.md and tests/transport/ManifestPins.lean",
        "nix develop path:$PWD -c tests/gate/run.sh"
      ],
      "commit": "build: pin sc-http-lean v0.36.0 and LeanIn v0.36.0"
    },
    {
      "id": "A1",
      "title": "Transport telemetry passthrough and destination role",
      "outcome": "BlobTransportLeanin.Pooled.Config and BlobTransportLeanin.Async.Config carry telemetry : Http.Telemetry.Observer := {} (inert default, excluded from pool keys) and destinationRole : Option Http.Telemetry.DestinationRole := none, forwarding the observer into TransportLeanin.Client.Config and the role into every Client.run/openStream CallOptions. Loopback contracts prove inert defaults, client lifecycle callbacks, stable requestId and ambient Task.Local parent capture, and destinationRole on every record; the role never alters pool sharing.",
      "dependsOn": ["P1"],
      "ownedPaths": [
        "packages/transport-leanin/",
        "tests/transport-leanin-pooled/",
        "tests/transport-leanin-async/",
        "docs/transfer-leanin.md"
      ],
      "overlap": "serialize",
      "order": 2,
      "overlapNote": "Owns packages/transport-leanin and its suites, prefix-overlapping P1's manifest paths and B1's docs; serial landing P1 then A1 then B1.",
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/a1-telemetry-passthrough",
      "evidence": [
        "tests/transport-leanin-pooled/run.sh",
        "tests/transport-leanin-async/run.sh",
        "nix develop path:$PWD -c tests/gate/run.sh"
      ],
      "commit": "transport-leanin: pass telemetry observer and destination role to the client"
    },
    {
      "id": "B1",
      "title": "Blob telemetry seam and transfer observations",
      "outcome": "A separate runtime-agnostic Blob.Telemetry observer seam (inert by default, no socket or clock read on the inert path) defines bounded transfer observation types and callbacks for download and upload start, per-range/part attempts, retries, payload bytes, and terminal outcome. Blob.Transfer.Leanin download and upload (pooled and async) accept an observer with inert default and emit those observations on the real loopback paths, with transfer attempts parenting the transport HTTP attempts and the configured destinationRole; existing public signatures stay compatible and the full gate is green.",
      "dependsOn": ["A1"],
      "ownedPaths": [
        "Blob.lean",
        "Blob/Telemetry.lean",
        "Blob/Transfer.lean",
        "Blob/Transfer/",
        "packages/transfer-leanin/",
        "tests/transfer-leanin-download/",
        "tests/transfer-leanin-upload/",
        "docs/",
        "README.md"
      ],
      "overlap": "serialize",
      "order": 3,
      "overlapNote": "Owns packages/transfer-leanin and docs, prefix-overlapping P1 and A1; serial landing P1 then A1 then B1.",
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/b1-blob-telemetry",
      "evidence": [
        "tests/transfer-leanin-download/run.sh",
        "tests/transfer-leanin-upload/run.sh",
        "nix develop path:$PWD -c tests/gate/run.sh"
      ],
      "commit": "transfer: add Blob.Telemetry seam and transfer observations"
    }
  ]
}
```

