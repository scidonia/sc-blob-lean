import Blob.Transfer

/-
Scenario: a transfer caller plans an eleven-byte input into four-byte ranges.

Actor: a downstream transfer caller using `Blob.Transfer`.
Boundary: `Blob.Transfer.Plan.planRanges`, applied to one declared length and chunk size.

Given input length `11` and chunk size `4`, when the caller calls `planRanges 11 4` once, then
the result is `.ok` with the declared length and chunk size retained and `ranges.toList` equal to
the three expected `Range` records, each comparing its offset and length fields rather than any
rendered text.

Why: chunk splitting must cover the declared length once, in ascending order, without overlap,
and only the final range is shorter.
-/

private def expected : List Blob.Transfer.Plan.Range :=
  [ { offset := 0, length := 4 },
    { offset := 4, length := 4 },
    { offset := 8, length := 3 } ]

private def expectedPlan
    (result : Except Blob.Transfer.Plan.PlanError Blob.Transfer.Plan.RangePlan) : Bool :=
  match result with
  | .ok plan =>
      plan.inputLength == 11 &&
        plan.chunkSize == 4 &&
        plan.ranges.toList == expected
  | .error _ => false

def main : IO Unit := do
  let result := Blob.Transfer.Plan.planRanges 11 4
  if expectedPlan result then
    IO.println "PASS TP1: planRanges 11 4 yields contiguous ranges with a shorter final range"
  else
    IO.eprintln
      s!"FAIL TP1: expected ok plan with inputLength 11, chunkSize 4, ranges {repr expected}; got {repr result}"
    IO.Process.exit 1
