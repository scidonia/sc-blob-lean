/-
  The LeanIn download loopback contracts.

  A downstream consumer imports `BlobTransferLeanin.Download` and `BlobTransportLeanin` and drives
  `Blob.Transfer.Leanin.download` on the carrier loop's owner thread inside
  `LeanIn.Runtime.withCarrierLoop` over a pool created by `Blob.Transport.Leanin.Pooled.create`.
  Every case starts one fresh scripted loopback peer (`peer.c`, bound only to `127.0.0.1`) and a
  fresh temporary destination directory:

  * DL1: a declared-length download writes the three planned ranges at their offsets, commits
    the temporary file into place, and records exactly the range pair set with no HEAD;
  * DL2: an omitted length issues one signed HEAD and returns its ETag, a supplied length issues
    no HEAD, and a HEAD without Content-Length is refused before any file or range request;
  * DL3: a single whole-object 200 is accepted, while a partial-range 200, wrong or missing
    Content-Range, mismatched Content-Length, and short or long chunked bodies each return a
    typed range failure for range 1 and leave no destination or temporary file.

  The peer's structured `REQUEST` records are parsed and bound by method, path, and Range header;
  assertions compare parsed values and file bytes, not tokens in concatenated text. Timeouts are
  watchdogs only and no assertion depends on elapsed time.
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

namespace BlobTransferLeaninDownloadCheck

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

private def stopPeerBestEffort (peer : Peer) : IO Unit := do
  try peer.child.kill catch _ => pure ()
  try let _ ← peer.child.wait catch _ => pure ()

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

/-- Ask the peer to stop after flushing its records, then read every remaining record line up to
end of output. All requests the download made were answered before it returned, so the peer has
already emitted their records before this runs. -/
private def stopPeerAndCollect (peer : Peer) : IO (Array String) := do
  try
    peer.child.stdin.putStr "QUIT\n"
    peer.child.stdin.flush
  catch _ => pure ()
  let mut lines : Array String := #[]
  let mut done := false
  while !done do
    match ← readLineFrom peer.child.stdout 4096 5000 with
    | none => done := true
    | some line =>
        if line.isEmpty then done := true
        else lines := lines.push line
  pure lines

/-! ## Structured peer records -/

structure PeerEvent where
  kind : String
  acceptId : Nat
  ordinal : Nat := 0
  method : String := ""
  path : String := ""
  range : String := ""

private def parseEventLine (line : String) : Except String PeerEvent :=
  let fields := (line.trimAscii.toString).splitOn " "
  match fields with
  | ["REQUEST", accept, ordinal, method, path, range] =>
      match accept.toNat?, ordinal.toNat? with
      | some acceptId, some ord =>
          pure { kind := "REQUEST", acceptId, ordinal := ord, method, path, range }
      | _, _ => .error s!"unparsed peer line {reprStr line}"
  | ["CLOSED", accept] =>
      match accept.toNat? with
      | some acceptId => pure { kind := "CLOSED", acceptId }
      | none => .error s!"unparsed peer line {reprStr line}"
  | _ => .error s!"unparsed peer line {reprStr line}"

private def parseEvents (lines : Array String) : Except String (Array PeerEvent) := do
  let mut events : Array PeerEvent := #[]
  for line in lines do
    let text := (line.trimAscii.toString)
    if !text.isEmpty then
      events := events.push (← parseEventLine text)
  pure events

private def requestEvents (events : Array PeerEvent) : Array PeerEvent :=
  events.filter fun event => event.kind == "REQUEST"

private def parsePair (value : String) : Option (Nat × Nat) :=
  let text := value.trimAscii.toString
  if !text.startsWith "bytes=" then
    none
  else
    let body := (text.drop 6).toString
    match body.splitOn "-" with
    | [first, last] =>
        match first.toNat?, last.toNat? with
        | some a, some b => some (a, b)
        | _, _ => none
    | _ => none

private def sortPairs (pairs : List (Nat × Nat)) : List (Nat × Nat) :=
  pairs.mergeSort fun a b => a.1 < b.1

private def checkNoHead (reporter : Reporter) (label : String)
    (requests : Array PeerEvent) : IO Unit :=
  reporter.check (label ++ " no HEAD request")
    (requests.all fun request => request.method != "HEAD")

private def checkRequestsAll (reporter : Reporter) (label : String)
    (requests : Array PeerEvent) (method path : String) : IO Unit :=
  reporter.check (label ++ s!" every request is {method} {path}")
    (requests.all fun request => request.method == method && request.path == path)

