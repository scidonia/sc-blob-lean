/-
  UTC calendar formatting for explicit instants.

  A protocol field needs a fixed ASCII date, but the core reads no clock: the runtime adapter
  supplies the instant and this module turns it into the civil fields and the standard
  spellings. The conversion is integer arithmetic over days since 1970-01-01, so it is identical
  on every host, needs no timezone database, and is unaffected by a leap-second table.

  Epoch seconds count from 1970-01-01T00:00:00Z and are non-negative here; a pre-1970 instant is
  outside the domain this API accepts. The civil conversion is total for every `Nat`, but the
  fixed spellings carry a four-digit year: the four formatters accept instants through
  9999-12-31T23:59:59Z and return `none` past it rather than emit a malformed stamp.
-/
namespace Blob.Time

/-! ## Civil fields -/

/-- The civil fields of an instant in UTC. `month` and `day` are 1-based, and `weekday` is `0`
for Sunday through `6` for Saturday. Every field is derived from one epoch second count, so a
`DateTime` names exactly one instant with no hidden offset. -/
structure DateTime where
  year : Nat
  month : Nat
  day : Nat
  hour : Nat
  minute : Nat
  second : Nat
  weekday : Nat
deriving Repr, DecidableEq

/-- The Gregorian date for a count of days since 1970-01-01. This is the `civil_from_days`
algorithm: shift the epoch to 0000-03-01 so a leap day falls at the end of the shifted year, then
derive the 400-year era, the year within it, the day of the shifted year, the shifted month, and
the calendar month and day. -/
private def civilFromDays (days : Nat) : Nat × Nat × Nat :=
  let z := days + 719468
  let era := z / 146097
  let doe := z - era * 146097
  let yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
  let y := yoe + era * 400
  let doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
  let mp := (5 * doy + 2) / 153
  let d := doy - (153 * mp + 2) / 5 + 1
  let m := if mp < 10 then mp + 3 else mp - 9
  let y := if m ≤ 2 then y + 1 else y
  (y, m, d)

/-- The fields of `epochSeconds`, counted from 1970-01-01T00:00:00Z. 1970-01-01 was a Thursday,
so `(days + 4) % 7` labels the weekday with Sunday as `0`. Every field is computed from the
second count itself; no field is read from the host, and the function is total for every `Nat`. -/
def DateTime.ofEpoch (epochSeconds : Nat) : DateTime :=
  let days := epochSeconds / 86400
  let secs := epochSeconds % 86400
  let ⟨year, month, day⟩ := civilFromDays days
  { year := year
    month := month
    day := day
    hour := secs / 3600
    minute := secs % 3600 / 60
    second := secs % 60
    weekday := (days + 4) % 7 }

/-! ## Fixed spellings -/

/-- The last instant whose UTC year has four digits: 9999-12-31T23:59:59Z. Every spelling below
writes `YYYY`, so this is the inclusive upper bound the formatters accept. -/
private def maxEpochSeconds : Nat :=
  253402300799

/-- Left-pad a decimal number with zeros to `width` digits. Every field of a supported instant
fits its width, so the formatters only reach the padding branch; a wider value is passed through
rather than truncated, which keeps the helper total. -/
private def pad (width value : Nat) : String :=
  let s := toString value
  if s.length < width then
    String.ofList (List.replicate (width - s.length) '0') ++ s
  else
    s

/-- The English month abbreviations HTTP and RFC 1123 use. -/
private def monthNames : Array String :=
  #["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

/-- The English weekday abbreviations HTTP and RFC 1123 use, Sunday first. -/
private def weekdayNames : Array String :=
  #["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]

/-- `YYYYMMDD` from the civil fields. -/
private def dateOf (t : DateTime) : String :=
  pad 4 t.year ++ pad 2 t.month ++ pad 2 t.day

/-- `HHMMSS` from the civil fields. -/
private def timeOf (t : DateTime) : String :=
  pad 2 t.hour ++ pad 2 t.minute ++ pad 2 t.second

/-- The date stamp `YYYYMMDD` in UTC, the spelling SigV4's credential scope carries. Returns
`none` after 9999-12-31T23:59:59Z, the last instant whose year fits `YYYY`. -/
def dateStamp (epochSeconds : Nat) : Option String :=
  if epochSeconds ≤ maxEpochSeconds then
    some (dateOf (DateTime.ofEpoch epochSeconds))
  else
    none

/-- The time stamp `HHMMSS` in UTC. It shares the supported range of the dated spellings, so an
instant past 9999-12-31T23:59:59Z yields `none` rather than a stamp for an unrepresentable date. -/
def timeStamp (epochSeconds : Nat) : Option String :=
  if epochSeconds ≤ maxEpochSeconds then
    some (timeOf (DateTime.ofEpoch epochSeconds))
  else
    none

/-- The ISO 8601 basic UTC spelling `YYYYMMDDTHHMMSSZ`, the shape of SigV4's `X-Amz-Date`.
Returns `none` after 9999-12-31T23:59:59Z, the last instant whose year fits `YYYY`. -/
def iso8601Basic (epochSeconds : Nat) : Option String :=
  if epochSeconds ≤ maxEpochSeconds then
    let t := DateTime.ofEpoch epochSeconds
    some (dateOf t ++ "T" ++ timeOf t ++ "Z")
  else
    none

/-- The RFC 1123 IMF-fixdate spelling `Wdy, DD Mon YYYY HH:MM:SS GMT`, the form an HTTP `Date`
or Azure `x-ms-date` header carries. The day is zero-padded because the HTTP profile of RFC 1123
fixes exactly this shape; the date and time stamp functions carry no zone suffix of their own.
Returns `none` after 9999-12-31T23:59:59Z, the last instant whose year has four digits. -/
def rfc1123 (epochSeconds : Nat) : Option String :=
  if epochSeconds ≤ maxEpochSeconds then
    let t := DateTime.ofEpoch epochSeconds
    some (weekdayNames[t.weekday]! ++ ", " ++ pad 2 t.day ++ " " ++
      monthNames[t.month - 1]! ++ " " ++ pad 4 t.year ++ " " ++ pad 2 t.hour ++ ":" ++
      pad 2 t.minute ++ ":" ++ pad 2 t.second ++ " GMT")
  else
    none

end Blob.Time
