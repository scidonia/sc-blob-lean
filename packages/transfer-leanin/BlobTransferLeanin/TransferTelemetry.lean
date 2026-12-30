/-
Internal transfer telemetry helpers in the `Blob.Transfer.Leanin` namespace.

Trace allocation uses a process-wide monotone mutex-protected counter with no clock, socket, or
randomness. A transfer root and each of its attempt spans share one trace id, and every
identifier is formatted as nonzero lowercase hexadecimal (`32` digits for the trace id, `16` for
a span id). Allocation happens only when the supplied `Blob.Telemetry.Observer` is not inert.
This module is internal to the package and is not re-exported from `BlobTransferLeanin`.
-/
import Blob.Telemetry
import Blob.Transfer
import Std.Sync.Mutex

namespace Blob.Transfer.Leanin

private initialize traceCounter : Std.Mutex Nat ← Std.Mutex.new 1

/-- The next process-wide monotone counter value, starting at `1`. -/
private def nextTraceCounter : IO Nat :=
  traceCounter.atomically do
    let current ← get
    set (current + 1)
    pure current

/-- One lowercase hexadecimal digit for a value below `16`. -/
private def hexDigit (n : Nat) : Char :=
  if n < 10 then Char.ofNat (48 + n) else Char.ofNat (87 + n)

/-- Format a natural number as exactly `width` lowercase hexadecimal digits. -/
private def hexOfWidth (width value : Nat) : String :=
  let digits := (List.range width).map fun i =>
    hexDigit ((value / 16 ^ (width - 1 - i)) % 16)
  String.ofList digits

/-- Build a validated canonical trace context from its formatted identifiers. -/
private def checkedTraceContext (traceId spanId : String) : IO Http.Telemetry.TraceContext :=
  match Http.Telemetry.TraceContext.ofParts? traceId spanId with
  | some context => pure context
  | none =>
      throw (IO.userError
        "internal telemetry error: allocated trace identifiers failed canonical validation")

/-- A fresh transfer trace id and root span, or `none` when the observer is inert. -/
def startTransferTrace? (observer : Blob.Telemetry.Observer) :
    IO (Option Http.Telemetry.TraceContext) := do
  if Blob.Telemetry.Observer.isInert observer then
    pure none
  else do
    let traceId ← nextTraceCounter
    let spanId ← nextTraceCounter
    some <$> checkedTraceContext (hexOfWidth 32 traceId) (hexOfWidth 16 spanId)

/-- A fresh attempt span under `root`'s trace id, or `none` when the observer is inert. -/
def startAttemptTrace? (observer : Blob.Telemetry.Observer)
    (root : Http.Telemetry.TraceContext) : IO (Option Http.Telemetry.TraceContext) := do
  if Blob.Telemetry.Observer.isInert observer then
    pure none
  else do
    let spanId ← nextTraceCounter
    some <$> checkedTraceContext root.traceId (hexOfWidth 16 spanId)

/-- Map a transfer failure onto its bounded observation failure kind. Transfer cancellation keeps
`.cancelled`; an object service failure becomes nullary `.service` with no provider code or
message. -/
partial def failureKindOf : Blob.Transfer.Failure → Blob.Telemetry.FailureKind
  | .options _ => .options
  | .plan _ => .plan
  | .uploadPlan _ => .uploadPlan
  | .io _ => .io
  | .cancelled => .cancelled
  | .transport cause =>
      match cause with
      | .protocol .cancelled => .cancelled
      | _ => .transport
  | .object cause =>
      match cause with
      | .service _ => .service
      | _ => .object
  | .part cause => failureKindOf cause.failure

end Blob.Transfer.Leanin
