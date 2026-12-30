# LeanIn file-transfer foundation

`packages/transfer-leanin` is the `blob-transfer-leanin` package: shared file-transfer types and
helpers over LeanIn's asynchronous filesystem surface (`LeanIn.FS.File` and
`LeanIn.FS.Namespace`), plus the file-backed download and upload routes. The Common helpers reuse
the root package's `Blob.Transfer` failure and options model and add no transport, pool, clock,
thread, or orchestration of their own; the `Download` submodule adds parallel ranged download over
the pooled LeanIn transport (whose default `Pooled.Config.protocol` preference is `.http1`,
`Pooled.Config.retainBody` defaults to `false`, `Pooled.Config.coalesceChunkSize` defaults to
`none`, disabled, and `Pooled.Config.telemetry`/`Pooled.Config.destinationRole` default to the
inert `{}`/`none`), and the `Upload` submodule adds the file-backed upload route over the same
transport. The `Async.Config` surface carries the same `telemetry` and `destinationRole` defaults,
and the pooled and async LeanIn transport routes accept a telemetry observer and optional
destination role as described in "Transport telemetry and destination role" below. Uploads are
buffered, so `retainBody` and `coalesceChunkSize` affect download range streaming only.

## Import and namespace

```lean
import BlobTransferLeanin
open Blob.Transfer.Leanin
```

The module import root is `BlobTransferLeanin`, not `Blob.Transfer.Leanin`: the root `Blob`
package's `submodules Blob` glob claims every `Blob.*` name in a dependent Lake workspace. The
namespace stays `Blob.Transfer.Leanin`. The root module exports `BlobTransferLeanin.Common`.

Download is implemented in `BlobTransferLeanin.Download` and Upload in `BlobTransferLeanin.Upload`;
consumers import the submodules directly because this root does not re-export them. See
`docs/transfer-leanin-download.md` for the Download API, preconditions, and checks, and
`docs/transfer-leanin-upload.md` for the Upload API, semantics, failure mapping, limitations, and
checks.

## Runtime handles and effect

`FileEnv` carries the caller-owned runtime handles the helpers submit work through:

- `pool : LeanIn.Runtime.BlockingPool` — the caller creates, uses, and shuts down the blocking
  pool.
- `hooks : LeanIn.Runtime.Hooks` — the liveness hooks for that pool.

`FileM` is `LeanIn.Task.EAsync LeanIn.FS.FsError`: the caller owns and drives the executor, and
every Common helper keeps `LeanIn.Task.EAsync` semantics. No Common helper creates a pool,
thread, clock, or hidden buffer. `LeanIn.FS.File` stays the opaque handle; these helpers add no
constructor or eliminator over it.

## Transfer observation seam

`Blob.Telemetry` (module `Blob/Telemetry.lean`, imported from the root `Blob` barrel) is the
runtime-free transfer observation seam, modeled on `Http.Telemetry` but separate from it. It imports
only `Http.Telemetry`, depends on no LeanIn, `Std.Async`, transport adapter, or Otel module, and
reads no clock, socket, or randomness. It reuses `Http.Telemetry.TraceContext`,
`DestinationRole`, `PayloadBytes`, and `PayloadDirection` and defines the bounded transfer
vocabulary:

- `Direction`: `.download` or `.upload`.
- `FailureKind`: `.options`, `.plan`, `.uploadPlan`, `.io`, `.transport`, `.service` (nullary),
  `.object`, `.cancelled`, or `.other`. A provider service failure carries no free-form code or
  message; `.service` carries no payload.
- `Outcome`: `.success` or `.failure (kind : FailureKind)`.
- `AttemptKind`: `.whole`, `.range (index : Nat)`, or `.part (partNumber : Nat)` (one-based part
  number).
- `TransferStart`: `direction`, optional `totalBytes`, `rangeCount`, `partCount`, `trace`, and
  `destinationRole`.
- `AttemptObservation`: `kind`, one-based `attempt`, planned `offset` and `length`, `outcome`,
  `bytes : PayloadBytes`, `trace`, and `destinationRole`.
