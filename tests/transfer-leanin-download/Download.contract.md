# LeanIn download loopback contracts

These contracts state what a downstream caller observes at the public boundary of
`Blob.Transfer.Leanin.download`. The caller imports `BlobTransferLeanin.Download` and
`BlobTransportLeanin`, builds one `Pooled` with `Blob.Transport.Leanin.Pooled.create executor
config controls` over a fresh executor whose carriers are started for every worker
(`LeanIn.Runtime.startCarriersFrom executor 0 (LeanIn.Sched.Executor.workerCount executor)`), and
invokes `download pooled env request` in `IO` from the unpinned caller, with a caller-owned
`FileEnv` (`BlockingPool` and `Hooks`) and a fixed-clock `Blob.Client PooledM`; no carrier loop or
owner-thread driving is used. Each scenario or independent subcase closes its pool with
`Pooled.close` while the carriers still run, then stops and joins the carriers and shuts down the
blocking pool, peer, and temporary directory.

Each case runs against a fresh scripted loopback peer (`peer.c`) bound only to `127.0.0.1` on an
ephemeral port, with a fresh temporary destination directory. The peer reports structured records
on standard output — `PORT <port>`, `REQUEST <acceptId> <ordinal> <method> <path> <range>` (the
range field is `-` when absent, otherwise the exact `Range` header value), `CLOSED <acceptId>`,
`CENSUS <open> <maxOpen> <requested> <over>`, and `OVER <acceptId> <reason>` — and ends on a
`QUIT` line on its standard input. The consumer binds parsed accept ids, ordinals, method, path,
Range pairs, census counts, and file bytes by parsing these records rather than matching tokens in
concatenated text. The peer's records are the mock; no model, clock, or public network is
involved, and no assertion depends on elapsed time. The package pins `sc-http-lean` at `v0.30.0`
(manifest revision `03b56b41dd8a80ef58566ed564f51e43c2d3ef3d`, annotated tag object
`01b9ff80e9dc85755c6ed035df37d6139c906bf0`), LeanIn at `v0.34.1` (manifest revision
`8fd028ee28d00368e40c2fcfad1c31258f4ef099`), and `sc_tls` at `v0.9.0` (manifest revision
`d6496a88f9a08288b9fb418a40144095175deb86`, annotated tag object
`784ccd30a9c99d6d81b90dce89d148e4ee5d7503`).

The check (`DownloadContract.lean`, built and executed by `run.sh`) prints one `PASS` or `FAIL`
line per assertion and exits nonzero on any mismatch; a case that silently skips is a defect.

DL7 is checked by a separate single-download consumer program (`WriteCountContract.lean`, built as
`blob-transfer-leanin-download-write-count`) that runs one download per process from a fresh
temporary directory and is observed under `strace -f -e trace=pwrite64 -y` by `write-count.sh`,
which `run.sh` invokes with the already-compiled loopback peer after `DownloadContract.lean` exits
0. The `pwrite64` trace lines name the exact temporary path through `-y` descriptor decoration,
and the short-body case and `good8` control each bind their write count to their own exact
temporary path.

## Base revision observation

Observed at base revision `130e5a08497b0a663b7fd21a51483fa2cdf81403`.

The base tree already carries the download boundary and an old pooled route. The old
`packages/transfer-leanin/BlobTransferLeanin/Download.lean` declares the five-argument
`download` with file actions dispatched through `LeanIn.Runtime.runOn`:

```
$ git grep -n 'def download' 130e5a08497b0a663b7fd21a51483fa2cdf81403 -- packages/transfer-leanin/BlobTransferLeanin/Download.lean
130e5a08497b0a663b7fd21a51483fa2cdf81403:packages/transfer-leanin/BlobTransferLeanin/Download.lean:220:private partial def downloadRanges {cap : Nat}
130e5a08497b0a663b7fd21a51483fa2cdf81403:packages/transfer-leanin/BlobTransferLeanin/Download.lean:303:def download {cap : Nat}
exit 0
```

The old `pooled` transport is supplied by `Pooled.create`/`Pooled.createShared` over the pinned
`Http.Session.Pool` route; the base `Pooled.lean` declares:

```
$ git grep -n -E 'def create|def createShared|def sweep' 130e5a08497b0a663b7fd21a51483fa2cdf81403 -- packages/transport-leanin/BlobTransportLeanin/Pooled.lean
130e5a08497b0a663b7fd21a51483fa2cdf81403:packages/transport-leanin/BlobTransportLeanin/Pooled.lean:76:def create {cap : Nat}
130e5a08497b0a663b7fd21a51483fa2cdf81403:packages/transport-leanin/BlobTransportLeanin/Pooled.lean:89:def createShared {cap : Nat}
130e5a08497b0a663b7fd21a51483fa2cdf81403:packages/transport-leanin/BlobTransportLeanin/Pooled.lean:99:def sweep (pooled : Pooled) : IO Unit :=
exit 0
```

The base old-API download suite was exercised at this revision in an isolated git-archive copy;
it exited 0 with `214 checks passed`, including `PASS DL1 result.bytesWritten` and
`PASS DL5.8 Range pair set`.

