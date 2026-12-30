# blob-transfer-leanin

The shared file-transfer foundation over LeanIn's asynchronous filesystem surface
(`LeanIn.FS.File` and `LeanIn.FS.Namespace`). The Common helpers reuse the root package's
`Blob.Transfer` failure and options model and add no transport, pool, clock, or orchestration of
their own; the `Download` submodule adds parallel ranged download over the pooled LeanIn transport
(whose default protocol preference is HTTP/1.1) and the `Upload` submodule adds the file-backed
upload route over the same transport. `Pooled.Config` configures the protocol preference
(`protocol`, default `.http1`), body retention (`retainBody`, default `false`), HTTP/2 DATA
coalescing (`coalesceChunkSize`, default `none`, disabled), the telemetry observer (`telemetry`,
default the inert `{}`), and the optional bounded logical destination role (`destinationRole`,
default `none`). Download range streaming uses `Pooled.Config.retainBody` and
`Pooled.Config.coalesceChunkSize`, while uploads are buffered and unaffected by those two options.
Both routes accept a trailing defaulted `Blob.Telemetry.Observer`; the default inert observer
performs no trace or counter allocation, sets no HTTP parent, and emits no callback.

## Import

```lean
import BlobTransferLeanin
open Blob.Transfer.Leanin
```

The root module exports `BlobTransferLeanin/Common.lean`. Download is implemented in
`BlobTransferLeanin.Download` and Upload in `BlobTransferLeanin.Upload`; consumers import each
submodule directly because this root does not re-export them.

## Transfer telemetry

`Blob.Telemetry` from the root `blob` package is the runtime-agnostic transfer observation seam:
`Observer` with five optional callbacks (`onTransferStart`, `onAttempt`, `onRetry`, `onPayload`,
`onTransferComplete`) defaulting to `none`, `Observer.inert := {}`, `Observer.isInert`, and bounded
records `TransferStart`, `AttemptObservation`, `RetryObservation`, `PayloadObservation`, and
`TransferComplete` built from `Direction`, `FailureKind` (including nullary `.service`), `Outcome`,
`AttemptKind` (`.whole`, `.range`, `.part`), and the shared `Http.Telemetry.TraceContext`,
`DestinationRole`, `PayloadBytes`, and `PayloadDirection` types. No record holds a URL, path,
object key, header, credential, token, or free-form provider text, and the seam reads no clock,
socket, or randomness.

`download` and `uploadFile` accept a trailing defaulted `(observer : Blob.Telemetry.Observer :=
{})`; existing calls are source-compatible. With a non-inert observer, each transfer allocates one
process-wide monotone trace id and root span plus one attempt span per opened range or part/whole
try, emits start/complete once, per-attempt and payload records, upload retries, and bounded failure
kinds, and parents HTTP attempts through `Pooled.withParent` so `CallOptions.parent` carries the
attempt span (the root span parents download `HEAD` and multipart create/complete/abort). Records
carry the configured `Pooled.Config.destinationRole` read back with `Pooled.destinationRole`.
Only the pooled download and upload routes carry `Blob.Telemetry`; the async LeanIn transport keeps
its transport telemetry and no async transfer route exists. See `docs/transfer-leanin.md`,
`docs/transfer-leanin-download.md`, and `docs/transfer-leanin-upload.md` for the full semantics.

## Download

`BlobTransferLeanin.Download` exposes `DownloadRequest`, `DownloadFailure`, and
`download (pooled : Pooled) (env : FileEnv) (request : DownloadRequest)
(observer : Blob.Telemetry.Observer := {})` in namespace `Blob.Transfer.Leanin`. `download`
validates `DownloadOptions`, discovers the object length from
`declaredLength` or one signed `HEAD`, plans ranges with `Blob.Transfer.Plan`, fetches each range
with a signed inclusive `Range` `GET` over the pooled LeanIn transport (default
`Pooled.Config.protocol` `.http1`), buffers received pieces per active range up to an internal
256 KiB threshold and writes them in bounded batches through `Common.writeAllAt` on a private file
executor (flushing at threshold, range completion, and before commit, writing a piece of 256 KiB or
more directly, and discarding pending bytes on failure or cancellation), and commits the temporary
file through `Common.commitRename`. Transport
calls run through `runPooled` on pooled worker lanes; it
caps active ranges at `min options.concurrency (max 1 (Pooled.workerCount * Pooled.maxConnections))`,
reports whole and per-range failures, and cancels through `options.cancel` and the caller's
`Controls.stop` within the documented stop limits. See `docs/transfer-leanin-download.md` for the
API, preconditions, and checks.

## Upload

`BlobTransferLeanin.Upload` exposes `UploadPlan`, `planUpload`, and `uploadFile` in namespace
`Blob.Transfer.Leanin`; `uploadFile` takes the client, `FileEnv`, object, source, trailing
`(options : Blob.Transfer.UploadOptions := {})`, and trailing
`(observer : Blob.Telemetry.Observer := {})`. `planUpload` validates `UploadOptions` and selects a
single streaming `PUT` at or below `multipartThreshold` or a multipart plan above it; option
refusals stay
`.options` while multipart plan refusals return typed `Failure.uploadPlan` carrying
`Blob.Transfer.UploadPlanError`. `uploadFile` streams file bytes positionally from one
`LeanIn.FS.File` handle through a bounded-chunk `Http.BodySource`, uploads parts concurrently
with `options.concurrency` bounded in flight, retries retryable part failures up to
`options.maxAttempts`, and completes or aborts with typed `Blob.Transfer.Failure` results; a
failed multipart part returns `Failure.part` carrying its part number, range, and underlying
failure. Run `uploadFile` from an unpinned task over a `Pooled` built with `Pooled.create` over a
caller-owned started-carrier executor and closed with `Pooled.close`; every transport operation
runs through `runPooled`, so the adapter selects a worker lane per operation and multipart
`IO.asTask` workers need no owner-thread driver. See `docs/transfer-leanin-upload.md` for the API,
semantics, failure mapping, limitations, and checks.

