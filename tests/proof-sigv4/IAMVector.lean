import ScCrypto
import Blob.SigV4

namespace Blob.Proof.SigV4Vector

private def iamCredentials : Blob.SigV4.Credentials :=
  { accessKeyId := "AKIDEXAMPLE"
    secretAccessKey := "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY"
    sessionToken := none }

private def iamTimestamp : Blob.SigV4.Timestamp :=
  { date := "20150830", time := "123600" }

private def iamHeaders : String :=
  "content-type:application/x-www-form-urlencoded; charset=utf-8\n" ++
    "host:iam.amazonaws.com\n" ++ "x-amz-date:20150830T123600Z\n"

private def iamCanonical : String :=
  Blob.SigV4.canonicalRequest "GET" "/" "Action=ListUsers&Version=2010-05-08"
    iamHeaders "content-type;host;x-amz-date" (ScCrypto.sha256Hex ByteArray.empty)

/-- Run the published IAM vector. It is an executable rather than an `#eval` because SHA-256 is
an OpenSSL call and the interpreter has no bridge archive linked. -/
def run : IO UInt32 := do
  let expectedHash := "f536975d06c0309214f805bb90ccff089219ecd68b2577efef23edd43b7e1a59"
  let expectedSignature := "5d672d79c15b13162d9279b0855cfba6789a8edb4c82c400e06b5924a6f2b5d7"
  let actualHash := ScCrypto.sha256Hex iamCanonical.toUTF8
  let actualSignature :=
    Blob.SigV4.signature iamCredentials iamTimestamp "us-east-1" "iam" iamCanonical
  if actualHash != expectedHash then
    IO.eprintln s!"IAM canonical-request hash mismatch: {actualHash}"
    return 1
  if actualSignature != expectedSignature then
    IO.eprintln "IAM signature mismatch"
    return 1
  IO.println "PASS SigV4 IAM ListUsers signature vector"
  return 0

end Blob.Proof.SigV4Vector

def main : IO UInt32 := Blob.Proof.SigV4Vector.run
