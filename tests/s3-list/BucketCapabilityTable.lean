/-
  Focused check: every provider descriptor advertises the bucket and object capabilities its
  documented S3-compatible API performs.

  Actor: a downstream Lean storage consumer that imports `Blob.Provider`, constructs the five
  provider descriptors, and reads their capability values and operation gate.

  Boundary: the exported constructors (`aws`, `gcsXml`, `r2`, `b2`, `hetzner`), the
  `Capabilities` fields and their lookup, and `Descriptor.checkOperation`. No request is
  built, no socket is opened, and no external service is contacted.

  Then: each descriptor reports its documented `ListBuckets` value — `.supported` for AWS,
  R2, B2, and Hetzner, `.limited` for GCS XML — and `.supported` for `CreateBucket`. It also
  reports its documented object-tagging and multi-object delete values. The `Capabilities.support`
  lookup agrees with each field, and `checkOperation` accepts a supported operation and returns
  the exact typed refusal for every unsupported or unverified one.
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

/-- One provider's label, its documented capability values, and the descriptor its constructor
resolves, using the same documented inputs the provider contract passes. -/
private structure Entry where
  label : String
  provider : Provider
  listBuckets : Support
  objectTagging : Support
  multiObjectDelete : Support
  descriptor : Except Unsupported Descriptor

private def entries : Array Entry :=
  #[ { label := "aws", provider := .aws, listBuckets := .supported
       objectTagging := .supported, multiObjectDelete := .unverified
       descriptor := Provider.aws "us-west-2" .path },
     { label := "gcsXml", provider := .gcsXml, listBuckets := .limited
       objectTagging := .unsupported, multiObjectDelete := .unverified
       descriptor := Provider.gcsXml "europe-west1" .path },
     { label := "r2", provider := .r2, listBuckets := .supported
       objectTagging := .unsupported, multiObjectDelete := .supported
       descriptor := Provider.r2 "acct-123" .virtualHosted },
     { label := "b2", provider := .b2, listBuckets := .supported
       objectTagging := .unsupported, multiObjectDelete := .supported
       descriptor := Provider.b2 "us-west-004" .path },
     { label := "hetzner", provider := .hetzner, listBuckets := .supported
       objectTagging := .unverified, multiObjectDelete := .unverified
       descriptor := Provider.hetzner "fsn1" .virtualHosted } ]

/-! ## Capability values and the operation gate -/

/-- The support value `CreateBucket` must report for every provider. -/
private def expectedCreateBucket : Support := .supported

/-- The value `checkOperation` must return for one expected capability. -/
private def operationExpectation (provider : Provider) (operation : Operation)
    (support : Support) : Except Unsupported Unit :=
  match support with
  | .supported => .ok ()
  | .limited => .ok ()
  | .unsupported => .error (.operation provider operation .notImplemented)
  | .unverified => .error (.operation provider operation .unverified)

/-- Compare one acceptance result with its expected result, keeping the typed refusal visible. -/
private def checkAcceptance (reporter : Reporter) (label : String)
    (expected actual : Except Unsupported Unit) : IO Unit :=
  match expected, actual with
  | .ok (), .ok () => reporter.pass label
  | .error expectedRefusal, .error actualRefusal =>
      reporter.checkEq label expectedRefusal actualRefusal
  | .ok (), .error actualRefusal =>
      reporter.fail label s!"expected success, got refusal {repr actualRefusal}"
  | .error expectedRefusal, .ok () =>
      reporter.fail label s!"expected refusal {repr expectedRefusal}, got success"

private def checkGate (reporter : Reporter) (label : String) (entry : Entry)
    (descriptor : Descriptor) (operation : Operation) (support : Support) : IO Unit :=
  checkAcceptance reporter label
    (operationExpectation entry.provider operation support)
    (descriptor.checkOperation operation)

private def checkEntry (reporter : Reporter) (entry : Entry) : IO Unit :=
  match entry.descriptor with
  | .error refusal => reporter.fail s!"provider {entry.label}" (reprStr refusal)
  | .ok descriptor => do
      let label := s!"provider {entry.label}"
      reporter.checkEq s!"{label}: ListBuckets capability"
        entry.listBuckets descriptor.capabilities.listBuckets
      reporter.checkEq s!"{label}: CreateBucket capability"
        expectedCreateBucket descriptor.capabilities.createBucket
      reporter.checkEq s!"{label}: ObjectTagging capability"
        entry.objectTagging descriptor.capabilities.objectTagging
      reporter.checkEq s!"{label}: multiObjectDelete capability"
        entry.multiObjectDelete descriptor.capabilities.multiObjectDelete
      reporter.checkEq s!"{label}: ListBuckets lookup"
        descriptor.capabilities.listBuckets (descriptor.support .listBuckets)
      reporter.checkEq s!"{label}: CreateBucket lookup"
        descriptor.capabilities.createBucket (descriptor.support .createBucket)
      reporter.checkEq s!"{label}: ObjectTagging lookup"
        descriptor.capabilities.objectTagging (descriptor.support .objectTagging)
      reporter.checkEq s!"{label}: multiObjectDelete lookup"
        descriptor.capabilities.multiObjectDelete (descriptor.support .multiObjectDelete)
      checkGate reporter s!"{label}: ListBuckets gate" entry descriptor .listBuckets
        entry.listBuckets
      checkGate reporter s!"{label}: CreateBucket gate" entry descriptor .createBucket
        expectedCreateBucket
      checkGate reporter s!"{label}: ObjectTagging gate" entry descriptor .objectTagging
        entry.objectTagging
      checkGate reporter s!"{label}: multiObjectDelete gate" entry descriptor .multiObjectDelete
        entry.multiObjectDelete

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
