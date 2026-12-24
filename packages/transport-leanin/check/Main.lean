/-
  Loopback conformance checks for the configured LeanIn transport.

  Every case goes through the application path: `Blob.Transport.buffered` or
  `Blob.Transport.streaming` in `Blob.Transport.Leanin.LeaninM`, run by `runLeanin` on a
  caller-owned carrier loop and executor. The existing cases use the shared `tests/peer/peer.c`; the bounded
  buffered-body case uses the package-local `check/bounded-peer.c`, and the early-response upload
  case uses `check/early-response-peer.c`, which takes its commands on standard input. Each peer
  is started by path, binds only 127.0.0.1, and serves one connection.
-/
import Blob.S3
import BlobTransportLeanin
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Clock
import LeanIn.Runtime.Io
import LeanIn.Sched.Executor
import LeanIn.Task.Error

open Blob

namespace BlobTransportLeaninCheck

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

/-! ## The shared loopback peer -/

structure Peer where
  port : Nat
  child : IO.Process.Child { stdin := .piped, stdout := .piped, stderr := .inherit }
  stopped : IO.Ref Bool

/-- Read one newline-terminated line from `handle`, capped at `limit` octets. -/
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

/-- Read one line, giving up after `timeoutMs`. A peer that prints nothing yields `none` instead
of a read that never returns. -/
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

/-- Wait up to `timeoutMs` for the peer process to exit, reaping it when it has exited. -/
private def awaitPeerExit (peer : Peer) (timeoutMs : Nat) : IO (Option UInt32) := do
  let mut status ← (try peer.child.tryWait catch _ => pure none)
  let mut waited : Nat := 0
  while status.isNone && waited < timeoutMs do
    IO.sleep 10
    waited := waited + 10
    status ← (try peer.child.tryWait catch _ => pure none)
  pure status

/-- Terminate and reap the peer within `timeoutMs`, returning whether it exited. Once the child
has been reaped a later call is a no-op, so a stopped peer is never signalled again. -/
private def stopPeer (peer : Peer) (timeoutMs : Nat := 5000) : IO Bool := do
  if ← peer.stopped.get then pure true
  else do
    let mut status ← awaitPeerExit peer 0
    if status.isNone then
      try peer.child.kill catch _ => pure ()
      status ← awaitPeerExit peer timeoutMs
    if status.isSome then peer.stopped.set true
    pure status.isSome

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
  | some port => do
      let stopped ← IO.mkRef false
      pure { port, child, stopped }
  | none => do
      try child.kill catch _ => pure ()
      throw (IO.userError
        s!"the peer printed {reprStr text} instead of a port line within 5000 ms")

private def withPeer (reporter : Reporter) (executable mode : String)
    (body : Peer → IO Unit) : IO Unit := do
  try
    let peer ← startPeer executable mode
    let outcome ←
      try
        body peer
        pure none
      catch error => pure (some error)
    let stopped ← stopPeer peer
    if !stopped then
      reporter.fail s!"peer {mode} stops" "the peer did not exit within 5000 ms of shutdown"
    match outcome with
    | none => pure ()
    | some error => reporter.fail s!"peer {mode}" (toString error)
  catch error => reporter.fail s!"peer {mode} starts" (toString error)

/-- Compile this package's `check/bounded-peer.c` into the artifact directory the runner derives
from the shared peer path it passes, so the source tree stays untouched. -/
private def compileBoundedPeer (sharedPeer : String) : IO String := do
  let artifacts :=
    match (System.FilePath.mk sharedPeer).parent with
    | some directory => directory.toString
    | none => "."
  let output := s!"{artifacts}/blob-transport-leanin-bounded-peer"
  let build ← IO.Process.output {
    cmd := "cc"
    args := #["-O2", "-std=c11", "-Wall", "-Wextra", "-o", output, "check/bounded-peer.c"] }
  if build.exitCode != 0 then
    throw (IO.userError s!"the bounded peer did not compile: {build.stderr}")
  pure output

/-- Compile this package's `check/early-response-peer.c` into the artifact directory the runner
derives from the shared peer path it passes, so the source tree stays untouched. -/
private def compileEarlyResponsePeer (sharedPeer : String) : IO String := do
  let artifacts :=
    match (System.FilePath.mk sharedPeer).parent with
    | some directory => directory.toString
    | none => "."
  let output := s!"{artifacts}/blob-transport-leanin-early-response-peer"
  let build ← IO.Process.output {
    cmd := "cc"
    args := #["-O2", "-std=c11", "-Wall", "-Wextra", "-o", output,
      "check/early-response-peer.c"] }
  if build.exitCode != 0 then
    throw (IO.userError s!"the early-response peer did not compile: {build.stderr}")
  pure output

/-! ## Requests and values -/

private def endpoint (port : Nat) : S3.Endpoint :=
  { scheme := "http", host := "127.0.0.1", port := some port, region := "test" }

private def objectRef : S3.ObjectRef := { bucket := "bucket", key := "key" }

