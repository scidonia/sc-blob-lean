# LeanIn transfer Common file contracts

These contracts state what a downstream LeanIn caller observes at the boundary of the shared file
helpers in `Blob.Transfer.Leanin` (`packages/transfer-leanin`). The caller imports the published
package root `BlobTransferLeanin` and drives the Common helpers over `LeanIn.FS.File` on a
caller-owned `BlockingPool` and `Hooks`. The subject's file boundary is a local temporary
directory created and removed by the check; no network mock, model, clock, or public network is
involved, and no assertion depends on elapsed time.

The scenario driver is the package check `packages/transfer-leanin/check/Main.lean`, built and run
by `packages/transfer-leanin/check/run.sh`. It prints one `PASS` or `FAIL` line per assertion and
exits nonzero on any mismatch; a silently skipped case is a defect. This document is the persisted
scenario record; the check driver is `packages/transfer-leanin/check/Main.lean`.

## Base revision observation

`BlobTransferLeanin` and its Common helpers are a new surface at base revision
`645753c04f24af27e09ac8d4365e1c12ec389fa4`.

Absence evidence on the `git show` path detector:

```
$ git show 645753c04f24af27e09ac8d4365e1c12ec389fa4:packages/transfer-leanin/BlobTransferLeanin/Common.lean
fatal: path 'packages/transfer-leanin/BlobTransferLeanin/Common.lean' exists on disk, but not in '645753c04f24af27e09ac8d4365e1c12ec389fa4'
exit 128
```

The path exists only as an untracked working-tree file; the base revision tree contains no
`packages/transfer-leanin` package or `Common.lean` module.

Detector-validity control, the same `git show` path detector on an existing root module:

```
$ git show 645753c04f24af27e09ac8d4365e1c12ec389fa4:Blob/Transfer.lean
/-
  Shared transfer types: the download and upload options, results, and typed failures used by
  the transfer modes.
...
exit 0
```

The base `Blob/Transfer.lean` is the values-only shared transfer module and defines no file
helpers. Equivalent-exposure check across the base tree's Lean sources finds no adapter or helper
module under any name:

```
$ git grep -n -E 'BlobTransferLeanin|LeanIn\.FS\.File' 645753c04f24af27e09ac8d4365e1c12ec389fa4 -- '*.lean'
(no output)
exit 1
```

Expected failure of the check against the base revision: importing `BlobTransferLeanin` fails
because the package and module are absent.

The commands above were recorded from the worktree root against nominal base revision
`645753c04f24af27e09ac8d4365e1c12ec389fa4` (the `git show` output `exists on disk, but not in ...`
reflects the untracked new package); the recorded evidence remains valid and reproducible. The
control and equivalent-exposure commands confirm the `git show` path detector and the tracked Lean
source search were both live.

## Scenario

### XFER1 — Common file helpers over LeanIn.FS.File round-trip and commit

- **Actor:** a downstream LeanIn caller importing `BlobTransferLeanin` and using the
  `Blob.Transfer.Leanin` Common helpers.
- **Boundary:** public `BlobTransferLeanin` package import and the Common helpers
  `openDownloadTemp`, `writeAllAt`, `readExactAt`, `commitRename`, `openUploadSource`, and
  `failureOfFs` over `LeanIn.FS.File` on a caller-owned `BlockingPool`/`Hooks`; a local temporary
  directory created and removed by the check.
- **Given:** a fresh temporary directory and a `FileEnv` over the caller's `BlockingPool` (one
  worker) and `Hooks`.
- **When:** the caller opens a download temporary file with `openDownloadTemp`; writes `hello ` at
  offset `0` and `world` at offset `6` through `writeAllAt`; reads through `readExactAt` at offset
  `0` length `11`, at offset `3` length `5`, at offset `0` length `0`, and at offset `7` length
  `5`; closes the handle through `LeanIn.FS.File.close`; commits through `commitRename` to a
  destination path in the same directory; opens the committed path with `openUploadSource` and
  reads its prefix with `LeanIn.FS.File.readAt` at offset `0` length `11` and at offset `11` length
  `1`; attempts a write through the upload source; and maps `failureOfFs` for `.cancelled`,
  `.closed`, and `.runtime "x"`.
- **Then:** the read at offset `0` length `11` yields exactly `hello world`; the read at offset `3`
  length `5` yields exactly `lo wo`; the read at offset `0` length `0` yields an empty byte array;
  the read at offset `7` length `5` fails with a typed `FsError` mapped to `.io`, never a short
  success; `failureOfFs .cancelled` is `.cancelled`, while `failureOfFs .closed` and
  `failureOfFs (.runtime "x")` are `.io`; after `commitRename` the temporary path no longer exists
  and can no longer be opened by `openUploadSource`, while the destination path yields exactly
  `hello world` at offset `0` length `11` and end of file at offset `11`; `openUploadSource` opens
  the committed file read-only, so the prefix read returns the expected bytes and a `writeAllAt`
  attempt through it fails with a typed `FsError`; the temporary handle is closed before the
  commit, the upload source is closed after the reads, and the temporary directory is removed
  best-effort when the check ends, including on failure.
- **Reachability:** `new surface`; absent boundary recorded above.
- **Mock shape:** no network mock; a deterministic local temporary directory created with
  `IO.FS.createTempDir`, fixed file content, and cleanup of the directory; a caller-owned blocking
  pool created for the check and shut down before exit; no elapsed-time assertion.
- **Driver assertions:** the check prints one `PASS` or `FAIL` line per assertion (labels prefixed
  `XFER1.`) and exits nonzero on any mismatch; the final line reports the passed check count or
  the failure count. A failure of an earlier step reports `FAIL` for that step rather than a pass
  for a dependent assertion.
- **Paths:** `tests/transport-leanin-pooled/Common.contract.md`,
  `packages/transfer-leanin/check/Main.lean`, `packages/transfer-leanin/check/run.sh`.
- **Focused command:**
```bash
flock /tmp/maren-heavy-build.lock nix develop path:$PWD -c packages/transfer-leanin/check/run.sh
```
