# LeanIn upload telemetry contracts

These contracts state what a downstream caller observes at the public boundary of
`Blob.Transfer.Leanin.uploadFile` when a `Blob.Telemetry.Observer` is supplied or omitted, and how
that observer's traces, retries, request payload increments, and destination role interact with
`Pooled.Config.telemetry`, `Pooled.Config.destinationRole`, and the HTTP client lifecycles behind
a pooled upload.

The consumer (`UploadTelemetryContract.lean`, built as `blob-transfer-leanin-upload-telemetry-check`
and executed by `run.sh` with the compiled loopback peer and artifact directory) imports `Blob`,
`Blob.Transfer`, `Blob.S3`, `Blob.S3.Multipart`, `Blob.Xml`, `Blob.Telemetry`,
`BlobTransferLeanin.Upload`, `BlobTransportLeanin`, and `Http.Telemetry`. It builds each `Pooled`
with `Pooled.create` over a fresh started-carrier executor, supplies a fixed-clock synthetic
`Blob.Client PooledM`, and invokes `uploadFile client env object source options observer` (or the
omitted-observer form) through `runPooled` from the unpinned caller with a caller-owned `FileEnv`
and a fresh source file in a temporary directory. Every run closes its pool with `Pooled.close`
while carriers still run, then stops and joins the carriers, drains the peer with `REPORT`/`END`,
shuts down the blocking pool, and removes its temporary directories. Every run gets its own fresh
peer, pool, executor, temporary directory, and logs.

Each run uses a fresh scripted loopback peer (`peer.c`) bound only to `127.0.0.1` on an ephemeral
port, started with one of `up1`, `up2`, or `up3`. The peer reports structured records
`PORT <port>`, `REQUEST <id> <method> <path> <query|-> <x-amz-content-sha256|-> <content-length|->`,
`BODY <id> <path>`, `ETAG <id> <partNumber> <etag>`, `MAX_CONCURRENT <n>`,
`UPLOAD_ID <id> <uploadId>`, `ERROR <id> <code> <message>`, `ABORT <uploadId>`, and `END <count>`;
the consumer parses these into typed records bound by method, path, query, headers, request id,
body bytes, ETags, provider errors, upload identifier, and END count, rather than matching tokens
in concatenated text. The synthetic client uses endpoint `http://127.0.0.1:<port>` with region
`test`, credentials `AKIDEXAMPLE` / `contract-secret-value`, fixed clock `20240101 000000`, and
object `{ bucket := "bucket", key := "key" }` (the peer accepts object requests only at
`/bucket/key`). Deterministic source bytes come from `fixtureBytes`: 11 bytes for single-`PUT`
scenarios and 6 MiB (6,291,456 bytes) for multipart scenarios, where options are
`{ partSize := 5 * 1024 * 1024, maxAttempts := 2, multipartThreshold := 0 }` giving part 1
offset 0 length 5,242,880 and part 2 offset 5,242,880 length 1,048,576; concurrent `up2` runs use
`concurrency := 2` so both part workers issue requests and the peer gate overlaps them, while
`up3` runs use `concurrency := 1` for deterministic part ordering. Multipart runs use a one-worker
pool with `{ maxConnections := 2 }`.

The recording transfer observer is an in-process `Blob.Telemetry.Observer` with all five callbacks
appending typed `TransferEvent` records to a `Std.Mutex`-guarded array; the recording HTTP
observer mirrors `SeamContract.lean` and appends typed `TelemetryRecord` rows (`onClientStart`,
`prepareHop`, `prepareAttempt`, `onAttempt`, `onClientComplete`) to a `Std.Mutex`-guarded array.
`prepareHop` and `prepareAttempt` return `#[]`. Each HTTP lifecycle is partitioned by distinct
nonzero `requestId` and must contain exactly one of each callback kind in order. No model, external
network, clock, or elapsed-time assertion is involved; line-reader timeouts are watchdogs only.

The check prints one `PASS` or `FAIL` line per assertion and exits nonzero on any mismatch; a case
that silently skips is a defect. `run.sh` keeps the existing upload check unchanged, then builds
and runs this telemetry check with the same compiled peer and artifact directory.

## Base revision observation

Observed at base revision `2c2502a7e28e5b0ee69d7bed1f8df373c5c24779`, in an isolated archive copy
outside the worktree:

```
$ base=$(mktemp -d /tmp/b1-s3-base.XXXXXX)
$ (git -C /home/maren/scidonia/sc-blob-lean archive 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779) | tar -x -C "$base"
exit 0
$ sha256sum "$base/Blob.lean" "$base/packages/transfer-leanin/BlobTransferLeanin/Upload.lean" "$base/packages/transport-leanin/BlobTransportLeanin/Pooled.lean" "$base/tests/transfer-leanin-upload/UploadContract.lean" "$base/tests/transfer-leanin-upload/peer.c"
caa221247d376bf9b472c9cfa9fefd3337727950debda0f1f45df4812744c2ad  /tmp/b1-s3-base.UBsEqF/Blob.lean
2ec61c8a23e4417c637d0f0311407ef29ff6477e04612c84bd9acc0f2dc61709  /tmp/b1-s3-base.UBsEqF/packages/transfer-leanin/BlobTransferLeanin/Upload.lean
58d42cdf92076e92bdd2d440c1201dd29cffba229dce304efa37deae6f3b6f30  /tmp/b1-s3-base.UBsEqF/packages/transport-leanin/BlobTransportLeanin/Pooled.lean
26fccffef6edb2d7b791066584fdb6cb24765afb5003087484750a22aa99ec50  /tmp/b1-s3-base.UBsEqF/tests/transfer-leanin-upload/UploadContract.lean
7f3a32e505a95bcbe04cea4328ad154b2a9b9ee9232e0e09746ad19bd116968e  /tmp/b1-s3-base.UBsEqF/tests/transfer-leanin-upload/peer.c
```

Retained at the archive copy: `test ! -e "$base/Blob/Telemetry.lean"` exits 0;
`grep -c '^import Blob\.Telemetry$' "$base/Blob.lean"` prints `0` and exits 1;
`grep -n -E '^def uploadFile|observer|Observer|Blob\.Telemetry|withParent|emitUpload' "$base/packages/transfer-leanin/BlobTransferLeanin/Upload.lean"`
prints only `416:def uploadFile` and exits 0;
`grep -n -E 'withParent|CallOptions\.parent|impl\.parent' "$base/packages/transport-leanin/BlobTransportLeanin/Pooled.lean"`
has no output and exits 1.

The intended upload telemetry boundary is absent at this base under any name: there is no
`Blob.Telemetry` module, no observer parameter on `uploadFile`, no upload transfer
start/attempt/retry/payload/complete emission, and no `Pooled.withParent`. No pre-fix assertion
red is reached and no reconstructed cut is staged; the contract is pinned by a green run on the
implemented tree. Reachability for all six scenarios is `new surface`.

### Absence evidence (search detector)

```
$ git -C /home/maren/scidonia/sc-blob-lean show 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779:Blob/Telemetry.lean
fatal: path 'Blob/Telemetry.lean' does not exist in '2c2502a7e28e5b0ee69d7bed1f8df373c5c24779'
exit 128
$ git -C /home/maren/scidonia/sc-blob-lean show 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779:Blob.lean | grep -c '^import Blob\.Telemetry$'
0
exit 1
$ git -C /home/maren/scidonia/sc-blob-lean grep -n -E 'namespace Blob\.Telemetry|TransferStart|TransferComplete|AttemptObservation|RetryObservation|PayloadObservation|onTransferStart|onTransferComplete|onRetry' 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779 -- '*.lean'
2c2502a7e28e5b0ee69d7bed1f8df373c5c24779:tests/transport-leanin-async/AsyncContract.lean:2555:    onRetry := fun observation =>
2c2502a7e28e5b0ee69d7bed1f8df373c5c24779:tests/transport-leanin-async/AsyncContract.lean:2557:        kind := "onRetry"
2c2502a7e28e5b0ee69d7bed1f8df373c5c24779:tests/transport-leanin-async/AsyncContract.lean:2707:      observer.onRetry
2c2502a7e28e5b0ee69d7bed1f8df373c5c24779:tests/transport-leanin-pooled/PooledContract.lean:1256:    onRetry := fun observation =>
2c2502a7e28e5b0ee69d7bed1f8df373c5c24779:tests/transport-leanin-pooled/PooledContract.lean:1258:        kind := "onRetry"
2c2502a7e28e5b0ee69d7bed1f8df373c5c24779:tests/transport-leanin-pooled/PooledContract.lean:1339:      observer.onRetry
exit 0
$ git -C /home/maren/scidonia/sc-blob-lean grep -n -E 'Blob\.Telemetry|Observer|onTransferStart|onTransferComplete|onRetry|onPayload|emitUpload|emitAttempt|emitPayload' 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779 -- packages/transfer-leanin
(no output)
exit 1
$ git -C /home/maren/scidonia/sc-blob-lean show 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779:packages/transfer-leanin/BlobTransferLeanin/Upload.lean | grep -n -E '^def uploadFile|observer|Observer|Blob\.Telemetry|withParent|emitUpload'
416:def uploadFile
exit 0
$ git -C /home/maren/scidonia/sc-blob-lean grep -n '^def uploadFile' 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779 -- packages/transfer-leanin/BlobTransferLeanin/Upload.lean
2c2502a7e28e5b0ee69d7bed1f8df373c5c24779:packages/transfer-leanin/BlobTransferLeanin/Upload.lean:416:def uploadFile
exit 0
$ git -C /home/maren/scidonia/sc-blob-lean grep -n -E 'withParent|CallOptions\.parent|impl\.parent' 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779 -- packages/transport-leanin/BlobTransportLeanin/Pooled.lean
(no output)
exit 1
$ git -C /home/maren/scidonia/sc-blob-lean grep -n -E 'Blob\.Transfer\.Leanin\.uploadFile|uploadFile ' 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779 -- tests/transfer-leanin-upload
(only the base UploadContract.contract.md prose and UploadContract.lean's five-argument `uploadFile client env object source options` call at line 513)
exit 0
```

