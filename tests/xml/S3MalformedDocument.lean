import Blob.S3.Xml

/-
Scenario: an S3 document consumer gets a malformed listing response refused.

Actor: an S3 document consumer calling the public `Blob.S3.Xml` API.
Boundary: `Blob.S3.Xml.parseListBucketResult` and `parseListAllMyBucketsResult`, applied to the
UTF-8 bytes of one response body.

Given a ListObjectsV2 response with a mismatched closing tag, one truncated after an opening
`Contents` element, and a ListBuckets response truncated after its `Buckets` container, when the
consumer invokes the matching decoder, then each result is the XML refusal carrying the parser's
category — never a partially built listing value.

Why: a malformed answer is not a page or a bucket list. Returning a value would make a caller act
on a document the provider did not finish writing.
-/

/-- The parser category of an XML refusal, or `none` when the result is a value or another error. -/
private def refusedCode (result : Except Blob.S3.Xml.Error α) : Option Blob.Xml.ParseCode :=
  match result with
  | .error (.xml (.parse code _ _)) => some code
  | _ => none

private def mismatched : ByteArray :=
  "<ListBucketResult><Contents></Wrong></ListBucketResult>".toUTF8

private def truncatedListing : ByteArray :=
  "<ListBucketResult><Contents>".toUTF8

private def truncatedBuckets : ByteArray :=
  "<ListAllMyBucketsResult><Buckets>".toUTF8

def main : IO Unit := do
  let mismatchedCode := refusedCode (Blob.S3.Xml.parseListBucketResult mismatched)
  let truncatedListingCode := refusedCode (Blob.S3.Xml.parseListBucketResult truncatedListing)
  let truncatedBucketsCode :=
    refusedCode (Blob.S3.Xml.parseListAllMyBucketsResult truncatedBuckets)
  if mismatchedCode == some .tagMismatch &&
      truncatedListingCode == some .noElements &&
      truncatedBucketsCode == some .noElements then
    IO.println "PASS S3X8: malformed listing documents are refused with the parser's category"
  else
    IO.eprintln
      s!"FAIL S3X8: expected .tagMismatch and .noElements refusals; got mismatched={repr mismatchedCode}, truncatedListing={repr truncatedListingCode}, truncatedBuckets={repr truncatedBucketsCode}"
    IO.Process.exit 1
