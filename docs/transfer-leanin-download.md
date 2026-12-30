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
    (request : DownloadRequest)
    (observer : Blob.Telemetry.Observer := {}) :
    IO (Except DownloadFailure Blob.Transfer.DownloadResult)
```

The trailing `observer` defaults to the inert `{}`, so a three-argument call is unchanged; see
"Transfer telemetry" below.

On success the result is `.ok { bytesWritten := inputLength, rangeCount := plan.ranges.size,
etag := etag }`:

- `bytesWritten` is the input length that was planned and written.
- `rangeCount` is the number of planned ranges (zero for a zero-byte object).
- `etag` is the `ETag` from the `HEAD` response when `declaredLength` is `none`; it is `none`
  when a length was declared.

## Transfer telemetry

`download` accepts a trailing defaulted `(observer : Blob.Telemetry.Observer := {})`. The seam is
documented in `docs/transfer-leanin.md`; every record carries only bounded values (numbers, bounded
constructors, counts, a trace context, and a logical destination role), never a URL, path, object
key, header, credential, token, or free-form provider text.

When `Blob.Telemetry.Observer.isInert observer` is `true` (the default), `download` allocates no
trace or byte/range counters, emits no callback, sets no HTTP parent through
`Pooled.withParent`, and leaves the request sequence, file writes, result, and failures unchanged.
When the observer is non-inert, `download` reads the configured destination role with
`Pooled.destinationRole` and allocates one process-wide monotone transfer trace and root span from
a mutex-protected counter (no clock, socket, or randomness; nonzero lowercase hexadecimal ids) and
one attempt span per opened range under the same trace id:

- `onTransferStart : TransferStart → IO Unit` fires once at entry, before option validation and
  length discovery, with `direction := .download`, the root `trace`, and the configured
  `destinationRole` (the planned total-byte and range counts are not yet known and stay `none`).
- Per planned range, the range `GET` is opened with `pooled.withParent (some attemptTrace)` so the
  range's HTTP client lifecycle records a `parent` equal to the attempt span, and the transfer
  attempt span carries the same trace id as the root. Each opened range produces exactly one
  `AttemptObservation` through `onAttempt` with `kind := .range index` (zero-based plan index),
  `attempt := 1`, the planned `offset` and `length`, the bounded `outcome`, `bytes := {
  responseBytes := received }`, the attempt `trace`, and `destinationRole`. A successful range
  records `bytes` equal to the range length; a failed or cancelled range records the response
  bytes received so far and the mapped failure kind. `onAttempt` fires for a range on open,
  head-validation, stream, write, or cancellation failure, including ranges still active when the
  transfer fails.
- Each accepted non-empty response body piece emits a `PayloadObservation` through `onPayload`
  with `kind := .range index`, `attempt := 1`, `direction := .response`, the piece's byte count,
  the attempt `trace`, and `destinationRole`. Trailer and empty pieces emit none.
- `onTransferComplete : TransferComplete → IO Unit` fires once on every exit path after start
  (including validation, planning, length-discovery, open, write, close, commit, and cancellation
  failures), with `direction := .download`, the bounded `outcome`, the summed
  `bytes := { responseBytes := total }`, `rangeCount` of the planned ranges (`0` when validation
  or length discovery fails before planning succeeds), `retries := 0`, the
  root `trace`, and `destinationRole`.
- The length-discovery `HEAD` (when `declaredLength` is `none`) is a transport operation rather
  than a range attempt; it runs through `pooled.withParent (some rootTrace)` so its HTTP records
  parent to the transfer root span.

Failure kinds are bounded: `.options` for option refusals, `.plan` for range-plan refusals,
`.io` for file or extent failures, `.cancelled` for cancellation (including transport
`.protocol .cancelled`), `.transport` for a range-body stream transport failure, `.service`
(nullary) for an object service failure, `.object` for other object-route failures (including a
transport failure while opening a range or a length-discovery `HEAD`). `.other` is part of the
vocabulary but the current failure mapping produces none. A whole-transfer failure and a `.range`
failure both map through the same vocabulary; range
identity stays in the per-range `AttemptObservation` and in the returned `DownloadFailure`.

The pooled download route is the only download route that carries `Blob.Telemetry`; the async
LeanIn transport route keeps its own transport telemetry, and no async download API exists.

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
absolute offset where the batch begins. Received pieces are buffered per active range and written
in bounded batches: a range accumulates pending pieces up to an internal 256 KiB (`262144`-byte)
threshold, flushes the pending batch in one `Common.writeAllAt` call at
`range.offset + (received - pendingBytes)` when appending a piece would carry it past the
threshold, and writes a piece of 256 KiB or more directly at `range.offset + received` after
flushing any pending batch. Remaining pending bytes are flushed when the range completes and
before commit; the implementation commits only after every range has completed with its planned
length and its pending bytes are flushed.

- **Success:** after every range completes with exactly its planned length, the handle is closed
  through `LeanIn.FS.File.close` and the temporary path is renamed to `destination` with
  `Common.commitRename` (`LeanIn.FS.rename`). A close or rename failure is a whole-transfer
  `.failure` from `failureOfFs` (`.io detail` for a non-cancellation `FsError`, `.cancelled` when
  the file action reports cancellation); the temporary path is removed best-effort and the
  destination is left unchanged (for example, a directory already at the destination path stays
  intact).
- **Failure or cancellation:** without renaming, any pending buffered bytes are discarded
  unflushed, every active range stream is closed best-effort, the temporary handle is closed
  best-effort, and the temporary path is removed best-effort with `IO.FS.removeFile`; removal
  errors are ignored and the original typed failure is returned. The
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
- While reading, each `.data` piece is accepted into the range's pending buffer, or written
  directly at `range.offset + received` when it is at least 256 KiB; `.trailers` and empty data
  pieces are ignored. A piece that would make the received count exceed `range.length` is refused,
  and the body ending before `range.length` bytes is refused.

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
`runPooled`, then pulls one piece from the active stream chosen in round-robin order, accepts it
into that range's pending buffer (flushing in bounded batches as described above), and removes a
range only when its stream ends with the exact planned length and its pending bytes are flushed; a
freed slot is refilled from the remaining plan immediately.

With the default non-retaining streaming, each active range holds at most 256 KiB of pending
buffered bytes plus the single received piece in flight, so buffered memory is bounded by
`activeRangeLimit * 256 KiB` plus one in-flight piece, not a whole range or the whole object. With
`Pooled.Config.retainBody := true`, the engine retains each open range's response body, bounded by
the stream bound (`streamingBodyBound`), so memory can grow with the active range bodies. The plan
itself holds range records only. The checks observe at most the active-range cap open range
exchanges and observe a completed earlier range's bytes in the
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

On either path `download` discards any pending buffered bytes unflushed, closes all active range
streams best-effort, closes the temporary handle best-effort, removes the temporary path
best-effort, never renames, and leaves the destination untouched.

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
  `false`, and `StreamOptions.coalesceChunkSize := Pooled.Config.coalesceChunkSize`, which
  defaults to `none` (disabled), across the executor's worker lanes, capped by `Pooled.workerCount *
  Pooled.maxConnections`; the default `Pooled.Config.protocol` is `.http1`, so the default is
  non-retaining HTTP/1.1 streaming. Setting `Pooled.Config.retainBody := true` retains each range
  response body; explicit `.http2` serves both retaining and non-retaining streaming. Setting
  `Pooled.Config.coalesceChunkSize := some n` opts into HTTP/2 DATA coalescing up to `n` octets
  before delivery; HTTP/1.1 streaming ignores it.
  `.negotiate` selects cleartext h2c on `http` and TLS ALPN negotiation on `https`; HTTP/1.1
  remains the default.
- **Stop preemption limits.** Caller `Controls.stop` is honored before dispatch and for streaming
  head and `next` pulls, but an in-flight buffered `Client.run` exchange and the interval after
  `Client.openStream` is entered before a `StreamHandle` exists are not preempted by caller stop.
- **Best-effort cleanup.** Temporary-path removal on failure or cancellation ignores removal
  errors, so a temporary file can remain if removal itself fails; the destination is still left
  untouched.

## Pins, build, and checks

`packages/transfer-leanin` requires the root `blob` package at `../..`, `blob-transport-leanin`
from `../transport-leanin`, `sc-http-lean` at tag `v0.36.0`, and `LeanIn` at tag `v0.36.0`.
`lake-manifest.json` is generated by `lake update` in that package and is not hand-edited. The
consumer check package `tests/transfer-leanin-download` requires `blob` from `../..`, `http` at
`v0.36.0`, `transport-leanin` at `v0.36.0` (subdir), `leanin` at `v0.36.0`,
`blob-transport-leanin` from `../../packages/transport-leanin`, and `blob-transfer-leanin` from
`../../packages/transfer-leanin`, and links `-luv -lssl -lcrypto`. The package pins `sc-http-lean`
at tag `v0.36.0` (manifest revision `fa1034d25435b1f7f0cae1ead1d8fc0f149908b0`, annotated tag
object `2b4cad14c54c363a599429e3ad9f8c34c8ca9c3c`), `LeanIn` at `v0.36.0` (manifest revision
`02b5feb520ee03e2a33eef7cb38591c84be6e70a`), and `sc_tls` at tag `v0.9.0` (manifest revision
`d6496a88f9a08288b9fb418a40144095175deb86`, annotated tag object
`784ccd30a9c99d6d81b90dce89d148e4ee5d7503`).

From the repository root, inside the flake:

```bash
nix develop path:$PWD -c bash -c 'cd packages/transfer-leanin && lake build'
nix develop path:$PWD -c packages/transfer-leanin/check/run.sh
nix develop path:$PWD -c tests/transfer-leanin-download/run.sh
```

`tests/transfer-leanin-download/run.sh` compiles the loopback peer, builds and runs the download
contract executable (`DownloadContract.lean`, 245 checks), the transfer seam contract executable
(`SeamContract.lean`, TS1–TS4, 216 checks), and the download telemetry contract executable
(`DownloadTelemetryContract.lean`, DLT1–DLT5, 1080 checks), and then runs the DL7 write-count check
through `tests/transfer-leanin-download/write-count.sh`; each executable prints one `PASS`/`FAIL`
line per check, exiting nonzero on a mismatch. The seam contract (`Seam.contract.md`) checks that
`Blob.Telemetry` is runtime-agnostic with an inert default, and that `Pooled.withParent` and
`Pooled.destinationRole` read defaults, forward explicit parents, and carry the configured role
without changing wire requests. The download contract covers:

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
- **DL7 — write-count contract.** A separate single-download consumer program
  (`WriteCountContract.lean`, built as `blob-transfer-leanin-download-write-count`) runs one
  download per process from a fresh temporary directory under `strace -f -e trace=pwrite64 -y`,
  with `-y` naming the exact temporary path on each trace line. A short 4-byte chunked body for an
  8-byte declared-length range fails with `.range` and produces zero `pwrite64` calls naming the
  temporary path (a below-threshold piece writes nothing before the range fails), while the
  `good8` control writes the temporary path at least once; `write-count.sh` asserts 0 and at least
  1 respectively.

The download telemetry contract (`DownloadTelemetry.contract.md`) covers:

- **DLT1–DLT5 — transfer telemetry.** DLT1 checks the inert default (no callbacks, byte-identical
  result and file, and the HTTP observer's `parent` remains `none`). DLT2 checks start/complete
  ordering, success outcomes and bytes, and failure outcomes and mapped kinds on `good11`/`good8`
  and a failure mode. DLT3 checks per-range attempts and payload observations on `good11`/`good8`
  and on a failing range (`dl3-6`: the first range succeeds and a later range fails, giving the
  terminal failure outcome) with the range attempt and payload byte relations. DLT4 checks that
  transfer records are bounded and redacted with same-run affirmative marker controls. DLT5 checks
  the parent chain (attempt span parents the range HTTP client lifecycle, `HEAD` parents to the
  root) and that the configured `Pooled.Config.destinationRole` reaches both the transfer records
  and the HTTP lifecycle records when both observers are configured.

DL1–DL6 above and DL7 above are the existing download contract checks; their scenarios remain in
the suite. See `tests/transfer-leanin-download/Download.contract.md`, `Seam.contract.md`, and
`DownloadTelemetry.contract.md` for the exact scenario definitions and records.

`tests/transfer-leanin-download/measure-loopback.sh` records paired loopback write-count and
throughput rows for the LeanIn download route against a loopback RustFS server; see the section
below.

## Measured loopback write counts and throughput

`measure-loopback.sh` builds the existing `tests/benchmark` LeanIn download executable for the
current tree and, with `--base <revision>`, for an isolated `git archive` copy of that revision
(reusing local pinned dependency checkouts when available). It starts the locked nixpkgs RustFS
package on loopback only (`127.0.0.1`) with temporary data and non-production credentials, then runs
`http1` and `http2` with `retain=false`, `16 MiB` object, `8 MiB` chunk size, `4` concurrency and
`3` benchmark iterations for both revisions in one session. For each revision and protocol it
records `writes` (number of `pwrite64` syscalls naming the downloaded temporary path, observed with
`strace -f -e trace=pwrite64 -y` over one benchmark iteration) and `wall_ms` and
`throughput_mib_s` from a separate untraced run.

Clean-tree measurement on the committed batched-write change, run from the repository root in the
flake:

```bash
nix develop path:$PWD -c tests/transfer-leanin-download/measure-loopback.sh --base 08510d76746e532b13625c4868c6be724410ea70
```

Exit status 0. Observed rows (`retain=false`, `bytes=16777216`):

| Revision | Protocol | Writes | Wall ms | Throughput MiB/s |
| --- | --- | --- | --- | --- |
| `08510d76746e532b13625c4868c6be724410ea70` (base, per-piece writes) | HTTP/1.1 | 258 | 4112.534 | 11.671 |
| `08510d76746e532b13625c4868c6be724410ea70` (base, per-piece writes) | HTTP/2 | 2194 | 33945.534 | 1.414 |
| `dca80f4347e589a96eb4b198183f60eae9a25c5f` (batched writes) | HTTP/1.1 | 66 | 1199.440 | 40.018 |
| `dca80f4347e589a96eb4b198183f60eae9a25c5f` (batched writes) | HTTP/2 | 66 | 4247.657 | 11.300 |

Limits of these rows: single-host loopback only, so no network or provider storage is exercised and
no provider performance claim follows; write counts come from a traced one-iteration process while
throughput comes from a separate untraced three-iteration run; transport piece framing and
HTTP/1.1 write counts can vary between runs; the base HTTP/2 loopback row is an outlier-dominated
single measurement and is recorded as observed. These rows make no claim about HTTP/2 DATA
coalescing, which is a separate transport option and is not enabled by the download route.
