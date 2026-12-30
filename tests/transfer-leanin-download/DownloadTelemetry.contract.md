# LeanIn download telemetry contracts

These contracts state what a downstream caller observes at the public boundary of
`Blob.Transfer.Leanin.download` when a `Blob.Telemetry.Observer` is supplied or omitted, and how
that observer's trace and destination role interact with `Pooled.Config.telemetry`,
`Pooled.Config.destinationRole`, and the HTTP client lifecycles behind a pooled download.

The consumer (`DownloadTelemetryContract.lean`, built as
`blob-transfer-leanin-download-telemetry-check` and executed by `run.sh` with the compiled loopback
peer) imports `Blob`, `Blob.S3.Object`, `Blob.Transfer`, `BlobTransferLeanin.Download`,
`BlobTransportLeanin`, and `Http.Telemetry`; it builds each `Pooled` with `Pooled.create` over a
fresh one-worker executor whose carriers the caller starts
(`LeanIn.Runtime.startCarriersFrom executor 0 (LeanIn.Sched.Executor.workerCount executor)`) and
invokes `download pooled env request observer` (or the omitted-observer three-argument form) in
`IO` from the unpinned caller with a caller-owned `FileEnv` and a fixed-clock `Blob.Client
PooledM`. Every run closes its pool with `Pooled.close` while carriers still run, then stops and
joins the carriers, shuts down the blocking pool and the peer, and removes its temporary
directory. Every run gets its own fresh peer, pool, executor, temporary directory, and logs.

Each run uses a fresh scripted loopback peer (`peer.c`) bound only to `127.0.0.1` on an ephemeral
port, started with one of `good11`, `good8`, `dl3-6`, or `dl5-head-404`. The peer reports
structured records `PORT <port>`, `REQUEST <acceptId> <ordinal> <method> <path> <range>`, and
`CLOSED <acceptId>` and ends on `QUIT`; the consumer parses these into typed records bound by
accept id, ordinal, method, path, and Range header, and asserts parsed sequences and file bytes
rather than tokens in concatenated text. Synthetic client credentials are
`AKIDEXAMPLE` / `contract-secret-value`, endpoint `http://127.0.0.1:<port>` with region `test`,
clock `20200101 000000`, default object `bucket` / `key`, destination `object.bin` and temporary
suffix `.part`. The recording transfer observer is an in-process `Blob.Telemetry.Observer` with
all five callbacks appending typed `TransferEvent` records into an `IO.Ref` log; the recording
HTTP observer mirrors `SeamContract.lean` and appends typed `TelemetryRecord` rows
(`onClientStart`, `prepareHop`, `prepareAttempt`, `onAttempt`, `onClientComplete`) into an
`IO.Ref` log. `prepareHop` and `prepareAttempt` return `#[]`. No model, external network, clock,
or elapsed-time assertion is involved; line-reader timeouts are watchdogs only.

The check prints one `PASS` or `FAIL` line per assertion and exits nonzero on any mismatch; a case
that silently skips is a defect. `run.sh` keeps the existing download check and seam check
unchanged, runs this telemetry check after them, and keeps `write-count.sh` last.

## Base revision observation

Observed at base revision `2c2502a7e28e5b0ee69d7bed1f8df373c5c24779`, in an isolated archive copy
outside the worktree:

```
$ base=$(mktemp -d /tmp/b1-s2-base.XXXXXX)
$ (git -C /home/maren/scidonia/sc-blob-lean archive 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779) | tar -x -C "$base"
exit 0
$ sha256sum "$base/Blob.lean" "$base/packages/transfer-leanin/BlobTransferLeanin/Download.lean" "$base/packages/transport-leanin/BlobTransportLeanin/Pooled.lean" "$base/tests/transfer-leanin-download/DownloadContract.lean" "$base/tests/transfer-leanin-download/peer.c"
caa221247d376bf9b472c9cfa9fefd3337727950debda0f1f45df4812744c2ad  /tmp/b1-s2-base.5Rn1a7/Blob.lean
70f4cd880bbbbc6455747ef8c172b27741ea9aa0ef0fe68be1a8aaa0cdda5947  /tmp/b1-s2-base.5Rn1a7/packages/transfer-leanin/BlobTransferLeanin/Download.lean
58d42cdf92076e92bdd2d440c1201dd29cffba229dce304efa37deae6f3b6f30  /tmp/b1-s2-base.5Rn1a7/packages/transport-leanin/BlobTransportLeanin/Pooled.lean
329241414ea28f2eb0f799997b191d97bf716662b1a9a5266d7af35345121312  /tmp/b1-s2-base.5Rn1a7/tests/transfer-leanin-download/DownloadContract.lean
bef9db0d0c459900ac4572afd46598fe988476f5a9bb121b8dd8010194d30504  /tmp/b1-s2-base.5Rn1a7/tests/transfer-leanin-download/peer.c
```

Retained at the archive copy: `test ! -e "$base/Blob/Telemetry.lean"` exits 0;
`grep -c '^import Blob\.Telemetry$' "$base/Blob.lean"` prints `0` and exits 1;
`grep -n -E '^def download|observer|Observer|Blob\.Telemetry|withParent' "$base/packages/transfer-leanin/BlobTransferLeanin/Download.lean"`
prints only `415:def download` and exits 0;
`grep -n -E 'withParent|CallOptions\.parent|impl\.parent' "$base/packages/transport-leanin/BlobTransportLeanin/Pooled.lean"`
has no output and exits 1.

The intended download telemetry boundary is absent at this base under any name: there is no
`Blob.Telemetry` module, no observer parameter on `download`, no transfer start/attempt/payload/
complete emission, and no `Pooled.withParent`. No pre-fix assertion red is reached and no
reconstructed cut is staged; the contract is pinned by a green run on the implemented tree.
Reachability for all five scenarios is `new surface`.

### Absence evidence (search detector)

```
$ git -C /home/maren/scidonia/sc-blob-lean show 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779:Blob/Telemetry.lean
fatal: path 'Blob/Telemetry.lean' does not exist in '2c2502a7e28e5b0ee69d7bed1f8df373c5c24779'
exit 128
$ git -C /home/maren/scidonia/sc-blob-lean show 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779:Blob.lean | grep -c '^import Blob\.Telemetry$'
0
exit 1
$ git -C /home/maren/scidonia/sc-blob-lean grep -n -E 'namespace Blob\.Telemetry|TransferStart|TransferComplete|AttemptObservation|RetryObservation|PayloadObservation|onTransferStart|onTransferComplete' 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779 -- '*.lean'
(no output)
exit 1
$ git -C /home/maren/scidonia/sc-blob-lean grep -n -E 'Blob\.Telemetry|onTransferStart|onTransferComplete|emitAttempt|emitPayload' 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779 -- packages/transfer-leanin
(no output)
exit 1
$ git -C /home/maren/scidonia/sc-blob-lean show 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779:packages/transfer-leanin/BlobTransferLeanin/Download.lean | grep -n -E '^def download|observer|Observer|Blob\.Telemetry|withParent'
415:def download
exit 0
$ git -C /home/maren/scidonia/sc-blob-lean grep -n '^def download' 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779 -- packages/transfer-leanin/BlobTransferLeanin/Download.lean
2c2502a7e28e5b0ee69d7bed1f8df373c5c24779:packages/transfer-leanin/BlobTransferLeanin/Download.lean:415:def download
exit 0
$ git -C /home/maren/scidonia/sc-blob-lean grep -n -E 'withParent|CallOptions\.parent|impl\.parent' 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779 -- packages/transport-leanin/BlobTransportLeanin/Pooled.lean
(no output)
exit 1
$ git -C /home/maren/scidonia/sc-blob-lean grep -n -E 'Blob\.Transfer\.Leanin\.download|download pooled|invokeDownload' 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779 -- tests/transfer-leanin-download
(only the base Download.contract.md prose, DownloadContract.lean's three-argument invokeDownload, and WriteCountContract.lean's three-argument invokeDownload)
exit 0
```

