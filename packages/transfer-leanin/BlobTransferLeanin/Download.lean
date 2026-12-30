/-
  Object download over the pooled LeanIn transport (whose default `Pooled.Config.protocol`
  preference is `.http1`; range streaming uses `Pooled.Config.retainBody`, default `false`).

  A download is one operation over one `Blob.Client Blob.Transport.Leanin.PooledM` and the
  caller's file handles: it validates the options, discovers the object length (from a supplied
  `declaredLength` or one signed `HEAD`), splits that length with `Blob.Transfer.Plan.planRanges`,
  opens the temporary destination through `Common.openDownloadTemp`, fetches each planned range
  with a signed inclusive `Range` `GET`, buffers received pieces per active range and writes them
  in bounded batches (internal 256 KiB threshold) at their offset through `Common.writeAllAt`, and
  commits the temporary file with `Common.commitRename`.

  `download` runs in `IO` from an unpinned task and calls `runPooled` for each transport
  operation (`HEAD`, range `GET`, stream `next`, and stream `close`), so the pooled transport
  selects a worker lane per operation without any caller-owned worker or carrier loop. The caller
  supplies its own `Pooled` and `FileEnv` and owns their lifetimes. File actions run on a private
  executor through `LeanIn.Runtime.runWith` with the `FileEnv`'s blocking pool and hooks. Active
  ranges are capped at `min options.concurrency (max 1 (workerCount * maxConnections))` so
  opening ranges cannot fill the pooled transport's HTTP/1.1 connection capacity before any body
  is read.

  The client (`DownloadRequest.client`) carries credentials, so `DownloadRequest` derives no
  `Repr` and failure details are bounded: they name only a failure class, range numbers, and a
  status code, never a path, credential, header value, or signed URL.
-/
import Blob.Transfer
import Blob.S3.Object
import Blob.Telemetry
import Blob.Transport
import BlobTransportLeanin
import BlobTransferLeanin.Common
import BlobTransferLeanin.TransferTelemetry
import LeanIn.FS.Error
import LeanIn.FS.File
import LeanIn.Runtime.Basic
import LeanIn.Sched.Executor
import LeanIn.Task.Basic
import LeanIn.Task.Error

namespace Blob.Transfer.Leanin

/-- One download request: the signing client, the object to read, the local destination path, and
the download options plus an optional declared object length and cancellation token. -/
structure DownloadRequest where
  client : Blob.Client Blob.Transport.Leanin.PooledM
  object : Blob.S3.ObjectRef
  destination : String
  options : Blob.Transfer.DownloadOptions := {}
  /-- The object's byte length when the caller already knows it; `none` issues one signed `HEAD`. -/
  declaredLength : Option Nat := none
  /-- A cooperative cancellation token checked between requests and pieces. -/
  cancel : Option LeanIn.Task.Cancel := none

/-- Why a download did not return a result: a whole-transfer failure (options, plan, length
discovery, I/O, commit, cancellation) or a failure scoped to one planned range. -/
inductive DownloadFailure where
  | failure (cause : Blob.Transfer.Failure)
  | range (cause : Blob.Transfer.RangeFailure)
deriving Repr

/-- Largest accepted input length: `2^63 - 1`, the `LeanIn.FS.File` extent bound. -/
private def maxFileExtent : Nat := 9223372036854775807

/-- Per-range batching bound: an active range buffers pending pieces up to this many bytes before
flushing them to the temporary file in one `writeAllAt` call. A piece at or above this size is
written directly without buffering. This is an internal bound, not a public option; buffered
memory is bounded by `activeRangeLimit * batchBytes` (plus one received piece in flight). -/
private def batchBytes : Nat := 262144

/-- The first value of a response header matched case-insensitively. -/
private def headerOf? (headers : Array Http.Header) (name : String) : Option String :=
  headers.findSome? fun header => if header.nameEq name then some header.value else none

