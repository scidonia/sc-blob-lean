/-
  A downstream Lean consumer prints the presign data values.

  `Blob.S3.Presign.Credentials` and `Blob.S3.Presign.PresignedUrl` are bearer material, and the
  typed `Error` values must stay free of it. This case builds a credential, a link whose query
  carries the same access key, a session token, and a signature, and every typed error; it then
  prints each value with `Repr`. The explicit `render` call is the positive control: it is the
  one operation that must write the link, including the access key, token, and signature. The
  raw secret input is the detector control for the secret key, which a link never carries.

  Each case prints one `PASS` or `FAIL` line, and the process exits nonzero on a mismatch. The
  check never prints a credential, a link, a token, a signature, or a rendered value.
-/
import Blob.S3.Presign


private def check (failures total : IO.Ref Nat) (name : String) (ok : Bool) : IO Unit := do
  total.modify (· + 1)
  if ok then
    IO.println s!"PASS {name}"
  else do
    failures.modify (· + 1)
    IO.println s!"FAIL {name}"

private def accessSentinel : String := "AKIA-B7C4C-SENTINEL-ACCESS-KEY"

private def secretSentinel : String := "b7c4c-sentinel-secret-access-key"

private def tokenSentinel : String := "b7c4c-sentinel-session-token"

private def signingKeySentinel : String := "b7c4c-sentinel-signing-key"

private def signatureSentinel : String := "b7c4c-sentinel-signature"

/-- Whether `needle` occurs in `haystack`. -/
private def appears (haystack needle : String) : Bool :=
  (haystack.splitOn needle).length > 1

private def credentials : Blob.S3.Presign.Credentials :=
  Blob.S3.Presign.Credentials.mk accessSentinel secretSentinel (some tokenSentinel)

/-- A link value whose query carries the access key, token, and signature sentinels, so a
`Repr` that writes the query is caught. -/
private def presigned : Blob.S3.Presign.PresignedUrl :=
  Blob.S3.Presign.PresignedUrl.mk
    { scheme := "https"
      host := "examplebucket.s3.amazonaws.com"
      path := "/test.txt"
      query := .raw
        ("X-Amz-Algorithm=AWS4-HMAC-SHA256" ++
          s!"&X-Amz-Credential={accessSentinel}%2F20130524%2Fus-east-1%2Fs3%2Faws4_request" ++
          "&X-Amz-Date=20130524T000000Z&X-Amz-Expires=86400" ++
          "&X-Amz-SignedHeaders=host;range" ++
          s!"&X-Amz-Security-Token={tokenSentinel}" ++
          s!"&X-Amz-Signature={signatureSentinel}") }

/-- Every typed refusal the surface declares. -/
private def errors : Array Blob.S3.Presign.Error :=
  #[.expiryOutOfRange 0, .timestampOutOfRange 0, .invalidHeader, .duplicateHeader,
    .hostHeaderNotSelectable]

private def errorsCarryMarker (marker : String) : Bool :=
  errors.any fun error => appears (reprStr error) marker

def main : IO Unit := do
  let failures ← IO.mkRef (0 : Nat)
  let total ← IO.mkRef (0 : Nat)

  let renderedCredentials := reprStr credentials
  check failures total "credentials-repr-access-key-absent"
    (!appears renderedCredentials accessSentinel)
  check failures total "credentials-repr-secret-key-absent"
    (!appears renderedCredentials secretSentinel)
  check failures total "credentials-repr-session-token-absent"
    (!appears renderedCredentials tokenSentinel)

  let renderedLink := reprStr presigned
  check failures total "link-repr-access-key-absent" (!appears renderedLink accessSentinel)
  check failures total "link-repr-secret-key-absent" (!appears renderedLink secretSentinel)
  check failures total "link-repr-session-token-absent" (!appears renderedLink tokenSentinel)
  check failures total "link-repr-signing-key-absent" (!appears renderedLink signingKeySentinel)
  check failures total "link-repr-signature-absent" (!appears renderedLink signatureSentinel)

  check failures total "error-repr-access-key-absent"
    (!errorsCarryMarker accessSentinel)
  check failures total "error-repr-secret-key-absent"
    (!errorsCarryMarker secretSentinel)
  check failures total "error-repr-session-token-absent"
    (!errorsCarryMarker tokenSentinel)
  check failures total "error-repr-signing-key-absent"
    (!errorsCarryMarker signingKeySentinel)
  check failures total "error-repr-signature-absent"
    (!errorsCarryMarker signatureSentinel)

  -- The deliberate disclosure: `render` is the one operation that writes the link.
  let rendered := Blob.S3.Presign.PresignedUrl.render presigned
  check failures total "render-discloses-access-key" (appears rendered accessSentinel)
  check failures total "render-discloses-session-token" (appears rendered tokenSentinel)
  check failures total "render-discloses-signature" (appears rendered signatureSentinel)

  -- The detector control for the secret key: a raw field-bearing input carries it, never a
  -- rendered value.
  check failures total "detector-finds-secret-key"
    (appears ("secretAccessKey=" ++ secretSentinel) secretSentinel)

  let failed ← failures.get
  let ran ← total.get
  IO.println s!"\n{ran - failed}/{ran} cases passed"
  if failed > 0 then
    IO.Process.exit 1

