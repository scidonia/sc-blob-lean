/-
  The pooled LeanIn transport loopback contracts.

  A downstream consumer imports the published module root `BlobTransportLeanin`, builds one
  `Pooled` per scenario over its own fresh executor whose carriers are started for every worker,
  and drives `Blob.Transport.streaming` and `Blob.Transport.buffered` in
  `Blob.Transport.Leanin.PooledM` on the unpinned caller. Every scenario starts one fresh scripted
  loopback peer (`peer.c`, bound only to `127.0.0.1`) and closes its pool while the carriers still
  run, then stops and joins the carriers.

  * POOL1: a streamed `/streamed` exchange yields the 200 head before any body pull, the first
    data piece `hello` while the peer is gated on `NEXT`, the remaining data over the whole body
    `hello world`, the exact trailer field `X-Trailer: yes`, and `none`;
  * POOL2: closing a partially read `/abandon` stream makes the peer report `CLOSED` for that
    accept, and a later pooled buffered `/fixed` exchange succeeds on a distinct accept with no
    second request on the abandoned accept;
  * POOL3: a streamed `/streamed` exchange drained to `none` leaves its carrier reusable on the
    same one-worker lane, so a following buffered `/fixed` exchange through the same pool shares
    the single accept record (ordinals 1 and 2 on one accept id);
  * POOL4: two sequential buffered `/fixed` exchanges through a two-worker pool spread across
    both worker lanes, leaving exactly two accept records each carrying one request (ordinal 1);
  * POOL5: two pools sharing one caller-owned `OriginPool` reuse one connection on worker 0, so
    the peer records one accept carrying both requests (ordinals 1 and 2);
  * POOL6: streaming `/large` under a small buffered body bound delivers the whole deterministic
    65536-byte body as multiple non-empty pieces without a `.bodyTooLarge` refusal;
  * POOL7: explicit `.http2` non-retaining streaming attempts the h2c route on the HTTP/1.1-only
    peer and returns a typed `.failed` connection failure rather than the retired pre-request
    `.unsupported` refusal; the peer records the h2c preface accept (`*`) and its close before
    the `.http1` control's `/fixed` exchange on the next accept, and no accept records
    `/streamed`;
  * POOL8: `Pooled.close` is idempotent, closes the idle carrier, and refuses later operations
    with a typed failure and no new accept or request;
  * POOL9: `Pooled.close` called from one of the pool executor's own worker lanes returns typed
    busy and leaves the client open for a later buffered exchange;
  * POOL10: a buffered `/large` response over the configured `maxBodyBytes` bound is refused with
    the typed wire `bodyTooLarge` limit;
  * POOL11: `Pooled.Config.coalesceChunkSize` defaults to `none` and `Pooled.create` accepts
    `none`, `some 0`, and `some 65536` while `Pooled.close` succeeds;
  * POOL12: configured coalescing preserves non-retaining `/streamed` delivery order, bytes,
    trailers, completion, and the peer request record;
  * POOL13: configured coalescing preserves retaining `/streamed` delivery order, bytes, trailers,
    completion, and the peer request record;
  * POOL14: configured coalescing preserves close-on-abandon and a later buffered exchange on a
    distinct accept;
  * POOL15: configured coalescing with an already-signalled stop refuses a streaming open as
    `.protocol .cancelled` before any peer request, while a live control exchange succeeds;
  * POOL16: configured coalescing with explicit `.http2` preserves the HTTP/1.1-peer streaming
    `.failed` connection failure and the HTTP/1.1 control exchange on the same peer;
  * POOL17: `Pooled.Config.telemetry` and `.destinationRole` default to inert values and a
    default pool and an explicit inert-config control pool both exchange `/fixed` unchanged;
  * POOL18: a buffered pooled exchange with a recording observer and destination role observes
    one ordered client lifecycle with a stable nonzero requestId and the configured role on every
    start/hop/attempt/complete record;
  * POOL19: a streamed pooled exchange with a recording observer and destination role observes
    one ordered streaming lifecycle with the same stable token and role, byte totals equal to the
    reported payload increments, and no duplicate callbacks on later next/close calls;
  * POOL20: two pooled clients sharing one caller-owned `OriginPool` with differing observers and
    destination roles reuse one peer connection while each observer receives its own lifecycle
    with its own token and role.

  The peer's structured `ACCEPT`/`REQUEST`/`CLOSED` records are parsed and bound by accept id,
  ordinal, and path; assertions compare parsed values, not tokens in concatenated text. The
  peer's stdin `NEXT` line and `CLOSED` record are the synchronisation points; timeouts are
  watchdogs only and no assertion depends on elapsed time.
-/
import Blob.S3
import BlobTransportLeanin
import Http.Telemetry
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Clock
import LeanIn.Sched.Executor
import LeanIn.Task.Basic
import LeanIn.Task.Error
import TransportLeanin.Client

open Blob
open Blob.Transport.Leanin

namespace BlobTransportLeaninPooledCheck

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

private def stopPeer (peer : Peer) : IO Unit := do
  try peer.child.kill catch _ => pure ()
  try let _ ← peer.child.wait catch _ => pure ()