The `onRetry`/`Observer` hits in the broad Lean search are the transport-level HTTP
`Http.Telemetry.Observer` contract tests in `tests/transport-leanin-async` and
`tests/transport-leanin-pooled`; they define no transfer observation type or upload boundary. The
base `uploadFile` declaration is the five-argument shape at lines 416-424:

```
def uploadFile
    (client : Blob.Client Blob.Transport.Leanin.PooledM)
    (env : FileEnv)
    (object : Blob.S3.ObjectRef)
    (source : String)
    (options : Blob.Transfer.UploadOptions := {}) :
    Blob.Transport.Leanin.PooledM
      (Except Blob.Transfer.Failure Blob.Transfer.UploadResult) := fun pooled => do
```

There is no trailing observer parameter, no `Blob.Telemetry` reference, no transfer emission, and
no `withParent` in the base upload or pooled source, and no caller passes an observer argument.

### Detector-validity control (separate role, same detector)

The same `git show` / `git grep` detector finds existing base upload symbols, contracts, and peer
modes byte-pinned to the archive hashes above:

```
$ git -C /home/maren/scidonia/sc-blob-lean show 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779:packages/transfer-leanin/BlobTransferLeanin/Upload.lean >/dev/null
exit 0
$ git -C /home/maren/scidonia/sc-blob-lean show 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779:tests/transfer-leanin-upload/UploadContract.lean | grep -n -E 'uploadFile |UP1|UP2|UP3|UP4|UP5|runUpload' | head -30
513:      (uploadFile state.client state.env object source options)))
598:/-! ## UP1 — single streaming PUT route -/
609:    withPeer reporter "UP1 peer" executable "up1" artifactDir fun peer => do
...
exit 0
$ git -C /home/maren/scidonia/sc-blob-lean show 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779:tests/transfer-leanin-upload/peer.c | grep -n -E 'up1|up2|up3' | head -20
18: * The script is the first argument (`up1`, `up2`, `up3`, `up4`, `up5`) and the artifact
23: *   up1  single PUT: POST/DELETE and other routes are refused; PUT /bucket/key returns 200.
24: *   up2  create returns upload-up2; part 1 returns 200 with ETag "etag-1"; part 2's first
29: *   up3  create returns upload-up3; part 1 returns 200 with ETag "etag-ok"; part 2 returns
...
exit 0
```

The existing base upload contract suite was not built or run from the isolated archive copy:
`test -d "$base/.lake"` exits 1, and materializing the pinned dependencies there would require
network resolution. This detector-validity role is carried by the byte-pinned existing files and
operations found by the same search detector above, not by the absence probes; the existing
upload check (144 checks) and the download/seam/telemetry/write-count suites remain green controls
on the tree.

### Equivalent-exposure-under-another-name check

```
$ git -C /home/maren/scidonia/sc-blob-lean grep -n -E 'observer|Observer|Callback|onStart|onComplete|onRetry|onTransfer|transfer.*telemetry|telemetry.*transfer' 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779 -- packages/transfer-leanin Blob tests/transfer-leanin-upload
2c2502a7e28e5b0ee69d7bed1f8df373c5c24779:Blob/Azure/Client.lean:1063:is readable, which keeps the ordinary close behavior and lets a live transport observer record
exit 0
```

The sole hit is a prose comment in `Blob/Azure/Client.lean` describing an HTTP transport observer
recording provider stream bytes; it defines no transfer observation type, callback, or parameter.
`Blob.Telemetry` and all transfer observation types/callbacks are absent; base `Upload.lean` has no
observer parameter and no telemetry emission; `Blob.Transfer.UploadOptions` and
`Blob.Transfer.UploadResult` are value-only; `Blob.Transfer.Std` and legacy direct LeanIn routes
are untelemetried; no wrapper upload or route accepts a callback or observer. The base transport
seam `Http.Telemetry` and `Pooled.Config.telemetry`/`destinationRole` are transport-level HTTP
records only: base `Upload.lean` neither imports nor emits `Blob.Telemetry`, and there is no
upload transfer start/attempt/retry/payload/complete record or per-attempt trace parent under
another name.