That suite covers DL1–DL5 over the old `Pooled.create` route under `withCarrierLoop` and the old
five-argument `download pooled env executor lp request`.

The current scenario bytes call the new `Pooled.Config`/`Pooled.create`/`Pooled.close` shape and
the three-argument `download pooled env request` from a started-carrier pool; compiling them
against this base fails on the absent new API and the changed signature, observed output:

```
error: DownloadContract.lean:272:22: Application type mismatch: The argument
error: DownloadContract.lean:280:11: Unknown constant `Blob.Transport.Leanin.Pooled.Config`
error: DownloadContract.lean:305:30: Application type mismatch: The argument
error: DownloadContract.lean:306:10: Invalid dotted identifier notation: The expected type of `.error` could not be determined
error: DownloadContract.lean:694:30: Application type mismatch: The argument
error: DownloadContract.lean:991:30: Application type mismatch: The argument
error: build failed
exit 1
```

That compile failure is prerequisite absence evidence for the migrated API, not an assertion
failure; no runtime assertion is reached at the base for the migrated bytes.

Base observations per scenario:

- DL1–DL5 are outcomes the old-API transfer suite exercises and passes at base (214 checks, exit
  0). The migrated bytes fail compile at base on `Pooled.Config`/the new `Pooled.create` signature
  and the three-argument `download`, so each is `prerequisite-blocked`; their green result on the
  current bytes preserves the old-route outcome and is distinguished by the base old-suite pass
  and the base compile gap.
- DL6 is changed behaviour at the existing `download` boundary: two-worker lane spread for
  sequential ranges and an active-range cap derived from worker count and per-worker
  `maxConnections`. An isolated base-revision check over the old public API — a two-worker
  executor, `withCarrierLoop`, `Pooled.create poolConfig leaninConfig executor lp liveControls`
  with `poolConfig := { maxIdlePerOrigin := 1, now := pure 0 }`, and the old five-argument
  `download` — exited 1 with its own assertions failing (`11 of 28 checks failed`):

  ```
  PASS DL6.1 Range pair set
  FAIL DL6.1 two distinct accept ids: expected 2, got 1
  FAIL DL6.1 each accept carries exactly one GET /bucket/key at ordinal 1: the condition was false
  FAIL DL6.2 result is ok: Blob.Transfer.Leanin.DownloadFailure.range
    { index := 2,
      range := { offset := 8, length := 4 },
      failure := Blob.Transfer.Failure.object
                   (Blob.S3.Object.Failure.transport
                     (Blob.TransportError.protocol (Http.Engine.Failure.wire (Http.Wire.WireError.headIncomplete)))) }
  FAIL DL6.2 request count is 4: expected 4, got 2
  FAIL DL6.2 Range pair set: expected [(0, 3), (4, 7), (8, 11), (12, 15)], got [(0, 3), (4, 7)]
  FAIL DL6.2 no OVER records: expected 0, got 1
  FAIL DL6.2 first census (openCount,maxOpen,requested,overCount): expected { openCount := 2, maxOpen := 2, requested := 2, overCount := 0 }, got { openCount := 0, maxOpen := 2, requested := 2, overCount := 1 }
  FAIL DL6.2 final census requested: expected 4, got 2
  FAIL DL6.2 final census overCount: expected 0, got 1
  11 of 28 checks failed
  exit 1
  ```

  DL6.1 observed the old route pinning worker 0 and reusing one idle carrier for both sequential
  ranges: one accept id carried both requests instead of two distinct accept ids. DL6.2 observed
  the old route opening ranges beyond the peer connection cap: the peer emitted one `OVER`, the
  old download returned a typed range failure for range index 2 (`offset := 8`, `length := 4`)
  with an HTTP/1.1 head-incomplete wire failure, and the peer recorded two requests rather than
  four. No `new surface` claim applies: the download boundary exists at base under the old API.

## Scenarios

### DL1 — a declared-length download writes every planned range at its offset and commits by rename

- **Actor:** a downstream caller importing `BlobTransferLeanin.Download` and `BlobTransportLeanin`,
  building one `Pooled` over a fresh one-worker started-carrier executor with default
  `Pooled.Config` (`protocol := .http1`, `maxConnections := 1`), and invoking
  `Blob.Transfer.Leanin.download pooled env request` in `IO` from the unpinned caller with a
  caller-owned `FileEnv` and a fixed-clock `Blob.Client PooledM`.
- **Boundary:** public `Blob.Transfer.Leanin.download` in `IO` (three-argument signature);
  loopback TCP peer on `127.0.0.1`; a temporary directory destination.
- **Given:** one fresh peer serving the 11-byte object `hello world`; bucket `bucket`, key `key`;
  destination `<tmp>/object.bin`; options `{ chunkSize := 4, concurrency := 1, temporarySuffix :=
  ".part" }`; `declaredLength := some 11`; no cancel token. The peer answers any ranged `GET`
  with `206`, exact `Content-Range: bytes <start>-<end>/11`, `Content-Length`, and exactly the
  requested object bytes.
