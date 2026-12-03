/-
  S3's XML response documents, decoded onto the client's own values.

  The byte-level rules — the 8 MiB bound, the accepted character set, the reference and
  declaration refusals — belong to `Blob.Xml`. This module knows only the element names of the
  response documents the client receives, and maps their text onto `Blob.S3` values:

  * `ListBucketResult` (the `ListObjectsV2` response) becomes a `Blob.S3.ListPage` of
    `Blob.S3.ObjectSummary` values and common prefixes;
  * `ListAllMyBucketsResult` (`ListBuckets`) becomes an array of `Blob.S3.Bucket`.

  The readers accept either the default-namespace form S3 actually emits — the namespace is an
  `xmlns` attribute, which is retained in the parsed tree but never consulted — or a document
  whose elements carry a namespace prefix, because element matching compares the local name.
  Elements the mapped value does not use (`Owner`, `StorageClass`, `KeyCount`, `CreationDate`,
  and any field a provider adds) are ignored, and attribute order is irrelevant. A field the
  mapped value does need is required and its text is validated: a missing one is
  `Error.missingField`, and one whose text is not the stated type is `Error.invalidField`.
-/
import Blob.Xml
import Blob.S3

namespace Blob.S3.Xml

open Blob.Xml (Element Content Attribute)

/-! ## Errors -/

/-- Why an S3 document was refused. `xml` carries the codec's refusal (oversize input, malformed
syntax, a refused declaration, an invalid character); the other constructors name an S3-level
problem the codec cannot see. -/
inductive Error where
  /-- `Blob.Xml` refused the encoded document. -/
  | xml (error : Blob.Xml.Error)
  /-- The root element is not the one this reader decodes. -/
  | unexpectedRoot (expected : String) (found : String)
  /-- A required element is absent. -/
  | missingField (name : String)
  /-- A required element is present and its text is not the expected type. `value` is the text
  as read, before any surrounding whitespace was removed for a numeric or boolean field. -/
  | invalidField (name : String) (value : String) (detail : String)
deriving Repr, BEq

/-! ## Element access -/

/-- The local part of a name: `s3:Contents` has local name `Contents`. Matching on it decodes a
prefixed document like the default-namespace form; an unprefixed name is its own local part. -/
private def localName (name : String) : String :=
  match name.splitOn ":" with
  | [_prefix, part] => part
  | _ => name

private def isNamed (element : Element) (name : String) : Bool :=
  localName element.name == name

private def firstChildFrom (children : Array Content) (index : Nat) (name : String) :
    Option Element :=
  if index < children.size then
    match children[index]! with
    | .element child =>
      if isNamed child name then
        some child
      else
        firstChildFrom children (index + 1) name
    | .text _ => firstChildFrom children (index + 1) name
  else
    none

/-- The first direct child element with the given local name, in document order. -/
private def firstChild (element : Element) (name : String) : Option Element :=
  firstChildFrom element.children 0 name

private def collectFrom (children : Array Content) (index : Nat) (name : String)
    (parse : Element → Except Error α) (result : Array α) : Except Error (Array α) :=
  if index < children.size then
    match children[index]! with
    | .element child =>
      if isNamed child name then
        match parse child with
        | .error error => .error error
        | .ok value => collectFrom children (index + 1) name parse (result.push value)
      else
        collectFrom children (index + 1) name parse result
    | .text _ => collectFrom children (index + 1) name parse result
  else
    .ok result

/-- Every direct child element with the given local name, decoded in document order. -/
private def collect (parent : Element) (name : String) (parse : Element → Except Error α) :
    Except Error (Array α) :=
  collectFrom parent.children 0 name parse #[]

private def requireChild (parent : Element) (name : String) : Except Error Element :=
  match firstChild parent name with
  | some child => .ok child
  | none => .error (.missingField name)

private def requireText (parent : Element) (name : String) : Except Error String := do
  let child ← requireChild parent name
  pure child.text

/-- A required unsigned decimal field. Surrounding XML whitespace is not part of the value, so
it is removed before conversion; anything else must be all decimal digits. -/
private def requireNat (parent : Element) (name : String) : Except Error Nat := do
  let raw ← requireText parent name
  match raw.trimAscii.toString.toNat? with
  | some value => pure value
  | none => throw (Error.invalidField name raw "expected a non-negative decimal integer")

/-- A required `true`/`false` field, the only boolean spelling S3 emits. -/
private def requireBool (parent : Element) (name : String) : Except Error Bool := do
  let raw ← requireText parent name
  match raw.trimAscii.toString with
  | "true" => pure true
  | "false" => pure false
  | _ => throw (Error.invalidField name raw "expected 'true' or 'false'")

private def liftXml (result : Except Blob.Xml.Error α) : Except Error α :=
  match result with
  | .ok value => .ok value
  | .error error => .error (.xml error)

/-! ## ListBucketResult -/

/-- One `Contents` entry. The ETag is kept exactly as received, quotes included, because a
completion sends it back that way. -/
private def parseObjectSummary (element : Element) : Except Error ObjectSummary := do
  let key ← requireText element "Key"
  let etag ← requireText element "ETag"
  let size ← requireNat element "Size"
  let lastModified ← requireText element "LastModified"
  pure { key, etag, size, lastModified }

/-- One `CommonPrefixes` entry's `Prefix`. -/
private def parseCommonPrefix (element : Element) : Except Error String :=
  requireText element "Prefix"

/-- Decode a `ListObjectsV2` response body. `IsTruncated` is required, and a truncated page must
carry a non-empty `NextContinuationToken`: without it the page cannot be continued, and treating
the listing as complete would silently stop short. An empty token element counts as absent,
because it cannot continue a listing. `Name`, `Prefix`, `KeyCount`, `MaxKeys`, `Delimiter`,
`EncodingType`, `ContinuationToken`, `StartAfter`, `Owner`, and `StorageClass` are not part of
`ListPage` and are ignored. -/
def parseListBucketResult (body : ByteArray) : Except Error ListPage := do
  let root ← liftXml (Blob.Xml.parse body)
  if !isNamed root "ListBucketResult" then
    throw (.unexpectedRoot "ListBucketResult" root.name)
  let objects ← collect root "Contents" parseObjectSummary
  let commonPrefixes ← collect root "CommonPrefixes" parseCommonPrefix
  let isTruncated ← requireBool root "IsTruncated"
  let nextContinuationToken :=
    match (firstChild root "NextContinuationToken").map Blob.Xml.Element.text with
    | some "" => none
    | some value => some value
    | none => none
  if isTruncated && nextContinuationToken.isNone then
    throw (.missingField "NextContinuationToken")
  pure { objects, commonPrefixes, isTruncated, nextContinuationToken }

/-! ## ListAllMyBucketsResult -/

/-- One `Bucket` entry. `CreationDate` is not part of `Blob.S3.Bucket` and is ignored. -/
private def parseBucket (element : Element) : Except Error Bucket := do
  let name ← requireText element "Name"
  pure { name }

/-- Decode a `ListBuckets` response body. The `Buckets` container is required; an empty container
is an empty result. The `Owner` element and each bucket's `CreationDate` are ignored. -/
def parseListAllMyBucketsResult (body : ByteArray) : Except Error (Array Bucket) := do
  let root ← liftXml (Blob.Xml.parse body)
  if !isNamed root "ListAllMyBucketsResult" then
    throw (.unexpectedRoot "ListAllMyBucketsResult" root.name)
  let buckets ← requireChild root "Buckets"
  collect buckets "Bucket" parseBucket

end Blob.S3.Xml
