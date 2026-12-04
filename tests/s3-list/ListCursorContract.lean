/-
  Scenario B5L1: a bucket listing walks every response page once.

  Actor: a downstream Lean storage consumer using `Blob.S3.List.listObjectsV2` and
  `Blob.S3.List.Cursor` in `Blob.Transport.Std.StdM`, with a fixed timestamp and dummy
  credentials.
  Boundary: the consumer package imports `Blob.S3.List` and `BlobTransportStd`, calls the
  public one-page operation once and drains the public cursor, and exchanges HTTP only with the
  scripted peer bound to `127.0.0.1`.

  Given a listing configured with `prefix=photos/`, `delimiter=/`, `start-after=photos/2024/`,
  and `max-keys=2`, the consumer first calls `listObjectsV2` directly; the peer checks each
  parsed request field against its option (`list-type=2`, prefix, delimiter, start-after,
  max-keys, and no continuation token) and serves the first page. The consumer then drains the
  cursor, and the peer serves exactly three pages:
  one object plus a common prefix truncated with `token-A`; an empty truncated page with
  `token-B`; and a final page with a distinct object and `isTruncated=false`. The peer parses
  each request's query fields and rejects a request whose fields are not the ones the scripted
  page requires — the first request carries the start position and no continuation token, and
  each later request carries the previous page's token and no start position.

  Then the direct call returns exactly the first page, and the cursor yields exactly those pages
  in order, each object key appears once across them, the empty truncated page is present, and
  the final successor returns `none` without another exchange.

  Why: the listing promise is a walk over typed pages, not an unbound answer. A direct call that
  loses fields or a cursor that stops on an empty page, re-applies `startAfter`, drops a returned
  token, or asks again after a complete page loses, repeats, or misreports objects, and a caller
  cannot tell from one page.
-/
import Blob.S3.List
import BlobTransportStd

open Blob

namespace S3ListContract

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

def check (reporter : Reporter) (label : String) (condition : Bool)
    (detail : String) : IO Unit :=
  if condition then reporter.pass label
  else reporter.fail label detail

def checkEq {α : Type} [BEq α] [Repr α] (reporter : Reporter) (label : String)
    (expected actual : α) : IO Unit :=
  if expected == actual then reporter.pass label
  else reporter.fail label s!"expected {repr expected}, got {repr actual}"

end Reporter

/-! ## The scripted loopback peer -/

structure Peer where
  port : Nat
  child : IO.Process.Child { stdin := .null, stdout := .piped, stderr := .inherit }

private def readLineFrom (handle : IO.FS.Handle) (limit : Nat) : IO String := do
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

/-- A child's own exit status must be zero; a nonzero status is reported as a cleanup failure. -/
private def requireZeroExit (status : UInt32) (context : String) : IO Unit :=
  if status == 0 then pure ()
  else throw (IO.userError s!"{context} with exit status {status}")

/-- The status reaped after an intentional kill. The pinned Lean v4.35.0 Linux runtime sends
`SIGKILL`, and its wait maps a signalled status to `128 + signal`, so the intentional kill reaps
as `137`; a child that exited cleanly between the `tryWait` and the `kill` reports `0`. The
peer's natural process returns are `0`, `1`, and `2`, so any other status is a peer failure
rather than the kill's consequence and must fail. -/
private def requireKilledExit (status : UInt32) : IO Unit :=
  if status == 0 || status == 137 then pure ()
  else throw (IO.userError s!"the peer exited with status {status} during cleanup")

/-- Terminate and reap a peer process. A child that has already exited is reaped by `tryWait`,
so its own exit status is checked: a nonzero status fails. A child still running is terminated;
the status reaped after that intentional termination is either the kill's consequence or a clean
exit that landed in the window before it, so only `0` and `137` are accepted. The pinned Lean
v4.35.0 Linux runtime sends `SIGKILL` and maps the signalled status to `128 + signal`, which is
`137`, while the peer's own natural returns are `0`, `1`, and `2`; a different status is
therefore a failed peer that the race would otherwise hide, and it fails. If the kill itself
fails, the child's state is rechecked: a child that exited in between is accepted only with
status zero, and one that is still running rethrows the original kill error. A recheck error,
like every other wait error, is propagated so a cleanup problem is reported rather than silently
ignored. -/
private def stopChild
    (child : IO.Process.Child { stdin := .null, stdout := .piped, stderr := .inherit }) :
    IO Unit := do
  match ← child.tryWait with
  | some status =>
      requireZeroExit status "the peer had already exited"
  | none => do
      let killed ←
        try
          child.kill
          pure none
        catch error => pure (some error)
      match killed with
      | none => do
          let status ← child.wait
          requireKilledExit status
      | some killError => do
          match ← child.tryWait with
          | some status =>
              requireZeroExit status s!"the peer kill failed: {killError}"
          | none => throw killError

