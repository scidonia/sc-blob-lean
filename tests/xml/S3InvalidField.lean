import Blob.S3.Xml

/-
Scenario: an S3 document consumer is told which field text its boolean validation refused.

Actor: an S3 document consumer calling the public `Blob.S3.Xml` API.
Boundary: `Blob.S3.Xml.parseListBucketResult`, applied to the UTF-8 bytes of one response body.

Given one ListObjectsV2 response whose `IsTruncated` element is present with the text ` nope `,
when the consumer invokes `parseListBucketResult`, then the result is exactly
`Error.invalidField "IsTruncated" " nope " _`: the field is named and its text is reported as read,
with the surrounding whitespace retained.

Why: an invalid-field error exists to tell the caller what was rejected. Reporting the
whitespace-trimmed text instead of the text as read hides the input the document actually carried,
so the diagnostic disagrees with the bytes the reader received.
-/

/-- A listing response whose `IsTruncated` text is not a boolean spelling, surrounded by the XML
whitespace that is not part of the field's value but is part of the text as read. -/
private def document : ByteArray :=
  ("<ListBucketResult><Name>demo-bucket</Name><Prefix>photos/</Prefix>" ++
    "<KeyCount>0</KeyCount><MaxKeys>1000</MaxKeys>" ++
    "<IsTruncated> nope </IsTruncated></ListBucketResult>").toUTF8

/-- Whether the reader refused the body naming `IsTruncated` and reporting its exact input text. -/
private def refused : Bool :=
  match Blob.S3.Xml.parseListBucketResult document with
  | .error (.invalidField "IsTruncated" " nope " _) => true
  | _ => false

def main : IO Unit := do
  if refused then
    IO.println "PASS S3X5: an invalid boolean field is refused with its exact input text"
  else
    IO.eprintln
      s!"FAIL S3X5: expected .error (.invalidField \"IsTruncated\" \" nope \" _); got {repr (Blob.S3.Xml.parseListBucketResult document)}"
    IO.Process.exit 1
