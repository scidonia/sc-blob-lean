/-
  Shared file-transfer helpers in the `Blob.Transfer.Leanin` namespace.

  The helpers are thin positional-file building blocks over LeanIn's asynchronous filesystem
  surface (`LeanIn.FS.File`, `LeanIn.FS.Namespace`) and reuse the root `Blob.Transfer` failure
  model. They own no upload or download orchestration: range planning, concurrency, retry, and
  request shaping belong to the Download and Upload modules.

  Every helper runs in `FileM`: `LeanIn.Task.EAsync LeanIn.FS.FsError`, so the caller owns the
  executor and the `BlockingPool`/`Hooks` handles carried by `FileEnv` and drives the task. No
  helper creates a pool, thread, clock, or hidden buffer. `LeanIn.FS.File` stays opaque; no
  constructor or eliminator over it is added here.

  Failure details are bounded and describe only the failure class, never a file path, credential,
  header, or signed URL.

  - `FileEnv` — caller-supplied runtime handles (`pool`, `hooks`).
  - `FileM` — the `FsError`-carrying asynchronous effect.
  - `failureOfFs` — maps an `FsError` to a `Blob.Transfer.Failure` (`.cancelled` stays
    `.cancelled`; closed, OS, and runtime failures become `.io` with a bounded class detail).
  - `openDownloadTemp` — opens a temporary download destination read+write, creating or truncating
    it.
  - `openUploadSource` — opens an existing file read-only for upload; LeanIn's own open refuses a
    directory or other non-regular file.
  - `writeAllAt` — writes `bytes` at `offset` through `LeanIn.FS.File.writeAllAt`, reporting a
    later chunk failure and a short write as typed `FsError`s rather than accepting them.
  - `readExactAt` — loops `LeanIn.FS.File.readAt` across short reads with bounded per-call
    `maxBytes`, returns exactly `length` bytes, and refuses EOF before `length`. `length = 0`
    returns empty without a read call.
  - `commitRename` — renames a temporary path into place through `LeanIn.FS.rename` (from
    `LeanIn.FS.Namespace`);
    same-filesystem rename semantics, with cross-device refusal surfacing as a typed `FsError`.
-/
import Blob.Transfer
import LeanIn.FS.File
import LeanIn.FS.Namespace
import LeanIn.Runtime.Blocking
import LeanIn.Runtime.Leaf

namespace Blob.Transfer.Leanin

/-- The caller-owned runtime handles the file helpers submit work through: a bounded blocking pool
and its liveness `Hooks`. The caller creates, uses, and shuts down the pool. -/
structure FileEnv where
  pool : LeanIn.Runtime.BlockingPool
  hooks : LeanIn.Runtime.Hooks

/-- The file helpers' effect: LeanIn's asynchronous computation carrying a typed `FsError`. The
caller drives it on its own executor. -/
abbrev FileM : Type → Type := LeanIn.Task.EAsync LeanIn.FS.FsError

/-- Bound a failure detail so an error string stays short and carries only the class and message,
never a path or credential. -/
private def boundedDetail (message : String) : String :=
  if message.length > 256 then (message.take 256).toString ++ "..." else message

/-- Map a `LeanIn.FS.FsError` to the shared `Blob.Transfer.Failure`: cancellation stays distinct,
while a closed handle, OS error, or runtime refusal is an `.io` failure naming its class and a
bounded message taken from the error itself. No file path is interpolated. -/
def failureOfFs : LeanIn.FS.FsError → Blob.Transfer.Failure
  | .cancelled => .cancelled
  | .closed => .io "file operation failed: handle closed"
  | .os errno message => .io s!"file operation failed: os error {errno}: {boundedDetail message}"
  | .runtime message => .io s!"file operation failed: runtime: {boundedDetail message}"

