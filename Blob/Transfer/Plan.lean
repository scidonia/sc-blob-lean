/-
  Range transfer planning: the pure split of a declared input length into byte ranges.

  A plan is a value, not a transfer. It names each range's zero-based byte offset and its byte
  length, so a later operation can request the same range without recomputing it. Planning never
  reads or allocates the represented payload; only the range records are built.

  The split is by a declared chunk size. A zero chunk size is refused as a typed `PlanError`,
  because it cannot make progress. A zero input length with a positive chunk size produces an
  empty range list, because no request is needed for zero bytes. A positive input length uses
  ceiling division to choose the range count: every range except the final one has length
  `chunkSize`, and the final range carries the remainder, which is positive and at most
  `chunkSize`. Each range's offset is accumulated from the lengths already emitted, so the
  ranges are contiguous and non-overlapping by construction and cover the declared length
  exactly.
-/

namespace Blob.Transfer.Plan

/-- One planned range. `offset` is the zero-based byte offset of the range's first input byte,
and `length` is the number of input bytes the range carries. -/
structure Range where
  offset : Nat
  length : Nat
deriving Repr, BEq, DecidableEq

/-- A complete split of a declared input length. `chunkSize` is the size used for every range
except the final one, and `ranges` is in ascending offset order and covers `inputLength`
exactly. -/
structure RangePlan where
  inputLength : Nat
  chunkSize : Nat
  ranges : Array Range
deriving Repr, BEq, DecidableEq

/-- Why a declared input length and chunk size cannot be planned. Each case names the limit the
request would violate. -/
inductive PlanError where
  /-- A chunk size of zero cannot make progress. -/
  | chunkSizeZero
deriving Repr, BEq, DecidableEq

/-- Build the ranges from a remaining count, the next input offset, and the ranges emitted
already. The offset is accumulated from the lengths already emitted, so adjacent ranges are
contiguous by construction. -/
def buildRanges (inputLength chunkSize : Nat) :
    Nat → Nat → Array Range → Array Range
  | 0, _, ranges => ranges
  | count + 1, offset, ranges =>
      let length := min chunkSize (inputLength - offset)
      buildRanges inputLength chunkSize count (offset + length)
        (ranges.push { offset, length })

/-- Split `inputLength` bytes into ranges whose non-final size is `chunkSize`.

The result is contiguous, non-overlapping, and covers the declared input exactly. A zero chunk
size is refused as `.chunkSizeZero` regardless of the input length; a zero input length with a
positive chunk size succeeds with no ranges. Every range except the final one has length
`chunkSize`, and the final range carries the remaining bytes, which are positive and at most
`chunkSize`. -/
def planRanges (inputLength chunkSize : Nat) : Except PlanError RangePlan := do
  if chunkSize == 0 then
    throw .chunkSizeZero
  let count := (inputLength + chunkSize - 1) / chunkSize
  pure
    { inputLength
      chunkSize
      ranges := buildRanges inputLength chunkSize count 0 #[] }

end Blob.Transfer.Plan