## Scenarios

### ULT1 — Inert default leaves upload behavior unchanged, runs no callbacks, and sets no HTTP parent

- **Actor:** a downstream LeanIn caller importing `Blob`, `Blob.S3.Object`,
  `BlobTransferLeanin.Upload`, and `BlobTransportLeanin`, with fresh one-worker started-carrier
  executors, a fresh `up1` loopback peer per run, a fresh temporary directory with an 11-byte
  source file, and a fixed-clock `Blob.Client PooledM` fixture.
- **Boundary:** public `Blob.Transfer.Leanin.uploadFile` called with the omitted default observer,
  explicit `({} : Blob.Telemetry.Observer)` and `Observer.inert`, and a recording detector
  observer, optionally alongside `Pooled.Config.telemetry := recording HTTP observer` with default
  `destinationRole := none`; parsed peer request records, captured request body bytes, and
  observer logs.
- **Given:** `up1`, `options := ({} : Blob.Transfer.UploadOptions)`, an 11-byte source file in a
  fresh temporary directory, object `{ bucket := "bucket", key := "key" }`, and a fresh peer,
  executor, pool, temporary directory, and logs per run.
- **When:** five independent runs: (1) baseline with omitted observer and default pool; (2)
  omitted observer with a recording HTTP observer; (3) explicit `({} : Blob.Telemetry.Observer)`
  with a fresh HTTP observer; (4) explicit `Observer.inert` without an HTTP observer; (5) a
  detector observer with all five callbacks appending to a transfer event log. Each run invokes
  `uploadFile`, drains the peer with `REPORT`/`END`, parses its request and captured body, and
  snapshots observer logs.
- **Then:** baseline result is `.ok` with `bytesRead = 11`, `partCount = 1`, `etag = none`; the
  peer has exactly one request bound to method `PUT`, path `/bucket/key`, empty query,
  `x-amz-content-sha256 = "UNSIGNED-PAYLOAD"`, content length `11`; captured body equals the
  source; `END` count is `1`. Every other run's result, parsed peer request fields, captured body
  bytes, and END count are field-equal to baseline. HTTP runs partition into exactly one lifecycle
  with one nonzero `requestId`, the five callbacks in order `onClientStart`, `prepareHop`,
  `prepareAttempt`, `onAttempt`, `onClientComplete`, one shared `requestId`, no preparation
  headers, method `PUT`, response outcome `200`, and every record carries `parent = none` and
  `destinationRole = none`; the normalized explicit-inert HTTP log (port and process-global
  `requestId` stripped) is field-equal to the omitted-observer HTTP log. Both inert observers have
  all five callback fields `none` and `isInert == true`. The detector log has exactly one start,
  one `.whole` attempt (`attempt = 1`, offset 0, length 11, outcome `.success`,
  `bytes.requestBytes = 11`), at least one positive payload event with direction `.request` whose
  sum is `11`, zero retry events, and one complete (`outcome = .success`,
  `bytes.requestBytes = 11`, `partCount = 1`, `retries = 0`); start is first and complete last,
  all events carry canonical traces and `destinationRole = none`, and the snapshot equals
  baseline.
- **Why:** the observer is opt-in: omitting it or passing the inert default leaves results,
  request bodies, wire requests, and HTTP parenting unchanged, and a real callback observer fires
  on the same route.
- **Reachability:** `new surface`; base has no `Blob.Telemetry`, observer parameter, transfer
  emission, or `Pooled.withParent`.
- **Mock shape:** `peer.c` `up1` loopback; in-process recording transfer and HTTP observers
  appending typed events to guarded logs; fixed-clock synthetic `Blob.Client`; no model, clock
  assertion, or external network.

### ULT2 — Single PUT `.whole` attempt, start/complete ordering, request bytes, and success outcome

- **Actor:** a downstream LeanIn caller with a fresh one-worker started-carrier executor, fresh
  `up1` loopback peer, an 11-byte source file in a fresh temporary directory, a recording
  `Blob.Telemetry.Observer`, and a fixed-clock `Blob.Client PooledM` fixture.
- **Boundary:** public `uploadFile` with a non-inert observer over `up1` (single streaming `PUT`,
  default options); recorded start/attempt/payload/complete sequence, result, parsed peer request
  and captured body.
- **Given:** `up1`, object `{ bucket := "bucket", key := "key" }`, 11-byte source,
  `options := ({} : Blob.Transfer.UploadOptions)`, default pool config (`destinationRole := none`),
  recording transfer observer, and no HTTP observer.
- **When:** invoke `uploadFile`, drain the peer with `REPORT`/`END`, parse its request and
  captured body, and snapshot the transfer event log.
