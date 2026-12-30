/-
  File-backed uploads in the `Blob.Transfer.Leanin` namespace.

  `planUpload` chooses a single streaming `PUT` at or below `UploadOptions.multipartThreshold`
  (including a zero-length file) and a multipart plan above it (or for every positive length when
  the threshold is zero). `uploadFile` runs the chosen route through the pooled LeanIn transport
  (whose default `Pooled.Config.protocol` preference is `.http1`; uploads are buffered, so
  `Pooled.Config.retainBody` does not affect them): it opens the source once through
  `openUploadSource`, reads its size positionally, and
  streams either the whole file or each part from that one opaque `LeanIn.FS.File` handle through
  an `Http.BodySource` whose declared length is exact. Each source cursor reads at most 1 MiB at a
  time from the part's offset, so a part is never materialized whole; a fresh cursor starts at the
  same offset for every retry.

  Parts are uploaded concurrently with at most `options.concurrency` part attempts in flight, read
  from the plan in ascending part-number order. A part attempt that fails with a retryable transport
  failure (not cancellation) or a retryable/throttled service response is retried up to
  `options.maxAttempts` total attempts; option refusals, local file errors, cancellation, and
  non-retryable failures are returned at once. A failure stops new parts from being scheduled, waits
  for in-flight attempts to settle, aborts the multipart upload once, and returns the original typed
  failure; abort is cleanup, so a failed abort does not replace that cause. Completion is sent only
  after every part succeeded, in plan order with the received ETags, and a completion failure is
  returned without an abort because completion may already have taken effect.

  ## Runtime and concurrency

  `uploadFile` runs in `Blob.Transport.Leanin.PooledM` and creates no clock, client, transport, or
  blocking pool; the caller supplies the signed `Blob.Client PooledM`, the `FileEnv`, and the
  `Pooled` value. Every transport operation runs through `runPooled`, so the pooled transport
  selects a worker lane per operation and no caller drives a carrier loop or a particular worker.
  The single streaming `PUT` and multipart create/complete/abort run on the calling task. The
  multipart route always spawns its `options.concurrency`-bounded part workers as `IO.asTask`
  tasks, even when `options.concurrency == 1`; those are unpinned tasks, so each part attempt may
  call `runPooled` and the adapter routes each request to a worker lane. Run `uploadFile` from an
  unpinned task: the pooled transport refuses a `PooledM` operation issued from one of its own
  executor's worker lanes with a typed failure rather than blocking.

  File work (`openUploadSource`, `File.size`, `readExactAt` inside a body cursor's `next`, and
  `File.close`) runs as `FileM` actions on a private executor owned by that action or cursor, never
  on the caller's transport executor or carrier loop. The file handle is channeled into the
  caller-supplied `FileEnv`'s `BlockingPool` and `Hooks`; it is closed on every path.

  ## Failures

  Every refusal is a typed `Blob.Transfer.Failure`: option refusals are `.options`; multipart-plan
  refusals map each `Blob.S3.Multipart.PlanError` case to its matching
  `Blob.Transfer.UploadPlanError` as `.uploadPlan`, never flattened into `.options`. File
  open/size/close failures map through `failureOfFs` to `.io` or `.cancelled`; object and multipart
  failures keep `.transport` (or `.cancelled` for transport cancellation) and `.object`, with
  undecodable multipart response documents reported as bounded `.object (.build ...)` details. A
  failed multipart part attempt is wrapped once, after retry exhaustion or an immediate refusal,
  as `.part { partNumber, offset, length, failure }` carrying the planned part identity and range
  plus the mapped underlying failure, including local file read failures and cancellation. No error
  text interpolates a source path, credential, URL, upload identifier, header value, or signature.
-/
import Blob.Transfer
import Blob.S3.Multipart
import Blob.S3.Object
import Blob.Telemetry
import Blob.Transport
import BlobTransportLeanin
import BlobTransferLeanin.Common
import BlobTransferLeanin.TransferTelemetry
import LeanIn.Runtime.Basic
import LeanIn.Sched.Executor
import LeanIn.Task.Error