- **When:** the caller invokes `download pooled env request` once.
- **Then:** the result is `.ok result` with `result.bytesWritten = 11`, `result.rangeCount = 3`,
  and `result.etag = none`; the destination file exists and its bytes equal `hello world`; the
  temporary path `<tmp>/object.bin.part` does not exist; the peer's parsed `REQUEST` records
  contain exactly three `GET` requests for path `/bucket/key`, each with a parsed `Range` header
  binding a numeric `(start,end)` pair, and the set of pairs is exactly `{(0,3), (4,7), (8,10)}`
  (the set is compared as parsed Range pairs; no order among the three ranges is asserted);
  no `HEAD` request was recorded.
- **Why:** the download splits the declared length by the shared plan, writes each range at its
  offset, and commits the completed temporary file into place without a `HEAD`.
- **Reachability:** `prerequisite-blocked`; base old suite passed (DL1 among 214 checks), current
  bytes fail compile on the absent new API and signature at base.
- **Mock shape:** scripted loopback `peer.c` in `good11` mode; parsed `PORT`/`REQUEST`/`CLOSED`
  records; no model, clock, or public network.
- **Paths:** `tests/transfer-leanin-download/Download.contract.md`,
  `tests/transfer-leanin-download/DownloadContract.lean`,
  `tests/transfer-leanin-download/peer.c`, `tests/transfer-leanin-download/run.sh`,
  `tests/transfer-leanin-download/lakefile.lean`, `tests/transfer-leanin-download/lean-toolchain`.
- **Focused command:**
```bash
nix develop path:$PWD -c tests/transfer-leanin-download/run.sh
```

### DL2 — omitted length uses one signed HEAD; supplied length issues no HEAD; missing Content-Length is refused before any file

- **Actor:** the same downstream caller, with one fresh one-worker started-carrier default `Pooled`
  and fresh peer and temporary directory per independent subcase, invoking `download pooled env
  request` from the unpinned caller.
- **Boundary:** public `Blob.Transfer.Leanin.download` in `IO`; loopback peer `HEAD` and `GET`
  records; destination and temporary paths in a fresh temporary directory.
- **Given / When / Then:** three independent fresh setups (each its own peer, executor, pool, and
  temporary directory), one download action per setup:
  1. **Omitted length.** Peer `HEAD /bucket/key` answers `200` with `Content-Length: 11` and
     `ETag: "etag-a"` and no body; ranged `GET`s serve the `hello world` object as in DL1.
     Request `declaredLength := none`, `chunkSize := 4`, `concurrency := 1`, destination
     `<tmp>/object.bin`. After one `download` call: the result is `.ok` with `bytesWritten = 11`,
     `rangeCount = 3`, `etag = some "\"etag-a\""`; destination bytes equal `hello world`; the
     temporary path is absent; the peer recorded exactly one `HEAD` request for `/bucket/key`
     with no Range header and three `GET` requests whose parsed Range pairs are exactly
     `{(0,3), (4,7), (8,10)}`.
  2. **Supplied length.** The same peer and object; request `declaredLength := some 11`,
     `chunkSize := 4`, `concurrency := 1`, destination `<tmp>/object.bin`. After one `download`
     call: the result is `.ok` with `bytesWritten = 11`, `rangeCount = 3`, `etag = none`;
     destination bytes equal `hello world`; the temporary path is absent; the peer recorded zero
     `HEAD` requests and three `GET` requests with the same range-pair set.
  3. **Missing Content-Length.** Fresh peer answers `HEAD /bucket/key` with `200`, `ETag`, and no
     `Content-Length` header (and no body); its `GET` handler answers `500` and is recorded if
     reached. Request `declaredLength := none`, `chunkSize := 4`, `concurrency := 1`,
     destination `<tmp>/object.bin`. After one `download` call: the result matches `.error
     (.failure (.object (.build _)))` (constructor matched, not detail prose); the destination
     path and the temporary path `<tmp>/object.bin.part` both do not exist; the peer recorded
     exactly one `HEAD` request and zero `GET` requests.
- **Why:** length discovery is explicit and bounded: a caller-supplied length avoids `HEAD`, an
  omitted length gets it from one signed `HEAD` including the ETag, and an unusable `HEAD` is
  refused before any temporary file or range request.
- **Reachability:** `prerequisite-blocked`; base old suite passed (DL2 among 214 checks), current
  bytes fail compile at base on the absent new API and signature.
- **Mock shape:** scripted loopback `peer.c` in `good11` and `head-no-length11` modes; peer `HEAD`
  responses configure `Content-Length` and `ETag` per case and log `REQUEST ... HEAD ...`
  separately from `GET`; no model, clock, or public network.
- **Paths:** same suite files.
- **Focused command:** same as DL1.

### DL3 — range responses that do not match the planned range fail typed with RangeFailure and leave no destination or temporary file

- **Actor:** the same downstream caller, with one fresh one-worker started-carrier default `Pooled`
  per independent subcase, invoking `download pooled env request` from the unpinned caller.
- **Boundary:** public `Blob.Transfer.Leanin.download` in `IO`; loopback peer range responses;
  destination and temporary paths in a fresh temporary directory.
