/-
  A downstream check that the public `SasUrl` value is opaque.

  `Blob.Azure.Client.SasUrl` is bearer material: `SasUrl.render` is the only accessor that
  writes the link, and `Repr` names only the value. The type is a projection of a private opaque
  carrier, so a downstream `cases` cannot eliminate it into a constructor. This module pins that
  diagnostic with `#guard_msgs`: the target guard passes only when the extraction is rejected as
  a non-inductive type.

  Two controls make the target guard meaningful. The opaque stand-in applies the same guard to
  a locally opaque type, proving the expected diagnostic is reachable in this file. The `#check`
  control proves `SasUrl.render` is still public, so the target guard's refusal is about the
  carrier and not a broken import.

  This is a separate executable: a guard that holds leaves no message, and a guard that does not
  hold is a compile error observed by `run.sh`.
-/
import Blob.Azure.Client

/- A locally opaque carrier. Its value is hidden from reduction exactly as the client's carrier
is, so the same `cases` rejection is expected. -/
private opaque OpaqueCarrier : Type

private def OpaqueStandIn : Type := OpaqueCarrier

/-- error: Tactic `cases` failed: major premise type is not an inductive type -/
#guard_msgs (substring := true) in
example (value : OpaqueStandIn) : True := by
  cases value
  trivial

/-- info: Blob.Azure.Client.SasUrl.render -/
#guard_msgs (substring := true) in
#check Blob.Azure.Client.SasUrl.render

/-- error: Tactic `cases` failed: major premise type is not an inductive type -/
#guard_msgs (substring := true) in
example (sas : Blob.Azure.Client.SasUrl) : True := by
  cases sas
  trivial

def main : IO Unit := pure ()