namespace Blob.Transfer.Leanin

open Blob.Transport.Leanin

/-- The upload mode chosen from a declared byte length and the shared upload options. -/
inductive UploadPlan where
  | single (length : Nat)
  | multipart (plan : Blob.S3.Multipart.Plan)
deriving Repr, BEq, DecidableEq

/-- Map every S3 multipart plan refusal onto its matching typed upload plan error. -/
private def mapMultipartPlanError :
    Blob.S3.Multipart.PlanError → Blob.Transfer.UploadPlanError
  | .emptyInput => .emptyInput
  | .partSizeZero => .partSizeZero
  | .partSizeTooSmall partSize => .partSizeTooSmall partSize
  | .partTooLarge largestPartSize => .partTooLarge largestPartSize
  | .inputTooLarge inputLength => .inputTooLarge inputLength
  | .tooManyParts count => .tooManyParts count

/-- Pure planning: validate options, then select a single streaming `PUT` when
`length ≤ options.multipartThreshold` (including a zero-length file), otherwise plan parts with
`Blob.S3.Multipart.plan length options.partSize`. -/
def planUpload (length : Nat) (options : Blob.Transfer.UploadOptions) :
    Except Blob.Transfer.Failure UploadPlan := do
  options.validate
  if length <= options.multipartThreshold then
    pure (.single length)
  else
    match Blob.S3.Multipart.plan length options.partSize with
    | .ok plan => pure (.multipart plan)
    | .error error => throw (.uploadPlan (mapMultipartPlanError error))

/-! ## Failure mapping -/

private def mapTransport (cause : Blob.TransportError) : Blob.Transfer.Failure :=
  match cause with
  | .protocol .cancelled => .cancelled
  | _ => .transport cause

private def mapObjectFailure : Blob.S3.Object.Failure → Blob.Transfer.Failure
  | .transport cause => mapTransport cause
  | .unsupported reason => .object (.unsupported reason)
  | .build detail => .object (.build detail)
  | .sign detail => .object (.sign detail)
  | .decode cause => .object (.decode cause)
  | .service response => .object (.service response)

private def mapMultipartFailure : Blob.S3.Multipart.Failure → Blob.Transfer.Failure
  | .transport cause => mapTransport cause
  | .unsupported reason => .object (.unsupported reason)
  | .build detail => .object (.build detail)
  | .sign detail => .object (.sign detail)
  | .service response => .object (.service response)
  | .decode cause => .object (.decode cause)
  | .document _ =>
      .object (.build "multipart response document could not be decoded")
  | .response detail => .object (.build detail)

private def retryableMultipart : Blob.S3.Multipart.Failure → Bool
  | .transport cause =>
      match cause with
      | .protocol .cancelled => false
      | _ => true
  | .service response =>
      match response.«class» with
      | .retryable => true
      | .throttled => true
      | _ => false
  | _ => false

private def fsErrorClassText : LeanIn.FS.FsError → String
  | .cancelled => "file read failed: cancelled"
  | .closed => "file read failed: handle closed"
  | .os errno _ => s!"file read failed: os error {errno}"
  | .runtime _ => "file read failed: runtime"

/-! ## Telemetry scope -/

private structure UploadScope where
  observer : Blob.Telemetry.Observer
  root : Http.Telemetry.TraceContext
  destinationRole : Option Http.Telemetry.DestinationRole
  totalBytes : IO.Ref Nat
  partCount : IO.Ref Nat
  retries : IO.Ref Nat
  emitLock : Std.BaseMutex

