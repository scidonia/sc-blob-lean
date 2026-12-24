/-
  The pooled LeanIn transport loopback contracts.

  A downstream consumer imports the published module root `BlobTransportLeanin` and drives
  `Blob.Transport.streaming` and `Blob.Transport.buffered` in `Blob.Transport.Leanin.PooledM`
  over a pool constructed by `Blob.Transport.Leanin.Pooled.create`. Every scenario starts one
  fresh scripted loopback peer (`peer.c`, bound only to `127.0.0.1`):

  * POOL1: a streamed `/streamed` exchange yields the 200 head before any body pull, the first
    data piece `hello` while the peer is still gated on `NEXT`, then the remaining data
    concatenating to ` world`, the exact trailer field `X-Trailer: yes`, and finally `none`;
  * POOL2: closing a partially read `/abandon` stream makes the peer report `CLOSED` for that
    accept, and a later pooled buffered `/fixed` exchange succeeds on a distinct accept with no
    second request on the abandoned accept;
  * POOL3: a streamed `/streamed` exchange drained to `none` leaves its carrier reusable, so a
    following buffered `/fixed` exchange through the same pool shares the single accept record
    (ordinals 1 and 2 on one accept id).

  The peer's structured `ACCEPT`/`REQUEST`/`CLOSED` records are parsed and bound by accept id,
  ordinal, and path; assertions compare parsed values, not tokens in concatenated text. The
  peer's stdin `NEXT` line and `CLOSED` record are the synchronisation points; timeouts are
  watchdogs only and no assertion depends on elapsed time.
-/
import Blob.S3
import BlobTransportLeanin
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Clock
import LeanIn.Runtime.Io
import LeanIn.Sched.Executor
import LeanIn.Task.Error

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

/-- Run an action on the calling thread — the carrier loop's owner thread — and report any
IO error as a case failure. Carrier-loop operations must stay on the thread that opened the
loop, so this does not move the action to another task. -/
private def onLoop {α : Type} (reporter : Reporter) (label : String)
    (action : IO α) : IO (Option α) := do
  try
    pure (some (← action))
  catch error => do
    reporter.fail label (toString error)
    pure none

private def requestFor (port : Nat) (path : String) : Http.Request :=
  { method := .get
    url := { scheme := "http", host := "127.0.0.1", port := some port, path } }

private abbrev CheckExecutor := LeanIn.Runtime.Executor 256

private def leaninConfig : TransportLeanin.Config :=
  { connectTimeout := Std.Time.Millisecond.Offset.ofNat 5000 }

private def newStop : IO (LeanIn.Task.Task Unit) := do
  let cell ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let token ← LeanIn.Task.Cancel.new
  pure { cell, token }

private def liveControls : IO TransportLeanin.Controls := do
  let hooks ← LeanIn.Runtime.Hooks.new
  pure { hooks := hooks
         clock := LeanIn.Runtime.Clock.live hooks
         stop := ← newStop }

private def poolConfig : Http.Session.Pool.Config TransportLeanin.Error :=
  { maxIdlePerOrigin := 1, now := pure 0 }

/-- Collected increments after the first data piece: the remaining data pieces and the trailer
sections in the order they arrived. -/
private structure Remaining where
  data : Array ByteArray := #[]
  trailers : Array (Array TrailerPair) := #[]
  tags : Array String := #[]

private partial def drainRemaining (reporter : Reporter) (label : String) (pool : Pooled)
    (stream : Blob.Stream PooledM) (acc : Remaining) : IO (Except String Remaining) := do
  match ← onLoop reporter (label ++ ": next") (runPooled pool stream.next) with
  | none => pure (.error "the stream pull did not complete")
  | some (.error error) => pure (.error (reprStr error))
  | some (.ok none) => pure (.ok acc)
  | some (.ok (some piece)) =>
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
  match ← onLoop reporter (label ++ ": open stream")
      (runPooled pool (Blob.Transport.streaming request)) with
  | none => pure none
  | some (.error error) => do
      reporter.fail (label ++ ": open stream") (reprStr error)
      pure none
  | some (.ok stream) => do
      reporter.checkEq (label ++ ": head status is 200 before any body pull") 200
        stream.response.status.code
      match ← onLoop reporter (label ++ ": first next") (runPooled pool stream.next) with
      | none => pure none
      | some (.error error) => do
          reporter.fail (label ++ ": first next") (reprStr error)
          pure none
      | some (.ok none) => do
          reporter.fail (label ++ ": first next") "expected data piece hello, got end"
          pure none
      | some (.ok (some (.trailers _))) => do
          reporter.fail (label ++ ": first next") "expected data piece hello, got trailers"
          pure none
      | some (.ok (some (.data bytes))) => do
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

/-! ## POOL1 -/

