import Blob.Crypto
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
    iamHeaders "content-type;host;x-amz-date" (Blob.Crypto.sha256Hex ByteArray.empty)

#eval do
  let expectedHash := "f536975d06c0309214f805bb90ccff089219ecd68b2577efef23edd43b7e1a59"
  let expectedSignature := "5d672d79c15b13162d9279b0855cfba6789a8edb4c82c400e06b5924a6f2b5d7"
  let actualHash := Blob.Crypto.sha256Hex iamCanonical.toUTF8
  let actualSignature :=
    Blob.SigV4.signature iamCredentials iamTimestamp "us-east-1" "iam" iamCanonical
  if actualHash != expectedHash then
    throw (IO.userError s!"IAM canonical-request hash mismatch: {actualHash}")
  if actualSignature != expectedSignature then
    throw (IO.userError "IAM signature mismatch")
  IO.println "PASS SigV4 IAM ListUsers signature vector"

end Blob.Proof.SigV4Vector