private def startUploadScope? (observer : Blob.Telemetry.Observer)
    (pooled : Blob.Transport.Leanin.Pooled) : IO (Option UploadScope) := do
  if Blob.Telemetry.Observer.isInert observer then
    pure none
  else
    match ← startTransferTrace? observer with
    | none => pure none
    | some root =>
        let totalBytes ← IO.mkRef 0
        let partCount ← IO.mkRef 0
        let retries ← IO.mkRef 0
        let emitLock ← Std.BaseMutex.new
        pure (some {
          observer := observer
          root := root
          destinationRole := Blob.Transport.Leanin.Pooled.destinationRole pooled
          totalBytes := totalBytes
          partCount := partCount
          retries := retries
          emitLock := emitLock })

private def rootScopedUpload (pooled : Pooled) (scope? : Option UploadScope) : Pooled :=
  match scope? with
  | some scope => pooled.withParent (some scope.root)
  | none => pooled

private def withUploadEmitLock (scope : UploadScope) (action : IO Unit) : IO Unit := do
  scope.emitLock.lock
  try
    action
  finally
    scope.emitLock.unlock

private def emitUploadStart (scope? : Option UploadScope) : IO Unit := do
  match scope? with
  | none => pure ()
  | some scope =>
      match scope.observer.onTransferStart with
      | none => pure ()
      | some notify =>
          notify {
            direction := .upload
            trace := some scope.root
            destinationRole := scope.destinationRole }

private def emitUploadComplete (scope? : Option UploadScope)
    (result : Except Blob.Transfer.Failure Blob.Transfer.UploadResult) : IO Unit := do
  match scope? with
  | none => pure ()
  | some scope => do
      let outcome :=
        match result with
        | .ok _ => Blob.Telemetry.Outcome.success
        | .error cause => .failure (failureKindOf cause)
      match scope.observer.onTransferComplete with
      | none => pure ()
      | some notify =>
          let totalBytes ← scope.totalBytes.get
          let partCount ← scope.partCount.get
          let retries ← scope.retries.get
          notify {
            direction := .upload
            outcome := outcome
            bytes := { requestBytes := totalBytes }
            partCount := partCount
            retries := retries
            trace := some scope.root
            destinationRole := scope.destinationRole }

private def emitUploadAttempt (scope? : Option UploadScope)
    (kind : Blob.Telemetry.AttemptKind) (attempt offset length : Nat)
    (attemptTrace? : Option Http.Telemetry.TraceContext)
    (outcome : Blob.Telemetry.Outcome) (bytes : Nat) : IO Unit := do
  match scope? with
  | none => pure ()
  | some scope => withUploadEmitLock scope do
      scope.totalBytes.modify (· + bytes)
      match scope.observer.onAttempt with
      | none => pure ()
      | some notify =>
          notify {
            kind := kind
            attempt := attempt
            offset := offset
            length := length
            outcome := outcome
            bytes := { requestBytes := bytes }
            trace := attemptTrace?
            destinationRole := scope.destinationRole }

private def emitUploadRetry (scope? : Option UploadScope)
    (kind : Blob.Telemetry.AttemptKind) (attempt : Nat)
    (outcome : Blob.Telemetry.Outcome)
    (attemptTrace? : Option Http.Telemetry.TraceContext) : IO Unit := do
  match scope? with
  | none => pure ()
  | some scope => withUploadEmitLock scope do
      scope.retries.modify (· + 1)
      match scope.observer.onRetry with
      | none => pure ()
      | some notify =>
          notify {
            kind := kind
            attempt := attempt
            nextAttempt := attempt + 1
            outcome := outcome
            trace := attemptTrace?
            destinationRole := scope.destinationRole }

private def emitUploadPayload (scope? : Option UploadScope)
    (kind : Blob.Telemetry.AttemptKind) (attempt : Nat)
    (attemptTrace? : Option Http.Telemetry.TraceContext) (bytes : Nat) : IO Unit := do
  if bytes == 0 then
    pure ()
  else
    match scope? with
    | none => pure ()
    | some scope => withUploadEmitLock scope do
        match scope.observer.onPayload with
        | none => pure ()
        | some notify =>
            notify {
              kind := kind
              attempt := attempt
              direction := Http.Telemetry.PayloadDirection.request
              bytes := bytes
              trace := attemptTrace?
              destinationRole := scope.destinationRole }

