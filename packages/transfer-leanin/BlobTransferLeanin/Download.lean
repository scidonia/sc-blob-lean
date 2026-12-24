/-
  Object download over the pooled LeanIn HTTP/1.1 transport.

  A download is one operation over one `Blob.Client Blob.Transport.Leanin.PooledM` and the
  caller's file handles: it validates the options, discovers the object length (from a supplied
  `declaredLength` or one signed `HEAD`), splits that length with `Blob.Transfer.Plan.planRanges`,
  opens the temporary destination through `Common.openDownloadTemp`, fetches each planned range
  with a signed inclusive `Range` `GET`, writes every received piece at its offset through
  `Common.writeAllAt`, and commits the temporary file with `Common.commitRename`.

  `download` runs on the carrier loop's owner thread inside `LeanIn.Runtime.withCarrierLoop`; the
  file actions are dispatched through `LeanIn.Runtime.runOn` on the supplied executor and loop.
  The caller supplies its own `Pooled`, `FileEnv`, executor, and loop and owns their lifetimes.

  The client (`DownloadRequest.client`) carries credentials, so `DownloadRequest` derives no
  `Repr` and failure details are bounded: they name only a failure class, range numbers, and a
  status code, never a path, credential, header value, or signed URL.
-/
import Blob.Transfer
import Blob.S3.Object
import Blob.Transport
import BlobTransportLeanin
import BlobTransferLeanin.Common
import LeanIn.FS.Error
import LeanIn.FS.File
import LeanIn.Runtime.Basic
import LeanIn.Task.Basic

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

/-- Map a transport failure onto the transfer failure model, keeping cancellation distinct. -/
private def mapTransport (cause : Blob.TransportError) : Blob.Transfer.Failure :=
  if isCancelledTransport cause then .cancelled else .transport cause

/-- Read the cancellation token, if the request carries one. -/
private def isCancelled (cancel : Option LeanIn.Task.Cancel) : IO Bool := do
  match cancel with
  | none => pure false
  | some token => LeanIn.Task.Cancel.isSet token

/-- Dispatch one `FileM` action on the caller's loop and executor. -/
private def runFile {cap : Nat} (lp : LeanIn.Runtime.Io.CarrierLoop)
    (executor : LeanIn.Runtime.Executor cap) {α : Type} (action : FileM α) :
    IO (Except LeanIn.FS.FsError α) :=
  LeanIn.Runtime.runOn lp executor action

/-- Close the temporary handle best-effort (returned and thrown failures are ignored). -/
private def closeHandleBestEffort {cap : Nat} (lp : LeanIn.Runtime.Io.CarrierLoop)
    (executor : LeanIn.Runtime.Executor cap) (handle : LeanIn.FS.File) : IO Unit := do
  try
    let _ ← runFile lp executor (LeanIn.FS.File.close handle)
    pure ()
  catch _ => pure ()

/-- Remove the temporary path best-effort; a removal failure is ignored. -/
private def removeFileBestEffort (path : String) : IO Unit := do
  try IO.FS.removeFile path catch _ => pure ()

/-- Close the temporary handle and remove the temporary path, each best-effort. -/
private def cleanupFailure {cap : Nat} (lp : LeanIn.Runtime.Io.CarrierLoop)
    (executor : LeanIn.Runtime.Executor cap) (handle : LeanIn.FS.File)
    (tempPath : String) : IO Unit := do
  closeHandleBestEffort lp executor handle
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
private def discoverLength (pooled : Blob.Transport.Leanin.Pooled) (request : DownloadRequest) :
    IO (Except DownloadFailure (Nat × Option String)) := do
  match request.declaredLength with
  | some length => pure (.ok (length, none))
  | none =>
      match ← Blob.Transport.Leanin.runPooled pooled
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

/-- Pull one range's pieces in arrival order, writing each `.data` piece immediately at
`range.offset + received`. Trailers are ignored; a piece that would exceed `range.length` and a
body that ends before `range.length` are refused. Cancellation is checked before each pull and
after each received piece. -/
private partial def streamRange {cap : Nat}
    (pooled : Blob.Transport.Leanin.Pooled)
    (executor : LeanIn.Runtime.Executor cap) (lp : LeanIn.Runtime.Io.CarrierLoop)
    (handle : LeanIn.FS.File) (range : Blob.Transfer.Plan.Range)
    (stream : Blob.Stream Blob.Transport.Leanin.PooledM)
    (cancel : Option LeanIn.Task.Cancel) (received : Nat) :
    IO (Except Blob.Transfer.Failure Nat) := do
  if ← isCancelled cancel then
    pure (.error .cancelled)
  else
    match ← Blob.Transport.Leanin.runPooled pooled stream.next with
    | .error cause => pure (.error (mapTransport cause))
    | .ok none =>
        if received != range.length then
          pure (.error (.object (.build "range body ended before the requested length")))
        else
          pure (.ok received)
    | .ok (some piece) =>
        if ← isCancelled cancel then
          pure (.error .cancelled)
        else
          match piece with
          | .trailers _ => streamRange pooled executor lp handle range stream cancel received
          | .data bytes =>
              if bytes.isEmpty then
                streamRange pooled executor lp handle range stream cancel received
              else if received + bytes.size > range.length then
                pure (.error (.object (.build "range body exceeded the requested length")))
              else
                match ← runFile lp executor
                    (writeAllAt handle (range.offset + received).toUInt64 bytes) with
                | .error error => pure (.error (failureOfFs error))
                | .ok () =>
                    streamRange pooled executor lp handle range stream cancel
                      (received + bytes.size)

