/-
An executable transitive-axiom audit for the transfer-plan theorem.

Every audited declaration must exist and be a theorem. Its transitive axiom set, computed by
`Lean.collectAxioms`, must be a subset of `{propext, Classical.choice, Quot.sound}`. Subset
comparison is intentional: a theorem may depend on a proper subset. `sorryAx` is outside the
allowed set, so any dependence on an unfinished proof fails.

Run from the repository root through `tests/transfer-plan/run.sh`, or directly as
`lake env lean tests/transfer-plan/AxiomAudit.lean`.
-/
import Blob.Proof.Transfer
import Lean.Util.CollectAxioms
import Lean.Elab.Command
import Lean.Elab.BuiltinEvalCommand

open Lean Elab Command

private def auditedTheorems : Array Name :=
  #[
    ``Blob.Proof.Transfer.planRanges_success_is_partition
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
