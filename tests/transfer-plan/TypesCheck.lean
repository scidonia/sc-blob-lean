import Blob.Transfer

/-
Structural check for the shared transfer and plan types.

Constructs every new type and every `Failure` constructor, reads each documented field, and
compares the types that derive `BEq` and `DecidableEq` against their defaults and each other.
Each case prints one PASS or FAIL line and the program exits nonzero when any case fails.
-/

private def check (failures : IO.Ref Nat) (name : String) (ok : Bool) : IO Unit := do
  if ok then
    IO.println s!"PASS {name}"
  else
    failures.modify (· + 1)
    IO.println s!"FAIL {name}"

private def rangeA : Blob.Transfer.Plan.Range := { offset := 4, length := 3 }

private def rangeB : Blob.Transfer.Plan.Range := { offset := 0, length := 4 }

private def planA : Blob.Transfer.Plan.RangePlan :=
  { inputLength := 11, chunkSize := 4, ranges := #[rangeA, rangeB] }

private def planLiteral : Blob.Transfer.Plan.RangePlan :=
  { inputLength := 11, chunkSize := 4, ranges := #[rangeA, rangeB] }

private def planErrorValue : Blob.Transfer.Plan.PlanError := .chunkSizeZero

private def downloadDefaults : Blob.Transfer.DownloadOptions := {}

private def downloadExplicit : Blob.Transfer.DownloadOptions :=
  { chunkSize := 8388608, concurrency := 4, temporarySuffix := ".part" }

private def uploadDefaults : Blob.Transfer.UploadOptions := {}

private def uploadExplicit : Blob.Transfer.UploadOptions :=
  { partSize := 8388608, concurrency := 4, maxAttempts := 3,
    multipartThreshold := 67108864 }

private def downloadResultDefault : Blob.Transfer.DownloadResult :=
  { bytesWritten := 11, rangeCount := 3 }

private def downloadResultExplicit : Blob.Transfer.DownloadResult :=
  { bytesWritten := 11, rangeCount := 3, etag := none }

private def downloadResultTagged : Blob.Transfer.DownloadResult :=
  { bytesWritten := 11, rangeCount := 3, etag := some "etag" }

private def uploadResultDefault : Blob.Transfer.UploadResult :=
  { bytesRead := 11, partCount := 3 }

private def uploadResultExplicit : Blob.Transfer.UploadResult :=
  { bytesRead := 11, partCount := 3, etag := none }

private def uploadResultTagged : Blob.Transfer.UploadResult :=
  { bytesRead := 11, partCount := 3, etag := some "etag" }

private def rangeFailureValue : Blob.Transfer.RangeFailure :=
  { index := 2, range := rangeA, failure := .options "detail" }

private def uploadPlanErrorValue : Blob.Transfer.UploadPlanError :=
  .partSizeTooSmall 4194304

private def partFailureValue : Blob.Transfer.PartFailure :=
  { partNumber := 2, offset := 5242880, length := 1048576, failure := .cancelled }

def main : IO Unit := do
  let failures ← IO.mkRef (0 : Nat)

  check failures "plan-types"
    (rangeA.offset == 4 && rangeA.length == 3 &&
      rangeA == { offset := 4, length := 3 } &&
      rangeA != rangeB &&
      decide (rangeA = { offset := 4, length := 3 }) &&
      planA.inputLength == 11 && planA.chunkSize == 4 && planA.ranges.size == 2 &&
      planA == planLiteral && decide (planA = planLiteral) &&
      planErrorValue == .chunkSizeZero && decide (planErrorValue = .chunkSizeZero))

  check failures "download-options-defaults"
    (downloadDefaults.chunkSize == 8388608 &&
      downloadDefaults.concurrency == 4 &&
      downloadDefaults.temporarySuffix == ".part" &&
      downloadDefaults == downloadExplicit &&
      decide (downloadDefaults = downloadExplicit) &&
      downloadDefaults != ({ concurrency := 5 } : Blob.Transfer.DownloadOptions))

  check failures "upload-options-defaults"
    (uploadDefaults.partSize == 8388608 &&
      uploadDefaults.concurrency == 4 &&
      uploadDefaults.maxAttempts == 3 &&
      uploadDefaults.multipartThreshold == 67108864 &&
      uploadDefaults == uploadExplicit &&
      decide (uploadDefaults = uploadExplicit) &&
      uploadDefaults != ({ maxAttempts := 4 } : Blob.Transfer.UploadOptions))

  check failures "download-result-fields"
    (downloadResultDefault.bytesWritten == 11 &&
      downloadResultDefault.rangeCount == 3 &&
      downloadResultDefault.etag == none &&
      downloadResultDefault == downloadResultExplicit &&
      decide (downloadResultDefault = downloadResultExplicit) &&
      downloadResultTagged.etag == some "etag" &&
      downloadResultTagged != downloadResultDefault)

  check failures "upload-result-fields"
    (uploadResultDefault.bytesRead == 11 &&
      uploadResultDefault.partCount == 3 &&
      uploadResultDefault.etag == none &&
      uploadResultDefault == uploadResultExplicit &&
      decide (uploadResultDefault = uploadResultExplicit) &&
      uploadResultTagged.etag == some "etag" &&
      uploadResultTagged != uploadResultDefault)

  let fPlan : Blob.Transfer.Failure := .plan .chunkSizeZero
  let fOptions : Blob.Transfer.Failure := .options "detail"
  let fIo : Blob.Transfer.Failure := .io "detail"
  let fTransport : Blob.Transfer.Failure := .transport (.failed "detail")
  let fObject : Blob.Transfer.Failure := .object (.build "detail")
  let fCancelled : Blob.Transfer.Failure := .cancelled
  check failures "failure-constructors"
    ((match fPlan with | .plan .chunkSizeZero => true | _ => false) &&
      (match fOptions with | .options detail => detail == "detail" | _ => false) &&
      (match fIo with | .io detail => detail == "detail" | _ => false) &&
      (match fTransport with
        | .transport (.failed detail) => detail == "detail"
        | _ => false) &&
      (match fObject with
        | .object (.build detail) => detail == "detail"
        | _ => false) &&
      (match fCancelled with | .cancelled => true | _ => false) &&
      !(reprStr fPlan).isEmpty && !(reprStr fCancelled).isEmpty)

  check failures "range-failure-fields"
    (rangeFailureValue.index == 2 &&
      rangeFailureValue.range.offset == 4 &&
      rangeFailureValue.range.length == 3 &&
      (match rangeFailureValue.failure with
        | .options detail => detail == "detail"
        | _ => false) &&
      !(reprStr rangeFailureValue).isEmpty)

  check failures "upload-plan-error-constructors"
    (uploadPlanErrorValue == .partSizeTooSmall 4194304 &&
      decide (uploadPlanErrorValue = .partSizeTooSmall 4194304) &&
      uploadPlanErrorValue != .partSizeTooSmall 4194305 &&
      (match (Blob.Transfer.UploadPlanError.emptyInput : Blob.Transfer.UploadPlanError) with
        | .emptyInput => true
        | _ => false) &&
      (match (Blob.Transfer.UploadPlanError.partSizeZero : Blob.Transfer.UploadPlanError) with
        | .partSizeZero => true
        | _ => false) &&
      (match uploadPlanErrorValue with
        | .partSizeTooSmall partSize => partSize == 4194304
        | _ => false) &&
      (match (Blob.Transfer.UploadPlanError.partTooLarge 5368709120 :
          Blob.Transfer.UploadPlanError) with
        | .partTooLarge largestPartSize => largestPartSize == 5368709120
        | _ => false) &&
      (match (Blob.Transfer.UploadPlanError.inputTooLarge 5497558138880 :
          Blob.Transfer.UploadPlanError) with
        | .inputTooLarge inputLength => inputLength == 5497558138880
        | _ => false) &&
      (match (Blob.Transfer.UploadPlanError.tooManyParts 10001 :
          Blob.Transfer.UploadPlanError) with
        | .tooManyParts count => count == 10001
        | _ => false) &&
      (Blob.Transfer.UploadPlanError.emptyInput : Blob.Transfer.UploadPlanError) != .partSizeZero &&
      (Blob.Transfer.UploadPlanError.tooManyParts 10001 : Blob.Transfer.UploadPlanError) !=
        .tooManyParts 10002 &&
      (Blob.Transfer.UploadPlanError.inputTooLarge 5497558138880 : Blob.Transfer.UploadPlanError)
        != .inputTooLarge 5497558138881 &&
      (Blob.Transfer.UploadPlanError.partTooLarge 5368709120 : Blob.Transfer.UploadPlanError) !=
        .partTooLarge 5368709121 &&
      !(reprStr uploadPlanErrorValue).isEmpty &&
      !(reprStr (Blob.Transfer.UploadPlanError.emptyInput :
        Blob.Transfer.UploadPlanError)).isEmpty)

  let fUploadPlan : Blob.Transfer.Failure :=
    .uploadPlan (.partSizeTooSmall 4194304)
  let fPart : Blob.Transfer.Failure := .part partFailureValue
  check failures "failure-upload-plan-and-part"
    ((match fUploadPlan with
        | .uploadPlan (.partSizeTooSmall partSize) => partSize == 4194304
        | _ => false) &&
      (match fPart with
        | .part cause =>
            cause.partNumber == 2 && cause.offset == 5242880 &&
            cause.length == 1048576 &&
            (match cause.failure with | .cancelled => true | _ => false)
        | _ => false) &&
      partFailureValue.partNumber == 2 &&
      partFailureValue.offset == 5242880 &&
      partFailureValue.length == 1048576 &&
      !(reprStr partFailureValue).isEmpty &&
      !(reprStr fUploadPlan).isEmpty && !(reprStr fPart).isEmpty)

  let failed ← failures.get
  if failed > 0 then
    IO.Process.exit 1
