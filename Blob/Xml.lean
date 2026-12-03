/-
  A strict, bounded XML reader for S3 response documents.

  Parsing is delegated to the pinned `LexPat` XML 1.0 parser: `LexPat.parseDocument` receives
  explicit budgets and returns the ordered event stream, which this module folds into the
  `Element` tree the S3 codecs consume. This module adds only the document size bound on top of
  that parser: an oversized input is reported as `Error.tooLarge` before the parser is entered,
  rather than as a parser limit. Line endings, including a bare line feed, are XML 1.0 input and
  are handled entirely by LexPat.

  LexPat keeps the grammar, entity handling, encoding detection, and the DTD refusal. A
  document type declaration is refused as `Error.unsupportedDtd`, an undeclared entity reference
  as `Error.undefinedEntity`, and every other parser refusal keeps its LexPat code, reason, and
  byte offset in `Error.parse`.
-/
import LexPat

namespace Blob.Xml

open LexPat

/-- The fixed document bound, in UTF-8 bytes: 8 MiB. The reader applies it to the encoded
input; there is no per-call override. -/
def maxDocumentBytes : Nat := 8388608

/-! ## Document values -/

/-- One attribute, in document order. -/
structure Attribute where
  /-- The attribute name. -/
  name : String
  /-- The attribute value after entity and character-reference decoding. -/
  value : String
deriving Repr, BEq, Inhabited

mutual
  /-- One piece of element content. Text nodes retain their decoded text exactly, including
  inter-element whitespace. Adjacent text events, including the text of a CDATA section, are
  merged into one node. -/
  inductive Content where
    | text (value : String)
    | element (element : Element)
  deriving Repr, BEq, Inhabited

  /-- One element. Attribute and child order is the document order. -/
  structure Element where
    name : String
    attributes : Array Attribute := #[]
    children : Array Content := #[]
  deriving Repr, BEq, Inhabited
end

namespace Element

/-- The value of the named attribute, or `none` when the element has no such attribute. -/
def attr? (element : Element) (name : String) : Option String :=
  (Array.find? (fun entry => entry.name == name) element.attributes).map
    fun entry => entry.value

/-- The child elements with the named tag, in document order. -/
def childrenNamed (element : Element) (name : String) : Array Element :=
  Array.filterMap (fun content =>
    match content with
    | .element child => if child.name == name then some child else none
    | .text _ => none) element.children

/-- The first child element with the named tag. -/
def child? (element : Element) (name : String) : Option Element :=
  (element.childrenNamed name).toList.head?

/-- The concatenation of the element's direct text children. An element with only child
elements has empty text. -/
def text (element : Element) : String :=
  String.join <| List.filterMap (fun content =>
    match content with
    | .text value => some value
    | .element _ => none) element.children.toList

/-- The text of the first child element with the named tag. -/
def childText? (element : Element) (name : String) : Option String :=
  (element.child? name).map text

end Element

/-! ## Errors -/

/-- The parser's refusal category, mirrored from `LexPat.ErrorCode` so an error value can be
compared and rendered without adding an instance to the dependency's type. -/
inductive ParseCode where
  | syntax
  | noElements
  | invalidToken
  | unclosedToken
  | partialChar
  | tagMismatch
  | duplicateAttribute
  | junkAfterDocElement
  | undefinedEntity
  | badCharRef
  | misplacedXmlPi
  | unknownEncoding
  | incorrectEncoding
  | unclosedCdataSection
  | xmlDecl
  | unsupportedDtd
  | limitInput
  | limitToken
  | limitDepth
  | limitEntityExpansion
deriving Repr, BEq, DecidableEq

/-- Why a document was refused. A byte offset is the UTF-8 byte position in the input where
the refusal was detected. -/
inductive Error where
  /-- The encoded document exceeds the fixed bound. `limit` is `maxDocumentBytes`; `actual` is
  the input size. -/
  | tooLarge (limit : Nat) (actual : Nat)
  /-- A document type declaration was refused. -/
  | unsupportedDtd (byteOffset : Nat)
  /-- A reference named an entity that no declaration introduces. -/
  | undefinedEntity (byteOffset : Nat)
  /-- The parser refused the document for another reason; the code, LexPat's concise reason,
  and the offending byte offset are retained. -/
  | parse (code : ParseCode) (reason : String) (byteOffset : Nat)
deriving Repr, BEq

