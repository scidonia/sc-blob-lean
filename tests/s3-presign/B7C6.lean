/-
  A downstream S3 application caller selects two header names that differ only by letter case.

  Selected header names are unique ignoring case, so the public `presignGet` must refuse
  `Range` together with `range` with the typed `duplicateHeader` variant. The case binds the
  returned variant exactly, prints only the case label and `PASS`/`FAIL`, and exits nonzero on a
  mismatch.
-/
import Blob.S3.Presign


private def check (failures : IO.Ref Nat) (name : String) (ok : Bool) : IO Unit := do
  if ok then
    IO.println s!"PASS {name}"
  else do
    failures.modify (· + 1)
    IO.println s!"FAIL {name}"

private def endpoint : Blob.S3.Endpoint :=
  { host := "s3.amazonaws.com", region := "us-east-1", pathStyle := false }

private def objectRef : Blob.S3.ObjectRef :=
  { bucket := "examplebucket", key := "test.txt" }

private def credentials : Blob.S3.Presign.Credentials :=
  Blob.S3.Presign.Credentials.of "AKIAIOSFODNN7EXAMPLE"
    "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"

private def epochSeconds : Nat := 1369353600

/-- The exact refusal: the typed variant, not a successful link or another refusal. -/
private def refusedDuplicateHeader : Bool :=
  match Blob.S3.Presign.presignGet endpoint objectRef credentials epochSeconds 86400
      #[("Range", "bytes=0-9"), ("range", "bytes=10-19")] with
  | .error .duplicateHeader => true
  | _ => false

def main : IO Unit := do
  let failures ← IO.mkRef (0 : Nat)

  check failures "case-insensitive-duplicate-refused" refusedDuplicateHeader

  let failed ← failures.get
  if failed > 0 then
    IO.Process.exit 1