The base `download` declaration is the three-argument shape at lines 415-418:

```
def download
    (pooled : Blob.Transport.Leanin.Pooled)
    (env : FileEnv)
    (request : DownloadRequest) :
    IO (Except DownloadFailure Blob.Transfer.DownloadResult) := do
```

There is no trailing observer parameter, no `Blob.Telemetry` reference, and no `withParent` in the
base download or pooled source, and no caller passes a fourth argument.

### Detector-validity control (separate role, same detector)

The same `git show` / `git grep` detector finds existing base download symbols, contracts, and
peer modes byte-pinned to the archive hashes above:

```
$ git -C /home/maren/scidonia/sc-blob-lean show 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779:packages/transfer-leanin/BlobTransferLeanin/Download.lean >/dev/null
exit 0
$ git -C /home/maren/scidonia/sc-blob-lean show 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779:tests/transfer-leanin-download/DownloadContract.lean | grep -n -E 'invokeDownload|download pooled|DL1|DL2'
260:private def invokeDownload (pooled : Pooled) (env : FileEnv) (peer : Peer)
272:  download pooled env request
386:/-! ## DL1 -/
391:    let outcome ← invokeDownload pooled env peer dir 4 1 (some 11)
405:/-! ## DL2 -/
410:    let outcome ← invokeDownload pooled env peer dir 4 1 none
exit 0
$ git -C /home/maren/scidonia/sc-blob-lean show 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779:tests/transfer-leanin-download/peer.c | grep -n -E 'good11|good8|dl3-6|dl5-head-404' | head -20
16: *   good8             object "abcdefgh"; HEAD 200 Content-Length 8 ETag "etag-b";
18: *   good11            object "hello world"; HEAD 200 Content-Length 11 ETag "etag-a";
26: *   dl3-6             range 0 correct 206; range 1 206 chunked body "ef" (short).
30: *   dl5-head-404      HEAD 404 with Content-Length 0 and no body.
61:static const char *mode = "good11";
72:  return strcmp(mode, "dl5-head-404") == 0 ||
421:    if (strcmp(mode, "dl5-head-404") == 0) {
495:    if (strcmp(mode, "good8") == 0) {
548:    if (strcmp(mode, "dl3-6") == 0) {
557:  if (strcmp(mode, "good8") == 0) {
565:  /* good11: ranged GET serves the exact slice, an unranged GET serves the whole object. */
exit 0
```

The existing base download contract suite was not built or run from the isolated archive copy:
`test -d "$base/.lake"` exits 1, and materializing the pinned dependencies there would require
network resolution. This detector-validity role is carried by the byte-pinned existing files and
operations found by the same search detector above, not by the absence probes; no scenario is
reachable red against the absent telemetry boundary, and the existing download, seam, and
write-count suites remain green controls on the worktree.

### Equivalent-exposure-under-another-name check

```
$ git -C /home/maren/scidonia/sc-blob-lean grep -n -E 'observer|Observer|Callback|onStart|onComplete|onTransfer|transfer.*telemetry|telemetry.*transfer' 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779 -- packages/transfer-leanin Blob tests/transfer-leanin-download
2c2502a7e28e5b0ee69d7bed1f8df373c5c24779:Blob/Azure/Client.lean:1063:is readable, which keeps the ordinary close behavior and lets a live transport observer record
exit 0
```

