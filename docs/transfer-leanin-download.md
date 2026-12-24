# LeanIn parallel range download

`BlobTransferLeanin.Download` is the LeanIn download module: it fetches one S3-compatible object
through the pooled LeanIn transport (whose default `Pooled.Config.protocol` preference is `.http1`)
and writes it to a local file by concurrent ranged `GET`s. It builds on the range plan and shared
transfer types in `Blob.Transfer`, the positional file helpers in `BlobTransferLeanin.Common`, and
the pooled transport in `BlobTransportLeanin`.

Import the submodule directly; the `BlobTransferLeanin` root module exports only
`BlobTransferLeanin.Common` and does not re-export `Download`:

```lean
import BlobTransferLeanin.Download
import BlobTransportLeanin
```

All public entries live in namespace `Blob.Transfer.Leanin`.

## Public API

### `DownloadRequest`

```lean
structure DownloadRequest where
  client : Blob.Client Blob.Transport.Leanin.PooledM
  object : Blob.S3.ObjectRef
  destination : String
  options : Blob.Transfer.DownloadOptions := {}
  declaredLength : Option Nat := none
  cancel : Option LeanIn.Task.Cancel := none
```

| Field | Meaning |
| --- | --- |
| `client` | The signing `Blob.Client` whose effects run in `Blob.Transport.Leanin.PooledM`. It carries credentials, so `DownloadRequest` derives no `Repr` or `ToString`. |
| `object` | The bucket/key to download. Every `HEAD` and ranged `GET` is signed by the object route before sending. |
| `destination` | Final local path. Writes go to `destination ++ options.temporarySuffix`, which is renamed into place only after every range completes. |
| `options` | `Blob.Transfer.DownloadOptions`: `chunkSize` (default `8 MiB`), `concurrency` (default `4`), and `temporarySuffix` (default `".part"`). |
| `declaredLength` | The object's byte length when the caller already knows it (`some` skips `HEAD`); `none` issues one signed `HEAD` to discover the length. |
| `cancel` | Optional `LeanIn.Task.Cancel`, checked cooperatively between requests and between pieces. |

### `DownloadFailure`

```lean
inductive DownloadFailure where
  | failure (cause : Blob.Transfer.Failure)
  | range (cause : Blob.Transfer.RangeFailure)
deriving Repr
```

- `.failure` is a whole-transfer outcome: option validation, planning, length discovery, input
  length bound, file executor creation, temporary-file open/close, commit rename, or cancellation. The wrapped
  `Blob.Transfer.Failure` is `.options`, `.plan`, `.object`, `.io`, or `.cancelled` for the paths
  described below.
- `.range` scopes a failure to one planned range: `RangeFailure` carries the zero-based `index` in
  the plan, the exact `Plan.Range` (`offset`, `length`), and the inner `Blob.Transfer.Failure`
  (`.object` for an object-route or response-shape refusal, `.transport` for a stream transport
  error, or `.io` mapped through `failureOfFs` for a local write error).

Failure details produced by `download` itself are bounded: they name a failure class, range
numbers, a status code, or a short fixed refusal message, never a file path, credential, header
value, or signed URL. A `.failure (.object cause)` or a `.range` failure carries the object
route's typed `Blob.S3.Object.Failure` unchanged (for example `.service` with the provider's
decoded code and message), and an `.io` failure mapped through `failureOfFs` names only its
`FsError` class and bounded message.

### `download`

```lean
def download
    (pooled : Blob.Transport.Leanin.Pooled)
    (env : FileEnv)
    (request : DownloadRequest) :
    IO (Except DownloadFailure Blob.Transfer.DownloadResult)
```

On success the result is `.ok { bytesWritten := inputLength, rangeCount := plan.ranges.size,
etag := etag }`:

- `bytesWritten` is the input length that was planned and written.
- `rangeCount` is the number of planned ranges (zero for a zero-byte object).
- `etag` is the `ETag` from the `HEAD` response when `declaredLength` is `none`; it is `none`
  when a length was declared.

## Preconditions

`download` creates one private single-worker file executor per call for its file actions and adds
no carrier loop, blocking pool, clock, or transport executor. The caller supplies and owns the
runtime handles, and must satisfy:

- **Unpinned caller and pool.** Call `download` from an unpinned task with a `Pooled` built by
  `Blob.Transport.Leanin.Pooled.create executor config controls` over a caller-owned executor
  whose carriers are started and kept running, and close the `Pooled` with `Pooled.close` from an
  unpinned task before stopping the carriers. The pooled transport selects a worker lane
  round-robin per transport operation and refuses a `PooledM` call made from one of its own
  executor's worker lanes with a typed failure rather than blocking.
