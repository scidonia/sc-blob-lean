import Blob.Transfer

/-
Scenario: a zero chunk size is refused with the typed plan error.

Actor: a downstream transfer caller using `Blob.Transfer`.
Boundary: `Blob.Transfer.Plan.planRanges`, applied to one declared length and chunk size.

Given input length `11` and chunk size `0`, when the caller calls `planRanges 11 0`, then the
result is exactly `.error .chunkSizeZero`, matched by constructor rather than by text. A positive
control calls `planRanges 11 4` in the same run and requires `.ok`, so the detector distinguishes
a success from the refusal.

Why: zero chunk size cannot make progress; the refusal is typed and carries no free-form message.
-/

private def refused
    (result : Except Blob.Transfer.Plan.PlanError Blob.Transfer.Plan.RangePlan) : Bool :=
  match result with
  | .error .chunkSizeZero => true
  | _ => false

private def accepted
    (result : Except Blob.Transfer.Plan.PlanError Blob.Transfer.Plan.RangePlan) : Bool :=
  match result with
  | .ok _ => true
  | _ => false

def main : IO Unit := do
  let zero := Blob.Transfer.Plan.planRanges 11 0
  let control := Blob.Transfer.Plan.planRanges 11 4
  if refused zero && accepted control then
    IO.println "PASS TP2: zero chunk size is refused as chunkSizeZero while a positive control succeeds"
  else
    IO.eprintln
      s!"FAIL TP2: expected zero=[.error .chunkSizeZero] and control=[.ok]; got zero={repr zero}, control={repr control}"
    IO.Process.exit 1