private def checkRangeSet (reporter : Reporter) (label : String)
    (requests : Array PeerEvent) (expected : List (Nat × Nat)) : IO Unit := do
  let parsed := requests.map fun request => parsePair request.range
  reporter.check (label ++ " every request carries a parsable Range header")
    (parsed.all fun pair => pair.isSome)
  let pairs := parsed.filterMap id
  reporter.check (label ++ " one Range header per request")
    (pairs.size == requests.size && pairs.size == expected.length)
  reporter.checkEq (label ++ " Range pair set") (sortPairs expected.eraseDups)
    (sortPairs pairs.toList.eraseDups)

/-! ## Runtime setup and shared assertions -/

private abbrev Executor := LeanIn.Runtime.Executor 256

private def leaninConfig : TransportLeanin.Config :=
  { connectTimeout := Std.Time.Millisecond.Offset.ofNat 5000 }

private def poolConfig : Http.Session.Pool.Config TransportLeanin.Error :=
  { maxIdlePerOrigin := 1, now := pure 0 }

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

private def runDownload (peer : Peer) (dir : System.FilePath) (env : FileEnv)
    (lp : LeanIn.Runtime.Io.CarrierLoop) (executor : Executor)
    (declaredLength : Option Nat) (chunkSize : Nat := 4) :
    IO (Except DownloadFailure DownloadResult) := do
  let pooled ← Pooled.create poolConfig leaninConfig executor lp liveControls
  let request : DownloadRequest :=
    { client := clientFor peer.port
      object := { bucket := "bucket", key := "key" }
      destination := (dir / "object.bin").toString
      options := { chunkSize := chunkSize, concurrency := 1, temporarySuffix := ".part" }
      declaredLength := declaredLength }
  download pooled env executor lp request

private def textOf (bytes : ByteArray) : String :=
  String.fromUTF8? bytes |>.getD s!"<{bytes.size} octets>"

private def withScenario (reporter : Reporter) (label : String) (executable : String)
    (mode : String)
    (body : Peer → System.FilePath → FileEnv → LeanIn.Runtime.Io.CarrierLoop → IO Unit)
    : IO Unit := do
  let dir ← IO.FS.createTempDir
  let peerRef ← IO.mkRef (none : Option Peer)
  let poolRef ← IO.mkRef (none : Option LeanIn.Runtime.BlockingPool)
  try
    let peer ← startPeer executable mode
    peerRef.set (some peer)
    let pool ← LeanIn.Runtime.BlockingPool.new 1
    poolRef.set (some pool)
    let hooks ← LeanIn.Runtime.Hooks.new
    let env : FileEnv := { pool := pool, hooks := hooks }
    let outcome ←
      try
        LeanIn.Runtime.withCarrierLoop fun lp => body peer dir env lp
        pure (none : Option IO.Error)
      catch error => pure (some error)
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
    | some peer => stopPeerBestEffort peer
    | none => pure ()
    try IO.FS.removeDirAll dir catch _ => pure ()

private def checkResultOk (reporter : Reporter) (label : String)
    (outcome : Except DownloadFailure DownloadResult) (bytesWritten rangeCount : Nat)
    (etag : Option String) : IO Unit :=
  match outcome with
  | .ok result => do
      reporter.checkEq (label ++ " result.bytesWritten") bytesWritten result.bytesWritten
      reporter.checkEq (label ++ " result.rangeCount") rangeCount result.rangeCount
      reporter.checkEq (label ++ " result.etag") etag result.etag
  | .error failure =>
      reporter.fail (label ++ " result is ok") (reprStr failure)

private def checkDestination (reporter : Reporter) (label : String) (dir : System.FilePath)
    (expected : String) : IO Unit := do
  let dest := dir / "object.bin"
  let present ← System.FilePath.pathExists dest
  reporter.check (label ++ " destination exists") present
  if present then do
    let bytes ← IO.FS.readBinFile dest
    if bytes == expected.toUTF8 then
      reporter.pass (label ++ " destination bytes")
    else
      reporter.fail (label ++ " destination bytes")
        s!"expected {repr expected}, got {repr (textOf bytes)}"

private def checkAbsent (reporter : Reporter) (label : String)
    (path : System.FilePath) : IO Unit := do
  let present ← System.FilePath.pathExists path
  if !present then
    reporter.pass (label ++ " absent")
  else
    reporter.fail (label ++ " absent") s!"{path} exists"

