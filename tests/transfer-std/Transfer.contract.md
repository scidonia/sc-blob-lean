# Transfer contract scenarios (FT1–FT8)

Downstream consumer contract for the standalone Std file transfer package. Every scenario acts at
the public package boundary: a caller imports `BlobTransferStd` and `BlobTransportStd`, supplies a
`Blob.Client Blob.Transport.Std.StdM` with a fixed clock, and runs the transfer through
`Blob.Transport.Std.runStd {}`. The peer is loopback TCP on `127.0.0.1`; files live in a per-case
temporary directory.

## Shared mock shape, repository, and focused command

- **Repository:** the item worktree checkout at the base revision below.
  Base revision: `645753c04f24af27e09ac8d4365e1c12ec389fa4`.
- **Mock shape:** the scripted loopback peer `tests/transfer-std/peer.c` binds `127.0.0.1` on an
  ephemeral port, prints `PORT <n>`, accepts one connection per request, and prints one
  `REQ <method> <target> RANGE=<...|NONE> CL=<...|NONE> SHA=<...|NONE>` trace line per request.
  It serves modes `download <size>`, `download-bad-status <size>`, `download-short <size>`,
  `download-cut <size>`, `head-error <size>`, `get-error <size>`, `put <capture-path>`,
  `put-error`, and `refuse-probe`. No DNS, public network, real provider, or clock source is used.
- **Client:** fixed-clock `Blob.Client Blob.Transport.Std.StdM` with endpoint
  `http://127.0.0.1:<port>`, region `test`, credentials `contract-access`/`contract-secret`, and
  `clock := pure { date := "20200101", time := "000000" }`, run through
  `Blob.Transport.Std.runStd {}`.
- **Payload bytes:** deterministic `patternBytes n`, where byte `i` is
  `UInt8.ofNat (97 + i % 26)`.
- **Focused command:** from the repository root,
  `nix develop path:$PWD -c tests/transfer-std/run.sh`. It compiles the contract peer, builds and
  runs `TransferContract`, builds and runs the package-local check, and runs the import detector
  with its affirmative control. The executable prints one `PASS`/`FAIL` line per assertion and
  exits nonzero on any failure; a skipped case is not possible because every check runs inline.

## Reaching the base revision

At revision `645753c04f24af27e09ac8d4365e1c12ec389fa4`:

- `git ls-tree <base> -- packages/transfer-std` prints nothing (exit 0); `git cat-file -e
  <base>:packages/transfer-std` exits 128 (`exists on disk, but not in '<base>'`).
- `git ls-tree <base> -- tests/transfer-std` prints nothing (exit 0).
- `git grep -n -E 'downloadObjectToFile|uploadFileToObject|BlobTransferStd' <base>` exits 1 with
  no output.
- Equivalent-exposure checks at base: `git grep -n -E 'ToFile|FromFile' <base> -- Blob/
  packages/` and `git grep -n -E '\brename\b|removeFile|removeDir|createDir' <base> -- Blob/
  packages/` both exit 1 with no output; `Blob.Transfer` is values only, `Blob.S3.Object.getObject`
  returns a live stream with no destination path, and `putObject` accepts bytes or a
  `BodySource`, never a local file path.
- Detector-validity control on the same `git grep` detector: `git grep -n 'def getObject' <base>
  -- Blob/` exits 0 and reports `Blob/S3.lean:92`, `Blob/S3/Object.lean:367`, and
  `Blob/S3/Object.lean:603`. The same detector on the worktree reports
  `packages/transfer-std/BlobTransferStd.lean:147` (`downloadObjectToFile`) and line 202
  (`uploadFileToObject`).

## FT1 — Download streams planned ranges to a temporary file, commits by rename, and returns the result

- **Actor:** a downstream transfer caller running `downloadObjectToFile` through
  `Blob.Transport.Std.runStd`.
- **Boundary:** public `Blob.Transfer.Std.downloadObjectToFile` over loopback TCP and the local
  filesystem.
