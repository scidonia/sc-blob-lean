# Transfer planning contracts

The transfer-plan surface is pure. A caller supplies a declared byte length and a chunk size and
receives either a typed plan error or a range plan; download and upload callers supply option
records and receive either a typed failure or a validated unit. No payload is read or allocated
by planning, and no call opens a socket, a clock, a file, or a process.

These contracts state what a downstream caller observes at that boundary. Each is a downstream
Lean check in this directory. A check prints one `PASS` or `FAIL` line per case and exits nonzero
when a case fails.

### TP1 — `planRanges` splits a declared length into contiguous ranges with a shorter final range

- **Actor:** a downstream transfer caller using `Blob.Transfer`.
- **Boundary:** public call `Blob.Transfer.Plan.planRanges`.
- **Given:** `inputLength = 11`, `chunkSize = 4`.
- **When:** the caller calls `planRanges 11 4` once.
- **Then:** the result is `.ok` with `inputLength = 11`, `chunkSize = 4`, and `ranges.toList`
  equal to exactly `[{offset := 0, length := 4}, {offset := 4, length := 4}, {offset := 8,
  length := 3}]`; the check compares the parsed `Range` records (both offset and length bound),
  not concatenated text.
- **Why:** chunk splitting must cover the declared length once, in ascending order, without
  overlap, and only the final range is shorter.

### TP2 — a zero chunk size is refused with the typed plan error

- **Actor:** a downstream transfer caller using `Blob.Transfer`.
- **Boundary:** public call `Blob.Transfer.Plan.planRanges`.
- **Given:** `inputLength = 11`, `chunkSize = 0`.
- **When:** the caller calls `planRanges 11 0`.
- **Then:** the result is exactly `.error .chunkSizeZero` (matched by constructor, not by text);
  a positive control in the same check shows `planRanges 11 4` is `.ok`, so the detector
  distinguishes a success from the refusal.
- **Why:** zero chunk size cannot make progress; the refusal is typed and carries no free-form
  message.

### TP3 — a zero input length plans an empty range list

- **Actor:** a downstream transfer caller using `Blob.Transfer`.
- **Boundary:** public call `Blob.Transfer.Plan.planRanges`.
- **Given:** `inputLength = 0`, `chunkSize = 4`.
- **When:** the caller calls `planRanges 0 4`.
- **Then:** the result is `.ok` with `inputLength = 0`, `chunkSize = 4`, and `ranges.toList` the
  empty list (an explicitly empty plan, not a refusal or a one-element zero-length range).
- **Why:** a zero-byte input needs no range requests and must not produce a zero-length range.

### TP4 — download options default values and validation

- **Actor:** a downstream download caller using `Blob.Transfer.DownloadOptions`.
- **Boundary:** public `Blob.Transfer.DownloadOptions` fields/defaults and
  `Blob.Transfer.DownloadOptions.validate`.
- **Given:** the default `DownloadOptions` (`chunkSize = 8388608`, `concurrency = 4`,
  `temporarySuffix = ".part"`), then one value with `concurrency = 0`, and one with
  `temporarySuffix = ""`.
- **When:** the caller constructs each value and calls `validate` once per value.
- **Then:** the defaults return `.ok ()`; `concurrency = 0` returns exactly `.error (.options
  "concurrency must be positive")`; empty `temporarySuffix` returns exactly `.error (.options
  "temporarySuffix must be non-empty")`; each refusal binds the `options` constructor and its
  field value, and the valid control in the same check shows the detector distinguishes the two
  outcomes.
- **Why:** invalid concurrency or an empty suffix cannot make a safe temporary-file commit, and a
  shared validation helper must refuse them with the typed option failure rather than silently
  ignoring them.

### TP5 — upload options default values and validation

- **Actor:** a downstream upload caller using `Blob.Transfer.UploadOptions`.
- **Boundary:** public `Blob.Transfer.UploadOptions` fields/defaults and
  `Blob.Transfer.UploadOptions.validate`.
- **Given:** the default `UploadOptions` (`partSize = 8388608`, `concurrency = 4`,
  `maxAttempts = 3`, `multipartThreshold = 67108864`), then one value each with `partSize = 0`,
  `concurrency = 0`, and `maxAttempts = 0`.
- **When:** the caller constructs each value and calls `validate` once per value.
- **Then:** the defaults return `.ok ()`; the three invalid values return exactly `.error
  (.options "partSize must be positive")`, `.error (.options "concurrency must be positive")`,
  and `.error (.options "maxAttempts must be positive")` in the specified field-check order; each
  refusal binds the `options` constructor and its detail, and the valid control in the same check
  shows the detector distinguishes the outcomes.
- **Why:** a zero part size, zero concurrency, or zero attempt count cannot make a bounded
  multipart transfer; the shared validation helper refuses them with the typed option failure.
