/-
  The planning behavior of `Blob.S3.Multipart.plan`.

  A downstream consumer calls the public `plan` function with a declared input length and a
  selected part size and reads the returned `Except PlanError Plan`. The cases pin the exact
  part ranges, the short final part, the 5 MiB / 5 GiB / 5 TiB limits, and the 10,000-part
  boundary, including the typed errors for requests that cannot be planned. No payload is
  represented: only lengths and sizes are passed, so a rejected request cannot allocate the
  input it declares.
-/
import Blob.S3.Multipart

open Blob.S3.Multipart

namespace BlobS3MultipartPlanContract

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

/-! ## Plan assertions -/

/-- The ordered `(partNumber, offset, length)` records of a plan. -/
def partRanges (declared : Plan) : Array (Nat × Nat × Nat) :=
  declared.parts.map fun part => (part.partNumber, part.offset, part.length)

/-- The final range ends exactly at the declared input length. -/
def endsAtInput (declared : Plan) : Bool :=
  match declared.parts.back? with
  | some part => part.offset + part.length == declared.inputLength
  | none => false

/-- Assert that `result` is a plan over the declared input length with the selected part size and
the expected ordered ranges. -/
def checkPlan (reporter : Reporter) (label : String)
    (expectedInputLength expectedPartSize : Nat) (expectedRanges : Array (Nat × Nat × Nat))
    (result : Except PlanError Plan) : IO Unit :=
  match result with
  | .error error =>
    reporter.fail label s!"expected a plan, got error {repr error}"
  | .ok declared => do
    reporter.checkEq s!"{label}: inputLength" expectedInputLength declared.inputLength
    reporter.checkEq s!"{label}: partSize" expectedPartSize declared.partSize
    reporter.checkEq s!"{label}: ordered (partNumber, offset, length) records"
      expectedRanges (partRanges declared)

/-- Assert that `result` is the exact typed error, reporting the plan instead if one came back. -/
def checkExactError (reporter : Reporter) (label : String) (expected : PlanError)
    (result : Except PlanError Plan) : IO Unit :=
  match result with
  | .error error => reporter.checkEq s!"{label}: error" expected error
  | .ok declared =>
    reporter.fail label s!"expected error {repr expected}, got plan {repr declared}"

/-- The first index whose record does not bind `index + 1`, `index * partSize` and `partSize` to
its part number, offset and length. -/
private def firstUnboundIndexFrom (partSize : Nat) : Nat → List PlannedPart → Option Nat
  | _, [] => none
  | index, part :: rest =>
    if part.partNumber == index + 1 && part.offset == index * partSize &&
        part.length == partSize then
      firstUnboundIndexFrom partSize (index + 1) rest
    else some index

private def firstUnboundIndex (parts : Array PlannedPart) (partSize : Nat) : Option Nat :=
  firstUnboundIndexFrom partSize 0 parts.toList

/-! ## Scenarios -/

/-- A declared input whose final part is shorter than the selected size carries three contiguous
ranges, with every non-final range exactly the selected size and the final range ending at the
declared length.
Why: a final short part must not be padded, dropped or merged with its predecessor. -/
def checkShortFinalPart (reporter : Reporter) : IO Unit := do
  reporter.checkEq "short final part: minimum part size is 5 MiB" (5 * 1024 * 1024)
    minimumPartSize
  let partSize := minimumPartSize
  let inputLength := 2 * partSize + 17
  checkPlan reporter "short final part" inputLength partSize
    #[(1, 0, partSize), (2, partSize, partSize), (3, 2 * partSize, 17)]
    (plan inputLength partSize)

/-- An input shorter than the multipart minimum is one part covering exactly its length.
Why: a single-part plan must still carry the declared input, even below the 5 MiB minimum. -/
def checkShortSinglePart (reporter : Reporter) : IO Unit := do
  let inputLength := 17
  match plan inputLength minimumPartSize with
  | .error error =>
    reporter.fail "short single part" s!"expected a plan, got error {repr error}"
  | .ok declared =>
    reporter.checkEq "short single part: inputLength" inputLength declared.inputLength
    reporter.checkEq "short single part: ordered (partNumber, offset, length) records"
      #[(1, 0, 17)] (partRanges declared)
    reporter.check "short single part: final range ends at inputLength"
      (endsAtInput declared)

