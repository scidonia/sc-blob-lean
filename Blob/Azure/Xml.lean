/-
  Azure Blob Storage response documents, decoded onto the client's own values.

  The byte-level rules — the 8 MiB bound, the accepted character set, reference and declaration
  refusals — belong to `Blob.Xml`. This module knows only the element names of the documents
  this client receives:

  * `<Error>` becomes an `ErrorResponse` carrying the provider's `Code` and `Message`, so a
    caller can distinguish a missing blob, a missing container, an authorization refusal, and a
    throttled request from the status line and the document together;
  * `EnumerationResults` from `GET /?comp=list` becomes a `ListContainersPage` of container
    names and the page's `NextMarker`;
  * `EnumerationResults` from `GET /<container>?restype=container&comp=list` becomes a
    `ListBlobsPage`: the `<Blob>` rows with their optional version fields, the `<BlobPrefix>`
    names with the delimiter applied, and the page's `NextMarker`.

  The readers accept either the default-namespace form Azure emits or a document whose elements
  carry a namespace prefix, because element matching compares the local name. Elements the
  mapped value does not use (`Prefix`, `Marker`, `MaxResults`, `Delimiter`, a container's
  `Properties` and `Metadata`, a blob's `Properties`, `Snapshot`, `Deleted`, `RequestId`,
  `AuthenticationErrorDetail`, and any field a provider adds) are ignored. A field the mapped
  value needs is required: a missing one is `Error.missingField`, and one whose text is not the
  stated shape is `Error.invalidField`.
-/
import Blob.Xml

namespace Blob.Azure.Xml

open Blob.Xml (Element Content)

/-! ## Errors -/

/-- Why an Azure document was refused. `xml` carries the codec's own refusal (oversize input,
malformed syntax, a refused declaration, an invalid character); the other constructors name an
Azure-level problem the codec cannot see. -/
inductive Error where
  /-- `Blob.Xml` refused the encoded document. -/
  | xml (error : Blob.Xml.Error)
  /-- The root element is not the one this reader decodes. -/
  | unexpectedRoot (expected : String) (found : String)
  /-- A required element is absent. -/
  | missingField (name : String)
  /-- A required element is present and its text is not the expected shape. `value` is the text
  as read, before any surrounding whitespace was removed. -/
  | invalidField (name : String) (value : String) (detail : String)
deriving Repr, BEq

/-! ## Values -/

/-- One decoded Azure `<Error>` document. `code` is the machine-readable service code and
`message` is the provider's own wording; neither is this module's invention. -/
structure ErrorResponse where
  code : String
  message : String
deriving Repr, BEq

/-- One container a `List Containers` page reports. Azure's container properties are not part of
the listing operation this client performs, so only the name is retained. -/
structure ContainerSummary where
  name : String
deriving Repr, BEq

/-- One page of `List Containers`. `nextMarker` is the server's continuation marker: a caller
that has it sends it back as `marker` for the next page, and its absence means the listing is
complete. An empty marker element is treated as absent, because it cannot continue a listing. -/
structure ListContainersPage where
  containers : Array ContainerSummary := #[]
  nextMarker : Option String := none
deriving Repr, BEq

/-- One blob a `List Blobs` page reports. `name` is the blob name as the service returned it.
`versionId` is the opaque version identifier Azure returns for a versioned blob; it is present
only when the account has versioning enabled and the response carries one. `isCurrentVersion`
is `some true` for the version the service marks current; a historical row need not carry the
flag at all, so its absence is not read as `false`. -/
structure BlobSummary where
  name : String
  versionId : Option String := none
  isCurrentVersion : Option Bool := none
deriving Repr, BEq

/-- One page of `List Blobs`. `blobs` holds the `<Blob>` rows and `commonPrefixes` the
`<BlobPrefix>` names the delimiter produced. The service does not promise an order between the
two kinds, so they stay separate rather than merged into one sequence. `nextMarker` is the
server's continuation marker: a caller that has it sends it back as `marker` for the next page,
and its absence means the listing is complete. An empty marker element is treated as absent,
because it cannot continue a listing. -/
structure ListBlobsPage where
  blobs : Array BlobSummary := #[]
  commonPrefixes : Array String := #[]
  nextMarker : Option String := none
deriving Repr, BEq

/-! ## Element access -/

/-- The local part of a name: `az:Name` has local name `Name`. Matching on it decodes a prefixed
document like the default-namespace form; an unprefixed name is its own local part. -/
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
        if isNamed child name then some child else firstChildFrom children (index + 1) name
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