- `RetryObservation`: `kind`, failed `attempt`, `nextAttempt`, the failed attempt's `outcome` and
  `trace`, and `destinationRole`.
- `PayloadObservation`: `kind`, `attempt`, `direction : PayloadDirection`, positive `bytes`,
  `trace`, and `destinationRole`.
- `TransferComplete`: `direction`, `outcome`, `bytes : PayloadBytes`, `rangeCount`, `partCount`,
  `retries`, `trace`, and `destinationRole`.

Every record holds only numbers, bounded enum constructors, counts, a trace context, and a
logical destination role. No record contains a URL, signed URL, host, path, object key, header,
credential, token, or free-form provider text.

`Observer` carries five optional callbacks, each defaulting to `none`: `onTransferStart`,
`onAttempt`, `onRetry`, `onPayload`, and `onTransferComplete`. `Observer.inert` is `{}` and
`Observer.isInert` reports whether every callback is absent. Construct a configured observer with
`{ Blob.Telemetry.Observer.inert with onAttempt := some ... }`. When the observer is inert, the
transfer path performs no trace allocation, no callback, no counter allocation, and no pooled
parent copy, and leaves requests, results, file writes, and failures unchanged.

`Blob.Transfer.Leanin.download` and `Blob.Transfer.Leanin.uploadFile` take a trailing defaulted
`(observer : Blob.Telemetry.Observer := {})`; existing call sites are source-compatible. An
observed transfer allocates one process-wide monotone trace id and root span when the observer is
non-inert (no clock, socket, or randomness; formatted as nonzero lowercase hexadecimal), allocates
one attempt span per attempted range, part, or whole-transfer exchange under the same trace id,
and parents each HTTP attempt's `TransportLeanin.Client.CallOptions.parent` to its transfer
attempt span through `Pooled.withParent`. The transfer root span parents transport operations
that are not attempts (download length-discovery `HEAD`; upload multipart create, complete, and
abort). `Pooled.destinationRole` supplies the same configured role recorded on transfer
observations, so the role appears on both transfer and HTTP telemetry records. See
`docs/transfer-leanin-download.md` and `docs/transfer-leanin-upload.md` for the exact observation
ordering and per-direction records.

Only the pooled `Blob.Transfer.Leanin` download and upload routes carry `Blob.Telemetry`
observations. The async LeanIn transport route (`Blob.Transport.Leanin.Async`) keeps its
`Http.Telemetry` configuration and ambient `Task.Local` capture; there is no async download or
upload route. `Blob.Transfer.Std`, `BlobTransportStd`, and the legacy direct `LeaninM` routes
remain untelemetried.

## Transport telemetry and destination role

`Blob.Transport.Leanin.Pooled.Config` and `Blob.Transport.Leanin.Async.Config` each add two
configuration fields:

| Field | Type | Default | Meaning |
| --- | --- | --- | --- |
| `telemetry` | `Http.Telemetry.Observer` | `{}` | Observer forwarded unchanged into `TransportLeanin.Client.Config.telemetry`. The default `{}` is inert: no observer callback has an effect, no telemetry headers are prepared or injected, and concurrent requests carry no telemetry headers or telemetry effects, leaving request bytes, responses, and connection identity unchanged. |
| `destinationRole` | `Option Http.Telemetry.DestinationRole` | `none` | Optional bounded logical destination role configured once on the transport. The default `none` carries no role. The configured value is forwarded as the trailing `CallOptions.destinationRole` on every `Client.run` and `Client.openStream` call the route makes. |