The sole hit is a prose comment in `Blob/Azure/Client.lean` describing an HTTP transport observer
recording provider stream bytes; it defines no transfer observation type, callback, or parameter.
`Blob.Telemetry` and all transfer observation types/callbacks are absent; base `Download.lean` has
no observer parameter and no telemetry emission; `Blob.Transfer.DownloadOptions` and
`Blob.Transfer.DownloadResult` are value-only; `Blob.Transfer.Std` and legacy direct LeanIn routes
are untelemetried; no wrapper download or route accepts a callback or observer. The base transport
seam `Http.Telemetry` and `Pooled.Config.telemetry`/`destinationRole` are transport-level HTTP
records only: base `Download.lean` neither imports nor emits `Blob.Telemetry`, and there is no
transfer start/attempt/payload/complete record or per-range attempt trace parent under another
name.

## Scenarios

### DLT1 — Inert default leaves download behavior unchanged, runs no callbacks, and sets no HTTP parent

- **Actor:** a downstream LeanIn caller importing `Blob`, `Blob.S3.Object`,
  `BlobTransferLeanin.Download`, and `BlobTransportLeanin`, with fresh one-worker started-carrier
  executors, a fresh `good11` loopback peer per run, and a `Blob.Client PooledM` fixture.
- **Boundary:** public `Blob.Transfer.Leanin.download` called with the omitted observer, explicit
  `({} : Blob.Telemetry.Observer)` and `Observer.inert`, and a recording detector observer, with
  and without `Pooled.Config.telemetry := recording HTTP observer` and default
  `destinationRole := none`; parsed peer request records and destination file bytes.
- **Given:** `good11`, `chunkSize := 4`, `concurrency := 1`, `declaredLength := none` (one HEAD
  plus three range GETs), destination `<tmp>/object.bin`, temporary suffix `.part`, and a fresh
  peer, executor, pool, temporary directory, and logs per run.
- **When:** five independent runs: (1) baseline with omitted observer and default pool; (2) omitted
  observer with a recording HTTP observer; (3) explicit `({} : Blob.Telemetry.Observer)` with a
  fresh recording HTTP observer; (4) explicit `Observer.inert` without an HTTP observer; (5) a
  detector observer with all five callbacks appending to a transfer event log. Each run invokes
  `download`, stops the peer, parses its request rows, reads the destination bytes and temporary
  path, and snapshots observer logs.
- **Then:** baseline result is `.ok` with `bytesWritten = 11`, `rangeCount = 3`,
  `etag = some "\"etag-a\""`; destination contains `hello world`; `object.bin.part` is absent;
  peer requests parse to four bound records `HEAD /bucket/key -`, `GET /bucket/key bytes=0-3`,
  `GET /bucket/key bytes=4-7`, `GET /bucket/key bytes=8-10` with nonzero accept ids, one-based
  ordinals, and no duplicate `(acceptId, ordinal)` binding. Every other run's result, destination
  bytes, temporary absence, and parsed peer request sequence are field-equal to the baseline.
  HTTP runs partition into exactly four lifecycles by distinct nonzero `requestId`; each has the
  five callbacks in order `onClientStart`, `prepareHop`, `prepareAttempt`, `onAttempt`,
  `onClientComplete`, one shared `requestId`, no preparation headers, the HEAD method with a
  `200` response outcome or GET with a `206` response outcome, and every record carries
  `parent = none` and `destinationRole = none`; the normalized explicit-inert HTTP log (port and
  process-global `requestId` stripped) is field-equal to the omitted-observer HTTP log. Both inert
  observers have all five callback fields `none` and `isInert == true`. The detector log has
  exactly one start, three attempts, at least one positive payload per range with total payload
  bytes `11`, one complete whose response bytes are `11`, zero retry events, start first and
  complete last, and its snapshot equals baseline.
- **Why:** the observer is opt-in: omitting it or passing the inert default leaves results, file
  bytes, wire requests, and HTTP parenting unchanged, and a real callback observer fires on the
  same loopback route.
- **Reachability:** `new surface`; base has no `Blob.Telemetry`, observer parameter, transfer
  emission, or `Pooled.withParent`.