- **Then:** exactly one start event at position 0 and one complete event last; every
  payload/attempt lies strictly between them; start has direction `.upload`, `totalBytes = none`,
  `rangeCount = none`, `partCount = none`, `destinationRole = none`, and `some` canonical root
  trace (32 lowercase hex nonzero trace id, 16 lowercase hex nonzero span id); complete has
  direction `.upload`, outcome `.success`, `trace = some root`, `destinationRole = none`,
  `rangeCount = 0`, `partCount = 1`, `retries = 0`, `requestBytes = 11`, and response bytes 0.
  Exactly one attempt is `kind = .whole`, `attempt = 1`, `offset = 0`, `length = 11`,
  outcome `.success`, `bytes.requestBytes = 11`, `destinationRole = none`, with a canonical
  attempt trace under the root trace id whose span differs from the root span. Every payload has
  `kind = .whole`, `attempt = 1`, direction `.request`, `bytes > 0` and at most 1 MiB,
  `destinationRole = none`, trace equal to the attempt trace, at least one payload occurs, the
  payload sum equals `11`, equals the attempt and complete request bytes, all payloads precede the
  attempt event, no zero-byte payload exists, and retry count is `0`. Result is `.ok` with
  `bytesRead = 11`, `partCount = 1`, `etag = none`; peer has one request `PUT /bucket/key`, empty
  query, `UNSIGNED-PAYLOAD`, content length `11`, captured body equal to source, and END count `1`.
- **Why:** a single streaming upload reports one whole-transfer attempt whose observed request
  payload increments sum to the file length, bracketed by one start and one complete record with
  the actual byte count and outcome.
- **Reachability:** `new surface`; no `Blob.Telemetry` emission or observer parameter exists at base.
- **Mock shape:** `peer.c` `up1` loopback; in-process recording transfer observer; fixed-clock
  synthetic `Blob.Client`; no model, clock assertion, or external network.

### ULT3 — Multipart part attempts, payload request bytes, retry observation, and terminal success (`up2`)

- **Actor:** a downstream LeanIn caller with a fresh one-worker started-carrier executor, fresh
  `up2` loopback peer, a 6 MiB source file in a fresh temporary directory, a recording
  `Blob.Telemetry.Observer`, and a fixed-clock `Blob.Client PooledM` fixture.
- **Boundary:** public `uploadFile` with a non-inert observer over `up2` with
  `options := { partSize := 5 * 1024 * 1024, concurrency := 2, maxAttempts := 2,
  multipartThreshold := 0 }`; recorded start/attempt/retry/payload/complete sequence, result, and
  peer requests/ETags/completion body.
- **Given:** `up2`, object `{ bucket := "bucket", key := "key" }`, 6 MiB deterministic source
  file, two parts (part 1 offset 0 length 5,242,880; part 2 offset 5,242,880 length 1,048,576),
  pool config `{ maxConnections := 2 }`, default destination role `none`, recording transfer
  observer, and no HTTP observer.
- **When:** invoke `uploadFile`, drain the peer with `REPORT`/`END`, parse requests/ETags/completion
  body, and snapshot the transfer event log.
- **Then:** start is event 0 and complete is the last event; every payload/attempt/retry lies
  strictly between; start has direction `.upload`, `totalBytes = none`, `rangeCount = none`,
  `partCount = none`, `trace = some root`, `destinationRole = none`, canonical root; complete has
  direction `.upload`, outcome `.success`, `trace = some root`, `destinationRole = none`,
  `rangeCount = 0`, `partCount = 2`, `retries = 1`, `bytes.requestBytes = 7,340,032`. Exactly
  three attempts exist: part 1 attempt 1 (`kind = .part 1`, offset 0, length 5,242,880, success,
  5,242,880 bytes), part 2 attempt 1 (`kind = .part 2`, attempt 1, offset 5,242,880, length
  1,048,576, `.failure .service`, 1,048,576 bytes), part 2 attempt 2 (`kind = .part 2`, attempt
  2, same offset/length, success, 1,048,576 bytes); all have role none and canonical attempt
  traces sharing the root trace id with spans distinct from the root and each other; part 2
  attempt 1 precedes part 2 attempt 2. Exactly one retry event: `kind = .part 2`, `attempt = 1`,
  `nextAttempt = 2`, outcome `.failure .service`, trace equal to part 2 attempt 1’s trace, role
  none; it occurs after part 2 attempt 1 and before any payload or attempt event for part 2
  attempt 2, with no retry for part 1 or successful attempts. Every payload is request-direction,
  positive and at most 1 MiB, role none, traced to its `(kind, attempt)` recorded attempt (none
  for create/complete); each attempt’s payloads precede its attempt event and sum to its request
  bytes (part 1: 5,242,880; part 2 attempts 1 and 2: 1,048,576 each), and total payload bytes
  equal attempt and complete request bytes (`7,340,032`). Result is `.ok` with `bytesRead =
  6,291,456`, `partCount = 2`, `etag = none`. Peer has exactly five requests: one create POST
  `/bucket/key` query `uploads`, one part 1 PUT (`partNumber=1`, `uploadId=upload-up2`, length
  5,242,880, body equal to part 1 slice), two part 2 PUTs (`partNumber=2`, length 1,048,576, body
  equal to part 2 slice, ascending request id), and one complete POST (`uploadId=upload-up2`,
  body naming parts 1 and 2 with peer ETags `"etag-1"` and `"etag-2"` in order); no DELETE/abort
  request and no ABORT peer record; END count 5.
