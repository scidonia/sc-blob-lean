import Blob.S3.Xml

/-
Scenario: an S3 document consumer decodes a ListBuckets response into ordered bucket values.

Actor: an S3 document consumer calling the public `Blob.S3.Xml` API.
Boundary: `Blob.S3.Xml.parseListAllMyBucketsResult`, applied to the UTF-8 bytes of one response
body and returning either a refusal or an `Array Bucket`.

Given a ListBuckets response whose elements carry an `s3:` namespace prefix and no default
namespace, with an `Owner` and a `CreationDate` per bucket that the bucket value does not use,
when the consumer invokes `parseListAllMyBucketsResult`, then the result is an array whose bucket
names are exactly the expected names in document order.

Why: a prefixed document must decode by local name, and bucket order is the provider's order, so
a consumer that lists buckets sees the same sequence the provider sent.
-/

open Blob.S3

/-- A ListBuckets response whose elements are prefixed rather than default-namespaced. -/
private def document : ByteArray :=
  ("<s3:ListAllMyBucketsResult>" ++
    "<s3:Owner><s3:ID>owner-id</s3:ID><s3:DisplayName>owner</s3:DisplayName></s3:Owner>" ++
    "<s3:Buckets>" ++
    "<s3:Bucket><s3:Name>alpha-bucket</s3:Name>" ++
    "<s3:CreationDate>2026-01-02T03:04:05.000Z</s3:CreationDate></s3:Bucket>" ++
    "<s3:Bucket><s3:Name>beta.bucket</s3:Name>" ++
    "<s3:CreationDate>2026-02-03T04:05:06.000Z</s3:CreationDate></s3:Bucket>" ++
    "<s3:Bucket><s3:Name>gamma_bucket</s3:Name>" ++
    "<s3:CreationDate>2026-03-04T05:06:07.000Z</s3:CreationDate></s3:Bucket>" ++
    "</s3:Buckets></s3:ListAllMyBucketsResult>").toUTF8

/-- The bucket names the consumer contracts to receive, in document order. -/
private def expectedNames : Array String := #["alpha-bucket", "beta.bucket", "gamma_bucket"]

def main : IO Unit := do
  match Blob.S3.Xml.parseListAllMyBucketsResult document with
  | .ok buckets =>
    let names := buckets.map fun bucket => bucket.name
    if names == expectedNames then
      IO.println "PASS S3X2: prefixed ListBuckets response decodes to the expected ordered names"
    else
      IO.eprintln
        s!"FAIL S3X2: decoded bucket names differ from the contracted names\n  expected: {repr expectedNames}\n  actual:   {repr names}"
      IO.Process.exit 1
  | .error error =>
    IO.eprintln s!"FAIL S3X2: expected the decoded buckets; got .error {repr error}"
    IO.Process.exit 1
