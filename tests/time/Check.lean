/-
  A downstream client's view of `Blob.Time`.

  The client imports the module directly and asks it to spell fixed epoch seconds. It reads no
  clock and consults no timezone database: every civil field and every stamp printed below is a
  function of the one integer supplied. Each case prints one `PASS` or `FAIL` line per result,
  and the process exits nonzero on a mismatch, so a wrong spelling cannot be reported as green.

  The four fixed spellings carry a four-digit year and accept instants through
  9999-12-31T23:59:59Z; the first instant past that range must be refused by all four rather
  than spelled with a wider year.
-/
import Blob.Time

open Blob.Time

/-- `year,month,day,hour,minute,second,weekday` on one line, the field order the cases use. -/
private def fieldText (t : DateTime) : String :=
  s!"{t.year},{t.month},{t.day},{t.hour},{t.minute},{t.second},{t.weekday}"

/-- Record one case: `PASS` when the result matches the expected spelling, otherwise `FAIL` with
both values so the difference identifies the defect. -/
private def check (failures total : IO.Ref Nat)
    (name expected actual : String) : IO Unit := do
  total.modify (· + 1)
  if expected == actual then
    IO.println s!"PASS {name}"
  else do
    failures.modify (· + 1)
    IO.println s!"FAIL {name}"
    IO.println s!"  expected: {expected}"
    IO.println s!"  actual:   {actual}"

/-- Record one formatter result, showing `none` and `some` distinctly in a failure. -/
private def checkOption (failures total : IO.Ref Nat)
    (name : String) (expected actual : Option String) : IO Unit :=
  check failures total name (reprStr expected) (reprStr actual)

/-- The four fixed spellings for one epoch second. -/
private def formatters (failures total : IO.Ref Nat) (epochSeconds : Nat)
    (dateStamp : Option String) (timeStamp : Option String)
    (iso8601Basic : Option String) (rfc1123 : Option String) : IO Unit := do
  let tag := toString epochSeconds
  checkOption failures total s!"epoch-{tag}-date-stamp" dateStamp
    (Blob.Time.dateStamp epochSeconds)
  checkOption failures total s!"epoch-{tag}-time-stamp" timeStamp
    (Blob.Time.timeStamp epochSeconds)
  checkOption failures total s!"epoch-{tag}-iso8601-basic" iso8601Basic
    (Blob.Time.iso8601Basic epochSeconds)
  checkOption failures total s!"epoch-{tag}-rfc1123" rfc1123
    (Blob.Time.rfc1123 epochSeconds)

/-- One epoch second, its civil fields, and the exact spellings the client must receive. -/
private def case (failures total : IO.Ref Nat) (epochSeconds : Nat)
    (fields : String) (dateStamp : Option String) (timeStamp : Option String)
    (iso8601Basic : Option String) (rfc1123 : Option String) : IO Unit := do
  check failures total s!"epoch-{epochSeconds}-fields" fields
    (fieldText (DateTime.ofEpoch epochSeconds))
  formatters failures total epochSeconds dateStamp timeStamp iso8601Basic rfc1123

def main : IO Unit := do
  let failures ← IO.mkRef (0 : Nat)
  let total ← IO.mkRef (0 : Nat)

  -- The epoch itself: a Thursday, and the first instant the API's domain includes.
  case failures total 0
    "1970,1,1,0,0,0,4"
    (some "19700101") (some "000000") (some "19700101T000000Z")
    (some "Thu, 01 Jan 1970 00:00:00 GMT")
  -- A leap day, one day before the leap-day rule would admit a non-leap year.
  case failures total 1709164800
    "2024,2,29,0,0,0,4"
    (some "20240229") (some "000000") (some "20240229T000000Z")
    (some "Thu, 29 Feb 2024 00:00:00 GMT")
  -- The largest signed 32-bit second, whose time carries every field at once.
  case failures total 2147483647
    "2038,1,19,3,14,7,2"
    (some "20380119") (some "031407") (some "20380119T031407Z")
    (some "Tue, 19 Jan 2038 03:14:07 GMT")
  -- The day after 2100's non-leap February, past the 2038 horizon.
  case failures total 4107542400
    "2100,3,1,0,0,0,1"
    (some "21000301") (some "000000") (some "21000301T000000Z")
    (some "Mon, 01 Mar 2100 00:00:00 GMT")
  -- The last second of a leap year, so the rollover is not rounded up.
  case failures total 1735689599
    "2024,12,31,23,59,59,2"
    (some "20241231") (some "235959") (some "20241231T235959Z")
    (some "Tue, 31 Dec 2024 23:59:59 GMT")
  -- The last instant whose year fits four digits: every spelling still succeeds.
  formatters failures total 253402300799
    (some "99991231") (some "235959") (some "99991231T235959Z")
    (some "Fri, 31 Dec 9999 23:59:59 GMT")
  -- One second later the year needs five digits: the civil conversion stays total, and all
  -- four spellings refuse the instant instead of emitting an out-of-shape stamp.
  check failures total "epoch-253402300800-fields" "10000,1,1,0,0,0,6"
    (fieldText (DateTime.ofEpoch 253402300800))
  formatters failures total 253402300800 none none none none

  let failed ← failures.get
  let ran ← total.get
  IO.println s!"\n{ran - failed}/{ran} cases passed"
  if failed > 0 then
    IO.Process.exit 1
