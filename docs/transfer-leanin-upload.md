# LeanIn file upload

`BlobTransferLeanin.Upload` is the file-backed upload route of the `blob-transfer-leanin`
package, in namespace `Blob.Transfer.Leanin`. It uploads a local file at a string path over the
pooled LeanIn transport (`Blob.Transport.Leanin.PooledM`), whose default `Pooled.Config.protocol`
preference is `.http1`, choosing between a single streaming `PUT` and a multipart upload from a
declared plan, and streams each part's bytes positionally from one `LeanIn.FS.File` handle through
a bounded-chunk `Http.BodySource`. Uploads are buffered, so `Pooled.Config.retainBody` and
`Pooled.Config.coalesceChunkSize` do not affect upload bodies.

## Import and namespace

```lean
import BlobTransferLeanin.Upload
open Blob.Transfer.Leanin
```

The import root is `BlobTransferLeanin.Upload`, not `Blob.Transfer.Leanin`. The package root
`BlobTransferLeanin` exports only `BlobTransferLeanin.Common` and does not re-export `Upload`;
consumers import the upload submodule directly. The namespace stays `Blob.Transfer.Leanin`, and
the types and helpers this module consumes come from `Blob.Transfer`, `Blob.S3.Multipart`,
`Blob.S3.Object`, `BlobTransportLeanin` (import root of `packages/transport-leanin`), and
`BlobTransferLeanin.Common`.

The module exposes:

| Name | Shape | Meaning |
| --- | --- | --- |
| `UploadPlan` | `inductive`: `single (length : Nat)` or `multipart (plan : Blob.S3.Multipart.Plan)` | The upload mode chosen from a declared byte length and the shared upload options. |
| `planUpload` | `Nat → Blob.Transfer.UploadOptions → Except Blob.Transfer.Failure UploadPlan` | Pure planning: validate the options, then select single or multipart; a multipart plan refusal returns `.uploadPlan`. |
| `uploadFile` | `Blob.Client Blob.Transport.Leanin.PooledM → FileEnv → Blob.S3.ObjectRef → String → (options : Blob.Transfer.UploadOptions := {}) → PooledM (Except Blob.Transfer.Failure Blob.Transfer.UploadResult)` | Upload the local file at the source path to the object through the pooled LeanIn transport (default protocol preference `.http1`). |

`UploadPlan` derives `Repr`, `BEq`, and `DecidableEq`.

```lean
def uploadFile
    (client : Blob.Client Blob.Transport.Leanin.PooledM)
    (env : FileEnv)
    (object : Blob.S3.ObjectRef)
    (source : String)
    (options : Blob.Transfer.UploadOptions := {}) :
    Blob.Transport.Leanin.PooledM
      (Except Blob.Transfer.Failure Blob.Transfer.UploadResult)
```

`uploadFile` runs in `PooledM` (`ReaderT Pooled IO`) and creates no clock, client, transport, or
blocking pool. The caller supplies the signed `Blob.Client PooledM`, the `FileEnv` (caller-owned
`LeanIn.Runtime.BlockingPool` and `LeanIn.Runtime.Hooks`), and the `Pooled` value through
`runPooled`. Build the `Pooled` with `Pooled.create` over an executor whose carriers the caller
starts and keeps running, and close it with `Pooled.close` after the upload. Every transport
operation runs through `runPooled`, so the pooled transport selects a worker lane per operation;
run `uploadFile` from an unpinned task.

## Planning and option validation

`UploadOptions` is the runtime-free type from `Blob.Transfer`; its defaults are `partSize = 8 MiB`,
`concurrency = 4`, `maxAttempts = 3`, and `multipartThreshold = 64 MiB`. `planUpload` runs
`UploadOptions.validate` first, which refuses a zero `partSize`, zero `concurrency`, and zero
`maxAttempts`, in that field order, as typed `.options` failures naming the field. No file or
network effect precedes a refusal: a missing source path combined with invalid options returns
the `.options` refusal.

After validation, `planUpload length options` returns:

- `.single length` when `length ≤ options.multipartThreshold`, including a zero-length file and
  any file when the threshold is zero at length zero.
- `.multipart plan` otherwise, built with `Blob.S3.Multipart.plan length options.partSize`. A
  zero threshold selects multipart for every positive length; a multipart plan's non-final parts
  must be at least 5 MiB, a part may be at most 5 GiB, and the object and part-count limits are
  S3's (5 TiB, 10,000 parts). A plan refusal is returned as a typed
  `.uploadPlan (UploadPlanError.<case>)` failure, mapping each of the six
  `Blob.S3.Multipart.PlanError` cases one-to-one onto `Blob.Transfer.UploadPlanError`
  (`emptyInput`, `partSizeZero`, `partSizeTooSmall partSize`, `partTooLarge largestPartSize`,
  `inputTooLarge inputLength`, and `tooManyParts count`). Option validation failures remain
  `.options`; a plan refusal never flattens into `.options`.