/-! ## Private file runner and streaming body source -/

private abbrev FileExecutor := LeanIn.Runtime.Executor 256

private def freshFileExecutor : IO FileExecutor :=
  LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1

private def runFileWith {α : Type} (executor : FileExecutor) (action : FileM α) :
    IO (Except LeanIn.FS.FsError α) :=
  LeanIn.Runtime.runWith executor IO.monoNanosNow (do pure false) action

private def runFile {α : Type} (action : FileM α) :
    IO (Except LeanIn.FS.FsError α) := do
  let executor ← freshFileExecutor
  runFileWith executor action

/-- Largest chunk one source cursor reads at a time, matching the shared helper's per-call
bound. -/
private def chunkBytes : Nat := 1048576

/-- A streaming `Http.BodySource` over `length` bytes of `file` starting at `offset`. The declared
length is exact. Each `openReader` starts a fresh cursor at `offset` with its own private file
executor, and each `next` reads at most `chunkBytes` positionally. A file read failure is recorded
in `failureSlot` and reported to the transport as `.error` with a bounded class-only detail. -/
private def partBodySource (file : LeanIn.FS.File) (offset length : Nat)
    (failureSlot : Std.Mutex (Option LeanIn.FS.FsError))
    (onBytes : Option (Nat → IO Unit) := none) : IO Http.BodySource := do
  pure
    { length := some length
      openReader := do
        let offsetRef ← IO.mkRef offset
        let remainingRef ← IO.mkRef length
        let executor ← freshFileExecutor
        pure
          { next := do
              let remaining ← remainingRef.get
              if remaining == 0 then
                pure .end
              else do
                let current ← offsetRef.get
                let want := min chunkBytes remaining
                let outcome ←
                  runFileWith executor (readExactAt file current.toUInt64 want)
                match outcome with
                | .ok bytes =>
                    let got := bytes.size
                    if got == 0 || got > remaining then
                      let error :=
                        LeanIn.FS.FsError.ioFailure
                          "upload source read returned an invalid byte count"
                      failureSlot.atomically do set (some error)
                      pure (.error "file read failed: invalid byte count")
                    else
                      offsetRef.set (current + got)
                      remainingRef.set (remaining - got)
                      match onBytes with
                      | some notify => notify got
                      | none => pure ()
                      pure (.piece bytes)
                | .error error =>
                    failureSlot.atomically do set (some error)
                    pure (.error (fsErrorClassText error)) } }

/-! ## Single PUT route -/

private def singleUpload (pooled : Pooled) (client : Blob.Client PooledM)
    (file : LeanIn.FS.File) (object : Blob.S3.ObjectRef) (length : Nat)
    (scope? : Option UploadScope) :
    IO (Except Blob.Transfer.Failure Blob.Transfer.UploadResult) := do
  let attemptTrace? ←
    match scope? with
    | none => pure none
    | some scope => startAttemptTrace? scope.observer scope.root
  let attemptPooled :=
    match attemptTrace? with
    | some trace => pooled.withParent (some trace)
    | none => pooled
  let failureSlot ← Std.Mutex.new (none : Option LeanIn.FS.FsError)
  let bytesRef? ←
    match scope? with
    | none => pure none
    | some _ => some <$> IO.mkRef 0
  let onBytes?
    : Option (Nat → IO Unit) :=
    match bytesRef? with
    | none => none
    | some ref =>
        some fun count => do
          ref.modify (· + count)
          emitUploadPayload scope? .whole 1 attemptTrace? count
  let source ← partBodySource file 0 length failureSlot onBytes?
  let result ←
    runPooled attemptPooled (Blob.S3.Object.putObject client object (.source source) {})
  let bytes ←
    match bytesRef? with
    | some ref => ref.get
    | none => pure 0
  match ← failureSlot.atomically do return (← get) with
  | some error =>
      let failure := failureOfFs error
      emitUploadAttempt scope? .whole 1 0 length attemptTrace?
        (.failure (failureKindOf failure)) bytes
      pure (.error failure)
  | none =>
      match result with
      | .ok () =>
          emitUploadAttempt scope? .whole 1 0 length attemptTrace? .success bytes
          pure (.ok
            { bytesRead := length
              partCount := 1
              etag := none })
      | .error failure =>
          let mapped := mapObjectFailure failure
          emitUploadAttempt scope? .whole 1 0 length attemptTrace?
            (.failure (failureKindOf mapped)) bytes
          pure (.error mapped)

