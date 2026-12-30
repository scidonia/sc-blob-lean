/-
Pure, runtime-agnostic transfer telemetry types.

The module imports only `Http.Telemetry` and depends on no LeanIn, `Std.Async`, transport
adapter, or Otel module. It reads no clock, socket, or randomness, and every observation record
carries only bounded values: numbers, bounded enum constructors, a trace context, and a logical
destination role. No field holds a URL, signed URL, host, path, object key, header, credential,
token, or free-form provider message; a service failure carries no provider payload, status, code,
or message.
-/
import Http.Telemetry

namespace Blob.Telemetry

/-- Which transfer direction an observation belongs to. -/
inductive Direction where
  | download
  | upload
deriving Repr, BEq, DecidableEq

/-- Bounded transfer failure classes. A service failure carries no provider code or message. -/
inductive FailureKind where
  | options
  | plan
  | uploadPlan
  | io
  | transport
  | service
  | object
  | cancelled
  | other
deriving Repr, BEq, DecidableEq, Inhabited

/-- Terminal outcome of a transfer or one of its attempts. -/
inductive Outcome where
  | success
  | failure (kind : FailureKind)
deriving Repr, BEq, DecidableEq

/-- Which unit of work an attempt carries out: a whole transfer, one planned range by index, or
one multipart part by one-based part number. -/
inductive AttemptKind where
  | whole
  | range (index : Nat)
  | part (partNumber : Nat)
deriving Repr, BEq, DecidableEq

/-- One transfer entry record. Counts and the optional trace context are bounded; the total byte
count, range count, and part count are omitted when the transfer has not planned them yet. -/
structure TransferStart where
  direction : Direction
  totalBytes : Option Nat := none
  rangeCount : Option Nat := none
  partCount : Option Nat := none
  trace : Option Http.Telemetry.TraceContext := none
  destinationRole : Option Http.Telemetry.DestinationRole := none
deriving Repr, BEq, DecidableEq

/-- One attempted range, part, or whole-transfer exchange. `attempt` is one-based; `offset` and
`length` describe the planned slice. `bytes` counts only payload octets observed for the attempt. -/
structure AttemptObservation where
  kind : AttemptKind
  attempt : Nat
  offset : Nat
  length : Nat
  outcome : Outcome
  bytes : Http.Telemetry.PayloadBytes := {}
  trace : Option Http.Telemetry.TraceContext := none
  destinationRole : Option Http.Telemetry.DestinationRole := none
deriving Repr, BEq, DecidableEq

/-- A retry decision after a failed attempt: `attempt` failed with `outcome`, and `nextAttempt`
follows it. `trace` is the failed attempt's span. -/
structure RetryObservation where
  kind : AttemptKind
  attempt : Nat
  nextAttempt : Nat
  outcome : Outcome
  trace : Option Http.Telemetry.TraceContext := none
  destinationRole : Option Http.Telemetry.DestinationRole := none
deriving Repr, BEq, DecidableEq

/-- One nonzero payload-byte increment observed for an attempt, in its request or response
direction. -/
structure PayloadObservation where
  kind : AttemptKind
  attempt : Nat
  direction : Http.Telemetry.PayloadDirection
  bytes : Nat
  trace : Option Http.Telemetry.TraceContext := none
  destinationRole : Option Http.Telemetry.DestinationRole := none
deriving Repr, BEq, DecidableEq

/-- Terminal record of one transfer. `bytes` sums observed payload octets, `retries` counts
retried attempts, and the range and part counts are zero when the direction has no such unit. -/
structure TransferComplete where
  direction : Direction
  outcome : Outcome
  bytes : Http.Telemetry.PayloadBytes := {}
  rangeCount : Nat := 0
  partCount : Nat := 0
  retries : Nat := 0
  trace : Option Http.Telemetry.TraceContext := none
  destinationRole : Option Http.Telemetry.DestinationRole := none
deriving Repr, BEq, DecidableEq

/-- The transfer observation seam. Every callback is optional and defaults to `none`; an inert
observer supplies no callbacks, performs no allocation, and receives no record. -/
structure Observer where
  onTransferStart : Option (TransferStart → IO Unit) := none
  onAttempt : Option (AttemptObservation → IO Unit) := none
  onRetry : Option (RetryObservation → IO Unit) := none
  onPayload : Option (PayloadObservation → IO Unit) := none
  onTransferComplete : Option (TransferComplete → IO Unit) := none

/-- The inert observer: no callbacks are supplied. -/
def Observer.inert : Observer := {}

/-- Whether every callback of `observer` is absent. -/
def Observer.isInert (observer : Observer) : Bool :=
  observer.onTransferStart.isNone &&
    observer.onAttempt.isNone &&
    observer.onRetry.isNone &&
    observer.onPayload.isNone &&
    observer.onTransferComplete.isNone

end Blob.Telemetry
