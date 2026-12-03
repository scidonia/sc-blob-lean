/-
  A downstream S3 application caller selects `host` as an extra signed header.

  `host` comes from the URL authority and the presigner signs it itself, so the public
  `presignGet` must refuse a caller-supplied `Host` with the typed `hostHeaderNotSelectable`
  variant. The case binds the returned variant exactly, prints only the case label and
  `PASS`/`FAIL`, and exits nonzero on a mismatch.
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
private def refusedHostHeader : Bool :=
  match Blob.S3.Presign.presignGet endpoint objectRef credentials epochSeconds 86400
      #[("Host", "caller.example")] with
  | .error .hostHeaderNotSelectable => true
  | _ => false

def main : IO Unit := do
  let failures ← IO.mkRef (0 : Nat)

  check failures "caller-selected-host-refused" refusedHostHeader

  let failed ← failures.get
  if failed > 0 then
    IO.Process.exit 1
