/-
An executable transitive-axiom audit for the multipart and listing proof theorems.

Every audited declaration must exist and be a theorem. Its transitive axiom set, computed by
`Lean.collectAxioms`, must be a subset of `{propext, Classical.choice, Quot.sound}`. Subset
comparison is intentional: a theorem may depend on a proper subset, as the listing prefix theorem
does. `sorryAx` is outside the allowed set, so any dependence on an unfinished proof fails.

Run from the repository root through `tests/proof-plan/run-axiom-audit.sh`.
-/
import Blob.Proof.Plan
import Blob.Proof.List
import Lean.Util.CollectAxioms
import Lean.Elab.Command
import Lean.Elab.BuiltinEvalCommand

open Lean Elab Command

private def auditedTheorems : Array Name :=
  #[
    ``Blob.Proof.Plan.orderedParts_sorted_and_permutation,
    ``Blob.Proof.Plan.partCount_bounds,
    ``Blob.Proof.Plan.buildParts_from_empty_has_partition,
    ``Blob.Proof.Plan.plan_success_is_bounded_partition,
    ``Blob.Proof.List.pages_keys_respect_server_prefix,
    ``Blob.Proof.List.pages_keys_strictlySorted_and_nodup,
    ``Blob.Proof.List.cursorTransition_finishes_on_server_progress_trace
  ]

private def allowedAxioms : Array Name :=
  #[``propext, ``Classical.choice, ``Quot.sound]

private def formatNames (names : Array Name) : String :=
  String.intercalate ", " (names.toList.map (fun name => toString name))

private def auditTheorem (name : Name) : CommandElabM Bool := do
  let env ← getEnv
  match env.find? name with
  | none =>
      logError m!"FAIL {name}: declaration not found"
      return false
  | some info =>
      if !info.isTheorem then
        logError m!"FAIL {name}: declaration is not a theorem"
        return false
      else
        let axioms ← liftCoreM <| Lean.collectAxioms name
        if axioms.contains ``sorryAx then
          logError m!"FAIL {name}: depends on sorryAx; axioms [{formatNames axioms}]"
          return false
        else if axioms.all (fun ax => allowedAxioms.contains ax) then
          logInfo m!"PASS {name}: axioms [{formatNames axioms}]"
          return true
        else
          let disallowed := axioms.filter (fun ax => !allowedAxioms.contains ax)
          logError m!"FAIL {name}: disallowed axioms [{formatNames disallowed}], observed [{formatNames axioms}]"
          return false

run_cmd do
  let mut failures : Nat := 0
  for name in auditedTheorems do
    let ok ← auditTheorem name
    unless ok do
      failures := failures + 1
  if failures = 0 then
    logInfo m!"PASS axiom audit: {auditedTheorems.size} theorems within allowed set [{formatNames allowedAxioms}]"
  else
    throwError m!"axiom audit failed for {failures} of {auditedTheorems.size} theorems"