- **Why:** concurrent multipart upload reports one attempt per try with its own span and request
  byte count, emits a retry only between a retryable failed attempt and its successor, and ends
  with a complete record carrying summed bytes, part count, and retry count.
- **Reachability:** `new surface`; attempt/retry/payload types and upload emission are absent at base.
- **Mock shape:** `peer.c` `up2` loopback; in-process recording transfer observer; fixed-clock
  synthetic `Blob.Client`; no model, clock assertion, or external network.

### ULT4 — Exhausted multipart part failure (`up3`): all attempts, retry, terminal failure kind, and typed `Failure.part` preserved

- **Actor:** a downstream LeanIn caller with a fresh one-worker started-carrier executor, fresh
  `up3` loopback peer, a 6 MiB source file in a fresh temporary directory, a recording
  `Blob.Telemetry.Observer`, and a fixed-clock `Blob.Client PooledM` fixture.
- **Boundary:** public `uploadFile` with a non-inert observer over `up3` with
  `options := { partSize := 5 * 1024 * 1024, concurrency := 1, maxAttempts := 2,
  multipartThreshold := 0 }` (concurrency 1 gives deterministic part ordering); recorded
  start/attempt/retry/payload/complete sequence, typed result failure, peer create/part/abort
  requests.
- **Given:** `up3`, object `{ bucket := "bucket", key := "key" }`, 6 MiB deterministic source
  file (part 1 offset 0 length 5,242,880; part 2 offset 5,242,880 length 1,048,576), pool config
  `{ maxConnections := 2 }`, default role `none`, recording transfer observer, and no HTTP
  observer.
- **When:** invoke `uploadFile`, drain the peer with `REPORT`/`END`, parse requests/ETags/error
  documents/abort, and snapshot the transfer event log.
- **Then:** start first and complete last once; start has direction `.upload`, `totalBytes =
  none`, `rangeCount = none`, `partCount = none`, `trace = some root`, `destinationRole = none`,
  canonical root; complete has direction `.upload`, outcome `.failure .service`, trace root, role
  none, `rangeCount = 0`, `partCount = 2`, `retries = 1`, `bytes.requestBytes = 7,340,032`.
  Exactly three attempts: part 1 attempt 1 success (5,242,880 bytes), part 2 attempt 1 and part 2
  attempt 2 both `.failure .service` (1,048,576 bytes each), all with planned offsets/lengths,
  role none, distinct canonical attempt traces under the root trace id; part 2 attempt 1 precedes
  part 2 attempt 2. Exactly one retry (`kind = .part 2`, attempt 1, nextAttempt 2, outcome
  `.failure .service`, trace equal to part 2 attempt 1, role none), after part 2 attempt 1 and
  before any event of part 2 attempt 2, with no retry after exhausted attempt 2 and none for part
  1. Every payload is request-direction, positive and at most 1 MiB, role none, traced to its
  recorded attempt, precedes its attempt, and per-attempt sums are 5,242,880 / 1,048,576 /
  1,048,576 with total 7,340,032 equal to complete request bytes; no payload exists for create,
  complete, or abort. Result is `.error (.part { partNumber := 2, offset := 5,242,880, length :=
  1,048,576, failure := .object (.service _) })`, asserting the parsed part number/offset/length
  and `.object (.service _)` response with class `.retryable`, code `InternalError`, and message
  `internal failure` bound to the peer document. Peer has exactly five requests: one create POST,
  one part 1 PUT 200 with ETag `"etag-ok"`, two part 2 PUTs 500 with error documents
  `InternalError`/`internal failure`, and one abort DELETE (`uploadId=upload-up3`, empty body,
  peer `ABORT upload-up3`); no completion POST; captured bodies equal the corresponding part
  slices; END count 5. The abort request is not a transfer attempt or payload event.
- **Why:** an exhausted retryable failure is observed at every attempt with its span and byte
  count, emits a retry only when another attempt follows, reports a bounded failure kind rather
  than free-form provider text, and still returns the exact typed part failure while abort
  cleanup stays untelemetried as an attempt.
