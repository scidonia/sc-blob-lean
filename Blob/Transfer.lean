/-
  Shared transfer types: the download and upload options, results, and typed failures used by
  the transfer modes.

  This module is values only. It defines no transport, socket, clock, file, or provider call;
  a transfer implementation consumes these types and supplies the effects itself. The range plan
  comes from `Blob.Transfer.Plan`, so a download splits its declared input the same way whether
  its ranges are carried serially or concurrently.

  Options carry defaults for a conventional transfer and a validation helper that refuses a
  configuration which could not make a safe transfer: a zero range chunk size is refused by
  planning, while `DownloadOptions.validate` refuses zero concurrency and an empty temporary
  suffix, and `UploadOptions.validate` refuses a zero part size, zero concurrency, and zero
  attempt count. Each refusal is a typed `.options` failure naming the field, never a
  silently corrected value.

  Failures are typed by phase: a range-plan refusal, a multipart upload-plan refusal, an option
  refusal, an I/O refusal, a transport cause, an object operation failure, a part-scoped upload
  failure, or caller cancellation. A per-range failure wraps the plan position, the exact range,
  and the failure that stopped it, so a caller can report or retry one range without losing the
  context; a per-part failure likewise wraps the planned part identity and range plus the
  underlying failure.
-/
import Blob.Transfer.Plan
import Blob.S3.Object
import Blob.Transport

namespace Blob.Transfer

/-- Options for a download. `chunkSize` is the byte length of each planned range and is passed
to `planRanges`, which refuses zero as `.plan .chunkSizeZero`. `concurrency` is the maximum
number of ranges in flight and must be positive. `temporarySuffix` is appended to the
destination path of the temporary file renamed on commit and must be non-empty. -/
structure DownloadOptions where
  chunkSize : Nat := 8 * 1024 * 1024
  concurrency : Nat := 4
  temporarySuffix : String := ".part"
deriving Repr, BEq, DecidableEq

/-- Options for an upload. `partSize` is the byte length of each multipart part and must be
positive. `concurrency` is the maximum number of parts in flight and must be positive.
`maxAttempts` is the total attempts per part including the first, and must be positive.
`multipartThreshold` is the input byte length at or below which a single streaming PUT may be
used; a longer input uses a multipart plan, and zero selects multipart for every positive
input length. -/
structure UploadOptions where
  partSize : Nat := 8 * 1024 * 1024
  concurrency : Nat := 4
  maxAttempts : Nat := 3
  multipartThreshold : Nat := 64 * 1024 * 1024
deriving Repr, BEq, DecidableEq

/-- The outcome of a completed download: bytes written, completed range count, and the optional
provider ETag. -/
structure DownloadResult where
  bytesWritten : Nat
  rangeCount : Nat
  etag : Option String := none
deriving Repr, BEq, DecidableEq

/-- The outcome of a completed upload: bytes read, the number of requests or parts that carried
bytes (one for a single PUT), and the optional provider ETag. -/
structure UploadResult where
  bytesRead : Nat
  partCount : Nat
  etag : Option String := none
deriving Repr, BEq, DecidableEq

/-- Why a multipart upload plan was refused. Mirrors the S3 multipart plan limits
without flattening them into an options detail. -/
inductive UploadPlanError where
  | emptyInput
  | partSizeZero
  | partSizeTooSmall (partSize : Nat)
  | partTooLarge (largestPartSize : Nat)
  | inputTooLarge (inputLength : Nat)
  | tooManyParts (count : Nat)
deriving Repr, BEq, DecidableEq

mutual
  /-- Why a transfer operation did not return a result. Each constructor names the phase that
  refused or stopped it. -/
  inductive Failure where
    /-- The declared length and chunk size could not be planned. -/
    | plan (error : Blob.Transfer.Plan.PlanError)
    /-- The multipart upload plan was refused with its typed plan error. -/
    | uploadPlan (error : UploadPlanError)
    /-- The options were refused, naming the field. -/
    | options (detail : String)
    /-- A local I/O operation failed. -/
    | io (detail : String)
    /-- The carrier did not complete the exchange. -/
    | transport (cause : Blob.TransportError)
    /-- An object operation failed with its own typed failure. -/
    | object (cause : Blob.S3.Object.Failure)
    /-- A multipart part failed with its identity, range, and underlying cause. -/
    | part (cause : PartFailure)
    /-- The caller cancelled the transfer. -/
    | cancelled
  deriving Repr

  /-- A failure scoped to one planned multipart part: its one-based part number,
  zero-based byte offset, byte length, and the underlying failure that stopped it. -/
  structure PartFailure where
    partNumber : Nat
    offset : Nat
    length : Nat
    failure : Failure
  deriving Repr
end

/-- A failure scoped to one range of a plan: its zero-based position in the plan, the exact
`Range` record, and the `Failure` that stopped it. -/
structure RangeFailure where
  index : Nat
  range : Blob.Transfer.Plan.Range
  failure : Failure
deriving Repr

/-- Refuse download options that cannot make a safe download: zero concurrency and an empty
temporary suffix. -/
def DownloadOptions.validate (options : DownloadOptions) : Except Failure Unit := do
  if options.concurrency == 0 then
    throw (.options "concurrency must be positive")
  if options.temporarySuffix.isEmpty then
    throw (.options "temporarySuffix must be non-empty")
  pure ()

/-- Refuse upload options that cannot make a bounded multipart transfer: a zero part size, zero
concurrency, or zero attempt count, in that field order. -/
def UploadOptions.validate (options : UploadOptions) : Except Failure Unit := do
  if options.partSize == 0 then
    throw (.options "partSize must be positive")
  if options.concurrency == 0 then
    throw (.options "concurrency must be positive")
  if options.maxAttempts == 0 then
    throw (.options "maxAttempts must be positive")
  pure ()

end Blob.Transfer
