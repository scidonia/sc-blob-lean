/-
  The LeanIn download write-count contract program.

  A downstream consumer imports `BlobTransferLeanin.Download` and `BlobTransportLeanin`, builds one
  `Pooled` with `Pooled.create executor config controls` over a fresh one-worker executor whose
  carriers are started, and invokes `Blob.Transfer.Leanin.download pooled env request` from the
  unpinned caller with a caller-owned `FileEnv` (`BlockingPool` and `Hooks`) and a fixed-clock
  `Blob.Client PooledM`; no carrier loop or owner-thread driving is used. The program runs exactly
  one download per process, starts one fresh scripted loopback peer (`peer.c`, bound only to
  `127.0.0.1`) and uses the destination path given as its third argument, closes the pool with
  `Pooled.close` while the carriers still run, then stops and joins the carriers and shuts down the
  blocking pool and peer.

  Modes (second argument):
  * `dl7-short`: object length 8, declared length 8, chunk size 8, concurrency 1, temporary suffix
    `.part`; the peer answers the ranged GET with a 206 chunked body holding only 4 bytes. The
    result is `.error (.range failure)` for range index 0 covering offset 0 length 8 with an
    `.object (.build _)` underlying failure; the destination and temporary path are absent.
  * `good8`: the same request shape against the peer's `good8` mode serving `abcdefgh`; the result
    is `.ok` with `bytesWritten = 8`, `rangeCount = 1`, `etag = none`; the destination bytes equal
    `abcdefgh`; the temporary path is absent.

  The program prints one `PASS` or `FAIL` line per assertion and exits 0 iff zero failures.
-/
import Blob.Transfer
import Blob.S3
import Blob.S3.Object
import BlobTransportLeanin
import BlobTransferLeanin.Common
import BlobTransferLeanin.Download
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Blocking
import LeanIn.Runtime.Clock
import LeanIn.Runtime.Io
import LeanIn.Runtime.Leaf
import LeanIn.Sched.Executor
import LeanIn.Task.Error

open Blob.Transfer
open Blob.Transfer.Leanin
open Blob.Transport.Leanin

namespace BlobTransferLeaninWriteCount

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

def check (reporter : Reporter) (label : String) (condition : Bool) : IO Unit :=
  if condition then reporter.pass label
  else reporter.fail label "the condition was false"

def checkEq {α : Type} [BEq α] [Repr α] (reporter : Reporter) (label : String)
    (expected actual : α) : IO Unit :=
  if expected == actual then reporter.pass label
  else reporter.fail label s!"expected {repr expected}, got {repr actual}"

end Reporter

/-! ## The scripted loopback peer -/

structure Peer where
  port : Nat
  child : IO.Process.Child { stdin := .piped, stdout := .piped, stderr := .inherit }

private def readLine (handle : IO.FS.Handle) (limit : Nat) : IO String := do
  let mut bytes : Array UInt8 := #[]
  let mut go := true
  while go && bytes.size < limit do
    let chunk ← handle.read 1
    if chunk.size == 0 then
      go := false
    else if chunk.get! 0 == 10 then
      go := false
    else
      bytes := bytes.push (chunk.get! 0)
  pure (String.fromUTF8? (ByteArray.mk bytes) |>.getD "")

private def readLineFrom (handle : IO.FS.Handle) (limit : Nat) (timeoutMs : Nat := 5000) :
    IO (Option String) := do
  let reader ← IO.asTask (readLine handle limit) _root_.Task.Priority.dedicated
  let mut finished := false
  let mut waited : Nat := 0
  while !finished && waited < timeoutMs do
    finished ← IO.hasFinished reader
    if !finished then
      IO.sleep 10
      waited := waited + 10
  if finished then do
    match ← IO.wait reader with
    | .error _ => pure none
    | .ok line => pure (some line)
  else pure none

