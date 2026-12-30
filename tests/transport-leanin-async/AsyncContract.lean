/-
  The async LeanIn transport loopback contracts.

  A downstream LeanIn consumer imports the published module root `BlobTransportLeanin`, builds one
  opaque `Async` transport per scenario over a caller-owned `LeanIn.Runtime.Executor` whose carrier
  threads the caller starts and stops, and runs `Blob.Transport.buffered` and
  `Blob.Transport.streaming` in `Blob.Transport.Leanin.AsyncM` through
  `Blob.Transport.Leanin.runAsync` inside tasks placed on that executor's worker lanes with
  `LeanIn.Runtime.Spawn.spawnOn`. Every scenario starts fresh scripted loopback peers (`peer.c`,
  HTTP/1.1, and `h2c_peer.c`, plaintext HTTP/2 prior knowledge), bound only to `127.0.0.1` on an
  ephemeral port, and closes its transports from the unpinned caller while the carriers still run,
  then stops and joins the carriers.

  * ASYNC1: a task on worker 0 awaits a buffered `/fixed` exchange and a streamed `/streamed`
    exchange through `runAsync`; the peer is gated by `NEXT` on stdin after the first data piece
    `hello`, and the stream delivers the remaining ` world`, a trailer field `X-Trailer: yes`, and
    `none`;
  * ASYNC2: two tasks on the same worker lane issue concurrent buffered `/hold-a` and `/hold-b`
    requests through a `maxConnections := 2` transport; the HTTP/1.1 peer records two distinct
    accepts each carrying one request before `RELEASE`, and both bodies bind to their paths;
  * ASYNC3: two streams on each of two worker lanes multiplex over the plaintext h2c peer in
    `hold-two` mode; the peer records two accepts with stream ids 1 and 3 per connection and the
    four task bodies are exactly two copies of `stream-1-body` and two of `stream-3-body`;
  * ASYNC4: a non-retaining `/large` stream under `maxBodyBytes := 1024` delivers the exact
    65536-byte deterministic body as multiple non-empty pieces without a `bodyTooLarge` refusal,
    and a later buffered `/fixed` exchange reuses the same keep-alive accept at ordinal 2;
  * ASYNC5: `Async.coalesceChunkSize` reads `none` by default and `some 65536` when configured;
    over fresh h2c `coalesce` peers, the enabled stream yields one `alphaomega` piece and the
    default control yields separate `alpha` then `omega` pieces, each after the peer's `PING_ACK`
    barrier and followed by `none`;
  * ASYNC6: unpinned `Async.close` is idempotent, closes the idle connection, refuses later
    operations typed without opening a new accept or request, and stops no caller carrier; an
    on-lane close returns typed `.busy` and leaves the client open;
  * ASYNC7: lane-1 `next` and `close` on a stream opened on lane 0 are refused typed as wrong-worker
    without closing the handle, while lane 0 drains the gated remainder and closes successfully;
  * ASYNC8: caller carrier TIDs captured from `Carriers.tids` match the TIDs reported by tasks
    on workers 0 and 1, a dedicated foreign-thread control TID is outside them, and every
    buffered, streaming-open, next, drain, and stream-close step of a task on worker 0 runs on
    that same carrier TID while `Carriers.tids` stays unchanged and `Carriers.anyFinished`
    stays false before and after `Async.close`; the operations still return `hello` and
    `hello world`;
  * ASYNC9: a buffered `/large` over `maxBodyBytes := 1024` returns
    `.protocol (.wire (.bodyTooLarge 1024))`, and a buffered request to an `ftp` URL returns a
    typed `.unsupported` detail that does not interpolate the request host or path; the peer
    records only the `/large` request.
  * ASYNC10: one caller-owned two-worker Executor and its carriers run Blob buffered `/fixed`
    and streaming `/streamed` operations through the async transport on worker 0 while a
    REST-style `POST /rest` request through `TransportLeanin.Client` runs on worker 1; every
    Blob and REST step stays on that lane's caller carrier TID, the peer records bind the
    `/fixed`, `/streamed`, and `/rest` requests and the `REST` row's method and body, a dedicated
    foreign-thread control is rejected, both handles close unpinned without stopping carriers,
    and a post-close lane task still runs on a carrier.
  * ASYNC11: default `Async.Config.telemetry` and `.destinationRole` are inert (`{}`/`none`),
    the default observer callbacks inject no headers and complete without effect, and a
    caller-lane task driving a default and an explicit inert-control transport returns
    `200`/`hello` from both buffered `/fixed` exchanges with unchanged peer records while
    `Async.close` stops no carrier;
  * ASYNC12: a buffered `/fixed` exchange with a recording observer and configured
    `destinationRole` records one ordered lifecycle (`onClientStart`, `prepareHop`,
    `prepareAttempt`, `onAttempt`, `onClientComplete`) with a stable nonzero `requestId`,
    the configured role on every record, `parent = none`, empty prepared headers, and byte
    totals consistent with the exchange;
  * ASYNC13: a streamed `/streamed` exchange with a recording observer and configured
    `destinationRole` records one ordered lifecycle whose terminal `StreamHandle.await`
    finalization emits `onAttempt` and `.response 200` `onClientComplete`, with stable
    nonzero `requestId`, configured role, `parent = none`, payload-consistent bytes, and no
    duplicate callbacks from repeated `next`/`close`, while delivery/trailers/end stay
    unchanged;
  * ASYNC14: a typed `LeanIn.Task.Local` trace context installed with
    `LeanIn.Task.Async.withLocal` is reported as `parent` on every lifecycle record of both
    buffered and streaming exchanges with stable `requestId`/role, while an unmarked
    buffered control records `parent = none`.

  The peers' structured `ACCEPT`/`REQUEST`/`REST`/`RELEASED`/`CLOSED` and
  `ACCEPT`/`HEADERS`/`PING_ACK`/`CLOSED` records are parsed and bound by connection id, ordinal,
  stream id, path, method, and body; assertions compare parsed values, not tokens in concatenated
  text. The peers' stdin control lines (`NEXT`, `RELEASE`) and stdout barriers (`PING_ACK`) are
  the synchronisation points; timeouts are watchdogs only and no assertion depends on elapsed
  time.
-/
import Blob.S3
import BlobTransportLeanin
import Http.Telemetry
import Lean.Data.Json
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Clock
import LeanIn.Sched.Executor
import LeanIn.Task.Basic
import LeanIn.Task.Error
import TransportLeanin.Client

open Blob
open Blob.Transport.Leanin

namespace BlobTransportLeaninAsyncCheck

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

/-! ## The scripted loopback peers -/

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

private def startPeerWithArgs (executable : String) (args : Array String) : IO Peer := do
  let child : IO.Process.Child { stdin := .piped, stdout := .piped, stderr := .inherit } ←
    IO.Process.spawn {
      cmd := executable
      args := args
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

private def startPeer (executable : String) : IO Peer :=
  startPeerWithArgs executable #[]

private def withPeerWithArgs (reporter : Reporter) (label : String) (executable : String)
    (args : Array String) (body : Peer → IO Unit) : IO Unit := do
  try
    let peer ← startPeerWithArgs executable args
    let outcome ←
      try
        body peer
        pure none
      catch error => pure (some error)
    stopPeer peer
    match outcome with
    | none => pure ()
    | some error => reporter.fail label (toString error)
  catch error => reporter.fail (label ++ " starts") (toString error)

private def withPeer (reporter : Reporter) (label : String) (executable : String)
    (body : Peer → IO Unit) : IO Unit :=
  withPeerWithArgs reporter label executable #[] body

private def withTwoPeersWithArgs (reporter : Reporter) (label : String) (executable : String)
    (args : Array String) (body : Peer → Peer → IO Unit) : IO Unit := do
  let first? ←
    try
      let peer ← startPeerWithArgs executable args
      pure (some peer)
    catch error => do
      reporter.fail (label ++ " starts") (toString error)
      pure none
  match first? with
  | none => pure ()
  | some first => do
    let second? ←
      try
        let peer ← startPeerWithArgs executable args
        pure (some peer)
      catch error => do
        reporter.fail (label ++ " starts") (toString error)
        pure none
    match second? with
    | none => stopPeer first
    | some second => do
      let outcome ←
        try
          body first second
          pure none
        catch error => pure (some error)
      stopPeer second
      stopPeer first
      match outcome with
      | none => pure ()
      | some error => reporter.fail label (toString error)

private def withTwoPeers (reporter : Reporter) (label : String) (executable : String)
    (body : Peer → Peer → IO Unit) : IO Unit :=
  withTwoPeersWithArgs reporter label executable #[] body

private def writeControlLine (peer : Peer) (line : String) : IO Unit := do
  peer.child.stdin.putStr (line ++ "\n")
  peer.child.stdin.flush

/-! ## Structured peer records -/

structure PeerEvent where
  kind : String
  acceptId : Nat
  ordinal : Nat := 0
  path : String := ""
  method : String := ""
  body : String := ""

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
  | ["REST", id, ordinal, method, body] =>
      match id.toNat?, ordinal.toNat? with
      | some acceptId, some ordinal =>
          some { kind := "REST", acceptId, ordinal, method, body }
      | _, _ => none
  | ["RELEASED", id] =>
      match id.toNat? with
      | some acceptId => some { kind := "RELEASED", acceptId }
      | none => none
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

/-! ## Structured h2c peer records -/

structure H2Event where
  kind : String
  connId : Nat := 0
  streamId : Nat := 0

private def parseH2Event (line : String) : Option H2Event :=
  let fields := (line.trimAscii.toString).splitOn " "
  match fields with
  | ["ACCEPT", id] =>
      match id.toNat? with
      | some connId => some { kind := "ACCEPT", connId }
      | none => none
  | ["HEADERS", conn, stream] =>
      match conn.toNat?, stream.toNat? with
      | some connId, some streamId => some { kind := "HEADERS", connId, streamId }
      | _, _ => none
  | ["PING_ACK", id] =>
      match id.toNat? with
      | some connId => some { kind := "PING_ACK", connId }
      | none => none
  | ["CLOSED", id] =>
      match id.toNat? with
      | some connId => some { kind := "CLOSED", connId }
      | none => none
  | _ => none

private def nextH2Event (reporter : Reporter) (label : String) (peer : Peer) :
    IO (Option H2Event) := do
  match ← readLineFrom peer.child.stdout 512 5000 with
  | none => do
      reporter.fail label "the h2c peer emitted no event within 5000 ms"
      pure none
  | some line =>
      match parseH2Event line with
      | some event => pure (some event)
      | none => do
          reporter.fail label s!"unparsed h2c peer line {reprStr line}"
          pure none

/-! ## Runtime, executor, and lane helpers -/

private abbrev CheckExecutor := LeanIn.Runtime.Executor 256

private def freshExecutor (workers : Nat) : IO CheckExecutor :=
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

private def withCarriers {α : Type} (executor : CheckExecutor) (body : IO α) : IO α := do
  let carriers ← LeanIn.Runtime.startCarriersFrom executor 0
    (LeanIn.Sched.Executor.workerCount executor)
  try
    body
  finally
    try LeanIn.Runtime.Carriers.stop carriers catch _ => pure ()
    try LeanIn.Runtime.Carriers.join carriers catch _ => pure ()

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

private def spawnLane {α : Type} (reporter : Reporter) (label : String)
    (executor : CheckExecutor) (worker : Nat) (action : LeanIn.Task.Async α) :
    IO (Option (LeanIn.Task.Task α)) := do
  match ← LeanIn.Runtime.Spawn.spawnOn executor worker action with
  | .error .invalidWorker =>
      reporter.fail label s!"worker {worker} was refused as invalid"
      pure none
  | .error .stoppedLane =>
      reporter.fail label s!"worker {worker}'s lane refused the task as stopped"
      pure none
  | .error .foreignWorker =>
      reporter.fail label s!"worker {worker} was refused as a foreign worker"
      pure none
  | .ok task => pure (some task)

private def runOnLane {α : Type} (reporter : Reporter) (label : String)
    (executor : CheckExecutor) (worker : Nat) (action : LeanIn.Task.Async α) :
    IO (Option α) := do
  match ← spawnLane reporter (label ++ " placement") executor worker action with
  | none => pure none
  | some task => awaitCellValue reporter (label ++ " result") task.cell

private def resolveOnLane {α : Type} (executor : CheckExecutor) (worker : Nat)
    (cell : LeanIn.Task.Join α) (value : α) : IO Unit := do
  let push : LeanIn.Task.Item → BaseIO Unit := fun item => do
    let _ ← LeanIn.Runtime.ownerLanePush executor worker item
    pure ()
  LeanIn.Task.Join.resolve cell push value

private def awaitJoinCell {α : Type} (cell : LeanIn.Task.Join α) : LeanIn.Task.Async α :=
  ⟨fun k ctx => LeanIn.Task.Join.onReady cell ctx k⟩

private def laneWorker? : LeanIn.Task.Async (Option Nat) := do
  let lane? ← LeanIn.Task.Async.currentOwnerLane?
  match lane? with
  | some (_, worker) => pure (some worker)
  | none => pure none

private def createAsync (reporter : Reporter) (label : String) (executor : CheckExecutor)
    (config : Async.Config) : IO (Option Async) := do
  match ← Async.create executor config liveControls with
  | .error error => do
      reporter.fail (label ++ ": async create") (reprStr error)
      pure none
  | .ok transport => pure (some transport)

private def closeAsync (reporter : Reporter) (label : String) (transport : Async) : IO Unit := do
  match ← Async.close transport with
  | none => pure ()
  | some error => reporter.fail label (reprStr error)

private def expectCloseNone (reporter : Reporter) (label : String) (transport : Async) :
    IO Unit := do
  match ← Async.close transport with
  | none => reporter.pass label
  | some error => reporter.fail label s!"expected none, got some {reprStr error}"

private def createRestClient (reporter : Reporter) (label : String) (executor : CheckExecutor)
    (config : TransportLeanin.Client.Config) :
    IO (Option TransportLeanin.Client.Client) := do
  match ← TransportLeanin.Client.Client.new executor config liveControls with
  | .error error =>
      reporter.fail (label ++ ": Client.new") (reprStr error)
      pure none
  | .ok client =>
      reporter.pass (label ++ " Client.new returns ok")
      pure (some client)

private def expectClientCloseNone (reporter : Reporter) (label : String)
    (client : TransportLeanin.Client.Client) : IO Unit := do
  match ← TransportLeanin.Client.Client.close client with
  | none => reporter.pass label
  | some error => reporter.fail label s!"expected none, got some {reprStr error}"

/-! ## Request, stream, and value helpers -/

private def textOf (bytes : ByteArray) : String :=
  String.fromUTF8? bytes |>.getD s!"<{bytes.size} octets>"

private def hasSubstring (text needle : String) : Bool :=
  (text.splitOn needle).length > 1

private structure TrailerPair where
  name : String
  value : String
deriving BEq, Repr

private def requestFor (port : Nat) (path : String) : Http.Request :=
  { method := .get
    url := { scheme := "http", host := "127.0.0.1", port := some port, path } }

private def restRequestFor (port : Nat) : Option Http.Request :=
  let base : Http.Request :=
    { method := .post
      url := { scheme := "http", host := "127.0.0.1", port := some port, path := "/rest" }
      body := "{\"id\":1}".toUTF8 }
  match Http.Request.withHeader? base "Content-Type" "application/json" with
  | .ok request => some request
  | .error _ => none

private def tidMatchesControl (carrierTids : List UInt64) (controlTid : UInt64)
    (actual : Option UInt64) : Bool :=
  actual == some controlTid && carrierTids.contains controlTid

private def largeBody : ByteArray :=
  ByteArray.mk ((List.range 65536).toArray.map fun i => UInt8.ofNat (i % 251))

private def bufferedTask (transport : Async) (request : Http.Request) :
    LeanIn.Task.Async (Except TransportError Http.Response) := do
  let outer ← runAsync transport (Blob.Transport.buffered request)
  match outer with
  | .error error => pure (.error error)
  | .ok outcome => pure outcome

private def streamingTask (transport : Async) (request : Http.Request) :
    LeanIn.Task.Async (Except TransportError (Blob.Stream AsyncM)) := do
  let outer ← runAsync transport (Blob.Transport.streaming request)
  match outer with
  | .error error => pure (.error error)
  | .ok outcome => pure outcome

private def nextTask (transport : Async) (stream : Blob.Stream AsyncM) :
    LeanIn.Task.Async (Except TransportError (Option Http.StreamPiece)) := do
  let outer ← runAsync transport stream.next
  match outer with
  | .error error => pure (.error error)
  | .ok outcome => pure outcome

private def closeTask (transport : Async) (stream : Blob.Stream AsyncM) :
    LeanIn.Task.Async (Except TransportError Unit) :=
  runAsync transport stream.close

private structure DrainResult where
  data : Array ByteArray := #[]
  trailers : Array (Array TrailerPair) := #[]
  tags : Array String := #[]
  dataCount : Nat := 0
  allNonEmpty : Bool := true
  terminated : Bool := false

private partial def drainStream (transport : Async) (stream : Blob.Stream AsyncM)
    (acc : DrainResult) : LeanIn.Task.Async (Except TransportError DrainResult) := do
  let next ← nextTask transport stream
  match next with
  | .error error => pure (.error error)
  | .ok none => pure (.ok { acc with terminated := true })
  | .ok (some piece) =>
      match piece with
      | .data bytes =>
          drainStream transport stream {
            acc with
              data := acc.data.push bytes
              tags := acc.tags.push ("data:" ++ textOf bytes)
              dataCount := acc.dataCount + 1
              allNonEmpty := acc.allNonEmpty && bytes.size > 0 }
      | .trailers fields =>
          let pairs := fields.toList.map fun field =>
            ({ name := field.name, value := field.value } : TrailerPair)
          let tag := "trailers:" ++ String.intercalate ","
            (pairs.map fun pair => pair.name ++ "=" ++ pair.value)
          drainStream transport stream {
            acc with
              trailers := acc.trailers.push pairs.toArray
              tags := acc.tags.push tag }

private structure LaneBufferedResult where
  startLane : Option Nat := none
  endLane : Option Nat := none
  outcome : Option (Except TransportError Http.Response) := none

private def bufferedLaneTask (transport : Async) (request : Http.Request) :
    LeanIn.Task.Async LaneBufferedResult := do
  let startLane ← laneWorker?
  let outcome ← bufferedTask transport request
  let endLane ← laneWorker?
  pure { startLane := startLane, endLane := endLane, outcome := some outcome }

private def runBufferedOnLane (reporter : Reporter) (label : String) (executor : CheckExecutor)
    (worker : Nat) (transport : Async) (request : Http.Request) :
    IO (Option LaneBufferedResult) :=
  runOnLane reporter label executor worker (bufferedLaneTask transport request)

private structure StreamLaneResult where
  startLane : Option Nat := none
  endLane : Option Nat := none
  openError : Option String := none
  headStatus : Nat := 0
  drainError : Option String := none
  data : Array ByteArray := #[]
  dataCount : Nat := 0
  allNonEmpty : Bool := true
  trailers : Array (Array TrailerPair) := #[]
  tags : Array String := #[]
  terminated : Bool := false

private def openAndDrainTask (transport : Async) (request : Http.Request) :
    LeanIn.Task.Async StreamLaneResult := do
  let startLane ← laneWorker?
  let opened ← streamingTask transport request
  match opened with
  | .error error => do
      let endLane ← laneWorker?
      pure { startLane := startLane, endLane := endLane, openError := some (reprStr error) }
  | .ok stream => do
      let headStatus := stream.response.status.code
      let drained ← drainStream transport stream {}
      let endLane ← laneWorker?
      match drained with
      | .error error =>
          pure { startLane := startLane, endLane := endLane, headStatus := headStatus,
                 drainError := some (reprStr error) }
      | .ok result =>
          pure { startLane := startLane, endLane := endLane, headStatus := headStatus,
                 data := result.data, dataCount := result.dataCount,
                 allNonEmpty := result.allNonEmpty, trailers := result.trailers,
                 tags := result.tags, terminated := result.terminated }

/-! ## ASYNC1 -/

private structure Async1First where
  startLane : Option Nat := none
  bufferedError : Option String := none
  bufferedStatus : Nat := 0
  bufferedBody : String := ""
  openError : Option String := none
  headStatus : Nat := 0
  firstError : Option String := none
  firstPiece : String := ""
  firstIsData : Bool := false
  ready : Bool := false

private structure Async1Opened where
  info : Async1First := {}
  stream? : Option (Blob.Stream AsyncM) := none

private structure Async1Result where
  first : Async1First := {}
  endLane : Option Nat := none
  remainingError : Option String := none
  remainingData : String := ""
  trailers : Array (Array TrailerPair) := #[]
  tags : Array String := #[]
  terminated : Bool := false

private def async1Open (transport : Async) (port : Nat) (startLane : Option Nat) :
    LeanIn.Task.Async Async1Opened := do
  let base : Async1First := { startLane := startLane }
  let fixed ← bufferedTask transport (requestFor port "/fixed")
  match fixed with
  | .error error => pure { info := { base with bufferedError := some (reprStr error) } }
  | .ok response => do
      let buffered := { base with
        bufferedStatus := response.status.code,
        bufferedBody := textOf response.body }
      let opened ← streamingTask transport (requestFor port "/streamed")
      match opened with
      | .error error =>
          pure { info := { buffered with openError := some (reprStr error) } }
      | .ok stream => do
          let headStatus := stream.response.status.code
          let first ← nextTask transport stream
          match first with
          | .error error =>
              pure { info :=
                { buffered with headStatus := headStatus, firstError := some (reprStr error) } }
          | .ok none =>
              pure { info := { buffered with
                headStatus := headStatus,
                firstError := some "the streamed exchange ended before any data piece" } }
          | .ok (some (.trailers _)) =>
              pure { info := { buffered with
                headStatus := headStatus,
                firstError := some "the streamed exchange delivered trailers before any data piece" } }
          | .ok (some (.data bytes)) =>
              pure {
                info := { buffered with
                  headStatus := headStatus,
                  firstPiece := textOf bytes,
                  firstIsData := true,
                  ready := true },
                stream? := some stream }

private def async1Task (executor : CheckExecutor) (transport : Async) (port : Nat)
    (firstReady : LeanIn.Task.Join Async1First) (gate : LeanIn.Task.Join Unit) :
    LeanIn.Task.Async Async1Result := do
  let startLane ← laneWorker?
  let opened ← async1Open transport port startLane
  let _ ← LeanIn.Task.Async.ofIO
    (LeanIn.Task.Join.resolve firstReady (LeanIn.Runtime.sharedPush executor) opened.info)
  match opened.stream? with
  | none => do
      let endLane ← laneWorker?
      pure { first := opened.info, endLane := endLane }
  | some stream =>
      if opened.info.ready then do
        let _ ← awaitJoinCell gate
        let drained ← drainStream transport stream {}
        let endLane ← laneWorker?
        match drained with
        | .error error =>
            pure { first := opened.info, endLane := endLane,
                   remainingError := some (reprStr error) }
        | .ok result =>
            pure { first := opened.info, endLane := endLane,
                   remainingData := textOf (result.data.foldl (· ++ ·) ByteArray.empty),
                   trailers := result.trailers, tags := result.tags,
                   terminated := result.terminated }
      else do
        let endLane ← laneWorker?
        pure { first := opened.info, endLane := endLane }

private def checkAsync1 (reporter : Reporter) (executable : String) : IO Unit := do
  let executor ← freshExecutor 2
  withPeer reporter "ASYNC1 peer" executable fun peer => withCarriers executor do
    let config : Async.Config :=
      { protocol := .http1, maxConnections := 1, retainBody := false,
        coalesceChunkSize := none }
    match ← createAsync reporter "ASYNC1" executor config with
    | none => pure ()
    | some transport => do
      reporter.checkEq "ASYNC1 workerCount is 2" 2 (Async.workerCount transport)
      reporter.checkEq "ASYNC1 maxConnections is 1" 1 (Async.maxConnections transport)
      reporter.checkEq "ASYNC1 retainBody is false" false (Async.retainBody transport)
      reporter.checkEq "ASYNC1 coalesceChunkSize is none" (none : Option Nat)
        (Async.coalesceChunkSize transport)
      let firstReady ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Async1First))
      let gate ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
      match ← spawnLane reporter "ASYNC1 task placement" executor 0
          (async1Task executor transport peer.port firstReady gate) with
      | none => pure ()
      | some task => do
        match ← awaitCellValue reporter "ASYNC1 first ready" firstReady with
        | none => pure ()
        | some info => do
          reporter.checkEq "ASYNC1 task starts on worker 0" (some 0 : Option Nat)
            info.startLane
          match info.bufferedError with
          | some detail => reporter.fail "ASYNC1 buffered /fixed exchange" detail
          | none => do
            reporter.checkEq "ASYNC1 buffered status is 200" 200 info.bufferedStatus
            reporter.checkEq "ASYNC1 buffered body is hello" "hello" info.bufferedBody
          match info.openError with
          | some detail => reporter.fail "ASYNC1 streaming /streamed open" detail
          | none =>
            reporter.checkEq "ASYNC1 stream head status is 200 before a body pull" 200
              info.headStatus
          match info.firstError with
          | some detail => reporter.fail "ASYNC1 first data piece before NEXT" detail
          | none => do
            reporter.check "ASYNC1 first piece is a data piece" info.firstIsData
            reporter.checkEq "ASYNC1 first piece before NEXT is hello" "hello"
              info.firstPiece
          if info.ready then do
            writeControlLine peer "NEXT"
            resolveOnLane executor 0 gate ()
          match ← awaitCellValue reporter "ASYNC1 task result" task.cell with
          | none => pure ()
          | some result => do
            reporter.checkEq "ASYNC1 task finishes on worker 0" (some 0 : Option Nat)
              result.endLane
            match result.remainingError with
            | some detail => reporter.fail "ASYNC1 drain after NEXT" detail
            | none => do
              reporter.checkEq "ASYNC1 remaining data concatenates to space-world" " world"
                result.remainingData
              reporter.checkEq "ASYNC1 exactly one trailer section" 1 result.trailers.size
              let trailerFields := result.trailers.toList.flatMap (·.toList)
              reporter.checkEq "ASYNC1 trailer fields are X-Trailer=yes"
                [({ name := "X-Trailer", value := "yes" } : TrailerPair)] trailerFields
              reporter.check "ASYNC1 trailer arrives after the remaining data"
                (match result.tags.back? with
                 | some tag => tag == "trailers:X-Trailer=yes"
                 | none => false)
              reporter.check "ASYNC1 stream terminates with none" result.terminated
        expectCloseNone reporter "ASYNC1 close returns none" transport
        let events ← stopAndDrainEvents reporter "ASYNC1 peer drain" peer
        let accepts := events.filter fun event => event.kind == "ACCEPT"
        let requests := events.filter fun event => event.kind == "REQUEST"
        reporter.checkEq "ASYNC1 peer records two requests" 2 requests.size
        match requests.toList with
        | [firstReq, secondReq] => do
            reporter.checkEq "ASYNC1 first request path is /fixed" "/fixed" firstReq.path
            reporter.checkEq "ASYNC1 first request ordinal is 1" 1 firstReq.ordinal
            reporter.checkEq "ASYNC1 second request path is /streamed" "/streamed"
              secondReq.path
            let expectedSecondOrdinal :=
              if secondReq.acceptId == firstReq.acceptId then 2 else 1
            reporter.checkEq "ASYNC1 second request ordinal matches accept reuse"
              expectedSecondOrdinal secondReq.ordinal
            reporter.check "ASYNC1 first request binds an ACCEPT row"
              (accepts.toList.any fun accept => accept.acceptId == firstReq.acceptId)
            reporter.check "ASYNC1 second request binds an ACCEPT row"
              (accepts.toList.any fun accept => accept.acceptId == secondReq.acceptId)
        | _ =>
            reporter.fail "ASYNC1 request records"
              s!"expected two requests, got {requests.size}"