/-! ## Multipart part route -/

private def uploadPartWithRetry (pooled : Pooled) (client : Blob.Client PooledM)
    (file : LeanIn.FS.File) (object : Blob.S3.ObjectRef) (uploadId : String)
    (part : Blob.S3.Multipart.PlannedPart) (options : Blob.Transfer.UploadOptions)
    (scope? : Option UploadScope) :
    IO (Except Blob.Transfer.Failure String) := do
  let kind := Blob.Telemetry.AttemptKind.part part.partNumber
  let partScoped (failure : Blob.Transfer.Failure) : Blob.Transfer.Failure :=
    .part
      { partNumber := part.partNumber
        offset := part.offset
        length := part.length
        failure := failure }
  let mut outcome : Option (Except Blob.Transfer.Failure String) := none
  let mut attempt := 1
  while attempt <= options.maxAttempts && outcome.isNone do
    let attemptTrace? ←
      match scope? with
      | none => pure none
      | some scope => startAttemptTrace? scope.observer scope.root
    let attemptPooled :=
      match attemptTrace? with
      | some trace => pooled.withParent (some trace)
      | none => pooled
    let failureSlot ← Std.Mutex.new (none : Option LeanIn.FS.FsError)
    let bytesRef? ←
      match scope? with
      | none => pure none
      | some _ => some <$> IO.mkRef 0
    let onBytes?
      : Option (Nat → IO Unit) :=
      match bytesRef? with
      | none => none
      | some ref =>
          some fun count => do
            ref.modify (· + count)
            emitUploadPayload scope? kind attempt attemptTrace? count
    let source ← partBodySource file part.offset part.length failureSlot onBytes?
    let result ←
      runPooled attemptPooled
        (Blob.S3.Multipart.uploadPart client object uploadId part.partNumber
          (.source source))
    let bytes ←
      match bytesRef? with
      | some ref => ref.get
      | none => pure 0
    match ← failureSlot.atomically do return (← get) with
    | some error =>
        let failure := failureOfFs error
        emitUploadAttempt scope? kind attempt part.offset part.length attemptTrace?
          (.failure (failureKindOf failure)) bytes
        outcome := some (.error (partScoped failure))
    | none =>
        match result with
        | .ok etag =>
            emitUploadAttempt scope? kind attempt part.offset part.length attemptTrace?
              .success bytes
            outcome := some (.ok etag)
        | .error failure =>
            let mapped := mapMultipartFailure failure
            let attemptOutcome :=
              Blob.Telemetry.Outcome.failure (failureKindOf mapped)
            emitUploadAttempt scope? kind attempt part.offset part.length attemptTrace?
              attemptOutcome bytes
            let retryable := retryableMultipart failure
            if retryable && attempt < options.maxAttempts then
              emitUploadRetry scope? kind attempt attemptOutcome attemptTrace?
              pure ()
            else
              outcome := some (.error (partScoped mapped))
    attempt := attempt + 1
  pure (outcome.getD (.error (partScoped (.options "maxAttempts must be positive"))))

private structure PartUploadState where
  nextIndex : Nat
  results : Array (Option (Nat × String))
  firstFailure : Option Blob.Transfer.Failure := none