private def startPeer (executable mode : String) : IO Peer := do
  let child : IO.Process.Child { stdin := .piped, stdout := .piped, stderr := .inherit } ←
    IO.Process.spawn {
      cmd := executable
      args := #[mode]
      stdin := .piped
      stdout := .piped
      stderr := .inherit }
  let line ← readLineFrom child.stdout 128 5000
  let text := (line.getD "").trimAscii.toString
  let port? : Option Nat :=
    if text.startsWith "PORT " then (text.drop 5).toString.toNat? else none
  match port? with
  | some port => pure { port, child }
  | none => do
      try child.kill catch _ => pure ()
      throw (IO.userError s!"the peer printed {reprStr text} instead of a port line")

private def stopPeer (peer : Peer) : IO Unit := do
  try
    peer.child.stdin.putStr "QUIT\n"
    peer.child.stdin.flush
  catch _ => pure ()
  try let _ ← peer.child.wait catch _ => pure ()
  try peer.child.kill catch _ => pure ()

/-! ## Runtime setup and shared assertions -/

private abbrev Executor := LeanIn.Runtime.Executor 256

private def freshExecutor (workers : Nat) : IO Executor :=
  LeanIn.Sched.Executor.new LeanIn.Task.Item 256 workers

private def newStop : IO (LeanIn.Task.Task Unit) := do
  let cell ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let token ← LeanIn.Task.Cancel.new
  pure { cell, token }

private def liveControls : IO TransportLeanin.Controls := do
  let hooks ← LeanIn.Runtime.Hooks.new
  pure { hooks := hooks
         clock := LeanIn.Runtime.Clock.live hooks
         stop := ← newStop }

private def clientFor (port : Nat) : Blob.Client PooledM :=
  { endpoint :=
      { scheme := "http"
        host := "127.0.0.1"
        port := some port
        region := "test" }
    credentials :=
      { accessKeyId := "AKIDEXAMPLE"
        secretAccessKey := "contract-secret-value" }
    clock := pure { date := "20200101", time := "000000" } }

private def invokeDownload (pooled : Pooled) (env : FileEnv) (peer : Peer)
    (destination : String) :
    IO (Except DownloadFailure DownloadResult) := do
  let request : DownloadRequest :=
    { client := clientFor peer.port
      object := { bucket := "bucket", key := "key" }
      destination := destination
      options := { chunkSize := 8, concurrency := 1, temporarySuffix := ".part" }
      declaredLength := some 8
      cancel := none }
  download pooled env request

private def textOf (bytes : ByteArray) : String :=
  String.fromUTF8? bytes |>.getD s!"<{bytes.size} octets>"

private def checkAbsent (reporter : Reporter) (label : String)
    (path : System.FilePath) : IO Unit := do
  let present ← System.FilePath.pathExists path
  if !present then
    reporter.pass (label ++ " absent")
  else
    reporter.fail (label ++ " absent") s!"{path} exists"

private def checkDl7Short (reporter : Reporter) (label : String)
    (outcome : Except DownloadFailure DownloadResult)
    (destination : String) : IO Unit := do
  match outcome with
  | .error (.range failure) => do
      reporter.checkEq (label ++ " range failure index") 0 failure.index
      reporter.checkEq (label ++ " range failure range") { offset := 0, length := 8 }
        failure.range
      match failure.failure with
      | .object (.build _) =>
          reporter.pass (label ++ " range failure is .object (.build _)")
      | other =>
          reporter.fail (label ++ " range failure is .object (.build _)") (reprStr other)
  | other =>
      reporter.fail (label ++ " result is .error (.range _)") (reprStr other)
  checkAbsent reporter (label ++ " destination path") (System.FilePath.mk destination)
  checkAbsent reporter (label ++ " temporary path") (System.FilePath.mk (destination ++ ".part"))

