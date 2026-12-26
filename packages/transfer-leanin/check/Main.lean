/-
  Conformance check for the shared file-transfer helpers in `Blob.Transfer.Leanin`.

  The check imports the published package root `BlobTransferLeanin` and drives the Common helpers
  over `LeanIn.FS.File` on a caller-owned `BlockingPool` and `Hooks`, on a fresh temporary
  directory created and removed here. It creates no peer, network connection, clock, or external
  process. Every case prints one `PASS` or `FAIL` line and the process exits nonzero on a mismatch.
-/
import Blob.Transfer
import BlobTransferLeanin
import LeanIn.FS.Error
import LeanIn.FS.File
import LeanIn.FS.Namespace
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Blocking
import LeanIn.Runtime.Io
import LeanIn.Runtime.Leaf
import LeanIn.Sched.Executor
import LeanIn.Task.Error

open Blob.Transfer.Leanin

namespace BlobTransferLeaninCheck

/-! ## Reporting -/

structure Reporter where
  failures : IO.Ref Nat
  total : IO.Ref Nat

namespace Reporter

def new : IO Reporter := do
  pure { failures := ← IO.mkRef 0, total := ← IO.mkRef 0 }

def pass (reporter : Reporter) (label : String) : IO Unit := do
  reporter.total.modify (· + 1)
  IO.println s!"PASS {label}"

def fail (reporter : Reporter) (label detail : String) : IO Unit := do
  reporter.total.modify (· + 1)
  reporter.failures.modify (· + 1)
  IO.println s!"FAIL {label}: {detail}"

def checkEq {α : Type} [BEq α] [Repr α] (reporter : Reporter) (label : String)
    (expected actual : α) : IO Unit :=
  if expected == actual then reporter.pass label
  else reporter.fail label s!"expected {repr expected}, got {repr actual}"

end Reporter

/-! ## Runtime helpers -/

private abbrev Executor := LeanIn.Runtime.Executor 256

private def runE {α : Type} (executor : Executor) (action : FileM α) :
    IO (Except LeanIn.FS.FsError α) :=
  LeanIn.Runtime.run executor action

private def reportUnit (reporter : Reporter) (label : String)
    (outcome : Except LeanIn.FS.FsError Unit) : IO Unit :=
  match outcome with
  | .ok () => reporter.pass label
  | .error error => reporter.fail label (reprStr error)

private def expectOk {α : Type} (reporter : Reporter) (label : String)
    (outcome : Except LeanIn.FS.FsError α) : IO (Option α) :=
  match outcome with
  | .ok value => pure (some value)
  | .error error => do
      reporter.fail label (reprStr error)
      pure none

private def textOf (bytes : ByteArray) : String :=
  String.fromUTF8? bytes |>.getD s!"<{bytes.size} octets>"

private def checkBytes (reporter : Reporter) (label expected : String)
    (actual : ByteArray) : IO Unit :=
  if actual == expected.toUTF8 then reporter.pass label
  else reporter.fail label s!"expected {repr expected}, got {repr (textOf actual)}"

/-- The constructor class of a shared transfer failure, for matching without `BEq`. -/
private def failureClass : Blob.Transfer.Failure → String
  | .cancelled => "cancelled"
  | .io _ => "io"
  | .plan _ => "plan"
  | .uploadPlan _ => "uploadPlan"
  | .options _ => "options"
  | .transport _ => "transport"
  | .object _ => "object"
  | .part _ => "part"

/-! ## XFER1 — Common file helpers over LeanIn.FS.File round-trip and commit -/

private def checkFailureMapping (reporter : Reporter) : IO Unit := do
  reporter.checkEq "XFER1.failure.cancelled maps to cancelled" "cancelled"
    (failureClass (failureOfFs .cancelled))
  reporter.checkEq "XFER1.failure.closed maps to io" "io"
    (failureClass (failureOfFs .closed))
  reporter.checkEq "XFER1.failure.runtime maps to io" "io"
    (failureClass (failureOfFs (.runtime "x")))