private def checkPool1 (reporter : Reporter) (lp : LeanIn.Runtime.Io.CarrierLoop)
    (executor : CheckExecutor) (executable : String) : IO Unit :=
  withPeer reporter executable fun peer => do
    let pool ← Pooled.create poolConfig leaninConfig executor lp liveControls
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
        match ← expectAccept reporter "POOL1 peer accept" peer with
        | none => pure ()
        | some acceptId =>
            match ← expectRequest reporter "POOL1 peer request" peer with
            | none => pure ()
            | some request => do
                reporter.checkEq "POOL1 request accept id" acceptId request.acceptId
                reporter.checkEq "POOL1 request ordinal" 1 request.ordinal
                reporter.checkEq "POOL1 request path" "/streamed" request.path

/-! ## POOL2 -/

private def checkPool2 (reporter : Reporter) (lp : LeanIn.Runtime.Io.CarrierLoop)
    (executor : CheckExecutor) (executable : String) : IO Unit :=
  withPeer reporter executable fun peer => do
    let pool ← Pooled.create poolConfig leaninConfig executor lp liveControls
    let abandonRequest := requestFor peer.port "/abandon"
    match ← onLoop reporter "POOL2 open abandon stream"
        (runPooled pool (Blob.Transport.streaming abandonRequest)) with
    | none => pure ()
    | some (.error error) => reporter.fail "POOL2 open abandon stream" (reprStr error)
    | some (.ok stream) => do
        reporter.checkEq "POOL2 abandon head status is 200" 200 stream.response.status.code
        match ← onLoop reporter "POOL2 first abandon piece" (runPooled pool stream.next) with
        | none => pure ()
        | some (.error error) => reporter.fail "POOL2 first abandon piece" (reprStr error)
        | some (.ok (some (.data bytes))) => do
            reporter.checkEq "POOL2 first abandon piece is hello" "hello" (textOf bytes)
            match ← onLoop reporter "POOL2 close abandoned stream"
                (runPooled pool stream.close) with
            | none => pure ()
            | some () => do
                match ← expectAccept reporter "POOL2 abandoned accept" peer with
                | none => pure ()
                | some abandonedId => do
                    match ← expectRequest reporter "POOL2 abandoned request" peer with
                    | none => pure ()
                    | some abandonRecord => do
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
                            match ← onLoop reporter "POOL2 later buffered exchange"
                                (runPooled pool (Blob.Transport.buffered fixedRequest)) with
                            | none => pure ()
                            | some (.error error) =>
                                reporter.fail "POOL2 later buffered exchange" (reprStr error)
                            | some (.ok response) => do
                                reporter.checkEq "POOL2 later buffered status" 200
                                  response.status.code
                                reporter.checkEq "POOL2 later buffered body" "hello"
                                  (textOf response.body)
                                match ← expectAccept reporter "POOL2 second accept" peer with
                                | none => pure ()
                                | some secondId => do
                                    reporter.check
                                      "POOL2 later exchange uses a distinct accept"
                                      (secondId != abandonedId)
                                    match ← expectRequest reporter "POOL2 later request" peer with
                                    | none => pure ()
                                    | some laterRecord => do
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
        | some (.ok none) =>
            reporter.fail "POOL2 first abandon piece" "the stream ended before any data"
        | some (.ok (some (.trailers _))) =>
            reporter.fail "POOL2 first abandon piece" "expected data, got trailers"

/-! ## POOL3 -/

private def checkPool3 (reporter : Reporter) (lp : LeanIn.Runtime.Io.CarrierLoop)
    (executor : CheckExecutor) (executable : String) : IO Unit :=
  withPeer reporter executable fun peer => do
    let pool ← Pooled.create poolConfig leaninConfig executor lp liveControls
    match ← readStreamedToEnd reporter "POOL3" peer pool with
    | none => pure ()
    | some (first, remaining) => do
        let full := remaining.data.foldl (· ++ ·) first
        reporter.checkEq "POOL3 streamed body completed" "hello world" (textOf full)
        let fixedRequest := requestFor peer.port "/fixed"
        match ← onLoop reporter "POOL3 buffered exchange through same pool"
            (runPooled pool (Blob.Transport.buffered fixedRequest)) with
        | none => pure ()
        | some (.error error) =>
            reporter.fail "POOL3 buffered exchange through same pool" (reprStr error)
        | some (.ok response) => do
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

/-! ## Entry point -/

def run (args : List String) : IO UInt32 := do
  let executable ←
    match args.head? with
    | some path => pure path
    | none => throw (IO.userError
      "usage: blob-transport-leanin-pooled-check <path to the compiled pooled peer>")
  let reporter ← Reporter.new
  let executor ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  -- Each scenario owns one carrier loop for its exchange lifecycle, as the pinned TCP client is
  -- owner-affine; one fresh peer and one fresh pool are used per scenario.
  LeanIn.Runtime.withCarrierLoop fun lp => checkPool1 reporter lp executor executable
  LeanIn.Runtime.withCarrierLoop fun lp => checkPool2 reporter lp executor executable
  LeanIn.Runtime.withCarrierLoop fun lp => checkPool3 reporter lp executor executable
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