- **File environment.** Pass a `FileEnv` carrying a caller-owned `LeanIn.Runtime.BlockingPool` and
  its `LeanIn.Runtime.Hooks`. File actions (`openDownloadTemp`, `writeAllAt`, `close`,
  `commitRename`) run as `FileM` actions on the call's private file executor through
  `LeanIn.Runtime.runWith` with that blocking pool and hooks. Executor creation failure returns
  `.error (.failure (.io "file executor unavailable"))` before the temporary file is opened.
- **Client and clock.** Pass a `Blob.Client Blob.Transport.Leanin.PooledM` configured by the caller.
  The checks use a fixed clock; a real caller supplies its own clock.

## Planning and length discovery

Validation and discovery happen in this order before the temporary file is opened:

1. If `request.cancel` is already set, return `.error (.failure .cancelled)` before any request or
   file effect.
2. `options.validate`: zero `concurrency` or an empty `temporarySuffix` becomes
   `.error (.failure (.options detail))`.
3. A zero `chunkSize` becomes `.error (.failure (.plan .chunkSizeZero))`, using the same rule as
   `planRanges`.
4. Length discovery:
   - `declaredLength := some length`: use `length` directly and issue **no** `HEAD`; the result
     `etag` is `none`. This also lets a caller download without `HEAD` permission and avoids an
     extra round trip.
   - `declaredLength := none`: issue one signed `Blob.S3.Object.headObject` through
     `runPooled`. Its `Metadata.contentLength` supplies the input length and its `ETag` is returned
     in the result. A failed `HEAD` becomes `.error (.failure (.object cause))` (with transport
     cancellation mapped to `.cancelled`), and a `HEAD` response with no usable `Content-Length`
     is refused as `.error (.failure (.object (.build "HEAD response carried no Content-Length")))`
     before any temporary file or range request exists.
5. A cancellation token set during discovery returns `.error (.failure .cancelled)`.
6. An input length above `2^63 - 1` (the `LeanIn.FS.File` extent bound) is refused as
   `.error (.failure (.io "input length exceeds 2^63 - 1"))` before the temporary file is opened.
7. `planRanges inputLength options.chunkSize` splits the input into contiguous, non-overlapping
   ranges in ascending offset order; its only refusal is `.plan .chunkSizeZero`, already caught in
   step 3.
8. `download` creates its private single-worker file executor; creation failure returns
   `.error (.failure (.io "file executor unavailable"))` before the temporary file is opened.

A zero-length object plans an empty range list: no range request is sent, the temporary file is
opened and committed empty, and the result reports `bytesWritten = 0`, `rangeCount = 0`.

## Temporary file and commit

The temporary path is `destination ++ options.temporarySuffix`. It is opened read+write with
create/truncate through `Common.openDownloadTemp`, and all writes use `Common.writeAllAt` at the
absolute offset `range.offset + received`. Bytes are written incrementally as each piece arrives;
the implementation never waits for a whole range and commits only after every range has completed.

- **Success:** after every range completes with exactly its planned length, the handle is closed
  through `LeanIn.FS.File.close` and the temporary path is renamed to `destination` with
  `Common.commitRename` (`LeanIn.FS.rename`). A close or rename failure is a whole-transfer
  `.failure` from `failureOfFs` (`.io detail` for a non-cancellation `FsError`, `.cancelled` when
  the file action reports cancellation); the temporary path is removed best-effort and the
  destination is left unchanged (for example, a directory already at the destination path stays
  intact).
- **Failure or cancellation:** without renaming, every active range stream is closed best-effort,
  the temporary handle is closed best-effort, and the temporary path is removed best-effort with
  `IO.FS.removeFile`; removal errors are ignored and the original typed failure is returned. The
  destination path is never created, replaced, or renamed by a failed download. If removing the
  temporary path itself fails, that file may remain; the destination is still untouched.

## Request and response validation

Each planned range issues a signed `GET` through
`Blob.S3.Object.getObject client object { range := some (offset, offset + length - 1) }`, so the
`Range` header is inclusive (`bytes=<offset>-<offset+length-1>`). The response head is validated
before its body is read:

- `206` must carry a `Content-Range` whose stripped value is exactly
  `bytes <offset>-<offset+length-1>/<inputLength>`; a missing or different value is refused.
- `200` is accepted only when the plan has a single range covering the whole object
  (`offset = 0` and `length = inputLength`), as with a one-range download; `200` for a partial
  range is refused.
- Any other status is refused.
- If a `Content-Length` header is present it must parse and equal the range length; an invalid or
  mismatched value is refused. An omitted `Content-Length` is allowed (for example chunked
  bodies).
- While reading, each `.data` piece is written immediately at `range.offset + received`;
  `.trailers` and empty data pieces are ignored. A piece that would make the received count exceed
  `range.length` is refused, and the body ending before `range.length` bytes is refused.