/-! ## ASYNC2 -/

private def checkAsync2 (reporter : Reporter) (executable : String) : IO Unit := do
  let executor ← freshExecutor 1
  withPeer reporter "ASYNC2 peer" executable fun peer => withCarriers executor do
    let config : Async.Config :=
      { protocol := .http1, maxConnections := 2, pendingLimit := 64 }
    match ← createAsync reporter "ASYNC2" executor config with
    | none => pure ()
    | some transport => do
      match ← spawnLane reporter "ASYNC2 task A placement" executor 0
          (bufferedLaneTask transport (requestFor peer.port "/hold-a")) with
      | none => pure ()
      | some taskA =>
        match ← spawnLane reporter "ASYNC2 task B placement" executor 0
            (bufferedLaneTask transport (requestFor peer.port "/hold-b")) with
        | none => pure ()
        | some taskB => do
          let mut accepts : Array Nat := #[]
          let mut requests : Array PeerEvent := #[]
          let mut reading := true
          while reading && (accepts.size < 2 || requests.size < 2) do
            match ← nextEvent reporter "ASYNC2 pre-release peer" peer with
            | none => reading := false
            | some event =>
                match event.kind with
                | "ACCEPT" => accepts := accepts.push event.acceptId
                | "REQUEST" => requests := requests.push event
                | _ => do
                    reporter.fail "ASYNC2 pre-release peer event"
                      s!"unexpected {event.kind}"
                    reading := false
          reporter.checkEq "ASYNC2 two ACCEPT rows before RELEASE" 2 accepts.size
          reporter.check "ASYNC2 accepts are distinct" (match accepts.toList with
            | [first, second] => first != second
            | _ => false)
          reporter.checkEq "ASYNC2 two REQUEST rows before RELEASE" 2 requests.size
          let requestList := requests.toList
          let paths := requestList.map (·.path)
          reporter.check "ASYNC2 request paths are /hold-a and /hold-b"
            (paths == ["/hold-a", "/hold-b"] || paths == ["/hold-b", "/hold-a"])
          reporter.check "ASYNC2 each request has ordinal 1"
            (requestList.all fun request => request.ordinal == 1)
          reporter.check "ASYNC2 each request binds an ACCEPT row"
            (requestList.all fun request => accepts.toList.contains request.acceptId)
          reporter.check "ASYNC2 each ACCEPT carries one request"
            (match accepts.toList with
             | [first, second] =>
                 (requestList.filter (fun request => request.acceptId == first)).length == 1 &&
                 (requestList.filter (fun request => request.acceptId == second)).length == 1
             | _ => false)
          reporter.check "ASYNC2 no request path is star"
            (requestList.all fun request => request.path != "*")
          writeControlLine peer "RELEASE"
          let mut released : Array Nat := #[]
          let mut releasedReading := true
          while releasedReading && released.size < 2 do
            match ← nextEvent reporter "ASYNC2 post-release peer" peer with
            | none => releasedReading := false
            | some event =>
                if event.kind == "RELEASED" then
                  released := released.push event.acceptId
                else do
                  reporter.fail "ASYNC2 post-release peer event"
                    s!"expected RELEASED, got {event.kind}"
                  releasedReading := false
          reporter.checkEq "ASYNC2 two RELEASED rows" 2 released.size
          reporter.check "ASYNC2 RELEASED ids bind the two accepts"
            (released.toList.all fun id => accepts.toList.contains id)
          match ← awaitCellValue reporter "ASYNC2 task A result" taskA.cell with
          | none => pure ()
          | some resultA => do
            reporter.checkEq "ASYNC2 task A starts on worker 0" (some 0 : Option Nat)
              resultA.startLane
            reporter.checkEq "ASYNC2 task A finishes on worker 0" (some 0 : Option Nat)
              resultA.endLane
            match resultA.outcome with
            | some (.ok response) => do
                reporter.checkEq "ASYNC2 task A status is 200" 200 response.status.code
                reporter.checkEq "ASYNC2 task A body is hold-a" "hold-a"
                  (textOf response.body)
            | some (.error error) =>
                reporter.fail "ASYNC2 task A buffered /hold-a" (reprStr error)
            | none => reporter.fail "ASYNC2 task A buffered /hold-a" "no outcome"
          match ← awaitCellValue reporter "ASYNC2 task B result" taskB.cell with
          | none => pure ()
          | some resultB => do
            reporter.checkEq "ASYNC2 task B starts on worker 0" (some 0 : Option Nat)
              resultB.startLane
            reporter.checkEq "ASYNC2 task B finishes on worker 0" (some 0 : Option Nat)
              resultB.endLane
            match resultB.outcome with
            | some (.ok response) => do
                reporter.checkEq "ASYNC2 task B status is 200" 200 response.status.code
                reporter.checkEq "ASYNC2 task B body is hold-b" "hold-b"
                  (textOf response.body)
            | some (.error error) =>
                reporter.fail "ASYNC2 task B buffered /hold-b" (reprStr error)
            | none => reporter.fail "ASYNC2 task B buffered /hold-b" "no outcome"
      closeAsync reporter "ASYNC2 close" transport

/-! ## ASYNC3 -/

private def checkAsync3 (reporter : Reporter) (executable : String) : IO Unit := do
  let executor ← freshExecutor 2
  withPeerWithArgs reporter "ASYNC3 h2c peer" executable #["hold-two"] fun peer =>
    withCarriers executor do
      let config : Async.Config := { protocol := .http2, retainBody := false }
      match ← createAsync reporter "ASYNC3" executor config with
      | none => pure ()
      | some transport => do
        let specs : List (Nat × String) :=
          [(0, "/s0a"), (0, "/s0b"), (1, "/s1a"), (1, "/s1b")]
        let mut tasks : Array (Nat × LeanIn.Task.Task StreamLaneResult) := #[]
        for (worker, path) in specs do
          match ← spawnLane reporter s!"ASYNC3 task {path} placement" executor worker
              (openAndDrainTask transport (requestFor peer.port path)) with
          | none => pure ()
          | some task => tasks := tasks.push (worker, task)
        let mut events : Array H2Event := #[]
        let mut acceptCount := 0
        let mut headerCount := 0
        let mut unexpected := false
        let mut closedEarly := false
        while !unexpected && !closedEarly &&
            (acceptCount < 2 || headerCount < 4) do
          match ← nextH2Event reporter "ASYNC3 peer" peer with
          | none => unexpected := true
          | some event =>
              events := events.push event
              match event.kind with
              | "ACCEPT" => acceptCount := acceptCount + 1
              | "HEADERS" => headerCount := headerCount + 1
              | "CLOSED" => closedEarly := true
              | "PING_ACK" => do
                  reporter.fail "ASYNC3 peer event" "unexpected PING_ACK in hold-two mode"
                  unexpected := true
              | _ => do
                  reporter.fail "ASYNC3 peer event" s!"unexpected {event.kind}"
                  unexpected := true
        reporter.checkEq "ASYNC3 peer records two ACCEPT rows" 2 acceptCount
        reporter.checkEq "ASYNC3 peer records four HEADERS rows" 4 headerCount
        reporter.check "ASYNC3 peer records no protocol-failure CLOSED"
          (!closedEarly && !unexpected)
        let mut results : Array (Nat × StreamLaneResult) := #[]
        for (worker, task) in tasks do
          match ← awaitCellValue reporter "ASYNC3 task result" task.cell with
          | none => pure ()
          | some result => results := results.push (worker, result)
        reporter.checkEq "ASYNC3 four task results" 4 results.size
        let mut streamIdsSeen : Array Nat := #[]
        for (worker, result) in results do
          reporter.checkEq "ASYNC3 task starts on its placed worker lane"
            (some worker : Option Nat) result.startLane
          reporter.checkEq "ASYNC3 task finishes on its placed worker lane"
            (some worker : Option Nat) result.endLane
          match result.openError with
          | some detail => reporter.fail s!"ASYNC3 task on worker {worker} opens" detail
          | none =>
              reporter.checkEq s!"ASYNC3 task on worker {worker} head status is 200" 200
                result.headStatus
          match result.drainError with
          | some detail => reporter.fail s!"ASYNC3 task on worker {worker} drains" detail
          | none => do
              reporter.check s!"ASYNC3 task on worker {worker} terminates with none"
                result.terminated
              let body := textOf (result.data.foldl (· ++ ·) ByteArray.empty)
              if body == "stream-1-body" then
                streamIdsSeen := streamIdsSeen.push 1
              else if body == "stream-3-body" then
                streamIdsSeen := streamIdsSeen.push 3
              else
                reporter.fail s!"ASYNC3 task on worker {worker} body"
                  s!"expected stream-1-body or stream-3-body, got {reprStr body}"
        reporter.check
          "ASYNC3 body counts are two stream-1 and two stream-3"
          ((streamIdsSeen.toList.filter (fun id => id == 1)).length == 2 &&
           (streamIdsSeen.toList.filter (fun id => id == 3)).length == 2 &&
           streamIdsSeen.size == 4)
        let workersSeen := results.toList.map fun (_, result) => result.startLane
        reporter.check "ASYNC3 observed owner workers are exactly {0, 1}"
          (workersSeen.any (· == some 0) && workersSeen.any (· == some 1) &&
           workersSeen.all fun worker => worker == some 0 || worker == some 1)
        let accepts := events.filter fun event => event.kind == "ACCEPT"
        let headers := events.filter fun event => event.kind == "HEADERS"
        let acceptIds := accepts.toList.map (·.connId)
        reporter.check "ASYNC3 ACCEPT connection ids are distinct"
          (match acceptIds with
           | [first, second] => first != second
           | _ => false)
        for connId in acceptIds do
          let connHeaders := headers.toList.filter fun event => event.connId == connId
          reporter.checkEq s!"ASYNC3 connection {connId} carries two HEADERS"
            2 connHeaders.length
          let ids := connHeaders.map (·.streamId)
          reporter.check s!"ASYNC3 connection {connId} stream ids are 1 and 3"
            (ids == [1, 3] || ids == [3, 1])
        reporter.check "ASYNC3 every HEADERS binds an ACCEPT row"
          (headers.toList.all fun header => acceptIds.contains header.connId)
        closeAsync reporter "ASYNC3 close" transport