- **Given / When / Then:** independent fresh setups (each own peer, executor, pool, and temporary
  directory), one `download` call per setup, object `abcdefgh` (8 bytes), `declaredLength := some
  8`, `chunkSize := 4`, `concurrency := 1` (ranges `{0,4}` and `{4,4}`), destination
  `<tmp>/object.bin`, temporary suffix `".part"`. The peer serves range 0 correctly (`206`,
  `Content-Range: bytes 0-3/8`) and misbehaves on range 1 unless noted:
  1. **Positive control — `200` for a single whole-object range.** Request `declaredLength := some
     4`, `chunkSize := 4` (one range `{0,4}`); peer answers `200`, `Content-Length: 4`, body
     `abcd`, no `Content-Range`. The result is `.ok` with `bytesWritten = 4`, `rangeCount = 1`,
     `etag = none`; destination bytes equal `abcd`; the temporary path is absent; one `GET`
     request carries `Range: bytes=0-3` and no `HEAD` is recorded.
  2. **`200` for a partial range.** Range 1 is answered `200` with body `efgh` (no
     `Content-Range`). The result matches `.error (.range rf)` with `rf.index = 1`, `rf.range =
     {offset := 4, length := 4}`, and `rf.failure` matching `.object (.build _)`; destination and
     temporary path are absent.
  3. **`206` with a wrong `Content-Range`.** Range 1 is answered `206` with `Content-Range: bytes
     0-3/8`, `Content-Length: 4`, body `efgh`. The same `.range` shape (`index = 1`, `range =
     {4,4}`, `.object (.build _)`); destination and temporary path are absent.
  4. **`206` with no `Content-Range`.** Range 1 is answered `206` with `Content-Length: 4`, body
     `efgh`, no `Content-Range`. The same `.range` shape; destination and temporary path are
     absent.
  5. **`206` with a mismatched `Content-Length`.** Range 1 is answered `206` with `Content-Range:
     bytes 4-7/8`, `Content-Length: 3`, body `efg`. The same `.range` shape; destination and
     temporary path are absent.
  6. **`206` with a short chunked body.** Range 1 is answered `206` with `Content-Range: bytes
     4-7/8` and `Transfer-Encoding: chunked`, body only `ef` (2 of 4 bytes) then end. The same
     `.range` shape; destination and temporary path are absent.
  7. **`206` with a long chunked body.** Range 1 is answered `206` with `Content-Range: bytes
     4-7/8` and `Transfer-Encoding: chunked`, body `efghij` (6 bytes for a 4-byte range). The same
     `.range` shape; destination and temporary path are absent.
  In every refused case the peer recorded no `HEAD` request, the parsed Range headers bind both
  requested ranges `{(0,3), (4,7)}`, the destination path is not created or replaced, and the
  temporary path is removed; assertions match constructors and structural fields, not prose.
- **Why:** a range download must not accept bytes from a response that does not exactly match its
  planned range, and the refusing path is typed per range and leaves no destination artifact.
- **Reachability:** `prerequisite-blocked`; base old suite passed (DL3 among 214 checks), current
  bytes fail compile at base on the absent new API and signature.
- **Mock shape:** scripted loopback `peer.c` in `dl3-1` through `dl3-7` modes, scripting
  `200`/`206`, `Content-Range`, `Content-Length` or chunked framing, and body length per case, and
  logging parsed `REQUEST` records; no model, clock, or public network.
- **Paths:** same suite files.
- **Focused command:** same as DL1.

### DL4 — bounded concurrency and incremental writes to the temporary file

- **Actor:** a downstream caller importing `BlobTransferLeanin.Download` and
  `BlobTransportLeanin`, building one `Pooled` per subcase over a fresh one-worker started-carrier
  executor with a caller-supplied `Pooled.Config`, and invoking
  `Blob.Transfer.Leanin.download pooled env request` in `IO` from the unpinned caller with a
  caller-owned `FileEnv` and a fixed-clock `Blob.Client PooledM`, while a separate controller task
  drives the scripted peer over its standard input and output.
- **Boundary:** public `Blob.Transfer.Leanin.download` in `IO`; loopback TCP peer on `127.0.0.1`
  whose gated responses are driven by a controller task; temporary destination directory.