`Pooled.create` and `Async.create` copy `telemetry` into the `TransportLeanin.Client.Config`
literal they build; the rest of the client configuration is unchanged. The `destinationRole` is
config-level only: no per-call public parameter is added, and every pooled or async buffered and
streaming call passes the configured value in `CallOptions`. The pooled route also forwards an
explicit trace parent in `CallOptions.parent`: `Pooled.withParent` returns an immutable copy of a
`Pooled` value carrying the supplied `Option Http.Telemetry.TraceContext` (sharing the upstream
client, controls, executor, counters, and configuration; the original value keeps its own parent),
`none` clears it, and the default is `none`. Every pooled `Client.run` and `Client.openStream`
call passes `{ parent := impl.parent, destinationRole := config.destinationRole }` and leaves
`requestId?` unset, while the async route passes `{ destinationRole := config.destinationRole }`
and leaves `parent` unset. `Pooled.destinationRole` reads the configured role back. The role is
carried on telemetry records only — the client start, hop, attempt, and completion records
(`onClientStart`, `prepareHop`, `prepareAttempt`, `onAttempt`, and `onClientComplete`) — and does
not alter pool keys or connection sharing: two pooled or async clients with differing telemetry
observers or destination roles still share one `OriginPool` connection. Telemetry is likewise
excluded from pool keys and endpoint configuration.

Ambient typed `Task.Local` parent contexts installed around a call are captured upstream by the
pinned client's parent resolution on the async route, which runs each call on the caller's lane,
so an `Async.withLocal` context surrounding the call is reported as the record's `parent` (explicit
upstream parent, if any, still takes precedence over ambient, which takes precedence over `none`;
the async Blob layer passes no explicit parent). The pooled route's blocking bridge does not
propagate the caller's `Task.Local` context, so a pooled call's parent is `none` unless set
explicitly with `Pooled.withParent`; with the default `parent := none`, pooled HTTP behavior is
unchanged.

Streaming telemetry completion is finalized truthfully. A stream that drains to terminal end is
finalized once through `StreamHandle.await` on its owner lane before `next` returns `none`, so the
observer receives `onAttempt` and the terminal `.response status` `onClientComplete` record; a
repeated `next` after finalization returns `none` without re-awaiting. Closing a stream before it
drains cancels the handle and emits `.failure .cancelled`.

`BlobTransportStd` and the legacy direct `LeaninM` routes (`TransportLeanin.openExchange` and
`TransportLeanin.openStream`) remain untelemetried and unchanged; the new fields and forwarding
exist only on the pooled and async client-backed routes.

## Helpers

All names are entries of `Blob.Transfer.Leanin`.

| Name | Shape | Behaviour |
| --- | --- | --- |
| `FileEnv` | `structure` | Caller-owned `pool : LeanIn.Runtime.BlockingPool` and `hooks : LeanIn.Runtime.Hooks`. |
| `FileM` | `abbrev` | `LeanIn.Task.EAsync LeanIn.FS.FsError`. |
| `failureOfFs` | `LeanIn.FS.FsError → Blob.Transfer.Failure` | `.cancelled` stays `.cancelled`; `.closed`, `.os`, and `.runtime` become `.io` with a bounded detail naming only the class and message. No path or credential is interpolated. |
| `openDownloadTemp` | `FileEnv → String → FileM LeanIn.FS.File` | Opens a temporary download destination read+write, creating the file or truncating an existing one. Writes go through explicit offsets; the caller closes the handle. |
| `openUploadSource` | `FileEnv → String → FileM LeanIn.FS.File` | Opens an existing file read-only for upload. LeanIn's own open refuses directories and other non-regular files with a typed `FsError`. |
| `writeAllAt` | `LeanIn.FS.File → UInt64 → ByteArray → FileM Unit` | Writes all bytes at an offset through `LeanIn.FS.File.writeAllAt`; a later chunk failure (`WriteAllResult.failure?`) and a short write (`written != bytes.size`) are reported as typed `FsError`s rather than accepted. Accepted bytes are not rolled back. |
| `readExactAt` | `LeanIn.FS.File → UInt64 → Nat → FileM ByteArray` | Loops `LeanIn.FS.File.readAt` across short reads with a `1 MiB` (`1048576`) per-call `maxBytes` bound, returns exactly `length` bytes, and refuses EOF before `length` with a typed `FsError` (`.ioFailure`). `length = 0` returns an empty array without issuing a read. A sum `offset + length` past `2^63 - 1` is refused as `.invalidArgument` before any read. |
| `commitRename` | `FileEnv → String → String → FileM Unit` | Renames a temporary path into place through `LeanIn.FS.rename` (from `LeanIn.FS.Namespace`). It carries same-filesystem rename semantics, including replacement; a cross-device refusal (`EXDEV`) surfaces as a typed `FsError`. |