private def checkRangeFailure (reporter : Reporter) (label : String)
    (outcome : Except DownloadFailure DownloadResult) : IO Unit :=
  match outcome with
  | .error (.range failure) => do
      reporter.checkEq (label ++ " range failure index") 1 failure.index
      reporter.checkEq (label ++ " range failure range") { offset := 4, length := 4 }
        failure.range
      match failure.failure with
      | .object (.build _) =>
          reporter.pass (label ++ " range failure is .object (.build _)")
      | other =>
          reporter.fail (label ++ " range failure is .object (.build _)") (reprStr other)
  | other =>
      reporter.fail (label ++ " result is .error (.range _)") (reprStr other)

/-! ## DL1 -/

private def checkDl1 (reporter : Reporter) (executable : String) (executor : Executor) :
    IO Unit :=
  withScenario reporter "DL1" executable "good11"
      fun peer dir env lp => do
    let outcome ← runDownload peer dir env lp executor (some 11)
    let lines ← stopPeerAndCollect peer
    match parseEvents lines with
    | .error detail => reporter.fail "DL1 peer records" detail
    | .ok events => do
        let requests := requestEvents events
        checkResultOk reporter "DL1" outcome 11 3 none
        checkDestination reporter "DL1" dir "hello world"
        checkAbsent reporter "DL1 temporary path" (dir / "object.bin.part")
        checkNoHead reporter "DL1" requests
        reporter.checkEq "DL1 request count is 3" 3 requests.size
        checkRequestsAll reporter "DL1" requests "GET" "/bucket/key"
        checkRangeSet reporter "DL1" requests [(0, 3), (4, 7), (8, 10)]

/-! ## DL2 -/

private def checkDl2Omitted (reporter : Reporter) (executable : String)
    (executor : Executor) : IO Unit :=
  withScenario reporter "DL2.1" executable "good11"
      fun peer dir env lp => do
    let outcome ← runDownload peer dir env lp executor none
    let lines ← stopPeerAndCollect peer
    match parseEvents lines with
    | .error detail => reporter.fail "DL2.1 peer records" detail
    | .ok events => do
        let requests := requestEvents events
        let heads := requests.filter fun request => request.method == "HEAD"
        let gets := requests.filter fun request => request.method == "GET"
        checkResultOk reporter "DL2.1" outcome 11 3 (some "\"etag-a\"")
        checkDestination reporter "DL2.1" dir "hello world"
        checkAbsent reporter "DL2.1 temporary path" (dir / "object.bin.part")
        reporter.checkEq "DL2.1 request count is 4" 4 requests.size
        reporter.checkEq "DL2.1 HEAD count is 1" 1 heads.size
        reporter.checkEq "DL2.1 GET count is 3" 3 gets.size
        checkRequestsAll reporter "DL2.1 HEAD" heads "HEAD" "/bucket/key"
        reporter.check "DL2.1 HEAD carries no Range header"
          (heads.all fun request => request.range == "-")
        checkRequestsAll reporter "DL2.1 GET" gets "GET" "/bucket/key"
        checkRangeSet reporter "DL2.1" gets [(0, 3), (4, 7), (8, 10)]

private def checkDl2Supplied (reporter : Reporter) (executable : String)
    (executor : Executor) : IO Unit :=
  withScenario reporter "DL2.2" executable "good11"
      fun peer dir env lp => do
    let outcome ← runDownload peer dir env lp executor (some 11)
    let lines ← stopPeerAndCollect peer
    match parseEvents lines with
    | .error detail => reporter.fail "DL2.2 peer records" detail
    | .ok events => do
        let requests := requestEvents events
        checkResultOk reporter "DL2.2" outcome 11 3 none
        checkDestination reporter "DL2.2" dir "hello world"
        checkAbsent reporter "DL2.2 temporary path" (dir / "object.bin.part")
        checkNoHead reporter "DL2.2" requests
        reporter.checkEq "DL2.2 request count is 3" 3 requests.size
        checkRequestsAll reporter "DL2.2" requests "GET" "/bucket/key"
        checkRangeSet reporter "DL2.2" requests [(0, 3), (4, 7), (8, 10)]

