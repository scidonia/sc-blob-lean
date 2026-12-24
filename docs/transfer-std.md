# Standalone Std file transfers

`packages/transfer-std` is a separate Lake package that downloads an S3-compatible object to a
local file and uploads a local file to an object over the configured
`Blob.Transport.Std.StdM` adapter. It consumes the runtime-free transfer types in
`Blob.Transfer` and `Blob.Transfer.Plan` and the object routes in `Blob.S3.Object`. The module
imports no `Std.Async`, `LeanIn`, `BlobTransportLeanin`, or `TransportLeanin` module.

The mode is sequential: a download requests its planned ranges one at a time, and an upload
sends one streaming `PUT`. Multipart upload, automatic retry, redirect following, and concurrent
ranges are not implemented by this package.

## Import and API

The package name is `«blob-transfer-std»` and the module import root is `BlobTransferStd`, not a
`Blob.*` name: the root `Blob` package's `submodules Blob` glob claims every `Blob.*` name in a
dependent Lake workspace. The public namespace is `Blob.Transfer.Std`.

```lean
import Blob.Transfer
import BlobTransportStd
import BlobTransferStd

open Blob.Transfer.Std
```

The package exposes two functions. Both take a caller-supplied
`Blob.Client Blob.Transport.Std.StdM` whose `clock` produces a `SigV4.Timestamp`, and the caller
runs the returned `StdM` action through `Blob.Transport.Std.runStd config` from
`BlobTransportStd`. The transfer functions add no clock, configuration, or transport of their
own.

```lean
def downloadObjectToFile
    (client : Blob.Client Blob.Transport.Std.StdM)
    (object : Blob.S3.ObjectRef)
    (destination : System.FilePath)
    (options : Blob.Transfer.DownloadOptions := {}) :
    Blob.Transport.Std.StdM (Except Blob.Transfer.Failure Blob.Transfer.DownloadResult)

def uploadFileToObject
    (client : Blob.Client Blob.Transport.Std.StdM)
    (object : Blob.S3.ObjectRef)
    (source : System.FilePath)
    (options : Blob.Transfer.UploadOptions := {}) :
    Blob.Transport.Std.StdM (Except Blob.Transfer.Failure Blob.Transfer.UploadResult)
```

`DownloadOptions`, `UploadOptions`, `DownloadResult`, `UploadResult`, and `Failure` are the
shared types documented in `docs/transfer-plan.md`. Both functions default their options to the
shared defaults and return their outcome in that `Except` channel inside `StdM`.

## Download to a file

`downloadObjectToFile` behaves as follows:

1. `DownloadOptions.validate` runs first. A zero `concurrency` or empty `temporarySuffix`
   returns `.error (.options detail)` before any file, clock, or network effect. A zero
   `chunkSize` returns `.error (.plan .chunkSizeZero)` before the `HEAD` request.
2. `Blob.S3.Object.headObject` reads the object's declared length and ETag. An object failure
   maps to `Failure.object`, or `Failure.cancelled` for engine cancellation. A successful `HEAD`
   without a `Content-Length` field is a local precondition failure returned as `Failure.io`.
3. `Blob.Transfer.Plan.planRanges length options.chunkSize` splits the declared length into
   ascending ranges. A zero-length object plans no ranges: no `GET` is issued, and an empty
   temporary file is created and committed.
4. The temporary path is `destination.toString ++ options.temporarySuffix` with the shared
   default suffix `.part`. The destination's parent directory is not created. The temporary file
   is opened for writing (truncating an existing file at that path).
5. Each planned range is requested in ascending order with one request in flight. The request is
   `Blob.S3.Object.getObject` with `GetOptions.range := some (offset, offset + length - 1)`,
   an inclusive `Range` header. A successful range answer must be `206 Partial Content`; another
   success status (such as a `200` from a server ignoring `Range`) closes the stream and returns
   `Failure.io` naming the expected and actual status, without writing its body.
6. Body pieces are written to the open temporary file in arrival order; nothing is assembled in
   memory by this package. Trailers are ignored and the stream is drained to its end. A
   `stream.next` carrier error maps to `Failure.transport`, except engine cancellation, which
   maps to `Failure.cancelled`. A range whose received byte count falls short of, or exceeds,
   its planned length fails as `Failure.io`. The response stream is closed on every path before
   the next range, or before the failure is returned.
7. After every range completes with the exact planned byte count, the temporary file is flushed
   and its handle is released, then `IO.FS.rename temporary destination` commits it (a POSIX
   rename that replaces an existing regular destination). A rename failure maps to
   `Failure.io`.
8. On any failure from the temporary-file write phase or the rename, the temporary path is
   removed best-effort and the original typed failure is returned. A cleanup failure does not
   replace the transfer's failure. The destination path is not opened or written; it changes
   only by the rename.
9. A successful result carries `bytesWritten` equal to the sum of the planned range lengths
   (the declared object length), `rangeCount` equal to the number of planned ranges, and `etag`
   equal to the `HEAD` response's `metadata.etag` (kept with its quotes, or `none` when the
   response carried none).

## Upload from a file

`uploadFileToObject` behaves as follows:

1. `UploadOptions.validate` runs first. A zero `partSize`, zero `concurrency`, or zero
   `maxAttempts` returns `.error (.options detail)` before any file, clock, or network effect.
2. `System.FilePath.metadata source` supplies the file's byte size. A missing or unreadable
   source returns `Failure.io` before any request.
