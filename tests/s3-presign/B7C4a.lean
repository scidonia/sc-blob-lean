/-
  A downstream signer caller prints a signer credential.

  `Blob.SigV4.Credentials` is bearer material: its access key, secret key, and session token must
  not appear in `Repr`. This case builds a credential from three distinct sentinels, renders it,
  and checks that none of them appears, while the same detector finds each sentinel in a raw
  field-bearing control text so that a blind detector cannot pass the absence cases.

  Each case prints one `PASS` or `FAIL` line, and the process exits nonzero on a mismatch. The
  check never prints the credential or its rendered form.
-/
import Blob.SigV4


private def check (failures total : IO.Ref Nat) (name : String) (ok : Bool) : IO Unit := do
  total.modify (· + 1)
  if ok then
    IO.println s!"PASS {name}"
  else do
    failures.modify (· + 1)
    IO.println s!"FAIL {name}"

private def accessSentinel : String := "AKIA-B7C4A-SENTINEL-ACCESS-KEY"

private def secretSentinel : String := "b7c4a-sentinel-secret-access-key"

private def tokenSentinel : String := "b7c4a-sentinel-session-token"

private def credentials : Blob.SigV4.Credentials :=
  { accessKeyId := accessSentinel
    secretAccessKey := secretSentinel
    sessionToken := some tokenSentinel }

/-- Whether `needle` occurs in `haystack`; used both for the redaction checks and their
controls. -/
private def appears (haystack needle : String) : Bool :=
  (haystack.splitOn needle).length > 1

/-- Field-bearing text in the shape an unredacted rendering would carry. The controls below run
the same detector over this text. -/
private def rawFieldText : String :=
  "accessKeyId=" ++ accessSentinel ++
    ";secretAccessKey=" ++ secretSentinel ++
    ";sessionToken=" ++ tokenSentinel

def main : IO Unit := do
  let failures ← IO.mkRef (0 : Nat)
  let total ← IO.mkRef (0 : Nat)

  let rendered := reprStr credentials

  check failures total "credentials-repr-access-key-absent" (!appears rendered accessSentinel)
  check failures total "credentials-repr-secret-key-absent" (!appears rendered secretSentinel)
  check failures total "credentials-repr-session-token-absent" (!appears rendered tokenSentinel)

  check failures total "detector-finds-access-key" (appears rawFieldText accessSentinel)
  check failures total "detector-finds-secret-key" (appears rawFieldText secretSentinel)
  check failures total "detector-finds-session-token" (appears rawFieldText tokenSentinel)

  let failed ← failures.get
  let ran ← total.get
  IO.println s!"\n{ran - failed}/{ran} cases passed"
  if failed > 0 then
    IO.Process.exit 1

