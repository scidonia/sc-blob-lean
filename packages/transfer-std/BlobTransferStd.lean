/-
  Sequential file transfer over the configured `Blob.Transport.Std.StdM` adapter.

  A download reads the object's declared length and ETag with a HEAD, plans byte ranges with the
  shared `Blob.Transfer.Plan.planRanges`, fetches each range in ascending order with one live
  response body at a time, streams each body piece to `<destination><temporarySuffix>`, and
  commits by renaming that temporary file only after every range completed and its byte count
  matched. A failure removes the temporary file best-effort and leaves the destination untouched.

  An upload reads the local file's byte size and sends it in one streaming `PUT` through
  `Blob.S3.Object.putObject`, whose request body is an `Http.BodySource` cursor reading 64 KiB
  pieces from the file. `Blob.S3.Object.putObject` signs the source as `UNSIGNED-PAYLOAD` and
  carries the exact `Content-Length`. The Std mode is sequential and issues one request: it does
  not implement multipart upload, retries, or concurrent parts, so `UploadOptions.partSize`,
  `concurrency`, `maxAttempts`, and `multipartThreshold` are validated but do not change the
  single streaming `PUT`.

  The transfer functions add no clock, configuration, or transport of their own; the caller
  supplies a `Blob.Client Blob.Transport.Std.StdM` with a clock effect and runs the action through
  `Blob.Transport.Std.runStd`.
-/
import Blob.Transfer
import Blob.Transfer.Plan
import Blob.S3.Object
import BlobTransportStd
import Http.Value

namespace Blob.Transfer.Std

open Blob (TransportError)

/-- Lift one adapter action into the transfer failure channel. -/
private def liftStd {α : Type} (action : Blob.Transport.Std.StdM α) :
    ExceptT Blob.Transfer.Failure Blob.Transport.Std.StdM α :=
  ExceptT.lift action

/-- Run one local I/O action, naming the operation in the failure when it throws. -/
private def liftIO {α : Type} (context : String) (action : IO α) :
    ExceptT Blob.Transfer.Failure Blob.Transport.Std.StdM α := do
  let attempt : IO (Except Blob.Transfer.Failure α) :=
    try
      pure (.ok (← action))
    catch error =>
      pure (.error (.io s!"{context}: {toString error}"))
  let result ←
    ExceptT.lift (monadLift attempt :
      Blob.Transport.Std.StdM (Except Blob.Transfer.Failure α))
  match result with
  | .ok value => pure value
  | .error failure => throw failure

/-- Map an object-operation failure onto the shared transfer failure, keeping cancellation as
its own constructor. -/
private def mapObjectFailure (failure : Blob.S3.Object.Failure) : Blob.Transfer.Failure :=
  match failure with
  | .transport (.protocol .cancelled) => .cancelled
  | other => .object other

/-- Map a response-stream carrier failure onto the shared transfer failure, keeping engine
cancellation as its own constructor. -/
private def mapTransportError : TransportError → Blob.Transfer.Failure
  | .protocol .cancelled => .cancelled
  | cause => .transport cause

/-- Remove a temporary file best-effort; a cleanup failure does not replace the transfer's own
typed failure. -/
private def removeTempBestEffort (path : System.FilePath) : IO Unit := do
  try
    IO.FS.removeFile path
  catch _ =>
    pure ()

/-- Run an action and carry its typed failure as a value, so cleanup can run before it is
returned unchanged. -/
private def captureFailure {α : Type}
    (action : ExceptT Blob.Transfer.Failure Blob.Transport.Std.StdM α) :
    ExceptT Blob.Transfer.Failure Blob.Transport.Std.StdM
      (Except Blob.Transfer.Failure α) := do
  try
    let value ← action
    pure (.ok value)
  catch failure =>
    pure (.error failure)

/-- Write one range response's body pieces to the open temporary file, requiring the received
count to equal the planned range length. Trailers are ignored. -/
private partial def drainRange
    (stream : Blob.Stream Blob.Transport.Std.StdM)
    (handle : IO.FS.Handle)
    (expected : Nat) (received : Nat) :
    ExceptT Blob.Transfer.Failure Blob.Transport.Std.StdM Unit := do
  match ← liftStd stream.next with
  | .error cause => throw (mapTransportError cause)
  | .ok none =>
      if received != expected then
        throw (.io s!"range response carried {received} bytes, expected {expected}")
  | .ok (some (.trailers _)) => drainRange stream handle expected received
  | .ok (some (.data bytes)) => do
      if received + bytes.size > expected then
        throw (.io s!"range response exceeded its planned {expected} bytes")
      liftIO "writing temporary file" (handle.write bytes)
      drainRange stream handle expected (received + bytes.size)

/-- Process one range response body, closing its stream on every path. -/
private def withRangeStream (stream : Blob.Stream Blob.Transport.Std.StdM)
    (body : ExceptT Blob.Transfer.Failure Blob.Transport.Std.StdM Unit) :
    ExceptT Blob.Transfer.Failure Blob.Transport.Std.StdM Unit := do
  let outcome ← captureFailure body
  let _ ← liftStd stream.close
  match outcome with
  | .ok () => pure ()
  | .error failure => throw failure