- **Mock shape:** `peer.c` `good11` loopback; in-process recording transfer and HTTP observers
  appending typed events to `IO.Ref` logs; fixed-clock synthetic `Blob.Client` fixture; no model,
  clock assertion, or external network.

### DLT2 — Start/complete records: ordering, success outcomes and bytes, failure outcomes and mapped kinds

- **Actor:** a downstream LeanIn caller with a fresh one-worker started-carrier executor, fresh
  loopback peer, recording `Blob.Telemetry.Observer`, and fixed-clock `Blob.Client PooledM`.
- **Boundary:** public `download` with a non-inert observer over `good11` (omitted length),
  `good8` (declared length `some 8`), `dl3-6` (declared length `some 8`, short second range), and
  `dl5-head-404` (omitted length, HEAD failure); recorded start/attempt/payload/complete events,
  results, destination bytes, parsed peer records.
- **Given:** `chunkSize := 4`, `concurrency := 1`, destination `object.bin`, temporary suffix
  `.part`, default pool config (`destinationRole := none`), and a recording transfer observer per
  independent run.
- **When:** invoke `download`, stop the peer, parse its request rows, inspect destination and
  temporary paths, and snapshot the transfer event log.
- **Then:** common to every run, there is exactly one start event at position 0 and one complete
  event last, all retry events are zero, every attempt/payload lies strictly between them; start
  has direction `.download`, `totalBytes = none`, `rangeCount = none`, `partCount = none`,
  `destinationRole = none`, and `some` canonical root trace (32 lowercase hex nonzero trace id,
  16 lowercase hex nonzero span id); complete has direction `.download`, `trace = some root`,
  `destinationRole = none`, `partCount = 0`, `retries = 0`, `requestBytes = 0`, response bytes
  equal to the sum of attempt response bytes, and `rangeCount` equal to the planned count (0 when
  length discovery failed before planning).
  - `good11` omitted length: result `.ok` `bytesWritten = 11`, `rangeCount = 3`,
    `etag = some "\"etag-a\""`; destination `hello world`; temporary absent; peer has one HEAD and
    three GETs with ranges `bytes=0-3`, `bytes=4-7`, `bytes=8-10`; attempts are `range 0`
    (offset 0, length 4), `range 1` (4, 4), `range 2` (8, 3), all attempt 1, outcome `.success`,
    response bytes 4, 4, 3, with distinct canonical attempt spans under the root trace id; complete
    outcome `.success`, response bytes 11, rangeCount 3.
  - `good8` declared length 8: result `.ok` `bytesWritten = 8`, `rangeCount = 2`, `etag = none`;
    destination `abcdefgh`; temporary absent; peer has two GETs with ranges `bytes=0-3` and
    `bytes=4-7` and no HEAD; attempts are `range 0` (0, 4) and `range 1` (4, 4), both `.success`
    with response bytes 4 and distinct attempt spans; complete outcome `.success`, response bytes
    8, rangeCount 2.
  - `dl3-6` declared length 8: result is `.error (.range cause)` with `cause.index = 1`,
    `cause.range = { offset := 4, length := 4 }`, and `cause.failure` matching
    `.object (.build _)`; destination and temporary path are absent; peer has two GETs with ranges
    `bytes=0-3`, `bytes=4-7`; attempts are `range 0` `.success` with 4 bytes and `range 1`
    `.failure .object` with 2 bytes, both with attempt spans; complete outcome is
    `.failure .object`, response bytes 6, rangeCount 2.
  - `dl5-head-404` omitted length: result is
    `.error (.failure (.object (.decode (Blob.S3.Error.DecodeError.xml (Blob.Xml.Error.parse (Blob.Xml.ParseCode.noElements) "noRoot" 0)))))`
    (the empty 404 HEAD body decodes as an XML decode failure, matching the existing pinned
    `DownloadContract` DL5.3 expectation); destination and temporary path are absent; peer has
    exactly one HEAD; transfer events are start, then complete last once, with zero attempt and
    payload events; complete has outcome `.failure .object` (nullary; `failureKindOf` maps
    `.object (.decode _)` to `.object`), response bytes 0, rangeCount 0, trace root, role none.
