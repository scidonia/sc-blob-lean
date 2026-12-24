# LeanIn parallel range download

`BlobTransferLeanin.Download` is the LeanIn download module: it fetches one S3-compatible object
through the pooled HTTP/1.1 transport and writes it to a local file by concurrent ranged `GET`s.
It builds on the range plan and shared transfer types in `Blob.Transfer`, the positional file
helpers in `BlobTransferLeanin.Common`, and the pooled transport in `BlobTransportLeanin`.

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
  length bound, temporary-file open/close, commit rename, or cancellation. The wrapped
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
def download {cap : Nat}
    (pooled : Blob.Transport.Leanin.Pooled)
    (env : FileEnv)
    (executor : LeanIn.Runtime.Executor cap)
    (lp : LeanIn.Runtime.Io.CarrierLoop)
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

`download` adds no executor, carrier loop, blocking pool, thread, or clock. The caller supplies and
owns all runtime handles, and must satisfy:

- **Owner thread and loop.** Call `download` on the carrier loop's owner thread inside
  `LeanIn.Runtime.withCarrierLoop`, with a `Pooled` created by `Blob.Transport.Leanin.Pooled.create`
  on the same `executor` and `lp`. Pool operations must run on the owner thread; `download` does
  not hide a violated affinity.
- **File environment.** Pass a `FileEnv` carrying a caller-owned `LeanIn.Runtime.BlockingPool` and
  its `LeanIn.Runtime.Hooks`. File actions (`openDownloadTemp`, `writeAllAt`, `close`,
  `commitRename`) are dispatched on the supplied `executor` and `lp` through
  `LeanIn.Runtime.runOn`, with no nested `withCarrierLoop` and no second loop.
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

At most `options.concurrency` ranged exchanges are open and outstanding at once. The implementation
fills up to `min options.concurrency remainingRanges` slots by opening each next range in plan
order, then pulls one piece from the active stream chosen in round-robin order, writes it at its
offset, and removes a range only when its stream ends with the exact planned length; a freed slot
is refilled from the remaining plan immediately.

Memory is bounded by the bound on one carrier read: each active range retains only the single
piece most recently pulled plus the piece being written, not a whole range or the whole object. The
plan itself holds range records only. The checks observe at most `concurrency` open range
exchanges and observe a completed earlier range's bytes in the temporary file while a later range's
body is still gated.

## Cancellation

There are two caller-driven cancellation paths, both returning the whole-transfer result exactly
`.error (.failure .cancelled)` (never a `.range` failure); a file action that reports
`FsError.cancelled` also maps through `failureOfFs` to that same whole-transfer `.failure .cancelled`:

- **Request token.** `request.cancel` is checked before validation, after length discovery, before
  opening each range, before each pull, and after a piece is pulled before it is written. The
  checks set the token before the call, during a gated `HEAD`, and during a gated range body, and
  observe no later request and no destination or temporary file.
- **Transport stop.** When the caller's `Controls.stop` token is wired into the `Pooled` controls
  and set, the transport produces `TransportError.protocol .cancelled`, which `download` maps to
  `.failure .cancelled` for both an open range and a pull. Cancelling a read blocked in the carrier
  requires this wired stop token; the request token alone is cooperative between pieces and opens.

On either path `download` closes all active range streams best-effort, closes the temporary handle
best-effort, removes the temporary path best-effort, never renames, and leaves the destination
untouched.

## Loopback peer assumptions and known limits

The download checks run against a scripted loopback HTTP/1.1 peer bound to `127.0.0.1` on an
ephemeral port (`tests/transfer-leanin-download/peer.c`), with a fixed client clock and
non-production credentials. The peer answers each request head promptly on its own connection so
opening `concurrency` streams never deadlocks, serves `HEAD` and ranged `GET` modes (exact
`Content-Range`, missing `Content-Length`, `200`, wrong headers, short and long bodies, provider
error, and gated bodies released by control lines), and records parsed request records, open
connection counts, and closes. Assertions bind parsed records, headers, body bytes, and files;
timeouts are only watchdogs.

Current limits:

- **Strict range framing.** Requiring `206` with an exact `Content-Range` (or a whole-object `200`)
  and an exact body length may refuse non-conforming S3-compatible services. `declaredLength`
  avoids `HEAD` but does not relax range validation.
- **No cross-range consistency check.** No `ETag` or `If-Match` consistency across ranges is
  promised; the result `ETag` comes only from the `HEAD` discovery and is `none` when a length is
  declared.
- **Single owner lane.** The implementation uses multiple open HTTP/1.1 streams serviced by the
  carrier loop on the owner lane; it does not use multi-worker non-retaining HTTP/1.1 streaming,
  which is tracked upstream as `sc-http-lean` issue #237.
- **Best-effort cleanup.** Temporary-path removal on failure or cancellation ignores removal
  errors, so a temporary file can remain if removal itself fails; the destination is still left
  untouched.

## Pins, build, and checks

`packages/transfer-leanin` requires the root `blob` package at `../..`, `blob-transport-leanin`
from `../transport-leanin`, `sc-http-lean` at tag `v0.27.0`, and `LeanIn` at tag `v0.34.0`.
`lake-manifest.json` is generated by `lake update` in that package and is not hand-edited. The
consumer check package `tests/transfer-leanin-download` requires `blob` from `../..`, `http` at
`v0.27.0`, `transport-leanin` at `v0.27.0` (subdir), `leanin` at `v0.34.0`,
`blob-transport-leanin` from `../../packages/transport-leanin`, and `blob-transfer-leanin` from
`../../packages/transfer-leanin`, and links `-luv -lssl -lcrypto`.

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