/-- Whether a transport failure is the engine's cancellation outcome. -/
private def isCancelledTransport : Blob.TransportError → Bool
  | .protocol .cancelled => true
  | _ => false

/-- Map an object-operation failure onto the transfer failure model. Cancellation stays
top-level `.cancelled`; any other failure keeps the object operation's own value. -/
private def mapObjectFailure (cause : Blob.S3.Object.Failure) : Blob.Transfer.Failure :=
  match cause with
  | .transport error =>
      if isCancelledTransport error then .cancelled else .object cause
  | _ => .object cause

/-- Transfer-scoped telemetry state allocated once when the observer is not inert: the root trace
context, the configured destination role, and the accumulated response-byte and planned-range
counts carried into the terminal record. -/
private structure TransferScope where
  observer : Blob.Telemetry.Observer
  root : Http.Telemetry.TraceContext
  destinationRole : Option Http.Telemetry.DestinationRole
  totalBytes : IO.Ref Nat
  rangeCount : IO.Ref Nat

/-- Allocate the transfer root trace and counters when the observer is not inert; an inert
observer allocates nothing. -/
private def startScope? (observer : Blob.Telemetry.Observer)
    (pooled : Blob.Transport.Leanin.Pooled) : IO (Option TransferScope) := do
  if Blob.Telemetry.Observer.isInert observer then
    pure none
  else
    match ← startTransferTrace? observer with
    | none => pure none
    | some root =>
        let totalBytes ← IO.mkRef 0
        let rangeCount ← IO.mkRef 0
        pure (some {
          observer := observer
          root := root
          destinationRole := Blob.Transport.Leanin.Pooled.destinationRole pooled
          totalBytes := totalBytes
          rangeCount := rangeCount })

/-- The pooled value carrying the transfer root span as explicit HTTP parent, or the original
value when the observer is inert. -/
private def rootScoped (pooled : Blob.Transport.Leanin.Pooled)
    (scope? : Option TransferScope) : Blob.Transport.Leanin.Pooled :=
  match scope? with
  | some scope => pooled.withParent (some scope.root)
  | none => pooled

/-- Emit the transfer-start record once at entry when the observer supplies that callback. -/
private def emitStart (scope? : Option TransferScope) : IO Unit := do
  match scope? with
  | none => pure ()
  | some scope =>
      match scope.observer.onTransferStart with
      | none => pure ()
      | some notify =>
          notify {
            direction := .download
            trace := some scope.root
            destinationRole := scope.destinationRole }

/-- Emit the terminal transfer record once after every exit path when the observer supplies that
callback, carrying the bounded outcome and accumulated response bytes and planned range count. -/
private def emitComplete (scope? : Option TransferScope)
    (result : Except DownloadFailure Blob.Transfer.DownloadResult) : IO Unit := do
  match scope? with
  | none => pure ()
  | some scope => do
      let outcome :=
        match result with
        | .ok _ => Blob.Telemetry.Outcome.success
        | .error (.failure cause) => .failure (failureKindOf cause)
        | .error (.range cause) => .failure (failureKindOf cause.failure)
      match scope.observer.onTransferComplete with
      | none => pure ()
      | some notify =>
          let totalBytes ← scope.totalBytes.get
          let rangeCount ← scope.rangeCount.get
          notify {
            direction := .download
            outcome := outcome
            bytes := { responseBytes := totalBytes }
            rangeCount := rangeCount
            retries := 0
            trace := some scope.root
            destinationRole := scope.destinationRole }

/-- Emit one range attempt observation and add its payload bytes to the transfer total. -/
private def emitAttempt (scope? : Option TransferScope) (index : Nat)
    (range : Blob.Transfer.Plan.Range) (attemptTrace? : Option Http.Telemetry.TraceContext)
    (outcome : Blob.Telemetry.Outcome) (bytes : Nat) : IO Unit := do
  match scope? with
  | none => pure ()
  | some scope => do
      scope.totalBytes.modify (· + bytes)
      match scope.observer.onAttempt with
      | none => pure ()
      | some notify =>
          notify {
            kind := .range index
            attempt := 1
            offset := range.offset
            length := range.length
            outcome := outcome
            bytes := { responseBytes := bytes }
            trace := attemptTrace?
            destinationRole := scope.destinationRole }