3. The package issues one streaming `PUT` through `Blob.S3.Object.putObject client object
   (.source bodySource) {}` with default `PutOptions` (no content type, metadata, or
   precondition). The `Http.BodySource` declares `length := some fileSize`; its `openReader`
   opens `source` for reading with `IO.FS.Handle.mk source .read` and yields a reader whose
   `next` reads at most `64 * 1024` (64 KiB) bytes, returns `.piece bytes` for a non-empty read,
   and returns `.end` at end of file. The handle has no explicit close API; it is released by
   Lean reference counting when the reader is dropped.
4. `Blob.S3.Object.putObject` signs the source as `UNSIGNED-PAYLOAD`, sends the exact declared
   `Content-Length`, and reads the (small) `PUT` response through the buffered transport route.
   The transfer issues the request once and never retries. An open or read exception from the
   file-backed reader surfaces through the object route as `Failure.object`.
5. `Failure.object` from `putObject` maps to `Failure.object`, except a wrapped
   `.transport (.protocol .cancelled)`, which maps to `Failure.cancelled`.
6. A successful result carries `bytesRead` equal to the bytes actually pulled from the file
   source (the file's byte size on a normal full send), `partCount = 1` (one `PUT` request,
   including for an empty file), and `etag = none`, because the `Unit`-returning `putObject`
   route exposes no response metadata.

## How shared options are used

| Option | Download | Upload |
| --- | --- | --- |
| `DownloadOptions.chunkSize` | Passed to `planRanges`; zero is refused as `.plan .chunkSizeZero`. | — |
| `DownloadOptions.concurrency` | Validated positive only; the download is sequential with at most one range in flight. | — |
| `DownloadOptions.temporarySuffix` | Applied to the temporary path; validated non-empty. | — |
| `UploadOptions.partSize` | — | Validated positive only; does not change the single streaming `PUT`. |
| `UploadOptions.concurrency` | — | Validated positive only; the upload issues one request, no concurrent parts. |
| `UploadOptions.maxAttempts` | — | Validated positive only; the upload never retries. |
| `UploadOptions.multipartThreshold` | — | Has no effect; it is neither refused by validation nor used for a single-`PUT`/multipart choice. |

No multipart upload or retry path exists in this package, so the upload fields that describe
them are consumed by validation without changing behavior.

## Failure mapping

| Failure | Source |
| --- | --- |
| `.plan .chunkSizeZero` | Download with `chunkSize = 0`, returned before `HEAD`. |
| `.options detail` | `DownloadOptions.validate` or `UploadOptions.validate` refusal, naming the field. |
| `.io detail` | Local file I/O (metadata, temporary open/write/flush/rename), a successful `HEAD` without `Content-Length`, a range `GET` whose success status is not `206`, or a range body shorter or longer than its planned length. |
| `.transport cause` | A `stream.next` carrier error while reading a range body. |
| `.object cause` | A `Blob.S3.Object` operation failure (`headObject`, `getObject`, `putObject`). |
| `.cancelled` | Engine protocol cancellation, from a stream carrier error or an object failure carrying `.transport (.protocol .cancelled)`. |

Failure details are built from local operation context and status/count mismatches; they do not
include credentials, signatures, or bearer material.

## Limits

- Ranges are sequential and uploads are a single `PUT`: no concurrent range download, multipart
  upload, automatic retry, or redirect following.
- `UploadResult.etag` is always `none`; the `putObject` route returns `Unit`.
- `UploadResult.bytesRead` counts bytes pulled from the file-backed source. An early response
  that stops the transport from pulling can report fewer bytes than the file size; bytes already
  written to the carrier cannot be retracted.
- The destination parent directory is not created, and the temporary path is the destination
  string with the suffix appended (no directory manipulation).
- The download requires a `206` answer to each `Range` request. A server or proxy that answers a
  range request with `200` and the whole object is refused as `.io` rather than accepted.
- The package imports no LeanIn or `Std.Async` module; it works only through
  `Blob.Transport.Std.StdM` and the Std adapter's loopback/network behavior.

## Build and checks

The root dev shell provides the pinned toolchain, OpenSSL, and the other native inputs. From the
repository root, build the package or run its check suite:

```bash
nix develop path:$PWD -c bash -c 'cd packages/transfer-std && lake build'
nix develop path:$PWD -c tests/transfer-std/run.sh
```

The package build compiles `BlobTransferStd.lean`. The suite command compiles the loopback peers
in `tests/transfer-std/peer.c` and `packages/transfer-std/check/peer.c`, builds and runs the
downstream contract executable `tests/transfer-std/TransferContract.lean`, builds and runs the
package-local check `blob-transfer-std-check`, and runs an import detector. Every check prints
one `PASS` or `FAIL` line and exits nonzero on a mismatch. The package-local check takes the
compiled peer path as its argument; the suite script compiles and supplies it.

The downstream contract covers a range download round trip with ascending `HEAD`/`GET` traces
and committed destination bytes, a zero-length download with no `GET`, download and upload
refusals before any connection or file effect, download failure mapping with the temporary file
removed and the destination preserved, a single streaming `PUT` with the file's `Content-Length`
and `UNSIGNED-PAYLOAD` and exact captured body bytes, an empty-file upload, and a provider error
mapping to `Failure.object` with one request. The package-local check exercises the same
download/upload round trips, option refusals, short range and status mismatch, truncated
response, HEAD and GET object failures, and temporary-file cleanup. The import detector proves
its pattern matches a positive-control `import LeanIn` line piped to it, then asserts that
`packages/transfer-std/BlobTransferStd.lean` names no `Std.Async`, `LeanIn`,
`BlobTransportLeanin`, or `TransportLeanin` module. It prints `PASS import detector: ...` on
success.

The repository gate (`tests/gate/run.sh`) does not currently run this suite.