/-! ## ASYNC4 -/

private structure Async4Result where
  startLane : Option Nat := none
  endLane : Option Nat := none
  openError : Option String := none
  headStatus : Nat := 0
  drainError : Option String := none
  bodyTooLargeRefusal : Bool := false
  dataSize : Nat := 0
  body : ByteArray := ByteArray.empty
  pieceCount : Nat := 0
  allNonEmpty : Bool := true
  terminated : Bool := false
  fixedError : Option String := none
  fixedStatus : Nat := 0
  fixedBody : String := ""

private def async4Task (transport : Async) (port : Nat) :
    LeanIn.Task.Async Async4Result := do
  let startLane ← laneWorker?
  let opened ← streamingTask transport (requestFor port "/large")
  match opened with
  | .error error => do
      let endLane ← laneWorker?
      pure { startLane := startLane, endLane := endLane,
             openError := some (reprStr error), allNonEmpty := true }
  | .ok stream => do
      let headStatus := stream.response.status.code
      let drained ← drainStream transport stream {}
      match drained with
      | .error error => do
          let endLane ← laneWorker?
          let isTooLarge :=
            match error with
            | .protocol (.wire (.bodyTooLarge _)) => true
            | _ => false
          pure { startLane := startLane, endLane := endLane, headStatus := headStatus,
                 drainError := some (reprStr error), bodyTooLargeRefusal := isTooLarge,
                 allNonEmpty := true }
      | .ok result => do
          let full := result.data.foldl (· ++ ·) ByteArray.empty
          let fixed ← bufferedTask transport (requestFor port "/fixed")
          let endLane ← laneWorker?
          match fixed with
          | .error error =>
              pure { startLane := startLane, endLane := endLane, headStatus := headStatus,
                     dataSize := full.size, body := full, pieceCount := result.dataCount,
                     allNonEmpty := result.allNonEmpty, terminated := result.terminated,
                     fixedError := some (reprStr error) }
          | .ok response =>
              pure { startLane := startLane, endLane := endLane, headStatus := headStatus,
                     dataSize := full.size, body := full, pieceCount := result.dataCount,
                     allNonEmpty := result.allNonEmpty, terminated := result.terminated,
                     fixedStatus := response.status.code,
                     fixedBody := textOf response.body }

private def checkAsync4 (reporter : Reporter) (executable : String) : IO Unit := do
  let executor ← freshExecutor 1
  withPeer reporter "ASYNC4 peer" executable fun peer => withCarriers executor do
    let config : Async.Config := { maxBodyBytes := 1024, retainBody := false }
    match ← createAsync reporter "ASYNC4" executor config with
    | none => pure ()
    | some transport => do
      reporter.checkEq "ASYNC4 retainBody accessor is false" false
        (Async.retainBody transport)
      match ← runOnLane reporter "ASYNC4 task" executor 0
          (async4Task transport peer.port) with
      | none => pure ()
      | some result => do
        reporter.checkEq "ASYNC4 task starts on worker 0" (some 0 : Option Nat)
          result.startLane
        reporter.checkEq "ASYNC4 task finishes on worker 0" (some 0 : Option Nat)
          result.endLane
        match result.openError with
        | some detail => reporter.fail "ASYNC4 open /large stream" detail
        | none => do
            reporter.checkEq "ASYNC4 head status is 200" 200 result.headStatus
        match result.drainError with
        | some detail => reporter.fail "ASYNC4 drain /large" detail
        | none => do
            reporter.check "ASYNC4 at least two non-empty data pieces"
              (result.pieceCount >= 2 && result.allNonEmpty)
            reporter.checkEq "ASYNC4 concatenated body length" 65536 result.dataSize
            reporter.check
              "ASYNC4 concatenated body is byte-equal to the expected 65536 bytes"
              (result.body == largeBody)
            reporter.check "ASYNC4 stream terminates with none" result.terminated
        reporter.check "ASYNC4 drain carries no bodyTooLarge refusal"
          (!result.bodyTooLargeRefusal)
        match result.fixedError with
        | some detail => reporter.fail "ASYNC4 /fixed reuse exchange" detail
        | none => do
            reporter.checkEq "ASYNC4 /fixed reuse status is 200" 200 result.fixedStatus
            reporter.checkEq "ASYNC4 /fixed reuse body is hello" "hello"
              result.fixedBody
      closeAsync reporter "ASYNC4 close" transport
      let events ← stopAndDrainEvents reporter "ASYNC4 peer drain" peer
      let accepts := events.filter fun event => event.kind == "ACCEPT"
      let requests := events.filter fun event => event.kind == "REQUEST"
      reporter.checkEq "ASYNC4 one ACCEPT row" 1 accepts.size
      reporter.checkEq "ASYNC4 two REQUEST rows" 2 requests.size
      match accepts.toList, requests.toList with
      | [accept], [firstReq, secondReq] => do
          reporter.checkEq "ASYNC4 first request path is /large" "/large" firstReq.path
          reporter.checkEq "ASYNC4 first request ordinal is 1" 1 firstReq.ordinal
          reporter.checkEq "ASYNC4 second request path is /fixed" "/fixed" secondReq.path
          reporter.checkEq "ASYNC4 second request ordinal is 2" 2 secondReq.ordinal
          reporter.checkEq "ASYNC4 first request accept id" accept.acceptId firstReq.acceptId
          reporter.checkEq "ASYNC4 second request shares the accept id"
            accept.acceptId secondReq.acceptId
      | _, _ =>
          reporter.fail "ASYNC4 peer records"
            s!"expected one accept and two requests, got {accepts.size} and {requests.size}"

/-! ## ASYNC5 -/

private structure Async5First where
  startLane : Option Nat := none
  openError : Option String := none
  headStatus : Nat := 0
  ready : Bool := false

private structure Async5Result where
  startLane : Option Nat := none
  endLane : Option Nat := none
  openError : Option String := none
  headStatus : Nat := 0
  drainError : Option String := none
  data : Array ByteArray := #[]
  tags : Array String := #[]
  terminated : Bool := false

private def async5Task (executor : CheckExecutor) (transport : Async) (port : Nat)
    (openedCell : LeanIn.Task.Join Async5First) (gate : LeanIn.Task.Join Unit) :
    LeanIn.Task.Async Async5Result := do
  let startLane ← laneWorker?
  let opened ← streamingTask transport (requestFor port "/x")
  match opened with
  | .error error => do
      let info : Async5First :=
        { startLane := startLane, openError := some (reprStr error) }
      let _ ← LeanIn.Task.Async.ofIO
        (LeanIn.Task.Join.resolve openedCell (LeanIn.Runtime.sharedPush executor) info)
      let endLane ← laneWorker?
      pure { startLane := startLane, endLane := endLane,
             openError := some (reprStr error) }
  | .ok stream => do
      let headStatus := stream.response.status.code
      let info : Async5First :=
        { startLane := startLane, headStatus := headStatus, ready := true }
      let _ ← LeanIn.Task.Async.ofIO
        (LeanIn.Task.Join.resolve openedCell (LeanIn.Runtime.sharedPush executor) info)
      let _ ← awaitJoinCell gate
      let drained ← drainStream transport stream {}
      let endLane ← laneWorker?
      match drained with
      | .error error =>
          pure { startLane := startLane, endLane := endLane, headStatus := headStatus,
                 drainError := some (reprStr error) }
      | .ok result =>
          pure { startLane := startLane, endLane := endLane, headStatus := headStatus,
                 data := result.data, tags := result.tags,
                 terminated := result.terminated }

private def runH2CoalesceCase (reporter : Reporter) (label : String)
    (executor : CheckExecutor) (transport : Async) (peer : Peer) (coalesced : Bool) :
    IO Unit := do
  let openedCell ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Async5First))
  let gate ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  match ← spawnLane reporter s!"{label} task placement" executor 0
      (async5Task executor transport peer.port openedCell gate) with
  | none => pure ()
  | some task => do
    match ← awaitCellValue reporter s!"{label} opened" openedCell with
    | none => pure ()
    | some info => do
      reporter.checkEq s!"{label} task starts on worker 0" (some 0 : Option Nat)
        info.startLane
      match info.openError with
      | some detail => reporter.fail s!"{label} open /x stream" detail
      | none =>
          reporter.checkEq s!"{label} head status is 200" 200 info.headStatus
      let mut events : Array H2Event := #[]
      let mut sawPingAck := false
      let mut readOk := true
      while readOk && !sawPingAck do
        match ← nextH2Event reporter s!"{label} peer" peer with
        | none => readOk := false
        | some event => do
            events := events.push event
            if event.kind == "PING_ACK" then
              sawPingAck := true
            else if event.kind == "CLOSED" then
              reporter.fail s!"{label} peer event" "CLOSED before PING_ACK"
              readOk := false
      reporter.check s!"{label} peer PING_ACK observed before consumer pop"
        sawPingAck
      if info.ready then
        resolveOnLane executor 0 gate ()
      match ← awaitCellValue reporter s!"{label} task result" task.cell with
      | none => pure ()
      | some result => do
        reporter.checkEq s!"{label} task finishes on worker 0" (some 0 : Option Nat)
          result.endLane
        match result.openError with
        | some detail => reporter.fail s!"{label} task open" detail
        | none => pure ()
        match result.drainError with
        | some detail => reporter.fail s!"{label} drain /x" detail
        | none => do
            reporter.check s!"{label} stream terminates with none" result.terminated
            let data := result.data.toList
            if coalesced then do
              reporter.checkEq s!"{label} tags are one coalesced data piece"
                (["data:alphaomega"] : List String) result.tags.toList
              reporter.checkEq s!"{label} one data piece" 1 data.length
              match data with
              | [piece] => do
                  reporter.checkEq s!"{label} coalesced piece is alphaomega"
                    "alphaomega" (textOf piece)
                  reporter.checkEq s!"{label} coalesced piece length is 10" 10 piece.size
              | _ => pure ()
            else do
              reporter.checkEq s!"{label} tags are separate alpha and omega pieces"
                (["data:alpha", "data:omega"] : List String) result.tags.toList
              reporter.checkEq s!"{label} two data pieces" 2 data.length
              match data with
              | [first, second] => do
                  reporter.checkEq s!"{label} first piece is alpha" "alpha"
                    (textOf first)
                  reporter.checkEq s!"{label} second piece is omega" "omega"
                    (textOf second)
              | _ => pure ()
            let full := textOf (result.data.foldl (· ++ ·) ByteArray.empty)
            reporter.checkEq s!"{label} total body is alphaomega" "alphaomega" full
            reporter.checkEq s!"{label} total body length is 10" 10 full.length
        let accepts := events.filter fun event => event.kind == "ACCEPT"
        let headers := events.filter fun event => event.kind == "HEADERS"
        let pings := events.filter fun event => event.kind == "PING_ACK"
        reporter.checkEq s!"{label} peer records one ACCEPT" 1 accepts.size
        reporter.checkEq s!"{label} peer records one stream HEADERS" 1 headers.size
        reporter.checkEq s!"{label} peer records one PING_ACK" 1 pings.size
        match accepts.toList, headers.toList, pings.toList with
        | [accept], [header], [ping] => do
            reporter.checkEq s!"{label} HEADERS binds the accept conn id"
              accept.connId header.connId
            reporter.checkEq s!"{label} PING_ACK binds the accept conn id"
              accept.connId ping.connId
            reporter.checkEq s!"{label} stream id is 1" 1 header.streamId
        | _, _, _ =>
            reporter.fail s!"{label} peer record binding"
              "expected one accept, one stream, and one ping record"

private def checkAsync5 (reporter : Reporter) (executable : String) : IO Unit := do
  let executor ← freshExecutor 1
  withTwoPeersWithArgs reporter "ASYNC5 h2c peers" executable #["coalesce"]
      fun enabledPeer controlPeer => withCarriers executor do
    let defaultConfig : Async.Config := {}
    let coalescedConfig : Async.Config :=
      { protocol := .http2, retainBody := false, coalesceChunkSize := some 65536 }
    let controlConfig : Async.Config :=
      { protocol := .http2, retainBody := false, coalesceChunkSize := none }
    match ← createAsync reporter "ASYNC5 default" executor defaultConfig with
    | none => pure ()
    | some defaultTransport =>
      match ← createAsync reporter "ASYNC5 configured" executor coalescedConfig with
      | none => closeAsync reporter "ASYNC5 default close" defaultTransport
      | some coalescedTransport =>
        match ← createAsync reporter "ASYNC5 control" executor controlConfig with
        | none => do
            closeAsync reporter "ASYNC5 configured close" coalescedTransport
            closeAsync reporter "ASYNC5 default close" defaultTransport
        | some controlTransport => do
            reporter.checkEq "ASYNC5 default accessor coalesceChunkSize is none"
              (none : Option Nat) (Async.coalesceChunkSize defaultTransport)
            reporter.checkEq
              "ASYNC5 configured accessor coalesceChunkSize is some 65536"
              (some 65536 : Option Nat) (Async.coalesceChunkSize coalescedTransport)
            reporter.checkEq "ASYNC5 control accessor coalesceChunkSize is none"
              (none : Option Nat) (Async.coalesceChunkSize controlTransport)
            runH2CoalesceCase reporter "ASYNC5 enabled" executor coalescedTransport
              enabledPeer true
            runH2CoalesceCase reporter "ASYNC5 control" executor controlTransport
              controlPeer false
            closeAsync reporter "ASYNC5 configured close" coalescedTransport
            closeAsync reporter "ASYNC5 control close" controlTransport
            closeAsync reporter "ASYNC5 default close" defaultTransport

/-! ## ASYNC6 -/

