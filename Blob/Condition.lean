/-
  The shared compare-and-set model for one-key writes.

  A caller that reads a value and later writes it back needs the write to apply only if the
  version it read is still current; otherwise the write must report a lost race instead of
  overwriting another writer. The version is an opaque token, because providers disagree about
  what it is: the S3-compatible and Azure paths compare an ETag, while the GCS XML API compares
  a generation and treats generation `0` as create-only. One `PreconditionToken` carries either,
  so a caller can hold a token from a read and use it on a write without the write surface being
  ETag-typed.

  A provider descriptor decides whether it can honor conditional writes at all and which token
  kind it accepts. This module states that evidence as `ConditionalWrite` and refuses, before a
  request is built, a pair the capability cannot honor: a provider whose API does not implement
  conditional writes, one whose support the available evidence does not establish, or a
  precondition whose token kind the provider does not compare. A refusal is typed and never
  drops the condition silently.

  The wire spellings are pure: an ETag precondition is `If-None-Match: *` for create-only and
  `If-Match: <etag>` for a match, which is what an S3 `PutObject` and an Azure Put Blob carry; a
  GCS generation precondition is `x-goog-if-generation-match: 0` for create-only and the decimal
  generation for a match. The GCS XML API's `If-Match` and `If-None-Match` condition a read, so
  it is the generation header that conditions a write.

  This module maps a precondition to one header and nothing else: it builds no request, chooses
  no endpoint, and signs nothing. A request builder adds the returned header before signing, so
  a condition is covered by the signature.

  ## Sources

  * AWS S3 conditional writes
    <https://docs.aws.amazon.com/AmazonS3/latest/userguide/conditional-writes.html>
  * Azure Put Blob <https://learn.microsoft.com/en-us/rest/api/storageservices/put-blob> and
    specifying conditional headers for Blob service operations
    <https://learn.microsoft.com/en-us/rest/api/storageservices/specifying-conditional-headers-for-blob-service-operations>
  * GCS request preconditions
    <https://docs.cloud.google.com/storage/docs/request-preconditions>
-/

namespace Blob.Condition

/-! ## Tokens and preconditions -/

/-- The kind of version token a provider compares. -/
inductive TokenKind where
  /-- An HTTP entity tag, kept exactly as the provider sent it, including its quotes. -/
  | etag
  /-- A GCS object generation. -/
  | generation
deriving Repr, BEq, DecidableEq

/-- A version token read from an earlier response. The value is compared verbatim; this module
does not parse, unquote, or normalize it. -/
inductive PreconditionToken where
  | etag (value : String)
  | generation (value : Nat)
deriving Repr, BEq, DecidableEq

/-- One precondition on a write: apply it only when the key is absent, or only when the current
version token is the one the caller holds. -/
inductive Precondition where
  /-- Apply the write only when the key does not exist. -/
  | createOnly
  /-- Apply the write only when the key's current version token equals `token`. -/
  | matches (token : PreconditionToken)
deriving Repr, BEq, DecidableEq

/-! ## Provider capability -/

/-- This release's evidence about one provider's conditional writes, and the token kind it
compares. `supported` carries the accepted kind, so a caller cannot ask a provider to compare a
token it does not understand. `unsupported` means the provider's documentation says its API does
not implement conditional writes, or a recorded call was answered with a typed `NotImplemented`;
`unverified` means the available evidence does not establish that this client can issue them.
Both are refused. A provider is never treated as supporting conditional writes without a
`supported` value. -/
inductive ConditionalWrite where
  /-- The provider documents conditional writes and compares this token kind. -/
  | supported (kind : TokenKind)
  /-- The provider's S3-compatible API does not implement conditional writes. -/
  | unsupported
  /-- The available evidence does not establish conditional writes for this provider. -/
  | unverified
deriving Repr, BEq, DecidableEq

/-! ## Refusals -/

/-- Why the shared model refuses a conditional write. Every case is decided from pure data,
before a request is built, and names the rule that stopped it. -/
inductive Refusal where
  /-- The provider's API does not implement conditional writes. -/
  | unsupported
  /-- The available evidence does not establish conditional writes for the provider. -/
  | unverified
  /-- The precondition carries a token kind the provider does not compare. `accepted` is the
  kind the capability honors and `found` is the kind the precondition carries. -/
  | tokenKind (accepted found : TokenKind)
  /-- One write supplied both the legacy `ifNoneMatch` and a shared precondition. -/
  | ifNoneMatchWithPrecondition
deriving Repr, BEq, DecidableEq

/-! ## Wire mapping -/

/-- One request header a conditional write adds before signing. -/
structure ConditionalHeader where
  name : String
  value : String
deriving Repr, BEq, DecidableEq

/-- The ETag condition an S3 `PutObject` or an Azure Put Blob carries: `If-None-Match: *` for
create-only and `If-Match: <etag>` for a match. The ETag is the value the caller read, quotes
included, because the provider compares it as it sent it. A generation token is refused rather
than rendered as an ETag. -/
def etagHeader (precondition : Precondition) : Except Refusal ConditionalHeader :=
  match precondition with
  | .createOnly => .ok { name := "If-None-Match", value := "*" }
  | .matches (.etag value) => .ok { name := "If-Match", value }
  | .matches (.generation _) => .error (.tokenKind .etag .generation)

/-- The generation condition a GCS XML API write carries: `x-goog-if-generation-match: 0` for
create-only and the decimal generation for a match. A GCS ETag is not the token this API
compares, so an ETag precondition is refused rather than mapped to `If-Match`, which conditions
a read. -/
def generationHeader (precondition : Precondition) : Except Refusal ConditionalHeader :=
  match precondition with
  | .createOnly => .ok { name := "x-goog-if-generation-match", value := "0" }
  | .matches (.generation value) =>
      .ok { name := "x-goog-if-generation-match", value := toString value }
  | .matches (.etag _) => .error (.tokenKind .generation .etag)

namespace ConditionalWrite

/-- Render the wire header for a precondition under this capability. A capability that does not
honor conditional writes is refused, and so is a precondition whose token kind it does not
compare. -/
def render (capability : ConditionalWrite) (precondition : Precondition) :
    Except Refusal ConditionalHeader :=
  match capability with
  | .supported .etag => etagHeader precondition
  | .supported .generation => generationHeader precondition
  | .unsupported => .error (.unsupported)
  | .unverified => .error (.unverified)

/-- The shared preflight for one write's two condition sources. Supplying both the legacy
`ifNoneMatch` and a shared precondition is refused, because they would send two conditions for
one write. With no shared precondition the result is `none`: a lone `ifNoneMatch` stays on the
caller's existing request path. Otherwise the precondition is validated against this capability
and rendered as the header a request builder adds before signing. -/
def preflight (capability : ConditionalWrite) (ifNoneMatch : Option String)
    (precondition : Option Precondition) : Except Refusal (Option ConditionalHeader) :=
  match ifNoneMatch, precondition with
  | some _, some _ => .error (.ifNoneMatchWithPrecondition)
  | _, none => .ok none
  | none, some condition =>
      match capability.render condition with
      | .ok header => .ok (some header)
      | .error refusal => .error refusal

end ConditionalWrite

end Blob.Condition
