/-
  The LeanIn download loopback contracts.

  A downstream consumer imports `BlobTransferLeanin.Download` and `BlobTransportLeanin`, builds a
  `Pooled` with `Blob.Transport.Leanin.Pooled.create executor config controls` over a fresh
  executor whose carriers are started for every worker, and invokes
  `Blob.Transfer.Leanin.download pooled env request` from the unpinned caller; no carrier loop or
  owner-thread driving is used. Every scenario or independent subcase starts one fresh scripted
  loopback peer (`peer.c`, bound only to `127.0.0.1`) and a fresh temporary destination directory,
  closes the pool with `Pooled.close` while the carriers still run, then stops and joins the
  carriers and shuts down the blocking pool and peer:

  * DL1: a declared-length download writes the three planned ranges at their offsets, commits
    the temporary file into place, and records exactly the range pair set with no HEAD;
  * DL2: an omitted length issues one signed HEAD and returns its ETag, a supplied length issues
    no HEAD, and a HEAD without Content-Length is refused before any file or range request;
  * DL3: a single whole-object 200 is accepted, while a partial-range 200, wrong or missing
    Content-Range, mismatched Content-Length, and short or long chunked bodies each return a
    typed range failure for range 1 and leave no destination or temporary file;
  * DL4: bounded concurrency and incremental writes to the temporary file, with two concurrent
    ranges over a two-connection worker and one sequential range at a time;
  * DL5: whole-transfer refusals, cancellation (request token, HEAD gated, range gated, and
    caller `Controls.stop`), and commit failure leave no destination;
  * DL6: a two-worker pool spreads two sequential ranges across two distinct accept ids with one
    request each, and caps the four concurrent gated ranges of a `concurrency := 4` request to
    the two worker connections without any peer `OVER`.

  The peer's structured `REQUEST`/`CENSUS`/`OVER` records are parsed and bound by accept id,
  ordinal, method, path, and Range header; assertions compare parsed values and file bytes, not
  tokens in concatenated text. Timeouts are watchdogs only and no assertion depends on elapsed
  time.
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
    (dir : System.FilePath) (chunkSize concurrency : Nat)
    (declaredLength : Option Nat) (cancel : Option LeanIn.Task.Cancel := none) :
    IO (Except DownloadFailure DownloadResult) := do
  let request : DownloadRequest :=
    { client := clientFor peer.port
      object := { bucket := "bucket", key := "key" }
      destination := (dir / "object.bin").toString
      options := { chunkSize := chunkSize, concurrency := concurrency,
                   temporarySuffix := ".part" }
      declaredLength := declaredLength
      cancel := cancel }
  download pooled env request

private def textOf (bytes : ByteArray) : String :=
  String.fromUTF8? bytes |>.getD s!"<{bytes.size} octets>"

/-- Per-scenario executor worker count, pool configuration, and controls factory. -/
private structure ScenarioSetup where
  workers : Nat := 1
  config : Pooled.Config := {}
  controls : IO TransportLeanin.Controls := liveControls

/-- Run one scenario over its own fresh executor and blocking pool: start carriers for every
worker, create the pool on the unpinned test thread, run the body, close the pool while the
carriers still run, then stop and join the carriers and shut down the blocking pool, peer, and
temporary directory. A pool create error is a case failure; a pool close failure is reported. -/
private def withScenarioSetup (reporter : Reporter) (label executable mode : String)
    (setup : ScenarioSetup)
    (body : Peer → System.FilePath → FileEnv → Pooled → IO Unit) : IO Unit := do
  let dir ← IO.FS.createTempDir
  let peerRef ← IO.mkRef (none : Option Peer)
  let poolRef ← IO.mkRef (none : Option LeanIn.Runtime.BlockingPool)
  try
    let peer ← startPeer executable mode
    peerRef.set (some peer)
    let blockPool ← LeanIn.Runtime.BlockingPool.new 1
    poolRef.set (some blockPool)
    let hooks ← LeanIn.Runtime.Hooks.new
    let env : FileEnv := { pool := blockPool, hooks := hooks }
    let executor ← freshExecutor setup.workers
    let carriers ← LeanIn.Runtime.startCarriersFrom executor 0
      (LeanIn.Sched.Executor.workerCount executor)
    let outcome ←
      try
        match ← Pooled.create executor setup.config setup.controls with
        | .error error =>
            reporter.fail (label ++ " pool create") (reprStr error)
            pure (none : Option IO.Error)
        | .ok pooled =>
            try
              body peer dir env pooled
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
    | some peer => stopPeerBestEffort peer
    | none => pure ()
    try IO.FS.removeDirAll dir catch _ => pure ()

private def withScenario (reporter : Reporter) (label executable mode : String)
    (body : Peer → System.FilePath → FileEnv → Pooled → IO Unit) : IO Unit :=
  withScenarioSetup reporter label executable mode {} body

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

private def checkDl1 (reporter : Reporter) (executable : String) : IO Unit :=
  withScenario reporter "DL1" executable "good11"
      fun peer dir env pooled => do
    let outcome ← invokeDownload pooled env peer dir 4 1 (some 11)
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

private def checkDl2Omitted (reporter : Reporter) (executable : String) : IO Unit :=
  withScenario reporter "DL2.1" executable "good11"
      fun peer dir env pooled => do
    let outcome ← invokeDownload pooled env peer dir 4 1 none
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

