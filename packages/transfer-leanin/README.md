# blob-transfer-leanin

The shared file-transfer foundation over LeanIn's asynchronous filesystem surface
(`LeanIn.FS.File` and `LeanIn.FS.Namespace`). The Common helpers reuse the root package's
`Blob.Transfer` failure and options model and add no transport, pool, clock, or orchestration of
their own; the `Download` submodule adds parallel ranged download over the pooled LeanIn transport
(whose default protocol preference is HTTP/1.1) and the `Upload` submodule adds the file-backed
upload route over the same transport. `Pooled.Config` configures the protocol preference, body
retention, and HTTP/2 DATA coalescing; download range streaming uses `Pooled.Config.retainBody`
(default `false`) and `Pooled.Config.coalesceChunkSize` (default `none`, disabled), while uploads
are buffered and unaffected by those options.

## Import

```lean
import BlobTransferLeanin
open Blob.Transfer.Leanin
```

The root module exports `BlobTransferLeanin/Common.lean`. Download is implemented in
`BlobTransferLeanin.Download` and Upload in `BlobTransferLeanin.Upload`; consumers import each
submodule directly because this root does not re-export them.

## Download

`BlobTransferLeanin.Download` exposes `DownloadRequest`, `DownloadFailure`, and
`download (pooled : Pooled) (env : FileEnv) (request : DownloadRequest)` in namespace
`Blob.Transfer.Leanin`. `download` validates `DownloadOptions`, discovers the object length from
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
`Blob.Transfer.Leanin`. `planUpload` validates `UploadOptions` and selects a single streaming
`PUT` at or below `multipartThreshold` or a multipart plan above it; option refusals stay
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
per case, exiting nonzero on a mismatch. The download and upload suites are separate consumer
packages and are part of the repository gate. The download suite also runs the `strace` write-count
contract (`write-count.sh`), and `tests/transfer-leanin-download/measure-loopback.sh` records paired
loopback HTTP/1.1 and HTTP/2 write-count and throughput rows; see
`docs/transfer-leanin-download.md`.

## Download and Upload

- Download (`BlobTransferLeanin.Download`) is implemented: it owns range planning, per-range pooled
  streaming GETs on worker lanes with active ranges capped by the pool's worker connection
  capacity, per-range batched writes to the temporary file on a private file executor with
  `commitRename`, cancellation, and typed `RangeFailure`s. See `docs/transfer-leanin-download.md`
  for the API, preconditions, and checks.
- Upload (`BlobTransferLeanin.Upload`) is implemented: it owns single-PUT vs multipart, the
  streaming `Http.BodySource` over `LeanIn.FS.File.readAt`, worker-lane transport dispatch, retry,
  and complete/abort typed errors. See `docs/transfer-leanin-upload.md` for the API, semantics,
  failure mapping, limitations, and checks.

`Common` supplies only the shared positional-file primitives the transfer modules build on.
