/-
  The shared conditional-write model states each provider's capability, renders the one wire
  header a supported precondition becomes, and refuses a pair the capability cannot honor.

  Actor: a downstream Lean application imports `Blob.Condition` and `Blob.Provider`, constructs
  the five provider descriptors with caller-supplied account, region, and location values, reads
  each descriptor's `conditionalWrite` capability, and calls `Descriptor.preflight` and the
  public pure ETag and generation header mappers.

  Boundary: the application acts only through the exported `Blob.Condition` values
  (`TokenKind`, `PreconditionToken`, `Precondition`, `ConditionalWrite`, `Refusal`,
  `ConditionalHeader`, `etagHeader`, `generationHeader`) and the exported `Blob.Provider`
  constructors (`aws`, `gcsXml`, `r2`, `b2`, `hetzner`), descriptor field `conditionalWrite`, and
  `Descriptor.preflight`. It builds no request, reads no clock, opens no socket, and contacts no
  provider, resolver, or external filesystem.

  Then: AWS S3 accepts an ETag, the GCS XML API accepts a generation, and R2, B2, and Hetzner
  stay unverified with no accepted kind. The ETag and generation token kinds and the create-only
  and match preconditions stay distinct. An ETag precondition renders `If-None-Match: *` for
  create-only and `If-Match` carrying the read ETag unchanged for a match; a generation
  precondition renders `x-goog-if-generation-match` as `0` for create-only and as the decimal
  generation for a match. Preflight refuses an unverified provider with the typed
  `.conditionalWrite` refusal, a precondition whose token kind the provider does not compare
  with the typed `.conditionalWriteToken` refusal naming accepted and found kinds, and a write
  that supplies both the legacy `ifNoneMatch` and a shared precondition with
  `.ifNoneMatchWithPrecondition` naming the provider.
-/
import Blob.Condition
import Blob.Provider

open Blob
open Blob.Condition
open Blob.Provider

namespace ConditionalWriteContract

/-! ## Reporting -/

structure Reporter where
  failures : IO.Ref Nat
  total : IO.Ref Nat

namespace Reporter

def new : IO Reporter := do
  pure { failures := ← IO.mkRef 0, total := ← IO.mkRef 0 }

def pass (reporter : Reporter) (label : String) : IO Unit := do
  reporter.total.modify (· + 1)
  IO.println s!"PASS {label}"

def fail (reporter : Reporter) (label detail : String) : IO Unit := do
  reporter.total.modify (· + 1)
  reporter.failures.modify (· + 1)
  IO.println s!"FAIL {label}: {detail}"

def check (reporter : Reporter) (label : String) (condition : Bool)
    (detail : String) : IO Unit :=
  if condition then reporter.pass label
  else reporter.fail label detail

def checkEq {α : Type} [BEq α] [Repr α] (reporter : Reporter) (label : String)
    (expected actual : α) : IO Unit :=
  if expected == actual then reporter.pass label
  else reporter.fail label s!"expected {repr expected}, got {repr actual}"

end Reporter

/-! ## The fixed local inputs -/

/-- Caller-supplied values for the five descriptors; each check constructs its own descriptors
from these. -/
private def awsRegion : String := "us-west-2"

private def gcsLocation : String := "europe-west1"

private def r2Account : String := "acct-123"

private def b2Region : String := "us-west-004"

private def hetznerLocation : String := "fsn1"

/-- The provider identity each descriptor must report. -/
private def awsProvider : Provider := .aws

private def gcsProvider : Provider := .gcsXml

private def r2Provider : Provider := .r2

private def b2Provider : Provider := .b2

private def hetznerProvider : Provider := .hetzner

/-- An ETag exactly as an S3-compatible provider sends it: hexadecimal text inside double
quotes. A match must return this same value unchanged, so each expected header value is this
binding rather than a retyped literal. -/
private def quotedEtag : String := "\"9b2cf535f27731c974343645a3985328\""

/-- A GCS object generation. -/
private def generation : Nat := 1728000000000123

/-- The parsed header a supported mapping must return for one input value. -/
private def headerOf (name value : String) : ConditionalHeader :=
  { name := name, value := value }

/-- A mapping success compared against the exact expected header. -/
private def okHeader (name value : String) : Except Refusal ConditionalHeader :=
  .ok (headerOf name value)

/-- A preflight refusal compared against the exact typed constructor. -/
private def refused (refusal : Unsupported) : Except Unsupported (Option ConditionalHeader) :=
  .error refusal

