# LeanIn file-transfer foundation

`packages/transfer-leanin` is the `blob-transfer-leanin` package: shared file-transfer types and
helpers over LeanIn's asynchronous filesystem surface (`LeanIn.FS.File` and
`LeanIn.FS.Namespace`), plus the file-backed download and upload routes. The Common helpers reuse
the root package's `Blob.Transfer` failure and options model and add no transport, pool, clock,
thread, or orchestration of their own; the `Download` submodule adds parallel ranged download over
the pooled LeanIn transport (whose default `Pooled.Config.protocol` preference is `.http1`,
`Pooled.Config.retainBody` defaults to `false`, and `Pooled.Config.coalesceChunkSize` defaults to
`none`, disabled), and the `Upload` submodule adds the file-backed upload route over the same
transport. Uploads are buffered, so `retainBody` and `coalesceChunkSize` affect download range
streaming only.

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
- `sc-http-lean` at tag `v0.34.2`, manifest revision
  `705c54b8b8ded60cf364067d30e15096d7cffcb0`, annotated tag object
  `38defa330872417407324cc42a55c709b4b5c90f`
- `LeanIn` at tag `v0.35.0`, manifest revision `919801f4aae2acb81992d727fce05d5dc84fe33e`

It also records the inherited packages: `leanin-core` from the LeanIn checkout, `transport-leanin`
(from `sc-http-lean` at tag `v0.34.2`) and `sc_tls` (tag `v0.9.0`, manifest revision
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

The download suite runs the loopback format, cancellation, and concurrency contracts together with
the DL7 `strace` write-count contract (`write-count.sh`: a below-threshold piece writes nothing to
the temporary file before its range fails, while the control writes it). `tests/transfer-leanin-download/measure-loopback.sh`
records paired base/fixed loopback HTTP/1.1 and HTTP/2 write-count and throughput rows; the rows and
their setup limits are recorded in `docs/transfer-leanin-download.md`.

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
  lane selected by the `Pooled` adapter. No caller loop or dedicated worker is required.

The upload suite runs through `nix develop path:$PWD -c tests/transfer-leanin-upload/run.sh` and
is part of the repository gate. See `docs/transfer-leanin-upload.md` for the API, semantics,
failure mapping, limitations, and checks.

## Download module

`BlobTransferLeanin.Download` is implemented in `packages/transfer-leanin/BlobTransferLeanin/Download.lean`:

- `DownloadRequest`, `DownloadFailure`, and `download` in namespace `Blob.Transfer.Leanin`.
- `download (pooled : Pooled) (env : FileEnv) (request : DownloadRequest)` validates
  `Blob.Transfer.DownloadOptions`, discovers the object length from `declaredLength` or one signed
  `HEAD`, plans ranges with `Blob.Transfer.Plan`, fetches each range with a signed inclusive
  `Range` `GET` over the pooled LeanIn transport (default protocol preference `.http1`; range
  streaming uses `Pooled.Config.retainBody`, default `false`), buffers received pieces per active
  range up to an internal 256 KiB threshold and writes them in bounded batches through
  `Common.writeAllAt` (flushing at threshold, range completion, and before commit; a piece of
  256 KiB or more is written directly), and commits the temporary file through
  `Common.commitRename`.
- Transport operations run through `runPooled` on pooled worker lanes; file actions run on a
  private file executor with the caller's `FileEnv` pool and hooks. Active ranges are capped at
  `min options.concurrency (max 1 (Pooled.workerCount * Pooled.maxConnections))`. It reports
  whole-transfer and per-range failures, and cancels through `options.cancel` and the caller
  `Controls.stop` within the pooled cancellation limits documented in
  `docs/transfer-leanin-download.md`.

The download suite runs through `nix develop path:$PWD -c tests/transfer-leanin-download/run.sh`
and is part of the repository gate. See `docs/transfer-leanin-download.md` for the API,
preconditions, and checks.

Common supplies only the shared positional-file primitives the transfer modules build on.

See `packages/transfer-leanin/README.md` for the package overview, `docs/transfer-plan.md` for the
runtime-free planning and shared type surface, and `docs/transfer-leanin-download.md` and
`docs/transfer-leanin-upload.md` for the LeanIn transfer routes.