- **Given / When / Then:** two independent fresh setups (each its own peer, temporary directory,
  executor, and pool), one `download` call per setup, `declaredLength` supplied (so no `HEAD`),
  `temporarySuffix := ".part"`, destination `<tmp>/object.bin`:
  1. **Concurrency 2 over 4 gated ranges.** Pool `Pooled.Config{ maxConnections := 2 }` on the
     one-worker executor (active range cap `min 2 (1 * 2) = 2`). Object length 16 bytes
     `abcdefghijklmnop`, `chunkSize := 4`, `concurrency := 2` (ranges `{0,4}`, `{4,4}`, `{8,4}`,
     `{12,4}`). Peer mode `dl4-conc` accepts at most 2 open connections (cap 2), sends every range
     response head immediately with exact `Content-Range`/`Content-Length`, and holds each range
     body until `RELEASE <acceptId>`. The peer records `REQUEST <accept> <ordinal> GET /bucket/key
     <range>`, emits `CENSUS <open> <maxOpen> <requested> <over>` on a `CENSUS` line on its
     standard input, emits `OVER <accept> <reason>` and closes the connection if a new connection
     is accepted while `open ≥ cap` or a new request arrives on a connection whose previous
     response body has not been sent, and counts open TCP connections from accept until close.
     The controller task is the sole peer stdout reader during the interaction: it reads events
     until it has parsed exactly two `REQUEST` records (the first two planned ranges `{(0,3),
     (4,7)}` in either order); before sending any `RELEASE` it sends `CENSUS` and records the
     reply; it then sends `RELEASE` for both accept ids; for each subsequent `REQUEST` (the
     remaining ranges `{(8,11), (12,15)}`) it sends `RELEASE <acceptId>`; after all four requests
     have been seen and released it sends a final `CENSUS`, reads the reply, and returns its
     collected events and census records. The controller blocks on peer stdout lines (read timeout
     is a watchdog only) and never sleeps or polls. After the download returns, the test body
     sends `QUIT` and collects any remaining lines; all peer stdin writes are serialized. Then:
     the result is `.ok` with `bytesWritten = 16`, `rangeCount = 4`, `etag = none`; destination
     bytes equal `abcdefghijklmnop`; the temporary path is absent; the parsed `REQUEST` records
     are exactly four `GET /bucket/key` with range-pair set `{(0,3), (4,7), (8,11), (12,15)}`
     each once and no `HEAD`; the first `CENSUS` is `(open=2, maxOpen=2, requested=2, over=0)`;
     the final `CENSUS` has `requested = 4`, `maxOpen ≤ 2`, `over = 0`; no `OVER` record appears
     anywhere in the collected peer lines.
  2. **Concurrency 1 over 2 gated ranges.** Pool default `Pooled.Config{}` (`maxConnections := 1`)
     on the one-worker executor. Object length 8 bytes `abcdefgh`, `chunkSize := 4`,
     `concurrency := 1` (ranges `{0,4}`, `{4,4}`). Peer mode `dl4-seq` is the same gated peer
     with cap 1, object `abcdefgh`. The controller task reads the first `REQUEST` (range
     `bytes=0-3`) and sends `RELEASE` for its accept id; it reads until the second `REQUEST`
     (range `bytes=4-7`) is observed; before releasing range 1's body it reads the temporary
     path `<tmp>/object.bin.part` and checks the destination path `<tmp>/object.bin` directly
     from the filesystem; it then sends `CENSUS` and records the reply; it sends `RELEASE` for
     the second accept id and a final `CENSUS` and records the reply. After the download
     returns, the test body sends `QUIT` and collects remaining lines. Then: the temporary path
     observed at the second `REQUEST` exists and contains exactly `abcd` (range 0's bytes, 4
     bytes); the destination path is absent at that observation; the final result is `.ok` with
     `bytesWritten = 8`, `rangeCount = 2`, `etag = none`; destination bytes equal `abcdefgh`;
     the temporary path is absent after commit; the parsed `REQUEST` sequence is exactly
     `GET /bucket/key bytes=0-3` then `GET /bucket/key bytes=4-7` with no `HEAD`; no `OVER`
     record; the first `CENSUS` is `(open=1, maxOpen=1, requested=2, over=0)`; the final
     `CENSUS` has `requested = 2`, `maxOpen = 1`, `over = 0`.
- **Why:** the download bounds in-flight ranges by the configured concurrency, buffers each
  active range's received pieces up to a 256 KiB batching threshold, and flushes them to the
  temporary file at that threshold or on range completion before commit, without buffering the
  whole object or waiting for commit.
- **Reachability:** `prerequisite-blocked`; base old suite passed (DL4 among 214 checks) with the
  old `dl4PoolConfig { maxIdlePerOrigin := 4, now := pure 0 }` and old `download ... executor lp`
  under `withCarrierLoop`; current bytes fail compile at base on the absent new API and signature.
- **Mock shape:** existing loopback `peer.c` `dl4-conc` (cap 2, 16-byte object) and `dl4-seq` (cap
  1, 8-byte object): immediate response heads, bodies held until `RELEASE <acceptId>`,
  `CENSUS`/`OVER` records on stdout, and `RELEASE`/`CENSUS`/`QUIT` lines on stdin, with
  connection-cap enforcement; the contract appends a controller task and DL4 assertions; no
  model, clock, sleep/polling, or public network.
- **Paths:** same suite files.
- **Focused command:** same as DL1.

### DL5 — whole-transfer refusals, cancellation, and commit failure leave no destination

- **Actor:** a downstream caller importing `BlobTransferLeanin.Download` and
  `BlobTransportLeanin`, building one fresh one-worker started-carrier default `Pooled` per
  independent subcase, and running `Blob.Transfer.Leanin.download pooled env request` from the
  unpinned caller with a caller-owned `FileEnv` and a fixed-clock `Blob.Client PooledM`; DL5.5 and
  DL5.6 use a separate controller task for the gated peer; DL5.7 passes a shared stop controls
  factory to `Pooled.create`.
- **Boundary:** public `Blob.Transfer.Leanin.download` in `IO`; loopback TCP peer on `127.0.0.1`;
  destination and temporary paths in a fresh temporary directory per case.