`failureOfFs` keeps cancellation distinct from I/O failure. Its `.io` details are bounded (at most
256 characters, plus `...` when the message is longer) and name only the failure class and the
error's own message, so an error string never carries a file path, credential, header, or signed
URL.

The Common helpers are positional-file building blocks. They own no upload or download
orchestration: range planning, concurrency, retry, request shaping, and the transfer modes that
consume them belong to the Download and Upload submodules. Download implements range planning,
per-range pooled streaming GETs, bounded concurrency, temporary-file download and `commitRename`,
cancellation, and typed failures; see `docs/transfer-leanin-download.md`. Upload implements
single-PUT vs multipart selection, the streaming `Http.BodySource` over `LeanIn.FS.File.readAt`,
retry, and complete/abort typed errors; see `docs/transfer-leanin-upload.md`.

## Pins and manifest

The package's `lake-manifest.json` is generated by `lake update` in `packages/transfer-leanin`;
revisions are not hand-edited. It directly requires:

- the root `blob` package at `../..`
- the `blob-transport-leanin` package at `../transport-leanin`
- `sc-http-lean` at tag `v0.36.0`, manifest revision
  `fa1034d25435b1f7f0cae1ead1d8fc0f149908b0`, annotated tag object
  `2b4cad14c54c363a599429e3ad9f8c34c8ca9c3c`
- `LeanIn` at tag `v0.36.0`, manifest revision `02b5feb520ee03e2a33eef7cb38591c84be6e70a`

It also records the inherited packages: `leanin-core` from the LeanIn checkout, `transport-leanin`
(from `sc-http-lean` at tag `v0.36.0`) and `sc_tls` (tag `v0.9.0`, manifest revision
`d6496a88f9a08288b9fb418a40144095175deb86`, annotated tag object
`784ccd30a9c99d6d81b90dce89d148e4ee5d7503`) through `blob-transport-leanin`, and `lexpat` and
`sc-crypto-ffi` through the root `blob` package.

## Build and check

Run through the flake from the repository root:

```bash
nix develop path:$PWD -c bash -c 'cd packages/transfer-leanin && lake build'
nix develop path:$PWD -c packages/transfer-leanin/check/run.sh
nix develop path:$PWD -c tests/transfer-leanin-download/run.sh
nix develop path:$PWD -c tests/transfer-leanin-upload/run.sh
```

The download suite runs the loopback download contract (DL1–DL6, 245 checks), the transfer seam
contract (`SeamContract.lean`, TS1–TS4, 216 checks), the download telemetry contract
(`DownloadTelemetryContract.lean`, DLT1–DLT5, 1080 checks), and the DL7 `strace` write-count
contract (`write-count.sh`: a below-threshold piece writes nothing to the temporary file before its
range fails, while the control writes it). The upload suite runs the upload contract (UP1–UP5,
144 checks) and the upload telemetry contract (`UploadTelemetryContract.lean`, ULT1–ULT6, 1215
checks). `tests/transfer-leanin-download/measure-loopback.sh` records paired base/fixed loopback
HTTP/1.1 and HTTP/2 write-count and throughput rows; the rows and their setup limits are recorded
in `docs/transfer-leanin-download.md`.

The package-local check runs against a fresh temporary directory, prints one `PASS` or `FAIL` line
per case, and exits nonzero on a mismatch. It exercises the Common helpers end to end: opening a
download temporary, writing slices at offsets, reading exact slices across the slice boundary,
observing a typed EOF failure for a short read, committing through `commitRename`, opening the
committed file read-only through `openUploadSource`, and mapping cancellation distinctly through
`failureOfFs`.

## Upload module

