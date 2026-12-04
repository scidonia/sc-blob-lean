import Blob.S3.Error

/-
Scenario: an S3 response consumer gets an unusable error body refused.

Actor: an S3 response consumer calling the public `Blob.S3.Error` API.
Boundary: `Blob.S3.Error.parse`, applied to the UTF-8 bytes of one error body.

Given a body with a mismatched closing tag, an empty body, a body whose root is not `Error`, an
error missing `Code`, an error missing `Message`, a `DOCTYPE` naming an external identifier, an
undeclared entity in the message, and a body one byte above the document bound, when the consumer
invokes `parse`, then each result is the matching refusal: an XML parser category, the
wrong-root or missing-field error, the dedicated DTD/entity error, or `tooLarge` — never a
response with invented fields. A well-formed, LF-formatted body with an unknown code is the
affirmative control: the line endings are ordinary XML input and must decode as `other`.

Why: `Message` may be displayed to a user and `Code` drives the caller's next action, so a body
that does not carry both is refused rather than completed by default.
-/

open Blob.S3.Error

private def parseCode (result : Except DecodeError Response) : Option Blob.Xml.ParseCode :=
  match result with
  | .error (.xml (.parse code _ _)) => some code
  | _ => none

private def isUnsupportedDtd (result : Except DecodeError Response) : Bool :=
  match result with
  | .error (.xml (.unsupportedDtd _)) => true
  | _ => false

private def isUndefinedEntity (result : Except DecodeError Response) : Bool :=
  match result with
  | .error (.xml (.undefinedEntity _)) => true
  | _ => false

private def isUnexpectedRoot (result : Except DecodeError Response) : Bool :=
  match result with
  | .error (.unexpectedRoot "Error" "NotAnError") => true
  | _ => false

private def isMissingField (field : String) (result : Except DecodeError Response) : Bool :=
  match result with
  | .error (.missingField name) => name == field
  | _ => false

private def isTooLarge (result : Except DecodeError Response) : Bool :=
  match result with
  | .error (.xml (.tooLarge _ _)) => true
  | _ => false

private def mismatched : ByteArray :=
  "<Error><Code>NoSuchKey</Code><Message>reason</Wrong></Error>".toUTF8

private def empty : ByteArray := ByteArray.empty

private def wrongRoot : ByteArray :=
  "<NotAnError><Code>NoSuchKey</Code><Message>reason</Message></NotAnError>".toUTF8

private def missingCode : ByteArray :=
  "<Error><Message>reason</Message></Error>".toUTF8

private def missingMessage : ByteArray :=
  "<Error><Code>NoSuchKey</Code></Error>".toUTF8

private def externalDtd : ByteArray :=
  ("<!DOCTYPE Error SYSTEM \"http://example.invalid/error.dtd\">" ++
    "<Error><Code>NoSuchKey</Code><Message>reason</Message></Error>").toUTF8

private def undeclared : ByteArray :=
  "<Error><Code>NoSuchKey</Code><Message>&missing;</Message></Error>".toUTF8

private def overBound : ByteArray :=
  let openingBytes := "<Error><Code>NoSuchKey</Code><Message>".toUTF8
  let padding :=
    ByteArray.mk (Array.replicate (Blob.Xml.maxDocumentBytes + 1 - openingBytes.size) (0x61 : UInt8))
  openingBytes.append padding

private def unknownCodeControl : ByteArray :=
  "<Error>\n<Code>SomethingNew</Code>\n<Message>reason</Message>\n</Error>".toUTF8

private def unknownCodeControlIsOther : Bool :=
  match Blob.S3.Error.parse unknownCodeControl with
  | .ok response => response.«class» == .other &&
      response.code == "SomethingNew" && response.message == "reason"
  | .error _ => false

def main : IO Unit := do
  let malformed := parseCode (Blob.S3.Error.parse mismatched) == some .tagMismatch
  let emptyRefused := parseCode (Blob.S3.Error.parse empty) == some .noElements
  let rootRefused := isUnexpectedRoot (Blob.S3.Error.parse wrongRoot)
  let codeRefused := isMissingField "Code" (Blob.S3.Error.parse missingCode)
  let messageRefused := isMissingField "Message" (Blob.S3.Error.parse missingMessage)
  let dtdRefused := isUnsupportedDtd (Blob.S3.Error.parse externalDtd)
  let entityRefused := isUndefinedEntity (Blob.S3.Error.parse undeclared)
  let boundRefused := isTooLarge (Blob.S3.Error.parse overBound)
  if malformed && emptyRefused && rootRefused && codeRefused && messageRefused &&
      dtdRefused && entityRefused && boundRefused && unknownCodeControlIsOther then
    IO.println
      "PASS S3E3: unusable error bodies are refused and the LF-formatted unknown-code control decodes"
  else
    IO.eprintln
      s!"FAIL S3E3: malformed={malformed}, empty={emptyRefused}, root={rootRefused}, code={codeRefused}, message={messageRefused}, dtd={dtdRefused}, entity={entityRefused}, bound={boundRefused}, control={unknownCodeControlIsOther}"
    IO.Process.exit 1