/-- Issue one signed range `GET`, validate its head, stream its body into the temporary handle,
and close the stream best-effort when the range does not complete. -/
private def fetchRange {cap : Nat}
    (pooled : Blob.Transport.Leanin.Pooled)
    (executor : LeanIn.Runtime.Executor cap) (lp : LeanIn.Runtime.Io.CarrierLoop)
    (request : DownloadRequest) (handle : LeanIn.FS.File)
    (plan : Blob.Transfer.Plan.RangePlan) (range : Blob.Transfer.Plan.Range) :
    IO (Except Blob.Transfer.Failure Unit) := do
  match ← Blob.Transport.Leanin.runPooled pooled
      (Blob.S3.Object.getObject request.client request.object
        { range := some (range.offset, range.offset + range.length - 1) }) with
  | .error cause => pure (.error (mapObjectFailure cause))
  | .ok result =>
      match validateRangeHead plan.inputLength plan range result.stream.response with
      | .error failure =>
          closeStreamBestEffort pooled result.stream
          pure (.error failure)
      | .ok () =>
          match ← streamRange pooled executor lp handle range result.stream request.cancel 0 with
          | .ok received =>
              if received == range.length then
                pure (.ok ())
              else
                closeStreamBestEffort pooled result.stream
                pure (.error (.object (.build
                  "range body length did not match the requested range")))
          | .error failure =>
              closeStreamBestEffort pooled result.stream
              pure (.error failure)

/-- Fetch the planned ranges in ascending order. Slice 1 is sequential; each range's pieces are
written before the next range is opened. -/
private partial def downloadRanges {cap : Nat}
    (pooled : Blob.Transport.Leanin.Pooled)
    (executor : LeanIn.Runtime.Executor cap) (lp : LeanIn.Runtime.Io.CarrierLoop)
    (request : DownloadRequest) (handle : LeanIn.FS.File)
    (plan : Blob.Transfer.Plan.RangePlan) (index : Nat) :
    IO (Except DownloadFailure Unit) := do
  match plan.ranges[index]? with
  | none => pure (.ok ())
  | some range =>
      if ← isCancelled request.cancel then
        pure (.error (.failure .cancelled))
      else
        match ← fetchRange pooled executor lp request handle plan range with
        | .ok () => downloadRanges pooled executor lp request handle plan (index + 1)
        | .error failure =>
            match failure with
            | .cancelled => pure (.error (.failure .cancelled))
            | _ => pure (.error (.range { index := index, range := range, failure := failure }))

/-- Download one object to `request.destination` through the pooled LeanIn HTTP/1.1 transport.

The caller runs this on the carrier loop's owner thread inside `LeanIn.Runtime.withCarrierLoop`,
passing the `Pooled` created on the same executor and loop; file actions are dispatched with
`LeanIn.Runtime.runOn` on that executor and loop. Options, the zero chunk size, the input length
bound, and length discovery are refused before the temporary file is opened. On success the
temporary handle is closed and `commitRename` puts it in place; on failure or cancellation the
handle is closed best-effort and the temporary path is removed best-effort, the destination is
never renamed or replaced, and the typed failure is returned. -/
def download {cap : Nat}
    (pooled : Blob.Transport.Leanin.Pooled)
    (env : FileEnv)
    (executor : LeanIn.Runtime.Executor cap)
    (lp : LeanIn.Runtime.Io.CarrierLoop)
    (request : DownloadRequest) :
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
    match ← discoverLength pooled request with
    | .error failure => return .error failure
    | .ok found => pure found
  if inputLength > maxFileExtent then
    return .error (.failure (.io "input length exceeds 2^63 - 1"))
  let plan ←
    match Blob.Transfer.Plan.planRanges inputLength request.options.chunkSize with
    | .error error => return .error (.failure (.plan error))
    | .ok plan => pure plan
  let tempPath := request.destination ++ request.options.temporarySuffix
  let handle ←
    match ← runFile lp executor (openDownloadTemp env tempPath) with
    | .error error => return .error (.failure (failureOfFs error))
    | .ok handle => pure handle
  match ← downloadRanges pooled executor lp request handle plan 0 with
  | .error failure =>
      cleanupFailure lp executor handle tempPath
      match failure with
      | .failure cause => return .error (.failure cause)
      | .range cause => return .error (.range cause)
  | .ok () =>
      match ← runFile lp executor (LeanIn.FS.File.close handle) with
      | .error error =>
          cleanupFailure lp executor handle tempPath
          return .error (.failure (failureOfFs error))
      | .ok () =>
          match ← runFile lp executor (commitRename env tempPath request.destination) with
          | .error error =>
              cleanupFailure lp executor handle tempPath
              return .error (.failure (failureOfFs error))
          | .ok () =>
              return .ok
                { bytesWritten := inputLength
                  rangeCount := plan.ranges.size
                  etag := etag }

end Blob.Transfer.Leanin