A `Content-Range` or status/header refusal on an open range closes that stream best-effort and
returns `.range { index, range, failure := .object (.build detail) }`. A non-cancellation
object-route failure on the range `GET` returns `.range` wrapping the object failure; a transport
failure while pulling a piece returns `.range` wrapping `.transport cause`; a local write failure
returns `.range` wrapping the failure mapped through `failureOfFs`, except an `FsError.cancelled`,
which returns whole-transfer `.failure .cancelled`.

## Bounded concurrency and memory

At most `min options.concurrency (max 1 (Pooled.workerCount pooled * Pooled.maxConnections
pooled))` ranged exchanges are open and outstanding at once: the caller's concurrency is capped by
the pooled transport's total per-worker HTTP/1.1 connection capacity so pre-opened ranges cannot
fill every worker's connection pool before any body is read. The implementation fills up to `min
activeRangeLimit remainingRanges` slots by opening each next range in plan order through
`runPooled`, then pulls one piece from the active stream chosen in round-robin order, writes it at
its offset, and removes a range only when its stream ends with the exact planned length; a freed
slot is refilled from the remaining plan immediately.

With the default non-retaining streaming, memory is bounded by the bound on one carrier read: each
active range retains only the single piece most recently pulled plus the piece being written, not
a whole range or the whole object. With `Pooled.Config.retainBody := true`, the engine retains each
open range's response body, bounded by the stream bound (`streamingBodyBound`), so memory can grow
with the active range bodies. The plan itself holds range records only. The checks observe at most
the active-range cap open range exchanges and observe a completed earlier range's bytes in the
temporary file while a later range's body is still gated.

## Cancellation

There are two caller-driven cancellation paths, both returning the whole-transfer result exactly
`.error (.failure .cancelled)` (never a `.range` failure); a file action that reports
`FsError.cancelled` also maps through `failureOfFs` to that same whole-transfer `.failure .cancelled`:

- **Request token.** `request.cancel` is checked before validation, after length discovery, before
  opening each range, before each pull, and after a piece is pulled before it is written. The
  checks set the token before the call, during a gated `HEAD`, and during a gated range body, and
  observe no later request and no destination or temporary file.
- **Transport stop.** The pooled transport honors the caller `Controls.stop` task returned by the
  controls factory supplied to `Pooled.create` and produces `TransportError.protocol .cancelled`,
  which `download` maps to `.failure .cancelled`. A stop that is already signalled (token set or
  join cell resolved) is refused before any buffered request or streaming open sends request bytes.
  For a streamed range, the open's head pull and every `next` pull race the stop task; when stop
  wins, the pooled transport cancels the open `StreamHandle` on its opening worker lane and the
  pull returns `.cancelled`, which `download` reports as `.failure .cancelled` (the checks set the
  stop during a gated range body). Two limits apply to caller stop: an in-flight buffered
  `Client.run` exchange (including a `HEAD` length discovery already dispatched) cannot be
  preempted mid-exchange by caller stop because the client exposes no per-call cancel handle; and
  a stop that fires after `Client.openStream` is entered but before a `StreamHandle` exists cannot
  interrupt the open itself. The request token alone remains cooperative between pieces and opens.

On either path `download` closes all active range streams best-effort, closes the temporary handle
best-effort, removes the temporary path best-effort, never renames, and leaves the destination
untouched.

## Loopback peer assumptions and known limits

The download checks run against a scripted loopback HTTP/1.1 peer bound to `127.0.0.1` on an
ephemeral port (`tests/transfer-leanin-download/peer.c`), with a fixed client clock and
non-production credentials. Each scenario or subcase builds its own `Pooled` over a fresh
started-carrier executor, closes it with `Pooled.close` while carriers still run, and serves
`HEAD` and ranged `GET` modes (exact `Content-Range`, missing `Content-Length`, `200`, wrong
headers, short and long bodies, provider error, the `good8` two-range object, and gated bodies
released by control lines). The peer records parsed request records, open-connection census
counts, `OVER` notices, and closes. Assertions bind parsed records, headers, body bytes, and
files; timeouts are only watchdogs.

Current limits:

- **Strict range framing.** Requiring `206` with an exact `Content-Range` (or a whole-object `200`)
  and an exact body length may refuse non-conforming S3-compatible services. `declaredLength`
  avoids `HEAD` but does not relax range validation.
- **No cross-range consistency check.** No `ETag` or `If-Match` consistency across ranges is
  promised; the result `ETag` comes only from the `HEAD` discovery and is `none` when a length is
  declared.
- **HTTP/1.1 default and configurable retention.** Range bodies use the pooled LeanIn route's
  `.streaming` with `StreamOptions.retainBody := Pooled.Config.retainBody`, which defaults to
  `false`, across the executor's worker lanes, capped by `Pooled.workerCount *
  Pooled.maxConnections`; the default `Pooled.Config.protocol` is `.http1`, so the default is
  non-retaining HTTP/1.1 streaming. Setting `Pooled.Config.retainBody := true` retains each range
  response body, which permits explicit HTTP/2 retaining streaming; explicit `.http2` with the
  default non-retaining setting refuses a stream typed before request bytes. H2 large-body
  non-retaining streaming remains pending upstream follow-up #240; HTTP/1.1 is the large-body
  default.
- **Stop preemption limits.** Caller `Controls.stop` is honored before dispatch and for streaming
  head and `next` pulls, but an in-flight buffered `Client.run` exchange and the interval after
  `Client.openStream` is entered before a `StreamHandle` exists are not preempted by caller stop.
- **Best-effort cleanup.** Temporary-path removal on failure or cancellation ignores removal
  errors, so a temporary file can remain if removal itself fails; the destination is still left
  untouched.

## Pins, build, and checks

`packages/transfer-leanin` requires the root `blob` package at `../..`, `blob-transport-leanin`
from `../transport-leanin`, `sc-http-lean` at tag `v0.28.0`, and `LeanIn` at tag `v0.34.0`.
`lake-manifest.json` is generated by `lake update` in that package and is not hand-edited. The
consumer check package `tests/transfer-leanin-download` requires `blob` from `../..`, `http` at
`v0.28.0`, `transport-leanin` at `v0.28.0` (subdir), `leanin` at `v0.34.0`,
`blob-transport-leanin` from `../../packages/transport-leanin`, and `blob-transfer-leanin` from
`../../packages/transfer-leanin`, and links `-luv -lssl -lcrypto`. The package pins `sc-http-lean`
at tag `v0.28.0` (manifest revision `bf55551a257b6e5f16b24fe1b19098efdf725bb9`, annotated tag
object `d686161ad1564aa7f8488767d2a46011c7b78417`), `LeanIn` at `v0.34.0` (manifest revision
`49e73fd50da0d53ab2f9dbf07b659b24ef84397d`), and `sc_tls` at tag `v0.8.0` (manifest revision
`766d720d0cc55416b634772b192f807265c2e6c2`).

From the repository root, inside the flake:

```bash
nix develop path:$PWD -c bash -c 'cd packages/transfer-leanin && lake build'
nix develop path:$PWD -c packages/transfer-leanin/check/run.sh
nix develop path:$PWD -c tests/transfer-leanin-download/run.sh
```

`tests/transfer-leanin-download/run.sh` compiles the loopback peer, builds and runs the download
contract executable, and prints one `PASS`/`FAIL` line per check, exiting nonzero on a mismatch. It
covers:

- **DL1 — coverage and commit.** A declared-length download over an 11-byte object with `chunkSize
  4` issues exactly the three ranged `GET`s for `(0,3)`, `4-7`, and `8-10` with no `HEAD`, writes
  the object byte-equal to the destination, removes the temporary path, and returns
  `bytesWritten = 11`, `rangeCount = 3`, `etag = none`.
- **DL2 — length discovery.** Omitted length issues exactly one `HEAD`, plans from
  `Content-Length`, returns that `ETag`, and commits; a supplied length issues zero `HEAD`s; a
  `HEAD` without `Content-Length` is refused with `.failure (.object (.build _))`, zero `GET`s,
  and no destination or temporary file.
- **DL3 — range validation.** A single whole-object range accepts `200` with the exact body;
  partial `200`, wrong or missing `Content-Range`, mismatched `Content-Length`, and short or long
  chunked bodies each return `.range` with the exact range index and record, leave no destination
  or temporary file, and never issue a `HEAD`.
- **DL4 — concurrency and incremental writes.** With `concurrency = 2` over four gated ranges, the
  peer observes at most two open connections and never over the cap, with the remaining ranges
  opened as slots free; with `concurrency = 1` over two ranges, the temporary file already holds
  the first range's bytes and the destination is absent while the second range's body is gated.
- **DL5 — whole-transfer refusals, cancellation, and commit failure.** Zero concurrency and zero
  chunk size are refused as `.failure (.options _)` and `.failure (.plan .chunkSizeZero)` with no
  requests or files; a `HEAD` `404` is `.failure (.object (.decode _))` with no `GET`; a pre-set
  token, a token set during a gated `HEAD`, a token set during a gated range, and a wired
  `Controls.stop` all return `.failure .cancelled` with no destination or temporary file; and a
  commit rename that cannot replace an existing destination directory returns `.failure (.io _)`
  while leaving that directory intact and removing the temporary path.
- **DL6 — multi-worker lanes and active-range cap.** Over a two-worker pool
  (`Pooled.Config{ maxConnections := 1 }`), two sequential ranges land on two distinct accept ids
  with one request each; and with `concurrency = 4` over four gated ranges, the active-range cap
  `min 4 (2 * 1) = 2` opens only two ranges before any body is read, then completes all four with
  no peer `OVER`.
