/-
  A downstream S3 application caller varies only the presigned link's lifetime.

  S3 accepts a lifetime of at least one second and at most seven days, so `1` and `604800` must
  succeed while `0` and `604801` must be refused by the typed `expiryOutOfRange` result that
  carries exactly the rejected number. The case binds the result variant and payload rather than
  searching one combined output, prints one `PASS` or `FAIL` line per case, and exits nonzero on
  a mismatch.
-/
import Blob.S3.Presign


private def check (failures total : IO.Ref Nat) (name : String) (ok : Bool) : IO Unit := do
  total.modify (· + 1)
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

/-- The accepted branches: a successful result, not a refusal. -/
private def succeeded (expiresSeconds : Nat) : Bool :=
  match Blob.S3.Presign.presignGet endpoint objectRef credentials epochSeconds expiresSeconds with
  | .ok _ => true
  | .error _ => false

/-- The refused branches: the typed variant carrying exactly the rejected number. -/
private def refusedWith (expiresSeconds : Nat) : Bool :=
  match Blob.S3.Presign.presignGet endpoint objectRef credentials epochSeconds expiresSeconds with
  | .ok _ => false
  | .error error => error == .expiryOutOfRange expiresSeconds

def main : IO Unit := do
  let failures ← IO.mkRef (0 : Nat)
  let total ← IO.mkRef (0 : Nat)

  check failures total "expiry-lower-bound-accepted" (succeeded 1)
  check failures total "expiry-upper-bound-accepted" (succeeded 604800)
  check failures total "expiry-zero-refused" (refusedWith 0)
  check failures total "expiry-past-upper-bound-refused" (refusedWith 604801)

  let failed ← failures.get
  let ran ← total.get
  IO.println s!"\n{ran - failed}/{ran} cases passed"
  if failed > 0 then
    IO.Process.exit 1

