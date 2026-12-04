import Blob.S3.Xml

/-
Scenario: an S3 document consumer decodes a ListObjectsV2 page into the client's listing value.

Actor: an S3 document consumer calling the public `Blob.S3.Xml` API.
Boundary: `Blob.S3.Xml.parseListBucketResult`, applied to the UTF-8 bytes of one response body
and returning either a refusal or a `ListPage`.

Given a ListObjectsV2 response with an XML declaration, a prolog comment, and a prolog processing
instruction, an unprefixed `ListBucketResult` root and no namespace declaration, carrying a
comment and a processing instruction the reader ignores, one `Contents` entry whose `Key` begins
with a CDATA section and continues with decimal and hexadecimal character references and the
predefined entities, whose `ETag` text is a literal quoted value, with `Size` and
`LastModified`; one `CommonPrefixes` entry; `IsTruncated` true with a non-empty
`NextContinuationToken`; and the ignored metadata S3 also emits (`Name`, `Prefix`, `KeyCount`,
`MaxKeys`, `Owner`, `StorageClass`, `ChecksumAlgorithm`), when the consumer invokes
`parseListBucketResult`, then the result is exactly the expected `ListPage`: one object with the
decoded key, the quoted ETag retained, its size and last-modified text, the one common prefix, the
truncation flag, and the token.

Why: a listing page is the value every listing walk and every completion start reads. The ETag
keeps its quotes because a multipart completion sends it back that way, and the namespace is
optional, so an unprefixed document must decode like the namespaced form. The declaration,
comments, processing instructions, and CDATA markers carry no listing value, while the CDATA text
and every reference form are character data the key must retain.
-/

open Blob.S3

/-- A ListObjectsV2 response as S3 emits it: unprefixed, no namespace declaration, with prolog and
content constructs the listing value does not use. The `Key` mixes CDATA, decimal and hexadecimal
character references, and predefined entities; the ETag text carries its quotes literally. -/
private def document : ByteArray :=
  ("<?xml version=\"1.0\" encoding=\"UTF-8\"?><!-- prolog --><?prolog data?>" ++
    "<ListBucketResult><Name>demo-bucket</Name><Prefix>photos/</Prefix><KeyCount>1</KeyCount>" ++
    "<MaxKeys>1000</MaxKeys><!-- ignored --><?ignored data?>" ++
    "<Owner><ID>owner-id</ID><DisplayName>owner</DisplayName></Owner>" ++
    "<Contents><Key><![CDATA[photos/cdata]]>&#65;&#x42;&amp;&lt;&gt;&apos;&quot;</Key>" ++
    "<LastModified>2026-11-30T12:34:56.000Z</LastModified>" ++
    "<ETag>\"9b2cf535f27731c974343645a3985328\"</ETag><Size>1048576</Size>" ++
    "<Owner><ID>owner-id</ID><DisplayName>owner</DisplayName></Owner>" ++
    "<StorageClass>STANDARD</StorageClass><ChecksumAlgorithm>CRC32</ChecksumAlgorithm>" ++
    "</Contents>" ++
    "<CommonPrefixes><Prefix>photos/2024/</Prefix></CommonPrefixes>" ++
    "<IsTruncated>true</IsTruncated>" ++
    "<NextContinuationToken>1/abc+def==</NextContinuationToken>" ++
    "</ListBucketResult>").toUTF8

/-- The page the consumer contracts to receive from `document`. -/
private def expected : ListPage :=
  { objects := #[{ key := "photos/cdataAB&<>'\""
                   etag := "\"9b2cf535f27731c974343645a3985328\""
                   size := 1048576
                   lastModified := "2026-11-30T12:34:56.000Z" }]
    commonPrefixes := #["photos/2024/"]
    isTruncated := true
    nextContinuationToken := some "1/abc+def==" }

/-- Every field of the decoded page equals the contracted page, with no extra or missing entry. -/
private def pageMatches (page : ListPage) : Bool :=
  page.objects.size == expected.objects.size &&
  (match page.objects[0]? with
   | some actual =>
     match expected.objects[0]? with
     | some want =>
       actual.key == want.key && actual.etag == want.etag &&
       actual.size == want.size && actual.lastModified == want.lastModified
     | none => false
   | none => false) &&
  page.commonPrefixes == expected.commonPrefixes &&
  page.isTruncated == expected.isTruncated &&
  page.nextContinuationToken == expected.nextContinuationToken

def main : IO Unit := do
  match Blob.S3.Xml.parseListBucketResult document with
  | .ok page =>
    if pageMatches page then
      IO.println "PASS S3X1: ListObjectsV2 page decodes to the exact contracted listing value"
    else
      IO.eprintln
        s!"FAIL S3X1: decoded page differs from the contracted page\n  expected: {repr expected}\n  actual:   {repr page}"
      IO.Process.exit 1
  | .error error =>
    IO.eprintln s!"FAIL S3X1: expected the decoded page; got .error {repr error}"
    IO.Process.exit 1
