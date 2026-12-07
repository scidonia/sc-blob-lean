/-
  Focused check: every provider descriptor advertises the bucket operations its documented
  S3-compatible API performs.

  Actor: a downstream Lean storage consumer that imports `Blob.Provider`, constructs the five
  provider descriptors, and reads their capability values and operation gate.

  Boundary: the exported constructors (`aws`, `gcsXml`, `r2`, `b2`, `hetzner`), the
  `Capabilities` fields and their lookup, and `Descriptor.checkOperation`. No request is
  built, no socket is opened, and no external service is contacted.

  Then: each descriptor reports its documented `ListBuckets` value — `.supported` for AWS,
  R2, B2, and Hetzner, `.limited` for GCS XML — and `.supported` for `CreateBucket`; the
  `Capabilities.support` lookup agrees with the corresponding field, and `checkOperation`
  accepts both operations.
-/
import Blob.Provider

open Blob
open Blob.Provider

namespace BucketCapabilityTable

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

def checkEq {α : Type} [BEq α] [Repr α] (reporter : Reporter) (label : String)
    (expected actual : α) : IO Unit :=
  if expected == actual then reporter.pass label
  else reporter.fail label s!"expected {repr expected}, got {repr actual}"

end Reporter

/-! ## The provider table -/

/-- One provider's label, its documented `ListBuckets` support, and the descriptor its
constructor resolves, using the same documented inputs the provider contract passes. -/
private structure Entry where
  label : String
  listBuckets : Support
  descriptor : Except Unsupported Descriptor

private def entries : Array Entry :=
  #[ { label := "aws", listBuckets := .supported
       descriptor := Provider.aws "us-west-2" .path },
     { label := "gcsXml", listBuckets := .limited
       descriptor := Provider.gcsXml "europe-west1" .path },
     { label := "r2", listBuckets := .supported
       descriptor := Provider.r2 "acct-123" .virtualHosted },
     { label := "b2", listBuckets := .supported
       descriptor := Provider.b2 "us-west-004" .path },
     { label := "hetzner", listBuckets := .supported
       descriptor := Provider.hetzner "fsn1" .virtualHosted } ]

/-! ## Capability values and the operation gate -/

/-- The support value `CreateBucket` must report for every provider. -/
private def expectedCreateBucket : Support := .supported

private def checkAccepted (reporter : Reporter) (label : String)
    (descriptor : Descriptor) (operation : Operation) : IO Unit :=
  match descriptor.checkOperation operation with
  | .ok () => reporter.pass label
  | .error refusal => reporter.fail label s!"the gate refused: {repr refusal}"

private def checkEntry (reporter : Reporter) (entry : Entry) : IO Unit :=
  match entry.descriptor with
  | .error refusal => reporter.fail s!"provider {entry.label}" (reprStr refusal)
  | .ok descriptor => do
      let label := s!"provider {entry.label}"
      reporter.checkEq s!"{label}: ListBuckets capability"
        entry.listBuckets descriptor.capabilities.listBuckets
      reporter.checkEq s!"{label}: CreateBucket capability"
        expectedCreateBucket descriptor.capabilities.createBucket
      reporter.checkEq s!"{label}: ListBuckets lookup"
        descriptor.capabilities.listBuckets (descriptor.support .listBuckets)
      reporter.checkEq s!"{label}: CreateBucket lookup"
        descriptor.capabilities.createBucket (descriptor.support .createBucket)
      checkAccepted reporter s!"{label}: ListBuckets accepted" descriptor .listBuckets
      checkAccepted reporter s!"{label}: CreateBucket accepted" descriptor .createBucket

def run : IO Unit := do
  let reporter ← Reporter.new
  for entry in entries do
    checkEntry reporter entry
  let failures ← reporter.failures.get
  let total ← reporter.total.get
  if failures == 0 then
    IO.println s!"{total} checks passed"
  else do
    IO.println s!"{failures} of {total} checks failed"
    IO.Process.exit 1

end BucketCapabilityTable

def main : IO Unit :=
  BucketCapabilityTable.run
