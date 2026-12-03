/-
  `ListObjectsV2` over the runtime-free transport.

  `Blob.S3` builds the listing request and `Blob.S3.Xml` decodes one response page; this module
  joins them through `Blob.Transport`. It adds no request or response vocabulary of its own:
  `ListOptions`, `ListPage`, `ObjectSummary`, and `listObjectsV2` are reused unchanged.

  The one-page operation is the whole exchange — build, sign with the client's clock, carry the
  request buffered, then decode according to the status. The cursor is an immutable value: each
  page is returned together with its successor, and the caller decides when to continue. A
  successor advances with the token the page returned and clears `startAfter`, because that
  position is a first-request parameter, not a continuation parameter; re-sending it would ask
  for the same range instead of the next one. A complete page yields a terminal successor whose
  next call is `none` and sends nothing.

  Errors stay distinct by where they arose: a request builder or signer refusal, a transport
  failure, a non-success S3 response carrying a decoded `<Error>` document (or a refusal to
  decode one), and a successful response whose listing XML is malformed or truncated. A
  malformed listing body is never reported as an S3 error document, and no error or `Repr`
  output carries credential material.
-/
import Blob.Transport
import Blob.S3.Xml
import Blob.S3.Error

namespace Blob.S3.List

open Blob (Transport TransportError)

/-! ## Errors -/

/-- Why a listing operation did not produce a page. Every constructor preserves the layer that
refused; none of them rewrites a failure into a page. -/
inductive Error where
  /-- `Blob.S3.listObjectsV2` refused to build the request. -/
  | request (detail : String)
  /-- `Client.sign` refused to sign the request. -/
  | sign (detail : String)
  /-- The transport did not carry the exchange. -/
  | transport (error : TransportError)
  /-- A non-success status carried an S3 `<Error>` document. -/
  | response (status : Http.Status) (error : Blob.S3.Error.Response)
  /-- A non-success status's body was not an S3 `<Error>` document. -/
  | responseDecode (status : Http.Status) (error : Blob.S3.Error.DecodeError)
  /-- A successful status's body was not a valid `ListBucketResult`. A truncated page without a
  usable continuation token is this case, not a page that ends the listing. -/
  | xml (error : Blob.S3.Xml.Error)
deriving Repr

/-- Whether the status reports success. S3 answers `ListObjectsV2` with `200`; any other
successful status is still the operation's body rather than an error document. -/
private def succeeded (status : Http.Status) : Bool :=
  200 ≤ status.code && status.code < 300

/-- Decode one response according to its status. A success is a listing document and nothing
else; a failure is an S3 error document and nothing else, so a malformed listing body cannot be
misreported as an S3 error. -/
private def decodeResponse (response : Http.Response) : Except Error ListPage :=
  if succeeded response.status then
    match Blob.S3.Xml.parseListBucketResult response.body with
    | .ok page => .ok page
    | .error error => .error (.xml error)
  else
    match Blob.S3.Error.parse response.body with
    | .ok error => .error (.response response.status error)
    | .error error => .error (.responseDecode response.status error)

/-! ## One page -/

/-- Fetch and decode exactly one `ListObjectsV2` page. The client supplies the endpoint, the
credential, and the clock effect; the request builder and the signer remain pure. -/
def listObjectsV2 (client : Blob.Client m) [Monad m] [Transport m]
    (bucket : String) (options : ListOptions := {}) : m (Except Error ListPage) := do
  match Blob.S3.listObjectsV2 client.endpoint bucket options with
  | .error detail => pure (.error (.request detail))
  | .ok request => do
      let timestamp ← client.clock
      match client.sign request timestamp with
      | .error detail => pure (.error (.sign detail))
      | .ok signed =>
          match ← client.send signed with
          | .error error => pure (.error (.transport error))
          | .ok response => pure (decodeResponse response)

/-! ## Cursor state -/

/-- The part of a cursor that a decoded page can advance: the options that remain valid for the
next request, and whether the listing has ended. `Cursor` pairs this state with the client and
the bucket, which a page never changes. -/
structure CursorState where
  options : Blob.S3.ListOptions
  done : Bool := false
deriving Repr

/-- Advance a cursor state over one decoded page. A terminal state stays terminal and consumes
nothing. A truncated page adopts the token it returned and clears `startAfter`, because that
position is a first-request parameter, not a continuation parameter; re-sending it would ask for
the same range instead of the next one. A truncated page without a token is the decoder-visible
truncation error, never a silent end. A complete page ends the listing. Request, transport, and
decode failures happen around this transition, not inside it, so they leave the state unchanged. -/
def cursorTransition (state : CursorState) (page : Blob.S3.ListPage) :
    Except Error (Option (Blob.S3.ListPage × CursorState)) :=
  if state.done then
    .ok none
  else if page.isTruncated then
    match page.nextContinuationToken with
    | some token =>
        let options := { state.options with
          continuationToken := some token
          startAfter := none }
        .ok (some (page, { state with options := options }))
    | none =>
        .error (.xml (.missingField "NextContinuationToken"))
  else
    .ok (some (page, { state with done := true }))

/-! ## Cursor -/

/-- A value cursor over a listing. It carries the client, the bucket, and the options that remain
valid for the next request. A successor returned with a page has already applied the page's
continuation token and cleared `startAfter`; `done` marks the terminal successor. Because the
cursor is a value, reusing an earlier one replays from that position rather than consuming a
shared iterator. -/
structure Cursor (m : Type → Type) where
  private client : Blob.Client m
  private bucket : String
  private options : ListOptions
  private done : Bool := false

namespace Cursor

/-- Start a listing at the supplied options. A `continuationToken` supplied here is used for the
first request; every later request uses the token the previous page returned. -/
def start (client : Blob.Client m) (bucket : String) (options : ListOptions := {}) :
    Cursor m :=
  { client, bucket, options }

/-- Fetch the next page and its successor. A truncated page — including one with no objects or
prefixes — advances with its returned token and clears `startAfter`, keeping the other options.
A complete page is returned with a terminal successor, whose next call is `none` without an
exchange. A failure leaves the caller holding the same cursor, so the operation can be retried
from that position. -/
def next (cursor : Cursor m) [Monad m] [Transport m] :
    m (Except Error (Option (ListPage × Cursor m))) := do
  if cursor.done then
    pure (.ok none)
  else
    match ← Blob.S3.List.listObjectsV2 cursor.client cursor.bucket cursor.options with
    | .error error => pure (.error error)
    | .ok page =>
        match cursorTransition
            { options := cursor.options, done := cursor.done } page with
        | .error error => pure (.error error)
        | .ok none => pure (.ok none)
        | .ok (some (emitted, state)) =>
            pure (.ok (some (emitted, { cursor with
              options := state.options
              done := state.done })))

end Cursor

end Blob.S3.List