- **Given:** a peer in mode `download 17` serving `patternBytes 17`; destination `<dir>/object.bin`
  absent; options `chunkSize := 6`, default `concurrency` and `temporarySuffix`; the shared
  `Blob.Client`.
- **When:** the caller runs `downloadObjectToFile client objectRef destination { chunkSize := 6 }`.
- **Then:**
  1. `.ok result` with `result.bytesWritten = 17`, `result.rangeCount = 3`, and
     `result.etag = some "\"std-etag\""`, bound by each `DownloadResult` field.
  2. The destination bytes equal `patternBytes 17`.
  3. `destination.toString ++ ".part"` is absent after return; the path-existence detector's
     affirmative control creates a file at that path, sees it present, removes it, and sees it
     absent.
  4. The parsed peer trace has exactly four requests: request 0 method `HEAD` target
     `/bucket/key`; requests 1–3 method `GET` target `/bucket/key`, each with a parsed `Range`
     `(start, stop)` equal to the range planned by `planRanges 17 6` (`(0, 5)`, `(6, 11)`,
     `(12, 16)`). No fifth request appears within the peer timeout. The observed trace lines are
     the trace detector's affirmative control.
- **Why:** the download derives ranges from the declared length, fetches each exact inclusive
  range in ascending order, streams bytes to the temporary file, renames only on success, and
  reports the plan totals and the HEAD ETag.
- **Reachability:** `new surface`.
- **Base observation:** at base the package, module, and `Blob.Transfer.Std.downloadObjectToFile`
  are absent under any name; no equivalent download-to-file boundary exists at base.

## FT2 — Download of a zero-length object creates an empty destination with no GET request

- **Actor:** a downstream transfer caller running `downloadObjectToFile`.
- **Boundary:** public `Blob.Transfer.Std.downloadObjectToFile` over loopback TCP and the local
  filesystem.
- **Given:** a peer in mode `download 0`; destination `<dir>/empty.bin` absent; `chunkSize := 4`.
- **When:** the caller runs the download.
- **Then:**
  1. `.ok result` with `result.bytesWritten = 0`, `result.rangeCount = 0`, and
     `result.etag = some "\"std-etag\""`.
  2. The destination exists and its bytes have length 0.
  3. `<destination>.part` is absent after return, with the same `pathExists` affirmative control
     as FT1.
  4. The parsed trace is exactly one `HEAD /bucket/key` request and no `GET`.
- **Why:** an empty range plan issues no range GET and still commits an empty file with zero
  totals.
- **Reachability:** `new surface`.
- **Base observation:** at base the public download-to-file boundary is absent under any name.

## FT3 — Download refusals happen before any connection or file effect

- **Actor:** a downstream transfer caller running `downloadObjectToFile`.
- **Boundary:** public `Blob.Transfer.Std.downloadObjectToFile` over loopback TCP and the local
  filesystem.
- **Given:** destination `<dir>/never.bin` absent; a fresh `refuse-probe` peer per attempt (it
  polls for 500 ms, prints `SEEN <0|1>` and exits).
- **When:** the caller invokes the download once per option set: `{ chunkSize := 0 }`,
  `{ concurrency := 0 }`, `{ temporarySuffix := "" }`.
- **Then:**
  1. `{ chunkSize := 0 }` returns `.error (.plan .chunkSizeZero)`.
  2. `{ concurrency := 0 }` returns `.error (.options "concurrency must be positive")`.
  3. `{ temporarySuffix := "" }` returns `.error (.options "temporarySuffix must be non-empty")`.
  4. Each invocation's peer prints `SEEN 0`, and the destination and temporary paths do not exist.
     The connection detector's affirmative control is a valid download invocation against a fresh
     `refuse-probe` peer, which produces `SEEN 1`.
- **Why:** option and plan refusals are typed and return before HEAD, files, or any socket
  exchange.
- **Reachability:** `new surface`.
- **Base observation:** at base the public download-to-file boundary is absent under any name.

## FT4 — Download failures map to typed failures, preserve the destination, and remove the temporary file