- **Given / When / Then:** eight independent fresh setups (each its own peer, temporary directory,
  executor, and pool; no cross-case coupling), one `download` call per setup, destination
  `<tmp>/object.bin`, temporary suffix `".part"`:
  1. **Option refusal before effects.** `declaredLength := none`, `chunkSize := 4`,
     `concurrency := 0`; peer mode `good11`. The result matches `.error (.failure (.options _))`
     (constructor only); the peer recorded zero `REQUEST` records (no `HEAD`, no `GET`); the
     destination and temporary paths are absent.
  2. **Plan refusal before effects.** `declaredLength := none`, `chunkSize := 0`,
     `concurrency := 1`; peer mode `good11`. The result matches `.error (.failure (.plan
     .chunkSizeZero))`; zero peer `REQUEST` records; destination and temporary path absent.
  3. **HEAD provider refusal classification before effects.** `declaredLength := none`,
     `chunkSize := 4`, `concurrency := 1`; peer mode `dl5-head-404` answers `HEAD /bucket/key`
     with `404` and `Content-Length: 0`, with no body bytes. A HEAD response carries no wire body,
     so the provider refusal surfaces as `.error (.failure (.object (.decode _)))`; the peer
     recorded exactly one `HEAD` and zero `GET`s; destination and temporary path absent.
  4. **Pre-set request cancellation token.** Request `cancel := some token` where the token is set
     (`LeanIn.Task.Cancel.new`, then `.set`) before the call, `declaredLength := some 11`,
     `chunkSize := 4`, `concurrency := 1`; peer mode `good11`. The result is exactly `.error
     (.failure .cancelled)`; zero peer `REQUEST` records; destination and temporary path absent.
  5. **Request cancellation during HEAD discovery.** `declaredLength := none`, `chunkSize := 4`,
     `concurrency := 1`, `cancel := some token` initially unset; peer mode `dl5-head-gate` holds
     the `HEAD` response head until `RELEASE <acceptId>`. The controller task reads the peer's
     `HEAD` `REQUEST` event, sets the request cancel token, then sends `RELEASE <acceptId>`; the
     peer sends `200` with `Content-Length: 8` and `ETag: "etag-dl5"` and no body. The result is
     `.error (.failure .cancelled)`; the peer recorded exactly one `HEAD` and zero `GET`s;
     destination and temporary path absent.
  6. **Cooperative request cancellation during a gated range.** `declaredLength := some 8`,
     `chunkSize := 4`, `concurrency := 1`, `cancel := some token` initially unset; peer mode
     `dl5-gate` serves object `abcdefgh`, answers the range `GET` head immediately (`206` with
     `Content-Range: bytes 0-3/8`, `Content-Length: 4`), and holds the 4-byte body until
     `RELEASE <acceptId>`. The controller task reads the first `REQUEST` (range `bytes=0-3`), sets
     the request cancel token, then sends `RELEASE <acceptId>`. The result is `.error (.failure
     .cancelled)`; the peer recorded exactly one `GET` for range `bytes=0-3` (no second range, no
     `HEAD`); destination and temporary path absent.
  7. **Caller `Controls.stop` transport cancellation during a gated range.** `declaredLength :=
     some 8`, `chunkSize := 4`, `concurrency := 1`, `cancel := none`; peer mode `dl5-gate` holds
     the range body as in case 6. One shared stop handle `stopTask = { cell := stopCell, token :=
     stopToken }` is created with `LeanIn.Task.Join.new` and `LeanIn.Task.Cancel.new`, and the
     controls factory passed to `Pooled.create` returns `{ hooks, clock :=
     LeanIn.Runtime.Clock.live hooks, stop := stopTask }` for every exchange. The controller task
     reads the first `REQUEST` (range `bytes=0-3`), then signals the stop by both
     `LeanIn.Task.Cancel.set stopToken` and `LeanIn.Task.Join.resolveFirst stopCell
     (LeanIn.Runtime.sharedPush executor) ()`; the peer body is never released. The result is
     `.error (.failure .cancelled)`; the peer recorded exactly one `GET` for range `bytes=0-3` (no
     second range, no `HEAD`); destination and temporary path absent.
  8. **Commit rename failure.** `declaredLength := some 11`, `chunkSize := 4`, `concurrency :=
     1`, peer mode `good11`; before the call the test creates a directory at the destination path
     `<tmp>/object.bin` containing a marker file `keep` with bytes `keep`, so rename cannot
     replace it. After the download: the result matches `.error (.failure (.io _))`; the
     destination is still that directory and its marker file still reads `keep`; the temporary
     path `<tmp>/object.bin.part` is absent; the peer recorded three `GET` range requests
     covering `{(0,3), (4,7), (8,10)}` and no `HEAD`.
- **Why:** failures and cancellation must be typed at the right scope, must occur before any file
  or request effect where possible, and must never leave a destination file or temporary path
  behind.
- **Reachability:** `prerequisite-blocked`; base old suite passed (DL5 among 214 checks) including
  `DL5.7 result is .error (.failure .cancelled)` over the old `Pooled.create`/`withCarrierLoop`
  route and old five-argument `download`; current bytes fail compile at base on the absent new
  API and signature.
