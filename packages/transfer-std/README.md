# blob-transfer-std

Sequential file download and upload over the configured `Blob.Transport.Std.StdM` adapter, built
on the shared transfer types in `Blob.Transfer` and the object routes in `Blob.S3.Object`.

## Import and API

```lean
import Blob.Transfer
import BlobTransportStd
import BlobTransferStd

open Blob.Transfer.Std
```

The module import root is `BlobTransferStd`, not `Blob.Transfer.Std`: the root `Blob` package's
`submodules Blob` glob claims every `Blob.*` name in a dependent Lake workspace. The namespace
stays `Blob.Transfer.Std`.

| Entry point | Purpose |
| --- | --- |
| `downloadObjectToFile client object destination options` | Download an object to `destination` sequentially through the Std transport, returning `Except Blob.Transfer.Failure Blob.Transfer.DownloadResult` inside `StdM`. |
| `uploadFileToObject client object source options` | Upload a local file to `object` in one streaming `PUT`, returning `Except Blob.Transfer.Failure Blob.Transfer.UploadResult` inside `StdM`. |

Both take a caller-supplied `Blob.Client Blob.Transport.Std.StdM` with a clock effect and add no
clock, configuration, or transport of their own; the caller runs the action through
`Blob.Transport.Std.runStd config` from `BlobTransportStd`. The options default to the shared
`DownloadOptions`/`UploadOptions` defaults.

## Behavior

- **Download**: validates `DownloadOptions`, refuses a zero `chunkSize` as `.plan .chunkSizeZero`,
  reads the object's declared length and ETag with `Blob.S3.Object.headObject`, plans ranges with
  `Blob.Transfer.Plan.planRanges`, and requests each range in ascending order with an inclusive
  `Range` through `Blob.S3.Object.getObject`. Every range answer must be `206`; body pieces are
  streamed to `destination.toString ++ temporarySuffix` as they arrive, and each range must
  deliver its exact planned byte count. After all ranges complete, the temporary file is flushed
  and committed with `IO.FS.rename` (replacing an existing regular destination). Any failure
  removes the temporary file best-effort, leaves the destination untouched, and returns the
  original typed failure. A zero-length object issues no `GET` and commits an empty file with
  `bytesWritten = 0` and `rangeCount = 0`.
- **Upload**: validates `UploadOptions`, reads the source file's byte size with
  `System.FilePath.metadata`, and sends one streaming `PUT` through
  `Blob.S3.Object.putObject` with a file-backed `Http.BodySource` that declares the exact
  `Content-Length` and yields at most 64 KiB (`64 * 1024` bytes) per read. `putObject` signs the
  source as `UNSIGNED-PAYLOAD` and is issued once with no retry. The result reports the bytes
  pulled from the source, `partCount = 1` (including for an empty file), and `etag = none`.

### Options and failures

`DownloadOptions.chunkSize` and `temporarySuffix` are applied; `DownloadOptions.concurrency` is
validated positive but the download is sequential (one range in flight). On upload,
`partSize`, `concurrency`, and `maxAttempts` are validated positive without changing the single
`PUT`, and `multipartThreshold` has no effect.

Failures are the shared `Blob.Transfer.Failure` constructors: `.plan .chunkSizeZero`, `.options`
for option validation, `.io` for local file I/O and response-shape or byte-count mismatches
(including a `HEAD` without `Content-Length` and a non-`206` range status), `.transport` for
range stream carrier errors, `.object` for object-route failures, and `.cancelled` for engine
protocol cancellation.

## Limits

- Sequential only: no concurrent ranges, no multipart upload, no retries, and no redirect
  following.
- The destination parent directory is not created; the temporary path is the literal destination
  string with the suffix appended.
- An upload `PUT` response is read through the buffered transport route, and `etag` is always
  `none` because `putObject` returns `Unit`.
- `bytesRead` counts bytes pulled from the file source; an early response can stop pulling
  before the whole file is read, and bytes already written to the carrier cannot be retracted.
- No LeanIn or `Std.Async` module is imported; the package uses only the `StdM` adapter.

## Build and check

From the repository root, build the package or run the full check suite:

```bash
nix develop path:$PWD -c bash -c 'cd packages/transfer-std && lake build'
nix develop path:$PWD -c tests/transfer-std/run.sh
```

The suite command compiles the loopback peers, builds and runs the downstream contract in
`tests/transfer-std/TransferContract.lean`, builds and runs the package-local check
`blob-transfer-std-check`, and runs the import detector with its affirmative control. Each check
prints one `PASS` or `FAIL` line and exits nonzero on a mismatch. The peer binds only
`127.0.0.1`; no case resolves a name or contacts the public network.
