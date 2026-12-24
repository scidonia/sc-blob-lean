# LeanIn download loopback contracts

These contracts state what a downstream caller observes at the public boundary of
`Blob.Transfer.Leanin.download`. The caller imports `BlobTransferLeanin.Download` and
`BlobTransportLeanin`, constructs a pool with `Blob.Transport.Leanin.Pooled.create`, and invokes
`download` in `IO` on the carrier loop's owner thread inside `LeanIn.Runtime.withCarrierLoop`,
with a caller-owned `FileEnv` (`BlockingPool` and `Hooks`) and a fixed-clock `Blob.Client PooledM`.

Each case runs against a fresh scripted loopback peer (`peer.c`) bound only to `127.0.0.1` on an
ephemeral port, with a fresh temporary destination directory and a fresh carrier loop. The peer
reports structured records on standard output — `PORT <port>`,
`REQUEST <acceptId> <ordinal> <method> <path> <range>` (the range field is `-` when absent,
otherwise the exact `Range` header value), and `CLOSED <acceptId>` — and ends on a `QUIT` line on
its standard input. The consumer binds parsed method, path, and Range pairs and file bytes by
parsing these records rather than matching tokens in concatenated text. The peer's records are
the mock; no model, clock, or public network is involved, and no assertion depends on elapsed
time. The package pins `sc-http-lean` at `v0.27.0` (manifest revision
`fba6003f499a8cd7fc6deeeb9bb158f2c369b27b`), LeanIn at `v0.34.0` (manifest revision
`49e73fd50da0d53ab2f9dbf07b659b24ef84397d`), and `sc_tls` at `v0.8.0` (manifest revision
`766d720d0cc55416b634772b192f807265c2e6c2`).

The check (`DownloadContract.lean`, built and run by `run.sh`) prints one `PASS` or `FAIL` line per
assertion and exits nonzero on any mismatch; a case that silently skips is a defect.

## Base revision observation

The `Blob.Transfer.Leanin.Download` module and its `download` entry point are a new surface at
base revision `de2436a7f1e803a368e043440a45bb6e92445234`.

Absence evidence, on the `git cat-file -e` path detector:

```
$ git cat-file -e de2436a7f1e803a368e043440a45bb6e92445234:packages/transfer-leanin/BlobTransferLeanin/Download.lean
fatal: path 'packages/transfer-leanin/BlobTransferLeanin/Download.lean' exists on disk, but not in 'de2436a7f1e803a368e043440a45bb6e92445234'
exit 128
```

Detector-validity control, the same path detector on an existing sibling module:

```
$ git cat-file -e de2436a7f1e803a368e043440a45bb6e92445234:packages/transfer-leanin/BlobTransferLeanin/Common.lean
exit 0
```

Equivalent-exposure check across the base tree's Lean sources — no download implementation exists
under any name; the only match is a prose comment in the package root:

```
$ git grep -n -E 'BlobTransferLeanin\.Download|def download' de2436a7f1e803a368e043440a45bb6e92445234 -- 'packages/**/*.lean'
de2436a7f1e803a368e043440a45bb6e92445234:packages/transfer-leanin/BlobTransferLeanin.lean:9:  Download and Upload arrive as later submodules (`BlobTransferLeanin.Download`,
exit 0
```

Alternative-name equivalent-exposure check across the base tree's `packages/` sources — the only
matches are the shared file helpers, their documentation, and the helper check; no download
orchestration exists under any of these names:

```
$ git grep -n -E 'downloadObjectToFile|downloadToFile|openDownloadTemp|writeAllAt' de2436a7f1e803a368e043440a45bb6e92445234 -- packages/
exit 0 (only Common helpers in packages/transfer-leanin/BlobTransferLeanin/Common.lean, their prose in packages/transfer-leanin/BlobTransferLeanin.lean and packages/transfer-leanin/README.md, and helper usage in packages/transfer-leanin/check/Main.lean; no download orchestration)
```

The consumer test tree is absent at the base revision:

```
$ git ls-tree de2436a7f1e803a368e043440a45bb6e92445234 -- tests/transfer-leanin-download
exit 0 (empty)
```

At the base revision the module `BlobTransferLeanin.Download` is absent, so importing it fails
and there is no pre-change observation.

## Scenarios

### DL1 — a declared-length download writes every planned range at its offset and commits by rename

- **Actor:** a downstream caller importing `BlobTransferLeanin.Download` and `BlobTransportLeanin`
  and invoking `Blob.Transfer.Leanin.download` on the carrier-loop owner thread inside
  `LeanIn.Runtime.withCarrierLoop` with `Pooled.create` on the same executor and loop, a
  caller-owned `FileEnv`, and a fixed-clock `Blob.Client PooledM`.
- **Boundary:** public `Blob.Transfer.Leanin.download` in `IO`; loopback TCP peer on `127.0.0.1`;
  a temporary directory destination.