- **Reachability:** `new surface`; upload transfer emission and failure-kind mapping are absent at base.
- **Mock shape:** `peer.c` `up3` loopback; in-process recording transfer observer; fixed-clock
  synthetic `Blob.Client`; no model, clock assertion, or external network.

### ULT5 — Transfer observation records are bounded/redacted, with affirmative marker controls

- **Actor:** a downstream LeanIn caller with fresh one-worker started-carrier executors, fresh
  loopback peers (`up1` success and `up3` failure), a marker-bearing `Blob.Client PooledM` and
  marker-named source file fixture, and a recording `Blob.Telemetry.Observer`.
- **Boundary:** public `uploadFile` over `up1` (11-byte success) and `up3` (6 MiB multipart part
  failure) with marker-bearing endpoint, credentials, source filename, upload id, and provider
  error text; all emitted transfer records and their complete `repr`/projected field texts; peer
  request/error records and source file path as affirmative input controls.
- **Given:** marker strings `"http://"`, `"127.0.0.1"`, `"AKIDEXAMPLE"`,
  `"contract-secret-value"`, `"marker-source-file.bin"`, `"upload-up3"`, `"InternalError"`,
  `"internal failure"`, `"UNSIGNED-PAYLOAD"`, `"Authorization"`, and `"X-Amz-"`; endpoint
  `http://127.0.0.1:<port>`; credentials `AKIDEXAMPLE` / `contract-secret-value`; object
  `{ bucket := "bucket", key := "key" }`; source `dir / "marker-source-file.bin"` (11 bytes for
  `up1`, 6 MiB for `up3`); `up3` upload id `upload-up3` and part 2 error text
  `InternalError`/`internal failure`; a synthetic record-like control string carrying all
  markers; and positive bounded-field expectations (`upload`, `part`, `whole`, `success`,
  `failure`, `service`, canonical trace hex, `requestBytes`, `offset`).
- **When:** for each run, invoke `uploadFile` with the recording observer, drain the peer and parse
  its records, check the source path and captured bodies, snapshot the event log, and compute
  each event’s complete `repr` and projected field text; run the same `containsSubstr` detector
  over every event repr, every projected field text, the synthetic control, and the
  bounded-field expectations.
- **Then:** the detector finds every marker individually in the synthetic control string; real
  event reprs are non-empty in both runs, include `upload`, the run’s bounded outcome/kind tokens
  (`whole`/`success` for the success run; `part`/`failure`/`service` for the failure run), the
  root trace id and span id, and bounded numeric field names (`requestBytes`, `offset`). The
  marker-named source file exists at its path with the expected bytes in both runs; the `up1`
  peer request carries `/bucket/key` and `UNSIGNED-PAYLOAD` and its captured body equals the
  marker source bytes; the `up3` peer records carry `uploadId=upload-up3` query and `ABORT
  upload-up3` and two `ERROR` records carrying `InternalError`/`internal failure` for the two
  part 2 attempts; the fixture client carries the marker credential values. No emitted event repr
  and no projected field text in either run contains any marker string. The success run’s
  complete record is `.success` with request bytes `11`, partCount `1`; the failure run satisfies
  the ULT4 relations (complete `.failure .service`, request bytes `7,340,032`, partCount `2`,
  retries `1`); both satisfy the ULT2/ULT3 byte and ordering relations on their own logs.
- **Why:** raw source paths, URLs, credentials, upload identifiers, signed-header text, and
  provider messages cannot leak through the upload observation seam, verified by a marker
  detector with both a synthetic affirmative control and live input controls.
- **Reachability:** `new surface`; no `Blob.Telemetry`/observer emission exists at base and base
  `Upload.lean` has no upload observation records.
- **Mock shape:** `peer.c` `up1` and `up3` loopback; marker-bearing synthetic `Blob.Client` and
  source file fixture; in-process recording transfer observer; no model, clock assertion, or
  external network.

### ULT6 — Attempt spans parent HTTP lifecycles, create/complete/abort parent to the root, and destinationRole reaches both seams

- **Actor:** a downstream LeanIn caller importing `Blob`, `Blob.S3.Object`,
  `BlobTransferLeanin.Upload`, `BlobTransportLeanin`, and `Http.Telemetry`, with fresh
  one-worker started-carrier executors, fresh loopback peers, a recording transfer observer, a
  recording HTTP observer, and a fixed-clock `Blob.Client PooledM`.
- **Boundary:** public `uploadFile` with both non-inert transfer observer and
  `Pooled.Config.telemetry := recording HTTP observer`, with `Pooled.Config.destinationRole :=
  some role` (role-set runs over `up2` and `up3`) and default `none` (unset control run over
  `up1`); recorded transfer traces/roles and HTTP lifecycle records (`requestId`, `parent`,
  `destinationRole`, method, outcome, callback order, preparation headers), and parsed peer
  requests.