- **Why:** the start/complete pair brackets every path, carries only bounded values and the root
  trace, reports accumulated response bytes and planned range counts, and maps range-stream and
  whole-transfer HEAD decode failures to bounded failure kinds.
- **Reachability:** `new surface`; no `Blob.Telemetry` emission or observer parameter exists at base.
- **Mock shape:** `peer.c` modes `good11`, `good8`, `dl3-6`, `dl5-head-404`; in-process recording
  transfer observer; fixed-clock synthetic `Blob.Client`; no model, clock assertion, or external
  network.

### DLT3 — Per-range attempts and payload observations, including a failing range and success control

- **Actor:** a downstream LeanIn caller with fresh one-worker started-carrier executors, fresh
  loopback peers, a recording `Blob.Telemetry.Observer`, and a fixed-clock `Blob.Client PooledM`.
- **Boundary:** public `download` over `good11` (`declaredLength := some 11`), `good8`
  (`declaredLength := some 8`), and `dl3-6` (`declaredLength := some 8`), with `chunkSize := 4`,
  `concurrency := 1`; recorded attempt/payload sequences, results, destination files, peer records.
- **Given:** default pool config (`destinationRole := none`), destination `object.bin`, temporary
  suffix `.part`, and a fresh peer, pool, temporary directory, and log per subcase.
- **When:** invoke `download`, stop the peer, parse its request rows, inspect destination/temporary
  paths, and snapshot the transfer event log.
- **Then:** each subcase emits exactly one attempt per planned range in range order; every attempt
  has `attempt = 1`, `kind = .range index`, planned offset/length (`good11`: `(0,4)`, `(4,4)`,
  `(8,3)`; `good8` and `dl3-6`: `(0,4)`, `(4,4)`), `destinationRole = none`, and a canonical
  attempt trace sharing the root trace id with a span distinct from the root and the other
  attempts. Every payload event has `attempt = 1`, a range kind, direction `.response`,
  `bytes > 0`, `destinationRole = none`, and `trace` exactly equal to its range attempt trace;
  each range has at least one payload and its payload byte sum equals its attempt response bytes;
  total payload bytes equal total attempt response bytes and complete response bytes. Ordering is
  start, all payloads for each range before that range's attempt, each range's attempt before any
  payload for the next range, and complete last.
  - `good11`: attempts are `.success` with response bytes 4, 4, 3; payload sums 4, 4, 3; total 11;
    complete `.success` with response bytes 11, rangeCount 3; result `.ok` `bytesWritten = 11`,
    `rangeCount = 3`; destination `hello world`; temporary absent; peer requests are three GETs
    with ranges `bytes=0-3`, `bytes=4-7`, `bytes=8-10`.
  - `good8`: attempts are `.success` with response bytes 4, 4; payload sums 4, 4; total 8;
    complete `.success` with response bytes 8, rangeCount 2; result `.ok` `bytesWritten = 8`,
    `rangeCount = 2`; destination `abcdefgh`; temporary absent; peer requests are two GETs.
  - `dl3-6`: attempts are range 0 `.success` with 4 bytes and range 1 `.failure .object` with 2
    bytes; payload sums 4 and 2; total 6; complete `.failure .object` with response bytes 6,
    rangeCount 2; result is `.error (.range cause)` with `cause.index = 1`,
    `cause.range = { offset := 4, length := 4 }`, `cause.failure` matching `.object (.build _)`;
    destination and temporary path absent; peer requests are two GETs. Range 0's success and the
    `good11`/`good8` runs are the in-scenario success controls.
- **Why:** every planned range reports one attempt, payload increments are attributed to the exact
  range attempt and trace with positive bytes and exact sums, and a failing range reports its
  received bytes and bounded failure kind.
