/-
  S3 error documents, decoded onto a typed response class, emitted code, and message.

  An S3 error answer carries its machine-readable `Code` in an `<Error>` document; the transport
  level status is not part of this body, and neither is the request identifier. The body is
  decoded on its own with `Blob.Xml`, and the code is mapped to the class a caller can act on:
  whether to report a missing resource, surface a credential problem, back off, retry, fix the
  request, or treat a concurrent operation as recoverable.

  A code the table does not name keeps the `other` class. The emitted code and message are kept
  exactly as the document carried them, so a caller can display or log the provider's wording
  without this module inventing one.
-/
import Blob.Xml

namespace Blob.S3.Error

/-- The action an S3 error code invites. -/
inductive ResponseClass where
  /-- The named resource does not exist. -/
  | notFound
  /-- The credential or its signature was refused. -/
  | accessDenied
  /-- The provider asked the caller to slow down. -/
  | throttled
  /-- The provider reported a transient failure that may succeed on retry. -/
  | retryable
  /-- The request was malformed or carried an invalid argument. -/
  | invalidRequest
  /-- A conditional or concurrent operation lost a race that is safe to reconcile. -/
  | conflict
  /-- A code outside the table. -/
  | other
deriving Repr, BEq, DecidableEq

/-- One decoded `<Error>` document. `«class»` is derived from `code`; the code and message are
the document's own text. -/
structure Response where
  «class» : ResponseClass
  code : String
  message : String
deriving Repr, BEq

/-- Why an error body could not be decoded. -/
inductive DecodeError where
  /-- `Blob.Xml` refused the encoded document. -/
  | xml (error : Blob.Xml.Error)
  /-- The root element is not `Error`. -/
  | unexpectedRoot (expected : String) (found : String)
  /-- A required element is absent. -/
  | missingField (name : String)
deriving Repr, BEq

/-! ## Code table -/

private def notFoundCodes : Array String :=
  #["NoSuchKey", "NoSuchBucket", "NoSuchUpload", "NotFound"]

private def accessDeniedCodes : Array String :=
  #["AccessDenied", "InvalidAccessKeyId", "SignatureDoesNotMatch", "ExpiredToken",
    "TokenRefreshRequired", "AllAccessDisabled"]

private def throttledCodes : Array String :=
  #["SlowDown", "RequestLimitExceeded", "RequestThrottled"]

private def retryableCodes : Array String :=
  #["InternalError", "ServiceUnavailable", "RequestTimeout"]

private def invalidRequestCodes : Array String :=
  #["InvalidArgument", "InvalidRequest", "InvalidBucketName", "KeyTooLong", "EntityTooLarge",
    "MalformedXML", "IncompleteBody", "InvalidPart", "InvalidPartOrder", "InvalidRange"]

private def conflictCodes : Array String :=
  #["PreconditionFailed", "ConditionalRequestConflict", "BucketAlreadyExists",
    "BucketAlreadyOwnedByYou", "OperationAborted"]

/-- The class of one S3 error code. Every code the table does not name is `other`. -/
def classOfCode (code : String) : ResponseClass :=
  if notFoundCodes.contains code then
    .notFound
  else if accessDeniedCodes.contains code then
    .accessDenied
  else if throttledCodes.contains code then
    .throttled
  else if retryableCodes.contains code then
    .retryable
  else if invalidRequestCodes.contains code then
    .invalidRequest
  else if conflictCodes.contains code then
    .conflict
  else
    .other

/-! ## Decoding -/

/-- The local part of a name: `s3:Code` has local name `Code`. -/
private def localName (name : String) : String :=
  match name.splitOn ":" with
  | [_prefix, part] => part
  | _ => name

private def isNamed (element : Blob.Xml.Element) (name : String) : Bool :=
  localName element.name == name

private partial def firstChildFrom (children : Array Blob.Xml.Content) (index : Nat)
    (name : String) : Option Blob.Xml.Element :=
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
private def firstChild (element : Blob.Xml.Element) (name : String) :
    Option Blob.Xml.Element :=
  firstChildFrom element.children 0 name

private def requireText (parent : Blob.Xml.Element) (name : String) :
    Except DecodeError String :=
  match firstChild parent name with
  | some child => .ok (Blob.Xml.Element.text child)
  | none => .error (.missingField name)

/-- Decode an S3 `<Error>` body. Both `Code` and `Message` are required; `RequestId`, `HostId`,
  and any field a provider adds are ignored. The transport status line is not consulted. -/
def parse (body : ByteArray) : Except DecodeError Response := do
  let root ← match Blob.Xml.parse body with
    | .ok root => pure root
    | .error error => throw (.xml error)
  if !isNamed root "Error" then
    throw (.unexpectedRoot "Error" root.name)
  let code ← requireText root "Code"
  let message ← requireText root "Message"
  pure { «class» := classOfCode code, code, message }

end Blob.S3.Error
