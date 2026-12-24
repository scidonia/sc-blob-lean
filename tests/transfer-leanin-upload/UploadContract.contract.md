# LeanIn concurrent upload loopback contracts

These contracts state what a downstream LeanIn caller observes at the public boundary of the
file-backed upload route. The caller imports `BlobTransferLeanin.Upload`, `BlobTransferLeanin`,
`BlobTransportLeanin`, and `Blob.Transfer`, builds a signed `Blob.Client PooledM` with a fixed
SigV4 clock and fixed credentials, and drives `Blob.Transfer.Leanin.planUpload` and
`Blob.Transfer.Leanin.uploadFile` over the pooled HTTP/1.1 transport.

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
byte-for-byte with the temporary fixture file and its planned slices, peer-returned ETags
compared with the completion document, the create upload id compared with part, abort, and
completion queries, and peer error documents compared with the typed failure. The peer's
`MAX_CONCURRENT` gate holds the first UploadPart response until a second distinct UploadPart
request arrives, with a timeout used only as a deadlock watchdog; no assertion depends on
elapsed time. The consumer creates deterministic byte-pattern fixture files in a temporary
directory, runs each upload on a non-owner task while the owner thread drives worker 0 and the
carrier loop of a `Pooled.createShared` pool, and cleans up its temporary directory, blocking
pool, executor, and peer in `finally` blocks. No model, clock-dependent assertion, public
network, or live provider is involved.

The check executable (`UploadContract.lean`, built and run by `run.sh`) prints one `PASS` or
`FAIL` line per assertion and exits nonzero on any mismatch. A case that silently skips is a
defect.

## Base revision observation

The upload boundary is a new surface at base revision
`de2436a7f1e803a368e043440a45bb6e92445234`.

Absence evidence, on the same `git show` path detector used throughout:

```
$ git show de2436a7f1e803a368e043440a45bb6e92445234:packages/transfer-leanin/BlobTransferLeanin/Upload.lean
fatal: path 'packages/transfer-leanin/BlobTransferLeanin/Upload.lean' exists on disk, but not in 'de2436a7f1e803a368e043440a45bb6e92445234'
exit 128

$ git show de2436a7f1e803a368e043440a45bb6e92445234:tests/transfer-leanin-upload/UploadContract.lean
fatal: path 'tests/transfer-leanin-upload/UploadContract.lean' does not exist in 'de2436a7f1e803a368e043440a45bb6e92445234'
exit 128

$ git show de2436a7f1e803a368e043440a45bb6e92445234:tests/transfer-leanin-upload/peer.c
fatal: path 'tests/transfer-leanin-upload/peer.c' does not exist in 'de2436a7f1e803a368e043440a45bb6e92445234'
exit 128

$ git show de2436a7f1e803a368e043440a45bb6e92445234:tests/transfer-leanin-upload/run.sh
fatal: path 'tests/transfer-leanin-upload/run.sh' does not exist in 'de2436a7f1e803a368e043440a45bb6e92445234'
exit 128

$ git show de2436a7f1e803a368e043440a45bb6e92445234:tests/transfer-leanin-upload/lakefile.lean
fatal: path 'tests/transfer-leanin-upload/lakefile.lean' does not exist in 'de2436a7f1e803a368e043440a45bb6e92445234'
exit 128
```

(The `exists on disk, but not in` wording on the first command is the worktree's untracked
`Upload.lean`; the path is absent from the base revision object, as the detector reports.)

Detector-validity control, the same `git show` path detector on existing files at the same
base:

```
$ git show de2436a7f1e803a368e043440a45bb6e92445234:packages/transfer-leanin/BlobTransferLeanin/Common.lean >/dev/null
exit 0

$ git show de2436a7f1e803a368e043440a45bb6e92445234:packages/transfer-leanin/BlobTransferLeanin.lean >/dev/null
exit 0

$ git grep -n 'openUploadSource' de2436a7f1e803a368e043440a45bb6e92445234 -- packages/transfer-leanin
de2436a7f1e803a368e043440a45bb6e92445234:packages/transfer-leanin/BlobTransferLeanin.lean:6:  `openUploadSource`, `writeAllAt`, `readExactAt`, `commitRename`, and `failureOfFs`) that later
de2436a7f1e803a368e043440a45bb6e92445234:packages/transfer-leanin/BlobTransferLeanin/Common.lean:23:  - `openUploadSource` — opens an existing file read-only for upload; LeanIn's own open refuses a
de2436a7f1e803a368e043440a45bb6e92445234:packages/transfer-leanin/BlobTransferLeanin/Common.lean:74:def openUploadSource (env : FileEnv) (path : String) : FileM LeanIn.FS.File :=
de2436a7f1e803a368e043440a45bb6e92445234:packages/transfer-leanin/README.md:26:| `openUploadSource` | `FileEnv → String → FileM File` | Opens an existing file read-only; LeanIn refuses directories and non-regular files. |
de2436a7f1e803a368e043440a45bb6e92445234:packages/transfer-leanin/check/Main.lean:148:        match ← runE executor (openUploadSource env tempPath) with
de2436a7f1e803a368e043440a45bb6e92445234:packages/transfer-leanin/check/Main.lean:156:            (← runE executor (openUploadSource env finalPath)) with
exit 0
```

Equivalent-exposure check across the base tree's Lean sources:

```
$ git grep -n -E 'uploadFile|planUpload|UploadPlan|BlobTransferLeanin\.Upload' de2436a7f1e803a368e043440a45bb6e92445234 -- '*.lean'
de2436a7f1e803a368e043440a45bb6e92445234:packages/transfer-leanin/BlobTransferLeanin.lean:10:  `BlobTransferLeanin.Upload`); this root does not re-export those future modules. Consumers import
exit 0
```

The single match is a forward-looking doc comment in the package root stating that the root
does not re-export the future module; no declaration of `uploadFile`, `planUpload`,
`UploadPlan`, or module `BlobTransferLeanin.Upload` exists under any name at the base. The base
does carry the lower-level building blocks — `git show` of
`Blob/S3/Multipart.lean`, `Blob/S3/Object.lean`, and `Blob/Transfer.lean` exits 0, none of which
is the intended boundary — but none exposes a file-backed streaming upload with threshold/plan
selection, bounded concurrency, per-part retry, complete-or-abort orchestration, and typed
`Blob.Transfer.Failure` results. `Blob.Transfer.Leanin.openUploadSource` only opens a file for
reading; no upload orchestration exists. The intended boundary is therefore genuinely absent
under any name; no reconstructed cut is staged. The consumer cannot compile against the base
because the module and its three names are absent there.

## Mock shape

`peer.c` takes a script selector (`up1`, `up2`, `up3`, `up4`) and an artifact directory. It
binds only `127.0.0.1` on an ephemeral port and prints `PORT <n>`. It parses concurrent requests,
streams each request body to `<artifact-dir>/request-<id>.body`, emits the structured stdout
records listed above, and serves scripted responses:

- create: `200` with `<InitiateMultipartUploadResult>` carrying `UploadId` (`upload-up2` or
  `upload-up3`), and a `UPLOAD_ID` record;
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
other request is refused with `400`.

## Scenarios

### UP1 — single streaming PUT route

- **Actor:** a downstream LeanIn caller importing `BlobTransferLeanin.Upload`,
  `BlobTransferLeanin`, `BlobTransportLeanin`, and `Blob.Transfer`, holding a signed
  `Blob.Client PooledM` with a fixed clock, a `FileEnv`, and a `Pooled` built by
  `Pooled.createShared`.
- **Boundary:** public `Blob.Transfer.Leanin.uploadFile` in `PooledM` over the loopback HTTP/1.1
  peer, at the `Http.BodySource`/request wire.
- **Given:** a temporary source file of 1 MiB + 512 KiB (1,572,864 bytes) with a deterministic
  pattern; default `UploadOptions` (threshold 64 MiB, so `planUpload` selects `.single`); a peer
  script that captures the PUT body and returns `200`.
- **When:** the caller invokes `uploadFile client env { bucket := "bucket", key := "key" } path {}`
  on a non-owner task while the owner thread drives worker 0 and the carrier loop; then invokes
  the same call again for a zero-byte temporary file.
- **Then:** the peer records exactly two requests, both `PUT /bucket/key` with empty query; the
  first carries `x-amz-content-sha256: UNSIGNED-PAYLOAD`, `Content-Length: 1572864`, and captured
  body bytes byte-for-byte equal to the source file (spanning more than one 1 MiB source chunk);
  the second carries `UNSIGNED-PAYLOAD`, `Content-Length: 0`, and an empty captured body; no
  create, UploadPart, completion, or abort request is recorded (`END` count is 2, all requests
  are PUT with no query); the returned values are
  `.ok { bytesRead := 1572864, partCount := 1, etag := none }` and
  `.ok { bytesRead := 0, partCount := 1, etag := none }`.