private def checkAsync6 (reporter : Reporter) (executable : String) : IO Unit := do
  let executor ← freshExecutor 2
  withTwoPeers reporter "ASYNC6 peers" executable fun peerA peerB => withCarriers executor do
    let config : Async.Config := { protocol := .http1 }
    match ← createAsync reporter "ASYNC6 transport A" executor config with
    | none => pure ()
    | some transportA =>
      match ← createAsync reporter "ASYNC6 transport B" executor config with
      | none => closeAsync reporter "ASYNC6 A close" transportA
      | some transportB => do
        match ← runBufferedOnLane reporter "ASYNC6 A initial" executor 0 transportA
            (requestFor peerA.port "/fixed") with
        | none => pure ()
        | some result => do
          reporter.checkEq "ASYNC6 A initial task starts on worker 0"
            (some 0 : Option Nat) result.startLane
          match result.outcome with
          | some (.ok response) => do
              reporter.checkEq "ASYNC6 A initial status is 200" 200 response.status.code
              reporter.checkEq "ASYNC6 A initial body is hello" "hello"
                (textOf response.body)
          | some (.error error) =>
              reporter.fail "ASYNC6 A initial buffered /fixed" (reprStr error)
          | none => reporter.fail "ASYNC6 A initial buffered /fixed" "no outcome"
        match ← acceptAndRequest reporter "ASYNC6 A" peerA with
        | none => pure ()
        | some (acceptId, request) => do
            reporter.checkEq "ASYNC6 A request accept id" acceptId request.acceptId
            reporter.checkEq "ASYNC6 A request ordinal is 1" 1 request.ordinal
            reporter.checkEq "ASYNC6 A request path is /fixed" "/fixed" request.path
            expectCloseNone reporter "ASYNC6 A first unpinned close returns none" transportA
            expectCloseNone reporter "ASYNC6 A second unpinned close returns none" transportA
            match ← expectClosed reporter "ASYNC6 A peer observes CLOSED" peerA with
            | none => pure ()
            | some closedId =>
                reporter.checkEq "ASYNC6 A CLOSED names the idle accept" acceptId closedId
            match ← runBufferedOnLane reporter "ASYNC6 A post-close" executor 0 transportA
                (requestFor peerA.port "/fixed") with
            | none => pure ()
            | some closedResult => do
              reporter.checkEq "ASYNC6 A post-close task starts on worker 0"
                (some 0 : Option Nat) closedResult.startLane
              match closedResult.outcome with
              | some (.error (.failed detail)) =>
                  reporter.check "ASYNC6 A post-close refusal is bounded closing/closed"
                    (detail == "the client is closed" || detail == "the client is closing")
                  reporter.check "ASYNC6 A post-close detail does not leak the path"
                    (!hasSubstring detail "/fixed")
              | some (.error other) =>
                  reporter.fail "ASYNC6 A post-close buffered /fixed"
                    s!"expected .failed closing/closed, got {reprStr other}"
              | some (.ok response) =>
                  reporter.fail "ASYNC6 A post-close buffered /fixed"
                    s!"expected a typed refusal, got status {response.status.code}"
              | none => reporter.fail "ASYNC6 A post-close buffered /fixed" "no outcome"
            match ← runOnLane reporter "ASYNC6 A trivial lane task" executor 0
                laneWorker? with
            | some (some 0) =>
                reporter.pass "ASYNC6 trivial task on lane 0 completes after close"
            | some other =>
                reporter.fail "ASYNC6 trivial task on lane 0 completes after close"
                  s!"expected worker 0, got {reprStr other}"
            | none =>
                reporter.fail "ASYNC6 trivial task on lane 0 completes after close"
                  "the task did not settle"
            let leftover ← stopAndDrainEvents reporter "ASYNC6 A peer drain" peerA
            let newEvents := leftover.filter fun event =>
              event.kind == "ACCEPT" || event.kind == "REQUEST"
            reporter.checkEq
              "ASYNC6 A closed transport opens no new accept or request" 0
              newEvents.size
        match ← runOnLane reporter "ASYNC6 B on-lane close" executor 0
            (LeanIn.Task.Async.ofIO (Async.close transportB)) with
        | none => pure ()
        | some closeOutcome =>
            match closeOutcome with
            | some (TransportLeanin.Client.Error.busy detail) =>
                reporter.check "ASYNC6 B on-lane close returns typed busy with detail"
                  (!detail.isEmpty)
            | some other =>
                reporter.fail "ASYNC6 B on-lane close returns typed busy"
                  s!"expected .busy, got {reprStr other}"
            | none =>
                reporter.fail "ASYNC6 B on-lane close returns typed busy"
                  "expected .busy, got none"
        match ← runBufferedOnLane reporter "ASYNC6 B later" executor 0 transportB
            (requestFor peerB.port "/fixed") with
        | none => pure ()
        | some resultB => do
          reporter.checkEq "ASYNC6 B later task starts on worker 0"
            (some 0 : Option Nat) resultB.startLane
          match resultB.outcome with
          | some (.ok response) => do
              reporter.checkEq "ASYNC6 B later buffered status is 200" 200
                response.status.code
              reporter.checkEq "ASYNC6 B later buffered body is hello" "hello"
                (textOf response.body)
          | some (.error error) =>
              reporter.fail "ASYNC6 B later buffered /fixed" (reprStr error)
          | none => reporter.fail "ASYNC6 B later buffered /fixed" "no outcome"
        match ← acceptAndRequest reporter "ASYNC6 B" peerB with
        | none => pure ()
        | some (acceptB, requestB) => do
            reporter.checkEq "ASYNC6 B request accept id" acceptB requestB.acceptId
            reporter.checkEq "ASYNC6 B request ordinal is 1" 1 requestB.ordinal
            reporter.checkEq "ASYNC6 B request path is /fixed" "/fixed" requestB.path
            expectCloseNone reporter "ASYNC6 B final unpinned close returns none" transportB
            match ← expectClosed reporter "ASYNC6 B peer observes CLOSED" peerB with
            | none => pure ()
            | some closedId =>
                reporter.checkEq "ASYNC6 B CLOSED names the accept" acceptB closedId

/-! ## ASYNC7 -/

private structure Async7Open where
  startLane : Option Nat := none
  error : Option String := none
  headStatus : Nat := 0
  firstError : Option String := none
  firstPiece : String := ""
  stream? : Option (Blob.Stream AsyncM) := none
  ready : Bool := false

private structure Async7Result where
  startLane : Option Nat := none
  endLane : Option Nat := none
  openError : Option String := none
  headStatus : Nat := 0
  firstError : Option String := none
  firstPiece : String := ""
  drainError : Option String := none
  remainingData : String := ""
  trailers : Array (Array TrailerPair) := #[]
  tags : Array String := #[]
  terminated : Bool := false
  closeError : Option String := none

private structure Async7Lane1Result where
  nextOutcome : Option (Except TransportError (Option Http.StreamPiece)) := none
  closeOutcome : Option (Except TransportError Unit) := none

private def async7OpenTask (executor : CheckExecutor) (transport : Async) (port : Nat)
    (openedCell : LeanIn.Task.Join Async7Open) (gate : LeanIn.Task.Join Unit) :
    LeanIn.Task.Async Async7Result := do
  let startLane ← laneWorker?
  let opened ← streamingTask transport (requestFor port "/streamed")
  match opened with
  | .error error => do
      let message := reprStr error
      let info : Async7Open := { startLane := startLane, error := some message }
      let _ ← LeanIn.Task.Async.ofIO
        (LeanIn.Task.Join.resolve openedCell (LeanIn.Runtime.sharedPush executor) info)
      let endLane ← laneWorker?
      pure { startLane := startLane, endLane := endLane, openError := some message }
  | .ok stream => do
      let headStatus := stream.response.status.code
      let first ← nextTask transport stream
      match first with
      | .error error => do
          let message := reprStr error
          let info : Async7Open :=
            { startLane := startLane, headStatus := headStatus, firstError := some message }
          let _ ← LeanIn.Task.Async.ofIO
            (LeanIn.Task.Join.resolve openedCell (LeanIn.Runtime.sharedPush executor) info)
          let endLane ← laneWorker?
          pure { startLane := startLane, endLane := endLane, headStatus := headStatus,
                 firstError := some message }
      | .ok none => do
          let message := "the streamed exchange ended before any data piece"
          let info : Async7Open :=
            { startLane := startLane, headStatus := headStatus, firstError := some message }
          let _ ← LeanIn.Task.Async.ofIO
            (LeanIn.Task.Join.resolve openedCell (LeanIn.Runtime.sharedPush executor) info)
          let endLane ← laneWorker?
          pure { startLane := startLane, endLane := endLane, headStatus := headStatus,
                 firstError := some message }
      | .ok (some (.trailers _)) => do
          let message := "the streamed exchange delivered trailers before any data piece"
          let info : Async7Open :=
            { startLane := startLane, headStatus := headStatus, firstError := some message }
          let _ ← LeanIn.Task.Async.ofIO
            (LeanIn.Task.Join.resolve openedCell (LeanIn.Runtime.sharedPush executor) info)
          let endLane ← laneWorker?
          pure { startLane := startLane, endLane := endLane, headStatus := headStatus,
                 firstError := some message }
      | .ok (some (.data bytes)) => do
          let firstPiece := textOf bytes
          let info : Async7Open :=
            { startLane := startLane, headStatus := headStatus,
              firstPiece := firstPiece, stream? := some stream, ready := true }
          let _ ← LeanIn.Task.Async.ofIO
            (LeanIn.Task.Join.resolve openedCell (LeanIn.Runtime.sharedPush executor) info)
          let _ ← awaitJoinCell gate
          let drained ← drainStream transport stream {}
          let closed ← closeTask transport stream
          let endLane ← laneWorker?
          let closeError? : Option String :=
            match closed with
            | .error closeError => some (reprStr closeError)
            | .ok () => none
          match drained with
          | .error error =>
              pure { startLane := startLane, endLane := endLane, headStatus := headStatus,
                     firstPiece := firstPiece, drainError := some (reprStr error),
                     closeError := closeError? }
          | .ok result =>
              pure { startLane := startLane, endLane := endLane, headStatus := headStatus,
                     firstPiece := firstPiece,
                     remainingData := textOf (result.data.foldl (· ++ ·) ByteArray.empty),
                     trailers := result.trailers, tags := result.tags,
                     terminated := result.terminated, closeError := closeError? }

private def async7Lane1Task (transport : Async) (stream : Blob.Stream AsyncM) :
    LeanIn.Task.Async Async7Lane1Result := do
  let next ← nextTask transport stream
  let closed ← closeTask transport stream
  pure { nextOutcome := some next, closeOutcome := some closed }

private def checkAsync7 (reporter : Reporter) (executable : String) : IO Unit := do
  let executor ← freshExecutor 2
  withPeer reporter "ASYNC7 peer" executable fun peer => withCarriers executor do
    let config : Async.Config := { protocol := .http1 }
    match ← createAsync reporter "ASYNC7" executor config with
    | none => pure ()
    | some transport => do
      let openedCell ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Async7Open))
      let gate ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
      match ← spawnLane reporter "ASYNC7 opening task placement" executor 0
          (async7OpenTask executor transport peer.port openedCell gate) with
      | none => pure ()
      | some openingTask => do
        match ← awaitCellValue reporter "ASYNC7 opened" openedCell with
        | none => pure ()
        | some openedInfo => do
          reporter.checkEq "ASYNC7 opening task starts on worker 0"
            (some 0 : Option Nat) openedInfo.startLane
          match openedInfo.error with
          | some detail => reporter.fail "ASYNC7 open /streamed stream" detail
          | none =>
            reporter.checkEq "ASYNC7 stream head status is 200" 200 openedInfo.headStatus
          match openedInfo.firstError with
          | some detail => reporter.fail "ASYNC7 first data piece before NEXT" detail
          | none =>
            reporter.checkEq "ASYNC7 first piece before NEXT is hello" "hello"
              openedInfo.firstPiece
          match openedInfo.stream? with
          | none => pure ()
          | some stream => do
            reporter.check "ASYNC7 opening task has a live stream handle"
              openedInfo.ready
            match ← runOnLane reporter "ASYNC7 lane-1 task" executor 1
                (async7Lane1Task transport stream) with
            | none => pure ()
            | some lane1 => do
              match lane1.nextOutcome with
              | some (.error (.failed detail)) =>
                  reporter.checkEq
                    "ASYNC7 lane-1 next is typed failed wrong-worker refusal"
                    "the stream operation ran on a different worker lane than its owner"
                    detail
              | some (.error other) =>
                  reporter.fail "ASYNC7 lane-1 next refusal"
                    s!"expected .failed wrong-worker, got {reprStr other}"
              | some (.ok _) =>
                  reporter.fail "ASYNC7 lane-1 next refusal"
                    "expected a typed error, got an ok piece outcome"
              | none => reporter.fail "ASYNC7 lane-1 next refusal" "no outcome"
              match lane1.closeOutcome with
              | some (.error (.failed detail)) =>
                  reporter.checkEq
                    "ASYNC7 lane-1 close raises typed failed wrong-worker refusal"
                    "the stream operation ran on a different worker lane than its owner"
                    detail
              | some (.error other) =>
                  reporter.fail "ASYNC7 lane-1 close refusal"
                    s!"expected .failed wrong-worker, got {reprStr other}"
              | some (.ok ()) =>
                  reporter.fail "ASYNC7 lane-1 close refusal"
                    "expected a typed effect error, got ok"
              | none => reporter.fail "ASYNC7 lane-1 close refusal" "no outcome"
            writeControlLine peer "NEXT"
            if openedInfo.ready then
              resolveOnLane executor 0 gate ()
            match ← awaitCellValue reporter "ASYNC7 opening task result"
                openingTask.cell with
            | none => pure ()
            | some result => do
              reporter.checkEq "ASYNC7 opening task finishes on worker 0"
                (some 0 : Option Nat) result.endLane
              match result.drainError with
              | some detail => reporter.fail "ASYNC7 lane-0 drain after NEXT" detail
              | none => do
                reporter.checkEq "ASYNC7 lane-0 remaining data is space-world" " world"
                  result.remainingData
                let trailerFields := result.trailers.toList.flatMap (·.toList)
                reporter.checkEq "ASYNC7 trailer fields are X-Trailer=yes"
                  [({ name := "X-Trailer", value := "yes" } : TrailerPair)]
                  trailerFields
                reporter.check "ASYNC7 trailer arrives after remaining data"
                  (match result.tags.back? with
                   | some tag => tag == "trailers:X-Trailer=yes"
                   | none => false)
                reporter.check "ASYNC7 stream terminates with none" result.terminated
              match result.closeError with
              | some detail =>
                  reporter.fail "ASYNC7 lane-0 close returns ok" detail
              | none =>
                  reporter.pass "ASYNC7 lane-0 close returns ok"
      expectCloseNone reporter "ASYNC7 close returns none" transport
      let events ← stopAndDrainEvents reporter "ASYNC7 peer drain" peer
      let accepts := events.filter fun event => event.kind == "ACCEPT"
      let requests := events.filter fun event => event.kind == "REQUEST"
      reporter.checkEq "ASYNC7 peer records one request" 1 requests.size
      match accepts.toList, requests.toList with
      | [accept], [request] => do
          reporter.checkEq "ASYNC7 request accept id" accept.acceptId request.acceptId
          reporter.checkEq "ASYNC7 request ordinal is 1" 1 request.ordinal
          reporter.checkEq "ASYNC7 request path is /streamed" "/streamed" request.path
      | _, _ =>
          reporter.fail "ASYNC7 peer records"
            s!"expected one accept and one request, got {accepts.size} and {requests.size}"

/-! ## ASYNC8 -/

private structure Async8First where
  startLane : Option Nat := none
  tidBefore : Option UInt64 := none
  tidAfterBuffered : Option UInt64 := none
  tidAfterOpen : Option UInt64 := none
  tidAfterFirstNext : Option UInt64 := none
  bufferedError : Option String := none
  bufferedStatus : Nat := 0
  bufferedBody : String := ""
  openError : Option String := none
  headStatus : Nat := 0
  firstError : Option String := none
  firstPiece : String := ""
  firstIsData : Bool := false
  ready : Bool := false

private structure Async8Opened where
  info : Async8First := {}
  stream? : Option (Blob.Stream AsyncM) := none

private structure Async8Result where
  first : Async8First := {}
  endLane : Option Nat := none
  tidAfterDrain : Option UInt64 := none
  tidAfterStreamClose : Option UInt64 := none
  drainError : Option String := none
  closeError : Option String := none
  remainingData : String := ""
  trailers : Array (Array TrailerPair) := #[]
  tags : Array String := #[]
  terminated : Bool := false

private def trivialTidTask : LeanIn.Task.Async UInt64 :=
  LeanIn.Task.Async.ofIO (IO.getTID : IO UInt64)

private def carrierTidMatches (carrierTids : List UInt64) (expected actual : Option UInt64) :
    Bool :=
  actual == expected &&
    (match actual with
     | some tid => carrierTids.contains tid
     | none => false)

private def async8Open (transport : Async) (port : Nat) :
    LeanIn.Task.Async Async8Opened := do
  let startLane ← laneWorker?
  let tidBefore ← LeanIn.Task.Async.ofIO (IO.getTID : IO UInt64)
  let base : Async8First := { startLane := startLane, tidBefore := some tidBefore }
  let fixed ← bufferedTask transport (requestFor port "/fixed")
  let tidAfterBuffered ← LeanIn.Task.Async.ofIO (IO.getTID : IO UInt64)
  let afterBuffered := { base with tidAfterBuffered := some tidAfterBuffered }
  match fixed with
  | .error error =>
      pure { info := { afterBuffered with bufferedError := some (reprStr error) } }
  | .ok response => do
      let afterFixed := { afterBuffered with
        bufferedStatus := response.status.code,
        bufferedBody := textOf response.body }
      let opened ← streamingTask transport (requestFor port "/streamed")
      let tidAfterOpen ← LeanIn.Task.Async.ofIO (IO.getTID : IO UInt64)
      let afterOpen := { afterFixed with tidAfterOpen := some tidAfterOpen }
      match opened with
      | .error error =>
          pure { info := { afterOpen with openError := some (reprStr error) } }
      | .ok stream => do
          let headStatus := stream.response.status.code
          let first ← nextTask transport stream
          let tidAfterFirstNext ← LeanIn.Task.Async.ofIO (IO.getTID : IO UInt64)
          let afterFirst := { afterOpen with
            tidAfterFirstNext := some tidAfterFirstNext,
            headStatus := headStatus }
          match first with
          | .error error =>
              pure { info := { afterFirst with firstError := some (reprStr error) } }
          | .ok none =>
              pure { info := { afterFirst with
                firstError := some "the streamed exchange ended before any data piece" } }
          | .ok (some (.trailers _)) =>
              pure { info := { afterFirst with
                firstError := some "the streamed exchange delivered trailers before any data piece" } }
          | .ok (some (.data bytes)) =>
              let readyInfo := { afterFirst with
                firstPiece := textOf bytes,
                firstIsData := true,
                ready := true }
              pure { info := readyInfo, stream? := some stream }

private def async8Task (executor : CheckExecutor) (transport : Async) (port : Nat)
    (firstReady : LeanIn.Task.Join Async8First) (gate : LeanIn.Task.Join Unit) :
    LeanIn.Task.Async Async8Result := do
  let opened ← async8Open transport port
  let _ ← LeanIn.Task.Async.ofIO
    (LeanIn.Task.Join.resolve firstReady (LeanIn.Runtime.sharedPush executor) opened.info)
  match opened.stream? with
  | none => do
      let endLane ← laneWorker?
      pure { first := opened.info, endLane := endLane }
  | some stream =>
      if opened.info.ready then do
        let _ ← awaitJoinCell gate
        let drained ← drainStream transport stream {}
        let tidAfterDrain ← LeanIn.Task.Async.ofIO (IO.getTID : IO UInt64)
        let closed ← closeTask transport stream
        let tidAfterStreamClose ← LeanIn.Task.Async.ofIO (IO.getTID : IO UInt64)
        let endLane ← laneWorker?
        let closeError? : Option String :=
          match closed with
          | .error error => some (reprStr error)
          | .ok () => none
        match drained with
        | .error error =>
            pure { first := opened.info, endLane := endLane,
                   tidAfterDrain := some tidAfterDrain,
                   tidAfterStreamClose := some tidAfterStreamClose,
                   drainError := some (reprStr error), closeError := closeError? }
        | .ok result =>
            pure { first := opened.info, endLane := endLane,
                   tidAfterDrain := some tidAfterDrain,
                   tidAfterStreamClose := some tidAfterStreamClose,
                   closeError := closeError?,
                   remainingData := textOf (result.data.foldl (· ++ ·) ByteArray.empty),
                   trailers := result.trailers, tags := result.tags,
                   terminated := result.terminated }
      else do
        let endLane ← laneWorker?
        pure { first := opened.info, endLane := endLane }