/-- Open the temporary file, fetch the planned ranges in ascending order, and stream each
response body into the file. The handle is flushed before this helper returns, releasing it
before the caller renames the temporary file. -/
private def writePlan (client : Blob.Client Blob.Transport.Std.StdM)
    (object : Blob.S3.ObjectRef) (plan : Blob.Transfer.Plan.RangePlan)
    (temporary : System.FilePath) :
    ExceptT Blob.Transfer.Failure Blob.Transport.Std.StdM Unit := do
  let handle ← liftIO "opening temporary file" (IO.FS.Handle.mk temporary .write)
  for range in plan.ranges do
    let answer ←
      liftStd (Blob.S3.Object.getObject client object
        { range := some (range.offset, range.offset + range.length - 1) })
    match answer with
    | .error failure => throw (mapObjectFailure failure)
    | .ok result =>
        withRangeStream result.stream do
          if result.status.code != 206 then
            throw (.io s!"range GET expected status 206, got {result.status.code}")
          drainRange result.stream handle range.length 0
  liftIO "flushing temporary file" handle.flush

/-- Download an object to `destination` sequentially through the Std transport.

Plans ranges from the object's HEAD `Content-Length` using `DownloadOptions.chunkSize`, requests
each range in ascending order with an inclusive `Range`, streams each response body to
`destination.toString ++ temporarySuffix`, and renames the temporary file to `destination` only
after every range completed and its byte count matched. The ranges are requested one at a time:
`DownloadOptions.concurrency` is validated positive but does not increase the range count in
flight in this sequential mode. A refusal of the options or of a zero chunk size happens before
the HEAD request. A zero-length object creates an empty temporary file with no range request and
commits it. Any failure removes the temporary file best-effort and leaves the destination
untouched; the result carries the total bytes written, the completed range count, and the HEAD
ETag. -/
def downloadObjectToFile
    (client : Blob.Client Blob.Transport.Std.StdM)
    (object : Blob.S3.ObjectRef)
    (destination : System.FilePath)
    (options : Blob.Transfer.DownloadOptions := {}) :
    Blob.Transport.Std.StdM (Except Blob.Transfer.Failure Blob.Transfer.DownloadResult) :=
  ExceptT.run do
    match options.validate with
    | .error failure => throw failure
    | .ok () => pure ()
    if options.chunkSize == 0 then
      throw (.plan .chunkSizeZero)
    let metadata ←
      match ← liftStd (Blob.S3.Object.headObject client object) with
      | .error failure => throw (mapObjectFailure failure)
      | .ok metadata => pure metadata
    let length ←
      match metadata.contentLength with
      | some length => pure length
      | none => throw (.io "HEAD response has no Content-Length field")
    let plan ←
      match Blob.Transfer.Plan.planRanges length options.chunkSize with
      | .ok plan => pure plan
      | .error .chunkSizeZero => throw (.plan .chunkSizeZero)
    let temporary :=
      System.FilePath.mk (destination.toString ++ options.temporarySuffix)
    let bytesWritten :=
      plan.ranges.foldl (fun total range => total + range.length) 0
    match ← captureFailure (writePlan client object plan temporary) with
    | .error failure =>
        liftM (removeTempBestEffort temporary)
        throw failure
    | .ok () =>
        let renameOutcome ← captureFailure do
          liftIO "renaming temporary file" (IO.FS.rename temporary destination)
        match renameOutcome with
        | .error failure =>
            liftM (removeTempBestEffort temporary)
            throw failure
        | .ok () =>
            pure
              { bytesWritten
                rangeCount := plan.ranges.size
                etag := metadata.etag }

/-- Upload the local file at `source` to `object` in one sequential streaming `PUT`.

The request body is an `Http.BodySource` whose declared `length` is the file's byte size and
whose reader yields 64 KiB (`64 * 1024` byte) pieces read from the file; signing is
`UNSIGNED-PAYLOAD` through `Blob.S3.Object.putObject`. The transfer issues exactly one request and
never retries. `UploadOptions` is validated before any file or network effect, but the Std
single-`PUT` mode does not implement multipart upload or retries: `partSize`, `concurrency`,
`maxAttempts`, and `multipartThreshold` are validated only and do not change the request. The
result reports the bytes pulled from the file source, `partCount = 1`, and `etag = none`, because
the `Unit`-returning `putObject` route exposes no response metadata. -/
def uploadFileToObject
    (client : Blob.Client Blob.Transport.Std.StdM)
    (object : Blob.S3.ObjectRef)
    (source : System.FilePath)
    (options : Blob.Transfer.UploadOptions := {}) :
    Blob.Transport.Std.StdM (Except Blob.Transfer.Failure Blob.Transfer.UploadResult) :=
  ExceptT.run do
    match options.validate with
    | .error failure => throw failure
    | .ok () => pure ()
    let metadata ← liftIO "reading source file metadata" (System.FilePath.metadata source)
    let fileSize := metadata.byteSize.toNat
    let pulled ← liftIO "creating upload byte counter" (IO.mkRef (0 : Nat))
    let bodySource : Http.BodySource :=
      { length := some fileSize
        openReader := do
          let handle ← IO.FS.Handle.mk source .read
          pure
            { next := do
                let bytes ← handle.read (USize.ofNat (64 * 1024))
                if bytes.size == 0 then
                  pure .end
                else do
                  pulled.modify (· + bytes.size)
                  pure (.piece bytes) } }
    match ← liftStd (Blob.S3.Object.putObject client object (.source bodySource) {}) with
    | .error failure => throw (mapObjectFailure failure)
    | .ok () =>
        let bytesRead ← liftIO "reading upload byte counter" pulled.get
        pure { bytesRead, partCount := 1, etag := none }

end Blob.Transfer.Std