/-- Construct one descriptor, reporting a construction failure under the check's own label
rather than letting a missing descriptor silently skip the assertion. -/
private def construct (reporter : Reporter) (label : String)
    (descriptor : Except Unsupported Descriptor) : IO (Option Descriptor) :=
  match descriptor with
  | .ok value => pure (some value)
  | .error refusal => do
      reporter.fail label s!"the descriptor did not construct: {repr refusal}"
      pure none

/-- Compare a mapping result with its expected header or refusal, keeping the `Except` shape
visible so a refusal can never satisfy a header expectation. -/
private def checkMapping (reporter : Reporter) (label : String)
    (expected actual : Except Refusal ConditionalHeader) : IO Unit :=
  match expected, actual with
  | .ok e, .ok a => reporter.checkEq label e a
  | .error e, .error a => reporter.checkEq label e a
  | .ok e, .error a =>
      reporter.fail label s!"expected header {repr e}, got refusal {repr a}"
  | .error e, .ok a =>
      reporter.fail label s!"expected refusal {repr e}, got header {repr a}"

/-- Compare a preflight result with its expected header or typed refusal. -/
private def checkPreflight (reporter : Reporter) (label : String)
    (expected actual : Except Unsupported (Option ConditionalHeader)) : IO Unit :=
  match expected, actual with
  | .ok e, .ok a => reporter.checkEq label e a
  | .error e, .error a => reporter.checkEq label e a
  | .ok e, .error a =>
      reporter.fail label s!"expected {repr e}, got refusal {repr a}"
  | .error e, .ok a =>
      reporter.fail label s!"expected refusal {repr e}, got {repr a}"

/-- Compare one descriptor's public capability pair with the expected pair. -/
private def checkCapability (reporter : Reporter) (label : String)
    (provider : Provider) (capability : ConditionalWrite) (descriptor : Descriptor) : IO Unit :=
  if descriptor.provider == provider && descriptor.conditionalWrite == capability then
    reporter.pass label
  else
    reporter.fail label
      (s!"expected ({repr provider}, {repr capability}), got ({repr descriptor.provider}, " ++
        s!"{repr descriptor.conditionalWrite})")

/-! ## C1: the shared token and precondition model -/

private def checkTokenModel (reporter : Reporter) : IO Unit := do
  reporter.check "C1 token kind: ETag and generation stay distinct"
    (TokenKind.etag != TokenKind.generation)
    "the two token kinds compared equal"
  reporter.check "C1 token: the same ETag text stays equal"
    (PreconditionToken.etag quotedEtag == PreconditionToken.etag quotedEtag)
    "the same ETag text did not compare equal"
  reporter.check "C1 token: an ETag and a generation stay distinct"
    (PreconditionToken.etag "7" != PreconditionToken.generation 7)
    "an ETag and a generation collapsed to one token"
  reporter.check "C1 precondition: create-only and a match stay distinct"
    (Precondition.createOnly != Precondition.matches (.etag quotedEtag))
    "create-only and a match collapsed to one precondition"
  reporter.check "C1 precondition: a match stays bound to the token it was built from"
    (Precondition.matches (.etag quotedEtag) == Precondition.matches (.etag quotedEtag))
    "the same match precondition did not compare equal"

/-! ## C2: the provider capability matrix -/

private def checkCapabilities (reporter : Reporter) : IO Unit := do
  match ← construct reporter "C2 aws descriptor constructs" (Provider.aws awsRegion .path) with
  | none => pure ()
  | some descriptor =>
      checkCapability reporter "C2 aws: accepts an ETag"
        awsProvider (.supported .etag) descriptor
  match ← construct reporter "C2 gcsXml descriptor constructs"
      (Provider.gcsXml gcsLocation .path) with
  | none => pure ()
  | some descriptor =>
      checkCapability reporter "C2 gcsXml: accepts a generation"
        gcsProvider (.supported .generation) descriptor
  match ← construct reporter "C2 r2 descriptor constructs" (Provider.r2 r2Account) with
  | none => pure ()
  | some descriptor =>
      checkCapability reporter "C2 r2: conditionalWrite is unverified"
        r2Provider .unverified descriptor
  match ← construct reporter "C2 b2 descriptor constructs" (Provider.b2 b2Region .path) with
  | none => pure ()
  | some descriptor =>
      checkCapability reporter "C2 b2: conditionalWrite is unverified"
        b2Provider .unverified descriptor
  match ← construct reporter "C2 hetzner descriptor constructs"
      (Provider.hetzner hetznerLocation) with
  | none => pure ()
  | some descriptor =>
      checkCapability reporter "C2 hetzner: conditionalWrite is unverified"
        hetznerProvider .unverified descriptor