private def checkAsync8 (reporter : Reporter) (executable : String) : IO Unit := do
  let executor ← freshExecutor 2
  withPeer reporter "ASYNC8 peer" executable fun peer => do
    let carriers ← LeanIn.Runtime.startCarriersFrom executor 0 2
    try
      match ← runOnLane reporter "ASYNC8 carrier control task 0" executor 0 trivialTidTask with
      | none => reporter.fail "ASYNC8 carrier control task 0" "no TID reported"
      | some tid0 => do
        match ← runOnLane reporter "ASYNC8 carrier control task 1" executor 1 trivialTidTask with
        | none => reporter.fail "ASYNC8 carrier control task 1" "no TID reported"
        | some tid1 => do
          let carrierTids ← LeanIn.Runtime.Carriers.tids carriers
          let carriersFinished ← LeanIn.Runtime.Carriers.anyFinished carriers
          reporter.checkEq "ASYNC8 two carrier TIDs recorded" 2 carrierTids.length
          reporter.check "ASYNC8 carrier TIDs are distinct"
            (match carrierTids with
             | [first, second] => first != second
             | _ => false)
          reporter.check "ASYNC8 worker 0 control TID is a carrier TID"
            (carrierTids.contains tid0)
          reporter.check "ASYNC8 worker 1 control TID is a carrier TID"
            (carrierTids.contains tid1)
          reporter.check "ASYNC8 trivial lane tasks observe distinct TIDs" (tid0 != tid1)
          reporter.check "ASYNC8 no carrier finished after the control tasks"
            (!carriersFinished)
          let controlTask ← IO.asTask (IO.getTID : IO UInt64) _root_.Task.Priority.dedicated
          match ← IO.wait controlTask with
          | .error error =>
              reporter.fail "ASYNC8 foreign dedicated control thread" (toString error)
          | .ok controlTid => do
            reporter.check "ASYNC8 foreign dedicated task TID is not a carrier TID"
              (!carrierTids.contains controlTid)
            let config : Async.Config := { protocol := .http1 }
            match ← createAsync reporter "ASYNC8" executor config with
            | none => pure ()
            | some transport => do
              let tidsAfterCreate ← LeanIn.Runtime.Carriers.tids carriers
              let finishedAfterCreate ← LeanIn.Runtime.Carriers.anyFinished carriers
              reporter.checkEq "ASYNC8 carrier TIDs unchanged after Async.create"
                carrierTids tidsAfterCreate
              reporter.checkEq "ASYNC8 anyFinished false after Async.create" false
                finishedAfterCreate
              let firstReady ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Async8First))
              let gate ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
              match ← spawnLane reporter "ASYNC8 task placement" executor 0
                  (async8Task executor transport peer.port firstReady gate) with
              | none => pure ()
              | some task => do
                match ← awaitCellValue reporter "ASYNC8 first ready" firstReady with
                | none => pure ()
                | some info => do
                  if info.ready then do
                    writeControlLine peer "NEXT"
                    resolveOnLane executor 0 gate ()
                  match ← awaitCellValue reporter "ASYNC8 task result" task.cell with
                  | none => pure ()
                  | some result => do
                    let tidsAfterOps ← LeanIn.Runtime.Carriers.tids carriers
                    let finishedAfterOps ← LeanIn.Runtime.Carriers.anyFinished carriers
                    reporter.checkEq
                      "ASYNC8 carrier TIDs unchanged after the lane operations"
                      carrierTids tidsAfterOps
                    reporter.checkEq "ASYNC8 anyFinished false after the lane operations"
                      false finishedAfterOps
                    expectCloseNone reporter "ASYNC8 close returns none" transport
                    let tidsAfterClose ← LeanIn.Runtime.Carriers.tids carriers
                    let finishedAfterClose ← LeanIn.Runtime.Carriers.anyFinished carriers
                    reporter.checkEq "ASYNC8 carrier TIDs unchanged after Async.close"
                      carrierTids tidsAfterClose
                    reporter.checkEq "ASYNC8 anyFinished false after Async.close" false
                      finishedAfterClose
                    match ← runOnLane reporter "ASYNC8 after-close task" executor 0
                        trivialTidTask with
                    | none => reporter.fail "ASYNC8 after-close task" "no TID reported"
                    | some tidAfterCloseTask => do
                      reporter.check "ASYNC8 after-close task TID is a carrier TID"
                        (carrierTids.contains tidAfterCloseTask)
                      let finishedAfterTask ← LeanIn.Runtime.Carriers.anyFinished carriers
                      reporter.checkEq "ASYNC8 anyFinished false after after-close task"
                        false finishedAfterTask
                    reporter.checkEq "ASYNC8 task starts on worker 0"
                      (some 0 : Option Nat) info.startLane
                    reporter.checkEq "ASYNC8 task finishes on worker 0"
                      (some 0 : Option Nat) result.endLane
                    reporter.check "ASYNC8 tidBefore is a carrier TID"
                      (match info.tidBefore with
                       | some tid => carrierTids.contains tid
                       | none => false)
                    reporter.check "ASYNC8 buffered step runs on the caller carrier thread"
                      (carrierTidMatches carrierTids info.tidBefore info.tidAfterBuffered)
                    reporter.check "ASYNC8 stream open step runs on the caller carrier thread"
                      (carrierTidMatches carrierTids info.tidBefore info.tidAfterOpen)
                    reporter.check "ASYNC8 first next step runs on the caller carrier thread"
                      (carrierTidMatches carrierTids info.tidBefore info.tidAfterFirstNext)
                    reporter.check "ASYNC8 drain step runs on the caller carrier thread"
                      (carrierTidMatches carrierTids info.tidBefore result.tidAfterDrain)
                    reporter.check "ASYNC8 stream close step runs on the caller carrier thread"
                      (carrierTidMatches carrierTids info.tidBefore result.tidAfterStreamClose)
                    match info.bufferedError with
                    | some detail => reporter.fail "ASYNC8 buffered /fixed exchange" detail
                    | none => do
                      reporter.checkEq "ASYNC8 buffered status is 200" 200 info.bufferedStatus
                      reporter.checkEq "ASYNC8 buffered body is hello" "hello"
                        info.bufferedBody
                    match info.openError with
                    | some detail => reporter.fail "ASYNC8 streaming /streamed open" detail
                    | none => do
                      reporter.checkEq "ASYNC8 stream head status is 200" 200
                        info.headStatus
                    match info.firstError with
                    | some detail => reporter.fail "ASYNC8 first data piece" detail
                    | none => do
                      reporter.check "ASYNC8 first piece is a data piece" info.firstIsData
                      reporter.checkEq "ASYNC8 first streamed piece is hello" "hello"
                        info.firstPiece
                    match result.drainError with
                    | some detail => reporter.fail "ASYNC8 streamed drain" detail
                    | none => do
                      reporter.checkEq "ASYNC8 streamed body is hello world" "hello world"
                        (info.firstPiece ++ result.remainingData)
                      reporter.checkEq "ASYNC8 exactly one trailer section" 1
                        result.trailers.size
                      let trailerFields := result.trailers.toList.flatMap (·.toList)
                      reporter.checkEq "ASYNC8 trailer fields are X-Trailer=yes"
                        [({ name := "X-Trailer", value := "yes" } : TrailerPair)]
                        trailerFields
                      reporter.check "ASYNC8 trailer arrives after the remaining data"
                        (match result.tags.back? with
                         | some tag => tag == "trailers:X-Trailer=yes"
                         | none => false)
                      reporter.check "ASYNC8 streamed exchange terminates with none"
                        result.terminated
                    match result.closeError with
                    | some detail => reporter.fail "ASYNC8 stream close returns ok" detail
                    | none => reporter.pass "ASYNC8 stream close returns ok"
                    let events ← stopAndDrainEvents reporter "ASYNC8 peer drain" peer
                    let accepts := events.filter fun event => event.kind == "ACCEPT"
                    let requests := events.filter fun event => event.kind == "REQUEST"
                    reporter.checkEq "ASYNC8 peer records two requests" 2 requests.size
                    match requests.toList with
                    | [firstReq, secondReq] => do
                      reporter.checkEq "ASYNC8 first request path is /fixed" "/fixed"
                        firstReq.path
                      reporter.checkEq "ASYNC8 first request ordinal is 1" 1 firstReq.ordinal
                      reporter.checkEq "ASYNC8 second request path is /streamed" "/streamed"
                        secondReq.path
                      let expectedSecondOrdinal :=
                        if secondReq.acceptId == firstReq.acceptId then 2 else 1
                      reporter.checkEq "ASYNC8 second request ordinal matches accept reuse"
                        expectedSecondOrdinal secondReq.ordinal
                      reporter.check "ASYNC8 first request binds an ACCEPT row"
                        (accepts.toList.any fun accept =>
                          accept.acceptId == firstReq.acceptId)
                      reporter.check "ASYNC8 second request binds an ACCEPT row"
                        (accepts.toList.any fun accept =>
                          accept.acceptId == secondReq.acceptId)
                    | _ =>
                      reporter.fail "ASYNC8 request records"
                        s!"expected two requests, got {requests.size}"
    finally
      try LeanIn.Runtime.Carriers.stop carriers catch _ => pure ()
      try LeanIn.Runtime.Carriers.join carriers catch _ => pure ()

/-! ## ASYNC9 -/

private def async9Task (transport : Async) (port : Nat) :
    LeanIn.Task.Async (Except TransportError Http.Response × Except TransportError Http.Response) := do
  let large ← bufferedTask transport (requestFor port "/large")
  let ftpRequest : Http.Request :=
    { method := .get
      url := { scheme := "ftp", host := "127.0.0.1", port := some port, path := "/fixed" } }
  let ftp ← bufferedTask transport ftpRequest
  pure (large, ftp)

private def checkAsync9 (reporter : Reporter) (executable : String) : IO Unit := do
  let executor ← freshExecutor 1
  withPeer reporter "ASYNC9 peer" executable fun peer => withCarriers executor do
    let config : Async.Config := { maxBodyBytes := 1024, protocol := .http1 }
    match ← createAsync reporter "ASYNC9" executor config with
    | none => pure ()
    | some transport => do
      match ← runOnLane reporter "ASYNC9 task" executor 0
          (async9Task transport peer.port) with
      | none => pure ()
      | some (large, ftp) => do
        match large with
        | .error (.protocol (.wire (.bodyTooLarge 1024))) =>
            reporter.pass
              "ASYNC9 buffered /large yields typed bodyTooLarge 1024 protocol refusal"
        | .error other =>
            reporter.fail "ASYNC9 buffered /large refusal"
              s!"expected .protocol (.wire (.bodyTooLarge 1024)), got {reprStr other}"
        | .ok response =>
            reporter.fail "ASYNC9 buffered /large refusal"
              s!"expected a typed refusal, got a response with status {response.status.code}"
        match ftp with
        | .error (.unsupported detail) => do
            reporter.check "ASYNC9 ftp URL yields unsupported detail naming canonical origin"
              (detail == "the request URL has no canonical http or https origin")
            reporter.check "ASYNC9 ftp detail does not interpolate host or path"
              (!hasSubstring detail "127.0.0.1" && !hasSubstring detail "/fixed" &&
               !hasSubstring detail "ftp")
        | .error other =>
            reporter.fail "ASYNC9 ftp URL refusal"
              s!"expected .unsupported, got {reprStr other}"
        | .ok response =>
            reporter.fail "ASYNC9 ftp URL refusal"
              s!"expected a typed refusal, got a response with status {response.status.code}"
      closeAsync reporter "ASYNC9 close" transport
      let events ← stopAndDrainEvents reporter "ASYNC9 peer drain" peer
      let requests := events.filter fun event => event.kind == "REQUEST"
      reporter.checkEq "ASYNC9 peer records only the /large request" 1 requests.size
      match requests.toList with
      | [request] => do
          reporter.checkEq "ASYNC9 /large request path" "/large" request.path
          reporter.checkEq "ASYNC9 /large request ordinal is 1" 1 request.ordinal
          reporter.check "ASYNC9 no request path is /fixed"
            (request.path != "/fixed")
      | _ =>
          reporter.fail "ASYNC9 peer request records"
            s!"expected one request, got {requests.size}"

/-! ## ASYNC10 -/

private structure Async10First where
  startLane : Option Nat := none
  tidBefore : Option UInt64 := none
  tidAfterBuffered : Option UInt64 := none
  tidAfterOpen : Option UInt64 := none
  tidAfterFirstNext : Option UInt64 := none
  bufferedError : Option String := none
  bufferedStatus : Nat := 0
  bufferedBody : String := ""
  openError : Option String := none
  headStatus : Nat := 0
  firstError : Option String := none
  firstPiece : String := ""
  firstIsData : Bool := false
  ready : Bool := false

private structure Async10Opened where
  info : Async10First := {}
  stream? : Option (Blob.Stream AsyncM) := none

private structure Async10Lane0Result where
  first : Async10First := {}
  endLane : Option Nat := none
  tidAfterDrain : Option UInt64 := none
  tidAfterStreamClose : Option UInt64 := none
  drainError : Option String := none
  closeError : Option String := none
  remainingData : String := ""
  trailers : Array (Array TrailerPair) := #[]
  tags : Array String := #[]
  terminated : Bool := false

private structure Async10RestResult where
  startLane : Option Nat := none
  endLane : Option Nat := none
  tidBeforeRest : Option UInt64 := none
  tidAfterRest : Option UInt64 := none
  requestError : Option String := none
  outcomeError : Option String := none
  status : Nat := 0
  contentType : Option String := none
  bodyText : String := ""
  jsonId : Option Nat := none
  jsonOk : Option Bool := none
  jsonError : Option String := none

private def async10Open (transport : Async) (port : Nat) :
    LeanIn.Task.Async Async10Opened := do
  let startLane ← laneWorker?
  let tidBefore ← LeanIn.Task.Async.ofIO (IO.getTID : IO UInt64)
  let base : Async10First := { startLane := startLane, tidBefore := some tidBefore }
  let fixed ← bufferedTask transport (requestFor port "/fixed")
  let tidAfterBuffered ← LeanIn.Task.Async.ofIO (IO.getTID : IO UInt64)
  let afterBuffered := { base with tidAfterBuffered := some tidAfterBuffered }
  match fixed with
  | .error error =>
      pure { info := { afterBuffered with bufferedError := some (reprStr error) } }
  | .ok response => do
      let afterFixed := { afterBuffered with
        bufferedStatus := response.status.code,
        bufferedBody := textOf response.body }
      let opened ← streamingTask transport (requestFor port "/streamed")
      let tidAfterOpen ← LeanIn.Task.Async.ofIO (IO.getTID : IO UInt64)
      let afterOpen := { afterFixed with tidAfterOpen := some tidAfterOpen }
      match opened with
      | .error error =>
          pure { info := { afterOpen with openError := some (reprStr error) } }
      | .ok stream => do
          let headStatus := stream.response.status.code
          let first ← nextTask transport stream
          let tidAfterFirstNext ← LeanIn.Task.Async.ofIO (IO.getTID : IO UInt64)
          let afterFirst := { afterOpen with
            tidAfterFirstNext := some tidAfterFirstNext,
            headStatus := headStatus }
          match first with
          | .error error =>
              pure { info := { afterFirst with firstError := some (reprStr error) } }
          | .ok none =>
              pure { info := { afterFirst with
                firstError := some "the streamed exchange ended before any data piece" } }
          | .ok (some (.trailers _)) =>
              pure { info := { afterFirst with
                firstError := some "the streamed exchange delivered trailers before any data piece" } }
          | .ok (some (.data bytes)) =>
              let readyInfo := { afterFirst with
                firstPiece := textOf bytes,
                firstIsData := true,
                ready := true }
              pure { info := readyInfo, stream? := some stream }

private def async10Lane0Task (executor : CheckExecutor) (transport : Async) (port : Nat)
    (firstReady : LeanIn.Task.Join Async10First) (gate : LeanIn.Task.Join Unit) :
    LeanIn.Task.Async Async10Lane0Result := do
  let opened ← async10Open transport port
  let _ ← LeanIn.Task.Async.ofIO
    (LeanIn.Task.Join.resolve firstReady (LeanIn.Runtime.sharedPush executor) opened.info)
  match opened.stream? with
  | none => do
      let endLane ← laneWorker?
      pure { first := opened.info, endLane := endLane }
  | some stream =>
      if opened.info.ready then do
        let _ ← awaitJoinCell gate
        let drained ← drainStream transport stream {}
        let tidAfterDrain ← LeanIn.Task.Async.ofIO (IO.getTID : IO UInt64)
        let closed ← closeTask transport stream
        let tidAfterStreamClose ← LeanIn.Task.Async.ofIO (IO.getTID : IO UInt64)
        let endLane ← laneWorker?
        let closeError? : Option String :=
          match closed with
          | .error error => some (reprStr error)
          | .ok () => none
        match drained with
        | .error error =>
            pure { first := opened.info, endLane := endLane,
                   tidAfterDrain := some tidAfterDrain,
                   tidAfterStreamClose := some tidAfterStreamClose,
                   drainError := some (reprStr error), closeError := closeError? }
        | .ok result =>
            pure { first := opened.info, endLane := endLane,
                   tidAfterDrain := some tidAfterDrain,
                   tidAfterStreamClose := some tidAfterStreamClose,
                   closeError := closeError?,
                   remainingData := textOf (result.data.foldl (· ++ ·) ByteArray.empty),
                   trailers := result.trailers, tags := result.tags,
                   terminated := result.terminated }
      else do
        let endLane ← laneWorker?
        pure { first := opened.info, endLane := endLane }