`BlobTransferLeanin.Upload` is implemented in `packages/transfer-leanin/BlobTransferLeanin/Upload.lean`:

- `UploadPlan` (`single`/`multipart`), `planUpload`, and `uploadFile` in namespace
  `Blob.Transfer.Leanin`.
- `planUpload` validates `Blob.Transfer.UploadOptions` and selects a single streaming `PUT` at or
  below `multipartThreshold`, or a multipart plan from `Blob.S3.Multipart.plan` above it.
  Option refusals remain `.options`; multipart plan refusals map losslessly to typed
  `Blob.Transfer.Failure.uploadPlan` carrying `Blob.Transfer.UploadPlanError`.
- `uploadFile` streams file bytes positionally from one `LeanIn.FS.File` handle through a bounded
  chunk `Http.BodySource` (at most 1 MiB per read), uploads parts concurrently with bounded
  memory, retries retryable part failures up to `maxAttempts`, and completes or aborts with typed
  `Blob.Transfer.Failure` results. A failed multipart part is reported after retries as
  `Failure.part` carrying its `partNumber`, `offset`, `length`, and underlying failure. A single
  `PUT` and create/complete/abort run on the calling unpinned task; multipart part attempts always
  run on `IO.asTask` workers, and every transport operation runs through `runPooled` on a worker
  lane selected by the `Pooled` adapter. No caller loop or dedicated worker is required. It takes a
  trailing defaulted `(observer : Blob.Telemetry.Observer := {})`; see
  `docs/transfer-leanin-upload.md` for the emitted observations.

The upload suite runs through `nix develop path:$PWD -c tests/transfer-leanin-upload/run.sh` and
is part of the repository gate. See `docs/transfer-leanin-upload.md` for the API, semantics,
failure mapping, limitations, and checks.

## Download module

`BlobTransferLeanin.Download` is implemented in `packages/transfer-leanin/BlobTransferLeanin/Download.lean`:

- `DownloadRequest`, `DownloadFailure`, and `download` in namespace `Blob.Transfer.Leanin`.
- `download (pooled : Pooled) (env : FileEnv) (request : DownloadRequest) (observer :
  Blob.Telemetry.Observer := {})` validates
  `Blob.Transfer.DownloadOptions`, discovers the object length from `declaredLength` or one signed
  `HEAD`, plans ranges with `Blob.Transfer.Plan`, fetches each range with a signed inclusive
  `Range` `GET` over the pooled LeanIn transport (default protocol preference `.http1`; range
  streaming uses `Pooled.Config.retainBody`, default `false`), buffers received pieces per active
  range up to an internal 256 KiB threshold and writes them in bounded batches through
  `Common.writeAllAt` (flushing at threshold, range completion, and before commit; a piece of
  256 KiB or more is written directly), and commits the temporary file through
  `Common.commitRename`. See `docs/transfer-leanin-download.md` for the emitted observations.
- Transport operations run through `runPooled` on pooled worker lanes; file actions run on a
  private file executor with the caller's `FileEnv` pool and hooks. Active ranges are capped at
  `min options.concurrency (max 1 (Pooled.workerCount * Pooled.maxConnections))`. It reports
  whole-transfer and per-range failures, and cancels through `options.cancel` and the caller
  `Controls.stop` within the pooled cancellation limits documented in
  `docs/transfer-leanin-download.md`.

The download suite runs through `nix develop path:$PWD -c tests/transfer-leanin-download/run.sh`
and is part of the repository gate. See `docs/transfer-leanin-download.md` for the API,
preconditions, and checks.

Common supplies only the shared positional-file primitives the transfer modules build on. See
"Transfer observation seam" above for `Blob.Telemetry`, and "Transport telemetry and destination
role" for the `Pooled.Config`/`Async.Config` telemetry, `Pooled.withParent`, and destination-role
surface.

See `packages/transfer-leanin/README.md` for the package overview, `docs/transfer-plan.md` for the
runtime-free planning and shared type surface, and `docs/transfer-leanin-download.md` and
`docs/transfer-leanin-upload.md` for the LeanIn transfer routes.