/-! ## C3: the ETag wire mapping -/

private def checkEtagMapping (reporter : Reporter) : IO Unit := do
  checkMapping reporter "C3 etag create-only renders If-None-Match: *"
    (okHeader "If-None-Match" "*") (etagHeader .createOnly)
  checkMapping reporter "C3 etag match renders If-Match carrying the read ETag unchanged"
    (okHeader "If-Match" quotedEtag) (etagHeader (.matches (.etag quotedEtag)))

/-! ## C4: the GCS generation wire mapping -/

private def checkGenerationMapping (reporter : Reporter) : IO Unit := do
  checkMapping reporter "C4 generation create-only renders x-goog-if-generation-match: 0"
    (okHeader "x-goog-if-generation-match" "0") (generationHeader .createOnly)
  checkMapping reporter "C4 generation match renders the decimal generation"
    (okHeader "x-goog-if-generation-match" (toString generation))
    (generationHeader (.matches (.generation generation)))

/-! ## C5: refusals before request construction -/

private def checkPreflightRefusals (reporter : Reporter) : IO Unit := do
  match ← construct reporter "C5 aws descriptor constructs" (Provider.aws awsRegion .path) with
  | none => pure ()
  | some descriptor =>
      checkPreflight reporter
        "C5 aws refuses a generation token with accepted ETag and found generation"
        (refused (.conditionalWriteToken awsProvider .etag .generation))
        (descriptor.preflight none (some (.matches (.generation generation))))
  match ← construct reporter "C5 gcsXml descriptor constructs"
      (Provider.gcsXml gcsLocation .path) with
  | none => pure ()
  | some descriptor =>
      checkPreflight reporter
        "C5 gcsXml refuses an ETag with accepted generation and found ETag"
        (refused (.conditionalWriteToken gcsProvider .generation .etag))
        (descriptor.preflight none (some (.matches (.etag quotedEtag))))
  match ← construct reporter "C5 r2 descriptor constructs" (Provider.r2 r2Account) with
  | none => pure ()
  | some descriptor =>
      checkPreflight reporter "C5 r2 refuses an unverified conditional write"
        (refused (.conditionalWrite r2Provider .unverified))
        (descriptor.preflight none (some .createOnly))
  match ← construct reporter "C5 b2 descriptor constructs" (Provider.b2 b2Region .path) with
  | none => pure ()
  | some descriptor =>
      checkPreflight reporter "C5 b2 refuses an unverified conditional write"
        (refused (.conditionalWrite b2Provider .unverified))
        (descriptor.preflight none (some .createOnly))
  match ← construct reporter "C5 hetzner descriptor constructs"
      (Provider.hetzner hetznerLocation) with
  | none => pure ()
  | some descriptor =>
      checkPreflight reporter "C5 hetzner refuses an unverified conditional write"
        (refused (.conditionalWrite hetznerProvider .unverified))
        (descriptor.preflight none (some .createOnly))

/-! ## C6: the legacy and shared condition conflict -/

private def checkConflict (reporter : Reporter) : IO Unit := do
  match ← construct reporter "C6 aws descriptor constructs" (Provider.aws awsRegion .path) with
  | none => pure ()
  | some descriptor =>
      checkPreflight reporter "C6 aws refuses ifNoneMatch together with a shared precondition"
        (refused (.ifNoneMatchWithPrecondition awsProvider))
        (descriptor.preflight (some "*") (some .createOnly))

/-! ## Entry point -/

def run : IO UInt32 := do
  let reporter ← Reporter.new
  checkTokenModel reporter
  checkCapabilities reporter
  checkEtagMapping reporter
  checkGenerationMapping reporter
  checkPreflightRefusals reporter
  checkConflict reporter
  let failures ← reporter.failures.get
  let total ← reporter.total.get
  if failures == 0 then
    IO.println s!"{total} checks passed"
    pure 0
  else do
    IO.println s!"{failures} of {total} checks failed"
    pure 1

end ConditionalWriteContract

def main (_args : List String) : IO UInt32 :=
  ConditionalWriteContract.run