private def async10RestTask (restClient : TransportLeanin.Client.Client) (port : Nat) :
    LeanIn.Task.Async Async10RestResult := do
  let startLane ← laneWorker?
  let tidBeforeRest ← LeanIn.Task.Async.ofIO (IO.getTID : IO UInt64)
  let base : Async10RestResult :=
    { startLane := startLane, tidBeforeRest := some tidBeforeRest }
  match restRequestFor port with
  | none =>
      let tidAfterRest ← LeanIn.Task.Async.ofIO (IO.getTID : IO UInt64)
      let endLane ← laneWorker?
      pure { base with
        endLane := endLane,
        tidAfterRest := some tidAfterRest,
        requestError := some "the /rest POST request could not be built" }
  | some request => do
      let outcome ← TransportLeanin.Client.Client.run restClient request
      let tidAfterRest ← LeanIn.Task.Async.ofIO (IO.getTID : IO UInt64)
      let endLane ← laneWorker?
      let afterRest := { base with
        endLane := endLane,
        tidAfterRest := some tidAfterRest }
      match outcome with
      | .error failure => pure { afterRest with outcomeError := some (reprStr failure) }
      | .ok response => do
          let bodyText := textOf response.body
          let contentType := response.header? "Content-Type"
          match Lean.Json.parse bodyText with
          | .error detail =>
              pure { afterRest with
                status := response.status.code,
                contentType := contentType,
                bodyText := bodyText,
                jsonError := some detail }
          | .ok json => do
              let idOutcome := json.getObjValAs? Nat "id"
              let okOutcome := json.getObjValAs? Bool "ok"
              let jsonId? : Option Nat :=
                match idOutcome with
                | .ok value => some value
                | .error _ => none
              let jsonOk? : Option Bool :=
                match okOutcome with
                | .ok value => some value
                | .error _ => none
              let jsonError? : Option String :=
                match idOutcome, okOutcome with
                | .ok _, .ok _ => none
                | .error detail, _ => some detail
                | _, .error detail => some detail
              pure { afterRest with
                status := response.status.code,
                contentType := contentType,
                bodyText := bodyText,
                jsonId := jsonId?,
                jsonOk := jsonOk?,
                jsonError := jsonError? }

private def checkAsync10 (reporter : Reporter) (executable : String) : IO Unit := do
  let executor ← freshExecutor 2
  withPeer reporter "ASYNC10 peer" executable fun peer => do
    let carriers ← LeanIn.Runtime.startCarriersFrom executor 0 2
    try
      match ← runOnLane reporter "ASYNC10 carrier control task 0" executor 0 trivialTidTask with
      | none => reporter.fail "ASYNC10 carrier control task 0" "no TID reported"
      | some tid0 => do
        match ← runOnLane reporter "ASYNC10 carrier control task 1" executor 1 trivialTidTask with
        | none => reporter.fail "ASYNC10 carrier control task 1" "no TID reported"
        | some tid1 => do
          let carrierTids ← LeanIn.Runtime.Carriers.tids carriers
          let carriersFinished ← LeanIn.Runtime.Carriers.anyFinished carriers
          reporter.checkEq "ASYNC10 two carrier TIDs recorded" 2 carrierTids.length
          reporter.check "ASYNC10 carrier TIDs are distinct"
            (match carrierTids with
             | [first, second] => first != second
             | _ => false)
          reporter.check "ASYNC10 worker 0 control TID is a carrier TID"
            (carrierTids.contains tid0)
          reporter.check "ASYNC10 worker 1 control TID is a carrier TID"
            (carrierTids.contains tid1)
          reporter.check "ASYNC10 trivial lane tasks observe distinct TIDs" (tid0 != tid1)
          reporter.check "ASYNC10 no carrier finished after the control tasks"
            (!carriersFinished)
          let controlTask ← IO.asTask (IO.getTID : IO UInt64) _root_.Task.Priority.dedicated
          match ← IO.wait controlTask with
          | .error error =>
              reporter.fail "ASYNC10 foreign dedicated control thread" (toString error)
          | .ok controlTid => do
            reporter.check "ASYNC10 foreign dedicated task TID is not a carrier TID"
              (!carrierTids.contains controlTid)
            let asyncConfig : Async.Config :=
              { protocol := .http1, maxConnections := 1, retainBody := false,
                coalesceChunkSize := none }
            match ← Async.create executor asyncConfig liveControls with
            | .error error =>
                reporter.fail "ASYNC10 Async.create" (reprStr error)
            | .ok transport => do
              reporter.pass "ASYNC10 Async.create returns ok"
              reporter.checkEq "ASYNC10 workerCount is 2" 2
                (Async.workerCount transport)
              reporter.checkEq "ASYNC10 maxConnections is 1" 1
                (Async.maxConnections transport)
              reporter.checkEq "ASYNC10 retainBody is false" false
                (Async.retainBody transport)
              reporter.checkEq "ASYNC10 coalesceChunkSize is none" (none : Option Nat)
                (Async.coalesceChunkSize transport)
              let clientConfig : TransportLeanin.Client.Config :=
                { connection := { protocol := .http1 },
                  retry := { maxAttempts := 1 },
                  redirectLimits := { maxRedirects := 0 } }
              match ← createRestClient reporter "ASYNC10" executor clientConfig with
              | none => pure ()
              | some restClient => do
                let tidsAfterCreate ← LeanIn.Runtime.Carriers.tids carriers
                let finishedAfterCreate ← LeanIn.Runtime.Carriers.anyFinished carriers
                reporter.checkEq
                  "ASYNC10 carrier TIDs unchanged after Async.create and Client.new"
                  carrierTids tidsAfterCreate
                reporter.checkEq
                  "ASYNC10 anyFinished false after Async.create and Client.new"
                  false finishedAfterCreate
                let firstReady ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Async10First))
                let gate ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
                match ← spawnLane reporter "ASYNC10 task placement" executor 0
                    (async10Lane0Task executor transport peer.port firstReady gate) with
                | none => pure ()
                | some task0 => do
                  match ← awaitCellValue reporter "ASYNC10 first ready" firstReady with
                  | none => pure ()
                  | some info => do
                    let restResult? ←
                      match ← spawnLane reporter "ASYNC10 REST task placement" executor 1
                          (async10RestTask restClient peer.port) with
                      | none => pure none
                      | some restTask =>
                          awaitCellValue reporter "ASYNC10 REST task result" restTask.cell
                    if info.ready then do
                      writeControlLine peer "NEXT"
                      resolveOnLane executor 0 gate ()
                    match ← awaitCellValue reporter "ASYNC10 task result" task0.cell with
                    | none => pure ()
                    | some result => do
                      let tidsAfterOps ← LeanIn.Runtime.Carriers.tids carriers
                      let finishedAfterOps ← LeanIn.Runtime.Carriers.anyFinished carriers
                      reporter.checkEq
                        "ASYNC10 carrier TIDs unchanged after the lane operations"
                        carrierTids tidsAfterOps
                      reporter.checkEq
                        "ASYNC10 anyFinished false after the lane operations"
                        false finishedAfterOps
                      reporter.checkEq "ASYNC10 task starts on worker 0"
                        (some 0 : Option Nat) info.startLane
                      reporter.checkEq "ASYNC10 task finishes on worker 0"
                        (some 0 : Option Nat) result.endLane
                      reporter.check
                        "ASYNC10 start thread is worker 0's carrier TID"
                        (tidMatchesControl carrierTids tid0 info.tidBefore)
                      reporter.check
                        "ASYNC10 buffered step runs on lane 0's carrier thread"
                        (tidMatchesControl carrierTids tid0 info.tidAfterBuffered)
                      reporter.check
                        "ASYNC10 stream open step runs on lane 0's carrier thread"
                        (tidMatchesControl carrierTids tid0 info.tidAfterOpen)
                      reporter.check
                        "ASYNC10 first next step runs on lane 0's carrier thread"
                        (tidMatchesControl carrierTids tid0 info.tidAfterFirstNext)
                      reporter.check
                        "ASYNC10 drain step runs on lane 0's carrier thread"
                        (tidMatchesControl carrierTids tid0 result.tidAfterDrain)
                      reporter.check
                        "ASYNC10 stream close step runs on lane 0's carrier thread"
                        (tidMatchesControl carrierTids tid0 result.tidAfterStreamClose)
                      match info.bufferedError with
                      | some detail =>
                          reporter.fail "ASYNC10 buffered /fixed exchange" detail
                      | none => do
                          reporter.checkEq "ASYNC10 buffered status is 200" 200
                            info.bufferedStatus
                          reporter.checkEq "ASYNC10 buffered body is hello" "hello"
                            info.bufferedBody
                      match info.openError with
                      | some detail =>
                          reporter.fail "ASYNC10 streaming /streamed open" detail
                      | none =>
                          reporter.checkEq
                            "ASYNC10 stream head status is 200 before a body pull" 200
                            info.headStatus
                      match info.firstError with
                      | some detail => reporter.fail "ASYNC10 first data piece" detail
                      | none => do
                          reporter.check "ASYNC10 first piece is a data piece"
                            info.firstIsData
                          reporter.checkEq "ASYNC10 first piece before NEXT is hello"
                            "hello" info.firstPiece
                      match result.drainError with
                      | some detail => reporter.fail "ASYNC10 streamed drain" detail
                      | none => do
                          reporter.checkEq
                            "ASYNC10 remaining data concatenates to space-world" " world"
                            result.remainingData
                          reporter.checkEq "ASYNC10 exactly one trailer section" 1
                            result.trailers.size
                          let trailerFields := result.trailers.toList.flatMap (·.toList)
                          reporter.checkEq "ASYNC10 trailer fields are X-Trailer=yes"
                            [({ name := "X-Trailer", value := "yes" } : TrailerPair)]
                            trailerFields
                          reporter.check "ASYNC10 trailer arrives after the remaining data"
                            (match result.tags.back? with
                             | some tag => tag == "trailers:X-Trailer=yes"
                             | none => false)
                          reporter.check "ASYNC10 stream terminates with none"
                            result.terminated
                      match result.closeError with
                      | some detail =>
                          reporter.fail "ASYNC10 stream close returns ok" detail
                      | none =>
                          reporter.pass "ASYNC10 stream close returns ok"
                      match restResult? with
                      | none => pure ()
                      | some rest => do
                          reporter.checkEq "ASYNC10 REST task starts on worker 1"
                            (some 1 : Option Nat) rest.startLane
                          reporter.checkEq "ASYNC10 REST task finishes on worker 1"
                            (some 1 : Option Nat) rest.endLane
                          reporter.check
                            "ASYNC10 REST start runs on worker 1's carrier thread"
                            (tidMatchesControl carrierTids tid1 rest.tidBeforeRest)
                          reporter.check
                            "ASYNC10 REST run step runs on worker 1's carrier thread"
                            (tidMatchesControl carrierTids tid1 rest.tidAfterRest)
                          match rest.requestError with
                          | some detail => reporter.fail "ASYNC10 REST request" detail
                          | none =>
                            match rest.outcomeError with
                            | some detail =>
                                reporter.fail "ASYNC10 REST response" detail
                            | none => do
                                reporter.checkEq "ASYNC10 REST status is 201" 201
                                  rest.status
                                reporter.checkEq
                                  "ASYNC10 REST Content-Type header is application/json"
                                  (some "application/json") rest.contentType
                                match rest.jsonError with
                                | some detail =>
                                    reporter.fail "ASYNC10 REST body parses as JSON"
                                      detail
                                | none => do
                                    reporter.checkEq "ASYNC10 REST JSON id field is 1"
                                      (some 1 : Option Nat) rest.jsonId
                                    reporter.checkEq "ASYNC10 REST JSON ok field is true"
                                      (some true : Option Bool) rest.jsonOk
                      expectCloseNone reporter "ASYNC10 Async.close returns none" transport
                      let tidsAfterAsyncClose ← LeanIn.Runtime.Carriers.tids carriers
                      let finishedAfterAsyncClose ←
                        LeanIn.Runtime.Carriers.anyFinished carriers
                      reporter.checkEq
                        "ASYNC10 carrier TIDs unchanged after Async.close"
                        carrierTids tidsAfterAsyncClose
                      reporter.checkEq
                        "ASYNC10 anyFinished false after Async.close"
                        false finishedAfterAsyncClose
                      expectClientCloseNone reporter "ASYNC10 Client.close returns none"
                        restClient
                      let tidsAfterClientClose ← LeanIn.Runtime.Carriers.tids carriers
                      let finishedAfterClientClose ←
                        LeanIn.Runtime.Carriers.anyFinished carriers
                      reporter.checkEq
                        "ASYNC10 carrier TIDs unchanged after Client.close"
                        carrierTids tidsAfterClientClose
                      reporter.checkEq
                        "ASYNC10 anyFinished false after Client.close"
                        false finishedAfterClientClose
                      match ← runOnLane reporter "ASYNC10 after-close task" executor 0
                          trivialTidTask with
                      | none =>
                          reporter.fail "ASYNC10 after-close task" "no TID reported"
                      | some tidAfterCloseTask => do
                          reporter.check
                            "ASYNC10 after-close task TID is a carrier TID"
                            (carrierTids.contains tidAfterCloseTask)
                          let tidsAfterCloseTask ← LeanIn.Runtime.Carriers.tids carriers
                          let finishedAfterCloseTask ←
                            LeanIn.Runtime.Carriers.anyFinished carriers
                          reporter.checkEq
                            "ASYNC10 carrier TIDs unchanged after the after-close task"
                            carrierTids tidsAfterCloseTask
                          reporter.checkEq
                            "ASYNC10 anyFinished false after the after-close task"
                            false finishedAfterCloseTask
                      let events ← stopAndDrainEvents reporter "ASYNC10 peer drain" peer
                      let accepts := events.filter fun event => event.kind == "ACCEPT"
                      let requests := events.filter fun event => event.kind == "REQUEST"
                      let restRecords := events.filter fun event => event.kind == "REST"
                      reporter.checkEq "ASYNC10 peer records three requests" 3
                        requests.size
                      reporter.checkEq "ASYNC10 peer records one REST row" 1
                        restRecords.size
                      reporter.check "ASYNC10 every request binds an ACCEPT row"
                        (requests.all fun request =>
                          accepts.any fun accept => accept.acceptId == request.acceptId)
                      let requestList := requests.toList
                      let fixedRequests :=
                        requestList.filter fun request => request.path == "/fixed"
                      let streamedRequests :=
                        requestList.filter fun request => request.path == "/streamed"
                      let restRequests :=
                        requestList.filter fun request => request.path == "/rest"
                      reporter.checkEq "ASYNC10 peer records one /fixed request" 1
                        fixedRequests.length
                      reporter.checkEq "ASYNC10 peer records one /streamed request" 1
                        streamedRequests.length
                      reporter.checkEq "ASYNC10 peer records one /rest request" 1
                        restRequests.length
                      match fixedRequests, streamedRequests, restRequests,
                          restRecords.toList with
                      | [fixedReq], [streamedReq], [restReq], [restRecord] => do
                          let sharedAccept := streamedReq.acceptId == fixedReq.acceptId
                          reporter.checkEq "ASYNC10 /fixed request ordinal is 1" 1
                            fixedReq.ordinal
                          let expectedStreamedOrdinal :=
                            if sharedAccept then 2 else 1
                          reporter.checkEq
                            "ASYNC10 /streamed request ordinal matches accept reuse"
                            expectedStreamedOrdinal streamedReq.ordinal
                          reporter.checkEq "ASYNC10 REST row binds the /rest accept id"
                            restReq.acceptId restRecord.acceptId
                          reporter.checkEq "ASYNC10 REST row binds the /rest ordinal"
                            restReq.ordinal restRecord.ordinal
                          reporter.checkEq "ASYNC10 REST row method is POST" "POST"
                            restRecord.method
                          reporter.checkEq
                            "ASYNC10 REST row body is the request body" "{\"id\":1}"
                            restRecord.body
                          reporter.check
                            "ASYNC10 /rest accept is distinct from lane 0 accept ids"
                            (restReq.acceptId != fixedReq.acceptId &&
                             restReq.acceptId != streamedReq.acceptId)
                          reporter.checkEq "ASYNC10 /rest request ordinal is 1" 1
                            restReq.ordinal
                      | _, _, _, _ =>
                          reporter.fail "ASYNC10 peer record binding"
                            s!"expected one /fixed, /streamed, /rest and REST row; got {fixedRequests.length}, {streamedRequests.length}, {restRequests.length}, {restRecords.size}"
    finally
      try LeanIn.Runtime.Carriers.stop carriers catch _ => pure ()
      try LeanIn.Runtime.Carriers.join carriers catch _ => pure ()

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

private def outcomeIsResponseCode (outcome? : Option Http.Telemetry.Outcome) (code : Nat) : Bool :=
  match outcome? with
  | some (.response status) => status.code == code
  | _ => false

/-- Assert the shared client-lifecycle invariants for one exchange: exactly one of each
lifecycle callback on the full log, in the documented order, one identical nonzero
`requestId`, the configured role, and the expected parent on all five records. -/
private def checkSingleLifecycle (reporter : Reporter) (label : String)
    (records : Array TelemetryRecord) (role : Http.Telemetry.DestinationRole)
    (expectedParent : Option Http.Telemetry.TraceContext) : IO (Option Nat) := do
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
      reporter.check s!"{label}: every lifecycle record carries parent {repr expectedParent}"
        (lifecycle.toList.all fun record => record.parent == expectedParent)
      pure (some id)
  | [] =>
      reporter.fail s!"{label}: lifecycle records present" "no lifecycle records were recorded"
      pure none

/-- Assert the lifecycle invariants for one already-partitioned lifecycle record block. -/
private def checkLifecycleBlock (reporter : Reporter) (label : String)
    (lifecycle : Array TelemetryRecord) (role : Http.Telemetry.DestinationRole)
    (expectedParent : Option Http.Telemetry.TraceContext) : IO (Option Nat) := do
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
      reporter.check s!"{label}: every lifecycle record carries parent {repr expectedParent}"
        (lifecycle.toList.all fun record => record.parent == expectedParent)
      pure (some id)
  | [] =>
      reporter.fail s!"{label}: lifecycle records present" "no lifecycle records were recorded"
      pure none

private def checkCompleteOutcomeCode (reporter : Reporter) (label : String)
    (block : Array TelemetryRecord) (code : Nat) : IO Unit := do
  let completes := recordsOfKind block "onClientComplete"
  match completes.toList with
  | [complete] =>
      reporter.check s!"{label}: onClientComplete outcome is response {code}"
        (outcomeIsResponseCode complete.outcome code)
  | _ => pure ()