- **Given:** one fresh peer serving the 11-byte object `hello world`; bucket `bucket`, key `key`;
  destination `<tmp>/object.bin`; options `{ chunkSize := 4, concurrency := 1, temporarySuffix :=
  ".part" }`; `declaredLength := some 11`; no cancel token. The peer answers any ranged `GET`
  with `206`, exact `Content-Range: bytes <start>-<end>/11`, `Content-Length`, and exactly the
  requested object slice.
- **When:** the caller invokes `download pooled env executor lp request` once.
- **Then:** the result is `.ok result` with `result.bytesWritten = 11`, `result.rangeCount = 3`,
  and `result.etag = none`; the destination file exists and its bytes equal `hello world`; the
  temporary path `<tmp>/object.bin.part` does not exist; the peer's parsed `REQUEST` records
  contain exactly three `GET` requests for path `/bucket/key`, each with a parsed `Range` header
  binding a numeric `(start,end)` pair, and the set of pairs is exactly `{(0,3), (4,7), (8,10)}`
  (the set is compared as parsed Range pairs; no order among the three ranges is asserted);
  no `HEAD` request was recorded.
- **Why:** the download splits the declared length by the shared plan, writes each range at its
  offset, and commits the completed temporary file into place without a `HEAD`.
- **Reachability:** `new surface`; absent boundary recorded above.
- **Mock shape:** scripted loopback `peer.c` in `good11` mode; parsed `PORT`/`REQUEST`/`CLOSED`
  records; no model, clock, or public network.
- **Paths:** `tests/transfer-leanin-download/Download.contract.md`,
  `tests/transfer-leanin-download/DownloadContract.lean`,
  `tests/transfer-leanin-download/peer.c`, `tests/transfer-leanin-download/run.sh`,
  `tests/transfer-leanin-download/lakefile.lean`, `tests/transfer-leanin-download/lean-toolchain`.
- **Focused command:**
```bash
flock /tmp/maren-heavy-build.lock nix develop path:$PWD -c tests/transfer-leanin-download/run.sh
```

### DL2 — omitted length uses one signed HEAD; supplied length issues no HEAD; missing Content-Length is refused before any file

- **Actor:** the same downstream caller and runtime setup as DL1.
- **Boundary:** public `Blob.Transfer.Leanin.download` in `IO`; loopback peer `HEAD` and `GET`
  records; destination and temporary paths in a fresh temporary directory.
- **Given / When / Then:** three independent fresh setups (each its own peer and temporary
  directory), one download action per setup:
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
- **Reachability:** `new surface`; absent boundary recorded above.
- **Mock shape:** scripted loopback `peer.c` in `good11` and `head-no-length11` modes; peer `HEAD`
  responses configure `Content-Length` and `ETag` per case and log `REQUEST ... HEAD ...`
  separately from `GET`; no model, clock, or public network.
- **Paths:** same suite files.
- **Focused command:** same as DL1.

### DL3 — range responses that do not match the planned range fail typed with RangeFailure and leave no destination or temporary file

- **Actor:** the same downstream caller and runtime setup as DL1.
- **Boundary:** public `Blob.Transfer.Leanin.download` in `IO`; loopback peer range responses;
  destination and temporary paths in a fresh temporary directory.
- **Given / When / Then:** independent fresh setups (each own peer and temporary directory), one
  `download` call per setup, object `abcdefgh` (8 bytes), `declaredLength := some 8`, `chunkSize :=
  4`, `concurrency := 1` (ranges `{0,4}` and `{4,4}`), destination `<tmp>/object.bin`, temporary
  suffix `".part"`. The peer serves range 0 correctly (`206`, `Content-Range: bytes 0-3/8`) and
  misbehaves on range 1 unless noted:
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
- **Reachability:** `new surface`; absent boundary recorded above.
- **Mock shape:** scripted loopback `peer.c` in `dl3-1` through `dl3-7` modes, scripting
  `200`/`206`, `Content-Range`, `Content-Length` or chunked framing, and body length per case, and
  logging parsed `REQUEST` records; no model, clock, or public network.
- **Paths:** same suite files.
- **Focused command:** same as DL1.

### DL4 — bounded concurrency and incremental writes to the temporary file

- **Actor:** a downstream caller importing `BlobTransferLeanin.Download` and
  `BlobTransportLeanin` and invoking `Blob.Transfer.Leanin.download` on the carrier-loop owner
  thread inside `LeanIn.Runtime.withCarrierLoop` with `Pooled.create` on the same executor and
  loop, a caller-owned `FileEnv`, and a fixed-clock `Blob.Client PooledM`, while a separate
  controller task drives the scripted peer over its standard input and output.
- **Boundary:** public `Blob.Transfer.Leanin.download` in `IO`; loopback TCP peer on `127.0.0.1`
  whose gated responses are driven by a controller task; temporary destination directory.