private def checkDl2MissingLength (reporter : Reporter) (executable : String)
    (executor : Executor) : IO Unit :=
  withScenario reporter "DL2.3" executable "head-no-length11"
      fun peer dir env lp => do
    let outcome ← runDownload peer dir env lp executor none
    let lines ← stopPeerAndCollect peer
    match parseEvents lines with
    | .error detail => reporter.fail "DL2.3 peer records" detail
    | .ok events => do
        let requests := requestEvents events
        let heads := requests.filter fun request => request.method == "HEAD"
        let gets := requests.filter fun request => request.method == "GET"
        match outcome with
        | .error (.failure (.object (.build _))) =>
            reporter.pass "DL2.3 result is .error (.failure (.object (.build _)))"
        | other =>
            reporter.fail "DL2.3 result is .error (.failure (.object (.build _)))"
              (reprStr other)
        checkAbsent reporter "DL2.3 destination path" (dir / "object.bin")
        checkAbsent reporter "DL2.3 temporary path" (dir / "object.bin.part")
        reporter.checkEq "DL2.3 request count is 1" 1 requests.size
        reporter.checkEq "DL2.3 HEAD count is 1" 1 heads.size
        reporter.checkEq "DL2.3 GET count is 0" 0 gets.size
        checkRequestsAll reporter "DL2.3 HEAD" heads "HEAD" "/bucket/key"

/-! ## DL3 -/

private def checkDl3WholeObject (reporter : Reporter) (executable : String)
    (executor : Executor) : IO Unit :=
  withScenario reporter "DL3.1" executable "dl3-1"
      fun peer dir env lp => do
    let outcome ← runDownload peer dir env lp executor (some 4) 4
    let lines ← stopPeerAndCollect peer
    match parseEvents lines with
    | .error detail => reporter.fail "DL3.1 peer records" detail
    | .ok events => do
        let requests := requestEvents events
        checkResultOk reporter "DL3.1" outcome 4 1 none
        checkDestination reporter "DL3.1" dir "abcd"
        checkAbsent reporter "DL3.1 temporary path" (dir / "object.bin.part")
        checkNoHead reporter "DL3.1" requests
        reporter.checkEq "DL3.1 request count is 1" 1 requests.size
        checkRequestsAll reporter "DL3.1" requests "GET" "/bucket/key"
        checkRangeSet reporter "DL3.1" requests [(0, 3)]

private def checkDl3Refused (reporter : Reporter) (executable : String)
    (executor : Executor) (label mode : String) : IO Unit :=
  withScenario reporter label executable mode
      fun peer dir env lp => do
    let outcome ← runDownload peer dir env lp executor (some 8) 4
    let lines ← stopPeerAndCollect peer
    match parseEvents lines with
    | .error detail => reporter.fail (label ++ " peer records") detail
    | .ok events => do
        let requests := requestEvents events
        checkRangeFailure reporter label outcome
        checkAbsent reporter (label ++ " destination path") (dir / "object.bin")
        checkAbsent reporter (label ++ " temporary path") (dir / "object.bin.part")
        checkNoHead reporter label requests
        reporter.checkEq (label ++ " request count is 2") 2 requests.size
        checkRequestsAll reporter label requests "GET" "/bucket/key"
        checkRangeSet reporter label requests [(0, 3), (4, 7)]

/-! ## Entry point -/

def run (args : List String) : IO UInt32 := do
  let executable ←
    match args.head? with
    | some path => pure path
    | none => throw (IO.userError
      "usage: blob-transfer-leanin-download-check <path to the compiled download peer>")
  let reporter ← Reporter.new
  let executor ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  checkDl1 reporter executable executor
  checkDl2Omitted reporter executable executor
  checkDl2Supplied reporter executable executor
  checkDl2MissingLength reporter executable executor
  checkDl3WholeObject reporter executable executor
  checkDl3Refused reporter executable executor "DL3.2" "dl3-2"
  checkDl3Refused reporter executable executor "DL3.3" "dl3-3"
  checkDl3Refused reporter executable executor "DL3.4" "dl3-4"
  checkDl3Refused reporter executable executor "DL3.5" "dl3-5"
  checkDl3Refused reporter executable executor "DL3.6" "dl3-6"
  checkDl3Refused reporter executable executor "DL3.7" "dl3-7"
  let failures ← reporter.failures.get
  let total ← reporter.total.get
  if failures == 0 then
    IO.println s!"{total} checks passed"
    pure 0
  else do
    IO.println s!"{failures} of {total} checks failed"
    pure 1

end BlobTransferLeaninDownloadCheck

def main (args : List String) : IO UInt32 :=
  BlobTransferLeaninDownloadCheck.run args