/-- The mirrored category for one LexPat error code. -/
private def errorCodeOf : LexPat.ErrorCode → ParseCode
  | .syntax => .syntax
  | .noElements => .noElements
  | .invalidToken => .invalidToken
  | .unclosedToken => .unclosedToken
  | .partialChar => .partialChar
  | .tagMismatch => .tagMismatch
  | .duplicateAttribute => .duplicateAttribute
  | .junkAfterDocElement => .junkAfterDocElement
  | .undefinedEntity => .undefinedEntity
  | .badCharRef => .badCharRef
  | .misplacedXmlPi => .misplacedXmlPi
  | .unknownEncoding => .unknownEncoding
  | .incorrectEncoding => .incorrectEncoding
  | .unclosedCdataSection => .unclosedCdataSection
  | .xmlDecl => .xmlDecl
  | .unsupportedDtd => .unsupportedDtd
  | .limitInput => .limitInput
  | .limitToken => .limitToken
  | .limitDepth => .limitDepth
  | .limitEntityExpansion => .limitEntityExpansion

/-- Map one parser refusal onto the public error. The DTD and undeclared-entity cases keep
dedicated constructors; every other case retains the code, reason, and byte offset. -/
private def ofParseError (error : LexPat.ParseError) : Error :=
  match error.code with
  | .unsupportedDtd => .unsupportedDtd error.offset
  | .undefinedEntity => .undefinedEntity error.offset
  | code => .parse (errorCodeOf code) error.reason error.offset

/-! ## Reader -/

/-- The budgets given to the parser: the same 8 MiB document bound, a 1 MiB token bound, a
256-element depth bound, and a 1 MiB reference-expansion bound. -/
private def parseLimits : LexPat.Limits :=
  { maxInputBytes := maxDocumentBytes
    maxTokenChars := 1024 * 1024
    maxDepth := 256
    maxEntityExpansion := 1024 * 1024 }

/-- Append the accumulated text chunks to the children as one text node. LexPat emits separate
text events around a CDATA section, and this codec's tree keeps the character data as one node.
The chunks are collected in reverse document order and joined once, so a run of text events costs
one concatenation of the run's total length rather than a prefix copy per event. -/
private def flushText (children : Array Content) (chunks : List String) : Array Content :=
  if chunks.isEmpty then
    children
  else
    children.push (.text (String.join chunks.reverse))

private def appendElement (children : Array Content) (child : Element) : Array Content :=
  children.push (.element child)

/-- One attribute pair, in document order. -/
private def toAttribute (entry : String × String) : Attribute :=
  { name := entry.1, value := entry.2 }

mutual
  /-- Fold the events of one element's content until its matching end event. Text events
  accumulate as chunks until an element begins or the element closes; `flushText` joins them
  into the single text node the tree exposes. -/
  private partial def parseChildren (events : Array Event) (index : Nat)
      (name : String) (children : Array Content) (chunks : List String) :
      Except Error (Array Content × Nat) :=
    match events[index]? with
    | none => .error (.parse .noElements "unexpectedEndOfEvents" 0)
    | some (.end closing) =>
      if closing == name then
        .ok (flushText children chunks, index + 1)
      else
        .error (.parse .tagMismatch "tagMismatch" 0)
    | some (.start _ _) => do
      let (child, next) ← parseElement events index
      parseChildren events next name (appendElement (flushText children chunks) child) []
    | some (.text data) =>
      parseChildren events (index + 1) name children
        (if data.isEmpty then chunks else data :: chunks)
    | some (.cdataStart) => parseChildren events (index + 1) name children chunks
    | some (.cdataEnd) => parseChildren events (index + 1) name children chunks
    | some (.comment _) => parseChildren events (index + 1) name children chunks
    | some (.pi _ _) => parseChildren events (index + 1) name children chunks
    | some (.xmlDecl _ _ _) => parseChildren events (index + 1) name children chunks

  /-- Fold one start event and its content into an element. -/
  private partial def parseElement (events : Array Event) (index : Nat) :
      Except Error (Element × Nat) :=
    match events[index]? with
    | none => .error (.parse .noElements "unexpectedEndOfEvents" 0)
    | some (.start name attributes) => do
      let attributes := attributes.map toAttribute
      let (children, next) ← parseChildren events (index + 1) name #[] []
      pure ({ name, attributes, children }, next)
    | some _ => .error (.parse .syntax "expectedStartEvent" 0)
end

/-- The first element in the event stream. Events before it are an XML declaration, comments,
processing instructions, or ignored prolog whitespace. -/
private partial def firstElement (events : Array Event) (index : Nat) :
    Except Error Element :=
  match events[index]? with
  | none => .error (.parse .noElements "noRootElement" 0)
  | some (.start _ _) => do
    let (element, _) ← parseElement events index
    pure element
  | some _ => firstElement events (index + 1)

/-- Parse one XML document from its UTF-8 bytes. The size bound is checked before the parser is
entered; grammar, encoding, line-ending normalization, entity, and budget handling come from
`LexPat.parseDocument`. -/
def parse (input : ByteArray) : Except Error Element :=
  if input.size > maxDocumentBytes then
    .error (.tooLarge maxDocumentBytes input.size)
  else
    match LexPat.parseDocument input parseLimits with
    | .error error => .error (ofParseError error)
    | .ok events => firstElement events 0

end Blob.Xml
