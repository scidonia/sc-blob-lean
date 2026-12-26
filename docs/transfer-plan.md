# Range transfer planning and shared transfer types

`Blob.Transfer` is the runtime-free surface that plans a declared byte length into ranges and
defines the shared download and upload options, results, and typed failures used by the transfer
modes. A downstream caller imports it directly:

```lean
import Blob.Transfer
```

`Blob.Transfer` imports `Blob.Transfer.Plan`, so the same import exposes both the shared types
(`Blob.Transfer.*`) and the range-plan values and functions (`Blob.Transfer.Plan.*`). The root
`Blob` barrel does not re-export the module, so a transfer consumer names `Blob.Transfer`
explicitly.

## Runtime-neutral boundary

`Blob/Transfer.lean` imports only `Blob.Transfer.Plan`, `Blob.S3.Object`, and `Blob.Transport`.
`Blob/Transfer/Plan.lean` imports no module beyond the Lean prelude. Neither file imports
`Std.Async`, `LeanIn`, or an adapter package (`BlobTransport*`, `TransportStd`,
`TransportLeanin`), and neither defines a transport, socket, clock, file, process, or provider
call. The values are pure data; a transfer implementation consumes them and supplies its effects
itself. `UploadPlanError` mirrors the S3 multipart plan limits and `PartFailure` carries the
planned part identity and range without importing `Blob.S3.Multipart` into `Blob.Transfer`.

`Blob.Transfer.Plan` holds the range planning values and functions:

- `Range`: one planned range, with `offset : Nat` (the zero-based byte offset of the range's first
  input byte) and `length : Nat` (the number of input bytes the range carries).
- `RangePlan`: a complete split of a declared input length, with `inputLength : Nat`,
  `chunkSize : Nat`, and `ranges : Array Range` in ascending offset order.
- `PlanError`: why the declared length and chunk size cannot be planned; its one constructor is
  `chunkSizeZero`.
- `buildRanges (inputLength chunkSize : Nat) : Nat → Nat → Array Range → Array Range`: builds the
  ranges from a remaining count, the next input offset, and the ranges emitted already. The
  offset is accumulated from the lengths already emitted, so adjacent ranges are contiguous by
  construction.
- `planRanges (inputLength chunkSize : Nat) : Except PlanError RangePlan`: the pure plan entry
  point.

`Range` and `RangePlan` derive `Repr`, `BEq`, and `DecidableEq`; `PlanError` derives the same
three.

## Planning algorithm and edge cases

`planRanges` is total on `Nat × Nat` and returns a typed error or a range plan; it reads and
allocates no payload, building only the `Range` records.

- A `chunkSize` of zero is refused as `.error .chunkSizeZero`, regardless of `inputLength`,
  because zero cannot make progress.
- An `inputLength` of zero with a positive `chunkSize` succeeds with
  `ranges = #[]` (an empty plan, not a refusal and not a one-element zero-length range), because
  zero bytes need no range requests.
- A positive `inputLength` uses ceiling division
  `(inputLength + chunkSize - 1) / chunkSize` for the range count. Every range except the final
  one has length exactly `chunkSize`; the final range carries the remaining bytes, which are
  positive and at most `chunkSize`. Each range's offset is accumulated from the lengths already
  emitted, so the ranges are contiguous and non-overlapping and cover the declared length
  exactly.

For example, `planRanges 11 4` returns `.ok` with `inputLength = 11`, `chunkSize = 4`, and
ranges `{offset := 0, length := 4}`, `{offset := 4, length := 4}`, and
`{offset := 8, length := 3}`. `planRanges 0 4` returns `.ok` with an empty `ranges` array, and
`planRanges 11 0` returns `.error .chunkSizeZero`.

## Shared options, results, and failures

All names below are entries of `Blob.Transfer`.

### Options