/-- Open a temporary download destination in read+write mode, creating the file or truncating an
existing one. Writes go through explicit offsets; the caller closes the handle. -/
def openDownloadTemp (env : FileEnv) (path : String) : FileM LeanIn.FS.File :=
  LeanIn.FS.File.open env.pool env.hooks path
    { read := true, write := true, create := true, truncate := true }

/-- Open an existing source file read-only for upload. LeanIn's open refuses directories and any
other non-regular file with a typed `FsError`. -/
def openUploadSource (env : FileEnv) (path : String) : FileM LeanIn.FS.File :=
  LeanIn.FS.File.open env.pool env.hooks path { read := true }

/-- Write `bytes` at `offset` through `LeanIn.FS.File.writeAllAt`, using the default chunk size.
A failure that stops a later chunk (`WriteAllResult.failure?`) is thrown as that typed `FsError`,
and a short write (`written != bytes.size`) is refused with a typed I/O failure rather than
silently accepted. Accepted bytes are never rolled back. -/
def writeAllAt (f : LeanIn.FS.File) (offset : UInt64) (bytes : ByteArray) : FileM Unit := do
  let result ← LeanIn.FS.File.writeAllAt f offset bytes
  match result.failure? with
  | some error => throw error
  | none =>
      if result.written != bytes.size then
        throw (LeanIn.FS.FsError.ioFailure
          s!"writeAllAt: accepted {result.written} of {bytes.size} bytes")
      else
        pure ()

/-- Largest per-call `readAt` request this helper issues; also the default chunk size and well
inside LeanIn's `1..2^31-1` `maxBytes` rule. -/
private def maxReadBytes : Nat := 1048576

/-- Largest accepted offset-plus-length sum: `2^63 - 1`. -/
private def maxFileExtent : Nat := 9223372036854775807

private partial def readExactLoop (f : LeanIn.FS.File) (offset : UInt64) (remaining : Nat)
    (acc : ByteArray) : FileM ByteArray := do
  if remaining == 0 then
    pure acc
  else
    let want := min remaining maxReadBytes
    match ← LeanIn.FS.File.readAt f offset want with
    | none => throw (LeanIn.FS.FsError.ioFailure "readExactAt: unexpected end of file")
    | some bytes =>
        if bytes.isEmpty then
          throw (LeanIn.FS.FsError.ioFailure "readExactAt: unexpected end of file")
        else
          let got := bytes.size
          if got > remaining then
            throw (LeanIn.FS.FsError.ioFailure
              "readExactAt: read returned more bytes than requested")
          else
            readExactLoop f (offset + got.toUInt64) (remaining - got) (acc ++ bytes)

/-- Read exactly `length` bytes starting at `offset`, looping `LeanIn.FS.File.readAt` across short
reads with a per-call bound of at most `maxReadBytes`. `length = 0` returns an empty array without
issuing a read. A read that reaches EOF before `length` bytes fail with a typed I/O failure; an
`offset + length` past `2^63 - 1` is refused as an invalid argument before any read. -/
def readExactAt (f : LeanIn.FS.File) (offset : UInt64) (length : Nat) : FileM ByteArray := do
  if offset.toNat > maxFileExtent then
    throw (LeanIn.FS.FsError.invalidArgument "readExactAt: offset exceeds 2^63 - 1")
  if length > maxFileExtent - offset.toNat then
    throw (LeanIn.FS.FsError.invalidArgument "readExactAt: offset + length exceeds 2^63 - 1")
  if length == 0 then
    pure ByteArray.empty
  else
    readExactLoop f offset length ByteArray.empty

/-- Rename `fromPath` to `toPath` through `LeanIn.FS.rename` (from `LeanIn.FS.Namespace`),
committing a temporary file
into place. The rename carries the OS same-filesystem semantics, including replacement; a
cross-device refusal (`EXDEV`) surfaces as a typed `FsError`. -/
def commitRename (env : FileEnv) (fromPath toPath : String) : FileM Unit :=
  LeanIn.FS.rename env.pool env.hooks fromPath toPath

end Blob.Transfer.Leanin