/-- The largest accepted part count is exactly 10,000, and each record at index `i` carries part
number `i + 1`, offset `i * partSize` and length `partSize`, with the last range ending at the
declared length.
Why: part numbers and offsets are the provider's contract; a shifted or repeated index would
upload a different byte range than the plan names. -/
def checkMaximumCount (reporter : Reporter) : IO Unit := do
  reporter.checkEq "maximum count: maximum part count is 10,000" 10000 maximumPartCount
  let partSize := minimumPartSize
  let inputLength := 10000 * partSize
  match plan inputLength partSize with
  | .error error =>
    reporter.fail "maximum count" s!"expected a plan, got error {repr error}"
  | .ok declared =>
    reporter.checkEq "maximum count: inputLength" inputLength declared.inputLength
    reporter.checkEq "maximum count: partSize" partSize declared.partSize
    reporter.checkEq "maximum count: record count" maximumPartCount declared.parts.size
    match firstUnboundIndex declared.parts partSize with
    | some index =>
      reporter.fail "maximum count: every record binds partNumber, offset and length"
        s!"index {index} does not carry the expected part number, offset and length"
    | none =>
      reporter.pass "maximum count: every record binds partNumber, offset and length"
    reporter.check "maximum count: final range ends at inputLength"
      (endsAtInput declared)

/-- A declared input one part beyond the 10,000 limit is refused with the exact typed error
rather than shortened to fit; the caller supplies only the two lengths.
Why: silently dropping a part would lose input bytes. -/
def checkOverCountLimit (reporter : Reporter) : IO Unit := do
  checkExactError reporter "over the count limit: exact tooManyParts error"
    (.tooManyParts 10001) (plan (10001 * minimumPartSize) minimumPartSize)

/-- A one-part plan at the selected part size succeeds, while a part size above 5 GiB is refused
with the exact typed error.
Why: the per-part maximum bounds a single request; a larger declared part must not be split
behind the caller's back. -/
def checkPartSizeBoundaries (reporter : Reporter) : IO Unit := do
  reporter.checkEq "part size boundaries: maximum part size is 5 GiB" (5 * 1024 * 1024 * 1024)
    maximumPartSize
  let selected := maximumPartSize
  checkPlan reporter "part size boundaries: one part at the maximum size" selected selected
    #[(1, 0, maximumPartSize)]
    (plan selected selected)
  let tooLarge := maximumPartSize + 1
  checkExactError reporter "part size boundaries: exact partTooLarge error"
    (.partTooLarge tooLarge) (plan tooLarge tooLarge)

/-- A declared input one byte beyond the 5 TiB object maximum is refused with the exact typed
error; the caller supplies only a length.
Why: an object over the provider maximum cannot be completed, so it is reported, not truncated. -/
def checkObjectSizeBoundary (reporter : Reporter) : IO Unit := do
  reporter.checkEq "object size boundary: maximum object size is 5 TiB"
    (5 * 1024 * 1024 * 1024 * 1024) maximumObjectSize
  let inputLength := maximumObjectSize + 1
  checkExactError reporter "object size boundary: exact inputTooLarge error"
    (.inputTooLarge inputLength) (plan inputLength maximumPartSize)

/-! ## Entry point -/

def run : IO UInt32 := do
  let reporter ← Reporter.new
  checkShortFinalPart reporter
  checkShortSinglePart reporter
  checkMaximumCount reporter
  checkOverCountLimit reporter
  checkPartSizeBoundaries reporter
  checkObjectSizeBoundary reporter
  let failures ← reporter.failures.get
  let total ← reporter.total.get
  if failures == 0 then
    IO.println s!"{total} checks passed"
    pure 0
  else do
    IO.println s!"{failures} of {total} checks failed"
    pure 1

end BlobS3MultipartPlanContract

def main : IO UInt32 :=
  BlobS3MultipartPlanContract.run