| Type | Field | Default | Meaning |
| --- | --- | --- | --- |
| `DownloadOptions` | `chunkSize : Nat` | `8388608` (`8 * 1024 * 1024`) | Byte length of each planned range, passed to `planRanges`; zero is refused there as `.plan .chunkSizeZero`. |
| `DownloadOptions` | `concurrency : Nat` | `4` | Maximum number of ranges in flight; must be positive. |
| `DownloadOptions` | `temporarySuffix : String` | `".part"` | Suffix appended to the destination path of the temporary file renamed on commit; must be non-empty. |
| `UploadOptions` | `partSize : Nat` | `8388608` (`8 * 1024 * 1024`) | Byte length of each multipart part; must be positive. |
| `UploadOptions` | `concurrency : Nat` | `4` | Maximum number of parts in flight; must be positive. |
| `UploadOptions` | `maxAttempts : Nat` | `3` | Total attempts per part including the first; must be positive. |
| `UploadOptions` | `multipartThreshold : Nat` | `67108864` (`64 * 1024 * 1024`) | Input byte length at or below which a single streaming PUT may be used; a longer input uses a multipart plan, and zero selects multipart for every positive input length. |

`DownloadOptions` and `UploadOptions` derive `Repr`, `BEq`, and `DecidableEq`.

Each option type has a validation helper returning `Except Failure Unit`:

- `DownloadOptions.validate` refuses zero `concurrency` as
  `.error (.options "concurrency must be positive")`, then an empty `temporarySuffix` as
  `.error (.options "temporarySuffix must be non-empty")`, in that field order. It does not
  refuse `chunkSize`; a zero chunk size is refused by `planRanges` as `.plan .chunkSizeZero`.
- `UploadOptions.validate` refuses a zero `partSize`, zero `concurrency`, and zero `maxAttempts`,
  in that field order, as `.error (.options "partSize must be positive")`,
  `.error (.options "concurrency must be positive")`, and
  `.error (.options "maxAttempts must be positive")`. `multipartThreshold` is not refused.

A valid option value returns `.ok ()`. Each refusal is a typed `.options` failure naming the
field, never a silently corrected value.

### Results

| Type | Field | Default | Meaning |
| --- | --- | --- | --- |
| `DownloadResult` | `bytesWritten : Nat` | required | Bytes written by the completed download. |
| `DownloadResult` | `rangeCount : Nat` | required | Number of completed ranges. |
| `DownloadResult` | `etag : Option String` | `none` | Optional provider ETag. |
| `UploadResult` | `bytesRead : Nat` | required | Bytes read by the completed upload. |
| `UploadResult` | `partCount : Nat` | required | Number of requests or parts that carried bytes (one for a single PUT). |
| `UploadResult` | `etag : Option String` | `none` | Optional provider ETag. |

Both result types derive `Repr`, `BEq`, and `DecidableEq`.

### Failures

`UploadPlanError` is an inductive type naming why a multipart upload plan was refused; it
derives `Repr`, `BEq`, and `DecidableEq`. It mirrors all six `Blob.S3.Multipart.PlanError` cases
one-to-one without flattening them into an options detail:

- `emptyInput` — a multipart upload must carry at least one input byte.
- `partSizeZero` — a part size of zero cannot make progress.
- `partSizeTooSmall (partSize : Nat)` — a multi-part plan would need a non-final part below the
  5 MiB minimum.
- `partTooLarge (largestPartSize : Nat)` — a part would exceed the 5 GiB per-part maximum.
- `inputTooLarge (inputLength : Nat)` — the declared input exceeds the 5 TiB object maximum.
- `tooManyParts (count : Nat)` — the split would need more than 10,000 parts.

`Failure` is an inductive type whose constructors name the phase that refused or stopped an
operation; it derives `Repr`:

- `plan (error : Blob.Transfer.Plan.PlanError)` — the declared length and chunk size could not
  be planned.
- `uploadPlan (error : UploadPlanError)` — the multipart upload plan was refused with its typed
  plan error.
- `options (detail : String)` — the options were refused, naming the field.
- `io (detail : String)` — a local I/O operation failed.
- `transport (cause : Blob.TransportError)` — the carrier did not complete the exchange.
- `object (cause : Blob.S3.Object.Failure)` — an object operation failed with its own typed
  failure.
- `part (cause : PartFailure)` — a multipart part failed with its identity, range, and
  underlying cause.
- `cancelled` — the caller cancelled the transfer.

`PartFailure` is a structure scoping a failure to one planned multipart part; it derives `Repr`:

- `partNumber : Nat` — the one-based part number carried by the upload request.
- `offset : Nat` — the zero-based byte offset of the part's first input byte.
- `length : Nat` — the number of input bytes the part carries.
- `failure : Failure` — the underlying failure that stopped the part, which may itself be
  `.io`, `.cancelled`, `.transport`, `.object`, or another `Failure` case.

`RangeFailure` is a structure scoping a failure to one range of a plan; it derives `Repr`:

- `index : Nat` — the zero-based position of the range in the plan.
- `range : Blob.Transfer.Plan.Range` — the exact range record.
- `failure : Failure` — the failure that stopped it.

## Kernel-checked plan invariants

`Blob/Proof/Transfer.lean` proves the plan promises as kernel-checked Lean theorems in
`namespace Blob.Proof.Transfer`, under the repository's allowed axiom set
`{propext, Classical.choice, Quot.sound}`; `sorry` and `native_decide` are not used.

Three predicates define the partition (all over `List Blob.Transfer.Plan.Range`):

- `CoversFrom (inputLength offset : Nat)` walks the list from `offset`: an empty list covers
  exactly when `offset = inputLength`, and each range starts at the current offset, is nonempty,
  and advances the offset by its length.
- `OrderedDisjoint` states that no later range starts before an earlier range ends:
  `range.offset + range.length ≤ later.offset` for every later range, recursively.
- `BoundedRangeSizes (chunkSize : Nat)` states that every non-final range has length exactly
  `chunkSize`, and a final range is positive and at most `chunkSize` (an empty list is
  trivially bounded).

The audited theorem is:

```lean
theorem planRanges_success_is_partition
    (inputLength chunkSize : Nat)
    (plan : Blob.Transfer.Plan.RangePlan)
    (hPlan : Blob.Transfer.Plan.planRanges inputLength chunkSize = .ok plan) :
    plan.inputLength = inputLength ∧
      plan.chunkSize = chunkSize ∧
      plan.ranges.size = (inputLength + chunkSize - 1) / chunkSize ∧
      CoversFrom inputLength 0 plan.ranges.toList ∧
      OrderedDisjoint plan.ranges.toList ∧
      BoundedRangeSizes chunkSize plan.ranges.toList
```

The module also carries a concrete `example` for `inputLength = 11`, `chunkSize = 4` whose
conclusion follows from the theorem. Internal helper lemmas are `private` and are not part of
the public surface.

## Checks

Run the suite from the repository root:

```bash
nix develop path:$PWD -c tests/transfer-plan/run.sh
```

The script rebuilds `Blob`, then runs each standalone Lean check (`TP1.lean`–`TP5.lean` and
`TypesCheck.lean`) with `lake env lean --run`, runs the axiom audit, and runs the runtime-free
import detector. Each check prints one `PASS` or `FAIL` line and exits nonzero on a mismatch; the
script continues past individual failures and exits nonzero if any failed. A passing run ends
with `PASS transfer-plan suite`.

The suite covers:

- `TP1`–`TP3`: `planRanges` range splitting, the zero-chunk refusal, and the empty plan for zero
  input length.
- `TP4`–`TP5`: download and upload option defaults and validation refusals.
- `TypesCheck`: structural construction of every new type, every `Failure` constructor, field
  reads, `Repr`, `BEq`, and `DecidableEq` derivations, and defaults.
- `AxiomAudit`: the transitive axiom audit of `Blob.Proof.Transfer.planRanges_success_is_partition`
  via `Lean.collectAxioms`; every audited declaration must be a theorem with no `sorryAx` and
  axioms within `{propext, Classical.choice, Quot.sound}`. Its passing theorem line is
  `PASS Blob.Proof.Transfer.planRanges_success_is_partition: axioms [propext, Classical.choice, Quot.sound]`.
- The runtime-free import detector: `Blob/Transfer.lean` and `Blob/Transfer/Plan.lean` must
  import no `Std.Async`, `LeanIn`, `BlobTransport`, `TransportStd`, or `TransportLeanin` module,
  with an affirmative control (`import LeanIn`) proved detected by the same grep before the two
  files are reported clean.

The axiom audit can also be run directly:

```bash
nix develop path:$PWD -c lake env lean tests/transfer-plan/AxiomAudit.lean
```

The repository gate (`tests/gate/run.sh`) does not include the transfer-plan suite.