private def checkDl2Supplied (reporter : Reporter) (executable : String) : IO Unit :=
  withScenario reporter "DL2.2" executable "good11"
      fun peer dir env pooled => do
    let outcome ← invokeDownload pooled env peer dir 4 1 (some 11)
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

private def checkDl2MissingLength (reporter : Reporter) (executable : String) : IO Unit :=
  withScenario reporter "DL2.3" executable "head-no-length11"
      fun peer dir env pooled => do
    let outcome ← invokeDownload pooled env peer dir 4 1 none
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

private def checkDl3WholeObject (reporter : Reporter) (executable : String) : IO Unit :=
  withScenario reporter "DL3.1" executable "dl3-1"
      fun peer dir env pooled => do
    let outcome ← invokeDownload pooled env peer dir 4 1 (some 4)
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
    (label mode : String) : IO Unit :=
  withScenario reporter label executable mode
      fun peer dir env pooled => do
    let outcome ← invokeDownload pooled env peer dir 4 1 (some 8)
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

/-! ## DL4 -/

private structure Dl4Census where
  openCount : Nat
  maxOpen : Nat
  requested : Nat
  overCount : Nat
deriving Repr, BEq, Inhabited

private structure Dl4Observation where
  lines : Array String
  firstCensus : Dl4Census
  finalCensus : Dl4Census
  tempPresent : Bool := false
  tempBytes : ByteArray := ByteArray.empty
  destinationPresent : Bool := false

private inductive Dl4Line where
  | request (event : PeerEvent)
  | closed (acceptId : Nat)
  | over (acceptId : Nat)
  | census (census : Dl4Census)

private def parseDl4Line (line : String) : Except String Dl4Line :=
  let fields := (line.trimAscii.toString).splitOn " "
  match fields with
  | ["REQUEST", accept, ordinal, method, path, range] =>
      match accept.toNat?, ordinal.toNat? with
      | some acceptId, some ord =>
          pure (.request { kind := "REQUEST", acceptId, ordinal := ord, method, path, range })
      | _, _ => .error s!"unparsed peer line {reprStr line}"
  | ["CLOSED", accept] =>
      match accept.toNat? with
      | some acceptId => pure (.closed acceptId)
      | none => .error s!"unparsed peer line {reprStr line}"
  | ["CENSUS", openCount, maxOpen, requested, overCount] =>
      match openCount.toNat?, maxOpen.toNat?, requested.toNat?, overCount.toNat? with
      | some o, some m, some r, some v =>
          pure (.census { openCount := o, maxOpen := m, requested := r, overCount := v })
      | _, _, _, _ => .error s!"unparsed peer line {reprStr line}"
  | "OVER" :: accept :: rest =>
      if rest.isEmpty then
        .error s!"unparsed peer line {reprStr line}"
      else
        match accept.toNat? with
        | some acceptId => pure (.over acceptId)
        | none => .error s!"unparsed peer line {reprStr line}"
  | _ => .error s!"unparsed peer line {reprStr line}"

private def parseDl4Lines (lines : Array String) : Except String (Array Dl4Line) := do
  let mut parsed : Array Dl4Line := #[]
  for line in lines do
    let text := line.trimAscii.toString
    if !text.isEmpty then
      parsed := parsed.push (← parseDl4Line text)
  pure parsed

private def dl4Requests (parsed : Array Dl4Line) : Array PeerEvent :=
  parsed.filterMap fun
    | .request event => some event
    | _ => none

private def dl4OverCount (parsed : Array Dl4Line) : Nat :=
  parsed.foldl (fun count line => match line with | .over _ => count + 1 | _ => count) 0

private def dl4WriteLine (peer : Peer) (line : String) : IO Unit := do
  peer.child.stdin.putStr (line ++ "\n")
  peer.child.stdin.flush

private def dl4ReadLine (peer : Peer) (lines : IO.Ref (Array String)) : IO String := do
  match ← readLineFrom peer.child.stdout 4096 15000 with
  | none => throw (IO.userError "timed out waiting for the peer")
  | some line =>
      if line.isEmpty then
        throw (IO.userError "the peer closed its output")
      else do
        lines.modify (·.push line)
        pure line

private def dl4ReadUntilCensus (peer : Peer) (lines : IO.Ref (Array String)) :
    IO Dl4Census := do
  let mut found : Option Dl4Census := none
  while found.isNone do
    let line ← dl4ReadLine peer lines
    match parseDl4Line line with
    | .error detail => throw (IO.userError detail)
    | .ok (.census census) => found := some census
    | .ok _ => pure ()
  pure found.get!