private def uploadParts (pooled : Pooled) (client : Blob.Client PooledM)
    (file : LeanIn.FS.File) (object : Blob.S3.ObjectRef) (uploadId : String)
    (plan : Blob.S3.Multipart.Plan) (options : Blob.Transfer.UploadOptions)
    (scope? : Option UploadScope) :
    IO (Except Blob.Transfer.Failure (Array (Nat × String))) := do
  let parts := plan.parts
  let count := parts.size
  let state ←
    Std.Mutex.new
      ({ nextIndex := 0
         results := Array.replicate count (none : Option (Nat × String)) } :
        PartUploadState)
  let worker : IO (Option Blob.Transfer.Failure) := do
    let mut outcome : Option Blob.Transfer.Failure := none
    let mut running := true
    while running do
      let claim ← state.atomically do
        let current ← get
        match current.firstFailure with
        | some _ => return none
        | none =>
            if current.nextIndex < count then
              let index := current.nextIndex
              set { current with nextIndex := index + 1 }
              return some index
            else
              return none
      match claim with
      | none => running := false
      | some index =>
          match parts[index]? with
          | none =>
              let missing : Blob.Transfer.Failure :=
                .io "upload part index out of range"
              state.atomically do
                let current ← get
                match current.firstFailure with
                | some _ => pure ()
                | none => set { current with firstFailure := some missing }
              outcome := some missing
              running := false
          | some part =>
              match ← uploadPartWithRetry pooled client file object uploadId part options scope? with
              | .ok etag =>
                  state.atomically do
                    let current ← get
                    set
                      { current with
                        results :=
                          current.results.set! index (some (part.partNumber, etag)) }
              | .error failure =>
                  state.atomically do
                    let current ← get
                    match current.firstFailure with
                    | some _ => pure ()
                    | none => set { current with firstFailure := some failure }
                  outcome := some failure
                  running := false
    pure outcome
  let workerCount := min options.concurrency count
  let tasks ←
    (List.range workerCount).mapM fun _ =>
      IO.asTask worker _root_.Task.Priority.dedicated
  let outcomes ← tasks.mapM fun task => IO.wait task
  let mut failure : Option Blob.Transfer.Failure := none
  for outcome in outcomes do
    match outcome with
    | .error _ =>
        if failure.isNone then
          failure := some (.io "upload worker failed")
    | .ok (some failed) =>
        if failure.isNone then failure := some failed
    | .ok none => pure ()
  match failure with
  | some failed => pure (.error failed)
  | none =>
      let final ← state.atomically do return (← get)
      match final.firstFailure with
      | some failed => pure (.error failed)
      | none =>
          let mut completed : Array (Nat × String) := #[]
          let mut missing := false
          for index in List.range count do
            match final.results[index]? with
            | some (some entry) => completed := completed.push entry
            | _ => missing := true
          if missing then
            pure (.error (.io "upload part result missing"))
          else
            pure (.ok completed)

private def multipartUpload (pooled : Pooled) (client : Blob.Client PooledM)
    (file : LeanIn.FS.File) (object : Blob.S3.ObjectRef) (length : Nat)
    (plan : Blob.S3.Multipart.Plan) (options : Blob.Transfer.UploadOptions)
    (scope? : Option UploadScope) :
    IO (Except Blob.Transfer.Failure Blob.Transfer.UploadResult) := do
  let rootPooled := rootScopedUpload pooled scope?
  match ← runPooled rootPooled (Blob.S3.Multipart.createMultipartUpload client object) with
  | .error failure => pure (.error (mapMultipartFailure failure))
  | .ok uploadId =>
      match ← uploadParts pooled client file object uploadId plan options scope? with
      | .error failure =>
          -- Abort is cleanup: its outcome is discarded so the original typed cause is returned.
          let _ ←
            runPooled rootPooled
              (Blob.S3.Multipart.abortMultipartUpload client object uploadId)
          pure (.error failure)
      | .ok parts =>
          match ←
            runPooled rootPooled
              (Blob.S3.Multipart.completeMultipartUpload client object uploadId parts) with
          | .error failure => pure (.error (mapMultipartFailure failure))
          | .ok () =>
              pure (.ok
                { bytesRead := length
                  partCount := plan.parts.size
                  etag := none })