- **Actor:** a downstream transfer caller running `downloadObjectToFile`.
- **Boundary:** public `Blob.Transfer.Std.downloadObjectToFile` over loopback TCP and the local
  filesystem.
- **Given:** destination `<dir>/object.bin`, pre-populated with `"keep"` except for `head-error`
  where it is absent; peer modes with declared size 5: `download-bad-status 5` (GET answers 200
  with the whole body), `download-short 5` (206 with one byte fewer than requested),
  `download-cut 5` (206 head, at most one body byte, then close), `get-error 5` (HEAD succeeds;
  GET answers 500 with an S3 `<Error><Code>InternalError</Code>...` document), `head-error 5`
  (HEAD answers 500 with an empty body); `chunkSize := 5`.
- **When:** the caller runs the download in each mode.
- **Then:**
  1. `download-bad-status`: `.error (.io _)`, destination still reads `"keep"`, `<destination>.part`
     absent.
  2. `download-short`: `.error (.io _)`, destination still reads `"keep"`, `<destination>.part`
     absent.
  3. `download-cut`: `.error (.transport _)`, destination still reads `"keep"`,
     `<destination>.part` absent.
  4. `get-error`: `.error (.object (.service response))` with `response.code = "InternalError"`,
     destination still reads `"keep"`, `<destination>.part` absent.
  5. `head-error`: `.error (.object _)`, destination absent, `<destination>.part` absent.
  6. For the four GET cases the parsed trace binds request 0 to `HEAD /bucket/key` and request 1
     to `GET /bucket/key` with parsed Range `(0, 4)` from the first range of `planRanges 5 5`; no
     further request appears. For `head-error` request 0 is `HEAD /bucket/key` and no GET appears.
  7. The path-existence detector's affirmative control creates `<destination>.part`, sees it
     present, removes it, and sees it absent; the pre-populated destination is read as `"keep"`
     before the download as the destination reader's positive control.
- **Why:** local/shape mismatches map to `.io`, carrier errors to `.transport`, and object errors
  to `.object`; the temporary file is cleaned up and the destination is never written directly.
- **Reachability:** `new surface`.
- **Base observation:** at base the public download-to-file boundary is absent under any name.

## FT5 — Upload sends the file as one streaming PUT bound to the file's bytes and length

- **Actor:** a downstream transfer caller running `uploadFileToObject` through
  `Blob.Transport.Std.runStd`.
- **Boundary:** public `Blob.Transfer.Std.uploadFileToObject` over loopback TCP and the local
  filesystem.
- **Given:** source `<dir>/source.bin` containing `patternBytes 65537`; peer mode
  `put <capture-path>`; capture file in the same temporary directory.