private def checkXfer1 (reporter : Reporter) : IO Unit := do
  let dir ← IO.FS.createTempDir
  let tempPath := (dir / "download.tmp").toString
  let finalPath := (dir / "committed.bin").toString
  let pool ← LeanIn.Runtime.BlockingPool.new 1
  let hooks ← LeanIn.Runtime.Hooks.new
  let env : FileEnv := { pool := pool, hooks := hooks }
  let executor : Executor ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  try
    checkFailureMapping reporter
    let openOutcome ← runE executor (openDownloadTemp env tempPath)
    match ← expectOk reporter "XFER1.open-download-temp" openOutcome with
    | none => pure ()
    | some handle => do
        reportUnit reporter "XFER1.write.offset-0"
          (← runE executor (writeAllAt handle 0 "hello ".toUTF8))
        reportUnit reporter "XFER1.write.offset-6"
          (← runE executor (writeAllAt handle 6 "world".toUTF8))
        match ← runE executor (readExactAt handle 0 11) with
        | .ok bytes => checkBytes reporter "XFER1.read.roundtrip" "hello world" bytes
        | .error error => reporter.fail "XFER1.read.roundtrip" (reprStr error)
        match ← runE executor (readExactAt handle 3 5) with
        | .ok bytes => checkBytes reporter "XFER1.read.offset-3" "lo wo" bytes
        | .error error => reporter.fail "XFER1.read.offset-3" (reprStr error)
        match ← runE executor (readExactAt handle 0 0) with
        | .ok bytes =>
            if bytes.isEmpty then reporter.pass "XFER1.read.empty"
            else reporter.fail "XFER1.read.empty" s!"expected empty, got {repr (textOf bytes)}"
        | .error error => reporter.fail "XFER1.read.empty" (reprStr error)
        match ← runE executor (readExactAt handle 7 5) with
        | .error fsError => do
            reporter.pass "XFER1.read.past-end-typed-error"
            reporter.checkEq "XFER1.read.past-end-maps-io" "io"
              (failureClass (failureOfFs fsError))
        | .ok bytes => do
            reporter.fail "XFER1.read.past-end-typed-error"
              s!"expected typed FsError, got {repr (textOf bytes)}"
            reporter.fail "XFER1.read.past-end-maps-io"
              "no typed error was observed to map"
        reportUnit reporter "XFER1.close"
          (← runE executor (LeanIn.FS.File.close handle))
        reportUnit reporter "XFER1.commit-rename"
          (← runE executor (commitRename env tempPath finalPath))
        let tempFile : System.FilePath := tempPath
        let tempExists ← System.FilePath.pathExists tempFile
        if !tempExists then reporter.pass "XFER1.commit.temp-path-absent"
        else reporter.fail "XFER1.commit.temp-path-absent" "the temporary path still exists"
        match ← runE executor (openUploadSource env tempPath) with
        | .error _ => reporter.pass "XFER1.commit.temp-open-refused"
        | .ok leaked => do
            reporter.fail "XFER1.commit.temp-open-refused"
              "the temporary path still opened for upload"
            let _ ← runE executor (LeanIn.FS.File.close leaked)
            pure ()
        match ← expectOk reporter "XFER1.upload-source.open"
            (← runE executor (openUploadSource env finalPath)) with
        | none => pure ()
        | some source => do
            match ← runE executor (LeanIn.FS.File.readAt source 0 11) with
            | .ok (some bytes) =>
                checkBytes reporter "XFER1.upload-source.prefix" "hello world" bytes
            | .ok none =>
                reporter.fail "XFER1.upload-source.prefix"
                  "expected 11 bytes, observed end of file"
            | .error error => reporter.fail "XFER1.upload-source.prefix" (reprStr error)
            match ← runE executor (LeanIn.FS.File.readAt source 11 1) with
            | .ok none => reporter.pass "XFER1.upload-source.exact-length"
            | .ok (some bytes) =>
                reporter.fail "XFER1.upload-source.exact-length"
                  s!"expected end of file at offset 11, got {repr (textOf bytes)}"
            | .error error => reporter.fail "XFER1.upload-source.exact-length" (reprStr error)
            match ← runE executor (writeAllAt source 0 "x".toUTF8) with
            | .error _ => reporter.pass "XFER1.upload-source.read-only"
            | .ok () =>
                reporter.fail "XFER1.upload-source.read-only"
                  "a write through the upload source succeeded"
            reportUnit reporter "XFER1.upload-source.close"
              (← runE executor (LeanIn.FS.File.close source))
  finally
    try LeanIn.Runtime.BlockingPool.shutdownAndWait pool catch _ => pure ()
    try IO.FS.removeDirAll dir catch _ => pure ()

/-! ## Entry point -/

def run : IO UInt32 := do
  let reporter ← Reporter.new
  try
    checkXfer1 reporter
  catch error =>
    reporter.fail "XFER1.setup" (toString error)
  let failures ← reporter.failures.get
  let total ← reporter.total.get
  if failures == 0 then
    IO.println s!"{total} checks passed"
    pure 0
  else do
    IO.println s!"{failures} of {total} checks failed"
    pure 1

end BlobTransferLeaninCheck

def main (_args : List String) : IO UInt32 :=
  BlobTransferLeaninCheck.run