/-- Emit one nonzero response-payload increment for a range attempt. -/
private def emitPayload (scope? : Option TransferScope) (index : Nat)
    (attemptTrace? : Option Http.Telemetry.TraceContext) (bytes : Nat) : IO Unit := do
  if bytes == 0 then
    pure ()
  else
    match scope? with
    | none => pure ()
    | some scope =>
        match scope.observer.onPayload with
        | none => pure ()
        | some notify =>
            notify {
              kind := .range index
              attempt := 1
              direction := Http.Telemetry.PayloadDirection.response
              bytes := bytes
              trace := attemptTrace?
              destinationRole := scope.destinationRole }

/-- Read the cancellation token, if the request carries one. -/
private def isCancelled (cancel : Option LeanIn.Task.Cancel) : IO Bool := do
  match cancel with
  | none => pure false
  | some token => LeanIn.Task.Cancel.isSet token

/-- Private file executor for download file actions, separate from the pooled transport's
executor. -/
private abbrev FileExecutor := LeanIn.Runtime.Executor 256

private def freshFileExecutor : IO FileExecutor :=
  LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1

private def runFileWith {α : Type} (executor : FileExecutor) (action : FileM α) :
    IO (Except LeanIn.FS.FsError α) :=
  LeanIn.Runtime.runWith executor IO.monoNanosNow (do pure false) action

/-- Create the private file executor, mapping creation failure to a bounded `.io` failure. -/
private def createFileExecutor : IO (Except Blob.Transfer.Failure FileExecutor) := do
  try
    pure (.ok (← freshFileExecutor))
  catch _ =>
    pure (.error (.io "file executor unavailable"))

/-- Close the temporary handle best-effort (returned and thrown failures are ignored). -/
private def closeHandleBestEffort (executor : FileExecutor) (handle : LeanIn.FS.File) :
    IO Unit := do
  try
    let _ ← runFileWith executor (LeanIn.FS.File.close handle)
    pure ()
  catch _ => pure ()

/-- Remove the temporary path best-effort; a removal failure is ignored. -/
private def removeFileBestEffort (path : String) : IO Unit := do
  try IO.FS.removeFile path catch _ => pure ()

/-- Close the temporary handle and remove the temporary path, each best-effort. -/
private def cleanupFailure (executor : FileExecutor) (handle : LeanIn.FS.File)
    (tempPath : String) : IO Unit := do
  closeHandleBestEffort executor handle
  removeFileBestEffort tempPath

/-- Release an active range stream best-effort; closing is not allowed to replace the failure. -/
private def closeStreamBestEffort (pooled : Blob.Transport.Leanin.Pooled)
    (stream : Blob.Stream Blob.Transport.Leanin.PooledM) : IO Unit := do
  try
    let _ ← Blob.Transport.Leanin.runPooled pooled stream.close
    pure ()
  catch _ => pure ()

/-- Discover the object length and optional ETag: a supplied `declaredLength` needs no request,
while its absence issues one signed `HEAD` through the pooled transport. A missing or unparsable
`Content-Length` is refused before any temporary file is opened. -/
private def discoverLength (pooled : Blob.Transport.Leanin.Pooled) (request : DownloadRequest)
    (scope? : Option TransferScope) :
    IO (Except DownloadFailure (Nat × Option String)) := do
  match request.declaredLength with
  | some length => pure (.ok (length, none))
  | none =>
      match ← Blob.Transport.Leanin.runPooled (rootScoped pooled scope?)
          (Blob.S3.Object.headObject request.client request.object) with
      | .error cause => pure (.error (.failure (mapObjectFailure cause)))
      | .ok metadata =>
          match metadata.contentLength with
          | some length => pure (.ok (length, metadata.etag))
          | none =>
              pure (.error (.failure
                (.object (.build "HEAD response carried no Content-Length"))))

