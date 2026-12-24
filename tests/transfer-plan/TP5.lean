import Blob.Transfer

/-
Scenario: upload options default values validate and invalid values are refused in field order.

Actor: a downstream upload caller using `Blob.Transfer.UploadOptions`.
Boundary: the public `Blob.Transfer.UploadOptions` fields and defaults, and
`Blob.Transfer.UploadOptions.validate`.

Given the default options, a value with `partSize = 0`, a value with `concurrency = 0`, and a
value with `maxAttempts = 0`, when the caller constructs each value and calls `validate` once per
value, then the defaults return `.ok ()`, and the three invalid values return exactly
`.error (.options "partSize must be positive")`,
`.error (.options "concurrency must be positive")`, and
`.error (.options "maxAttempts must be positive")` in the specified field-check order. Each
refusal binds the `options` constructor and its detail string; the valid control in the same run
shows the detector distinguishes the outcomes.

Why: a zero part size, zero concurrency, or zero attempt count cannot make a bounded multipart
transfer; the shared validation helper refuses them with the typed option failure.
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
  let defaults : Blob.Transfer.UploadOptions := {}
  let zeroPartSize : Blob.Transfer.UploadOptions := { partSize := 0 }
  let zeroConcurrency : Blob.Transfer.UploadOptions := { concurrency := 0 }
  let zeroAttempts : Blob.Transfer.UploadOptions := { maxAttempts := 0 }
  let defaultResult := Blob.Transfer.UploadOptions.validate defaults
  let partSizeResult := Blob.Transfer.UploadOptions.validate zeroPartSize
  let concurrencyResult := Blob.Transfer.UploadOptions.validate zeroConcurrency
  let attemptsResult := Blob.Transfer.UploadOptions.validate zeroAttempts
  let ok := accepted defaultResult &&
    refusedDetail partSizeResult == some "partSize must be positive" &&
    refusedDetail concurrencyResult == some "concurrency must be positive" &&
    refusedDetail attemptsResult == some "maxAttempts must be positive"
  if ok then
    IO.println
      "PASS TP5: upload options validate by default and refuse zero part size, concurrency, and attempts"
  else
    IO.eprintln
      s!"FAIL TP5: expected defaults=[.ok ()], partSize=[.options \"partSize must be positive\"], concurrency=[.options \"concurrency must be positive\"], maxAttempts=[.options \"maxAttempts must be positive\"]; got defaults={repr defaultResult}, partSize={repr partSizeResult}, concurrency={repr concurrencyResult}, maxAttempts={repr attemptsResult}"
    IO.Process.exit 1