- **Given:** `role = (Http.Telemetry.DestinationRole.of? "storage.read").get!` (asserted `some`);
  three independent runs with fresh peer/pool/logs/temporary directory: (1) role-set failure run
  `up3` with 6 MiB source, options `{ partSize := 5242880, concurrency := 1, maxAttempts := 2,
  multipartThreshold := 0 }`, pool config
  `{ ({} : Pooled.Config) with maxConnections := 2, telemetry := recordingObserver httpLog1,
  destinationRole := some role }`; (2) role-set success run `up2` with 6 MiB source, options
  `{ partSize := 5242880, concurrency := 2, maxAttempts := 2, multipartThreshold := 0 }`, pool
  config `{ ({} : Pooled.Config) with maxConnections := 2, telemetry := recordingObserver
  httpLog2, destinationRole := some role }`; (3) unset single-`PUT` control run `up1` with
  11-byte source, default options, config `{ ({} : Pooled.Config) with telemetry :=
  recordingObserver httpLog3 }`.
- **When:** run the three scenarios in order; after `uploadFile`, drain the peer with
  `REPORT`/`END`, parse requests, snapshot both logs, group HTTP records into lifecycles by
  `requestId`, and read transfer events in order.
- **Then:** role-set `up3` result is the ULT4 `.part` failure; transfer events are start, part
  attempts (part 1 success; part 2 attempt 1 `.failure .service`; retry; part 2 attempt 2
  `.failure .service`), complete `.failure .service`; every transfer record has
  `destinationRole == some role`; start/complete carry the canonical root trace, attempts carry
  distinct canonical attempt spans under the root trace id, retry trace equals part 2 attempt 1
  trace; complete is `.failure .service`, request bytes `7,340,032`, partCount `2`, retries `1`,
  trace root, role `some role`. Its HTTP log has exactly five lifecycles with distinct nonzero
  `requestId`s, each with the five callbacks in order and one shared `requestId`; methods are one
  `POST` create, three `PUT` part attempts, and one `DELETE` abort; every one of the 25 records
  carries `destinationRole == some role`; the create POST lifecycle has every record parent `some
  root` (exact `TraceContext` equality) and status 200; the DELETE abort lifecycle has every
  record parent `some root` and status 204; the three PUT lifecycles each have every record
  parent equal to a distinct attempt trace from the transfer log, with a bijection over the three
  attempt traces and no other parent on a PUT; PUT statuses match the attempts: one 200 (part 1),
  two 500 (part 2 attempts, bound by attempt trace); create callbacks all precede every
  PUT callback and abort callbacks all follow every PUT callback. Role-set `up2` result is `.ok`
  `bytesRead = 6,291,456`, partCount `2`, `etag = none`; transfer events follow ULT3 with role
  `some role`; its HTTP log has five lifecycles (POST create first, three PUTs, POST complete
  last) with every record `destinationRole == some role`, create/complete parent `some root`
  status 200, PUT parents the three distinct attempt traces with statuses 200 (part 1), 503
  (part 2 attempt 1), 200 (part 2 attempt 2), create before PUTs and complete after PUTs. Unset
  `up1` result is `.ok`
  `bytesRead = 11`, partCount `1`, `etag = none`; transfer events are start, one `.whole` attempt
  (trace under root, distinct span), and complete with role none; its HTTP log has one `PUT`
  lifecycle with five callbacks in order, every record parent `some attemptTrace` (exact `.whole`
  attempt trace) and `destinationRole == none`, status 200. Within every lifecycle all five
  records share one identical nonzero `requestId`; requestIds differ across lifecycles in the
  same run; callbacks are in `[onClientStart, prepareHop, prepareAttempt, onAttempt,
  onClientComplete]` order; `prepareHop`/`prepareAttempt` returned no headers; transfer start is
  first and complete is last in each log. No assertion depends on elapsed time or on
  process-global `requestId` values across runs.
- **Why:** transfer attempt spans and the root are carried through `Pooled.withParent` into
  `CallOptions.parent` so every upload HTTP client callback (create, part attempts, complete,
  abort) reports the exact transfer parent, and the configured role flows to both transfer and
  HTTP observation records while unset roles stay none on both seams.
- **Reachability:** `new surface`; upload transfer spans/emission and `Pooled.withParent` are
  absent at base under any name.
- **Mock shape:** `peer.c` `up3`, `up2`, `up1` loopback; in-process recording transfer and HTTP
  observers; fixed-clock synthetic `Blob.Client`; no model, clock/elapsed assertion, or external
  network.