`uploadFile` performs the same validation before opening the source, then opens the file once
through `openUploadSource`, reads its length with `LeanIn.FS.File.size`, converts it to a `Nat`,
calls `planUpload`, and closes the handle on every path. File open, size, read, and close
failures map through `failureOfFs` to a typed `.io` or `.cancelled` failure; no path is
interpolated into a detail.

## Streaming source body

Each upload body is an `Http.BodySource` over a byte range of the one open `LeanIn.FS.File`
handle:

- The declared `length` is exact, so it supplies `Content-Length` and the transport's short or
  oversized body check. Both the single `PUT` and every multipart part upload are signed as
  `UNSIGNED-PAYLOAD`; the source is never opened or hashed to produce a digest.
- Each `openReader` creates a fresh cursor at the range's offset with its own private file
  executor, and each `next` reads at most 1 MiB (`1048576` bytes) positionally with the Common
  `readExactAt` helper. A range is never materialized whole: at most one chunk buffer exists per
  in-flight cursor, so memory stays bounded at about `min(concurrency, part count) × 1 MiB` plus
  transport and pool buffers.
- A retry starts a fresh cursor at the same part offset, because the file handle is positional.
  A short file fails through `readExactAt`'s typed EOF error rather than sending a truncated
  body.
- A file read failure is recorded in a per-attempt failure slot and reported to the transport as
  `.error` with a bounded, class-only message (`file read failed: os error <errno>`, `handle
  closed`, `cancelled`, or `runtime`). It never names the source path, a credential, URL, header,
  or upload identifier.

File work (`openUploadSource`, `File.size`, chunk reads, `File.close`) runs as `FileM` actions on
a private executor owned by that action or cursor, on the caller's `FileEnv` pool and hooks,
never on the caller's pooled transport executor.

## Single PUT and multipart routes

**Single route.** When `planUpload` selects `.single`, `uploadFile` issues one
`Blob.S3.Object.putObject` with `.source` for the whole file and default `PutOptions`. That route
signs `UNSIGNED-PAYLOAD`, sends one request with the exact `Content-Length`, and retries
nothing. On success the result is `bytesRead = length`, `partCount = 1`, `etag = none`.

**Multipart route.** When `planUpload` selects `.multipart`, `uploadFile`:

1. Calls `Blob.S3.Multipart.createMultipartUpload` once. A failure to create is returned mapped
   and no abort is attempted.
2. Uploads the planned parts from `plan.parts`, each part's `partNumber`, `offset`, and `length`
   naming its slice of the file. Each part is sent with `Blob.S3.Multipart.uploadPart` and a
   `.source` body; that operation signs `UNSIGNED-PAYLOAD` and returns the ETag exactly as
   received, quotes included.
3. On all parts succeeding, calls `Blob.S3.Multipart.completeMultipartUpload` once with every
   `(partNumber, etag)` pair in plan order; the lifecycle module sorts by ascending part number
   and preserves each quoted ETag. On success the result is `bytesRead = length`,
   `partCount = plan.parts.size`, `etag = none`. A completion failure is returned mapped and is
   not followed by an abort, because completion may already have taken effect.
4. On a part failure or cancellation, calls
   `Blob.S3.Multipart.abortMultipartUpload` once after in-flight attempts settle, then returns
   the original typed failure wrapped once as
   `.part { partNumber, offset, length, failure }` with the failing planned part's one-based
   number and exact range.

## Concurrency, retry, and abort

Parts are taken from the plan in ascending part-number order through shared worker state. The
route spawns `min(options.concurrency, plan.parts.size)` worker tasks, each uploading at most
one part attempt at a time, so at most `options.concurrency` part attempts are in flight and a
failure stops new parts from being scheduled. Already in-flight attempts settle before the abort
is issued.

Retry applies per part attempt, with `options.maxAttempts` total attempts including the first:

- A retryable failure is a `Blob.S3.Multipart.Failure.transport` cause other than
  `TransportError.protocol .cancelled`, or a `.service` response whose class is `.retryable` or
  `.throttled`. The retry sends the same part number with a fresh body cursor at the same offset.
- A local file error recorded during the attempt, cancellation, `.unsupported`, `.build`,
  `.sign`, `.decode`, `.document`, `.response`, and any other `.service` class are not retried
  and are returned immediately.
- There is no backoff sleep or delay between attempts; retries are immediate, and the client's
  clock effect is used only for signing.

After retries are exhausted or a non-retryable failure occurs, a part attempt's final mapped
failure is wrapped once as `.part { partNumber, offset, length, failure }`, preserving the
failing planned part's one-based number, zero-based offset, and byte length alongside the
underlying failure. The retry decision itself is made on the raw multipart failure before
wrapping. Abort is cleanup: its result is discarded, so an abort failure never replaces the
original part failure. A completion failure does not trigger an abort.

## Worker-lane pool precondition