private def dl4ConcController (peer : Peer) : IO Dl4Observation := do
  let lineRef ← IO.mkRef (#[] : Array String)
  let mut requestCount := 0
  let mut initialIds : Array Nat := #[]
  while requestCount < 2 do
    let line ← dl4ReadLine peer lineRef
    match parseDl4Line line with
    | .error detail => throw (IO.userError detail)
    | .ok (.request event) =>
        requestCount := requestCount + 1
        initialIds := initialIds.push event.acceptId
    | .ok _ => pure ()
  dl4WriteLine peer "CENSUS"
  let firstCensus ← dl4ReadUntilCensus peer lineRef
  for acceptId in initialIds do
    dl4WriteLine peer s!"RELEASE {acceptId}"
  while requestCount < 4 do
    let line ← dl4ReadLine peer lineRef
    match parseDl4Line line with
    | .error detail => throw (IO.userError detail)
    | .ok (.request event) =>
        requestCount := requestCount + 1
        dl4WriteLine peer s!"RELEASE {event.acceptId}"
    | .ok _ => pure ()
  dl4WriteLine peer "CENSUS"
  let finalCensus ← dl4ReadUntilCensus peer lineRef
  let lines ← lineRef.get
  pure { lines, firstCensus, finalCensus }

private def dl4SeqController (peer : Peer) (dir : System.FilePath) :
    IO Dl4Observation := do
  let lineRef ← IO.mkRef (#[] : Array String)
  let mut firstId : Option Nat := none
  while firstId.isNone do
    let line ← dl4ReadLine peer lineRef
    match parseDl4Line line with
    | .error detail => throw (IO.userError detail)
    | .ok (.request event) => firstId := some event.acceptId
    | .ok _ => pure ()
  dl4WriteLine peer s!"RELEASE {firstId.get!}"
  let mut secondId : Option Nat := none
  while secondId.isNone do
    let line ← dl4ReadLine peer lineRef
    match parseDl4Line line with
    | .error detail => throw (IO.userError detail)
    | .ok (.request event) => secondId := some event.acceptId
    | .ok _ => pure ()
  let tempPath := dir / "object.bin.part"
  let destinationPath := dir / "object.bin"
  let tempPresent ← System.FilePath.pathExists tempPath
  let tempBytes ← if tempPresent then IO.FS.readBinFile tempPath else pure ByteArray.empty
  let destinationPresent ← System.FilePath.pathExists destinationPath
  dl4WriteLine peer "CENSUS"
  let firstCensus ← dl4ReadUntilCensus peer lineRef
  dl4WriteLine peer s!"RELEASE {secondId.get!}"
  dl4WriteLine peer "CENSUS"
  let finalCensus ← dl4ReadUntilCensus peer lineRef
  let lines ← lineRef.get
  pure { lines, firstCensus, finalCensus, tempPresent, tempBytes, destinationPresent }

private abbrev Dl4ControllerTask := Task (Except IO.Error Dl4Observation)

private def withDl4ScenarioSetup (reporter : Reporter) (label executable mode : String)
    (setup : ScenarioSetup)
    (body : Peer → System.FilePath → FileEnv → Pooled →
      IO.Ref (Option Dl4ControllerTask) → IO Unit) : IO Unit := do
  let dir ← IO.FS.createTempDir
  let peerRef ← IO.mkRef (none : Option Peer)
  let blockPoolRef ← IO.mkRef (none : Option LeanIn.Runtime.BlockingPool)
  let controllerRef ← IO.mkRef (none : Option Dl4ControllerTask)
  let stopPeerRef : IO Unit := do
    match ← peerRef.get with
    | some peer =>
        peerRef.set none
        stopPeerBestEffort peer
    | none => pure ()
  let finishController : IO Unit := do
    match ← controllerRef.get with
    | some task =>
        controllerRef.set none
        match ← IO.wait task with
        | .error error => reporter.fail (label ++ " controller") (toString error)
        | .ok _ => pure ()
    | none => pure ()
  try
    let peer ← startPeer executable mode
    peerRef.set (some peer)
    let blockPool ← LeanIn.Runtime.BlockingPool.new 1
    blockPoolRef.set (some blockPool)
    let hooks ← LeanIn.Runtime.Hooks.new
    let env : FileEnv := { pool := blockPool, hooks := hooks }
    let executor ← freshExecutor setup.workers
    let carriers ← LeanIn.Runtime.startCarriersFrom executor 0
      (LeanIn.Sched.Executor.workerCount executor)
    let outcome ←
      try
        match ← Pooled.create executor setup.config setup.controls with
        | .error error =>
            reporter.fail (label ++ " pool create") (reprStr error)
            pure (none : Option IO.Error)
        | .ok pooled =>
            try
              body peer dir env pooled controllerRef
              pure (none : Option IO.Error)
            catch error => pure (some error)
            finally
              match ← Pooled.close pooled with
              | none => pure ()
              | some error => reporter.fail (label ++ " pool close") (reprStr error)
      catch error => pure (some error)
    stopPeerRef
    finishController
    try LeanIn.Runtime.Carriers.stop carriers catch _ => pure ()
    try LeanIn.Runtime.Carriers.join carriers catch _ => pure ()
    match outcome with
    | some error => reporter.fail (label ++ " setup") (toString error)
    | none => pure ()
  catch error => do
    stopPeerRef
    finishController
    reporter.fail (label ++ " setup") (toString error)
  finally
    stopPeerRef
    finishController
    match ← blockPoolRef.get with
    | some pool => (try LeanIn.Runtime.BlockingPool.shutdownAndWait pool catch _ => pure ())
    | none => pure ()
    try IO.FS.removeDirAll dir catch _ => pure ()

private def withDl4Scenario (reporter : Reporter) (label executable mode : String)
    (body : Peer → System.FilePath → FileEnv → Pooled →
      IO.Ref (Option Dl4ControllerTask) → IO Unit) : IO Unit :=
  withDl4ScenarioSetup reporter label executable mode {} body

private def checkDl4Conc (reporter : Reporter) (executable : String) : IO Unit :=
  withDl4ScenarioSetup reporter "DL4.1" executable "dl4-conc"
      { workers := 1, config := { maxConnections := 2 } }
      fun peer dir env pooled controllerRef => do
    let controller ← IO.asTask (dl4ConcController peer) _root_.Task.Priority.dedicated
    controllerRef.set (some controller)
    let outcome ← invokeDownload pooled env peer dir 4 2 (some 16)
    let controllerOutcome ← IO.wait controller
    controllerRef.set none
    match controllerOutcome with
    | .error error => reporter.fail "DL4.1 controller" (toString error)
    | .ok observation => do
        let tail ← stopPeerAndCollect peer
        let lines := observation.lines ++ tail
        match parseDl4Lines lines with
        | .error detail => reporter.fail "DL4.1 peer records" detail
        | .ok parsed => do
            let requests := dl4Requests parsed
            let overs := dl4OverCount parsed
            checkResultOk reporter "DL4.1" outcome 16 4 none
            checkDestination reporter "DL4.1" dir "abcdefghijklmnop"
            checkAbsent reporter "DL4.1 temporary path" (dir / "object.bin.part")
            checkNoHead reporter "DL4.1" requests
            reporter.checkEq "DL4.1 request count is 4" 4 requests.size
            checkRequestsAll reporter "DL4.1" requests "GET" "/bucket/key"
            checkRangeSet reporter "DL4.1" requests
              [(0, 3), (4, 7), (8, 11), (12, 15)]
            reporter.checkEq "DL4.1 no OVER records" 0 overs
            reporter.checkEq "DL4.1 first census (openCount,maxOpen,requested,overCount)"
              ({ openCount := 2, maxOpen := 2, requested := 2, overCount := 0 } : Dl4Census)
              observation.firstCensus
            reporter.checkEq "DL4.1 final census requested" 4
              observation.finalCensus.requested
            reporter.check "DL4.1 final census maxOpen <= 2"
              (observation.finalCensus.maxOpen <= 2)
            reporter.checkEq "DL4.1 final census overCount" 0
              observation.finalCensus.overCount

private def checkDl4Seq (reporter : Reporter) (executable : String) : IO Unit :=
  withDl4Scenario reporter "DL4.2" executable "dl4-seq"
      fun peer dir env pooled controllerRef => do
    let controller ← IO.asTask (dl4SeqController peer dir) _root_.Task.Priority.dedicated
    controllerRef.set (some controller)
    let outcome ← invokeDownload pooled env peer dir 4 1 (some 8)
    let controllerOutcome ← IO.wait controller
    controllerRef.set none
    match controllerOutcome with
    | .error error => reporter.fail "DL4.2 controller" (toString error)
    | .ok observation => do
        let tail ← stopPeerAndCollect peer
        let lines := observation.lines ++ tail
        match parseDl4Lines lines with
        | .error detail => reporter.fail "DL4.2 peer records" detail
        | .ok parsed => do
            let requests := dl4Requests parsed
            let overs := dl4OverCount parsed
            reporter.check "DL4.2 temporary path exists at the second REQUEST"
              observation.tempPresent
            if observation.tempBytes == "abcd".toUTF8 then
              reporter.pass "DL4.2 temporary bytes at the second REQUEST"
            else
              reporter.fail "DL4.2 temporary bytes at the second REQUEST"
                s!"got {observation.tempBytes.size} octets"
            reporter.check "DL4.2 destination path absent at the second REQUEST"
              (!observation.destinationPresent)
            checkResultOk reporter "DL4.2" outcome 8 2 none
            checkDestination reporter "DL4.2" dir "abcdefgh"
            checkAbsent reporter "DL4.2 temporary path" (dir / "object.bin.part")
            checkNoHead reporter "DL4.2" requests
            reporter.checkEq "DL4.2 request count is 2" 2 requests.size
            checkRequestsAll reporter "DL4.2" requests "GET" "/bucket/key"
            reporter.checkEq "DL4.2 request Range sequence"
              (["bytes=0-3", "bytes=4-7"] : List String)
              (requests.map fun request => request.range).toList
            reporter.checkEq "DL4.2 no OVER records" 0 overs
            reporter.checkEq "DL4.2 first census (openCount,maxOpen,requested,overCount)"
              ({ openCount := 1, maxOpen := 1, requested := 2, overCount := 0 } : Dl4Census)
              observation.firstCensus
            reporter.checkEq "DL4.2 final census requested" 2
              observation.finalCensus.requested
            reporter.checkEq "DL4.2 final census maxOpen" 1
              observation.finalCensus.maxOpen
            reporter.checkEq "DL4.2 final census overCount" 0
              observation.finalCensus.overCount

/-! ## DL5 -/

private def checkDl5IsOptions (reporter : Reporter) (label : String)
    (outcome : Except DownloadFailure DownloadResult) : IO Unit :=
  match outcome with
  | .error (.failure (.options _)) =>
      reporter.pass (label ++ " result is .error (.failure (.options _))")
  | other =>
      reporter.fail (label ++ " result is .error (.failure (.options _))") (reprStr other)

private def checkDl5IsPlanZero (reporter : Reporter) (label : String)
    (outcome : Except DownloadFailure DownloadResult) : IO Unit :=
  match outcome with
  | .error (.failure (.plan .chunkSizeZero)) =>
      reporter.pass (label ++ " result is .error (.failure (.plan .chunkSizeZero))")
  | other =>
      reporter.fail (label ++ " result is .error (.failure (.plan .chunkSizeZero))")
        (reprStr other)

private def checkDl5IsDecode (reporter : Reporter) (label : String)
    (outcome : Except DownloadFailure DownloadResult) : IO Unit :=
  match outcome with
  | .error (.failure (.object (.decode _))) =>
      reporter.pass (label ++ " result is .error (.failure (.object (.decode _)))")
  | other =>
      reporter.fail (label ++ " result is .error (.failure (.object (.decode _)))")
        (reprStr other)

private def checkDl5IsCancelled (reporter : Reporter) (label : String)
    (outcome : Except DownloadFailure DownloadResult) : IO Unit :=
  match outcome with
  | .error (.failure .cancelled) =>
      reporter.pass (label ++ " result is .error (.failure .cancelled)")
  | other =>
      reporter.fail (label ++ " result is .error (.failure .cancelled)") (reprStr other)

private def checkDl5IsIo (reporter : Reporter) (label : String)
    (outcome : Except DownloadFailure DownloadResult) : IO Unit :=
  match outcome with
  | .error (.failure (.io _)) =>
      reporter.pass (label ++ " result is .error (.failure (.io _))")
  | other =>
      reporter.fail (label ++ " result is .error (.failure (.io _))") (reprStr other)

private def checkDl5ZeroRequest (reporter : Reporter) (label executable mode : String)
    (chunkSize concurrency : Nat) (declaredLength : Option Nat)
    (cancel : Option LeanIn.Task.Cancel)
    (checkOutcome : Except DownloadFailure DownloadResult → IO Unit) : IO Unit :=
  withScenario reporter label executable mode fun peer dir env pooled => do
    let outcome ← invokeDownload pooled env peer dir chunkSize concurrency
      declaredLength cancel
    let lines ← stopPeerAndCollect peer
    match parseEvents lines with
    | .error detail => reporter.fail (label ++ " peer records") detail
    | .ok events => do
        let requests := requestEvents events
        checkOutcome outcome
        checkAbsent reporter (label ++ " destination path") (dir / "object.bin")
        checkAbsent reporter (label ++ " temporary path") (dir / "object.bin.part")
        reporter.checkEq (label ++ " request count is 0") 0 requests.size

private def checkDl5OptionRefusal (reporter : Reporter) (executable : String) : IO Unit :=
  checkDl5ZeroRequest reporter "DL5.1" executable "good11" 4 0 none none
    (checkDl5IsOptions reporter "DL5.1")

private def checkDl5PlanRefusal (reporter : Reporter) (executable : String) : IO Unit :=
  checkDl5ZeroRequest reporter "DL5.2" executable "good11" 0 1 none none
    (checkDl5IsPlanZero reporter "DL5.2")

private def checkDl5PreSetCancel (reporter : Reporter) (executable : String) : IO Unit := do
  let token ← LeanIn.Task.Cancel.new
  token.set
  checkDl5ZeroRequest reporter "DL5.4" executable "good11" 4 1 (some 11) (some token)
    (checkDl5IsCancelled reporter "DL5.4")

private def checkDl5HeadRefusal (reporter : Reporter) (executable : String) : IO Unit :=
  withScenario reporter "DL5.3" executable "dl5-head-404" fun peer dir env pooled => do
    let outcome ← invokeDownload pooled env peer dir 4 1 none none
    let lines ← stopPeerAndCollect peer
    match parseEvents lines with
    | .error detail => reporter.fail "DL5.3 peer records" detail
    | .ok events => do
        let requests := requestEvents events
        let heads := requests.filter fun request => request.method == "HEAD"
        let gets := requests.filter fun request => request.method == "GET"
        checkDl5IsDecode reporter "DL5.3" outcome
        checkAbsent reporter "DL5.3 destination path" (dir / "object.bin")
        checkAbsent reporter "DL5.3 temporary path" (dir / "object.bin.part")
        reporter.checkEq "DL5.3 request count is 1" 1 requests.size
        reporter.checkEq "DL5.3 HEAD count is 1" 1 heads.size
        reporter.checkEq "DL5.3 GET count is 0" 0 gets.size
        checkRequestsAll reporter "DL5.3 HEAD" heads "HEAD" "/bucket/key"

private abbrev Dl5ControllerTask := Task (Except IO.Error (Array String))

private def dl5WriteLine (peer : Peer) (line : String) : IO Unit := do
  peer.child.stdin.putStr (line ++ "\n")
  peer.child.stdin.flush

private def dl5ReadLine (peer : Peer) (lines : IO.Ref (Array String)) : IO String := do
  match ← readLineFrom peer.child.stdout 4096 10000 with
  | none => throw (IO.userError "timed out waiting for the peer")
  | some line =>
      if line.isEmpty then
        throw (IO.userError "the peer closed its output")
      else do
        lines.modify (·.push line)
        pure line

private def dl5WaitForRequest (peer : Peer) (lines : IO.Ref (Array String)) :
    IO PeerEvent := do
  let mut found : Option PeerEvent := none
  while found.isNone do
    let line ← dl5ReadLine peer lines
    match parseEventLine line with
    | .error detail => throw (IO.userError detail)
    | .ok event =>
        if event.kind == "REQUEST" then
          found := some event
  match found with
  | some event => pure event
  | none => throw (IO.userError "the peer produced no REQUEST record")

private def dl5CancelController (peer : Peer) (token : LeanIn.Task.Cancel)
    (release : Bool) : IO (Array String) := do
  let linesRef ← IO.mkRef (#[] : Array String)
  let event ← dl5WaitForRequest peer linesRef
  token.set
  if release then
    dl5WriteLine peer s!"RELEASE {event.acceptId}"
  linesRef.get

private def dl5StopController (peer : Peer) (stopToken : LeanIn.Task.Cancel)
    (stopCell : LeanIn.Task.Join Unit) (executor : Executor) : IO (Array String) := do
  let linesRef ← IO.mkRef (#[] : Array String)
  let _ ← dl5WaitForRequest peer linesRef
  stopToken.set
  LeanIn.Task.Join.resolveFirst stopCell (LeanIn.Runtime.sharedPush executor) ()
  linesRef.get

private def withDl5ScenarioSetup (reporter : Reporter) (label executable mode : String)
    (setup : ScenarioSetup)
    (body : Peer → System.FilePath → FileEnv → Executor → Pooled →
      IO.Ref (Option Dl5ControllerTask) → IO Unit) : IO Unit := do
  let dir ← IO.FS.createTempDir
  let peerRef ← IO.mkRef (none : Option Peer)
  let blockPoolRef ← IO.mkRef (none : Option LeanIn.Runtime.BlockingPool)
  let controllerRef ← IO.mkRef (none : Option Dl5ControllerTask)
  let stopPeerRef : IO Unit := do
    match ← peerRef.get with
    | some peer =>
        peerRef.set none
        stopPeerBestEffort peer
    | none => pure ()
  let finishController : IO Unit := do
    match ← controllerRef.get with
    | some task =>
        controllerRef.set none
        match ← IO.wait task with
        | .error error => reporter.fail (label ++ " controller") (toString error)
        | .ok _ => pure ()
    | none => pure ()
  try
    let peer ← startPeer executable mode
    peerRef.set (some peer)
    let blockPool ← LeanIn.Runtime.BlockingPool.new 1
    blockPoolRef.set (some blockPool)
    let hooks ← LeanIn.Runtime.Hooks.new
    let env : FileEnv := { pool := blockPool, hooks := hooks }
    let executor ← freshExecutor setup.workers
    let carriers ← LeanIn.Runtime.startCarriersFrom executor 0
      (LeanIn.Sched.Executor.workerCount executor)
    let outcome ←
      try
        match ← Pooled.create executor setup.config setup.controls with
        | .error error =>
            reporter.fail (label ++ " pool create") (reprStr error)
            pure (none : Option IO.Error)
        | .ok pooled =>
            try
              body peer dir env executor pooled controllerRef
              pure (none : Option IO.Error)
            catch error => pure (some error)
            finally
              match ← Pooled.close pooled with
              | none => pure ()
              | some error => reporter.fail (label ++ " pool close") (reprStr error)
      catch error => pure (some error)
    stopPeerRef
    finishController
    try LeanIn.Runtime.Carriers.stop carriers catch _ => pure ()
    try LeanIn.Runtime.Carriers.join carriers catch _ => pure ()
    match outcome with
    | some error => reporter.fail (label ++ " setup") (toString error)
    | none => pure ()
  catch error => do
    stopPeerRef
    finishController
    reporter.fail (label ++ " setup") (toString error)
  finally
    stopPeerRef
    finishController
    match ← blockPoolRef.get with
    | some pool => (try LeanIn.Runtime.BlockingPool.shutdownAndWait pool catch _ => pure ())
    | none => pure ()
    try IO.FS.removeDirAll dir catch _ => pure ()

private def withDl5Scenario (reporter : Reporter) (label executable mode : String)
    (body : Peer → System.FilePath → FileEnv → Executor → Pooled →
      IO.Ref (Option Dl5ControllerTask) → IO Unit) : IO Unit :=
  withDl5ScenarioSetup reporter label executable mode {} body

private def checkDl5HeadGate (reporter : Reporter) (executable : String) : IO Unit :=
  withDl5Scenario reporter "DL5.5" executable "dl5-head-gate"
      fun peer dir env _executor pooled controllerRef => do
    let token ← LeanIn.Task.Cancel.new
    let controller ← IO.asTask (dl5CancelController peer token true)
      _root_.Task.Priority.dedicated
    controllerRef.set (some controller)
    let outcome ← invokeDownload pooled env peer dir 4 1 none (some token)
    let controllerOutcome ← IO.wait controller
    controllerRef.set none
    match controllerOutcome with
    | .error error => reporter.fail "DL5.5 controller" (toString error)
    | .ok controllerLines => do
        let tail ← stopPeerAndCollect peer
        match parseEvents (controllerLines ++ tail) with
        | .error detail => reporter.fail "DL5.5 peer records" detail
        | .ok events => do
            let requests := requestEvents events
            let heads := requests.filter fun request => request.method == "HEAD"
            let gets := requests.filter fun request => request.method == "GET"
            checkDl5IsCancelled reporter "DL5.5" outcome
            checkAbsent reporter "DL5.5 destination path" (dir / "object.bin")
            checkAbsent reporter "DL5.5 temporary path" (dir / "object.bin.part")
            reporter.checkEq "DL5.5 request count is 1" 1 requests.size
            reporter.checkEq "DL5.5 HEAD count is 1" 1 heads.size
            reporter.checkEq "DL5.5 GET count is 0" 0 gets.size
            checkRequestsAll reporter "DL5.5 HEAD" heads "HEAD" "/bucket/key"

private def checkDl5RequestCancelRange (reporter : Reporter) (executable : String) : IO Unit :=
  withDl5Scenario reporter "DL5.6" executable "dl5-gate"
      fun peer dir env _executor pooled controllerRef => do
    let token ← LeanIn.Task.Cancel.new
    let controller ← IO.asTask (dl5CancelController peer token true)
      _root_.Task.Priority.dedicated
    controllerRef.set (some controller)
    let outcome ← invokeDownload pooled env peer dir 4 1 (some 8) (some token)
    let controllerOutcome ← IO.wait controller
    controllerRef.set none
    match controllerOutcome with
    | .error error => reporter.fail "DL5.6 controller" (toString error)
    | .ok controllerLines => do
        let tail ← stopPeerAndCollect peer
        match parseEvents (controllerLines ++ tail) with
        | .error detail => reporter.fail "DL5.6 peer records" detail
        | .ok events => do
            let requests := requestEvents events
            checkDl5IsCancelled reporter "DL5.6" outcome
            checkAbsent reporter "DL5.6 destination path" (dir / "object.bin")
            checkAbsent reporter "DL5.6 temporary path" (dir / "object.bin.part")
            reporter.checkEq "DL5.6 request count is 1" 1 requests.size
            checkNoHead reporter "DL5.6" requests
            checkRequestsAll reporter "DL5.6" requests "GET" "/bucket/key"
            checkRangeSet reporter "DL5.6" requests [(0, 3)]

private def checkDl5StopCancelRange (reporter : Reporter) (executable : String) : IO Unit := do
  let stopCell ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let stopToken ← LeanIn.Task.Cancel.new
  let stopTask : LeanIn.Task.Task Unit := { cell := stopCell, token := stopToken }
  let controlsFactory : IO TransportLeanin.Controls := do
    let hooks ← LeanIn.Runtime.Hooks.new
    pure { hooks := hooks
           clock := LeanIn.Runtime.Clock.live hooks
           stop := stopTask }
  withDl5ScenarioSetup reporter "DL5.7" executable "dl5-gate"
      { controls := controlsFactory }
      fun peer dir env executor pooled controllerRef => do
    let controller ← IO.asTask (dl5StopController peer stopToken stopCell executor)
      _root_.Task.Priority.dedicated
    controllerRef.set (some controller)
    let outcome ← invokeDownload pooled env peer dir 4 1 (some 8) none
    let controllerOutcome ← IO.wait controller
    controllerRef.set none
    match controllerOutcome with
    | .error error => reporter.fail "DL5.7 controller" (toString error)
    | .ok controllerLines => do
        let tail ← stopPeerAndCollect peer
        match parseEvents (controllerLines ++ tail) with
        | .error detail => reporter.fail "DL5.7 peer records" detail
        | .ok events => do
            let requests := requestEvents events
            checkDl5IsCancelled reporter "DL5.7" outcome
            checkAbsent reporter "DL5.7 destination path" (dir / "object.bin")
            checkAbsent reporter "DL5.7 temporary path" (dir / "object.bin.part")
            reporter.checkEq "DL5.7 request count is 1" 1 requests.size
            checkNoHead reporter "DL5.7" requests
            checkRequestsAll reporter "DL5.7" requests "GET" "/bucket/key"
            checkRangeSet reporter "DL5.7" requests [(0, 3)]

private def checkDl5CommitFailure (reporter : Reporter) (executable : String) : IO Unit :=
  withScenario reporter "DL5.8" executable "good11" fun peer dir env pooled => do
    let dest := dir / "object.bin"
    IO.FS.createDirAll dest
    IO.FS.writeBinFile (dest / "keep") "keep".toUTF8
    let outcome ← invokeDownload pooled env peer dir 4 1 (some 11) none
    let lines ← stopPeerAndCollect peer
    match parseEvents lines with
    | .error detail => reporter.fail "DL5.8 peer records" detail
    | .ok events => do
        let requests := requestEvents events
        checkDl5IsIo reporter "DL5.8" outcome
        let destPresent ← System.FilePath.pathExists dest
        reporter.check "DL5.8 destination path exists" destPresent
        let marker := dest / "keep"
        let markerPresent ← System.FilePath.pathExists marker
        reporter.check "DL5.8 destination marker exists" markerPresent
        if markerPresent then do
          let markerBytes ← IO.FS.readBinFile marker
          if markerBytes == "keep".toUTF8 then
            reporter.pass "DL5.8 destination marker bytes"
          else
            reporter.fail "DL5.8 destination marker bytes"
              s!"got {markerBytes.size} octets"
        checkAbsent reporter "DL5.8 temporary path" (dir / "object.bin.part")
        checkNoHead reporter "DL5.8" requests
        reporter.checkEq "DL5.8 request count is 3" 3 requests.size
        checkRequestsAll reporter "DL5.8" requests "GET" "/bucket/key"
        checkRangeSet reporter "DL5.8" requests [(0, 3), (4, 7), (8, 10)]

/-! ## DL6 -/

private def checkDl6Spread (reporter : Reporter) (executable : String) : IO Unit :=
  withScenarioSetup reporter "DL6.1" executable "good8"
      { workers := 2, config := { maxConnections := 1 } }
      fun peer dir env pooled => do
    let outcome ← invokeDownload pooled env peer dir 4 1 (some 8)
    let lines ← stopPeerAndCollect peer
    match parseEvents lines with
    | .error detail => reporter.fail "DL6.1 peer records" detail
    | .ok events => do
        let requests := requestEvents events
        checkResultOk reporter "DL6.1" outcome 8 2 none
        checkDestination reporter "DL6.1" dir "abcdefgh"
        checkAbsent reporter "DL6.1 temporary path" (dir / "object.bin.part")
        checkNoHead reporter "DL6.1" requests
        reporter.checkEq "DL6.1 request count is 2" 2 requests.size
        checkRequestsAll reporter "DL6.1" requests "GET" "/bucket/key"
        checkRangeSet reporter "DL6.1" requests [(0, 3), (4, 7)]
        let acceptIds := requests.map fun request => request.acceptId
        let distinctIds := acceptIds.toList.eraseDups
        reporter.checkEq "DL6.1 two distinct accept ids" 2 distinctIds.length
        let onePerAccept := distinctIds.all fun acceptId =>
          match (requests.filter fun request => request.acceptId == acceptId).toList with
          | [request] =>
              request.ordinal == 1 && request.method == "GET" &&
                request.path == "/bucket/key"
          | _ => false
        reporter.check
          "DL6.1 each accept carries exactly one GET /bucket/key at ordinal 1"
          onePerAccept

private def checkDl6ActiveCap (reporter : Reporter) (executable : String) : IO Unit :=
  withDl4ScenarioSetup reporter "DL6.2" executable "dl4-conc"
      { workers := 2, config := { maxConnections := 1 } }
      fun peer dir env pooled controllerRef => do
    let controller ← IO.asTask (dl4ConcController peer) _root_.Task.Priority.dedicated
    controllerRef.set (some controller)
    let outcome ← invokeDownload pooled env peer dir 4 4 (some 16)
    let controllerOutcome ← IO.wait controller
    controllerRef.set none
    match controllerOutcome with
    | .error error => reporter.fail "DL6.2 controller" (toString error)
    | .ok observation => do
        let tail ← stopPeerAndCollect peer
        let lines := observation.lines ++ tail
        match parseDl4Lines lines with
        | .error detail => reporter.fail "DL6.2 peer records" detail
        | .ok parsed => do
            let requests := dl4Requests parsed
            let overs := dl4OverCount parsed
            checkResultOk reporter "DL6.2" outcome 16 4 none
            checkDestination reporter "DL6.2" dir "abcdefghijklmnop"
            checkAbsent reporter "DL6.2 temporary path" (dir / "object.bin.part")
            checkNoHead reporter "DL6.2" requests
            reporter.checkEq "DL6.2 request count is 4" 4 requests.size
            checkRequestsAll reporter "DL6.2" requests "GET" "/bucket/key"
            checkRangeSet reporter "DL6.2" requests
              [(0, 3), (4, 7), (8, 11), (12, 15)]
            reporter.checkEq "DL6.2 no OVER records" 0 overs
            reporter.checkEq "DL6.2 first census (openCount,maxOpen,requested,overCount)"
              ({ openCount := 2, maxOpen := 2, requested := 2, overCount := 0 } : Dl4Census)
              observation.firstCensus
            reporter.checkEq "DL6.2 final census requested" 4
              observation.finalCensus.requested
            reporter.check "DL6.2 final census maxOpen <= 2"
              (observation.finalCensus.maxOpen <= 2)
            reporter.checkEq "DL6.2 final census overCount" 0
              observation.finalCensus.overCount

/-! ## Entry point -/

def run (args : List String) : IO UInt32 := do
  let executable ←
    match args.head? with
    | some path => pure path
    | none => throw (IO.userError
      "usage: blob-transfer-leanin-download-check <path to the compiled download peer>")
  let reporter ← Reporter.new
  checkDl1 reporter executable
  checkDl2Omitted reporter executable
  checkDl2Supplied reporter executable
  checkDl2MissingLength reporter executable
  checkDl3WholeObject reporter executable
  checkDl3Refused reporter executable "DL3.2" "dl3-2"
  checkDl3Refused reporter executable "DL3.3" "dl3-3"
  checkDl3Refused reporter executable "DL3.4" "dl3-4"
  checkDl3Refused reporter executable "DL3.5" "dl3-5"
  checkDl3Refused reporter executable "DL3.6" "dl3-6"
  checkDl3Refused reporter executable "DL3.7" "dl3-7"
  checkDl4Conc reporter executable
  checkDl4Seq reporter executable
  checkDl5OptionRefusal reporter executable
  checkDl5PlanRefusal reporter executable
  checkDl5HeadRefusal reporter executable
  checkDl5PreSetCancel reporter executable
  checkDl5HeadGate reporter executable
  checkDl5RequestCancelRange reporter executable
  checkDl5StopCancelRange reporter executable
  checkDl5CommitFailure reporter executable
  checkDl6Spread reporter executable
  checkDl6ActiveCap reporter executable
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