/-- Validate a range response head before reading its body: `206` must carry the exact
`Content-Range` for this range, `200` is accepted only for one range covering the whole object,
and a present `Content-Length` must equal the range length. -/
private def validateRangeHead (inputLength : Nat) (plan : Blob.Transfer.Plan.RangePlan)
    (range : Blob.Transfer.Plan.Range) (head : Http.StreamResponse) :
    Except Blob.Transfer.Failure Unit := do
  let code := head.status.code
  let wholeObject := plan.ranges.size == 1 && range.offset == 0 && range.length == inputLength
  if code == 206 then
    let expected := s!"bytes {range.offset}-{range.offset + range.length - 1}/{inputLength}"
    match headerOf? head.headers "content-range" with
    | some value =>
        if value.trimAscii.toString != expected then
          throw (.object (.build "range response Content-Range did not match the requested range"))
    | none => throw (.object (.build "range response omitted Content-Range"))
  else if code == 200 then
    if !wholeObject then
      throw (.object (.build "range response returned 200 for a partial range"))
  else
    throw (.object (.build s!"range response status {code} is not 206"))
  match headerOf? head.headers "content-length" with
  | some value =>
      match value.trimAscii.toString.toNat? with
      | some length =>
          if length != range.length then
            throw (.object (.build "range response Content-Length did not match the range length"))
      | none => throw (.object (.build "range response carried an invalid Content-Length"))
  | none => pure ()
  pure ()

/-- One range exchange that is open and still being read: its plan position and range, its live
response stream, how many body bytes have been accepted so far (including buffered bytes), and the
pieces buffered for the current batch. -/
private structure ActiveRange where
  index : Nat
  range : Blob.Transfer.Plan.Range
  stream : Blob.Stream Blob.Transport.Leanin.PooledM
  received : Nat
  pending : Array ByteArray := #[]
  pendingBytes : Nat := 0
  attemptTrace : Option Http.Telemetry.TraceContext := none

/-- Close every active range stream best-effort; closing never replaces the pending failure. -/
private def closeActiveStreams (pooled : Blob.Transport.Leanin.Pooled)
    (active : Array ActiveRange) : IO Unit := do
  for entry in active do
    closeStreamBestEffort pooled entry.stream

/-- Write one batch to the temporary file at an absolute offset through one
`runFileWith`/`writeAllAt` file action. A cancellation failure stays whole-transfer; any other
failure maps to a range failure for `entry`'s range. -/
private def writeBatch (executor : FileExecutor) (handle : LeanIn.FS.File)
    (entry : ActiveRange) (offset : Nat) (bytes : ByteArray) :
    IO (Except DownloadFailure Unit) := do
  match ← runFileWith executor (writeAllAt handle offset.toUInt64 bytes) with
  | .error error =>
      match failureOfFs error with
      | .cancelled => pure (.error (.failure .cancelled))
      | failure =>
          pure (.error (.range { index := entry.index, range := entry.range, failure := failure }))
  | .ok () => pure (.ok ())

