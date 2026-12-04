import Blob.S3.Xml

/-
Scenario: an S3 document consumer refuses a truncated listing page that cannot be continued.

Actor: an S3 document consumer calling the public `Blob.S3.Xml` API.
Boundary: `Blob.S3.Xml.parseListBucketResult`, applied to the UTF-8 bytes of one response body.

Given one ListObjectsV2 response with `IsTruncated` true and no `NextContinuationToken` element,
and one with `IsTruncated` true and an empty `NextContinuationToken` element, when the consumer
invokes `parseListBucketResult` on each, then each result is exactly
`Error.missingField "NextContinuationToken"` — never a successful page that leaves the listing
unfinished.

Why: `IsTruncated` true with no usable token is not a complete page. Returning a page would
silently stop a listing walk short, so the reader must refuse it and name the absent field.
-/

/-- A truncated response with no `NextContinuationToken` element. -/
private def absentToken : ByteArray :=
  ("<ListBucketResult><Name>demo-bucket</Name><Prefix>photos/</Prefix>" ++
    "<KeyCount>0</KeyCount><MaxKeys>1000</MaxKeys>" ++
    "<IsTruncated>true</IsTruncated></ListBucketResult>").toUTF8

/-- A truncated response whose `NextContinuationToken` element is present but empty. -/
private def emptyToken : ByteArray :=
  ("<ListBucketResult><Name>demo-bucket</Name><Prefix>photos/</Prefix>" ++
    "<KeyCount>0</KeyCount><MaxKeys>1000</MaxKeys>" ++
    "<IsTruncated>true</IsTruncated>" ++
    "<NextContinuationToken></NextContinuationToken></ListBucketResult>").toUTF8

/-- Whether the reader refused the body for exactly the missing continuation token. -/
private def refused (body : ByteArray) : Bool :=
  match Blob.S3.Xml.parseListBucketResult body with
  | .error (.missingField "NextContinuationToken") => true
  | _ => false

def main : IO Unit := do
  if refused absentToken && refused emptyToken then
    IO.println "PASS S3X4: truncated pages without a usable token are refused, not returned"
  else
    IO.eprintln
      s!"FAIL S3X4: expected .error (.missingField \"NextContinuationToken\") for both bodies\n  absent token result: {repr (Blob.S3.Xml.parseListBucketResult absentToken)}\n  empty token result:  {repr (Blob.S3.Xml.parseListBucketResult emptyToken)}"
    IO.Process.exit 1