- **Mock shape:** existing loopback `peer.c` `good11`, `dl5-head-404`, `dl5-head-gate`, `dl5-gate`
  modes; `RELEASE <acceptId>` releases a held HEAD head or held range body, and `QUIT` exits. The
  contract appends a shared-stop controls helper and DL5 case checks; no model, clock,
  sleep/polling, or public network.
- **Paths:** `tests/transfer-leanin-download/Download.contract.md`,
  `tests/transfer-leanin-download/DownloadContract.lean`,
  `tests/transfer-leanin-download/peer.c`.
- **Focused command:**
```bash
nix develop path:$PWD -c tests/transfer-leanin-download/run.sh
```

### DL6 — multi-worker range download spreads ranges across worker lanes and caps active ranges to worker capacity

- **Actor:** a downstream transfer caller importing `BlobTransferLeanin.Download` and
  `BlobTransportLeanin`, with a fresh two-worker executor (`Executor.new 256 2`), carriers started
  for both workers, and one `Pooled.create executor { maxConnections := 1 } controls` (default
  `.http1`), invoking `download pooled env request` in `IO` from the unpinned caller with no
  carrier loop or owner-thread driving; each subcase has its own fresh peer, executor, and
  temporary directory.
- **Boundary:** public three-argument `download` in `IO` over a two-worker pooled transport;
  loopback peer structured `REQUEST`/`CENSUS`/`OVER` records bound by accept id, ordinal, and
  Range pair; destination and temporary files.
- **Observable outcome:**
  1. **DL6.1 lane spread (sequential range reads).** Fresh `good8` peer serving keep-alive
     `abcdefgh`; request `declaredLength := some 8`, `chunkSize := 4`, `concurrency := 1`,
     `temporarySuffix := ".part"`. Result `.ok` with `bytesWritten = 8`, `rangeCount = 2`,
     `etag = none`; destination bytes `abcdefgh`; temp absent; parsed `REQUEST` records are
     exactly two `GET /bucket/key`, one `Range: bytes=0-3` and one `Range: bytes=4-7` (set
     exact, each once), no `HEAD`; the two requests carry two distinct accept ids, each carrying
     exactly one request at ordinal `1` and path `/bucket/key`. (Two sequential range opens
     through a two-worker `maxConnections := 1` pool land on two worker connections; no accept
     carries both ranges.)
  2. **DL6.2 active-range cap over gated ranges.** Peer `dl4-conc` (cap 2, 16-byte object, gated
     bodies released by `RELEASE <acceptId>`, `CENSUS`/`OVER` records), object
     `abcdefghijklmnop`, `chunkSize := 4`, `concurrency := 4` (`Pooled.Config{ maxConnections :=
     1 }`, two workers; active range limit `min 4 (2 * 1) = 2`), controller task following the
     existing DL4 protocol: reads the first two `REQUEST`s, sends `CENSUS` and records it,
     releases both accept ids, then releases each subsequent range `REQUEST`, then sends final
     `CENSUS`; result `.ok` with `bytesWritten = 16`, `rangeCount = 4`, `etag = none`;
     destination bytes `abcdefghijklmnop`; temp absent; parsed requests are exactly four
     `GET /bucket/key` with Range pair set `{(0,3), (4,7), (8,11), (12,15)}` each once and no
     `HEAD`; first `CENSUS` is `(open=2, maxOpen=2, requested=2, over=0)` (only the capped two
     active ranges were opened before any body was read); final `CENSUS` has `requested = 4`,
     `maxOpen ≤ 2`, `over = 0`; no `OVER` record anywhere. No assertion depends on elapsed
     time; the peer gate and controller events are the synchronisation points with watchdogs
     only.
- **Why:** range download must use the available worker lanes and respect each worker's
  connection capacity instead of opening more ranges than the transport can admit.
- **Reachability:** `red`; an isolated base-revision check over the old public API failed its own `Then` assertions
  (two distinct accept ids and one request per accept for DL6.1; `.ok`/census/`over = 0` for
  DL6.2) while the migrated scenario bytes fail compile at base on the new API (prerequisite
  compile gap, not the red).
- **Mock shape:** existing download `peer.c` routes preserved; additive `good8` mode serves
  `abcdefgh` with HEAD 200 `Content-Length: 8` ETag `"etag-b"` and ranged GET 206 exact
  `Content-Range: bytes <start>-<end>/8`, exact `Content-Length`, exact bytes, keep-alive, same
  structured `REQUEST`/`CLOSED` records; existing `dl4-conc` and `CENSUS`/`OVER`/`RELEASE`
  controls reused for DL6.2. No model, public network, or elapsed-time assertion.
- **Paths:** `tests/transfer-leanin-download/DownloadContract.lean`,
  `tests/transfer-leanin-download/Download.contract.md`,
  `tests/transfer-leanin-download/peer.c`.
- **Focused command:** `nix develop path:$PWD -c tests/transfer-leanin-download/run.sh`.

### DL7 — a below-threshold piece produces no file write before range completion or failure