- **Reachability:** `new surface`; base absence observation above.
- **Mock shape:** `peer.c` script `up1`.
- **Paths:** `tests/transfer-leanin-upload/UploadContract.contract.md`,
  `tests/transfer-leanin-upload/UploadContract.lean`,
  `tests/transfer-leanin-upload/peer.c`, `tests/transfer-leanin-upload/run.sh`,
  `tests/transfer-leanin-upload/lakefile.lean`,
  `tests/transfer-leanin-upload/lean-toolchain`,
  `tests/transfer-leanin-upload/lake-manifest.json`.
- **Focused command:**
```bash
flock /tmp/maren-heavy-build.lock nix develop path:$PWD -c tests/transfer-leanin-upload/run.sh
```

### UP2 — multipart concurrent upload, retry, and completion

- **Actor:** the same downstream LeanIn caller and shared-pool shape.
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
- **When:** the caller invokes `uploadFile` on the shared pooled transport (upload on a
  non-owner task, owner thread driving worker 0 and the carrier loop), peer script `up2`.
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
- **Reachability:** `new surface`; base absence observation above.
- **Mock shape:** `peer.c` script `up2` (the `MAX_CONCURRENT` gate and part 2 throttle/retry).
- **Paths:** same suite files.
- **Focused command:** same as UP1.

### UP3 — abort on part failure with typed error

- **Actor:** the same downstream LeanIn caller and shared-pool shape.
- **Boundary:** public `uploadFile` over the loopback peer on a failing part: abort request and
  returned typed failure.
- **Given:** a temporary 6 MiB source file with the same planned parts (`partSize := 5 MiB`,
  `concurrency := 2`, `maxAttempts := 2`, `multipartThreshold := 0`); peer script `up3`: create
  returns `upload-up3`; part 1 returns `200` with ETag `"etag-ok"`; part 2 returns HTTP `500`
  with `<Error><Code>InternalError</Code><Message>internal failure</Message></Error>` (class
  `retryable`) on both attempts; abort returns `204`.
- **When:** the caller invokes `uploadFile` on the shared pooled transport, peer script `up3`.
- **Then:** the peer records exactly two attempts of part 2, each with `UNSIGNED-PAYLOAD`, exact
  `Content-Length` 1048576, upload id bound to the create response, and captured body exactly
  equal to source bytes `[5242880, 6291456)` (a fresh cursor at the same offset on retry), with
  two peer error documents for those requests; part 1 is recorded once with exact body
  `[0, 5242880)` and ETag `"etag-ok"`; exactly one abort request `DELETE /bucket/key?uploadId=
  <id>` bound to the upload id returned by create, with an empty body and one matching `ABORT`
  record; no completion request exists (total requests 5, matching `END`); the returned value is
  `.error (.object (.service response))` with `response.class = .retryable`, `response.code =
  "InternalError"`, and `response.message = "internal failure"` bound to the peer's error
  document; the formatted error text (`reprStr failure`) contains no source path, upload id,
  access key id, secret access key, peer host, URL scheme, `UNSIGNED-PAYLOAD` header value, or
  `Authorization` header name.
- **Reachability:** `new surface`; base absence observation above.
- **Mock shape:** `peer.c` script `up3`.
- **Paths:** same suite files.
- **Focused command:** same as UP1.

### UP4 — option and plan refusal before effects

- **Actor:** the same downstream LeanIn caller plus direct calls to the pure `planUpload`.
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
  `.options` refusal rather than `.io` (validation precedes file open); (b) returns
  `.error (.options "multipart plan refused: partSizeTooSmall 4194304")`; the peer records zero
  requests for (a) and (b) (total requests 1, matching `END`); (c) the affirmative control
  records its one `PUT /bucket/key` with `UNSIGNED-PAYLOAD`, `Content-Length: 32`, and the exact
  32-byte body, returning `.ok { bytesRead := 32, partCount := 1, etag := none }`, so the peer
  detector is shown recording requests in the same run.
- **Reachability:** `new surface`; base absence observation above.
- **Mock shape:** `peer.c` script `up4` (PUT `200`; other requests `400`).
- **Paths:** same suite files.
- **Focused command:** same as UP1.