- **When:** the caller runs `uploadFileToObject client objectRef source`.
- **Then:**
  1. `.ok result` with `result.bytesRead = 65537`, `result.partCount = 1`, `result.etag = none`.
  2. The peer capture is parsed into named fields and each is bound: `METHOD = "PUT"`,
     `TARGET = "/bucket/key"`, `CL = 65537` (the source file's metadata size),
     `SHA = "UNSIGNED-PAYLOAD"`, and hex `BODY` decoded to bytes equal to the source file bytes.
  3. The parsed trace has exactly one request: `PUT /bucket/key`, `CL = 65537`,
     `SHA = UNSIGNED-PAYLOAD`, and no second request within the peer timeout.
  4. Internal read-piece size is not observable at the peer boundary and is not asserted here; the
     65537-byte input exercises the 64 KiB read boundary end to end.
- **Why:** the upload declares the file's exact size, streams the file's bytes, signs the source as
  `UNSIGNED-PAYLOAD`, issues one request, and reports the result fields.
- **Reachability:** `new surface`.
- **Base observation:** at base the public upload-from-file boundary is absent under any name; no
  base API opens a local file for `putObject`.

## FT6 — Upload of an empty file sends one zero-length PUT and returns `partCount = 1`

- **Actor:** a downstream transfer caller running `uploadFileToObject`.
- **Boundary:** public `Blob.Transfer.Std.uploadFileToObject` over loopback TCP and the local
  filesystem.
- **Given:** source `<dir>/empty.bin` with zero bytes; peer mode `put <capture-path>`.
- **When:** the caller runs the upload.
- **Then:**
  1. `.ok result` with `result.bytesRead = 0`, `result.partCount = 1`, `result.etag = none`.
  2. Parsed capture fields: `METHOD = "PUT"`, `TARGET = "/bucket/key"`, `CL = 0`,
     `SHA = "UNSIGNED-PAYLOAD"`, and decoded `BODY` with zero bytes.
  3. Exactly one parsed trace line `PUT /bucket/key`, `CL = 0`, `SHA = UNSIGNED-PAYLOAD`, and no
     second request.
- **Why:** a single streaming PUT is still one request carrying bytes (a zero-length body) and
  reports `partCount = 1` rather than zero.
- **Reachability:** `new surface`.
- **Base observation:** at base the public upload-from-file boundary is absent under any name.

## FT7 — Upload refusals happen before any connection

- **Actor:** a downstream transfer caller running `uploadFileToObject`.
- **Boundary:** public `Blob.Transfer.Std.uploadFileToObject` over loopback TCP and the local
  filesystem.
- **Given:** source path `<dir>/missing.bin` absent; a fresh `refuse-probe` peer per attempt.
- **When:** the caller invokes the upload with `{ partSize := 0 }`, `{ concurrency := 0 }`,
  `{ maxAttempts := 0 }`, and with default options on the missing source.
- **Then:**
  1. `{ partSize := 0 }` returns `.error (.options "partSize must be positive")`.
  2. `{ concurrency := 0 }` returns `.error (.options "concurrency must be positive")`.
  3. `{ maxAttempts := 0 }` returns `.error (.options "maxAttempts must be positive")`.
  4. The missing source returns `.error (.io _)`.
  5. Each attempt's peer prints `SEEN 0`; the connection detector's affirmative control is a valid
     upload of an existing file against a fresh `refuse-probe` peer, which produces `SEEN 1`.
- **Why:** option validation and local metadata failure return before any PUT or socket connection,
  with typed `.options`/`.io` failures.
- **Reachability:** `new surface`.
- **Base observation:** at base the public upload-from-file boundary is absent under any name.

## FT8 — Upload provider failure maps to a typed object failure with one request

- **Actor:** a downstream transfer caller running `uploadFileToObject`.
- **Boundary:** public `Blob.Transfer.Std.uploadFileToObject` over loopback TCP and the local
  filesystem.
- **Given:** source `<dir>/source.bin` containing `"hello"` (5 bytes); peer mode `put-error`
  (reads the declared body, then answers 500 with an S3 `<Error><Code>InternalError</Code>...`
  document).
- **When:** the caller runs the upload once.
- **Then:**
  1. `.error (.object (.service response))` with `response.code = "InternalError"`.
  2. The parsed trace has exactly one request `PUT /bucket/key` with `CL = 5` and
     `SHA = UNSIGNED-PAYLOAD`, and no second attempt within the peer timeout.
- **Why:** an object-operation failure surfaces as `Failure.object` with the provider's typed error
  and the Std mode does not retry.
- **Reachability:** `new surface`.
- **Base observation:** at base the public upload-from-file boundary is absent under any name.

## Focused check with no selected scenario

- **Import boundary:** `packages/transfer-std/BlobTransferStd.lean` imports no `Std.Async`,
  `LeanIn`, `BlobTransportLeanin`, or `TransportLeanin` module. `run.sh` checks the detector with
  the affirmative control `printf 'import LeanIn\n'` (must match), then checks the module against
  `Std\.Async|LeanIn|BlobTransportLeanin|TransportLeanin` (must not match).
- **Reachability:** `focused alternative` — no behavioral scenario fits a source-import boundary.
- **Package-local check:** `blob-transfer-std-check` runs against its own loopback peer from
  `run.sh`.