private def checkGood8 (reporter : Reporter) (label : String)
    (outcome : Except DownloadFailure DownloadResult)
    (destination : String) : IO Unit := do
  match outcome with
  | .ok result => do
      reporter.checkEq (label ++ " result.bytesWritten") 8 result.bytesWritten
      reporter.checkEq (label ++ " result.rangeCount") 1 result.rangeCount
      reporter.checkEq (label ++ " result.etag") none result.etag
  | .error failure =>
      reporter.fail (label ++ " result is ok") (reprStr failure)
  let dest := System.FilePath.mk destination
  let present ← System.FilePath.pathExists dest
  reporter.check (label ++ " destination exists") present
  if present then do
    let bytes ← IO.FS.readBinFile dest
    if bytes == "abcdefgh".toUTF8 then
      reporter.pass (label ++ " destination bytes")
    else
      reporter.fail (label ++ " destination bytes")
        s!"expected \"abcdefgh\", got {repr (textOf bytes)}"
  checkAbsent reporter (label ++ " temporary path") (System.FilePath.mk (destination ++ ".part"))

/-- Run one download over its own fresh one-worker started-carrier pool: start the peer, create
the blocking pool and hooks, create the pool on the unpinned test thread, run the body, close the
pool while the carriers still run, then stop and join the carriers and shut down the blocking
pool and peer. A setup failure is reported as a case failure. -/
private def withScenario (reporter : Reporter) (label executable mode destination : String)
    (body : Peer → FileEnv → Pooled → IO Unit) : IO Unit := do
  let peerRef ← IO.mkRef (none : Option Peer)
  let poolRef ← IO.mkRef (none : Option LeanIn.Runtime.BlockingPool)
  try
    let peer ← startPeer executable mode
    peerRef.set (some peer)
    let blockPool ← LeanIn.Runtime.BlockingPool.new 1
    poolRef.set (some blockPool)
    let hooks ← LeanIn.Runtime.Hooks.new
    let env : FileEnv := { pool := blockPool, hooks := hooks }
    let executor ← freshExecutor 1
    let carriers ← LeanIn.Runtime.startCarriersFrom executor 0
      (LeanIn.Sched.Executor.workerCount executor)
    let outcome ←
      try
        match ← Pooled.create executor {} liveControls with
        | .error error =>
            reporter.fail (label ++ " pool create") (reprStr error)
            pure (none : Option IO.Error)
        | .ok pooled =>
            try
              body peer env pooled
              pure (none : Option IO.Error)
            catch error => pure (some error)
            finally
              match ← Pooled.close pooled with
              | none => pure ()
              | some error => reporter.fail (label ++ " pool close") (reprStr error)
      catch error => pure (some error)
    try LeanIn.Runtime.Carriers.stop carriers catch _ => pure ()
    try LeanIn.Runtime.Carriers.join carriers catch _ => pure ()
    match outcome with
    | some error => reporter.fail (label ++ " setup") (toString error)
    | none => pure ()
  catch error =>
    reporter.fail (label ++ " setup") (toString error)
  finally
    match ← poolRef.get with
    | some pool => (try LeanIn.Runtime.BlockingPool.shutdownAndWait pool catch _ => pure ())
    | none => pure ()
    match ← peerRef.get with
    | some peer => (try stopPeer peer catch _ => pure ())
    | none => pure ()

/-! ## Entry point -/

def run (args : List String) : IO UInt32 := do
  let (executable, mode, destination) ←
    match args with
    | [executable, mode, destination] => pure (executable, mode, destination)
    | _ => throw (IO.userError
      "usage: blob-transfer-leanin-download-write-count <peer-executable> <mode> <destination>")
  let reporter ← Reporter.new
  match mode with
  | "dl7-short" =>
      withScenario reporter "DL7" executable mode destination fun peer env pooled => do
        let outcome ← invokeDownload pooled env peer destination
        checkDl7Short reporter "DL7" outcome destination
  | "good8" =>
      withScenario reporter "good8" executable mode destination fun peer env pooled => do
        let outcome ← invokeDownload pooled env peer destination
        checkGood8 reporter "good8" outcome destination
  | _ =>
      reporter.fail "mode" s!"unknown mode {reprStr mode}"
  let failures ← reporter.failures.get
  let total ← reporter.total.get
  if failures == 0 then
    IO.println s!"{total} checks passed"
    pure 0
  else do
    IO.println s!"{failures} of {total} checks failed"
    pure 1

end BlobTransferLeaninWriteCount

def main (args : List String) : IO UInt32 :=
  BlobTransferLeaninWriteCount.run args