private def liftXml (result : Except Blob.Xml.Error α) : Except Error α :=
  match result with
  | .ok value => .ok value
  | .error error => .error (.xml error)

/-! ## Documents -/

/-- Decode an Azure `<Error>` body. Both `Code` and `Message` are required; `RequestId`,
`AuthenticationErrorDetail`, and any field a provider adds are ignored. The transport status is
not consulted, so a caller can keep the status and the document as separate facts. -/
def parseErrorResponse (body : ByteArray) : Except Error ErrorResponse := do
  let root ← liftXml (Blob.Xml.parse body)
  if !isNamed root "Error" then
    throw (.unexpectedRoot "Error" root.name)
  let code ← requireText root "Code"
  let message ← requireText root "Message"
  pure { code, message }

/-- One `Container` entry. `Properties` and `Metadata` are not part of a container listing page
here, so only `Name` is read. A nameless container is refused rather than returned as an empty
name. -/
private def parseContainer (element : Element) : Except Error ContainerSummary := do
  let name ← requireText element "Name"
  if name.isEmpty then
    throw (.invalidField "Name" name "container name is empty")
  pure { name }

/-- Decode a `List Containers` response body. The `Containers` container is required; an empty
one is an empty page. `NextMarker` is optional, and its empty spelling is the complete-listing
marker. `Prefix`, `Marker`, `MaxResults`, and each container's properties are ignored. -/
def parseListContainers (body : ByteArray) : Except Error ListContainersPage := do
  let root ← liftXml (Blob.Xml.parse body)
  if !isNamed root "EnumerationResults" then
    throw (.unexpectedRoot "EnumerationResults" root.name)
  let containersElement ← requireChild root "Containers"
  let containers ← collect containersElement "Container" parseContainer
  let nextMarker :=
    match (firstChild root "NextMarker").map Element.text with
    | some "" => none
    | some value => some value
    | none => none
  pure { containers, nextMarker }

/-- One `BlobPrefix` entry: the local name Azure substituted for the delimiter-grouped blobs.
A nameless prefix is refused rather than returned as an empty name. -/
private def parseBlobPrefix (element : Element) : Except Error String := do
  let name ← requireText element "Name"
  if name.isEmpty then
    throw (.invalidField "Name" name "blob prefix name is empty")
  pure name

/-- One `<Blob>` entry. `Name` is required and non-empty. `VersionId` and `IsCurrentVersion`
are optional direct children: a row without them is a plain blob row, and a historical version
row need not carry `IsCurrentVersion=false`. A present version identifier is kept as opaque
text; an empty one is treated as absent. `Properties`, `Snapshot`, `Deleted`, and any field a
provider adds are ignored. -/
private def parseBlob (element : Element) : Except Error BlobSummary := do
  let name ← requireText element "Name"
  if name.isEmpty then
    throw (.invalidField "Name" name "blob name is empty")
  let versionId :=
    match (firstChild element "VersionId").map Element.text with
    | some "" => none
    | some value => some value
    | none => none
  let isCurrentVersion ←
    match (firstChild element "IsCurrentVersion").map Element.text with
    | none => pure none
    | some "true" => pure (some true)
    | some "false" => pure (some false)
    | some value => throw (.invalidField "IsCurrentVersion" value "expected true or false")
  pure { name, versionId, isCurrentVersion }

/-- Decode a `List Blobs` response body. The `Blobs` container is required; an empty one is an
empty page. `<Blob>` rows and `<BlobPrefix>` names are collected separately, because the service
does not promise an order between them. `NextMarker` is optional, and its empty spelling is the
complete-listing marker. `Prefix`, `Marker`, `MaxResults`, `Delimiter`, and each blob's
properties are ignored. -/
def parseListBlobs (body : ByteArray) : Except Error ListBlobsPage := do
  let root ← liftXml (Blob.Xml.parse body)
  if !isNamed root "EnumerationResults" then
    throw (.unexpectedRoot "EnumerationResults" root.name)
  let blobsElement ← requireChild root "Blobs"
  let blobs ← collect blobsElement "Blob" parseBlob
  let commonPrefixes ← collect blobsElement "BlobPrefix" parseBlobPrefix
  let nextMarker :=
    match (firstChild root "NextMarker").map Element.text with
    | some "" => none
    | some value => some value
    | none => none
  pure { blobs, commonPrefixes, nextMarker }

end Blob.Azure.Xml