private def stopPeer (peer : Peer) : IO Unit :=
  stopChild peer.child

private def startPeer (executable mode : String) : IO Peer := do
  let child : IO.Process.Child { stdin := .null, stdout := .piped, stderr := .inherit } ←
    IO.Process.spawn {
      cmd := executable
      args := #[mode]
      stdin := .null
      stdout := .piped
      stderr := .inherit }
  let line ← readLineFrom child.stdout 128
  let text := line.trimAscii.toString
  let port? : Option Nat :=
    if text.startsWith "PORT " then (text.drop 5).toString.toNat? else none
  match port? with
  | some port => pure { port, child }
  | none => do
      let stopped ←
        try
          stopChild child
          pure none
        catch error => pure (some error)
      match stopped with
      | none =>
          throw (IO.userError s!"the peer printed {reprStr text} instead of a port line")
      | some error =>
          throw (IO.userError
            s!"the peer printed {reprStr text} instead of a port line; stopping it failed: {error}")

private def withPeer (reporter : Reporter) (executable mode : String)
    (body : Peer → IO Unit) : IO Unit := do
  try
    let peer ← startPeer executable mode
    let outcome ←
      try
        body peer
        pure none
      catch error => pure (some error)
    let stopped ←
      try
        stopPeer peer
        pure none
      catch error => pure (some error)
    match stopped with
    | none => pure ()
    | some error => reporter.fail s!"peer {mode} stops" (toString error)
    match outcome with
    | none => pure ()
    | some error => reporter.fail s!"peer {mode}" (toString error)
  catch error => reporter.fail s!"peer {mode} starts" (toString error)

/-! ## The consumer's client and options -/

private def endpoint (port : Nat) : Blob.S3.Endpoint :=
  { scheme := "http", host := "127.0.0.1", port := some port, region := "test" }

/-- The fixed request time. The signer reads no clock; the client's clock effect supplies this
value, so the exchange is reproducible. -/
private def fixedTimestamp : Blob.SigV4.Timestamp :=
  { date := "20260101", time := "000000" }

private def makeClient (port : Nat) : Blob.Client Blob.Transport.Std.StdM :=
  { endpoint := endpoint port
    credentials :=
      { accessKeyId := "contract-access", secretAccessKey := "contract-secret" }
    clock := pure fixedTimestamp }

/-- The listing the scenario drains. `startAfter` is a first-request position; the cursor must
clear it once it advances with a continuation token. -/
private def contractOptions : Blob.S3.ListOptions :=
  { keyPrefix := some "photos/"
    delimiter := some "/"
    startAfter := some "photos/2024/"
    maxKeys := some 2 }

/-! ## The contracted pages -/

private def firstObject : Blob.S3.ObjectSummary :=
  { key := "photos/2024/a.jpg", etag := "\"etag-a\"", size := 11,
    lastModified := "2026-12-01T10:00:00.000Z" }

private def lastObject : Blob.S3.ObjectSummary :=
  { key := "photos/2025/b.jpg", etag := "\"etag-b\"", size := 22,
    lastModified := "2026-12-01T11:00:00.000Z" }

private def firstPage : Blob.S3.ListPage :=
  { objects := #[firstObject], commonPrefixes := #["photos/2025/"],
    isTruncated := true, nextContinuationToken := some "token-A" }

private def emptyTruncatedPage : Blob.S3.ListPage :=
  { objects := #[], commonPrefixes := #[],
    isTruncated := true, nextContinuationToken := some "token-B" }

private def lastPage : Blob.S3.ListPage :=
  { objects := #[lastObject], commonPrefixes := #[],
    isTruncated := false, nextContinuationToken := none }

private def expectedPages : Array Blob.S3.ListPage :=
  #[firstPage, emptyTruncatedPage, lastPage]

private def summaryEquals (a b : Blob.S3.ObjectSummary) : Bool :=
  a.key == b.key && a.etag == b.etag && a.size == b.size &&
    a.lastModified == b.lastModified

