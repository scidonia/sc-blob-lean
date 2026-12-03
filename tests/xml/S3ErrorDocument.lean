import Blob.S3.Error

/-
Scenario: an S3 error body decodes to its class, code, and message.

Actor: an S3 response consumer calling the public `Blob.S3.Error` API.
Boundary: `Blob.S3.Error.parse`, applied to the UTF-8 bytes of one error body.

Given an unprefixed error document and an `s3:`-prefixed one, each carrying `Code`
`NoSuchKey`, a message, and the `RequestId`/`HostId` fields the decoded value does not use, when
the consumer invokes `parse`, then each result is the expected response: class `notFound`, the
emitted code retained exactly, and the emitted message retained exactly. The transport status
line is not part of the input, so it contributes nothing.

Why: a caller retries, reports, or reconciles based on the class while still needing the
provider's own code and message to display or log.
-/

open Blob.S3.Error

private def unprefixed : ByteArray :=
  ("<Error><Code>NoSuchKey</Code><Message>The specified key does not exist.</Message>" ++
    "<RequestId>request-1</RequestId><HostId>host-1</HostId></Error>").toUTF8

private def prefixed : ByteArray :=
  ("<s3:Error><s3:Code>NoSuchKey</s3:Code>" ++
    "<s3:Message>The specified key does not exist.</s3:Message></s3:Error>").toUTF8

private def expectedClass : ResponseClass := .notFound

private def expectedCode : String := "NoSuchKey"

private def expectedMessage : String := "The specified key does not exist."

private def responseMatches (result : Except DecodeError Response) : Bool :=
  match result with
  | .ok response =>
    response.«class» == expectedClass &&
      response.code == expectedCode &&
      response.message == expectedMessage
  | .error _ => false

def main : IO Unit := do
  if responseMatches (Blob.S3.Error.parse unprefixed) && responseMatches (Blob.S3.Error.parse prefixed) then
    IO.println
      "PASS S3E1: error bodies decode to the notFound class with the emitted code and message"
  else
    IO.eprintln
      s!"FAIL S3E1: expected two notFound responses with the emitted fields\n  unprefixed: {repr (Blob.S3.Error.parse unprefixed)}\n  prefixed:   {repr (Blob.S3.Error.parse prefixed)}"
    IO.Process.exit 1