private def startPeer (executable : String) : IO Peer := do
  let child : IO.Process.Child { stdin := .piped, stdout := .piped, stderr := .inherit } ←
    IO.Process.spawn {
      cmd := executable
      args := #[]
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

private def withPeer (reporter : Reporter) (executable : String)
    (body : Peer → IO Unit) : IO Unit := do
  try
    let peer ← startPeer executable
    let outcome ←
      try
        body peer
        pure none
      catch error => pure (some error)
    stopPeer peer
    match outcome with
    | none => pure ()
    | some error => reporter.fail "pooled peer" (toString error)
  catch error => reporter.fail "pooled peer starts" (toString error)

private def writeControlLine (peer : Peer) (line : String) : IO Unit := do
  peer.child.stdin.putStr (line ++ "\n")
  peer.child.stdin.flush

/-! ## Structured peer records -/

structure PeerEvent where
  kind : String
  acceptId : Nat
  ordinal : Nat := 0
  path : String := ""

private def parseEvent (line : String) : Option PeerEvent :=
  let fields := (line.trimAscii.toString).splitOn " "
  match fields with
  | ["ACCEPT", id] =>
      match id.toNat? with
      | some acceptId => some { kind := "ACCEPT", acceptId }
      | none => none
  | ["REQUEST", id, ordinal, path] =>
      match id.toNat?, ordinal.toNat? with
      | some acceptId, some ordinal => some { kind := "REQUEST", acceptId, ordinal, path }
      | _, _ => none
  | ["CLOSED", id] =>
      match id.toNat? with
      | some acceptId => some { kind := "CLOSED", acceptId }
      | none => none
  | _ => none

private def nextEvent (reporter : Reporter) (label : String) (peer : Peer) :
    IO (Option PeerEvent) := do
  match ← readLineFrom peer.child.stdout 512 5000 with
  | none => do
      reporter.fail label "the peer emitted no event within 5000 ms"
      pure none
  | some line =>
      match parseEvent line with
      | some event => pure (some event)
      | none => do
          reporter.fail label s!"unparsed peer line {reprStr line}"
          pure none

private def expectAccept (reporter : Reporter) (label : String) (peer : Peer) :
    IO (Option Nat) := do
  match ← nextEvent reporter label peer with
  | none => pure none
  | some event =>
      if event.kind == "ACCEPT" then
        pure (some event.acceptId)
      else do
        reporter.fail label
          s!"expected ACCEPT, got {event.kind} {event.acceptId} {event.ordinal} {event.path}"
        pure none

private def expectRequest (reporter : Reporter) (label : String) (peer : Peer) :
    IO (Option PeerEvent) := do
  match ← nextEvent reporter label peer with
  | none => pure none
  | some event =>
      if event.kind == "REQUEST" then
        pure (some event)
      else do
        reporter.fail label
          s!"expected REQUEST, got {event.kind} {event.acceptId} {event.ordinal} {event.path}"
        pure none

private def expectClosed (reporter : Reporter) (label : String) (peer : Peer) :
    IO (Option Nat) := do
  match ← nextEvent reporter label peer with
  | none => pure none
  | some event =>
      if event.kind == "CLOSED" then
        pure (some event.acceptId)
      else do
        reporter.fail label
          s!"expected CLOSED, got {event.kind} {event.acceptId} {event.ordinal} {event.path}"
        pure none

private def acceptAndRequest (reporter : Reporter) (label : String) (peer : Peer) :
    IO (Option (Nat × PeerEvent)) := do
  match ← expectAccept reporter (label ++ " accept") peer with
  | none => pure none
  | some acceptId =>
      match ← expectRequest reporter (label ++ " request") peer with
      | none => pure none
      | some request => pure (some (acceptId, request))

/-- Stop the peer and drain every record it already emitted until its output ends. Used once a
scenario has finished with the peer and needs to observe that no further accept or request arose. -/
private def stopAndDrainEvents (reporter : Reporter) (label : String) (peer : Peer) :
    IO (Array PeerEvent) := do
  try peer.child.kill catch _ => pure ()
  let mut events : Array PeerEvent := #[]
  let mut done := false
  while !done do
    match ← readLineFrom peer.child.stdout 512 5000 with
    | none => do
        reporter.fail label "the peer did not reach end of output within 5000 ms"
        done := true
    | some line =>
        let text := line.trimAscii.toString
        if text.isEmpty then
          done := true
        else
          match parseEvent text with
          | some event => events := events.push event
          | none => reporter.fail label s!"unparsed peer line {reprStr text}"
  pure events

/-! ## Values and watchdogs -/

private def textOf (bytes : ByteArray) : String :=
  String.fromUTF8? bytes |>.getD s!"<{bytes.size} octets>"

private def pieceTag : Http.StreamPiece → String
  | .data bytes => "data:" ++ textOf bytes
  | .trailers fields =>
      "trailers:" ++ String.intercalate ","
        (fields.toList.map fun field => field.name ++ "=" ++ field.value)

private structure TrailerPair where
  name : String
  value : String
deriving BEq, Repr

private def requestFor (port : Nat) (path : String) : Http.Request :=
  { method := .get
    url := { scheme := "http", host := "127.0.0.1", port := some port, path } }

private abbrev CheckExecutor := LeanIn.Runtime.Executor 256

private def newStop : IO (LeanIn.Task.Task Unit) := do
  let cell ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let token ← LeanIn.Task.Cancel.new
  pure { cell, token }

private def liveControls : IO TransportLeanin.Controls := do
  let hooks ← LeanIn.Runtime.Hooks.new
  pure { hooks := hooks
         clock := LeanIn.Runtime.Clock.live hooks
         stop := ← newStop }

private def stoppedControls : IO TransportLeanin.Controls := do
  let hooks ← LeanIn.Runtime.Hooks.new
  let stop ← newStop
  LeanIn.Task.Cancel.set stop.token
  pure { hooks := hooks
         clock := LeanIn.Runtime.Clock.live hooks
         stop := stop }

private def createPool (reporter : Reporter) (label : String) (executor : CheckExecutor)
    (config : Pooled.Config) : IO (Option Pooled) := do
  match ← Pooled.create executor config liveControls with
  | .error error => do
      reporter.fail (label ++ ": pool create") (reprStr error)
      pure none
  | .ok pooled => pure (some pooled)

private def closePool (reporter : Reporter) (label : String) (pooled : Pooled) : IO Unit := do
  match ← Pooled.close pooled with
  | none => pure ()
  | some error => reporter.fail (label ++ ": pool close") (reprStr error)

/-- Build a pool over the fresh executor, run one scenario body, and close the pool while the
carriers still run. -/
private def withPool (reporter : Reporter) (label : String) (executor : CheckExecutor)
    (config : Pooled.Config) (body : Pooled → IO Unit) : IO Unit := do
  match ← createPool reporter label executor config with
  | none => pure ()
  | some pooled => do
      try
        body pooled
      finally
        closePool reporter label pooled

/-- Run one scenario over its own executor with carriers started for every worker; the carriers
are stopped and joined only after the body has closed every pool it built. -/
private def withScenario (reporter : Reporter) (executor : CheckExecutor)
    (executable : String) (body : Peer → IO Unit) : IO Unit := do
  withPeer reporter executable fun peer => do
    let carriers ← LeanIn.Runtime.startCarriersFrom executor 0
      (LeanIn.Sched.Executor.workerCount executor)
    try
      body peer
    finally
      try LeanIn.Runtime.Carriers.stop carriers catch _ => pure ()
      try LeanIn.Runtime.Carriers.join carriers catch _ => pure ()

private def freshExecutor (workers : Nat) : IO CheckExecutor :=
  LeanIn.Sched.Executor.new LeanIn.Task.Item 256 workers

private def awaitCellValue {α : Type} (reporter : Reporter) (label : String)
    (cell : LeanIn.Task.Join α) : IO (Option α) := do
  let mut value? ← LeanIn.Task.Join.value? cell
  let mut waited : Nat := 0
  while value?.isNone && waited < 5000 do
    IO.sleep 10
    waited := waited + 10
    value? ← LeanIn.Task.Join.value? cell
  match value? with
  | some value => pure (some value)
  | none => do
      reporter.fail label "the worker-lane task did not settle within 5000 ms"
      pure none

/-- The deterministic `/large` body: 65536 octets, byte `i` equal to `i mod 251`. -/
private def largeBody : ByteArray :=
  ByteArray.mk ((List.range 65536).toArray.map fun i => UInt8.ofNat (i % 251))

/-- Collected increments after the first data piece: the remaining data pieces and the trailer
sections in the order they arrived. -/
private structure Remaining where
  data : Array ByteArray := #[]
  trailers : Array (Array TrailerPair) := #[]
  tags : Array String := #[]

private partial def drainRemaining (reporter : Reporter) (label : String) (pool : Pooled)
    (stream : Blob.Stream PooledM) (acc : Remaining) : IO (Except String Remaining) := do
  match ← runPooled pool stream.next with
  | .error error => pure (.error (reprStr error))
  | .ok none => pure (.ok acc)
  | .ok (some piece) =>
      let acc :=
        match piece with
        | .data bytes =>
            { acc with data := acc.data.push bytes, tags := acc.tags.push (pieceTag piece) }
        | .trailers fields =>
            let pairs := fields.toList.map fun field =>
              { name := field.name, value := field.value }
            { acc with
                trailers := acc.trailers.push pairs.toArray
                tags := acc.tags.push (pieceTag piece) }
      drainRemaining reporter label pool stream acc

/-- Read one streamed `/streamed` exchange to completion, returning the first data piece and
the remaining increments. The peer is released with `NEXT` only after the first piece is read. -/
private def readStreamedToEnd (reporter : Reporter) (label : String) (peer : Peer)
    (pool : Pooled) : IO (Option (ByteArray × Remaining)) := do
  let request := requestFor peer.port "/streamed"
  match ← runPooled pool (Blob.Transport.streaming request) with
  | .error error => do
      reporter.fail (label ++ ": open stream") (reprStr error)
      pure none
  | .ok stream => do
      reporter.checkEq (label ++ ": head status is 200 before any body pull") 200
        stream.response.status.code
      match ← runPooled pool stream.next with
      | .error error => do
          reporter.fail (label ++ ": first next") (reprStr error)
          pure none
      | .ok none => do
          reporter.fail (label ++ ": first next") "expected data piece hello, got end"
          pure none
      | .ok (some (.trailers _)) => do
          reporter.fail (label ++ ": first next") "expected data piece hello, got trailers"
          pure none
      | .ok (some (.data bytes)) => do
          reporter.checkEq (label ++ ": first piece before NEXT is hello") "hello"
            (textOf bytes)
          writeControlLine peer "NEXT"
          match ← drainRemaining reporter label pool stream {} with
          | .error detail =>
              reporter.fail (label ++ ": drain") detail
              pure none
          | .ok remaining =>
              reporter.checkEq (label ++ ": remaining data concatenates to space-world") " world"
                (textOf (remaining.data.foldl (· ++ ·) .empty))
              pure (some (bytes, remaining))

/-- Pull every `/large` data piece until `none`; trailer sections carry no data and an error ends
the drain. -/
private partial def drainLarge (reporter : Reporter) (label : String) (pool : Pooled)
    (stream : Blob.Stream PooledM) (pieces : Array ByteArray) :
    IO (Except String (Array ByteArray)) := do
  match ← runPooled pool stream.next with
  | .error error => pure (.error (reprStr error))
  | .ok none => pure (.ok pieces)
  | .ok (some (.data bytes)) => drainLarge reporter label pool stream (pieces.push bytes)
  | .ok (some (.trailers _)) => drainLarge reporter label pool stream pieces

/-! ## POOL1 -/

private def checkPool1 (reporter : Reporter) (executable : String) : IO Unit := do
  let executor ← freshExecutor 1
  withScenario reporter executor executable fun peer => do
    withPool reporter "POOL1" executor {} fun pool => do
      match ← readStreamedToEnd reporter "POOL1" peer pool with
      | none => pure ()
      | some (first, remaining) => do
          let full := remaining.data.foldl (· ++ ·) first
          reporter.checkEq "POOL1 full body concatenation is hello-world" "hello world"
            (textOf full)
          reporter.checkEq "POOL1 exactly one trailer section" 1 remaining.trailers.size
          let trailerFields :=
            remaining.trailers.toList.flatMap (·.toList)
          reporter.checkEq "POOL1 trailer fields are exactly X-Trailer=yes"
            [({ name := "X-Trailer", value := "yes" } : TrailerPair)] trailerFields
          reporter.check
            "POOL1 trailer section arrives after the remaining data"
            (match remaining.tags.back? with
             | some tag => tag == "trailers:X-Trailer=yes"
             | none => false)
          match ← acceptAndRequest reporter "POOL1 peer" peer with
          | none => pure ()
          | some (acceptId, request) => do
              reporter.checkEq "POOL1 request accept id" acceptId request.acceptId
              reporter.checkEq "POOL1 request ordinal" 1 request.ordinal
              reporter.checkEq "POOL1 request path" "/streamed" request.path

/-! ## POOL2 -/

private def checkPool2 (reporter : Reporter) (executable : String) : IO Unit := do
  let executor ← freshExecutor 1
  withScenario reporter executor executable fun peer => do
    withPool reporter "POOL2" executor {} fun pool => do
      let abandonRequest := requestFor peer.port "/abandon"
      match ← runPooled pool (Blob.Transport.streaming abandonRequest) with
      | .error error => reporter.fail "POOL2 open abandon stream" (reprStr error)
      | .ok stream => do
          reporter.checkEq "POOL2 abandon head status is 200" 200 stream.response.status.code
          match ← runPooled pool stream.next with
          | .error error => reporter.fail "POOL2 first abandon piece" (reprStr error)
          | .ok (some (.data bytes)) => do
              reporter.checkEq "POOL2 first abandon piece is hello" "hello" (textOf bytes)
              runPooled pool stream.close
              match ← acceptAndRequest reporter "POOL2 abandoned" peer with
              | none => pure ()
              | some (abandonedId, abandonRecord) => do
                  reporter.checkEq "POOL2 abandoned request accept id" abandonedId
                    abandonRecord.acceptId
                  reporter.checkEq "POOL2 abandoned request ordinal" 1
                    abandonRecord.ordinal
                  reporter.checkEq "POOL2 abandoned request path" "/abandon"
                    abandonRecord.path
                  match ← expectClosed reporter "POOL2 peer observes close" peer with
                  | none => pure ()
                  | some closedId => do
                      reporter.checkEq "POOL2 CLOSED names the abandoned accept" abandonedId
                        closedId
                      let fixedRequest := requestFor peer.port "/fixed"
                      match ← runPooled pool (Blob.Transport.buffered fixedRequest) with
                      | .error error =>
                          reporter.fail "POOL2 later buffered exchange" (reprStr error)
                      | .ok response => do
                          reporter.checkEq "POOL2 later buffered status" 200
                            response.status.code
                          reporter.checkEq "POOL2 later buffered body" "hello"
                            (textOf response.body)
                          match ← acceptAndRequest reporter "POOL2 later" peer with
                          | none => pure ()
                          | some (secondId, laterRecord) => do
                              reporter.check
                                "POOL2 later exchange uses a distinct accept"
                                (secondId != abandonedId)
                              reporter.checkEq "POOL2 later request accept id" secondId
                                laterRecord.acceptId
                              reporter.checkEq "POOL2 later request ordinal" 1
                                laterRecord.ordinal
                              reporter.checkEq "POOL2 later request path" "/fixed"
                                laterRecord.path
                              reporter.check
                                "POOL2 no second request on the abandoned accept"
                                (laterRecord.acceptId != abandonedId &&
                                 abandonRecord.path == "/abandon")
          | .ok none =>
              reporter.fail "POOL2 first abandon piece" "the stream ended before any data"
          | .ok (some (.trailers _)) =>
              reporter.fail "POOL2 first abandon piece" "expected data, got trailers"

/-! ## POOL3 -/

private def checkPool3 (reporter : Reporter) (executable : String) : IO Unit := do
  let executor ← freshExecutor 1
  withScenario reporter executor executable fun peer => do
    withPool reporter "POOL3" executor {} fun pool => do
      match ← readStreamedToEnd reporter "POOL3" peer pool with
      | none => pure ()
      | some (first, remaining) => do
          let full := remaining.data.foldl (· ++ ·) first
          reporter.checkEq "POOL3 streamed body completed" "hello world" (textOf full)
          let fixedRequest := requestFor peer.port "/fixed"
          match ← runPooled pool (Blob.Transport.buffered fixedRequest) with
          | .error error =>
              reporter.fail "POOL3 buffered exchange through same pool" (reprStr error)
          | .ok response => do
              reporter.checkEq "POOL3 buffered status" 200 response.status.code
              reporter.checkEq "POOL3 buffered body" "hello" (textOf response.body)
              match ← expectAccept reporter "POOL3 single accept" peer with
              | none => pure ()
              | some acceptId => do
                  match ← expectRequest reporter "POOL3 streamed request" peer with
                  | none => pure ()
                  | some streamedRecord => do
                      reporter.checkEq "POOL3 streamed request accept id" acceptId
                        streamedRecord.acceptId
                      reporter.checkEq "POOL3 streamed request ordinal" 1
                        streamedRecord.ordinal
                      reporter.checkEq "POOL3 streamed request path" "/streamed"
                        streamedRecord.path
                      match ← expectRequest reporter "POOL3 buffered request" peer with
                      | none => pure ()
                      | some bufferedRecord => do
                          reporter.checkEq "POOL3 buffered request accept id" acceptId
                            bufferedRecord.acceptId
                          reporter.checkEq "POOL3 buffered request ordinal" 2
                            bufferedRecord.ordinal
                          reporter.checkEq "POOL3 buffered request path" "/fixed"
                            bufferedRecord.path

/-! ## POOL4 -/

private def checkPool4 (reporter : Reporter) (executable : String) : IO Unit := do
  let executor ← freshExecutor 2
  withScenario reporter executor executable fun peer => do
    withPool reporter "POOL4" executor {} fun pool => do
      reporter.checkEq "POOL4 workerCount is two" 2 (Pooled.workerCount pool)
      reporter.checkEq "POOL4 maxConnections is one" 1 (Pooled.maxConnections pool)
      let fixedRequest := requestFor peer.port "/fixed"
      match ← runPooled pool (Blob.Transport.buffered fixedRequest) with
      | .error error => reporter.fail "POOL4 first buffered exchange" (reprStr error)
      | .ok first => do
          reporter.checkEq "POOL4 first buffered status" 200 first.status.code
          reporter.checkEq "POOL4 first buffered body" "hello" (textOf first.body)
      match ← runPooled pool (Blob.Transport.buffered fixedRequest) with
      | .error error => reporter.fail "POOL4 second buffered exchange" (reprStr error)
      | .ok second => do
          reporter.checkEq "POOL4 second buffered status" 200 second.status.code
          reporter.checkEq "POOL4 second buffered body" "hello" (textOf second.body)
      match ← acceptAndRequest reporter "POOL4 first" peer with
      | none => pure ()
      | some (firstAccept, firstRequest) => do
          reporter.checkEq "POOL4 first request accept id" firstAccept firstRequest.acceptId
          reporter.checkEq "POOL4 first request ordinal" 1 firstRequest.ordinal
          reporter.checkEq "POOL4 first request path" "/fixed" firstRequest.path
          match ← acceptAndRequest reporter "POOL4 second" peer with
          | none => pure ()
          | some (secondAccept, secondRequest) => do
              reporter.check "POOL4 two requests use two distinct accepts"
                (secondAccept != firstAccept)
              reporter.checkEq "POOL4 second request accept id" secondAccept
                secondRequest.acceptId
              reporter.checkEq "POOL4 second request ordinal" 1 secondRequest.ordinal
              reporter.checkEq "POOL4 second request path" "/fixed" secondRequest.path

/-! ## POOL5 -/

private def checkPool5 (reporter : Reporter) (executable : String) : IO Unit := do
  let executor ← freshExecutor 2
  withScenario reporter executor executable fun peer => do
    let originPool ← TransportLeanin.Client.OriginPool.new executor liveControls
    try
      withPool reporter "POOL5 first pool" executor { pool := some originPool } fun first => do
        withPool reporter "POOL5 second pool" executor { pool := some originPool } fun second => do
          let fixedRequest := requestFor peer.port "/fixed"
          match ← runPooled first (Blob.Transport.buffered fixedRequest) with
          | .error error => reporter.fail "POOL5 first buffered exchange" (reprStr error)
          | .ok response => do
              reporter.checkEq "POOL5 first buffered status" 200 response.status.code
              reporter.checkEq "POOL5 first buffered body" "hello" (textOf response.body)
          match ← runPooled second (Blob.Transport.buffered fixedRequest) with
          | .error error => reporter.fail "POOL5 second buffered exchange" (reprStr error)
          | .ok response => do
              reporter.checkEq "POOL5 second buffered status" 200 response.status.code
              reporter.checkEq "POOL5 second buffered body" "hello" (textOf response.body)
          match ← acceptAndRequest reporter "POOL5 shared" peer with
          | none => pure ()
          | some (acceptId, firstRequest) => do
              reporter.checkEq "POOL5 first request accept id" acceptId firstRequest.acceptId
              reporter.checkEq "POOL5 first request ordinal" 1 firstRequest.ordinal
              reporter.checkEq "POOL5 first request path" "/fixed" firstRequest.path
              match ← expectRequest reporter "POOL5 second request" peer with
              | none => pure ()
              | some secondRequest => do
                  reporter.checkEq "POOL5 second request accept id" acceptId
                    secondRequest.acceptId
                  reporter.checkEq "POOL5 second request ordinal" 2 secondRequest.ordinal
                  reporter.checkEq "POOL5 second request path" "/fixed" secondRequest.path
    finally
      TransportLeanin.Client.OriginPool.close originPool

/-! ## POOL6 -/

private def checkPool6 (reporter : Reporter) (executable : String) : IO Unit := do
  let executor ← freshExecutor 1
  withScenario reporter executor executable fun peer => do
    withPool reporter "POOL6" executor { maxBodyBytes := 1024 } fun pool => do
      let largeRequest := requestFor peer.port "/large"
      match ← runPooled pool (Blob.Transport.streaming largeRequest) with
      | .error error => reporter.fail "POOL6 open /large stream" (reprStr error)
      | .ok stream => do
          reporter.checkEq "POOL6 head status is 200" 200 stream.response.status.code
          match ← drainLarge reporter "POOL6" pool stream #[] with
          | .error detail => reporter.fail "POOL6 drain /large" detail
          | .ok pieces => do
              reporter.check "POOL6 yields multiple non-empty data pieces"
                (pieces.size >= 2 && pieces.toList.all (fun piece => piece.size > 0))
              let full := pieces.foldl (· ++ ·) .empty
              reporter.checkEq "POOL6 concatenated body length" 65536 full.size
              reporter.check "POOL6 concatenated body is byte-equal to the expected 65536 bytes"
                (full == largeBody)
          match ← acceptAndRequest reporter "POOL6" peer with
          | none => pure ()
          | some (acceptId, request) => do
              reporter.checkEq "POOL6 request accept id" acceptId request.acceptId
              reporter.checkEq "POOL6 request ordinal" 1 request.ordinal
              reporter.checkEq "POOL6 request path" "/large" request.path

/-! ## POOL7 -/

private def checkPool7 (reporter : Reporter) (executable : String) : IO Unit := do
  let executor ← freshExecutor 1
  withScenario reporter executor executable fun peer => do
    match ← createPool reporter "POOL7 http2 pool" executor { protocol := .http2 } with
    | none => pure ()
    | some http2Pool =>
      match ← createPool reporter "POOL7 http1 pool" executor {} with
      | none => closePool reporter "POOL7 http2 pool" http2Pool
      | some http1Pool => do
        try
          let streamedRequest := requestFor peer.port "/streamed"
          match ← runPooled http2Pool (Blob.Transport.streaming streamedRequest) with
          | .error (.failed detail) =>
              reporter.checkEq
                "POOL7 explicit http2 streaming on an HTTP/1.1 peer returns typed failed"
                "the connection was lost while carrying the request" detail
          | .error (.unsupported _) =>
              reporter.fail
                "POOL7 explicit http2 streaming on an HTTP/1.1 peer returns typed failed"
                "got the retired .unsupported non-retaining refusal"
          | .error other =>
              reporter.fail
                "POOL7 explicit http2 streaming on an HTTP/1.1 peer returns typed failed"
                s!"expected .failed, got {reprStr other}"
          | .ok stream => do
              reporter.fail
                "POOL7 explicit http2 streaming on an HTTP/1.1 peer returns typed failed"
                "expected a typed .failed, got a live stream"
              runPooled http2Pool stream.close
          let fixedRequest := requestFor peer.port "/fixed"
          match ← runPooled http1Pool (Blob.Transport.buffered fixedRequest) with
          | .error error => reporter.fail "POOL7 http1 control exchange" (reprStr error)
          | .ok response => do
              reporter.checkEq "POOL7 http1 control status" 200 response.status.code
              reporter.checkEq "POOL7 http1 control body" "hello" (textOf response.body)
        finally
          closePool reporter "POOL7 http1 pool" http1Pool
          closePool reporter "POOL7 http2 pool" http2Pool
        let events ← stopAndDrainEvents reporter "POOL7 peer drain" peer
        let eventList := events.toList
        let eventAt (idx : Nat) : Option PeerEvent := eventList[idx]?
        match eventAt 0 with
        | some event =>
            reporter.check "POOL7 h2 attempt first event is ACCEPT 1"
              (event.kind == "ACCEPT" && event.acceptId == 1)
        | none =>
            reporter.fail "POOL7 h2 attempt first event is ACCEPT 1"
              "the peer emitted no events"
        match eventAt 1 with
        | some event => do
            reporter.check "POOL7 h2 attempt second event is REQUEST"
              (event.kind == "REQUEST")
            reporter.checkEq "POOL7 h2 attempt request accept id" 1 event.acceptId
            reporter.checkEq "POOL7 h2 attempt request ordinal" 1 event.ordinal
            reporter.checkEq "POOL7 h2 attempt request path is the h2c preface star" "*"
              event.path
        | none =>
            reporter.fail "POOL7 h2 attempt second event is REQUEST"
              "the peer emitted no second event"
        match eventAt 2 with
        | some event =>
            reporter.check "POOL7 h2 attempt third event is CLOSED 1"
              (event.kind == "CLOSED" && event.acceptId == 1)
        | none =>
            reporter.fail "POOL7 h2 attempt third event is CLOSED 1"
              "the peer emitted no third event"
        match eventAt 3 with
        | some event =>
            reporter.check "POOL7 http1 control fourth event is ACCEPT 2"
              (event.kind == "ACCEPT" && event.acceptId == 2)
        | none =>
            reporter.fail "POOL7 http1 control fourth event is ACCEPT 2"
              "the peer emitted no fourth event"
        match eventAt 4 with
        | some event => do
            reporter.check "POOL7 http1 control fifth event is REQUEST"
              (event.kind == "REQUEST")
            reporter.checkEq "POOL7 http1 control request accept id" 2 event.acceptId
            reporter.checkEq "POOL7 http1 control request ordinal" 1 event.ordinal
            reporter.checkEq "POOL7 http1 control request path" "/fixed" event.path
        | none =>
            reporter.fail "POOL7 http1 control fifth event is REQUEST"
              "the peer emitted no fifth event"
        let streamedRequests := eventList.filter fun event =>
          event.kind == "REQUEST" && event.path == "/streamed"
        reporter.checkEq "POOL7 no accept records the /streamed path" 0
          streamedRequests.length

/-! ## POOL8 -/

private def checkPool8 (reporter : Reporter) (executable : String) : IO Unit := do
  let executor ← freshExecutor 1
  withScenario reporter executor executable fun peer => do
    withPool reporter "POOL8" executor {} fun pool => do
      let fixedRequest := requestFor peer.port "/fixed"
      match ← runPooled pool (Blob.Transport.buffered fixedRequest) with
      | .error error => reporter.fail "POOL8 first buffered exchange" (reprStr error)
      | .ok response => do
          reporter.checkEq "POOL8 first buffered status" 200 response.status.code
          reporter.checkEq "POOL8 first buffered body" "hello" (textOf response.body)
      match ← acceptAndRequest reporter "POOL8 first" peer with
      | none => pure ()
      | some (acceptId, request) => do
          reporter.checkEq "POOL8 first request accept id" acceptId request.acceptId
          reporter.checkEq "POOL8 first request ordinal" 1 request.ordinal
          reporter.checkEq "POOL8 first request path" "/fixed" request.path
          match ← Pooled.close pool with
          | none => reporter.pass "POOL8 first close returns none"
          | some error => do
              reporter.fail "POOL8 first close returns none"
                s!"expected none, got some {reprStr error}"
          match ← Pooled.close pool with
          | none => reporter.pass "POOL8 second close returns none"
          | some error => do
              reporter.fail "POOL8 second close returns none"
                s!"expected none, got some {reprStr error}"
          match ← expectClosed reporter "POOL8 peer observes close" peer with
          | none => pure ()
          | some closedId => do
              reporter.checkEq "POOL8 CLOSED names the idle accept" acceptId closedId
              match ← runPooled pool (Blob.Transport.buffered fixedRequest) with
              | .error (.failed detail) =>
                  reporter.checkEq
                    "POOL8 closed pool refuses a later exchange with the closed failure"
                    "the pooled transport is closed" detail
              | .error other =>
                  reporter.fail "POOL8 closed pool refuses a later exchange"
                    s!"expected .failed with the closed detail, got {reprStr other}"
              | .ok response =>
                  reporter.fail "POOL8 closed pool refuses a later exchange"
                    s!"expected .failed, got a response with status {response.status.code}"
              let leftover ← stopAndDrainEvents reporter "POOL8 peer drain" peer
              let newRequests := leftover.filter fun event =>
                event.kind == "ACCEPT" || event.kind == "REQUEST"
              reporter.checkEq
                "POOL8 closed pool opens no new accept or request on the peer" 0
                newRequests.size

/-! ## POOL9 -/

private def checkPool9 (reporter : Reporter) (executable : String) : IO Unit := do
  let executor ← freshExecutor 1
  withScenario reporter executor executable fun peer => do
    withPool reporter "POOL9" executor {} fun pool => do
      let closeOnLane : LeanIn.Task.Async (Option TransportLeanin.Client.Error) :=
        LeanIn.Task.Async.ofIO (Pooled.close pool)
      match ← LeanIn.Runtime.Spawn.spawnOn executor 0 closeOnLane with
      | .error .invalidWorker =>
          reporter.fail "POOL9 own-lane close task" "worker 0 was refused as invalid"
      | .error .stoppedLane =>
          reporter.fail "POOL9 own-lane close task" "worker 0's lane refused the task as stopped"
      | .error .foreignWorker =>
          reporter.fail "POOL9 own-lane close task" "worker 0 was refused as a foreign worker"
      | .ok task =>
          match ← awaitCellValue reporter "POOL9 own-lane close result" task.cell with
          | none => pure ()
          | some outcome =>
              match outcome with
              | some (.busy _) =>
                  reporter.pass "POOL9 own-lane close returns typed busy"
              | some other =>
                  reporter.fail "POOL9 own-lane close returns typed busy"
                    s!"expected .busy, got {reprStr other}"
              | none =>
                  reporter.fail "POOL9 own-lane close returns typed busy"
                    "expected .busy, got none"
      let fixedRequest := requestFor peer.port "/fixed"
      match ← runPooled pool (Blob.Transport.buffered fixedRequest) with
      | .error error => reporter.fail "POOL9 later buffered exchange" (reprStr error)
      | .ok response => do
          reporter.checkEq "POOL9 later buffered status" 200 response.status.code
          reporter.checkEq "POOL9 later buffered body" "hello" (textOf response.body)
      match ← acceptAndRequest reporter "POOL9" peer with
      | none => pure ()
      | some (acceptId, request) => do
          reporter.checkEq "POOL9 request accept id" acceptId request.acceptId
          reporter.checkEq "POOL9 request ordinal" 1 request.ordinal
          reporter.checkEq "POOL9 request path" "/fixed" request.path

/-! ## POOL10 -/

private def checkPool10 (reporter : Reporter) (executable : String) : IO Unit := do
  let executor ← freshExecutor 1
  withScenario reporter executor executable fun peer => do
    withPool reporter "POOL10" executor { maxBodyBytes := 1024 } fun pool => do
      let largeRequest := requestFor peer.port "/large"
      match ← runPooled pool (Blob.Transport.buffered largeRequest) with
      | .error (.protocol (.wire (.bodyTooLarge 1024))) =>
          reporter.pass
            "POOL10 buffered /large over the bound returns typed bodyTooLarge 1024"
      | .error other =>
          reporter.fail "POOL10 buffered /large over the bound"
            s!"expected .protocol (.wire (.bodyTooLarge 1024)), got {reprStr other}"
      | .ok response =>
          reporter.fail "POOL10 buffered /large over the bound"
            s!"expected a typed refusal, got a response with status {response.status.code} and body of {response.body.size} octets"
      match ← acceptAndRequest reporter "POOL10" peer with
      | none => pure ()
      | some (acceptId, request) => do
          reporter.checkEq "POOL10 request accept id" acceptId request.acceptId
          reporter.checkEq "POOL10 request ordinal" 1 request.ordinal
          reporter.checkEq "POOL10 request path" "/large" request.path

/-! ## POOL11 -/

private def checkPool11 (reporter : Reporter) (executable : String) : IO Unit := do
  let executor ← freshExecutor 1
  withScenario reporter executor executable fun _ => do
    reporter.checkEq "POOL11 default coalesceChunkSize is none" (none : Option Nat)
      ({} : Pooled.Config).coalesceChunkSize
    let configs : List (String × Pooled.Config) :=
      [ ("none", { coalesceChunkSize := none }),
        ("some 0", { coalesceChunkSize := some 0 }),
        ("some 65536", { coalesceChunkSize := some 65536 }) ]
    for (label, config) in configs do
      match ← Pooled.create executor config liveControls with
      | .error error =>
          reporter.fail s!"POOL11 create accepts coalesceChunkSize {label}" (reprStr error)
      | .ok pooled => do
          reporter.pass s!"POOL11 create accepts coalesceChunkSize {label}"
          match ← Pooled.close pooled with
          | none => reporter.pass s!"POOL11 close after coalesceChunkSize {label} returns none"
          | some error =>
              reporter.fail s!"POOL11 close after coalesceChunkSize {label} returns none"
                s!"expected none, got some {reprStr error}"

/-! ## POOL12 -/

private def checkPool12 (reporter : Reporter) (executable : String) : IO Unit := do
  let executor ← freshExecutor 1
  withScenario reporter executor executable fun peer => do
    withPool reporter "POOL12" executor { coalesceChunkSize := some 65536 } fun pool => do
      match ← readStreamedToEnd reporter "POOL12" peer pool with
      | none => pure ()
      | some (first, remaining) => do
          let full := remaining.data.foldl (· ++ ·) first
          reporter.checkEq "POOL12 full body concatenation is hello-world" "hello world"
            (textOf full)
          reporter.checkEq "POOL12 full body is 11 octets" 11 full.size
          reporter.checkEq "POOL12 exactly one trailer section" 1 remaining.trailers.size
          let trailerFields :=
            remaining.trailers.toList.flatMap (·.toList)
          reporter.checkEq "POOL12 trailer fields are exactly X-Trailer=yes"
            [({ name := "X-Trailer", value := "yes" } : TrailerPair)] trailerFields
          reporter.check
            "POOL12 trailer section arrives after the remaining data"
            (match remaining.tags.back? with
             | some tag => tag == "trailers:X-Trailer=yes"
             | none => false)
          match ← acceptAndRequest reporter "POOL12 peer" peer with
          | none => pure ()
          | some (acceptId, request) => do
              reporter.checkEq "POOL12 request accept id" acceptId request.acceptId
              reporter.checkEq "POOL12 request ordinal" 1 request.ordinal
              reporter.checkEq "POOL12 request path" "/streamed" request.path

/-! ## POOL13 -/

private def checkPool13 (reporter : Reporter) (executable : String) : IO Unit := do
  let executor ← freshExecutor 1
  withScenario reporter executor executable fun peer => do
    withPool reporter "POOL13" executor
        { retainBody := true, coalesceChunkSize := some 65536 } fun pool => do
      match ← readStreamedToEnd reporter "POOL13" peer pool with
      | none => pure ()
      | some (first, remaining) => do
          let full := remaining.data.foldl (· ++ ·) first
          reporter.checkEq "POOL13 full body concatenation is hello-world" "hello world"
            (textOf full)
          reporter.checkEq "POOL13 full body is 11 octets" 11 full.size
          reporter.checkEq "POOL13 exactly one trailer section" 1 remaining.trailers.size
          let trailerFields :=
            remaining.trailers.toList.flatMap (·.toList)
          reporter.checkEq "POOL13 trailer fields are exactly X-Trailer=yes"
            [({ name := "X-Trailer", value := "yes" } : TrailerPair)] trailerFields
          reporter.check
            "POOL13 trailer section arrives after the remaining data"
            (match remaining.tags.back? with
             | some tag => tag == "trailers:X-Trailer=yes"
             | none => false)
          match ← acceptAndRequest reporter "POOL13 peer" peer with
          | none => pure ()
          | some (acceptId, request) => do
              reporter.checkEq "POOL13 request accept id" acceptId request.acceptId
              reporter.checkEq "POOL13 request ordinal" 1 request.ordinal
              reporter.checkEq "POOL13 request path" "/streamed" request.path

/-! ## POOL14 -/

private def checkPool14 (reporter : Reporter) (executable : String) : IO Unit := do
  let executor ← freshExecutor 1
  withScenario reporter executor executable fun peer => do
    withPool reporter "POOL14" executor { coalesceChunkSize := some 65536 } fun pool => do
      let abandonRequest := requestFor peer.port "/abandon"
      match ← runPooled pool (Blob.Transport.streaming abandonRequest) with
      | .error error => reporter.fail "POOL14 open abandon stream" (reprStr error)
      | .ok stream => do
          reporter.checkEq "POOL14 abandon head status is 200" 200
            stream.response.status.code
          match ← runPooled pool stream.next with
          | .error error => reporter.fail "POOL14 first abandon piece" (reprStr error)
          | .ok (some (.data bytes)) => do
              reporter.checkEq "POOL14 first abandon piece is hello" "hello" (textOf bytes)
              runPooled pool stream.close
              match ← acceptAndRequest reporter "POOL14 abandoned" peer with
              | none => pure ()
              | some (abandonedId, abandonRecord) => do
                  reporter.checkEq "POOL14 abandoned request accept id" abandonedId
                    abandonRecord.acceptId
                  reporter.checkEq "POOL14 abandoned request ordinal" 1
                    abandonRecord.ordinal
                  reporter.checkEq "POOL14 abandoned request path" "/abandon"
                    abandonRecord.path
                  match ← expectClosed reporter "POOL14 peer observes close" peer with
                  | none => pure ()
                  | some closedId => do
                      reporter.checkEq "POOL14 CLOSED names the abandoned accept" abandonedId
                        closedId
                      let fixedRequest := requestFor peer.port "/fixed"
                      match ← runPooled pool (Blob.Transport.buffered fixedRequest) with
                      | .error error =>
                          reporter.fail "POOL14 later buffered exchange" (reprStr error)
                      | .ok response => do
                          reporter.checkEq "POOL14 later buffered status" 200
                            response.status.code
                          reporter.checkEq "POOL14 later buffered body" "hello"
                            (textOf response.body)
                          match ← acceptAndRequest reporter "POOL14 later" peer with
                          | none => pure ()
                          | some (secondId, laterRecord) => do
                              reporter.check
                                "POOL14 later exchange uses a distinct accept"
                                (secondId != abandonedId)
                              reporter.checkEq "POOL14 later request accept id" secondId
                                laterRecord.acceptId
                              reporter.checkEq "POOL14 later request ordinal" 1
                                laterRecord.ordinal
                              reporter.checkEq "POOL14 later request path" "/fixed"
                                laterRecord.path
                              reporter.check
                                "POOL14 no second request on the abandoned accept"
                                (laterRecord.acceptId != abandonedId &&
                                 abandonRecord.path == "/abandon")
          | .ok none =>
              reporter.fail "POOL14 first abandon piece"
                "the stream ended before any data"
          | .ok (some (.trailers _)) =>
              reporter.fail "POOL14 first abandon piece" "expected data, got trailers"

/-! ## POOL15 -/

private def checkPool15 (reporter : Reporter) (executable : String) : IO Unit := do
  let executor ← freshExecutor 1
  withScenario reporter executor executable fun peer => do
    match ← Pooled.create executor { coalesceChunkSize := some 65536 } stoppedControls with
    | .error error => reporter.fail "POOL15 stopped pool create" (reprStr error)
    | .ok stoppedPool => do
        try
          let streamedRequest := requestFor peer.port "/streamed"
          match ← runPooled stoppedPool (Blob.Transport.streaming streamedRequest) with
          | .error (.protocol .cancelled) =>
              reporter.pass
                "POOL15 pre-signalled stop refuses streaming open as protocol cancelled"
          | .error other =>
              reporter.fail "POOL15 pre-signalled stop refuses streaming open"
                s!"expected .protocol .cancelled, got {reprStr other}"
          | .ok stream => do
              reporter.fail "POOL15 pre-signalled stop refuses streaming open"
                "expected .protocol .cancelled, got a live stream"
              runPooled stoppedPool stream.close
        finally
          closePool reporter "POOL15 stopped pool" stoppedPool
    withPool reporter "POOL15 live control" executor
        { coalesceChunkSize := some 65536 } fun livePool => do
      let fixedRequest := requestFor peer.port "/fixed"
      match ← runPooled livePool (Blob.Transport.buffered fixedRequest) with
      | .error error =>
          reporter.fail "POOL15 live control buffered exchange" (reprStr error)
      | .ok response => do
          reporter.checkEq "POOL15 live control buffered status" 200 response.status.code
          reporter.checkEq "POOL15 live control buffered body" "hello"
            (textOf response.body)
    let events ← stopAndDrainEvents reporter "POOL15 peer drain" peer
    let accepts := events.filter fun event => event.kind == "ACCEPT"
    let requests := events.filter fun event => event.kind == "REQUEST"
    reporter.checkEq "POOL15 peer emits exactly one ACCEPT" 1 accepts.size
    reporter.checkEq "POOL15 peer emits exactly one REQUEST" 1 requests.size
    match accepts.toList, requests.toList with
    | [accept], [request] => do
        reporter.checkEq "POOL15 request accept id" accept.acceptId request.acceptId
        reporter.checkEq "POOL15 request ordinal" 1 request.ordinal
        reporter.checkEq "POOL15 request path" "/fixed" request.path
    | _, _ =>
        reporter.fail "POOL15 peer records bind one accept and one request"
          s!"accepts {accepts.size}, requests {requests.size}"
    let streamedRequests := events.filter fun event =>
      event.kind == "REQUEST" && event.path == "/streamed"
    reporter.checkEq "POOL15 no REQUEST path /streamed" 0 streamedRequests.size

/-! ## POOL16 -/

private def checkPool16 (reporter : Reporter) (executable : String) : IO Unit := do
  let executor ← freshExecutor 1
  withScenario reporter executor executable fun peer => do
    match ← createPool reporter "POOL16 http2 pool" executor
        { protocol := .http2, coalesceChunkSize := some 65536 } with
    | none => pure ()
    | some http2Pool =>
      match ← createPool reporter "POOL16 http1 pool" executor {} with
      | none => closePool reporter "POOL16 http2 pool" http2Pool
      | some http1Pool => do
        let events ← try
          let streamedRequest := requestFor peer.port "/streamed"
          match ← runPooled http2Pool (Blob.Transport.streaming streamedRequest) with
          | .error (.failed detail) =>
              reporter.checkEq
                "POOL16 explicit http2 streaming under coalescing on an HTTP/1.1 peer returns typed failed"
                "the connection was lost while carrying the request" detail
          | .error (.unsupported _) =>
              reporter.fail
                "POOL16 explicit http2 streaming under coalescing on an HTTP/1.1 peer returns typed failed"
                "got the retired .unsupported non-retaining refusal"
          | .error other =>
              reporter.fail
                "POOL16 explicit http2 streaming under coalescing on an HTTP/1.1 peer returns typed failed"
                s!"expected .failed, got {reprStr other}"
          | .ok stream => do
              reporter.fail
                "POOL16 explicit http2 streaming under coalescing on an HTTP/1.1 peer returns typed failed"
                "expected a typed .failed, got a live stream"
              runPooled http2Pool stream.close
          let fixedRequest := requestFor peer.port "/fixed"
          match ← runPooled http1Pool (Blob.Transport.buffered fixedRequest) with
          | .error error => reporter.fail "POOL16 http1 control exchange" (reprStr error)
          | .ok response => do
              reporter.checkEq "POOL16 http1 control status" 200 response.status.code
              reporter.checkEq "POOL16 http1 control body" "hello" (textOf response.body)
          stopAndDrainEvents reporter "POOL16 peer drain" peer
        finally
          closePool reporter "POOL16 http1 pool" http1Pool
          closePool reporter "POOL16 http2 pool" http2Pool
        let eventList := events.toList
        let eventAt (idx : Nat) : Option PeerEvent := eventList[idx]?
        reporter.checkEq "POOL16 peer event count is five" 5 events.size
        match eventAt 0 with
        | some event =>
            reporter.check "POOL16 first event is ACCEPT 1"
              (event.kind == "ACCEPT" && event.acceptId == 1)
        | none =>
            reporter.fail "POOL16 first event is ACCEPT 1"
              "the peer emitted no events"
        match eventAt 1 with
        | some event => do
            reporter.check "POOL16 second event is REQUEST"
              (event.kind == "REQUEST")
            reporter.checkEq "POOL16 second event accept id" 1 event.acceptId
            reporter.checkEq "POOL16 second event ordinal" 1 event.ordinal
            reporter.checkEq "POOL16 second event path is the h2c preface star" "*"
              event.path
        | none =>
            reporter.fail "POOL16 second event is REQUEST"
              "the peer emitted no second event"
        match eventAt 2 with
        | some event =>
            reporter.check "POOL16 third event is CLOSED 1"
              (event.kind == "CLOSED" && event.acceptId == 1)
        | none =>
            reporter.fail "POOL16 third event is CLOSED 1"
              "the peer emitted no third event"
        match eventAt 3 with
        | some event =>
            reporter.check "POOL16 fourth event is ACCEPT 2"
              (event.kind == "ACCEPT" && event.acceptId == 2)
        | none =>
            reporter.fail "POOL16 fourth event is ACCEPT 2"
              "the peer emitted no fourth event"
        match eventAt 4 with
        | some event => do
            reporter.check "POOL16 fifth event is REQUEST"
              (event.kind == "REQUEST")
            reporter.checkEq "POOL16 fifth event accept id" 2 event.acceptId
            reporter.checkEq "POOL16 fifth event ordinal" 1 event.ordinal
            reporter.checkEq "POOL16 fifth event path" "/fixed" event.path
        | none =>
            reporter.fail "POOL16 fifth event is REQUEST"
              "the peer emitted no fifth event"
        let streamedRequests := eventList.filter fun event =>
          event.kind == "REQUEST" && event.path == "/streamed"
        reporter.checkEq "POOL16 no REQUEST path /streamed" 0 streamedRequests.length

/-! ## Telemetry observer fake -/

/-- One record appended by the in-process recording observer. Lifecycle records carry
`requestId`, `parent`, and `destinationRole`; payload records carry the direction and increment. -/
private structure TelemetryRecord where
  kind : String
  requestId : Nat := 0
  parent : Option Http.Telemetry.TraceContext := none
  destinationRole : Option Http.Telemetry.DestinationRole := none
  hop : Nat := 0
  attempt : Nat := 0
  method : Option Http.Method := none
  url : Option Http.Url := none
  outcome : Option Http.Telemetry.Outcome := none
  bytes : Http.Telemetry.PayloadBytes := {}
  retries : Nat := 0
  redirects : Nat := 0
  headers : Array Http.Header := #[]
  payloadDirection : Option Http.Telemetry.PayloadDirection := none
  payloadBytes : Nat := 0

private def recordingObserver (log : IO.Ref (Array TelemetryRecord)) :
    Http.Telemetry.Observer :=
  { prepareHop := fun context request => do
      let headers : Array Http.Header := #[]
      log.modify (·.push {
        kind := "prepareHop"
        hop := context.hop
        requestId := context.requestId
        parent := context.parent
        destinationRole := context.destinationRole
        method := some request.method
        url := some request.url
        headers := headers })
      pure headers
    prepareAttempt := fun context request => do
      let headers : Array Http.Header := #[]
      log.modify (·.push {
        kind := "prepareAttempt"
        hop := context.hop
        attempt := context.attempt
        requestId := context.requestId
        parent := context.parent
        destinationRole := context.destinationRole
        method := some request.method
        url := some request.url
        headers := headers })
      pure headers
    onClientStart := fun start =>
      log.modify (·.push {
        kind := "onClientStart"
        requestId := start.requestId
        parent := start.parent
        destinationRole := start.destinationRole
        method := some start.method
        url := some start.url })
    onAttempt := fun observation =>
      log.modify (·.push {
        kind := "onAttempt"
        hop := observation.hop
        attempt := observation.attempt
        requestId := observation.requestId
        parent := observation.parent
        destinationRole := observation.destinationRole
        outcome := some observation.outcome
        bytes := observation.bytes })
    onPayload := fun observation =>
      log.modify (·.push {
        kind := "onPayload"
        hop := observation.hop
        attempt := observation.attempt
        payloadDirection := some observation.direction
        payloadBytes := observation.bytes })
    onRetry := fun observation =>
      log.modify (·.push {
        kind := "onRetry"
        hop := observation.hop
        attempt := observation.attempt
        outcome := some observation.outcome })
    onRedirect := fun observation =>
      log.modify (·.push {
        kind := "onRedirect"
        hop := observation.hop })
    onClientComplete := fun lifecycle =>
      log.modify (·.push {
        kind := "onClientComplete"
        requestId := lifecycle.requestId
        parent := lifecycle.parent
        destinationRole := lifecycle.destinationRole
        method := some lifecycle.method
        url := some lifecycle.url
        outcome := some lifecycle.outcome
        bytes := lifecycle.bytes
        retries := lifecycle.retries
        redirects := lifecycle.redirects }) }

private def lifecycleKindsOrder : List String :=
  ["onClientStart", "prepareHop", "prepareAttempt", "onAttempt", "onClientComplete"]

private def lifecycleRecords (records : Array TelemetryRecord) : Array TelemetryRecord :=
  records.filter fun record => lifecycleKindsOrder.contains record.kind

private def countKind (records : Array TelemetryRecord) (kind : String) : Nat :=
  (records.filter fun record => record.kind == kind).size

private def recordsOfKind (records : Array TelemetryRecord) (kind : String) :
    Array TelemetryRecord :=
  records.filter fun record => record.kind == kind

/-- Assert the shared client-lifecycle invariants: exactly one of each lifecycle callback in the
documented order, one identical nonzero `requestId` on all five records, the configured role on
all five, and `parent = none`. Returns the observed lifecycle token. -/
private def checkLifecycle (reporter : Reporter) (label : String)
    (records : Array TelemetryRecord) (role : Http.Telemetry.DestinationRole) :
    IO (Option Nat) := do
  for kind in lifecycleKindsOrder do
    reporter.checkEq s!"{label}: exactly one {kind}" 1 (countKind records kind)
  let lifecycle := lifecycleRecords records
  reporter.checkEq s!"{label}: lifecycle callback order" lifecycleKindsOrder
    (lifecycle.toList.map (·.kind))
  let ids := lifecycle.toList.map (·.requestId)
  match ids with
  | id :: rest =>
      reporter.check s!"{label}: lifecycle requestId is nonzero" (id != 0)
      reporter.check s!"{label}: every lifecycle record has the same requestId"
        (rest.all (fun other => other == id))
      reporter.check s!"{label}: every lifecycle record carries the configured destinationRole"
        (lifecycle.toList.all fun record => record.destinationRole == some role)
      reporter.check s!"{label}: every lifecycle record carries parent none"
        (lifecycle.toList.all fun record => record.parent == none)
      pure (some id)
  | [] =>
      reporter.fail s!"{label}: lifecycle records present" "no lifecycle records were recorded"
      pure none

/-! ## POOL17 -/

private def checkPool17 (reporter : Reporter) (executable : String) : IO Unit := do
  let executor ← freshExecutor 1
  withScenario reporter executor executable fun peer => do
    reporter.checkEq "POOL17 default destinationRole is none"
      (none : Option Http.Telemetry.DestinationRole)
      ({} : Pooled.Config).destinationRole
    let fixedRequest := requestFor peer.port "/fixed"
    let observer := ({} : Pooled.Config).telemetry
    let hopHeaders ← observer.prepareHop { hop := 0 } fixedRequest
    reporter.checkEq "POOL17 default prepareHop returns no headers"
      (#[] : Array Http.Header) hopHeaders
    let attemptHeaders ← observer.prepareAttempt { hop := 0, attempt := 1 } fixedRequest
    reporter.checkEq "POOL17 default prepareAttempt returns no headers"
      (#[] : Array Http.Header) attemptHeaders
    observer.onClientStart { method := fixedRequest.method, url := fixedRequest.url }
    observer.onAttempt
      { hop := 0, attempt := 1, outcome := .response { code := 200 }, bytes := {} }
    observer.onPayload
      { hop := 0, attempt := 1, direction := .response, bytes := 5 }
    observer.onRetry
      { hop := 0, attempt := 1, delayMs := 0, outcome := .response { code := 200 } }
    observer.onRedirect { hop := 0, status := { code := 200 }, kind := .notFollowed }
    observer.onClientComplete
      { method := fixedRequest.method, url := fixedRequest.url,
        outcome := .response { code := 200 }, retries := 0, redirects := 0, bytes := {} }
    reporter.pass "POOL17 default observer callbacks complete inertly"
    match ← createPool reporter "POOL17 default pool" executor {} with
    | none => pure ()
    | some defaultPool =>
      match ← createPool reporter "POOL17 explicit control pool" executor
          { telemetry := {}, destinationRole := none } with
      | none => closePool reporter "POOL17 default pool" defaultPool
      | some controlPool => do
          try
            match ← runPooled defaultPool (Blob.Transport.buffered fixedRequest) with
            | .error error =>
                reporter.fail "POOL17 default pool buffered exchange" (reprStr error)
            | .ok response => do
                reporter.checkEq "POOL17 default pool buffered status" 200
                  response.status.code
                reporter.checkEq "POOL17 default pool buffered body" "hello"
                  (textOf response.body)
            match ← runPooled controlPool (Blob.Transport.buffered fixedRequest) with
            | .error error =>
                reporter.fail "POOL17 control pool buffered exchange" (reprStr error)
            | .ok response => do
                reporter.checkEq "POOL17 control pool buffered status" 200
                  response.status.code
                reporter.checkEq "POOL17 control pool buffered body" "hello"
                  (textOf response.body)
          finally
            closePool reporter "POOL17 default pool" defaultPool
            closePool reporter "POOL17 control pool" controlPool
          let events ← stopAndDrainEvents reporter "POOL17 peer drain" peer
          let accepts := events.filter fun event => event.kind == "ACCEPT"
          let requests := events.filter fun event => event.kind == "REQUEST"
          reporter.checkEq "POOL17 peer records two requests" 2 requests.size
          reporter.check "POOL17 both request paths are /fixed"
            (requests.size == 2 && requests.toList.all (fun request => request.path == "/fixed"))
          reporter.check "POOL17 every request binds to a peer accept"
            (requests.toList.all fun request =>
              accepts.toList.any fun accept => accept.acceptId == request.acceptId)
          reporter.check "POOL17 request ordinals are consistent with keep-alive reuse"
            (accepts.toList.all fun accept =>
              let ordinals := (requests.toList.filter fun request =>
                request.acceptId == accept.acceptId).map (·.ordinal)
              ordinals == (List.range ordinals.length).map (· + 1))
          reporter.check "POOL17 request paths are byte-equal"
            (match requests.toList with
             | [first, second] => first.path == second.path
             | _ => false)

/-! ## POOL18 -/

private def checkPool18 (reporter : Reporter) (executable : String) : IO Unit := do
  let executor ← freshExecutor 1
  withScenario reporter executor executable fun peer => do
    let role? := Http.Telemetry.DestinationRole.of? "storage.read"
    reporter.check "POOL18 fixture role is some storage.read"
      (match role? with
       | some role => role.text == "storage.read"
       | none => false)
    match role? with
    | none => pure ()
    | some role => do
        let log ← IO.mkRef (#[] : Array TelemetryRecord)
        let config : Pooled.Config :=
          { telemetry := recordingObserver log, destinationRole := some role }
        withPool reporter "POOL18" executor config fun pool => do
          let fixedRequest := requestFor peer.port "/fixed"
          match ← runPooled pool (Blob.Transport.buffered fixedRequest) with
          | .error error => reporter.fail "POOL18 buffered exchange" (reprStr error)
          | .ok response => do
              reporter.checkEq "POOL18 buffered status" 200 response.status.code
              reporter.checkEq "POOL18 buffered body" "hello" (textOf response.body)
              let events ← stopAndDrainEvents reporter "POOL18 peer drain" peer
              let accepts := events.filter fun event => event.kind == "ACCEPT"
              let requests := events.filter fun event => event.kind == "REQUEST"
              reporter.checkEq "POOL18 peer records exactly one ACCEPT" 1 accepts.size
              reporter.checkEq "POOL18 peer records exactly one REQUEST" 1 requests.size
              match accepts.toList, requests.toList with
              | [accept], [request] => do
                  reporter.checkEq "POOL18 request accept id" accept.acceptId
                    request.acceptId
                  reporter.checkEq "POOL18 request ordinal" 1 request.ordinal
                  reporter.checkEq "POOL18 request path" "/fixed" request.path
              | _, _ => pure ()
              let records ← log.get
              match ← checkLifecycle reporter "POOL18" records role with
              | none => pure ()
              | some _ =>
                  let starts := recordsOfKind records "onClientStart"
                  match starts.toList with
                  | [start] => do
                      reporter.checkEq "POOL18 onClientStart method"
                        (some Http.Method.get) start.method
                      reporter.checkEq "POOL18 onClientStart url"
                        (some fixedRequest.url) start.url
                  | _ => pure ()
                  let hops := recordsOfKind records "prepareHop"
                  match hops.toList with
                  | [hop] => do
                      reporter.checkEq "POOL18 prepareHop hop" 0 hop.hop
                      reporter.checkEq "POOL18 prepareHop method"
                        (some Http.Method.get) hop.method
                      reporter.checkEq "POOL18 prepareHop url"
                        (some fixedRequest.url) hop.url
                      reporter.check "POOL18 prepareHop returns no headers"
                        hop.headers.isEmpty
                  | _ => pure ()
                  let attempts := recordsOfKind records "prepareAttempt"
                  match attempts.toList with
                  | [attempt] => do
                      reporter.checkEq "POOL18 prepareAttempt hop" 0 attempt.hop
                      reporter.checkEq "POOL18 prepareAttempt attempt" 1 attempt.attempt
                      reporter.check "POOL18 prepareAttempt returns no headers"
                        attempt.headers.isEmpty
                  | _ => pure ()
                  let outcomes := recordsOfKind records "onAttempt"
                  let expectedBytes : Http.Telemetry.PayloadBytes :=
                    { requestBytes := 0, responseBytes := response.body.size }
                  match outcomes.toList with
                  | [attempt] => do
                      reporter.checkEq "POOL18 onAttempt hop" 0 attempt.hop
                      reporter.checkEq "POOL18 onAttempt attempt" 1 attempt.attempt
                      reporter.checkEq "POOL18 onAttempt outcome"
                        (some (.response response.status)) attempt.outcome
                      reporter.checkEq "POOL18 onAttempt bytes" expectedBytes attempt.bytes
                  | _ => pure ()
                  let completes := recordsOfKind records "onClientComplete"
                  match completes.toList with
                  | [complete] => do
                      reporter.checkEq "POOL18 onClientComplete method"
                        (some Http.Method.get) complete.method
                      reporter.checkEq "POOL18 onClientComplete url"
                        (some fixedRequest.url) complete.url
                      reporter.checkEq "POOL18 onClientComplete outcome"
                        (some (.response response.status)) complete.outcome
                      reporter.checkEq "POOL18 onClientComplete retries" 0 complete.retries
                      reporter.checkEq "POOL18 onClientComplete redirects" 0 complete.redirects
                      reporter.checkEq "POOL18 onClientComplete bytes" expectedBytes
                        complete.bytes
                  | _ => pure ()

/-! ## POOL19 -/

private def checkPool19 (reporter : Reporter) (executable : String) : IO Unit := do
  let executor ← freshExecutor 1
  withScenario reporter executor executable fun peer => do
    let role? := Http.Telemetry.DestinationRole.of? "storage.read"
    reporter.check "POOL19 fixture role is some storage.read"
      (match role? with
       | some role => role.text == "storage.read"
       | none => false)
    match role? with
    | none => pure ()
    | some role => do
        let log ← IO.mkRef (#[] : Array TelemetryRecord)
        let config : Pooled.Config :=
          { telemetry := recordingObserver log, destinationRole := some role }
        withPool reporter "POOL19" executor config fun pool => do
          let streamedRequest := requestFor peer.port "/streamed"
          match ← runPooled pool (Blob.Transport.streaming streamedRequest) with
          | .error error => reporter.fail "POOL19 open stream" (reprStr error)
          | .ok stream => do
              reporter.checkEq "POOL19 head status is 200 before any body pull" 200
                stream.response.status.code
              match ← runPooled pool stream.next with
              | .error error => reporter.fail "POOL19 first next" (reprStr error)
              | .ok none =>
                  reporter.fail "POOL19 first next" "expected data piece hello, got end"
              | .ok (some (.trailers _)) =>
                  reporter.fail "POOL19 first next" "expected data piece hello, got trailers"
              | .ok (some (.data bytes)) => do
                  reporter.checkEq "POOL19 first piece before NEXT is hello" "hello"
                    (textOf bytes)
                  writeControlLine peer "NEXT"
                  match ← drainRemaining reporter "POOL19" pool stream {} with
                  | .error detail => reporter.fail "POOL19 drain" detail
                  | .ok remaining => do
                      let full := remaining.data.foldl (· ++ ·) bytes
                      reporter.checkEq "POOL19 full body concatenation is hello-world"
                        "hello world" (textOf full)
                      reporter.checkEq "POOL19 exactly one trailer section" 1
                        remaining.trailers.size
                      let trailerFields := remaining.trailers.toList.flatMap (·.toList)
                      reporter.checkEq "POOL19 trailer fields are exactly X-Trailer=yes"
                        [({ name := "X-Trailer", value := "yes" } : TrailerPair)]
                        trailerFields
                      reporter.check
                        "POOL19 trailer section arrives after remaining data"
                        (match remaining.tags.back? with
                         | some tag => tag == "trailers:X-Trailer=yes"
                         | none => false)
                      let beforeClose ← log.get
                      let lifecycleBefore := lifecycleRecords beforeClose
                      runPooled pool stream.close
                      let afterClose ← log.get
                      let lifecycleAfter := lifecycleRecords afterClose
                      reporter.checkEq "POOL19 close adds no lifecycle callbacks"
                        lifecycleBefore.size lifecycleAfter.size
                      runPooled pool stream.close
                      let afterSecondClose ← log.get
                      reporter.checkEq "POOL19 repeated close adds no lifecycle callbacks"
                        lifecycleAfter.size (lifecycleRecords afterSecondClose).size
                      let events ← stopAndDrainEvents reporter "POOL19 peer drain" peer
                      let accepts := events.filter fun event => event.kind == "ACCEPT"
                      let requests := events.filter fun event => event.kind == "REQUEST"
                      reporter.checkEq "POOL19 peer records exactly one ACCEPT" 1 accepts.size
                      reporter.checkEq "POOL19 peer records exactly one REQUEST" 1
                        requests.size
                      match accepts.toList, requests.toList with
                      | [accept], [request] => do
                          reporter.checkEq "POOL19 request accept id" accept.acceptId
                            request.acceptId
                          reporter.checkEq "POOL19 request ordinal" 1 request.ordinal
                          reporter.checkEq "POOL19 request path" "/streamed" request.path
                      | _, _ => pure ()
                      let records := afterSecondClose
                      match ← checkLifecycle reporter "POOL19" records role with
                      | none => pure ()
                      | some _ =>
                          let hops := recordsOfKind records "prepareHop"
                          match hops.toList with
                          | [hop] => do
                              reporter.checkEq "POOL19 prepareHop hop" 0 hop.hop
                              reporter.check "POOL19 prepareHop returns no headers"
                                hop.headers.isEmpty
                          | _ => pure ()
                          let prepAttempts := recordsOfKind records "prepareAttempt"
                          match prepAttempts.toList with
                          | [attempt] => do
                              reporter.checkEq "POOL19 prepareAttempt hop" 0 attempt.hop
                              reporter.checkEq "POOL19 prepareAttempt attempt" 1
                                attempt.attempt
                              reporter.check "POOL19 prepareAttempt returns no headers"
                                attempt.headers.isEmpty
                          | _ => pure ()
                          let attempts := recordsOfKind records "onAttempt"
                          match attempts.toList with
                          | [attempt] => do
                              reporter.checkEq "POOL19 onAttempt hop" 0 attempt.hop
                              reporter.checkEq "POOL19 onAttempt attempt" 1 attempt.attempt
                              reporter.checkEq "POOL19 onAttempt outcome"
                                (some (.response stream.response.status)) attempt.outcome
                          | _ => pure ()
                          let payloads := recordsOfKind records "onPayload"
                          let payloadTotal :=
                            payloads.toList.foldl (fun total record =>
                              total + record.payloadBytes) 0
                          let completes := recordsOfKind records "onClientComplete"
                          match completes.toList with
                          | [complete] => do
                              reporter.checkEq "POOL19 onClientComplete outcome"
                                (some (.response stream.response.status)) complete.outcome
                              reporter.checkEq "POOL19 onClientComplete retries" 0
                                complete.retries
                              reporter.checkEq "POOL19 onClientComplete redirects" 0
                                complete.redirects
                              reporter.checkEq
                                "POOL19 onClientComplete response bytes equal payload increments"
                                payloadTotal complete.bytes.responseBytes
                              reporter.checkEq "POOL19 onClientComplete request bytes are zero"
                                0 complete.bytes.requestBytes
                          | _ => pure ()

/-! ## POOL20 -/

private def checkPool20 (reporter : Reporter) (executable : String) : IO Unit := do
  let executor ← freshExecutor 2
  withScenario reporter executor executable fun peer => do
    match Http.Telemetry.DestinationRole.of? "storage.read",
        Http.Telemetry.DestinationRole.of? "storage.write" with
    | some roleA, some roleB => do
        reporter.checkEq "POOL20 role fixture A" "storage.read" roleA.text
        reporter.checkEq "POOL20 role fixture B" "storage.write" roleB.text
        let logA ← IO.mkRef (#[] : Array TelemetryRecord)
        let logB ← IO.mkRef (#[] : Array TelemetryRecord)
        let originPool ← TransportLeanin.Client.OriginPool.new executor liveControls
        try
          match ← createPool reporter "POOL20 pool A" executor
              { pool := some originPool, telemetry := recordingObserver logA,
                destinationRole := some roleA } with
          | none => pure ()
          | some poolA =>
            match ← createPool reporter "POOL20 pool B" executor
                { pool := some originPool, telemetry := recordingObserver logB,
                  destinationRole := some roleB } with
            | none => closePool reporter "POOL20 pool A" poolA
            | some poolB => do
                try
                  let fixedRequest := requestFor peer.port "/fixed"
                  match ← runPooled poolA (Blob.Transport.buffered fixedRequest) with
                  | .error error => reporter.fail "POOL20 pool A buffered exchange" (reprStr error)
                  | .ok response => do
                      reporter.checkEq "POOL20 pool A buffered status" 200
                        response.status.code
                      reporter.checkEq "POOL20 pool A buffered body" "hello"
                        (textOf response.body)
                  match ← runPooled poolB (Blob.Transport.buffered fixedRequest) with
                  | .error error => reporter.fail "POOL20 pool B buffered exchange" (reprStr error)
                  | .ok response => do
                      reporter.checkEq "POOL20 pool B buffered status" 200
                        response.status.code
                      reporter.checkEq "POOL20 pool B buffered body" "hello"
                        (textOf response.body)
                  match ← Pooled.close poolA with
                  | none => reporter.pass "POOL20 pool A close returns none"
                  | some error =>
                      reporter.fail "POOL20 pool A close returns none"
                        s!"expected none, got some {reprStr error}"
                  match ← Pooled.close poolB with
                  | none => reporter.pass "POOL20 pool B close returns none"
                  | some error =>
                      reporter.fail "POOL20 pool B close returns none"
                        s!"expected none, got some {reprStr error}"
                finally
                  closePool reporter "POOL20 pool A final close" poolA
                  closePool reporter "POOL20 pool B final close" poolB
        finally
          TransportLeanin.Client.OriginPool.close originPool
        let events ← stopAndDrainEvents reporter "POOL20 peer drain" peer
        let accepts := events.filter fun event => event.kind == "ACCEPT"
        let requests := events.filter fun event => event.kind == "REQUEST"
        reporter.checkEq "POOL20 peer records exactly one ACCEPT" 1 accepts.size
        reporter.checkEq "POOL20 peer records two requests" 2 requests.size
        match accepts.toList, requests.toList with
        | [accept], [first, second] => do
            reporter.checkEq "POOL20 first request accept id" accept.acceptId first.acceptId
            reporter.checkEq "POOL20 first request ordinal" 1 first.ordinal
            reporter.checkEq "POOL20 first request path" "/fixed" first.path
            reporter.checkEq "POOL20 second request accept id" accept.acceptId second.acceptId
            reporter.checkEq "POOL20 second request ordinal" 2 second.ordinal
            reporter.checkEq "POOL20 second request path" "/fixed" second.path
        | _, _ => pure ()
        let recordsA ← logA.get
        let recordsB ← logB.get
        let idA? ← checkLifecycle reporter "POOL20 pool A" recordsA roleA
        let idB? ← checkLifecycle reporter "POOL20 pool B" recordsB roleB
        match idA?, idB? with
        | some idA, some idB => do
            reporter.check "POOL20 the two pools use distinct requestIds" (idA != idB)
            reporter.check "POOL20 pool A log has no pool B role"
              (recordsA.toList.all fun record => record.destinationRole != some roleB)
            reporter.check "POOL20 pool B log has no pool A role"
              (recordsB.toList.all fun record => record.destinationRole != some roleA)
            reporter.check "POOL20 pool A log contains no pool B requestId"
              (recordsA.toList.all fun record => record.requestId != idB)
            reporter.check "POOL20 pool B log contains no pool A requestId"
              (recordsB.toList.all fun record => record.requestId != idA)
        | _, _ => pure ()
    | _, _ =>
        reporter.fail "POOL20 role fixtures" "DestinationRole.of? refused a fixture role"

/-! ## Entry point -/

def run (args : List String) : IO UInt32 := do
  let executable ←
    match args.head? with
    | some path => pure path
    | none => throw (IO.userError
      "usage: blob-transport-leanin-pooled-check <path to the compiled pooled peer>")
  let reporter ← Reporter.new
  checkPool1 reporter executable
  checkPool2 reporter executable
  checkPool3 reporter executable
  checkPool4 reporter executable
  checkPool5 reporter executable
  checkPool6 reporter executable
  checkPool7 reporter executable
  checkPool8 reporter executable
  checkPool9 reporter executable
  checkPool10 reporter executable
  checkPool11 reporter executable
  checkPool12 reporter executable
  checkPool13 reporter executable
  checkPool14 reporter executable
  checkPool15 reporter executable
  checkPool16 reporter executable
  checkPool17 reporter executable
  checkPool18 reporter executable
  checkPool19 reporter executable
  checkPool20 reporter executable
  let failures ← reporter.failures.get
  let total ← reporter.total.get
  if failures == 0 then
    IO.println s!"{total} checks passed"
    pure 0
  else do
    IO.println s!"{failures} of {total} checks failed"
    pure 1

end BlobTransportLeaninPooledCheck

def main (args : List String) : IO UInt32 :=
  BlobTransportLeaninPooledCheck.run args