- **Reachability:** `new surface`; attempt/payload types and download emission are absent at base.
- **Mock shape:** `peer.c` modes `good11`, `good8`, `dl3-6`; in-process recording transfer
  observer; fixed-clock synthetic `Blob.Client`; no model, clock assertion, or external network.

### DLT4 — Transfer observation records are bounded/redacted, with affirmative marker controls

- **Actor:** a downstream LeanIn caller with fresh one-worker started-carrier executors, fresh
  loopback peers, a recording `Blob.Telemetry.Observer`, and a marker-bearing `Blob.Client
  PooledM` / destination fixture.
- **Boundary:** public `download` over `good11` (declared length 11, success) and `dl3-6`
  (declared length 8, range failure) using marker-bearing endpoint, credentials, object
  bucket/key, destination filename, and temporary suffix; all emitted transfer record reprs and
  projected field texts; parsed peer request records and destination filesystem paths as
  affirmative input controls.
- **Given:** marker strings `"http://"`, `"127.0.0.1"`, `"AKIDEXAMPLE"`,
  `"contract-secret-value"`, `"marker-bucket-name"`, `"marker-object-key"`,
  `"marker-destination-path.bin"`, `"marker-temp-suffix"`, `"X-Amz-"`, and `"Authorization"`;
  endpoint `http://127.0.0.1:<port>`; credentials `AKIDEXAMPLE` / `contract-secret-value`; object
  `{ bucket := "marker-bucket-name", key := "marker-object-key" }`; destination
  `<tmp>/marker-destination-path.bin` with temporary suffix `.marker-temp-suffix`;
  `chunkSize := 4`, `concurrency := 1`, default pool config; a synthetic record-like control
  string carrying all markers; and positive bounded-field expectations (`download`, `range`,
  `success`/`failure`, canonical trace hex, `responseBytes`, `offset`).
- **When:** for each run, invoke `download` with the recording observer, stop the peer, parse its
  request rows, check destination/temporary paths and peer paths, snapshot the event log, and
  compute each event's complete `repr` and projected field text; run the same
  `containsSubstr` detector over every event repr, every projected field text, the synthetic
  control, and the bounded-field expectations.
- **Then:** the detector finds every marker individually in the synthetic control string; real
  event reprs are non-empty in both runs, include `download`, `range`, the expected outcome text
  (`success` / `failure`), the root trace id and span id, and bounded numeric field names
  (`responseBytes`, `offset`); parsed peer requests are non-empty and every wire path is exactly
  `/marker-bucket-name/marker-object-key` in both runs; the success run writes `hello world` to
  the marker-destination path and leaves no temporary file; the failure run leaves the marker
  destination and marker-temporary path absent; the fixture client carries the marker credential
  values. No emitted event repr and no projected field text in either run contains any marker
  string. The success run's complete record is `.success` with response bytes 11, rangeCount 3;
  the failure run's complete record is `.failure .object` with response bytes 6, rangeCount 2;
  both runs satisfy the DLT2/DLT3 ordering and byte-sum relations on their own logs, with attempt
  traces and payload sums (`good11`: 4, 4, 3; `dl3-6`: 4, 2).
- **Why:** raw URLs, credentials, bucket/key names, paths, temporary suffixes, signed-header text,
  and provider messages cannot leak through the bounded transfer observation records, verified by
  a marker detector with both a synthetic affirmative control and live input controls.
- **Reachability:** `new surface`; no `Blob.Telemetry`/observer emission exists at base and base
  `Download.lean` has no transfer observation records.
- **Mock shape:** `peer.c` modes `good11`, `dl3-6`; marker-bearing synthetic `Blob.Client` and
  destination fixture; in-process recording transfer observer; no model, clock assertion, or
  external network.

### DLT5 — Attempt spans parent HTTP lifecycles, HEAD parents to the root, and destinationRole reaches both seams