/-- Flush an active range's pending pieces as one batch at the offset where the buffered bytes
begin (`range.offset + (received - pendingBytes)`), then clear the pending buffer. -/
private def flushPending (executor : FileExecutor) (handle : LeanIn.FS.File)
    (entry : ActiveRange) : IO (Except DownloadFailure ActiveRange) := do
  if entry.pendingBytes == 0 then
    pure (.ok entry)
  else
    let offset := entry.range.offset + (entry.received - entry.pendingBytes)
    let bytes :=
      if entry.pending.size == 1 then
        match entry.pending[0]? with
        | some single => single
        | none => ByteArray.empty
      else
        entry.pending.foldl (fun acc piece => acc ++ piece) ByteArray.empty
    match ← writeBatch executor handle entry offset bytes with
    | .error failure => pure (.error failure)
    | .ok () => pure (.ok { entry with pending := #[], pendingBytes := 0 })

/-- Accept one non-empty `.data` piece for an active range: a piece at or above `batchBytes`
flushes any pending batch and is written directly at its offset; a smaller piece flushes the
pending batch first when appending it would exceed `batchBytes`, then joins the pending buffer.
The accepted byte count (`received`) always includes buffered bytes. -/
private def acceptPiece (executor : FileExecutor) (handle : LeanIn.FS.File)
    (entry : ActiveRange) (bytes : ByteArray) :
    IO (Except DownloadFailure ActiveRange) := do
  if bytes.size >= batchBytes then
    match ← flushPending executor handle entry with
    | .error failure => pure (.error failure)
    | .ok cleared =>
        match ← writeBatch executor handle cleared
            (cleared.range.offset + cleared.received) bytes with
        | .error failure => pure (.error failure)
        | .ok () =>
            pure (.ok { cleared with received := cleared.received + bytes.size })
  else
    let flushed ←
      if entry.pendingBytes + bytes.size > batchBytes then
        flushPending executor handle entry
      else
        pure (.ok entry)
    match flushed with
    | .error failure => pure (.error failure)
    | .ok cleared =>
        pure (.ok { cleared with
          pending := cleared.pending.push bytes
          pendingBytes := cleared.pendingBytes + bytes.size
          received := cleared.received + bytes.size })

/-- Issue one signed range `GET`, validate its head, and return the open stream without reading
its body. A failed open or head validation closes that stream best-effort and returns its typed
failure; cancellation stays whole-transfer. -/
private def openRange (pooled : Blob.Transport.Leanin.Pooled) (request : DownloadRequest)
    (scope? : Option TransferScope) (plan : Blob.Transfer.Plan.RangePlan) (index : Nat)
    (range : Blob.Transfer.Plan.Range) :
    IO (Except DownloadFailure ActiveRange) := do
  let attemptTrace? ←
    match scope? with
    | none => pure none
    | some scope => startAttemptTrace? scope.observer scope.root
  let attemptPooled :=
    match attemptTrace? with
    | some trace => pooled.withParent (some trace)
    | none => pooled
  match ← Blob.Transport.Leanin.runPooled attemptPooled
      (Blob.S3.Object.getObject request.client request.object
        { range := some (range.offset, range.offset + range.length - 1) }) with
  | .error cause =>
      match mapObjectFailure cause with
      | .cancelled =>
          emitAttempt scope? index range attemptTrace? (.failure .cancelled) 0
          pure (.error (.failure .cancelled))
      | failure =>
          emitAttempt scope? index range attemptTrace? (.failure (failureKindOf failure)) 0
          pure (.error (.range { index := index, range := range, failure := failure }))
  | .ok result =>
      match validateRangeHead plan.inputLength plan range result.stream.response with
      | .error failure =>
          closeStreamBestEffort pooled result.stream
          emitAttempt scope? index range attemptTrace? (.failure (failureKindOf failure)) 0
          pure (.error (.range { index := index, range := range, failure := failure }))
      | .ok () =>
          pure (.ok { index := index, range := range, stream := result.stream, received := 0, attemptTrace := attemptTrace? })

/-- The maximum number of active ranges: the caller's concurrency option capped by the pooled
transport's total per-worker connection capacity. Opening more ranges than the transport can
admit concurrently would leave earlier requests holding connections while later pre-opened
requests wait before any body is read. -/
private def activeRangeLimit (pooled : Blob.Transport.Leanin.Pooled)
    (request : DownloadRequest) : Nat :=
  let capacity :=
    Blob.Transport.Leanin.Pooled.workerCount pooled *
      Blob.Transport.Leanin.Pooled.maxConnections pooled
  min request.options.concurrency (max 1 capacity)

/-- Fill the active set up to `activeRangeLimit` or the remaining planned ranges by opening the
next planned ranges in order. A cancellation or failed open returns the failure with the streams
that were opened in this call so the caller can close them. -/
private partial def fillActive
    (pooled : Blob.Transport.Leanin.Pooled)
    (request : DownloadRequest) (scope? : Option TransferScope)
    (plan : Blob.Transfer.Plan.RangePlan)
    (active : Array ActiveRange) (nextIndex : Nat) :
    IO (Except (DownloadFailure × Array ActiveRange) (Array ActiveRange × Nat)) := do
  if active.size < activeRangeLimit pooled request && nextIndex < plan.ranges.size then
    match plan.ranges[nextIndex]? with
    | none => pure (.ok (active, nextIndex))
    | some range =>
        if ← isCancelled request.cancel then
          pure (.error (.failure .cancelled, active))
        else
          match ← openRange pooled request scope? plan nextIndex range with
          | .error failure => pure (.error (failure, active))
          | .ok entry =>
              fillActive pooled request scope? plan (active.push entry) (nextIndex + 1)
  else
    pure (.ok (active, nextIndex))

/-- Emit a failure attempt for every still-active range and close its stream best-effort. An
inert observer performs only the stream close. -/
private def failActive (pooled : Blob.Transport.Leanin.Pooled)
    (scope? : Option TransferScope) (active : Array ActiveRange)
    (failure : DownloadFailure) : IO Unit := do
  match scope? with
  | none => closeActiveStreams pooled active
  | some _ => do
      let kind :=
        match failure with
        | .failure cause => failureKindOf cause
        | .range cause => failureKindOf cause.failure
      for entry in active do
        emitAttempt scope? entry.index entry.range entry.attemptTrace (.failure kind)
          entry.received
      closeActiveStreams pooled active

/-- Drive the active range streams: fill slots up to the concurrency bound, then pull one piece
from the next active stream in round-robin order. A `.data` piece is accepted into the range's
pending buffer and flushed in bounded batches at `range.offset + (received - pendingBytes)`;
trailers are ignored; a piece that would exceed `range.length` and a body that ends before
`range.length` are refused. A range is removed only after it reaches `none` with the exact length
and its pending bytes are flushed, and its slot is refilled on the next pass while ranges remain.
Any failure or cancellation discards pending bytes unflushed and closes every active stream
best-effort before returning. -/
private partial def downloadRanges
    (pooled : Blob.Transport.Leanin.Pooled)
    (executor : FileExecutor)
    (request : DownloadRequest) (handle : LeanIn.FS.File)
    (scope? : Option TransferScope)
    (plan : Blob.Transfer.Plan.RangePlan)
    (active : Array ActiveRange) (nextIndex rr : Nat) :
    IO (Except DownloadFailure Unit) := do
  match ← fillActive pooled request scope? plan active nextIndex with
  | .error (failure, openActive) =>
      failActive pooled scope? openActive failure
      pure (.error failure)
  | .ok (active', nextIndex') =>
      if active'.isEmpty then
        pure (.ok ())
      else
        let k := rr % active'.size
        match active'[k]? with
        | none => pure (.ok ())
        | some entry =>
            if ← isCancelled request.cancel then
              let failure := DownloadFailure.failure .cancelled
              failActive pooled scope? active' failure
              pure (.error failure)
            else
              match ← Blob.Transport.Leanin.runPooled pooled entry.stream.next with
              | .error cause =>
                  let failure :=
                    if isCancelledTransport cause then
                      DownloadFailure.failure .cancelled
                    else
                      .range { index := entry.index, range := entry.range, failure := .transport cause }
                  failActive pooled scope? active' failure
                  pure (.error failure)
              | .ok none =>
                  if entry.received != entry.range.length then
                    let failure :=
                      DownloadFailure.range { index := entry.index, range := entry.range, failure := .object (.build "range body ended before the requested length") }
                    failActive pooled scope? active' failure
                    pure (.error failure)
                  else
                    match ← flushPending executor handle entry with
                    | .error failure =>
                        failActive pooled scope? active' failure
                        pure (.error failure)
                    | .ok _ =>
                        emitAttempt scope? entry.index entry.range entry.attemptTrace
                          .success entry.range.length
                        let remaining := active'.eraseIdx! k
                        let nextRr := if remaining.isEmpty then 0 else k % remaining.size
                        downloadRanges pooled executor request handle scope? plan remaining
                          nextIndex' nextRr
              | .ok (some piece) =>
                  if ← isCancelled request.cancel then
                    let failure := DownloadFailure.failure .cancelled
                    failActive pooled scope? active' failure
                    pure (.error failure)
                  else
                    match piece with
                    | .trailers _ =>
                        let nextRr := (k + 1) % active'.size
                        downloadRanges pooled executor request handle scope? plan active'
                          nextIndex' nextRr
                    | .data bytes =>
                        if bytes.isEmpty then
                          let nextRr := (k + 1) % active'.size
                          downloadRanges pooled executor request handle scope? plan active'
                            nextIndex' nextRr
                        else if entry.received + bytes.size > entry.range.length then
                          let failure :=
                            DownloadFailure.range { index := entry.index, range := entry.range, failure := .object (.build "range body exceeded the requested length") }
                          failActive pooled scope? active' failure
                          pure (.error failure)
                        else
                          match ← acceptPiece executor handle entry bytes with
                          | .error failure =>
                              failActive pooled scope? active' failure
                              pure (.error failure)
                          | .ok updated =>
                              emitPayload scope? entry.index entry.attemptTrace bytes.size
                              let active'' := active'.set! k updated
                              let nextRr := (k + 1) % active''.size
                              downloadRanges pooled executor request handle scope? plan active''
                                nextIndex' nextRr

/-- Download one object to `request.destination` through the pooled LeanIn transport (whose default
`Pooled.Config.protocol` preference is `.http1`; range streaming uses `Pooled.Config.retainBody`,
default `false` non-retaining; `retainBody := true` retains the streamed body, and both retaining
and non-retaining streaming are served over HTTP/2).

Run this from an unpinned task with a `Pooled` whose executor carriers the caller keeps running;
every transport operation runs on a pooled worker lane selected by the adapter, and no caller
loop or executor is used for transport dispatch. Options, the zero chunk size, the input length
bound, and length discovery are refused before the temporary file is opened. File actions
(`openDownloadTemp`, `writeAllAt`, `File.close`, and `commitRename`) run on a private file
executor with the supplied `FileEnv`'s blocking pool and hooks; executor creation failure is a
bounded `.io` failure. Received pieces are buffered per active range up to an internal 256 KiB
threshold and flushed in bounded batches through one file action per flush; pending bytes are
flushed at range completion and before commit, and discarded on failure or cancellation. On
success the temporary handle is closed and `commitRename` puts it in place; on failure or
cancellation the handle is closed best-effort and the temporary path is removed best-effort, the
destination is never renamed or replaced, and the typed failure is returned. -/
private def runDownload
    (pooled : Blob.Transport.Leanin.Pooled)
    (env : FileEnv)
    (request : DownloadRequest)
    (scope? : Option TransferScope) :
    IO (Except DownloadFailure Blob.Transfer.DownloadResult) := do
  if ← isCancelled request.cancel then
    return .error (.failure .cancelled)
  match request.options.validate with
  | .error failure => return .error (.failure failure)
  | .ok () => pure ()
  match Blob.Transfer.Plan.planRanges 0 request.options.chunkSize with
  | .error error => return .error (.failure (.plan error))
  | .ok _ => pure ()
  let (inputLength, etag) ←
    match ← discoverLength pooled request scope? with
    | .error failure => return .error failure
    | .ok found => pure found
  if ← isCancelled request.cancel then
    return .error (.failure .cancelled)
  if inputLength > maxFileExtent then
    return .error (.failure (.io "input length exceeds 2^63 - 1"))
  let plan ←
    match Blob.Transfer.Plan.planRanges inputLength request.options.chunkSize with
    | .error error => return .error (.failure (.plan error))
    | .ok plan => pure plan
  match scope? with
  | some scope => scope.rangeCount.set plan.ranges.size
  | none => pure ()
  let tempPath := request.destination ++ request.options.temporarySuffix
  let executor ←
    match ← createFileExecutor with
    | .ok executor => pure executor
    | .error failure => return .error (.failure failure)
  let handle ←
    match ← runFileWith executor (openDownloadTemp env tempPath) with
    | .error error =>
        removeFileBestEffort tempPath
        return .error (.failure (failureOfFs error))
    | .ok handle => pure handle
  match ← downloadRanges pooled executor request handle scope? plan #[] 0 0 with
  | .error failure =>
      cleanupFailure executor handle tempPath
      match failure with
      | .failure cause => return .error (.failure cause)
      | .range cause => return .error (.range cause)
  | .ok () =>
      match ← runFileWith executor (LeanIn.FS.File.close handle) with
      | .error error =>
          cleanupFailure executor handle tempPath
          return .error (.failure (failureOfFs error))
      | .ok () =>
          match ← runFileWith executor (commitRename env tempPath request.destination) with
          | .error error =>
              cleanupFailure executor handle tempPath
              return .error (.failure (failureOfFs error))
          | .ok () =>
              return .ok
                { bytesWritten := inputLength
                  rangeCount := plan.ranges.size
                  etag := etag }

/-- Download one object to `request.destination` through the pooled LeanIn transport (whose default
`Pooled.Config.protocol` preference is `.http1`; range streaming uses `Pooled.Config.retainBody`,
default `false` non-retaining; `retainBody := true` retains the streamed body, and both retaining
and non-retaining streaming are served over HTTP/2).

Run this from an unpinned task with a `Pooled` whose executor carriers the caller keeps running;
every transport operation runs on a pooled worker lane selected by the adapter, and no caller
loop or executor is used for transport dispatch. Options, the zero chunk size, the input length
bound, and length discovery are refused before the temporary file is opened. File actions
(`openDownloadTemp`, `writeAllAt`, `File.close`, and `commitRename`) run on a private file
executor with the supplied `FileEnv`'s blocking pool and hooks; executor creation failure is a
bounded `.io` failure. Received pieces are buffered per active range up to an internal 256 KiB
threshold and flushed in bounded batches through one file action per flush; pending bytes are
flushed at range completion and before commit, and discarded on failure or cancellation. On
success the temporary handle is closed and `commitRename` puts it in place; on failure or
cancellation the handle is closed best-effort and the temporary path is removed best-effort, the
destination is never renamed or replaced, and the typed failure is returned.

The optional trailing `observer` receives bounded transfer observations only when it is not
inert: a transfer-start record before validation and one transfer-complete record on every exit,
per-range attempt records with response payload bytes and bounded outcomes, a response payload
record per accepted piece, and a trace whose root parents the length-discovery `HEAD` and whose
per-range attempt spans parent each range `GET` through `Pooled.withParent`. An inert observer
allocates no trace, copies no pooled value, emits no record, and leaves the control flow
unchanged. -/
def download
    (pooled : Blob.Transport.Leanin.Pooled)
    (env : FileEnv)
    (request : DownloadRequest)
    (observer : Blob.Telemetry.Observer := {}) :
    IO (Except DownloadFailure Blob.Transfer.DownloadResult) := do
  let scope? ← startScope? observer pooled
  emitStart scope?
  let result ← runDownload pooled env request scope?
  emitComplete scope? result
  pure result

end Blob.Transfer.Leanin
