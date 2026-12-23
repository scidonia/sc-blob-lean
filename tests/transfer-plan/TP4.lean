import Blob.Transfer

/-
Scenario: download options default values validate and invalid values are refused.

Actor: a downstream download caller using `Blob.Transfer.DownloadOptions`.
Boundary: the public `Blob.Transfer.DownloadOptions` fields and defaults, and
`Blob.Transfer.DownloadOptions.validate`.

Given the default options, a value with `concurrency = 0`, and a value with an empty
`temporarySuffix`, when the caller constructs each value and calls `validate` once per value,
then the defaults return `.ok ()`, the zero concurrency returns exactly
`.error (.options "concurrency must be positive")`, and the empty suffix returns exactly
`.error (.options "temporarySuffix must be non-empty")`. Each refusal binds the `options`
constructor and its detail string; the valid control in the same run shows the detector
distinguishes the two outcomes.

Why: invalid concurrency or an empty suffix cannot make a safe temporary-file commit, and a
shared validation helper must refuse them with the typed option failure rather than silently
ignoring them.
-/

private def accepted (result : Except Blob.Transfer.Failure Unit) : Bool :=
  match result with
  | .ok () => true
  | _ => false

private def refusedDetail (result : Except Blob.Transfer.Failure Unit) : Option String :=
  match result with
  | .error (.options detail) => some detail
  | _ => none

def main : IO Unit := do
  let defaults : Blob.Transfer.DownloadOptions := {}
  let invalidConcurrency : Blob.Transfer.DownloadOptions := { concurrency := 0 }
  let emptySuffix : Blob.Transfer.DownloadOptions := { temporarySuffix := "" }
  let defaultResult := Blob.Transfer.DownloadOptions.validate defaults
  let concurrencyResult := Blob.Transfer.DownloadOptions.validate invalidConcurrency
  let suffixResult := Blob.Transfer.DownloadOptions.validate emptySuffix
  let ok := accepted defaultResult &&
    refusedDetail concurrencyResult == some "concurrency must be positive" &&
    refusedDetail suffixResult == some "temporarySuffix must be non-empty"
  if ok then
    IO.println
      "PASS TP4: download options validate by default and refuse zero concurrency and an empty suffix"
  else
    IO.eprintln
      s!"FAIL TP4: expected defaults=[.ok ()], concurrency=[.options \"concurrency must be positive\"], suffix=[.options \"temporarySuffix must be non-empty\"]; got defaults={repr defaultResult}, concurrency={repr concurrencyResult}, suffix={repr suffixResult}"
    IO.Process.exit 1
