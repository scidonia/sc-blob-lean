import Blob.S3.Xml

/-
Scenario: an S3 document consumer refuses declarations and undeclared entities, and accepts
ordinary LF formatting.

Actor: an S3 document consumer calling the public `Blob.S3.Xml` API.
Boundary: `Blob.S3.Xml.parseListBucketResult` and `parseListAllMyBucketsResult`, applied to the
UTF-8 bytes of one response body.

Given a listing body with a `DOCTYPE` naming an external system identifier, one with a `DOCTYPE`
declaring an external entity, and one with an undeclared entity reference, when the consumer
invokes the decoder, then each result is the matching XML refusal: `unsupportedDtd` and
`undefinedEntity` respectively — never a decoded value and never a successfully expanded external
resource. A listing formatted with a bare line feed between elements is valid XML 1.0 and is the
acceptance control: the decoder returns the empty non-truncated page rather than an XML refusal.

Why: S3 responses need no document type declaration, and following an external identifier would
turn a response body into a file or network read. Ordinary LF formatting carries no such risk and
must remain readable.
-/

private def unsupportedDtd (result : Except Blob.S3.Xml.Error α) : Bool :=
  match result with
  | .error (.xml (.unsupportedDtd _)) => true
  | _ => false

private def undefinedEntity (result : Except Blob.S3.Xml.Error α) : Bool :=
  match result with
  | .error (.xml (.undefinedEntity _)) => true
  | _ => false

private def externalSystem : ByteArray :=
  ("<!DOCTYPE ListBucketResult SYSTEM \"http://example.invalid/s3.dtd\">" ++
    "<ListBucketResult/>").toUTF8

private def externalEntity : ByteArray :=
  ("<!DOCTYPE ListBucketResult [<!ENTITY leaked SYSTEM \"file:///etc/passwd\">]>" ++
    "<ListBucketResult>&leaked;</ListBucketResult>").toUTF8

private def undeclared : ByteArray :=
  "<ListBucketResult>&missing;</ListBucketResult>".toUTF8

private def lineFormatted : ByteArray :=
  "<ListBucketResult>\n<IsTruncated>false</IsTruncated>\n</ListBucketResult>".toUTF8

/-- The acceptance control: LF-formatted XML decodes to the empty, non-truncated page. -/
private def lineEndingAccepted : Bool :=
  match Blob.S3.Xml.parseListBucketResult lineFormatted with
  | .ok page =>
    page.objects.isEmpty && page.commonPrefixes.isEmpty &&
      !page.isTruncated && page.nextContinuationToken.isNone
  | .error _ => false

def main : IO Unit := do
  let systemRefused := unsupportedDtd (Blob.S3.Xml.parseListBucketResult externalSystem)
  let entityRefused :=
    unsupportedDtd (Blob.S3.Xml.parseListAllMyBucketsResult externalEntity)
  let referenceRefused := undefinedEntity (Blob.S3.Xml.parseListBucketResult undeclared)
  if systemRefused && entityRefused && referenceRefused && lineEndingAccepted then
    IO.println
      "PASS S3X9: external declarations and undeclared entities are refused; LF formatting is accepted"
  else
    IO.eprintln
      s!"FAIL S3X9: expected unsupportedDtd, undefinedEntity, and the LF control; got externalSystem={systemRefused}, externalEntity={entityRefused}, undeclared={referenceRefused}, lineEndingAccepted={lineEndingAccepted}"
    IO.Process.exit 1