## Helpers

| Name | Shape | Behaviour |
| --- | --- | --- |
| `FileEnv` | `structure` | Caller-owned `pool : LeanIn.Runtime.BlockingPool` and `hooks : LeanIn.Runtime.Hooks`. |
| `FileM` | `abbrev` | `LeanIn.Task.EAsync LeanIn.FS.FsError`; the caller owns and drives the executor. |
| `failureOfFs` | `FsError → Blob.Transfer.Failure` | `.cancelled` stays `.cancelled`; `.closed`, `.os`, and `.runtime` become `.io` with a bounded detail naming only the class and message. |
| `openDownloadTemp` | `FileEnv → String → FileM File` | Opens a temporary download destination read+write, creating or truncating it. |
| `openUploadSource` | `FileEnv → String → FileM File` | Opens an existing file read-only; LeanIn refuses directories and non-regular files. |
| `writeAllAt` | `File → UInt64 → ByteArray → FileM Unit` | Writes all bytes at an offset through `File.writeAllAt`; reports a later chunk failure and a short write as typed `FsError`s. |
| `readExactAt` | `File → UInt64 → Nat → FileM ByteArray` | Loops `File.readAt` across short reads (bounded per call), returns exactly `length` bytes, refuses EOF early, and refuses `offset + length` past `2^63 - 1`. |
| `commitRename` | `FileEnv → String → String → FileM Unit` | Renames a temporary path into place through `LeanIn.FS.rename` (from `LeanIn.FS.Namespace`); cross-device refusal surfaces as a typed `FsError`. |

All helpers keep `LeanIn.Task.EAsync` semantics: no global blocking pool, no hidden thread, no
buffer, and `LeanIn.FS.File` stays an opaque handle.

## Pins

- root `blob` package at `../..`
- `blob-transport-leanin` package at `../transport-leanin`
- `sc-http-lean` at tag `v0.36.0` (manifest revision `fa1034d25435b1f7f0cae1ead1d8fc0f149908b0`, annotated tag object `2b4cad14c54c363a599429e3ad9f8c34c8ca9c3c`)
- `LeanIn` at tag `v0.36.0` (manifest revision `02b5feb520ee03e2a33eef7cb38591c84be6e70a`)

The manifest also records the inherited packages: `transport-leanin` (from `sc-http-lean` at
tag `v0.36.0`), `sc_tls` (tag `v0.9.0`, manifest revision
`d6496a88f9a08288b9fb418a40144095175deb86`, annotated tag object
`784ccd30a9c99d6d81b90dce89d148e4ee5d7503`), `leanin-core` from the LeanIn checkout, and
`lexpat` and `sc-crypto-ffi` through the root `blob` package.

`lake-manifest.json` is generated by `lake update` in this directory; do not hand-edit revisions.

## Build and check

From the repository root, inside the flake:

```bash
nix develop path:$PWD -c bash -c 'cd packages/transfer-leanin && lake build'
nix develop path:$PWD -c packages/transfer-leanin/check/run.sh
nix develop path:$PWD -c tests/transfer-leanin-download/run.sh
nix develop path:$PWD -c tests/transfer-leanin-upload/run.sh
```

The package-local check runs against a fresh temporary directory and prints one `PASS`/`FAIL` line
per case, exiting nonzero on a mismatch. The download suite (`DownloadContract.lean`, 245 checks)
also runs the transfer seam contract (`SeamContract.lean`, TS1–TS4, 216 checks), the download
telemetry contract (`DownloadTelemetryContract.lean`, DLT1–DLT5, 1080 checks), and the `strace`
write-count contract (`write-count.sh`); the upload suite runs the upload contract
(`UploadContract.lean`, 144 checks) and the upload telemetry contract
(`UploadTelemetryContract.lean`, ULT1–ULT6, 1215 checks). Both suites are separate consumer
packages and are part of the repository gate, and
`tests/transfer-leanin-download/measure-loopback.sh` records paired
loopback HTTP/1.1 and HTTP/2 write-count and throughput rows; see
`docs/transfer-leanin-download.md`.

## Download and Upload

- Download (`BlobTransferLeanin.Download`) is implemented: it owns range planning, per-range pooled
  streaming GETs on worker lanes with active ranges capped by the pool's worker connection
  capacity, per-range batched writes to the temporary file on a private file executor with
  `commitRename`, cancellation, typed `RangeFailure`s, and optional `Blob.Telemetry` observations.
  See `docs/transfer-leanin-download.md` for the API, preconditions, and checks.
- Upload (`BlobTransferLeanin.Upload`) is implemented: it owns single-PUT vs multipart, the
  streaming `Http.BodySource` over `LeanIn.FS.File.readAt`, worker-lane transport dispatch, retry,
  complete/abort typed errors, and optional `Blob.Telemetry` observations. See
  `docs/transfer-leanin-upload.md` for the API, semantics, failure mapping, limitations, and
  checks.

`Common` supplies only the shared positional-file primitives the transfer modules build on.
