import Blob.Transfer

/-
Scenario: a zero input length plans an empty range list.

Actor: a downstream transfer caller using `Blob.Transfer`.
Boundary: `Blob.Transfer.Plan.planRanges`, applied to one declared length and chunk size.

Given input length `0` and chunk size `4`, when the caller calls `planRanges 0 4`, then the
result is `.ok` with the declared length and chunk size retained and `ranges.toList` equal to the
empty list: an explicitly empty plan, not a refusal and not a single zero-length range.

Why: a zero-byte input needs no range requests and must not produce a zero-length range.
-/

private def expectedPlan
    (result : Except Blob.Transfer.Plan.PlanError Blob.Transfer.Plan.RangePlan) : Bool :=
  match result with
  | .ok plan =>
      plan.inputLength == 0 &&
        plan.chunkSize == 4 &&
        plan.ranges.toList == ([] : List Blob.Transfer.Plan.Range)
  | .error _ => false

def main : IO Unit := do
  let result := Blob.Transfer.Plan.planRanges 0 4
  if expectedPlan result then
    IO.println "PASS TP3: planRanges 0 4 yields an ok plan with an empty range list"
  else
    IO.eprintln
      s!"FAIL TP3: expected ok plan with inputLength 0, chunkSize 4, empty ranges; got {repr result}"
    IO.Process.exit 1