- **Given / When / Then:** two independent fresh setups (each its own peer, temporary directory,
  and carrier loop), one `download` call per setup, `declaredLength` supplied (so no `HEAD`),
  `temporarySuffix := ".part"`, destination `<tmp>/object.bin`, and pool configuration
  `maxIdlePerOrigin := 4`, `now := pure 0`:
  1. **Concurrency 2 over 4 gated ranges.** Object length 16 bytes `abcdefghijklmnop`,
     `chunkSize := 4`, `concurrency := 2` (ranges `{0,4}`, `{4,4}`, `{8,4}`, `{12,4}`). Peer mode
     `dl4-conc` accepts at most 2 open connections (cap 2), sends every range response head
     immediately with exact `Content-Range`/`Content-Length`, and holds each range body until
     `RELEASE <acceptId>`. The peer records `REQUEST <accept> <ordinal> GET /bucket/key <range>`,
     emits `CENSUS <open> <maxOpen> <requested> <over>` on a `CENSUS` line on its standard input,
     emits `OVER <accept> <reason>` and closes the connection if a new connection is accepted
     while `open ≥ cap` or a new request arrives on a connection whose previous response body has
     not been sent, and counts open TCP connections from accept until close. The controller task
     is the sole peer stdout reader during the interaction: it reads events until it has parsed
     exactly two `REQUEST` records (the first two planned ranges `{(0,3), (4,7)}` in either
     order); before sending any `RELEASE` it sends `CENSUS` and records the reply; it then sends
     `RELEASE` for both accept ids; for each subsequent `REQUEST` (the remaining ranges
     `{(8,11), (12,15)}`) it sends `RELEASE <acceptId>`; after all four requests have been seen
     and released it sends a final `CENSUS`, reads the reply, and returns its collected events
     and census records. The controller blocks on peer stdout lines (read timeout is a watchdog
     only) and never sleeps or polls. After the download returns, the test body sends `QUIT` and
     collects any remaining lines; all peer stdin writes are serialized. Then: the result is
     `.ok` with `bytesWritten = 16`, `rangeCount = 4`, `etag = none`; destination bytes equal
     `abcdefghijklmnop`; the temporary path is absent; the parsed `REQUEST` records are exactly
     four `GET /bucket/key` with range-pair set `{(0,3), (4,7), (8,11), (12,15)}` each once and
     no `HEAD`; the first `CENSUS` is `(open=2, maxOpen=2, requested=2, over=0)`; the final
     `CENSUS` has `requested = 4`, `maxOpen ≤ 2`, `over = 0`; no `OVER` record appears anywhere
     in the collected peer lines.
  2. **Concurrency 1 over 2 gated ranges.** Object length 8 bytes `abcdefgh`, `chunkSize := 4`,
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
- **Why:** the download must bound in-flight ranges by the configured concurrency and write
  received pieces into the temporary file as they arrive rather than buffering the object or
  waiting for commit.
- **Reachability:** `new surface`; absent boundary recorded above.
- **Mock shape:** existing loopback `peer.c` extended with `dl4-conc` (cap 2, 16-byte object)
  and `dl4-seq` (cap 1, 8-byte object) modes: immediate response heads, bodies held until
  `RELEASE <acceptId>`, `CENSUS`/`OVER` records on stdout, and `RELEASE`/`CENSUS`/`QUIT` lines
  on stdin, with connection-cap enforcement; the contract appends a controller task and DL4
  assertions; no model, clock, sleep/polling, or public network.
- **Paths:** same suite files.
- **Focused command:** same as DL1.

### DL5 — whole-transfer refusals, cancellation, and commit failure leave no destination

- **Actor:** a downstream caller importing `BlobTransferLeanin.Download` and
  `BlobTransportLeanin` and running `Blob.Transfer.Leanin.download` on the carrier-loop owner
  thread inside `LeanIn.Runtime.withCarrierLoop` with `Pooled.create` on the same executor and
  loop, a caller-owned `FileEnv`, and a fixed-clock `Blob.Client PooledM`; for gated cases a
  separate controller task drives the peer's standard input and output.
- **Boundary:** public `Blob.Transfer.Leanin.download` in `IO`; loopback TCP peer on `127.0.0.1`;
  destination and temporary paths in a fresh temporary directory per case.
- **Given / When / Then:** eight independent fresh setups (each its own peer, temporary directory,
  and carrier loop; no cross-case coupling), one `download` call per setup, destination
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
- **Reachability:** `new surface` — the module and `download` do not exist at base revision
  `de2436a7f1e803a368e043440a45bb6e92445234`; the base observation above applies unchanged (no
  reconstructed cut).
- **Mock shape:** existing loopback `peer.c` extended additively with `dl5-head-404`,
  `dl5-head-gate`, and `dl5-gate` modes; `RELEASE <acceptId>` releases a held HEAD head or held
  range body, and `QUIT` exits. The contract appends a shared-stop controls helper and DL5 case
  checks; no model, clock, sleep/polling, or public network.
- **Paths:** `tests/transfer-leanin-download/Download.contract.md`,
  `tests/transfer-leanin-download/DownloadContract.lean`,
  `tests/transfer-leanin-download/peer.c`.
- **Focused command:**
```bash
flock /tmp/maren-heavy-build.lock nix develop path:$PWD -c tests/transfer-leanin-download/run.sh
```