private def expectedTraceOfTypedMarker (tc : LeanIn.TraceContext) :
    Option Http.Telemetry.TraceContext :=
  match LeanIn.TraceContext.formatTraceparent tc with
  | some traceparent =>
      Http.Telemetry.TraceContext.parse? traceparent
        (if tc.traceState.isEmpty then none else some tc.traceState)
  | none => none

private def checkBufferedHelloOutcome (reporter : Reporter) (label : String)
    (outcome : Option (Except TransportError Http.Response)) : IO Unit :=
  match outcome with
  | none => reporter.fail label "no outcome"
  | some (.error error) => reporter.fail label (reprStr error)
  | some (.ok response) => do
      reporter.checkEq s!"{label} status is 200" 200 response.status.code
      reporter.checkEq s!"{label} body is hello" "hello" (textOf response.body)

/-! ## ASYNC11 -/

private structure Async11Result where
  startLane : Option Nat := none
  endLane : Option Nat := none
  defaultOutcome : Option (Except TransportError Http.Response) := none
  controlOutcome : Option (Except TransportError Http.Response) := none

private def async11Task (defaultTransport controlTransport : Async) (port : Nat) :
    LeanIn.Task.Async Async11Result := do
  let startLane ← laneWorker?
  let defaultOutcome ← bufferedTask defaultTransport (requestFor port "/fixed")
  let controlOutcome ← bufferedTask controlTransport (requestFor port "/fixed")
  let endLane ← laneWorker?
  pure { startLane := startLane, endLane := endLane,
         defaultOutcome := some defaultOutcome, controlOutcome := some controlOutcome }