/-! ## Entry point -/

private def uploadWithHandle (pooled : Pooled) (client : Blob.Client PooledM)
    (file : LeanIn.FS.File) (object : Blob.S3.ObjectRef)
    (options : Blob.Transfer.UploadOptions)
    (scope? : Option UploadScope) :
    IO (Except Blob.Transfer.Failure Blob.Transfer.UploadResult) := do
  match ← runFile (LeanIn.FS.File.size file) with
  | .error error => pure (.error (failureOfFs error))
  | .ok size =>
      let length := size.toNat
      match planUpload length options with
      | .error failure => pure (.error failure)
      | .ok selection =>
          match selection with
          | .single selectedLength =>
              match scope? with
              | some scope => scope.partCount.set 1
              | none => pure ()
              singleUpload pooled client file object selectedLength scope?
          | .multipart plan =>
              match scope? with
              | some scope => scope.partCount.set plan.parts.size
              | none => pure ()
              multipartUpload pooled client file object length plan options scope?

private def closeAndFinish {α : Type} (file : LeanIn.FS.File)
    (result : Except Blob.Transfer.Failure α) :
    IO (Except Blob.Transfer.Failure α) := do
  match ← runFile (LeanIn.FS.File.close file) with
  | .ok () => pure result
  | .error error =>
      match result with
      | .ok _ => pure (.error (failureOfFs error))
      | .error failure => pure (.error failure)

/-- Upload the local file at `source` to `object` through the pooled LeanIn transport (whose default
`Pooled.Config.protocol` preference is `.http1`; uploads are buffered and unaffected by
`Pooled.Config.retainBody`).
Runs in `PooledM` with the caller's signed client and `FileEnv` (caller-owned `BlockingPool` and
`Hooks`). Every transport operation runs through `runPooled` on a pooled worker lane selected per
operation, so no caller computes or drives a worker lane; run it from an unpinned task. The
single streaming `PUT` and multipart create/complete/abort run on the calling task, and multipart
part attempts always run on `IO.asTask` workers even when `options.concurrency == 1`; those
workers are unpinned tasks and call `runPooled` directly.

The optional trailing `observer` receives bounded transfer observations only when it is not
inert: a transfer-start record at entry (before validation and planning) and one
transfer-complete record on every exit with the bounded outcome, summed request payload bytes,
planned part count, and retry count; one attempt record per single-`PUT` or part try with its
request payload bytes and bounded outcome (including retries and local read failures); a retry
record between a retryable failed part attempt and the next attempt; and a request payload
record per nonzero body pull. A trace whose root parents multipart create/complete/abort and
whose per-attempt span parents each single `PUT` or part `PUT` through `Pooled.withParent` is
allocated only for a non-inert observer. An inert observer allocates no trace or counter, copies
no pooled value, emits no record, and leaves the control flow and wire behavior unchanged. -/
def uploadFile
    (client : Blob.Client Blob.Transport.Leanin.PooledM)
    (env : FileEnv)
    (object : Blob.S3.ObjectRef)
    (source : String)
    (options : Blob.Transfer.UploadOptions := {})
    (observer : Blob.Telemetry.Observer := {}) :
    Blob.Transport.Leanin.PooledM
      (Except Blob.Transfer.Failure Blob.Transfer.UploadResult) := fun pooled => do
  let scope? ← startUploadScope? observer pooled
  emitUploadStart scope?
  let result ←
    match options.validate with
    | .error failure => pure (.error failure)
    | .ok () =>
        match ← runFile (openUploadSource env source) with
        | .error error => pure (.error (failureOfFs error))
        | .ok file => do
            let result ←
              try
                uploadWithHandle pooled client file object options scope?
              catch _ =>
                pure (.error (.io "upload failed"))
            closeAndFinish file result
  emitUploadComplete scope? result
  pure result

end Blob.Transfer.Leanin