private def expectRequest (request : Except String Http.Request) : IO Http.Request :=
  match request with
  | .ok value => pure value
  | .error detail => throw (IO.userError detail)

private def getRequest (port : Nat) : IO Http.Request :=
  expectRequest (S3.getObject (endpoint port) objectRef)

private def bytesSource (pieces : Array ByteArray) : Http.BodySource :=
  { length := some (pieces.foldl (fun total piece => total + piece.size) 0)
    openReader := do
      let index ← IO.mkRef 0
      pure { next := do
        let i ← index.get
        if h : i < pieces.size then
          index.set (i + 1)
          pure (.piece pieces[i])
        else
          pure .end } }

private def putSourceRequest (port : Nat) : Http.Request :=
  { method := .put
    url := S3.objectUrl (endpoint port) objectRef
    bodySource := some (bytesSource #[ "hello".toUTF8 ]) }

/-- Three four-octet-thousand pieces: the first is written before the peer answers, the second
announces itself and then waits for `release`, and the third follows it. The declared length is
the exact sum of the pieces, as a known-length upload requires. -/
private def earlyResponsePieces : Array ByteArray :=
  #[ ByteArray.mk (Array.replicate 4096 (97 : UInt8)),
     ByteArray.mk (Array.replicate 4096 (98 : UInt8)),
     ByteArray.mk (Array.replicate 4096 (99 : UInt8)) ]

/-- The upload's body source together with the observations the case needs. Its second `next`
resolves `secondEntered` and blocks on `release`; `secondFinished` resolves once that pull has
returned its piece. `pulls` counts every `next` invocation and `supplied` counts the pieces handed
back, so a route that reads the source to its end is distinguishable from one that abandons it at
the second pull. -/
private structure GatedSource where
  source : Http.BodySource
  pulls : IO.Ref Nat
  supplied : IO.Ref Nat
  secondEntered : IO.Promise Unit
  secondFinished : IO.Promise Unit
  release : IO.Promise Unit

private def gatedSource (pieces : Array ByteArray) : IO GatedSource := do
  let pulls ← IO.mkRef (0 : Nat)
  let supplied ← IO.mkRef (0 : Nat)
  let secondEntered ← (IO.Promise.new : IO (IO.Promise Unit))
  let secondFinished ← (IO.Promise.new : IO (IO.Promise Unit))
  let release ← (IO.Promise.new : IO (IO.Promise Unit))
  let source : Http.BodySource :=
    { length := some (pieces.foldl (fun total piece => total + piece.size) 0)
      openReader := do
        let cursor ← IO.mkRef (0 : Nat)
        pure { next := do
          let index ← cursor.get
          cursor.set (index + 1)
          pulls.modify (· + 1)
          if index == 1 then
            secondEntered.resolve ()
            let _ ← IO.wait release.result?
          let read : Http.BodyRead ←
            match pieces[index]? with
            | some piece => do
                supplied.modify (· + 1)
                pure (.piece piece)
            | none => pure .end
          if index == 1 then
            secondFinished.resolve ()
          pure read } }
  pure { source, pulls, supplied, secondEntered, secondFinished, release }

/-- Write one control command to the peer's standard input and flush it. -/
private def writeControlLine (peer : Peer) (line : String) : IO Unit := do
  peer.child.stdin.putStr (line ++ "\n")
  peer.child.stdin.flush

/-- Wait up to `timeoutMs` for a promise to resolve. -/
private def awaitResolved (promise : IO.Promise Unit) (timeoutMs : Nat) : IO Bool := do
  let mut resolved := false
  let mut waited : Nat := 0
  while !resolved && waited < timeoutMs do
    resolved ← promise.isResolved
    if !resolved then
      IO.sleep 10
      waited := waited + 10
  pure resolved

/-- Wait up to `timeoutMs` for a task to finish. -/
private def awaitTask {α : Type} (task : Task α) (timeoutMs : Nat) : IO Bool := do
  let mut done := false
  let mut waited : Nat := 0
  while !done && waited < timeoutMs do
    done ← IO.hasFinished task
    if !done then
      IO.sleep 10
      waited := waited + 10
  pure done

/-- Join a buffered call task, recording a task-level failure as one of the case's failures. -/
private def joinBuffered (reporter : Reporter) (label : String)
    (task : Task (Except IO.Error (Except TransportError Http.Response))) :
    IO (Option (Except TransportError Http.Response)) := do
  match ← IO.wait task with
  | .error ioError => do
      reporter.fail label (toString ioError)
      pure none
  | .ok outcome => pure (some outcome)

private def textOf (bytes : ByteArray) : String :=
  String.fromUTF8? bytes |>.getD s!"<{bytes.size} octets>"

private def header? (headers : Array Http.Header) (name : String) : Option String :=
  headers.findSome? fun header =>
    if header.nameEq name then some header.value else none

private def pieceTag : Http.StreamPiece → String
  | .data bytes => "data:" ++ textOf bytes
  | .trailers fields =>
      "trailers:" ++ String.intercalate ","
        (fields.toList.map fun field => field.name ++ "=" ++ field.value)

private def pieceResultText :
    Except TransportError (Option Http.StreamPiece) → String
  | .error error => reprStr error
  | .ok none => "none"
  | .ok (some piece) => reprStr (pieceTag piece)

/-! ## Runtime -/

private abbrev CheckExecutor := LeanIn.Runtime.Executor 256

private def config (connectTimeoutMs : Nat := 5000) : TransportLeanin.Config :=
  { connectTimeout := Std.Time.Millisecond.Offset.ofNat connectTimeoutMs }

private def newStop : IO (LeanIn.Task.Task Unit) := do
  let cell ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let token ← LeanIn.Task.Cancel.new
  pure { cell, token }

/-- `Controls.readDeadline` is a relative bound on each carrier read, not an exchange-wide
budget; `some 500` therefore bounds the next read, not the whole exchange. The live clock is the
caller's, as the adapter requires. -/
private def liveControls (stop : LeanIn.Task.Task Unit)
    (readDeadline : Option Nat := none) : IO TransportLeanin.Controls := do
  let hooks ← LeanIn.Runtime.Hooks.new
  pure { hooks := hooks
         clock := LeanIn.Runtime.Clock.live hooks
         stop := stop
         readDeadline := readDeadline.map Std.Time.Millisecond.Offset.ofNat }

/-- The readiness barrier for one carrier read's relative bound: `0` waiting, `1` the bound is
armed, `2` the read ended before a bound was armed. A mutex and a condition variable let the
orchestrating thread block on it without polling or sleeping. -/
private structure ReadArmed where
  state : Std.Mutex Nat
  cv : Std.Condvar

private def ReadArmed.new : IO ReadArmed := do
  let state ← Std.Mutex.new 0
  let cv ← Std.Condvar.new
  pure { state := state, cv := cv }

/-- Listen for the next read's bound, discarding an arm recorded by an earlier read of the same
exchange. -/
private def ReadArmed.start (armed : ReadArmed) : IO Unit :=
  armed.state.atomically do set 0

/-- Announce that a read's relative bound is armed, after the underlying arm is registered. -/
private def ReadArmed.signal (armed : ReadArmed) : IO Unit :=
  armed.state.atomically do
    if (← get) = 0 then do
      set 1
      armed.cv.notifyAll

/-- Announce that the read ended before arming a bound, so a waiting orchestrator returns instead
of outliving the exchange. -/
private def ReadArmed.finish (armed : ReadArmed) : IO Unit :=
  armed.state.atomically do
    if (← get) = 0 then do
      set 2
      armed.cv.notifyAll

/-- Block until the bound is armed (`true`) or the read ended first (`false`). -/
private def ReadArmed.wait (armed : ReadArmed) : IO Bool :=
  armed.state.atomicallyOnce armed.cv
    (pred := do return (← get) != 0)
    (k := do return (← get) == 1)

/-- A clock whose bound-arming step signals `armed`: a `sleep` bound (the carrier's read-deadline
path) and a scheduled or cancelled fire announce themselves after the underlying arm is
registered. -/
private def readArmedClock (base : LeanIn.Runtime.Clock) (armed : ReadArmed) :
    LeanIn.Runtime.Clock :=
  { base with
    sleep := fun d => ⟨fun k ctx => do
      (base.sleep d).step k ctx
      armed.signal⟩
    schedule := fun d cancel fire => do
      base.schedule d cancel fire
      armed.signal
    scheduleCancel := fun d cancel fire onCancel => do
      let retire ← base.scheduleCancel d cancel fire onCancel
      armed.signal
      pure retire }

/-- Controls over a harness clock whose bound-arming step signals `armed`, with the caller's stop
token and a 5 s relative bound on every carrier read. Nothing advances this clock, so the bound
cannot expire on its own: only the stop token can end a parked read, and the bound is withdrawn
when it does. -/
private def readArmedControls (executor : CheckExecutor) (stop : LeanIn.Task.Task Unit)
    (armed : ReadArmed) : IO TransportLeanin.Controls := do
  let hooks ← LeanIn.Runtime.Hooks.new
  let harness ← LeanIn.Runtime.HarnessClock.new
  let base := LeanIn.Runtime.HarnessClock.clockWithWake harness
    (LeanIn.Runtime.sharedPush executor)
  pure { hooks := hooks
         clock := readArmedClock base armed
         stop := stop
         readDeadline := some (Std.Time.Millisecond.Offset.ofNat 5000) }

/-- Run one configured class action on the caller's carrier loop and bring an effect-level
adapter failure back into the value at this boundary. With the default pinned TCP client the
carrier is owner-affine, so every operation runs on the loop that opened it. -/
private def runConfigured (lp : LeanIn.Runtime.Io.CarrierLoop) (executor : CheckExecutor)
    (controls : TransportLeanin.Controls) (action : Blob.Transport.Leanin.LeaninM α) :
    IO (Except TransportError α) := do
  match ← LeanIn.Runtime.runOn lp executor
      (Blob.Transport.Leanin.runLeanin (config) controls action) with
  | .ok value => pure (.ok value)
  | .error error => pure (.error (Blob.Transport.Leanin.errorOf error))

/-- Run a class method on the caller's carrier loop; the value is itself `Except TransportError`,
and only the effect-level failure is flattened at the boundary. -/
private def runValue (lp : LeanIn.Runtime.Io.CarrierLoop) (executor : CheckExecutor)
    (controls : TransportLeanin.Controls)
    (action : Blob.Transport.Leanin.LeaninM (Except TransportError α)) :
    IO (Except TransportError α) := do
  match ← runConfigured lp executor controls action with
  | .error error => pure (.error error)
  | .ok value => pure value

/-! ## Cases -/

private def checkBuffered (reporter : Reporter) (lp : LeanIn.Runtime.Io.CarrierLoop)
    (executor : CheckExecutor) (executable : String) : IO Unit :=
  withPeer reporter executable "normal" fun peer => do
    let request ← getRequest peer.port
    let controls ← liveControls (← newStop)
    match ← runValue lp executor controls (Blob.Transport.buffered request) with
    | .error error => reporter.fail "leanin buffered normal" (reprStr error)
    | .ok response => do
        reporter.checkEq "leanin buffered normal: status" 200 response.status.code
        reporter.checkEq "leanin buffered normal: content-type" (some "text/plain")
          (header? response.headers "content-type")
        reporter.checkEq "leanin buffered normal: body" "hello" (textOf response.body)

/-- An application caller of `Blob.Transport.buffered` in `Blob.Transport.Leanin.LeaninM`: under
a four-octet body bound, a peer that announces and delivers five octets must be refused with the
typed bound and never assembled into a response. -/
private def checkBounded (reporter : Reporter) (lp : LeanIn.Runtime.Io.CarrierLoop)
    (executor : CheckExecutor) (executable : String) : IO Unit :=
  withPeer reporter executable "bounded" fun peer => do
    let request ← getRequest peer.port
    let controls ← liveControls (← newStop)
    let bounded : TransportLeanin.Config := { limits := { maxBodyBytes := 4 } }
    let action : Blob.Transport.Leanin.LeaninM (Except TransportError Http.Response) :=
      Blob.Transport.buffered request
    match ← LeanIn.Runtime.runOn lp executor
        (Blob.Transport.Leanin.runLeanin bounded controls action) with
    | .error error =>
        reporter.fail "leanin buffered bound: over-limit body is refused"
          s!"expected .bodyTooLarge 4, got effect failure {reprStr (Blob.Transport.Leanin.errorOf error)}"
    | .ok (.ok _) =>
        reporter.fail "leanin buffered bound: over-limit body is refused"
          "the buffered route returned a response for a 5-octet body under a 4-octet bound"
    | .ok (.error (.protocol (.wire (.bodyTooLarge limit)))) =>
        reporter.checkEq "leanin buffered bound: over-limit body is refused" 4 limit
    | .ok (.error (.protocol (.wire other))) =>
        reporter.fail "leanin buffered bound: over-limit body is refused"
          s!"expected .bodyTooLarge 4, got wire {reprStr other}"
    | .ok (.error error) =>
        reporter.fail "leanin buffered bound: over-limit body is refused"
          s!"expected .bodyTooLarge 4, got {reprStr error}"

/-- An application caller of `Blob.Transport.buffered` in `Blob.Transport.Leanin.LeaninM`: under
a four-octet body bound, a peer announces six octets, delivers the first five `hello`, and holds
the connection open. The call must return the typed over-limit refusal and nothing else, and the
peer must observe the caller releasing the carrier before the sixth completion octet arrived: an
effect failure, a response, any other failure, and a close the peer forced by sending the
completion octet all fail the case. -/
private def checkEarlyRelease (reporter : Reporter) (lp : LeanIn.Runtime.Io.CarrierLoop)
    (executor : CheckExecutor) (executable : String) : IO Unit :=
  withPeer reporter executable "early-release" fun peer => do
    let request ← getRequest peer.port
    let controls ← liveControls (← newStop)
    let bounded : TransportLeanin.Config := { limits := { maxBodyBytes := 4 } }
    let action : Blob.Transport.Leanin.LeaninM (Except TransportError Http.Response) :=
      Blob.Transport.buffered request
    let outcome ← LeanIn.Runtime.runOn lp executor
      (Blob.Transport.Leanin.runLeanin bounded controls action)
    match outcome with
    | .ok (.error (.protocol (.wire (.bodyTooLarge 4)))) =>
        reporter.pass "leanin buffered early release: exact typed outcome"
    | .error error =>
        reporter.fail "leanin buffered early release: exact typed outcome"
          s!"expected .ok (.error (.protocol (.wire (.bodyTooLarge 4)))), got effect failure {reprStr (Blob.Transport.Leanin.errorOf error)}"
    | .ok (.ok response) =>
        reporter.fail "leanin buffered early release: exact typed outcome"
          s!"expected .ok (.error (.protocol (.wire (.bodyTooLarge 4)))), got a response with status {response.status.code}"
    | .ok (.error (.protocol (.wire other))) =>
        reporter.fail "leanin buffered early release: exact typed outcome"
          s!"expected .bodyTooLarge 4, got wire {reprStr other}"
    | .ok (.error error) =>
        reporter.fail "leanin buffered early release: exact typed outcome"
          s!"expected .bodyTooLarge 4, got {reprStr error}"
    let observation ← readLineFrom peer.child.stdout 128
    let report := (observation.getD "").trimAscii.toString
    let expected := "closed-before-completion=true"
    if report == expected then
      reporter.pass "leanin buffered early release: peer observes close before completion"
    else
      reporter.fail "leanin buffered early release: peer observes close before completion"
        s!"expected {expected}, got {report}"

/-- The controls factory the pooled carrier calls once per exchange. -/
private def pooledControls : IO TransportLeanin.Controls := do
  liveControls (← newStop)

/-- Build a pooled transport over `executor` with its default configuration, reporting a create
failure as a case failure instead of skipping the case. -/
private def createPooled (reporter : Reporter) (label : String)
    (executor : CheckExecutor) : IO (Option Blob.Transport.Leanin.Pooled) := do
  match ← Blob.Transport.Leanin.Pooled.create executor {} pooledControls with
  | .error error => do
      reporter.fail (label ++ " pool create") (reprStr error)
      pure none
  | .ok pooled => pure (some pooled)

/-- Close a pooled transport while its executor's carriers still run, reporting any close
failure as a case failure. -/
private def closePooled (reporter : Reporter) (label : String)
    (pooled : Blob.Transport.Leanin.Pooled) : IO Unit := do
  match ← Blob.Transport.Leanin.Pooled.close pooled with
  | none => pure ()
  | some error => reporter.fail (label ++ " pool close") (reprStr error)

/-- Run one pooled smoke case over a fresh executor whose carriers are started for every worker,
with the pool closed before the carriers are stopped and joined. -/
private def withPooledCase (reporter : Reporter) (label mode executable : String)
    (body : Peer → Blob.Transport.Leanin.Pooled → IO Unit) : IO Unit :=
  withPeer reporter executable mode fun peer => do
    let executor ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
    let carriers ← LeanIn.Runtime.startCarriersFrom executor 0
      (LeanIn.Sched.Executor.workerCount executor)
    try
      match ← createPooled reporter label executor with
      | none => pure ()
      | some pooled => do
          try
            body peer pooled
          finally
            closePooled reporter label pooled
    finally
      try LeanIn.Runtime.Carriers.stop carriers catch _ => pure ()
      try LeanIn.Runtime.Carriers.join carriers catch _ => pure ()

private def checkPooledBuffered (reporter : Reporter) (executable : String) : IO Unit :=
  withPooledCase reporter "leanin pooled buffered normal" "normal" executable fun peer pooled => do
    let request ← getRequest peer.port
    match ← Blob.Transport.Leanin.runPooled pooled (Blob.Transport.buffered request) with
    | .error error => reporter.fail "leanin pooled buffered normal" (reprStr error)
    | .ok response => do
        reporter.checkEq "leanin pooled buffered normal: status" 200 response.status.code
        reporter.checkEq "leanin pooled buffered normal: content-type" (some "text/plain")
          (header? response.headers "content-type")
        reporter.checkEq "leanin pooled buffered normal: body" "hello" (textOf response.body)

private partial def drainPooled (pooled : Blob.Transport.Leanin.Pooled)
    (stream : Blob.Stream Blob.Transport.Leanin.PooledM) (pieces : Array String) :
    IO (Except TransportError (Array String)) := do
  match ← Blob.Transport.Leanin.runPooled pooled stream.next with
  | .error error => pure (.error error)
  | .ok none => pure (.ok pieces)
  | .ok (some piece) => drainPooled pooled stream (pieces.push (pieceTag piece))

private def checkPooledChunked (reporter : Reporter) (executable : String) : IO Unit :=
  withPooledCase reporter "leanin pooled streamed chunked" "chunked" executable fun peer pooled => do
    let request ← getRequest peer.port
    match ← Blob.Transport.Leanin.runPooled pooled (Blob.Transport.streaming request) with
    | .error error => reporter.fail "leanin pooled streamed chunked" (reprStr error)
    | .ok stream => do
        reporter.checkEq "leanin pooled streamed chunked: status" 200 stream.response.status.code
        match ← drainPooled pooled stream #[] with
        | .error error => reporter.fail "leanin pooled streamed chunked: drain" (reprStr error)
        | .ok pieces =>
            reporter.checkEq "leanin pooled streamed chunked: piece order"
              #["data:hello", "trailers:X-Trailer=yes"] pieces
        try
          Blob.Transport.Leanin.runPooled pooled stream.close
          Blob.Transport.Leanin.runPooled pooled stream.close
          reporter.pass "leanin pooled stream close: idempotent"
        catch error =>
          reporter.fail "leanin pooled stream close" (toString error)

private partial def drain (lp : LeanIn.Runtime.Io.CarrierLoop) (executor : CheckExecutor)
    (controls : TransportLeanin.Controls)
    (stream : Blob.Stream Blob.Transport.Leanin.LeaninM) (pieces : Array String) :
    IO (Except TransportError (Array String)) := do
  match ← runValue lp executor controls stream.next with
  | .error error => pure (.error error)
  | .ok none => pure (.ok pieces)
  | .ok (some piece) => drain lp executor controls stream (pieces.push (pieceTag piece))

private def checkChunked (reporter : Reporter) (lp : LeanIn.Runtime.Io.CarrierLoop)
    (executor : CheckExecutor) (executable : String) : IO Unit :=
  withPeer reporter executable "chunked" fun peer => do
    let request ← getRequest peer.port
    let controls ← liveControls (← newStop)
    match ← runValue lp executor controls (Blob.Transport.streaming request) with
    | .error error => reporter.fail "leanin streamed chunked" (reprStr error)
    | .ok stream => do
        reporter.checkEq "leanin streamed chunked: status" 200 stream.response.status.code
        match ← drain lp executor controls stream #[] with
        | .error error => reporter.fail "leanin streamed chunked: drain" (reprStr error)
        | .ok pieces =>
            reporter.checkEq "leanin streamed chunked: piece order"
              #["data:hello", "trailers:X-Trailer=yes"] pieces
        match ← runConfigured lp executor controls stream.close with
        | .error error => reporter.fail "leanin stream close: first" (reprStr error)
        | .ok () =>
            match ← runConfigured lp executor controls stream.close with
            | .error error => reporter.fail "leanin stream close: second" (reprStr error)
            | .ok () => reporter.pass "leanin stream close: idempotent"

private def checkPut (reporter : Reporter) (lp : LeanIn.Runtime.Io.CarrierLoop)
    (executor : CheckExecutor) (executable : String) : IO Unit :=
  withPeer reporter executable "put" fun peer => do
    let request := putSourceRequest peer.port
    let controls ← liveControls (← newStop)
    match ← runValue lp executor controls (Blob.Transport.buffered request) with
    | .error error => reporter.fail "leanin source PUT" (reprStr error)
    | .ok response =>
        reporter.checkEq "leanin source PUT: peer-observed declared length and body"
          "CL=5 BODY=68656c6c6f" (textOf response.body)

/-- An application caller of `Blob.Transport.buffered` in `Blob.Transport.Leanin.LeaninM`: a
source-backed upload whose peer consumes the first piece. The source's second pull is admitted
and entered, so the deferred source callback is in flight, and the peer answers only while that
callback is active and before it returns or the source is exhausted. That is the active v0.6.0
source-pump phase; it is not a claim that a native socket write is blocked. The buffered call must
return the peer's final `403` before that callback returns, while its gate is still held. An
admitted callback may finish with its result discarded, so once the pull is released the call must
complete without a third pull or a later request write, and after the final response is observed
there must be no later source pull or write. The peer must have no unread request bytes. -/
private def checkEarlyResponse (reporter : Reporter) (executor : CheckExecutor)
    (executable : String) : IO Unit :=
  withPeer reporter executable
      s!"early-response:{earlyResponsePieces[0]!.size}" fun peer => do
    let source ← gatedSource earlyResponsePieces
    let request : Http.Request :=
      { method := .put
        url := S3.objectUrl (endpoint peer.port) objectRef
        bodySource := some source.source }
    let controls ← liveControls (← newStop)
    -- The call owns its carrier loop for its one buffered action: the default pinned client is
    -- owner-affine, so the loop must live on the thread that drives the action; the task has no
    -- loop registered of its own and creates this call's.
    let callTask ← IO.asTask
      (LeanIn.Runtime.withCarrierLoop fun callLoop =>
        runValue callLoop executor controls (Blob.Transport.buffered request))
      _root_.Task.Priority.dedicated
    let settled ← IO.mkRef
      (none : Option (Option (Except TransportError Http.Response)))
    try
      if !(← awaitResolved source.secondEntered 5000) then
        reporter.fail "leanin buffered early response: the second source pull is in flight"
          "the transport did not request the source's second piece within 5000 ms"
        let _ ← stopPeer peer
      else do
        -- The peer answers only now: the deferred source callback is admitted and entered (the
        -- active v0.6.0 source-pump phase) but has not returned and the source is not exhausted.
        -- This is not a claim that a native socket write is blocked.
        writeControlLine peer "RESPOND"
        let returned ← awaitTask callTask 5000
        reporter.check "leanin buffered early response: response returned before source release"
          returned
        -- Read the outcome before releasing the pull when the call has already returned.
        let earlyOutcome ←
          if returned then
            let outcome ← joinBuffered reporter
              "leanin buffered early response: response returned" callTask
            settled.set (some outcome)
            pure outcome
          else pure none
        source.release.resolve ()
        reporter.check "leanin buffered early response: the released second pull completes"
          (← awaitResolved source.secondFinished 5000)
        let outcome ←
          match earlyOutcome with
          | some result => pure (some result)
          | none => do
              if ← awaitTask callTask 5000 then
                let outcome ← joinBuffered reporter
                  "leanin buffered early response: response returned after source release" callTask
                settled.set (some outcome)
                pure outcome
              else do
                reporter.fail
                  "leanin buffered early response: response returned after source release"
                  "the call was still running 5000 ms after the second pull was released"
                pure none
        match outcome with
        | none => pure ()
        | some (.error error) =>
            reporter.fail "leanin buffered early response: status" (reprStr error)
        | some (.ok response) => do
            reporter.checkEq "leanin buffered early response: status" 403 response.status.code
            reporter.checkEq "leanin buffered early response: body" "denied" (textOf response.body)
        let pulls ← source.pulls.get
        reporter.checkEq "leanin buffered early response: exactly two source pulls" 2 pulls
        let supplied ← source.supplied.get
        reporter.checkEq "leanin buffered early response: no source end is adopted" 2 supplied
        writeControlLine peer "SNAPSHOT"
        match ← readLineFrom peer.child.stdout 128 5000 with
        | none =>
            reporter.fail "leanin buffered early response: the peer received exactly the first piece"
              "the peer reported no consumed prefix within 5000 ms"
        | some prefixLine => do
            reporter.checkEq
              "leanin buffered early response: the peer received exactly the first piece"
              s!"early-response prefix={earlyResponsePieces[0]!.size}"
              (prefixLine.trimAscii.toString)
            match ← readLineFrom peer.child.stdout 128 5000 with
            | none =>
                reporter.fail "leanin buffered early response: zero unread request bytes"
                  "the peer reported no queued snapshot within 5000 ms"
            | some queuedLine => do
                let queuedText := queuedLine.trimAscii.toString
                let queuedLabel := "early-response queued="
                let queued : Option Nat :=
                  if queuedText.startsWith queuedLabel then
                    (queuedText.drop queuedLabel.length).toString.toNat?
                  else none
                reporter.checkEq "leanin buffered early response: zero unread request bytes"
                  (some 0) queued
    finally
      -- The gate is released and the peer stopped under a bound on every path; the call's
      -- completion is then checked only under a bound, so a call that outlives the cleanup is
      -- reported instead of awaited forever.
      source.release.resolve ()
      let stopped ← stopPeer peer 5000
      if !stopped then
        reporter.fail "leanin buffered early response: the peer shuts down"
          "the peer did not exit within 5000 ms of the cleanup"
      match ← settled.get with
      | some _ => pure ()
      | none => do
          if ← awaitTask callTask 5000 then
            let _ ← joinBuffered reporter
              "leanin buffered early response: the call terminates during cleanup" callTask
            pure ()
          else
            reporter.fail
              "leanin buffered early response: the call terminates during cleanup"
              "the call was still running 5000 ms after the source gate was released and the peer was stopped"

private def checkDeadline (reporter : Reporter) (lp : LeanIn.Runtime.Io.CarrierLoop)
    (executor : CheckExecutor) (executable : String) : IO Unit :=
  withPeer reporter executable "hold" fun peer => do
    let request ← getRequest peer.port
    let controls ← liveControls (← newStop) (readDeadline := some 500)
    match ← runValue lp executor controls (Blob.Transport.streaming request) with
    | .error error => reporter.fail "leanin read deadline: opens" (reprStr error)
    | .ok stream => do
        match ← runValue lp executor controls stream.next with
        | .ok (some (.data _)) =>
            match ← runValue lp executor controls stream.next with
            | .error (.protocol .deadlineExpired) =>
                reporter.pass "leanin read deadline: per-read bound is deadlineExpired"
            | .error error =>
                reporter.fail "leanin read deadline" s!"expected deadlineExpired, got {reprStr error}"
            | .ok _ =>
                reporter.fail "leanin read deadline" "the bounded read returned a piece"
        | other =>
            reporter.fail "leanin read deadline: first piece" (pieceResultText other)

private def checkCancellation (reporter : Reporter) (lp : LeanIn.Runtime.Io.CarrierLoop)
    (executor : CheckExecutor) (executable : String) : IO Unit :=
  withPeer reporter executable "hold" fun peer => do
    let request ← getRequest peer.port
    let stop ← newStop
    let armed ← ReadArmed.new
    let controls ← readArmedControls executor stop armed
    match ← runValue lp executor controls (Blob.Transport.streaming request) with
    | .error error => reporter.fail "leanin cancellation: opens" (reprStr error)
    | .ok stream => do
        match ← runValue lp executor controls stream.next with
        | .ok (some (.data _)) => do
            -- The reads that opened the stream and delivered the first piece armed bounds of
            -- their own; only the next read's bound is the one the stop must find parked. The
            -- read runs on the loop that opened the stream, on the owner thread; a second OS
            -- thread only waits for the arm and signals the caller's stop token.
            armed.start
            let wasArmed ← IO.mkRef false
            let signalTask ← IO.asTask (do
              let armedNow ← armed.wait
              wasArmed.set armedNow
              if armedNow then do
                stop.token.set
                LeanIn.Task.Join.resolveFirst stop.cell
                  (LeanIn.Runtime.sharedPush executor) ()) _root_.Task.Priority.dedicated
            let readOutcome ←
              try
                runValue lp executor controls stream.next
              finally
                armed.finish
            let _ ← IO.wait signalTask
            if ← wasArmed.get then
              match readOutcome with
              | .error (.protocol .cancelled) =>
                  reporter.pass "leanin cancellation: parked read is cancelled"
              | .error error =>
                  reporter.fail "leanin cancellation" s!"expected cancelled, got {reprStr error}"
              | .ok _ =>
                  reporter.fail "leanin cancellation" "the parked read returned a piece"
            else
              reporter.fail "leanin cancellation"
                s!"the read ended before its bound was armed: {pieceResultText readOutcome}"
        | other =>
            reporter.fail "leanin cancellation: first piece" (pieceResultText other)

private def checkCloseLive (reporter : Reporter) (lp : LeanIn.Runtime.Io.CarrierLoop)
    (executor : CheckExecutor) (executable : String) : IO Unit :=
  withPeer reporter executable "hold" fun peer => do
    let request ← getRequest peer.port
    let controls ← liveControls (← newStop)
    match ← runValue lp executor controls (Blob.Transport.streaming request) with
    | .error error => reporter.fail "leanin live close: opens" (reprStr error)
    | .ok stream => do
        match ← runValue lp executor controls stream.next with
        | .ok (some (.data _)) => do
            match ← runConfigured lp executor controls stream.close with
            | .error error => reporter.fail "leanin live close: first" (reprStr error)
            | .ok () =>
                match ← runConfigured lp executor controls stream.close with
                | .error error => reporter.fail "leanin live close: second" (reprStr error)
                | .ok () => reporter.pass "leanin live close: releases carrier and is idempotent"
        | other => reporter.fail "leanin live close: first piece" (pieceResultText other)

private def sentinelRequest : IO Http.Request := do
  let header ←
    match Http.Header.of? "Authorization" "AWS4-HMAC-SHA256 Credential=SENTINEL-ACCESS-KEY" with
    | .ok header => pure header
    | .error _ => throw (IO.userError "the sentinel header is invalid")
  pure { method := .get
         url := { scheme := "ftp", host := "127.0.0.1", path := "/" }
         headers := #[header] }

private def checkDetail (reporter : Reporter) (lp : LeanIn.Runtime.Io.CarrierLoop)
    (executor : CheckExecutor) : IO Unit := do
  let request ← sentinelRequest
  let controls ← liveControls (← newStop)
  match ← runValue lp executor controls (Blob.Transport.buffered request) with
  | .ok _ => reporter.fail "leanin failure detail" "the unsupported scheme carried an exchange"
  | .error error =>
      reporter.check "leanin failure detail: no bearer material"
        (!(reprStr error).contains "SENTINEL-ACCESS-KEY")

def run (args : List String) : IO UInt32 := do
  let executable ←
    match args.head? with
    | some path => pure path
    | none => throw (IO.userError "usage: blob-transport-leanin-check <path to tests/peer peer>")
  let reporter ← Reporter.new
  let executor ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let boundedPeer ← compileBoundedPeer executable
  let earlyResponsePeer ← compileEarlyResponsePeer executable
  -- Each case owns its carrier loop for its stream or exchange lifecycle: the default pinned TCP
  -- client is owner-affine, and a case that installs a harness clock on its loop needs a loop of
  -- its own so a later live-clock case keeps a live wheel.
  LeanIn.Runtime.withCarrierLoop fun lp => checkBuffered reporter lp executor executable
  LeanIn.Runtime.withCarrierLoop fun lp => checkBounded reporter lp executor boundedPeer
  LeanIn.Runtime.withCarrierLoop fun lp => checkEarlyRelease reporter lp executor boundedPeer
  LeanIn.Runtime.withCarrierLoop fun lp => checkChunked reporter lp executor executable
  checkPooledBuffered reporter executable
  checkPooledChunked reporter executable
  LeanIn.Runtime.withCarrierLoop fun lp => checkPut reporter lp executor executable
  checkEarlyResponse reporter executor earlyResponsePeer
  LeanIn.Runtime.withCarrierLoop fun lp => checkDeadline reporter lp executor executable
  LeanIn.Runtime.withCarrierLoop fun lp => checkCancellation reporter lp executor executable
  LeanIn.Runtime.withCarrierLoop fun lp => checkCloseLive reporter lp executor executable
  LeanIn.Runtime.withCarrierLoop fun lp => checkDetail reporter lp executor
  let failures ← reporter.failures.get
  let total ← reporter.total.get
  if failures == 0 then
    IO.println s!"{total} checks passed"
    pure 0
  else do
    IO.println s!"{failures} of {total} checks failed"
    pure 1

end BlobTransportLeaninCheck

def main (args : List String) : IO UInt32 :=
  BlobTransportLeaninCheck.run args