- **Actor:** a downstream caller importing `BlobTransferLeanin.Download` and
  `BlobTransportLeanin`, building one `Pooled` over a fresh one-worker started-carrier executor
  with default `Pooled.Config`, and invoking `Blob.Transfer.Leanin.download pooled env request` in
  `IO` from the unpinned caller with caller-owned `FileEnv` (`BlockingPool` and `Hooks`), a
  fixed-clock `Blob.Client`, and a fresh temporary directory. The compiled program
  `blob-transfer-leanin-download-write-count <peer-executable> <mode> <destination>` runs exactly
  one download per process, and a wrapper observes the process's `pwrite64` syscalls.
- **Boundary:** public `Blob.Transfer.Leanin.download` in `IO`; scripted loopback HTTP/1.1 peer on
  `127.0.0.1`; temporary destination files; process-level `pwrite64` syscall observation via
  `strace -f -e trace=pwrite64 -y` over the built executable directly (not `lake exe`), with `-y`
  decorating each descriptor by path so trace lines name the exact temporary path.
- **Observable outcome:**
  1. **Short-body case** (program mode `dl7-short`, peer mode `dl7-short`): object length 8,
     `declaredLength := some 8`, `chunkSize := 8`, `concurrency := 1`, destination
     `<tmp>/object.bin`, temporary suffix `".part"`. The peer answers the ranged `GET` (`Range:
     bytes=0-7`) with `206`, exact `Content-Range: bytes 0-7/8`, `Transfer-Encoding: chunked`,
     one 4-byte chunk `abcd`, then the terminal `0\r\n\r\n`, so the body ends before 8 bytes.
     After the download: the result matches `.error (.range failure)` with `failure.index = 0`,
     `failure.range = { offset := 0, length := 8 }`, and `failure.failure` matching `.object
     (.build _)`; destination `<tmp>/object.bin` and temporary path `<tmp>/object.bin.part` are
     absent; the program prints `PASS` lines and exits 0; the wrapper's count of `pwrite64` trace
     lines containing the exact temporary path `<tmp>/object.bin.part` equals 0.
  2. **Detector-validity control** (program mode `good8`, same executable, same peer binary,
     existing peer mode `good8`): successful download of `abcdefgh` (8 bytes,
     `declaredLength := some 8`, `chunkSize := 8`, `concurrency := 1`, destination
     `<tmp>/object.bin`, suffix `".part"`) returns `.ok` with `bytesWritten = 8`,
     `rangeCount = 1`, `etag = none`, destination bytes `abcdefgh`, temporary path absent; the
     program exits 0; its separate `strace` output has at least 1 `pwrite64` line containing its
     exact temporary path.
  The relational assertion binds each `pwrite64` count to its case's exact temporary path and
  destination bytes to parsed bytes and result fields. LeanIn's file bridge issues positional
  writes (`leanin-core/c/file_core.c:163`, `LeanIn/FS/Bridge.lean:387`), which are `pwrite64` on
  x86_64. If the control's trace is empty under `trace=pwrite64` and the host emits another write
  syscall name, the observed syscall name is recorded and the wrapper's trace name is updated.
- **Why:** the download must buffer a piece below the write threshold until its range completes or
  fails, and failure cleanup must leave no destination or temporary file at the public boundary
  without a production test hook.
- **Reachability:** `red`.
- **Base observation:** at base revision `08510d76746e532b13625c4868c6be724410ea70` the public
  three-argument `download` boundary exists and `WriteCountContract` compiles against it. The base
  `.data` branch calls `runFileWith executor (writeAllAt handle (entry.range.offset +
  entry.received).toUInt64 bytes)` for every non-empty piece (`Download.lean:299` branch, call at
  `Download.lean:308-309` at base), with no per-range pending buffer. In an isolated archive of
  that revision the short-body case's program assertions all pass (typed `.range` failure,
  destination and temporary path absent) but the wrapper's own assertion fails with the observed
  1 `pwrite64` line naming the temporary path because the 4-byte piece is written immediately
  before short-body failure cleanup removes it; the `good8` control passes (exit 0, at least 1
  `pwrite64` to its temporary path).
- **Expected failure where red:** the wrapper assertion in case 1 expecting 0 `pwrite64` lines
  naming `<tmp>/object.bin.part` observes 1.
- **Mock shape:** existing `peer.c` extended with `dl7-short` in `handle_request`: a ranged `GET`
  returns `send_chunked(fd, 206, "Partial Content", "bytes 0-7/8", "abcd", 4)` (chunked, no
  `Content-Length`, keep-alive); `HEAD` is unused because `declaredLength` is supplied. Existing
  `good8` mode is reused. No model, clock, sleep/polling, or public network; `strace` is an
  external detector only.
- **Paths:** `tests/transfer-leanin-download/WriteCountContract.lean`,
  `tests/transfer-leanin-download/lakefile.lean`,
  `tests/transfer-leanin-download/peer.c`,
  `tests/transfer-leanin-download/write-count.sh`,
  `tests/transfer-leanin-download/run.sh`,
  `tests/transfer-leanin-download/Download.contract.md`.
- **Focused command:**
```bash
nix develop path:$PWD -c tests/transfer-leanin-download/run.sh
```
