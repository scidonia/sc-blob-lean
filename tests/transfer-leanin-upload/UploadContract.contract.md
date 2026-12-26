# LeanIn concurrent upload loopback contracts

These contracts state what a downstream LeanIn caller observes at the public boundary of the
file-backed upload route. The caller imports `BlobTransferLeanin.Upload`, `BlobTransferLeanin`,
`BlobTransportLeanin`, and `Blob.Transfer`, builds a signed `Blob.Client PooledM` with a fixed
SigV4 clock and fixed credentials, builds one `Pooled` with
`Blob.Transport.Leanin.Pooled.create executor config controls` over a fresh executor whose
carriers are started for every worker, and drives `Blob.Transfer.Leanin.planUpload` and
`Blob.Transfer.Leanin.uploadFile` from the unpinned caller; no carrier loop or owner-thread
driving is used. Each scenario closes its pool with `Pooled.close` while the carriers still run,
then stops and joins the carriers and shuts down the blocking pool, peer, and temporary
directory.

Each scenario runs against a fresh scripted loopback S3-like peer (`peer.c`) bound only to
`127.0.0.1` on an ephemeral port. The peer serves one HTTP/1.1 request per connection with
`Connection: close`, streams every request body to a capture file in the artifact directory, and
reports structured records on standard output:

- `REQUEST <id> <method> <path> <query> <x-amz-content-sha256> <content-length>`
- `BODY <id> <capture-path>`
- `ETAG <id> <partNumber> <etag>`
- `MAX_CONCURRENT <n>`
- `UPLOAD_ID <id> <uploadId>`
- `ERROR <id> <code> <message>`
- `ABORT <uploadId>`
- `END <request-count>` (emitted after a `REPORT` line on the peer's standard input)

Absent query and header values are recorded as `-`. The consumer parses these records and binds
them to scenario values — request method/path/query and headers, captured body bytes compared
byte-for-byte with the temporary fixture file and its planned byte ranges, peer-returned ETags
compared with the completion document, the create upload id compared with part, abort, and
completion queries, and peer error documents compared with the typed failure. The peer's
`MAX_CONCURRENT` gate holds the first UploadPart response until a second distinct UploadPart
request arrives, with a timeout used only as a deadlock watchdog; no assertion depends on elapsed
time. The consumer creates deterministic byte-pattern fixture files in a temporary directory,
runs each upload on the unpinned caller over a started-carrier pool, and cleans up its temporary
directory, blocking pool, pool, carriers, and peer in `finally` blocks. No model, clock-dependent
assertion, public network, or live provider is involved.

The check executable (`UploadContract.lean`, built and run by `run.sh`) prints one `PASS` or
`FAIL` line per assertion and exits nonzero on any mismatch. A case that silently skips is a
defect.

## Base revision observation

Observed at base revision `130e5a08497b0a663b7fd21a51483fa2cdf81403`.

The base tree already carries the upload boundary, and its old route requires `Pooled.createShared`
with owner-thread driving for multipart workers:

```
$ git grep -n -E 'Runtime and concurrency precondition|Pooled\.createShared' 130e5a08497b0a663b7fd21a51483fa2cdf81403 -- packages/transfer-leanin/BlobTransferLeanin/Upload.lean
130e5a08497b0a663b7fd21a51483fa2cdf81403:packages/transfer-leanin/BlobTransferLeanin/Upload.lean:23:  ## Runtime and concurrency precondition
130e5a08497b0a663b7fd21a51483fa2cdf81403:packages/transfer-leanin/BlobTransferLeanin/Upload.lean:32:  a pool built with `Pooled.createShared`, with the application's owner thread driving worker 0 and
130e5a08497b0a663b7fd21a51483fa2cdf81403:packages/transfer-leanin/BlobTransferLeanin/Upload.lean:407:`Pooled.createShared` and the application's owner thread driving worker 0 and the carrier loop;
exit 0
```

The old pooled transport at base is the `Pooled.create`/`Pooled.createShared`/`Pooled.sweep`
route over the pinned `Http.Session.Pool`:

```
$ git grep -n -E 'def create|def createShared|def sweep' 130e5a08497b0a663b7fd21a51483fa2cdf81403 -- packages/transport-leanin/BlobTransportLeanin/Pooled.lean
130e5a08497b0a663b7fd21a51483fa2cdf81403:packages/transport-leanin/BlobTransportLeanin/Pooled.lean:76:def create {cap : Nat}
130e5a08497b0a663b7fd21a51483fa2cdf81403:packages/transport-leanin/BlobTransportLeanin/Pooled.lean:89:def createShared {cap : Nat}
130e5a08497b0a663b7fd21a51483fa2cdf81403:packages/transport-leanin/BlobTransportLeanin/Pooled.lean:99:def sweep (pooled : Pooled) : IO Unit :=
exit 0
```

The base old-API upload suite was exercised at this revision in an isolated git-archive copy; it
exited 0 with `118 checks passed`, including `PASS UP1 single PUT result` and
`PASS UP4 affirmative control body`.

That suite covers UP1–UP4 over the old `Pooled.createShared` + owner-driving harness and old
`uploadFile` route.

The current scenario bytes call the new `Pooled.Config`/`Pooled.create`/`Pooled.close` shape and
drop the owner-driving harness; compiling them against this base fails on the absent new API,
observed output:

```
error: UploadContract.lean:460:30: Unknown constant `Blob.Transport.Leanin.Pooled.Config`
error: UploadContract.lean:473:30: Application type mismatch: The argument
  executor
has type
  LeanIn.Sched.Executor LeanIn.Task.Item 256
but is expected to have type
  Http.Session.Pool.Config TransportLeanin.Error
in the application
  Pooled.create executor
error: UploadContract.lean:474:10: Invalid dotted identifier notation: The expected type of `.error` could not be determined
error: build failed
exit 1
```

That compile failure is prerequisite absence evidence for the migrated API, not an assertion
failure; no runtime assertion is reached at the base for the migrated bytes.

Base observations per scenario:

- UP1–UP4 are outcomes the old-API transfer suite exercises and passes at base (118 checks, exit
  0). The migrated bytes fail compile at base on `Pooled.Config` and the new `Pooled.create`
  signature, so each is `prerequisite-blocked`; their green result on the current bytes preserves
  the old-route outcome and is distinguished by the base old-suite pass and the base compile gap.
- UP5 is changed behaviour at the existing `uploadFile` boundary: multipart upload from an
  unpinned caller over the default two-worker `Pooled.create` route with no `createShared` and no
  owner-thread driving. An isolated base-revision check over the old public API used a two-worker
  executor, `withCarrierLoop`, the old owner-local `Pooled.create poolConfig leaninConfig
  executor lp liveControls`, and the old `uploadFile` invoked from an unpinned `IO.asTask` task
  with the `up5` peer, 6 MiB fixture, and the same options; the owner thread awaited the task
  without driving worker 0. It exited 1 with its own assertion failing (`1 of 4 checks failed`):

  ```
  FAIL UP5 multipart upload: expected .ok, got .error Blob.Transfer.Failure.io "upload failed"
  PASS UP5 peer recorded zero requests
  PASS UP5 peer: one END record
  PASS UP5 peer: END request count
  1 of 4 checks failed
  exit 1
  ```

  The old owner-local route refused the unpinned caller's multipart operation with a typed
  `.error` and emitted zero peer requests, failing the scenario's own `.ok` assertion. No
  `createShared`-without-owner-driver shape was used. No `new surface` claim applies: the upload
  boundary exists at base under the old API.

## Mock shape

`peer.c` takes a script selector (`up1`, `up2`, `up3`, `up4`, `up5`) and an artifact directory. It
binds only `127.0.0.1` on an ephemeral port and prints `PORT <n>`. It parses concurrent requests,
streams each request body to `<artifact-dir>/request-<id>.body`, emits the structured stdout
records listed above, and serves scripted responses:

- create: `200` with `<InitiateMultipartUploadResult>` carrying `UploadId` (`upload-up2`,
  `upload-up3`, or `upload-up5`), and an `UPLOAD_ID` record;
- UploadPart: `200` with a quoted `ETag` header and an `ETAG` record, or an S3 `<Error>` XML
  response (`503 SlowDown`, `500 InternalError`, `400 InvalidArgument`) with an `ERROR` record;
- complete: `200` with `<CompleteMultipartUploadResult>`, or `204`/`200` on routes the script
  does not expect to see;
- abort: `204 No Content` and an `ABORT <uploadId>` record;
- single PUT: `200` with a quoted `ETag` header.

For `up2`, the peer holds the first UploadPart response until a second UploadPart request with a
different part number has arrived, records the running maximum of concurrently open UploadPart
requests as `MAX_CONCURRENT`, returns `503 SlowDown` on part 2's first attempt and `200` with
`"etag-2"` on its retry, and returns `200` with `"etag-1"` for part 1. The gate's timeout is a
deadlock watchdog only. For `up3`, part 1 succeeds with `"etag-ok"` and part 2 returns
`500 InternalError` on every attempt. For `up4`, a PUT to `/bucket/key` returns `200` and any
other request is refused with `400`. For `up5`, create returns `upload-up5`; both UploadPart
requests pass through the same concurrency gate (`MAX_CONCURRENT`, held until two distinct part
numbers arrive) and return `200` with `"etag-1"` and `"etag-2"` and matching `ETAG` records;
completion returns `200`; abort returns `204` and an `ABORT` record; any other request is refused
with `400`.

## Scenarios

### UP1 — single streaming PUT route

- **Actor:** a downstream LeanIn caller importing `BlobTransferLeanin.Upload`,
  `BlobTransferLeanin`, `BlobTransportLeanin`, and `Blob.Transfer`, holding a signed
  `Blob.Client PooledM` with a fixed clock, a `FileEnv`, and a default `Pooled` over a fresh
  one-worker started-carrier executor; the caller invokes
  `runPooled pooled (uploadFile client env object path options)` from the unpinned caller.
- **Boundary:** public `Blob.Transfer.Leanin.uploadFile` in `PooledM` over the loopback HTTP/1.1
  peer, at the `Http.BodySource`/request wire.
- **Given:** a temporary source file of 1 MiB + 512 KiB (1,572,864 bytes) with a deterministic
  pattern; default `UploadOptions` (threshold 64 MiB, so `planUpload` selects `.single`); a peer
  script that captures the PUT body and returns `200`.
- **When:** the caller invokes `uploadFile client env { bucket := "bucket", key := "key" } path {}`
  from the unpinned caller; then invokes the same call again for a zero-byte temporary file.
- **Then:** the peer records exactly two requests, both `PUT /bucket/key` with empty query; the
  first carries `x-amz-content-sha256: UNSIGNED-PAYLOAD`, `Content-Length: 1572864`, and captured
  body bytes byte-for-byte equal to the source file (spanning more than one 1 MiB source chunk);
  the second carries `UNSIGNED-PAYLOAD`, `Content-Length: 0`, and an empty captured body; no
  create, UploadPart, completion, or abort request is recorded (`END` count is 2, all requests
  are PUT with no query); the returned values are
  `.ok { bytesRead := 1572864, partCount := 1, etag := none }` and
  `.ok { bytesRead := 0, partCount := 1, etag := none }`.
- **Reachability:** `prerequisite-blocked`; base old suite passed (UP1 among 118 checks), current
  bytes fail compile at base on the absent new API.
- **Mock shape:** `peer.c` script `up1`.
- **Paths:** `tests/transfer-leanin-upload/UploadContract.contract.md`,
  `tests/transfer-leanin-upload/UploadContract.lean`,
  `tests/transfer-leanin-upload/peer.c`, `tests/transfer-leanin-upload/run.sh`,
  `tests/transfer-leanin-upload/lakefile.lean`,
  `tests/transfer-leanin-upload/lean-toolchain`,
  `tests/transfer-leanin-upload/lake-manifest.json`.
- **Focused command:**
```bash
nix develop path:$PWD -c tests/transfer-leanin-upload/run.sh
```

### UP2 — multipart concurrent upload, retry, and completion

- **Actor:** the same downstream LeanIn caller, with a fresh one-worker started-carrier executor and
  `Pooled.Config{ maxConnections := 2 }`, invoking `runPooled pooled (uploadFile ...)` from the
  unpinned caller.
- **Boundary:** public `uploadFile` over the loopback peer: create, UploadPart body sources,
  retry, and completion document.
- **Given:** a temporary source file of 6 MiB (6,291,456 bytes); `UploadOptions { partSize := 5 *
  1024 * 1024, concurrency := 2, maxAttempts := 2, multipartThreshold := 0 }`; peer script
  `up2`: create returns `200` with `UploadId` `upload-up2`; part 1 succeeds on first attempt with
  ETag `"etag-1"`; part 2's first attempt returns `503` with `<Error><Code>SlowDown</Code>
  <Message>slow down</Message></Error>` (throttled, retryable) and its retry returns `200` with
  ETag `"etag-2"`; the peer holds the first UploadPart response until a second UploadPart
  request with a different part number has arrived and records `MAX_CONCURRENT`; completion
  returns `200`.
- **When:** the caller invokes `uploadFile` on the pooled transport from the unpinned caller, peer
  script `up2`.
- **Then:** parsed peer records show exactly one create request `POST /bucket/key` with query
  `uploads`; the create response's upload id is `upload-up2`; UploadPart requests carry
  `UNSIGNED-PAYLOAD` and exact `Content-Length`; part 1 is requested exactly once with body
  exactly equal to source bytes `[0, 5242880)` and its ETag record names that request and value
  `"etag-1"`; part 2 is requested exactly twice (first attempt and retry), each with body exactly
  equal to source bytes `[5242880, 6291456)`, and its ETag record names the retry request with
  value `"etag-2"`; every part request binds the upload id returned by create;
  `MAX_CONCURRENT ≥ 2` (two UploadPart requests were open at once); exactly one completion
  request `POST /bucket/key` binds the create upload id and carries a
  `CompleteMultipartUpload` document whose decoded parts are exactly `(1, "etag-1")` and
  `(2, "etag-2")` in ascending part-number order with quotes preserved; no abort request and no
  `ABORT` record exist (total requests 5, matching `END`); and the returned value is
  `.ok { bytesRead := 6291456, partCount := 2, etag := none }`.
- **Reachability:** `prerequisite-blocked`; base old suite passed (UP2 among 118 checks) over old
  `Pooled.createShared` with owner-thread driving; current bytes fail compile at base on the
  absent new API.
- **Mock shape:** `peer.c` script `up2` (the `MAX_CONCURRENT` gate and part 2 throttle/retry).
- **Paths:** same suite files.
- **Focused command:** same as UP1.

### UP3 — abort on part failure with typed error

- **Actor:** the same downstream LeanIn caller, with a fresh one-worker started-carrier executor and
  `Pooled.Config{ maxConnections := 2 }`, invoking `runPooled pooled (uploadFile ...)` from the
  unpinned caller.
- **Boundary:** public `uploadFile` over the loopback peer on a failing part: abort request and
  returned typed failure.
- **Given:** a temporary 6 MiB source file with the same planned parts (`partSize := 5 MiB`,
  `concurrency := 2`, `maxAttempts := 2`, `multipartThreshold := 0`); peer script `up3`: create
  returns `upload-up3`; part 1 returns `200` with ETag `"etag-ok"`; part 2 returns HTTP `500`
  with `<Error><Code>InternalError</Code><Message>internal failure</Message></Error>` (class
  `retryable`) on both attempts; abort returns `204`.
- **When:** the caller invokes `uploadFile` on the pooled transport from the unpinned caller, peer
  script `up3`.
- **Then:** the peer records exactly two attempts of part 2, each with `UNSIGNED-PAYLOAD`, exact
  `Content-Length` 1048576, upload id bound to the create response, and captured body exactly
  equal to source bytes `[5242880, 6291456)` (a fresh cursor at the same offset on retry), with
  two peer error documents for those requests; part 1 is recorded once with exact body
  `[0, 5242880)` and ETag `"etag-ok"`; exactly one abort request `DELETE /bucket/key?uploadId=
  <id>` bound to the upload id returned by create, with an empty body and one matching `ABORT`
  record; no completion request exists (total requests 5, matching `END`); the returned failure
  is the part-scoped typed failure
  `Failure.part { partNumber := 2, offset := 5242880, length := 1048576, failure := .object (.service response) }`
  with `response.class = .retryable`, `response.code = "InternalError"`, and `response.message =
  "internal failure"` bound to the peer's error document, asserted by exact equality of its
  derived representation (`reprStr failure`) against the exact representation of that typed value
  built with the peer document's `code` and `message`; the formatted error text (`reprStr
  failure`) contains no source path, upload id, access key id, secret access key, peer host, URL
  scheme, `UNSIGNED-PAYLOAD` header value, or `Authorization` header name.
- **Reachability:** `red` at base revision `4b5c863ab0dc8e831193395866ea64a3e74cff46`.
- **Base observation:** at that revision `uploadFile` returns `.error (.object (.service
  response))` without part scoping, so the top-level failure has no part number or range; the
  revised scenario bytes use only existing symbols and compare the exact derived `reprStr` of
  the returned failure against the specified typed value's exact representation, so they compile
  on base and fail their own `Then` assertion on that comparison. This is changed behavior at
  the existing `uploadFile` boundary, not `new surface`, not a compile failure, and not vacuous.
  The earlier base observation at `130e5a08497b0a663b7fd21a51483fa2cdf81403` above documents the
  prior API migration and is superseded for UP3 by this observation at `4b5c863`.
- **Mock shape:** `peer.c` script `up3`.
- **Paths:** same suite files.
- **Focused command:** same as UP1.

### UP4 — option and plan refusal before effects

- **Actor:** the same downstream LeanIn caller plus direct calls to the pure `planUpload`, with a
  fresh one-worker started-carrier default `Pooled` and `runPooled pooled (uploadFile ...)` from
  the unpinned caller.
- **Boundary:** public `planUpload` and `uploadFile` (validation/planning refusals) and the
  peer's request log.
- **Given:** (a) options with zero `partSize`, zero `concurrency`, and zero `maxAttempts`
  (each refused in `UploadOptions.validate` field order, plus an all-zero option set), and
  `uploadFile` calls with a non-existent source path to observe validation ordering; (b) an
  existing 6 MiB temporary file with `multipartThreshold := 0` and `partSize := 4 * 1024 * 1024`
  (below the 5 MiB non-final-part minimum, so `Blob.S3.Multipart.plan` returns
  `.partSizeTooSmall 4194304`); (c) an affirmative control: a valid 32-byte file uploaded
  against the same peer with default options.
- **When:** the caller invokes `planUpload` and `uploadFile` for (a) and (b), then the valid
  control upload; one fresh peer records any requests.
- **Then:** (a) `planUpload` and `uploadFile` return `.error (.options "partSize must be
  positive")`, `.error (.options "concurrency must be positive")`, and `.error (.options
  "maxAttempts must be positive")` for the respective zero options in that field order; the
  all-zero option returns the `partSize` refusal; the missing-path `uploadFile` calls return the
  `.options` refusal rather than `.io` (validation precedes file open); (b) both
  `planUpload totalSize planRefuse` and the real-file `uploadFile` call return the typed
  upload-plan refusal `Failure.uploadPlan (UploadPlanError.partSizeTooSmall 4194304)`, asserted
  by exact equality of the returned failure's derived `reprStr` against
  `Blob.Transfer.Failure.uploadPlan (Blob.Transfer.UploadPlanError.partSizeTooSmall 4194304)`;
  the peer records zero requests for (a) and (b) (total requests 1, matching `END`); (c) the
  affirmative control records its one `PUT /bucket/key` with `UNSIGNED-PAYLOAD`,
  `Content-Length: 32`, and the exact 32-byte body, returning `.ok { bytesRead := 32, partCount
  := 1, etag := none }`, so the peer detector is shown recording requests in the same run.
- **Reachability:** `red` at base revision `4b5c863ab0dc8e831193395866ea64a3e74cff46`.
- **Base observation:** at that revision `planUpload` and the real-file `uploadFile` return
  `.error (.options "multipart plan refused: partSizeTooSmall 4194304")`, because LeanIn maps
  every `Blob.S3.Multipart.PlanError` through `multipartPlanErrorDetail` into `.options`; the
  revised scenario bytes use only existing symbols and compare the exact derived `reprStr` of
  the returned failure against the typed value's exact representation, so they compile on base
  and fail their own `Then` assertion on that comparison. This is changed behavior at an
  existing boundary, not `new surface`, not a compile failure, and not vacuous. The earlier base
  observation at `130e5a08497b0a663b7fd21a51483fa2cdf81403` above documents the prior API
  migration and is superseded for UP4 by this observation at `4b5c863`.
- **Mock shape:** `peer.c` script `up4` (PUT `200`; other requests `400`).
- **Paths:** same suite files.
- **Focused command:** same as UP1.

### UP5 — multipart upload from an unpinned caller succeeds over the default pooled transport with concurrency two

- **Actor:** a downstream caller importing `BlobTransferLeanin.Upload`,
  `BlobTransferLeanin`, `BlobTransportLeanin`, and `Blob.Transfer`, with a fresh two-worker
  executor (`Executor.new 256 2`), carriers started for both workers, one
  `Pooled.create executor {} controls` (default `Pooled.Config`: `protocol := .http1`,
  `maxConnections := 1`), and a fixed-clock signed `Blob.Client PooledM`; invokes
  `runPooled pooled (uploadFile client env object source options)` from the unpinned caller with
  no carrier loop and no owner-thread driving of workers.
- **Boundary:** public `uploadFile` in `PooledM` over the loopback HTTP/1.1 upload peer; create,
  two concurrent UploadPart requests on distinct worker connections, completion document; parsed
  peer records bound by request id/method/path/query/uploadId/part number/ETag/body/document.
- **Given:** a 6 MiB temporary source file (deterministic pattern) and options
  `{ partSize := 5 * 1024 * 1024, concurrency := 2, maxAttempts := 1, multipartThreshold := 0 }`
  against peer script `up5` (create returns `upload-up5`; both UploadPart responses are held
  until a second distinct UploadPart request arrives, updating `MAX_CONCURRENT`, then each
  returns 200 with `"etag-1"` and `"etag-2"`; completion returns 200; abort never expected).
- **When:** the caller invokes `uploadFile` over the two-worker default `Pooled` from the unpinned
  caller, peer script `up5`.
- **Then:** the upload returns `.ok { bytesRead := 6291456, partCount := 2, etag := none }`;
  the peer records exactly one create `POST /bucket/key` query `uploads`; exactly two UploadPart
  requests, part 1 once with `UNSIGNED-PAYLOAD`, `Content-Length: 5242880` and body byte-equal
  to source bytes `[0, 5242880)`, part 2 once with `UNSIGNED-PAYLOAD`, `Content-Length: 1048576`
  and body byte-equal to source bytes `[5242880, 6291456)`, both bound to the create's
  `upload-up5`; parsed `MAX_CONCURRENT` maximum `≥ 2` (two part requests were open at once,
  which with `maxConnections := 1` per worker and two workers requires both worker lanes; a
  single connection could not admit the second request while the first response is gated);
  exactly one completion `POST /bucket/key` bound to `upload-up5` with decoded parts
  `(1, "etag-1"), (2, "etag-2")` in ascending order; no abort request and no `ABORT` record;
  total requests 4 matching `END`. No assertion depends on elapsed time; the peer gate's
  timeout is a deadlock watchdog only.
- **Reachability:** `red`; an isolated base-revision check over the old public API failed its own `.ok` assertion with
  typed `.error Blob.Transfer.Failure.io "upload failed"` and zero peer requests; the migrated
  scenario bytes fail compile at base on the new API (prerequisite compile gap, not the red).
- **Mock shape:** `peer.c` scripts `up1`–`up4` unchanged; additive `up5` script: create returns
  `200` `<InitiateMultipartUploadResult>` with `UploadId` `upload-up5` and `UPLOAD_ID` record;
  both UploadPart requests pass through the existing concurrency gate (`gate_part`, holding
  until two distinct part numbers arrive and emitting `MAX_CONCURRENT`) then return 200 with
  quoted ETags `"etag-1"`/`"etag-2"` and matching `ETAG` records; completion returns 200
  `CompleteMultipartUploadResult`; abort returns 204 and `ABORT`; unexpected requests 400. The
  peer's usage selector includes `up5`. All existing modes, records, and one-request-per-connection
  behavior are preserved; no model, public network, or elapsed-time assertion.
- **Paths:** `tests/transfer-leanin-upload/UploadContract.lean`,
  `tests/transfer-leanin-upload/UploadContract.contract.md`,
  `tests/transfer-leanin-upload/peer.c`.
- **Focused command:** `nix develop path:$PWD -c tests/transfer-leanin-upload/run.sh`.