private def checkAsync11 (reporter : Reporter) (executable : String) : IO Unit := do
  let executor ← freshExecutor 1
  withPeer reporter "ASYNC11 peer" executable fun peer => do
    let carriers ← LeanIn.Runtime.startCarriersFrom executor 0 1
    try
      reporter.checkEq "ASYNC11 default destinationRole is none"
        (none : Option Http.Telemetry.DestinationRole)
        ({} : Async.Config).destinationRole
      let fixedRequest := requestFor peer.port "/fixed"
      let observer := ({} : Async.Config).telemetry
      let hopHeaders ← observer.prepareHop { hop := 0 } fixedRequest
      reporter.checkEq "ASYNC11 default prepareHop returns no headers"
        (#[] : Array Http.Header) hopHeaders
      let attemptHeaders ← observer.prepareAttempt { hop := 0, attempt := 1 } fixedRequest
      reporter.checkEq "ASYNC11 default prepareAttempt returns no headers"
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
      reporter.pass "ASYNC11 default observer callbacks complete inertly"
      match ← createAsync reporter "ASYNC11 default transport" executor
          ({} : Async.Config) with
      | none => pure ()
      | some defaultTransport =>
        match ← createAsync reporter "ASYNC11 control transport" executor
            { telemetry := {}, destinationRole := none } with
        | none => closeAsync reporter "ASYNC11 default transport" defaultTransport
        | some controlTransport => do
            try
              match ← runOnLane reporter "ASYNC11 lane task" executor 0
                  (async11Task defaultTransport controlTransport peer.port) with
              | none => pure ()
              | some result => do
                  reporter.checkEq "ASYNC11 task starts on worker 0"
                    (some 0 : Option Nat) result.startLane
                  reporter.checkEq "ASYNC11 task finishes on worker 0"
                    (some 0 : Option Nat) result.endLane
                  checkBufferedHelloOutcome reporter "ASYNC11 default transport buffered"
                    result.defaultOutcome
                  checkBufferedHelloOutcome reporter "ASYNC11 control transport buffered"
                    result.controlOutcome
                  let tidsBeforeClose ← LeanIn.Runtime.Carriers.tids carriers
                  expectCloseNone reporter "ASYNC11 default transport close returns none"
                    defaultTransport
                  expectCloseNone reporter "ASYNC11 control transport close returns none"
                    controlTransport
                  let tidsAfterClose ← LeanIn.Runtime.Carriers.tids carriers
                  let finishedAfterClose ← LeanIn.Runtime.Carriers.anyFinished carriers
                  reporter.checkEq "ASYNC11 carrier TIDs unchanged after Async.close"
                    tidsBeforeClose tidsAfterClose
                  reporter.checkEq "ASYNC11 anyFinished false after Async.close"
                    false finishedAfterClose
            finally
              closeAsync reporter "ASYNC11 default transport" defaultTransport
              closeAsync reporter "ASYNC11 control transport" controlTransport
            let events ← stopAndDrainEvents reporter "ASYNC11 peer drain" peer
            let accepts := events.filter fun event => event.kind == "ACCEPT"
            let requests := events.filter fun event => event.kind == "REQUEST"
            reporter.checkEq "ASYNC11 peer records two requests" 2 requests.size
            reporter.check "ASYNC11 both request paths are /fixed"
              (requests.size == 2 &&
               requests.toList.all (fun request => request.path == "/fixed"))
            reporter.check "ASYNC11 request paths are byte-equal"
              (match requests.toList with
               | [first, second] => first.path == second.path
               | _ => false)
            reporter.check "ASYNC11 every request binds an ACCEPT row"
              (requests.toList.all fun request =>
                accepts.toList.any fun accept => accept.acceptId == request.acceptId)
            reporter.check "ASYNC11 request ordinals are consistent with keep-alive reuse"
              (accepts.toList.all fun accept =>
                let ordinals := (requests.toList.filter fun request =>
                  request.acceptId == accept.acceptId).map (·.ordinal)
                ordinals == (List.range ordinals.length).map (· + 1))
    finally
      try LeanIn.Runtime.Carriers.stop carriers catch _ => pure ()
      try LeanIn.Runtime.Carriers.join carriers catch _ => pure ()

/-! ## ASYNC12 -/

private def checkAsync12 (reporter : Reporter) (executable : String) : IO Unit := do
  let executor ← freshExecutor 1
  withPeer reporter "ASYNC12 peer" executable fun peer => withCarriers executor do
    let role? := Http.Telemetry.DestinationRole.of? "storage.read"
    reporter.check "ASYNC12 fixture role is some storage.read"
      (match role? with
       | some role => role.text == "storage.read"
       | none => false)
    match role? with
    | none => pure ()
    | some role => do
        let log ← IO.mkRef (#[] : Array TelemetryRecord)
        let config : Async.Config :=
          { telemetry := recordingObserver log, destinationRole := some role }
        match ← createAsync reporter "ASYNC12" executor config with
        | none => pure ()
        | some transport => do
            try
              let fixedRequest := requestFor peer.port "/fixed"
              match ← runOnLane reporter "ASYNC12 lane task" executor 0
                  (bufferedLaneTask transport fixedRequest) with
              | none => pure ()
              | some result => do
                  reporter.checkEq "ASYNC12 task starts on worker 0"
                    (some 0 : Option Nat) result.startLane
                  reporter.checkEq "ASYNC12 task finishes on worker 0"
                    (some 0 : Option Nat) result.endLane
                  match result.outcome with
                  | some (.error error) =>
                      reporter.fail "ASYNC12 buffered /fixed exchange" (reprStr error)
                  | none =>
                      reporter.fail "ASYNC12 buffered /fixed exchange" "no outcome"
                  | some (.ok response) => do
                      reporter.checkEq "ASYNC12 buffered status is 200" 200
                        response.status.code
                      reporter.checkEq "ASYNC12 buffered body is hello" "hello"
                        (textOf response.body)
                      let expectedBytes : Http.Telemetry.PayloadBytes :=
                        { requestBytes := 0, responseBytes := response.body.size }
                      expectCloseNone reporter "ASYNC12 close returns none" transport
                      let events ← stopAndDrainEvents reporter "ASYNC12 peer drain" peer
                      let accepts := events.filter fun event => event.kind == "ACCEPT"
                      let requests := events.filter fun event => event.kind == "REQUEST"
                      reporter.checkEq "ASYNC12 peer records exactly one ACCEPT" 1
                        accepts.size
                      reporter.checkEq "ASYNC12 peer records exactly one REQUEST" 1
                        requests.size
                      match accepts.toList, requests.toList with
                      | [accept], [request] => do
                          reporter.checkEq "ASYNC12 request accept id" accept.acceptId
                            request.acceptId
                          reporter.checkEq "ASYNC12 request ordinal" 1 request.ordinal
                          reporter.checkEq "ASYNC12 request path" "/fixed" request.path
                      | _, _ => pure ()
                      let records ← log.get
                      match ← checkSingleLifecycle reporter "ASYNC12" records role none with
                      | none => pure ()
                      | some _ => do
                          let starts := recordsOfKind records "onClientStart"
                          match starts.toList with
                          | [start] => do
                              reporter.checkEq "ASYNC12 onClientStart method"
                                (some Http.Method.get) start.method
                              reporter.checkEq "ASYNC12 onClientStart url"
                                (some fixedRequest.url) start.url
                          | _ => pure ()
                          let hops := recordsOfKind records "prepareHop"
                          match hops.toList with
                          | [hop] => do
                              reporter.checkEq "ASYNC12 prepareHop hop" 0 hop.hop
                              reporter.checkEq "ASYNC12 prepareHop method"
                                (some Http.Method.get) hop.method
                              reporter.checkEq "ASYNC12 prepareHop url"
                                (some fixedRequest.url) hop.url
                              reporter.check "ASYNC12 prepareHop returns no headers"
                                hop.headers.isEmpty
                          | _ => pure ()
                          let prepAttempts := recordsOfKind records "prepareAttempt"
                          match prepAttempts.toList with
                          | [attempt] => do
                              reporter.checkEq "ASYNC12 prepareAttempt hop" 0 attempt.hop
                              reporter.checkEq "ASYNC12 prepareAttempt attempt" 1
                                attempt.attempt
                              reporter.check "ASYNC12 prepareAttempt returns no headers"
                                attempt.headers.isEmpty
                          | _ => pure ()
                          let attemptRecords := recordsOfKind records "onAttempt"
                          match attemptRecords.toList with
                          | [attempt] => do
                              reporter.checkEq "ASYNC12 onAttempt hop" 0 attempt.hop
                              reporter.checkEq "ASYNC12 onAttempt attempt" 1
                                attempt.attempt
                              reporter.checkEq "ASYNC12 onAttempt outcome"
                                (some (.response response.status)) attempt.outcome
                              reporter.checkEq "ASYNC12 onAttempt bytes" expectedBytes
                                attempt.bytes
                          | _ => pure ()
                          let completes := recordsOfKind records "onClientComplete"
                          match completes.toList with
                          | [complete] => do
                              reporter.checkEq "ASYNC12 onClientComplete method"
                                (some Http.Method.get) complete.method
                              reporter.checkEq "ASYNC12 onClientComplete url"
                                (some fixedRequest.url) complete.url
                              reporter.checkEq "ASYNC12 onClientComplete outcome"
                                (some (.response response.status)) complete.outcome
                              reporter.checkEq "ASYNC12 onClientComplete retries" 0
                                complete.retries
                              reporter.checkEq "ASYNC12 onClientComplete redirects" 0
                                complete.redirects
                              reporter.checkEq "ASYNC12 onClientComplete bytes"
                                expectedBytes complete.bytes
                          | _ => pure ()
            finally
              closeAsync reporter "ASYNC12 final close" transport

/-! ## ASYNC13 -/

private structure Async13First where
  startLane : Option Nat := none
  openError : Option String := none
  headStatus : Nat := 0
  firstError : Option String := none
  firstPiece : String := ""
  firstIsData : Bool := false
  ready : Bool := false

private structure Async13Opened where
  info : Async13First := {}
  stream? : Option (Blob.Stream AsyncM) := none

private structure Async13Result where
  first : Async13First := {}
  endLane : Option Nat := none
  drainError : Option String := none
  remainingData : String := ""
  trailers : Array (Array TrailerPair) := #[]
  tags : Array String := #[]
  terminated : Bool := false
  repeatNextError : Option String := none
  repeatNextEnded : Bool := false
  closeError : Option String := none
  repeatCloseError : Option String := none

private def async13Open (transport : Async) (port : Nat) :
    LeanIn.Task.Async Async13Opened := do
  let startLane ← laneWorker?
  let base : Async13First := { startLane := startLane }
  let opened ← streamingTask transport (requestFor port "/streamed")
  match opened with
  | .error error =>
      pure { info := { base with openError := some (reprStr error) } }
  | .ok stream => do
      let headStatus := stream.response.status.code
      let first ← nextTask transport stream
      match first with
      | .error error =>
          pure { info := { base with
            headStatus := headStatus,
            firstError := some (reprStr error) } }
      | .ok none =>
          pure { info := { base with
            headStatus := headStatus,
            firstError := some "the streamed exchange ended before any data piece" } }
      | .ok (some (.trailers _)) =>
          pure { info := { base with
            headStatus := headStatus,
            firstError := some "the streamed exchange delivered trailers before any data piece" } }
      | .ok (some (.data bytes)) =>
          pure {
            info := { base with
              headStatus := headStatus,
              firstPiece := textOf bytes,
              firstIsData := true,
              ready := true },
            stream? := some stream }

private def async13Task (executor : CheckExecutor) (transport : Async) (port : Nat)
    (firstReady : LeanIn.Task.Join Async13First) (gate : LeanIn.Task.Join Unit) :
    LeanIn.Task.Async Async13Result := do
  let opened ← async13Open transport port
  let _ ← LeanIn.Task.Async.ofIO
    (LeanIn.Task.Join.resolve firstReady (LeanIn.Runtime.sharedPush executor) opened.info)
  match opened.stream? with
  | none => do
      let endLane ← laneWorker?
      pure { first := opened.info, endLane := endLane }
  | some stream =>
      if opened.info.ready then do
        let _ ← awaitJoinCell gate
        let drained ← drainStream transport stream {}
        let repeatNext ← nextTask transport stream
        let closed ← closeTask transport stream
        let closedAgain ← closeTask transport stream
        let endLane ← laneWorker?
        let repeatNextError? : Option String :=
          match repeatNext with
          | .error error => some (reprStr error)
          | .ok none => none
          | .ok (some _) => some "repeated next after end delivered a piece"
        let repeatNextEnded :=
          match repeatNext with
          | .ok none => true
          | _ => false
        let closeError? : Option String :=
          match closed with
          | .error error => some (reprStr error)
          | .ok () => none
        let repeatCloseError? : Option String :=
          match closedAgain with
          | .error error => some (reprStr error)
          | .ok () => none
        match drained with
        | .error error =>
            pure { first := opened.info, endLane := endLane,
                   drainError := some (reprStr error),
                   repeatNextError := repeatNextError?,
                   repeatNextEnded := repeatNextEnded,
                   closeError := closeError?,
                   repeatCloseError := repeatCloseError? }
        | .ok result =>
            pure { first := opened.info, endLane := endLane,
                   remainingData := textOf (result.data.foldl (· ++ ·) ByteArray.empty),
                   trailers := result.trailers, tags := result.tags,
                   terminated := result.terminated,
                   repeatNextError := repeatNextError?,
                   repeatNextEnded := repeatNextEnded,
                   closeError := closeError?,
                   repeatCloseError := repeatCloseError? }
      else do
        let endLane ← laneWorker?
        pure { first := opened.info, endLane := endLane }

private def checkAsync13 (reporter : Reporter) (executable : String) : IO Unit := do
  let executor ← freshExecutor 1
  withPeer reporter "ASYNC13 peer" executable fun peer => withCarriers executor do
    let role? := Http.Telemetry.DestinationRole.of? "storage.read"
    reporter.check "ASYNC13 fixture role is some storage.read"
      (match role? with
       | some role => role.text == "storage.read"
       | none => false)
    match role? with
    | none => pure ()
    | some role => do
        let log ← IO.mkRef (#[] : Array TelemetryRecord)
        let config : Async.Config :=
          { telemetry := recordingObserver log, destinationRole := some role }
        match ← createAsync reporter "ASYNC13" executor config with
        | none => pure ()
        | some transport => do
            try
              let firstReady ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Async13First))
              let gate ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
              match ← spawnLane reporter "ASYNC13 lane task placement" executor 0
                  (async13Task executor transport peer.port firstReady gate) with
              | none => pure ()
              | some task => do
                  match ← awaitCellValue reporter "ASYNC13 first ready" firstReady with
                  | none => pure ()
                  | some info => do
                      reporter.checkEq "ASYNC13 task starts on worker 0"
                        (some 0 : Option Nat) info.startLane
                      match info.openError with
                      | some detail =>
                          reporter.fail "ASYNC13 streaming /streamed open" detail
                      | none =>
                          reporter.checkEq
                            "ASYNC13 stream head status is 200 before a body pull" 200
                            info.headStatus
                      match info.firstError with
                      | some detail => reporter.fail "ASYNC13 first data piece" detail
                      | none => do
                          reporter.check "ASYNC13 first piece is a data piece"
                            info.firstIsData
                          reporter.checkEq "ASYNC13 first piece before NEXT is hello"
                            "hello" info.firstPiece
                      if info.ready then do
                        writeControlLine peer "NEXT"
                        resolveOnLane executor 0 gate ()
                      match ← awaitCellValue reporter "ASYNC13 task result" task.cell with
                      | none => pure ()
                      | some result => do
                          reporter.checkEq "ASYNC13 task finishes on worker 0"
                            (some 0 : Option Nat) result.endLane
                          match result.drainError with
                          | some detail =>
                              reporter.fail "ASYNC13 streamed drain" detail
                          | none => do
                              reporter.checkEq
                                "ASYNC13 remaining data concatenates to space-world" " world"
                                result.remainingData
                              reporter.checkEq "ASYNC13 exactly one trailer section" 1
                                result.trailers.size
                              let trailerFields := result.trailers.toList.flatMap (·.toList)
                              reporter.checkEq "ASYNC13 trailer fields are X-Trailer=yes"
                                [({ name := "X-Trailer", value := "yes" } : TrailerPair)]
                                trailerFields
                              reporter.check
                                "ASYNC13 trailer arrives after the remaining data"
                                (match result.tags.back? with
                                 | some tag => tag == "trailers:X-Trailer=yes"
                                 | none => false)
                              reporter.check "ASYNC13 stream terminates with none"
                                result.terminated
                          match result.repeatNextError with
                          | some detail =>
                              reporter.fail "ASYNC13 repeated next after end" detail
                          | none =>
                              reporter.check "ASYNC13 repeated next after end returns none"
                                result.repeatNextEnded
                          match result.closeError with
                          | some detail => reporter.fail "ASYNC13 stream close" detail
                          | none => reporter.pass "ASYNC13 stream close returns ok"
                          match result.repeatCloseError with
                          | some detail =>
                              reporter.fail "ASYNC13 repeated stream close" detail
                          | none =>
                              reporter.pass "ASYNC13 repeated stream close returns ok"
                          expectCloseNone reporter "ASYNC13 close returns none" transport
                          let events ← stopAndDrainEvents reporter "ASYNC13 peer drain" peer
                          let accepts := events.filter fun event => event.kind == "ACCEPT"
                          let requests := events.filter fun event => event.kind == "REQUEST"
                          reporter.checkEq "ASYNC13 peer records exactly one ACCEPT" 1
                            accepts.size
                          reporter.checkEq "ASYNC13 peer records exactly one REQUEST" 1
                            requests.size
                          match accepts.toList, requests.toList with
                          | [accept], [request] => do
                              reporter.checkEq "ASYNC13 request accept id" accept.acceptId
                                request.acceptId
                              reporter.checkEq "ASYNC13 request ordinal" 1 request.ordinal
                              reporter.checkEq "ASYNC13 request path" "/streamed"
                                request.path
                          | _, _ => pure ()
                          let records ← log.get
                          match ← checkSingleLifecycle reporter "ASYNC13" records role none with
                          | none => pure ()
                          | some _ => do
                              let starts := recordsOfKind records "onClientStart"
                              match starts.toList with
                              | [start] => do
                                  reporter.checkEq "ASYNC13 onClientStart method"
                                    (some Http.Method.get) start.method
                                  reporter.checkEq "ASYNC13 onClientStart url"
                                    (some (requestFor peer.port "/streamed").url)
                                    start.url
                              | _ => pure ()
                              let hops := recordsOfKind records "prepareHop"
                              match hops.toList with
                              | [hop] => do
                                  reporter.checkEq "ASYNC13 prepareHop hop" 0 hop.hop
                                  reporter.check "ASYNC13 prepareHop returns no headers"
                                    hop.headers.isEmpty
                              | _ => pure ()
                              let prepAttempts := recordsOfKind records "prepareAttempt"
                              match prepAttempts.toList with
                              | [attempt] => do
                                  reporter.checkEq "ASYNC13 prepareAttempt hop" 0
                                    attempt.hop
                                  reporter.checkEq "ASYNC13 prepareAttempt attempt" 1
                                    attempt.attempt
                                  reporter.check "ASYNC13 prepareAttempt returns no headers"
                                    attempt.headers.isEmpty
                              | _ => pure ()
                              let attempts := recordsOfKind records "onAttempt"
                              match attempts.toList with
                              | [attempt] => do
                                  reporter.checkEq "ASYNC13 onAttempt hop" 0 attempt.hop
                                  reporter.checkEq "ASYNC13 onAttempt attempt" 1
                                    attempt.attempt
                                  reporter.check "ASYNC13 onAttempt outcome is response 200"
                                    (outcomeIsResponseCode attempt.outcome 200)
                              | _ => pure ()
                              let payloads := recordsOfKind records "onPayload"
                              let payloadTotal :=
                                payloads.toList.foldl (fun total record =>
                                  total + record.payloadBytes) 0
                              let completes := recordsOfKind records "onClientComplete"
                              match completes.toList with
                              | [complete] => do
                                  reporter.check
                                    "ASYNC13 onClientComplete outcome is response 200 (not cancellation)"
                                    (outcomeIsResponseCode complete.outcome 200)
                                  reporter.checkEq "ASYNC13 onClientComplete retries" 0
                                    complete.retries
                                  reporter.checkEq "ASYNC13 onClientComplete redirects" 0
                                    complete.redirects
                                  reporter.checkEq
                                    "ASYNC13 onClientComplete response bytes equal payload increments"
                                    payloadTotal complete.bytes.responseBytes
                                  reporter.checkEq
                                    "ASYNC13 onClientComplete request bytes are zero" 0
                                    complete.bytes.requestBytes
                              | _ => pure ()
            finally
              closeAsync reporter "ASYNC13 final close" transport

/-! ## ASYNC14 -/

private structure Async14First where
  startLane : Option Nat := none
  bufferedError : Option String := none
  bufferedStatus : Nat := 0
  bufferedBody : String := ""
  openError : Option String := none
  headStatus : Nat := 0
  firstError : Option String := none
  firstPiece : String := ""
  firstIsData : Bool := false
  ready : Bool := false

private structure Async14Opened where
  info : Async14First := {}
  stream? : Option (Blob.Stream AsyncM) := none

private structure Async14Result where
  first : Async14First := {}
  endLane : Option Nat := none
  streamError : Option String := none
  data : Array ByteArray := #[]
  dataCount : Nat := 0
  allNonEmpty : Bool := true
  trailers : Array (Array TrailerPair) := #[]
  tags : Array String := #[]
  terminated : Bool := false
  closeError : Option String := none
  controlError : Option String := none
  controlStatus : Nat := 0
  controlBody : String := ""

private def async14Task (executor : CheckExecutor) (transport : Async) (port : Nat)
    (localMarker : LeanIn.Task.Local) (firstReady : LeanIn.Task.Join Async14First)
    (gate : LeanIn.Task.Join Unit) : LeanIn.Task.Async Async14Result := do
  let startLane ← laneWorker?
  let base : Async14First := { startLane := startLane }
  let fixed ← LeanIn.Task.Async.withLocal localMarker
    (bufferedTask transport (requestFor port "/fixed"))
  match fixed with
  | .error error => do
      let info := { base with bufferedError := some (reprStr error) }
      let _ ← LeanIn.Task.Async.ofIO
        (LeanIn.Task.Join.resolve firstReady (LeanIn.Runtime.sharedPush executor) info)
      let endLane ← laneWorker?
      pure { first := info, endLane := endLane }
  | .ok response => do
      let buffered := { base with
        bufferedStatus := response.status.code,
        bufferedBody := textOf response.body }
      let opened ← LeanIn.Task.Async.withLocal localMarker
        (streamingTask transport (requestFor port "/streamed"))
      match opened with
      | .error error => do
          let info := { buffered with openError := some (reprStr error) }
          let _ ← LeanIn.Task.Async.ofIO
            (LeanIn.Task.Join.resolve firstReady (LeanIn.Runtime.sharedPush executor) info)
          let endLane ← laneWorker?
          pure { first := info, endLane := endLane }
      | .ok stream => do
          let headStatus := stream.response.status.code
          let first ← LeanIn.Task.Async.withLocal localMarker
            (nextTask transport stream)
          match first with
          | .error error => do
              let info := { buffered with
                headStatus := headStatus,
                firstError := some (reprStr error) }
              let _ ← LeanIn.Task.Async.ofIO
                (LeanIn.Task.Join.resolve firstReady (LeanIn.Runtime.sharedPush executor) info)
              let endLane ← laneWorker?
              pure { first := info, endLane := endLane }
          | .ok none => do
              let info := { buffered with
                headStatus := headStatus,
                firstError := some "the streamed exchange ended before any data piece" }
              let _ ← LeanIn.Task.Async.ofIO
                (LeanIn.Task.Join.resolve firstReady (LeanIn.Runtime.sharedPush executor) info)
              let endLane ← laneWorker?
              pure { first := info, endLane := endLane }
          | .ok (some (.trailers _)) => do
              let info := { buffered with
                headStatus := headStatus,
                firstError := some
                  "the streamed exchange delivered trailers before any data piece" }
              let _ ← LeanIn.Task.Async.ofIO
                (LeanIn.Task.Join.resolve firstReady (LeanIn.Runtime.sharedPush executor) info)
              let endLane ← laneWorker?
              pure { first := info, endLane := endLane }
          | .ok (some (.data bytes)) => do
              let info := { buffered with
                headStatus := headStatus,
                firstPiece := textOf bytes,
                firstIsData := true,
                ready := true }
              let _ ← LeanIn.Task.Async.ofIO
                (LeanIn.Task.Join.resolve firstReady (LeanIn.Runtime.sharedPush executor) info)
              let _ ← awaitJoinCell gate
              let drained ← LeanIn.Task.Async.withLocal localMarker
                (drainStream transport stream {})
              let closed ← LeanIn.Task.Async.withLocal localMarker
                (closeTask transport stream)
              let control ← bufferedTask transport (requestFor port "/fixed")
              let endLane ← laneWorker?
              let closeError? : Option String :=
                match closed with
                | .error error => some (reprStr error)
                | .ok () => none
              let controlError? : Option String :=
                match control with
                | .error error => some (reprStr error)
                | .ok _ => none
              let controlStatus :=
                match control with
                | .ok response => response.status.code
                | .error _ => 0
              let controlBody :=
                match control with
                | .ok response => textOf response.body
                | .error _ => ""
              match drained with
              | .error error =>
                  pure { first := info, endLane := endLane,
                         streamError := some (reprStr error),
                         closeError := closeError?,
                         controlError := controlError?,
                         controlStatus := controlStatus,
                         controlBody := controlBody }
              | .ok result =>
                  pure { first := info, endLane := endLane,
                         data := result.data, dataCount := result.dataCount,
                         allNonEmpty := result.allNonEmpty,
                         trailers := result.trailers, tags := result.tags,
                         terminated := result.terminated,
                         closeError := closeError?,
                         controlError := controlError?,
                         controlStatus := controlStatus,
                         controlBody := controlBody }

private def checkAsync14 (reporter : Reporter) (executable : String) : IO Unit := do
  let executor ← freshExecutor 1
  withPeer reporter "ASYNC14 peer" executable fun peer => withCarriers executor do
    let role? := Http.Telemetry.DestinationRole.of? "storage.read"
    reporter.check "ASYNC14 fixture role is some storage.read"
      (match role? with
       | some role => role.text == "storage.read"
       | none => false)
    let markerTrace : LeanIn.TraceContext :=
      { traceIdHi := 0x1111111111111111, traceIdLo := 0x2222222222222222,
        spanId := 0x3333333333333333, flags := 1, traceState := "vendor=abc" }
    let expectedTrace? := expectedTraceOfTypedMarker markerTrace
    reporter.check "ASYNC14 expected telemetry trace context derives from marker"
      expectedTrace?.isSome
    match role?, expectedTrace? with
    | some role, some expectedTrace => do
        let localMarker : LeanIn.Task.Local := { traceContext := markerTrace }
        let log ← IO.mkRef (#[] : Array TelemetryRecord)
        let config : Async.Config :=
          { telemetry := recordingObserver log, destinationRole := some role }
        match ← createAsync reporter "ASYNC14" executor config with
        | none => pure ()
        | some transport => do
            try
              let firstReady ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Async14First))
              let gate ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
              match ← spawnLane reporter "ASYNC14 lane task placement" executor 0
                  (async14Task executor transport peer.port localMarker firstReady gate) with
              | none => pure ()
              | some task => do
                  match ← awaitCellValue reporter "ASYNC14 first ready" firstReady with
                  | none => pure ()
                  | some info => do
                      reporter.checkEq "ASYNC14 task starts on worker 0"
                        (some 0 : Option Nat) info.startLane
                      match info.bufferedError with
                      | some detail => reporter.fail "ASYNC14 marked buffered /fixed" detail
                      | none => do
                          reporter.checkEq
                            "ASYNC14 marked buffered status is 200" 200 info.bufferedStatus
                          reporter.checkEq
                            "ASYNC14 marked buffered body is hello" "hello"
                            info.bufferedBody
                      match info.openError with
                      | some detail =>
                          reporter.fail "ASYNC14 streaming /streamed open" detail
                      | none =>
                          reporter.checkEq
                            "ASYNC14 stream head status is 200 before a body pull" 200
                            info.headStatus
                      match info.firstError with
                      | some detail => reporter.fail "ASYNC14 first data piece" detail
                      | none => do
                          reporter.check "ASYNC14 first piece is a data piece"
                            info.firstIsData
                          reporter.checkEq
                            "ASYNC14 first piece before NEXT is hello" "hello"
                            info.firstPiece
                      if info.ready then do
                        writeControlLine peer "NEXT"
                        resolveOnLane executor 0 gate ()
                      match ← awaitCellValue reporter "ASYNC14 task result" task.cell with
                      | none => pure ()
                      | some result => do
                          reporter.checkEq "ASYNC14 task finishes on worker 0"
                            (some 0 : Option Nat) result.endLane
                          match result.streamError with
                          | some detail => reporter.fail "ASYNC14 streamed drain" detail
                          | none => do
                              let fullBody :=
                                textOf (result.data.foldl (· ++ ·) ByteArray.empty)
                              reporter.checkEq
                                "ASYNC14 remaining streamed data concatenates to space-world"
                                " world" fullBody
                              reporter.checkEq "ASYNC14 exactly one trailer section" 1
                                result.trailers.size
                              let trailerFields := result.trailers.toList.flatMap (·.toList)
                              reporter.checkEq "ASYNC14 trailer fields are X-Trailer=yes"
                                [({ name := "X-Trailer", value := "yes" } : TrailerPair)]
                                trailerFields
                              reporter.check
                                "ASYNC14 trailer arrives after the remaining data"
                                (match result.tags.back? with
                                 | some tag => tag == "trailers:X-Trailer=yes"
                                 | none => false)
                              reporter.check "ASYNC14 stream terminates with none"
                                result.terminated
                          match result.closeError with
                          | some detail => reporter.fail "ASYNC14 stream close" detail
                          | none => reporter.pass "ASYNC14 stream close returns ok"
                          match result.controlError with
                          | some detail =>
                              reporter.fail "ASYNC14 unmarked control /fixed" detail
                          | none => do
                              reporter.checkEq
                                "ASYNC14 control buffered status is 200" 200
                                result.controlStatus
                              reporter.checkEq
                                "ASYNC14 control buffered body is hello" "hello"
                                result.controlBody
                          expectCloseNone reporter "ASYNC14 close returns none" transport
                          let events ← stopAndDrainEvents reporter "ASYNC14 peer drain" peer
                          let accepts := events.filter fun event => event.kind == "ACCEPT"
                          let requests := events.filter fun event => event.kind == "REQUEST"
                          reporter.checkEq "ASYNC14 peer records three requests" 3
                            requests.size
                          reporter.check
                            "ASYNC14 request paths are /fixed then /streamed then /fixed"
                            (requests.toList.map (·.path) ==
                              ["/fixed", "/streamed", "/fixed"])
                          reporter.check "ASYNC14 every request binds an ACCEPT row"
                            (requests.all fun request =>
                              accepts.any fun accept =>
                                accept.acceptId == request.acceptId)
                          reporter.check
                            "ASYNC14 request ordinals are consistent with keep-alive reuse"
                            (accepts.toList.all fun accept =>
                              let ordinals := (requests.toList.filter fun request =>
                                request.acceptId == accept.acceptId).map (·.ordinal)
                              ordinals == (List.range ordinals.length).map (· + 1))
                          let records ← log.get
                          let lifecycle := lifecycleRecords records
                          reporter.checkEq
                            "ASYNC14 lifecycle records are three complete lifecycles" 15
                            lifecycle.size
                          let blockA := (lifecycle.toList.take 5).toArray
                          let blockB := ((lifecycle.toList.drop 5).take 5).toArray
                          let blockC := ((lifecycle.toList.drop 10).take 5).toArray
                          let _ ← checkLifecycleBlock reporter "ASYNC14 marked buffered"
                            blockA role (some expectedTrace)
                          let _ ← checkLifecycleBlock reporter "ASYNC14 marked streaming"
                            blockB role (some expectedTrace)
                          let _ ← checkLifecycleBlock reporter "ASYNC14 unmarked control"
                            blockC role none
                          checkCompleteOutcomeCode reporter
                            "ASYNC14 marked buffered complete" blockA 200
                          checkCompleteOutcomeCode reporter
                            "ASYNC14 marked streaming complete" blockB 200
                          checkCompleteOutcomeCode reporter
                            "ASYNC14 unmarked control complete" blockC 200
            finally
              closeAsync reporter "ASYNC14 final close" transport
    | _, _ =>
        reporter.fail "ASYNC14 trace fixture" "marker did not derive a telemetry trace context"

/-! ## Entry point -/

def run (args : List String) : IO UInt32 := do
  let httpPeer ←
    match args with
    | peer :: _ => pure peer
    | [] => throw (IO.userError
      "usage: blob-transport-leanin-async-check <http peer> <h2c peer>")
  let h2cPeer ←
    match args with
    | _ :: peer :: _ => pure peer
    | _ => throw (IO.userError
      "usage: blob-transport-leanin-async-check <http peer> <h2c peer>")
  let reporter ← Reporter.new
  checkAsync1 reporter httpPeer
  checkAsync2 reporter httpPeer
  checkAsync3 reporter h2cPeer
  checkAsync4 reporter httpPeer
  checkAsync5 reporter h2cPeer
  checkAsync6 reporter httpPeer
  checkAsync7 reporter httpPeer
  checkAsync8 reporter httpPeer
  checkAsync9 reporter httpPeer
  checkAsync10 reporter httpPeer
  checkAsync11 reporter httpPeer
  checkAsync12 reporter httpPeer
  checkAsync13 reporter httpPeer
  checkAsync14 reporter httpPeer
  let failures ← reporter.failures.get
  let total ← reporter.total.get
  if failures == 0 then
    IO.println s!"{total} checks passed"
    pure 0
  else do
    IO.println s!"{failures} of {total} checks failed"
    pure 1

end BlobTransportLeaninAsyncCheck

def main (args : List String) : IO UInt32 :=
  BlobTransportLeaninAsyncCheck.run args