private def pageEquals (a b : Blob.S3.ListPage) : Bool :=
  a.objects.size == b.objects.size &&
    (a.objects.toList.zip b.objects.toList).all
      (fun pair => summaryEquals pair.1 pair.2) &&
    a.commonPrefixes == b.commonPrefixes &&
    a.isTruncated == b.isTruncated &&
    a.nextContinuationToken == b.nextContinuationToken

private def pagesEqual (a b : Array Blob.S3.ListPage) : Bool :=
  a.size == b.size &&
    (a.toList.zip b.toList).all (fun pair => pageEquals pair.1 pair.2)

private def keysOf (pages : Array Blob.S3.ListPage) : Array String :=
  pages.foldl (fun keys page =>
    page.objects.foldl (fun keys object => keys.push object.key) keys) #[]

private def expectedKeys : Array String := keysOf expectedPages

/-! ## Draining the public cursor -/

private structure DrainResult where
  pages : Array Blob.S3.ListPage
  problem : Option String
  terminalNone : Bool

/-- Thread each returned successor and stop on a failure. The final call is made only after the
three scripted pages, so its `none` is the terminal successor's answer rather than an early end.
No page or error is invented when a call refuses. -/
private def drain (client : Blob.Client Blob.Transport.Std.StdM) : IO DrainResult := do
  let mut cursor := Blob.S3.List.Cursor.start client "bucket" contractOptions
  let mut pages : Array Blob.S3.ListPage := #[]
  let mut problem : Option String := none
  for pageIndex in List.range 3 do
    if problem.isNone then
      match ← Blob.Transport.Std.runStd {} (Blob.S3.List.Cursor.next cursor) with
      | .error error => problem := some s!"page {pageIndex + 1} failed: {repr error}"
      | .ok none =>
          problem := some s!"page {pageIndex + 1}: the cursor ended before the scripted page"
      | .ok (some (page, next)) =>
          pages := pages.push page
          cursor := next
  let mut terminalNone := false
  if problem.isNone then
    match ← Blob.Transport.Std.runStd {} (Blob.S3.List.Cursor.next cursor) with
    | .error error => problem := some s!"the terminal successor failed: {repr error}"
    | .ok none => terminalNone := true
    | .ok (some _) => problem := some "the terminal successor returned another page"
  pure { pages, problem, terminalNone }

/-! ## The contract's assertions -/

private def checkContract (reporter : Reporter) (result : DrainResult) : IO Unit := do
  let drainDetail :=
    match result.problem with
    | some problem => s!" ({problem})"
    | none => ""
  reporter.check "B5L1: the cursor yields the scripted pages in order"
    (pagesEqual result.pages expectedPages)
    s!"expected {repr expectedPages}, got {repr result.pages}{drainDetail}"
  reporter.checkEq "B5L1: every object key appears once across the pages"
    expectedKeys (keysOf result.pages)
  reporter.check "B5L1: the terminal successor returns none"
    result.terminalNone
    (match result.problem with
     | some problem => problem
     | none => "the terminal successor returned another page")
  reporter.check "B5L1: the drain reported no listing error" result.problem.isNone
    (result.problem.getD "")

/-- The direct call must return the exact first page: every object field, the common prefix,
the truncation flag, and the continuation token. -/
private def checkDirectPage (reporter : Reporter)
    (result : Except Blob.S3.List.Error Blob.S3.ListPage) : IO Unit :=
  let label := "B5L1: the direct listing call returns the exact first page"
  match result with
  | .ok page =>
      reporter.check label (pageEquals page firstPage)
        s!"expected {repr firstPage}, got {repr page}"
  | .error error =>
      reporter.fail label s!"the direct call failed: {repr error}"

/-! ## Entry point -/

def run (args : List String) : IO UInt32 := do
  let executable ←
    match args.head? with
    | some path => pure path
    | none => throw (IO.userError
      "usage: blob-s3-list-check <path to the compiled tests/s3-list peer>")
  let reporter ← Reporter.new
  withPeer reporter executable "direct" fun peer => do
    let client := makeClient peer.port
    let page ← Blob.Transport.Std.runStd {}
      (Blob.S3.List.listObjectsV2 client "bucket" contractOptions)
    checkDirectPage reporter page
  withPeer reporter executable "cursor" fun peer => do
    let client := makeClient peer.port
    let result ← drain client
    checkContract reporter result
  let failures ← reporter.failures.get
  let total ← reporter.total.get
  if failures == 0 then
    IO.println s!"{total} checks passed"
    pure 0
  else do
    IO.println s!"{failures} of {total} checks failed"
    pure 1

end S3ListContract

def main (args : List String) : IO UInt32 :=
  S3ListContract.run args