- **Actor:** a downstream LeanIn caller importing `Blob`, `Blob.S3.Object`,
  `BlobTransferLeanin.Download`, `BlobTransportLeanin`, and `Http.Telemetry`, with fresh
  one-worker started-carrier executors, fresh loopback peers, a recording transfer observer, a
  recording HTTP observer, and a fixed-clock `Blob.Client PooledM`.
- **Boundary:** public `download` with both non-inert transfer observer and
  `Pooled.Config.telemetry := recording HTTP observer`, with `Pooled.Config.destinationRole := some
  role` (role-set run, `good11` omitted length) and default `none` (role-unset control run,
  `good8` declared length 8); transfer traces/roles, HTTP lifecycle records (`requestId`, `parent`,
  `destinationRole`, method, outcome, callback order, preparation headers), and parsed peer
  requests.
- **Given:** `role = (Http.Telemetry.DestinationRole.of? "storage.read").get!` (asserted `some`);
  `chunkSize := 4`, `concurrency := 1`, default object `bucket`/`key`, destination `object.bin`,
  temporary suffix `.part`; role-set config `{ ({} : Pooled.Config) with telemetry :=
  recordingObserver httpLog, destinationRole := some role }`; role-unset config
  `{ ({} : Pooled.Config) with telemetry := recordingObserver httpLog2 }`; fresh peer, pool,
  executor, temporary directory, and logs per run.
- **When:** run the role-set scenario over `good11`, then the unset control over `good8`; invoke
  `download`, stop the peer, parse its request rows, snapshot both logs, group HTTP records into
  lifecycles by `requestId`, and read transfer events in order.
- **Then:** role-set result is `.ok` `bytesWritten = 11`, `rangeCount = 3`,
  `etag = some "\"etag-a\""`; destination `hello world`; peer requests are HEAD plus three GETs
  with ranges `bytes=0-3`, `bytes=4-7`, `bytes=8-10`; transfer events bracket start/complete with
  range attempts and payloads (`good11` sums 4, 4, 3), every transfer event has
  `destinationRole == some role`, start/complete carry the canonical root trace, and attempts
  carry distinct canonical attempt spans under the root trace id. The HTTP log has exactly four
  lifecycles with distinct nonzero `requestId`s, each with the five callbacks in order, one
  shared `requestId`, and no preparation headers; lifecycle methods in order are HEAD, GET, GET,
  GET with response outcomes 200, 206, 206, 206; every record of every lifecycle carries
  `destinationRole == some role`; every record of the HEAD lifecycle has `parent == some root`
  (exact `TraceContext` equality to the transfer root), and every record of GET lifecycle i
  (i = 0, 1, 2) has `parent == attempt_i.trace` (exact equality to that range's attempt trace,
  with the three attempt traces distinct). The unset control result is `.ok` `bytesWritten = 8`,
  `rangeCount = 2`, `etag = none`; destination `abcdefgh`; peer requests are exactly two GETs
  for ranges `bytes=0-3`, `bytes=4-7` with no HEAD; every transfer event has
  `destinationRole == none` with the same root/attempt trace relations; its HTTP log has exactly
  two GET lifecycles with distinct nonzero `requestId`s, the five callbacks in order, every
  record `destinationRole == none`, every record of GET lifecycle i parented exactly to
  `attempt_i.trace`, and response outcomes 206. No assertion depends on elapsed time or on
  process-global `requestId` values across runs.
- **Why:** transfer attempt spans and the root are carried through `Pooled.withParent` into
  `CallOptions.parent` so every HTTP client callback reports the exact transfer parent, and the
  configured destination role flows to both transfer and HTTP observation records while an unset
  role remains `none`.
- **Reachability:** `new surface`; download transfer spans/emission and `Pooled.withParent` are
  absent at base under any name.
- **Mock shape:** `peer.c` modes `good11`, `good8`; in-process recording transfer and HTTP
  observers; fixed-clock synthetic `Blob.Client`; no model, clock/elapsed assertion, or external
  network.