`uploadFile` runs from an unpinned task with a `Pooled` built by
`Blob.Transport.Leanin.Pooled.create executor config controls` over a caller-owned executor whose
carriers the caller starts (for every worker) and keeps running until after `Pooled.close`. Every
transport operation runs through `runPooled`, so the pooled adapter selects a worker lane
round-robin per operation and no caller drives a carrier loop or a particular worker. The single
streaming `PUT` and multipart create/complete/abort run on the calling task; the multipart route
always spawns its `min(options.concurrency, plan.parts.size)` part workers as `IO.asTask` tasks,
even when `options.concurrency == 1`, and those unpinned tasks may call `runPooled` directly. A
`PooledM` operation issued from one of the pooled executor's own worker lanes is refused with a
typed failure rather than blocking. A caller `Controls.stop` is refused before dispatch of a
buffered request; an in-flight buffered `Client.run` request (including an upload `PUT` or part
request) is not preempted mid-exchange by caller stop.

## Failure mapping

Every refusal is a typed `Blob.Transfer.Failure`:

- Option refusals are `.options`. Multipart plan refusals map each
  `Blob.S3.Multipart.PlanError` case to its matching `Blob.Transfer.UploadPlanError` and return
  `.uploadPlan`; they are never flattened into `.options`.
- File open, size, and close failures map through `failureOfFs` to `.io`, or `.cancelled` when
  the `LeanIn.FS.FsError` is `.cancelled`. A single-PUT body read failure is returned at the top
  level through the same `failureOfFs` mapping, so it is `.io` or `.cancelled`; a multipart part
  read failure is wrapped inside `.part` as described below. A close failure surfaces through
  `failureOfFs` only when the upload otherwise succeeded; an existing failure is kept. An
  unexpected exception during the upload is reported as `.io "upload failed"`.
- Single-PUT, create, and complete object/multipart failures are returned at the top level:
  `.transport cause` maps to `.cancelled` when the cause is
  `Blob.TransportError.protocol .cancelled`, and to `.transport cause` otherwise.
  `.unsupported`, `.build`, `.sign`, `.decode`, and `.service` map to `.object` with the
  matching `Blob.S3.Object.Failure` constructor. An undecodable multipart response document
  maps to `.object (.build "multipart response document could not be decoded")`, and a
  multipart `.response` detail maps to `.object (.build detail)`; both are bounded static
  phrases.
- Every failed multipart part attempt, after the retry decision and before it is returned,
  wraps its mapped underlying failure once as
  `.part { partNumber, offset, length, failure }` using the planned part's identity and range.
  The underlying failure is the mapped value for that attempt: a local file read failure
  becomes `.part { ..., failure := failureOfFs error }` (`.io` or `.cancelled`), a transport
  cancellation becomes `.part { ..., failure := .cancelled }`, and service, object, transport,
  build, and decode failures preserve their mapped value inside `.part`.

No failure detail interpolates the source path, a URL, an upload identifier, a header value, an
access key, secret key, session token, or signature. Service failures remain the shared
`Blob.S3.Error.Response` with its decoded class, code, and message.

## Known limitations

- An abort failure is discarded in favour of the original part failure; the shared failure type
  cannot carry both.
- Retries are immediate, with no backoff or delay.
- A completion failure is not followed by an abort.
- The single `PUT` route sends one exchange and does not retry; `maxAttempts` applies only to
  multipart part attempts.
- The route does not expose content-type, metadata, precondition, or byte-body options, retry
  via `Blob.Driver`, follow redirects, or add server-side retry. Multipart copy and listing are
  separate lifecycle operations in `Blob.S3.Multipart`.

## Checks

The upload contract suite is its own consumer Lake package under `tests/transfer-leanin-upload`
and runs through the flake from the repository root:

```bash
nix develop path:$PWD -c tests/transfer-leanin-upload/run.sh
```

The script compiles a loopback HTTP/1.1 peer bound only to `127.0.0.1`, builds the contract
executable, and runs it; it prints one `PASS` or `FAIL` line per assertion and exits nonzero on
a mismatch. A silently skipped case is a defect. The suite drives the public `planUpload` and
`uploadFile` boundary from unpinned callers over started-carrier pools built with `Pooled.create`
(each scenario closes its pool with `Pooled.close` before stopping the carriers) and covers a single
streaming `PUT` including a zero-length file, concurrent multipart upload with a retried part and
completion, abort on part failure with the typed part-scoped service failure, and option/plan
refusals before any request (plus an affirmative control), plus a two-worker unpinned multipart
upload with concurrency two over `Pooled.Config{ maxConnections := 1 }`.

The package builds with:

```bash
nix develop path:$PWD -c bash -c 'cd packages/transfer-leanin && lake build'
```

The repository gate (`tests/gate/run.sh`) runs the upload suite; the focused command above runs
it on its own.

See `docs/transfer-leanin.md` for the `Common` file helpers and the shared transfer types, and
`docs/transfer-plan.md` for `Blob.Transfer` options, results, and failures.
