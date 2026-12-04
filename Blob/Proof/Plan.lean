/-
  Multipart invariants: the pure completion ordering and the bounded contiguous partition
  produced by a successful plan.

  `orderedParts` returns every supplied `(partNumber, etag)` pair exactly once in nondecreasing
  part-number order. The plan predicates state contiguous coverage, consecutive part numbering,
  and the per-part size bounds of a successful `plan`.
-/
import Blob.S3.Multipart
import Init.Data.List.Sort

namespace Blob.Proof.Plan

/-- The completion ordering keeps every supplied pair exactly once and sorts it by
nondecreasing part number; pairs sharing a part number may appear in either order. -/
theorem orderedParts_sorted_and_permutation
    (parts : Array (Nat × String)) :
    (Blob.S3.Multipart.orderedParts parts).toList.Pairwise
        (fun left right => decide (left.1 ≤ right.1) = true) ∧
      (Blob.S3.Multipart.orderedParts parts).toList.Perm parts.toList := by
  constructor
  · have hpair := List.pairwise_mergeSort
        (le := fun left right : Nat × String => decide (left.1 ≤ right.1))
        (fun a b c hab hbc => by
          simp only [decide_eq_true_eq] at hab hbc ⊢
          exact Nat.le_trans hab hbc)
        (fun a b => by
          simp only [Bool.or_eq_true, decide_eq_true_eq]
          exact Nat.le_total a.1 b.1)
        parts.toList
    simpa [Blob.S3.Multipart.orderedParts] using hpair
  · simpa [Blob.S3.Multipart.orderedParts] using
      (List.mergeSort_perm parts.toList
        (fun left right : Nat × String => decide (left.1 ≤ right.1)))

/-- The distinct-part-number completion input sorts to the ascending pair order. -/
example :
    (Blob.S3.Multipart.orderedParts #[(7, "etag7"), (2, "etag2"), (5, "etag5")]).toList =
      [(2, "etag2"), (5, "etag5"), (7, "etag7")] := by
  have h := orderedParts_sorted_and_permutation
    #[(7, "etag7"), (2, "etag2"), (5, "etag5")]
  have hperm : (Blob.S3.Multipart.orderedParts
      #[(7, "etag7"), (2, "etag2"), (5, "etag5")]).toList.Perm
      [(2, "etag2"), (5, "etag5"), (7, "etag7")] :=
    h.2.trans (by decide)
  have mem_eq : ∀ (l : List (Nat × String)) (hnd : (l.map Prod.fst).Nodup)
      {a b : Nat × String}, a ∈ l → b ∈ l → a.1 = b.1 → a = b := by
    intro l hnd a b ha hb hfst
    obtain ⟨i, hi, rfl⟩ := List.getElem_of_mem ha
    obtain ⟨j, hj, rfl⟩ := List.getElem_of_mem hb
    have hget : (l.map Prod.fst)[i]'(by simpa using hi) =
        (l.map Prod.fst)[j]'(by simpa using hj) := by
      simpa using hfst
    have hij : i = j :=
      (List.Nodup.getElem_inj hnd (xs := l.map Prod.fst)).mp hget
    subst hij
    rfl
  have sorted_perm_eq : ∀ (l s : List (Nat × String)),
      l.Pairwise (fun a b => a.1 ≤ b.1) →
        s.Pairwise (fun a b => a.1 ≤ b.1) →
          l.Perm s → (l.map Prod.fst).Nodup → l = s := by
    intro l s hl hs hperm hnd
    refine List.Perm.eq_of_pairwise (le := fun a b => a.1 ≤ b.1) ?_ hl hs hperm
    intro a b ha hb hab hba
    exact mem_eq l hnd ha (hperm.mem_iff.mpr hb) (Nat.le_antisymm hab hba)
  exact sorted_perm_eq _ _
    (h.1.imp (fun {a b} hab => by simpa using hab)) (by decide) hperm
    (((h.2.map Prod.fst).nodup_iff).mpr (by decide))

/-- Equal part numbers keep both pairs and nondecreasing part numbers; the order of the two
`(2, _)` pairs is unspecified and is not asserted. -/
example :
    let ordered := (Blob.S3.Multipart.orderedParts
      #[(2, "etag2a"), (2, "etag2b"), (5, "etag5")]).toList
    ordered.Pairwise (fun left right => decide (left.1 ≤ right.1) = true) ∧
      ordered.Perm [(2, "etag2a"), (2, "etag2b"), (5, "etag5")] := by
  have h := orderedParts_sorted_and_permutation
    #[(2, "etag2a"), (2, "etag2b"), (5, "etag5")]
  refine ⟨h.1, ?_⟩
  exact h.2.trans (by decide)

/-- The parts cover the declared input contiguously from `offset`: each part begins exactly
where the previous one ended, every part is nonempty, and the walk ends at `inputLength`. -/
def CoversFrom (inputLength offset : Nat) :
    List Blob.S3.Multipart.PlannedPart → Prop
  | [] => offset = inputLength
  | part :: rest =>
      part.offset = offset ∧ part.length > 0 ∧
        CoversFrom inputLength (offset + part.length) rest

/-- The parts are numbered `expected`, `expected + 1`, ... in list order. -/
def ConsecutivePartNumbers (expected : Nat) :
    List Blob.S3.Multipart.PlannedPart → Prop
  | [] => True
  | part :: rest =>
      part.partNumber = expected ∧
        ConsecutivePartNumbers (expected + 1) rest

/-- A nonempty list of parts whose non-final parts are between the minimum and maximum part
size, and whose final part is positive and at most the maximum part size. -/
def BoundedPartSizes :
    List Blob.S3.Multipart.PlannedPart → Prop
  | [] => False
  | [last] =>
      last.length > 0 ∧
        last.length ≤ Blob.S3.Multipart.maximumPartSize
  | part :: next :: rest =>
      Blob.S3.Multipart.minimumPartSize ≤ part.length ∧
        part.length ≤ Blob.S3.Multipart.maximumPartSize ∧
        BoundedPartSizes (next :: rest)

/-- The ceiling-division part count needed by the builder proof: all but the last part are
shorter than the input, the count covers the input, and the count is one exactly when the input
fits in a single part. -/
theorem partCount_bounds
    (inputLength partSize : Nat)
    (hInputPos : 0 < inputLength)
    (hPartSizePos : 0 < partSize) :
    let count := (inputLength + partSize - 1) / partSize
    (count - 1) * partSize < inputLength ∧
      inputLength ≤ count * partSize ∧
      (count = 1 ↔ inputLength ≤ partSize) := by
  let c := (inputLength + partSize - 1) / partSize
  have hc : c = (inputLength + partSize - 1) / partSize := rfl
  change (c - 1) * partSize < inputLength ∧
    inputLength ≤ c * partSize ∧
    (c = 1 ↔ inputLength ≤ partSize)
  have hdiv : partSize * c + (inputLength + partSize - 1) % partSize
      = inputLength + partSize - 1 := by
    rw [hc]
    exact Nat.div_add_mod _ _
  have hmodlt := Nat.mod_lt (inputLength + partSize - 1) hPartSizePos
  have hkle : partSize * c ≤ inputLength + partSize - 1 := by
    rw [← hdiv]
    exact Nat.le_add_right _ _
  have hupper : inputLength + partSize - 1 < partSize * c + partSize := by
    have h := Nat.add_lt_add_left hmodlt (partSize * c)
    simpa only [hdiv] using h
  have hB : inputLength ≤ c * partSize := by
    rw [Nat.mul_comm c partSize]
    apply Nat.le_of_not_lt
    intro hlt
    have hstep : partSize * c + partSize < inputLength + partSize :=
      Nat.add_lt_add_right hlt partSize
    have hnk : inputLength + partSize = (inputLength + partSize - 1) + 1 := by omega
    have hle : partSize * c + partSize ≤ inputLength + partSize - 1 := by
      rw [hnk] at hstep
      exact Nat.le_of_lt_succ hstep
    exact absurd hle (Nat.not_le_of_gt hupper)
  have hA : (c - 1) * partSize < inputLength := by
    have hsub : c * partSize - partSize ≤ (inputLength + partSize - 1) - partSize := by
      rw [Nat.mul_comm c partSize]
      exact Nat.sub_le_sub_right hkle partSize
    have h2 : (inputLength + partSize - 1) - partSize = inputLength - 1 := by omega
    have h3 : (c - 1) * partSize = c * partSize - partSize := by
      simp only [Nat.sub_mul, Nat.one_mul]
    rw [h3]
    rw [h2] at hsub
    exact Nat.lt_of_le_of_lt hsub (Nat.sub_one_lt (by omega))
  have hC : (c = 1 ↔ inputLength ≤ partSize) := by
    constructor
    · intro hc1
      have h := hB
      rw [hc1] at h
      simpa using h
    · intro hnk
      have hle1 : c ≤ 1 := by
        rw [hc]
        exact (Nat.div_le_iff_le_mul hPartSizePos).mpr (by omega)
      have hge1 : 1 ≤ c := by
        rw [hc]
        exact (Nat.one_le_div_iff hPartSizePos).mpr (by omega)
      exact Nat.le_antisymm hle1 hge1
  exact ⟨hA, hB, hC⟩

/-- The planned multi-part witness: a `2 * minimumPartSize + 17` input selects three parts and
satisfies the count bounds. -/
example :
    (let count := (2 * Blob.S3.Multipart.minimumPartSize + 17 +
        Blob.S3.Multipart.minimumPartSize - 1) / Blob.S3.Multipart.minimumPartSize
     count = 3 ∧
       (count - 1) * Blob.S3.Multipart.minimumPartSize <
         2 * Blob.S3.Multipart.minimumPartSize + 17 ∧
       2 * Blob.S3.Multipart.minimumPartSize + 17 ≤
         count * Blob.S3.Multipart.minimumPartSize ∧
       (count = 1 ↔
         2 * Blob.S3.Multipart.minimumPartSize + 17 ≤
           Blob.S3.Multipart.minimumPartSize)) := by
  exact ⟨by decide, partCount_bounds _ _ (by decide) (by decide)⟩

/-- The planned single-part witness: a `17`-byte input selects one part and satisfies the count
bounds. -/
example :
    (let count := (17 + Blob.S3.Multipart.minimumPartSize - 1) /
        Blob.S3.Multipart.minimumPartSize
     count = 1 ∧
       (count - 1) * Blob.S3.Multipart.minimumPartSize < 17 ∧
       17 ≤ count * Blob.S3.Multipart.minimumPartSize ∧
       (count = 1 ↔ 17 ≤ Blob.S3.Multipart.minimumPartSize)) := by
  exact ⟨by decide, partCount_bounds _ _ (by decide) (by decide)⟩

/-- The public builder emits the supplied count of parts, numbered consecutively from one,
covering the input contiguously, and sized within the provider's per-part limits, under the
arithmetic preconditions that make the selected size and count admissible. -/
theorem buildParts_from_empty_has_partition
    (inputLength partSize count : Nat)
    (hInputPos : 0 < inputLength)
    (hPartSizePos : 0 < partSize)
    (hLargestPartMax :
      min partSize inputLength ≤ Blob.S3.Multipart.maximumPartSize)
    (hNonFinalMin :
      count = 1 ∨ Blob.S3.Multipart.minimumPartSize ≤ partSize)
    (hBeforeLast : (count - 1) * partSize < inputLength)
    (hCoveredByCount : inputLength ≤ count * partSize) :
    let parts := Blob.S3.Multipart.buildParts inputLength partSize
      count 1 0 #[]
    parts.size = count ∧
      ConsecutivePartNumbers 1 parts.toList ∧
      CoversFrom inputLength 0 parts.toList ∧
      BoundedPartSizes parts.toList := by
  have hCountPos : 0 < count := by
    rcases Nat.eq_zero_or_pos count with hc | hc
    · subst count
      simp at hCoveredByCount
      omega
    · exact hc
  have main : ∀ count : Nat,
      (1 ≤ count →
       ∀ (partNumber offset : Nat) (parts : Array Blob.S3.Multipart.PlannedPart),
         (count = 1 ∨ Blob.S3.Multipart.minimumPartSize ≤ partSize) →
         (count - 1) * partSize + offset < inputLength →
         inputLength ≤ count * partSize + offset →
         (Blob.S3.Multipart.buildParts inputLength partSize count partNumber offset parts).size
             = parts.size + count ∧
         (Blob.S3.Multipart.buildParts inputLength partSize count partNumber offset parts).toList
             = parts.toList ++
               (Blob.S3.Multipart.buildParts inputLength partSize count partNumber offset #[]).toList ∧
         ConsecutivePartNumbers partNumber
             (Blob.S3.Multipart.buildParts inputLength partSize count partNumber offset #[]).toList ∧
         CoversFrom inputLength offset
             (Blob.S3.Multipart.buildParts inputLength partSize count partNumber offset #[]).toList ∧
         BoundedPartSizes
             (Blob.S3.Multipart.buildParts inputLength partSize count partNumber offset #[]).toList) := by
    intro count
    induction count with
    | zero =>
      intro hpos
      omega
    | succ n ih =>
      intro _hpos partNumber offset parts hcountmin hinv hcov
      rcases n with _ | k
      · -- The last part: one remaining part from `offset`.
        have hinv0 : offset < inputLength := by simpa using hinv
        have hcov0 : inputLength ≤ partSize + offset := by simpa using hcov
        have hoffle : offset ≤ inputLength := by omega
        have hremle : inputLength - offset ≤ partSize := by omega
        let length := min partSize (inputLength - offset)
        have hlen : length = inputLength - offset := Nat.min_eq_right hremle
        let part : Blob.S3.Multipart.PlannedPart :=
          { partNumber := partNumber, offset := offset, length := length }
        have hlenPos : 0 < length := by
          rw [hlen]
          exact Nat.sub_pos_of_lt hinv0
        have hlenMax : length ≤ Blob.S3.Multipart.maximumPartSize := by
          have h1 : length ≤ partSize := Nat.min_le_left _ _
          have h2 : length ≤ inputLength := by
            rw [hlen]
            exact Nat.sub_le _ _
          exact Nat.le_trans (Nat.le_min_of_le_of_le h1 h2) hLargestPartMax
        have hbuildAll :
            Blob.S3.Multipart.buildParts inputLength partSize 1 partNumber offset parts
              = parts.push part := by
          rfl
        have hbuildFresh :
            Blob.S3.Multipart.buildParts inputLength partSize 1 partNumber offset #[]
              = #[part] := by
          rfl
        refine ⟨?_, ?_, ?_, ?_, ?_⟩
        · rw [hbuildAll]
          simp
        · rw [hbuildAll, hbuildFresh, Array.toList_push]
        · rw [hbuildFresh]
          exact ⟨rfl, trivial⟩
        · rw [hbuildFresh]
          refine ⟨rfl, hlenPos, ?_⟩
          show offset + length = inputLength
          rw [hlen]
          exact Nat.add_sub_of_le hoffle
        · rw [hbuildFresh]
          exact ⟨hlenPos, hlenMax⟩
      · -- At least two parts: the head is a full `partSize` part.
        have hinv' : (k + 1) * partSize + offset < inputLength := by simpa using hinv
        have hcov' : inputLength ≤ (k + 2) * partSize + offset := by simpa using hcov
        have hpos' : 1 ≤ k + 1 := Nat.succ_le_succ (Nat.zero_le k)
        have hmul1 : (k + 2) * partSize = (k + 1) * partSize + partSize := by
          rw [show k + 2 = (k + 1) + 1 from rfl, Nat.add_mul, Nat.one_mul]
        have hmul2 : (k + 1) * partSize = k * partSize + partSize := by
          rw [Nat.add_mul, Nat.one_mul]
        have hMinLe : Blob.S3.Multipart.minimumPartSize ≤ partSize := by
          rcases hcountmin with hc | hle
          · omega
          · exact hle
        have hCountMinTail : (k + 1) = 1 ∨ Blob.S3.Multipart.minimumPartSize ≤ partSize :=
          Or.inr hMinLe
        have hPartLeInput : partSize ≤ inputLength := by
          have hle : partSize ≤ (k + 1) * partSize := by
            rw [hmul2]
            omega
          omega
        have hPartLeMax : partSize ≤ Blob.S3.Multipart.maximumPartSize := by
          have hmin : min partSize inputLength = partSize := Nat.min_eq_left hPartLeInput
          rw [hmin] at hLargestPartMax
          exact hLargestPartMax
        let length := min partSize (inputLength - offset)
        have hlen : length = partSize := by
          apply Nat.min_eq_left
          have h := hinv'
          rw [hmul2] at h
          omega
        let part : Blob.S3.Multipart.PlannedPart :=
          { partNumber := partNumber, offset := offset, length := length }
        have hlenPos : 0 < length := by
          rw [hlen]
          exact hPartSizePos
        have hLenMin : Blob.S3.Multipart.minimumPartSize ≤ length := by
          rw [hlen]
          exact hMinLe
        have hLenMax : length ≤ Blob.S3.Multipart.maximumPartSize := by
          rw [hlen]
          exact hPartLeMax
        have hInvTail : ((k + 1) - 1) * partSize + (offset + length) < inputLength := by
          have hk : (k + 1) - 1 = k := by omega
          rw [hk, hlen]
          have h := hinv'
          rw [hmul2] at h
          omega
        have hCovTail : inputLength ≤ (k + 1) * partSize + (offset + length) := by
          rw [hlen]
          have h := hcov'
          rw [hmul1] at h
          omega
        have hstepAll :
            Blob.S3.Multipart.buildParts inputLength partSize (k + 2) partNumber offset parts
              = Blob.S3.Multipart.buildParts inputLength partSize (k + 1)
                  (partNumber + 1) (offset + length) (parts.push part) := by
          rfl
        have hstepFresh :
            Blob.S3.Multipart.buildParts inputLength partSize (k + 2) partNumber offset #[]
              = Blob.S3.Multipart.buildParts inputLength partSize (k + 1)
                  (partNumber + 1) (offset + length) #[part] := by
          rfl
        obtain ⟨hSizeAll, hToListAll, _, _, _⟩ :=
          ih hpos' (partNumber + 1) (offset + length) (parts.push part)
            hCountMinTail hInvTail hCovTail
        obtain ⟨_, hToListFresh, hConsecTail, hCoversTail, hBoundedTail⟩ :=
          ih hpos' (partNumber + 1) (offset + length) #[part]
            hCountMinTail hInvTail hCovTail
        have hFreshList :
            (Blob.S3.Multipart.buildParts inputLength partSize (k + 1)
                (partNumber + 1) (offset + length) #[part]).toList
              = part :: (Blob.S3.Multipart.buildParts inputLength partSize (k + 1)
                (partNumber + 1) (offset + length) #[]).toList := by
          rw [hToListFresh]
          simp
        rw [hstepAll, hstepFresh]
        refine ⟨?_, ?_, ?_, ?_, ?_⟩
        · rw [hSizeAll, Array.size_push]
          omega
        · rw [hToListAll, hToListFresh, Array.toList_push]
          rw [List.append_assoc]
        · rw [hFreshList]
          exact ⟨rfl, hConsecTail⟩
        · rw [hFreshList]
          exact ⟨rfl, hlenPos, hCoversTail⟩
        · rw [hFreshList]
          cases htail : (Blob.S3.Multipart.buildParts inputLength partSize (k + 1)
              (partNumber + 1) (offset + length) #[]).toList with
          | nil => exact ⟨hlenPos, hLenMax⟩
          | cons next rest =>
              exact ⟨hLenMin, hLenMax, by simpa [htail] using hBoundedTail⟩
  obtain ⟨hsize, _, hcons, hcov, hbnd⟩ :=
    main count hCountPos 1 0 #[] hNonFinalMin
      (by simpa using hBeforeLast) (by simpa using hCoveredByCount)
  exact ⟨by simpa using hsize, hcons, hcov, hbnd⟩

/-- The planned multi-part builder witness: a `2 * minimumPartSize + 17` input at the minimum
part size emits three parts of sizes `s, s, 17` at offsets `0, s, 2s`. -/
example :
    let inputLength := 2 * Blob.S3.Multipart.minimumPartSize + 17
    let partSize := Blob.S3.Multipart.minimumPartSize
    let parts := Blob.S3.Multipart.buildParts inputLength partSize 3 1 0 #[]
    parts.toList =
        [{ partNumber := 1, offset := 0, length := partSize },
         { partNumber := 2, offset := partSize, length := partSize },
         { partNumber := 3, offset := 2 * partSize, length := 17 }] ∧
      parts.size = 3 ∧
      ConsecutivePartNumbers 1 parts.toList ∧
      CoversFrom inputLength 0 parts.toList ∧
      BoundedPartSizes parts.toList := by
  dsimp only
  have h := buildParts_from_empty_has_partition
    (2 * Blob.S3.Multipart.minimumPartSize + 17)
    Blob.S3.Multipart.minimumPartSize 3
    (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
  dsimp only at h
  exact ⟨by decide, h⟩

/-- A successful production plan covers the declared input exactly, numbers its parts
consecutively from one, and each part's length is within the provider's per-part limits, the
positive final part excepted from the minimum. -/
theorem plan_success_is_bounded_partition
    (inputLength partSize : Nat) (planned : Blob.S3.Multipart.Plan)
    (hPlan : Blob.S3.Multipart.plan inputLength partSize = .ok planned) :
    planned.inputLength = inputLength ∧
      planned.partSize = partSize ∧
      inputLength ≤ Blob.S3.Multipart.maximumObjectSize ∧
      planned.parts.size ≤ Blob.S3.Multipart.maximumPartCount ∧
      ConsecutivePartNumbers 1 planned.parts.toList ∧
      CoversFrom inputLength 0 planned.parts.toList ∧
      BoundedPartSizes planned.parts.toList := by
  have hInputNe : inputLength ≠ 0 := by
    rintro rfl
    simp [Blob.S3.Multipart.plan] at hPlan
    cases hPlan
  have hPartSizeNe : partSize ≠ 0 := by
    intro hp
    subst hp
    simp [Blob.S3.Multipart.plan, hInputNe] at hPlan
    cases hPlan
  have hInputPos : 0 < inputLength := Nat.pos_of_ne_zero hInputNe
  have hPartSizePos : 0 < partSize := Nat.pos_of_ne_zero hPartSizeNe
  have hObjLe : inputLength ≤ Blob.S3.Multipart.maximumObjectSize := by
    by_cases h : inputLength ≤ Blob.S3.Multipart.maximumObjectSize
    · exact h
    · have hgt : inputLength > Blob.S3.Multipart.maximumObjectSize := Nat.lt_of_not_le h
      simp [Blob.S3.Multipart.plan, hInputNe, hPartSizeNe, hgt] at hPlan
      cases hPlan
  have hObjNotLt : ¬ Blob.S3.Multipart.maximumObjectSize < inputLength := Nat.not_lt.mpr hObjLe
  have hPartAlt : inputLength ≤ partSize ∨ Blob.S3.Multipart.minimumPartSize ≤ partSize := by
    by_cases hle : inputLength ≤ partSize
    · exact Or.inl hle
    · right
      by_cases hmin : Blob.S3.Multipart.minimumPartSize ≤ partSize
      · exact hmin
      · have hlt : partSize < inputLength := Nat.lt_of_not_le hle
        have hsmall : partSize < Blob.S3.Multipart.minimumPartSize := Nat.lt_of_not_le hmin
        simp [Blob.S3.Multipart.plan, hInputNe, hPartSizeNe, hObjNotLt, hlt, hsmall] at hPlan
        cases hPlan
  have hLargestMax : min partSize inputLength ≤ Blob.S3.Multipart.maximumPartSize := by
    by_cases h : min partSize inputLength ≤ Blob.S3.Multipart.maximumPartSize
    · exact h
    · have hgt : Blob.S3.Multipart.maximumPartSize < min partSize inputLength := Nat.lt_of_not_le h
      by_cases hle : inputLength ≤ partSize
      · have hnotlt : ¬ partSize < inputLength := Nat.not_lt.mpr hle
        simp [Blob.S3.Multipart.plan, hInputNe, hPartSizeNe, hObjNotLt, hnotlt, hgt] at hPlan
        cases hPlan
      · have hlt : partSize < inputLength := Nat.lt_of_not_le hle
        have hmin : Blob.S3.Multipart.minimumPartSize ≤ partSize := by
          rcases hPartAlt with h1 | h1
          · omega
          · exact h1
        have hnotsmall : ¬ partSize < Blob.S3.Multipart.minimumPartSize := Nat.not_lt.mpr hmin
        simp [Blob.S3.Multipart.plan, hInputNe, hPartSizeNe, hObjNotLt, hlt, hnotsmall, hgt] at hPlan
        cases hPlan
  have hCountLe : (inputLength + partSize - 1) / partSize ≤ Blob.S3.Multipart.maximumPartCount := by
    by_cases h : (inputLength + partSize - 1) / partSize ≤ Blob.S3.Multipart.maximumPartCount
    · exact h
    · have hgt : Blob.S3.Multipart.maximumPartCount < (inputLength + partSize - 1) / partSize :=
        Nat.lt_of_not_le h
      have hnotLarge : ¬ Blob.S3.Multipart.maximumPartSize < min partSize inputLength :=
        Nat.not_lt.mpr hLargestMax
      by_cases hle : inputLength ≤ partSize
      · have hnotlt : ¬ partSize < inputLength := Nat.not_lt.mpr hle
        simp [Blob.S3.Multipart.plan, hInputNe, hPartSizeNe, hObjNotLt, hnotlt, hnotLarge, hgt] at hPlan
        cases hPlan
      · have hlt : partSize < inputLength := Nat.lt_of_not_le hle
        have hmin : Blob.S3.Multipart.minimumPartSize ≤ partSize := by
          rcases hPartAlt with h1 | h1
          · omega
          · exact h1
        have hnotsmall : ¬ partSize < Blob.S3.Multipart.minimumPartSize := Nat.not_lt.mpr hmin
        simp [Blob.S3.Multipart.plan, hInputNe, hPartSizeNe, hObjNotLt, hlt, hnotsmall, hnotLarge, hgt] at hPlan
        cases hPlan
  have hPlanned : planned = { inputLength := inputLength, partSize := partSize, parts := Blob.S3.Multipart.buildParts inputLength partSize ((inputLength + partSize - 1) / partSize) 1 0 #[] } := by
    have hnotLarge : ¬ Blob.S3.Multipart.maximumPartSize < min partSize inputLength :=
      Nat.not_lt.mpr hLargestMax
    have hnotMany : ¬ Blob.S3.Multipart.maximumPartCount < (inputLength + partSize - 1) / partSize :=
      Nat.not_lt.mpr hCountLe
    by_cases hle : inputLength ≤ partSize
    · have hnotlt : ¬ partSize < inputLength := Nat.not_lt.mpr hle
      simp [Blob.S3.Multipart.plan, hInputNe, hPartSizeNe, hObjNotLt, hnotlt, hnotLarge, hnotMany] at hPlan
      exact (Except.ok.inj hPlan).symm
    · have hlt : partSize < inputLength := Nat.lt_of_not_le hle
      have hmin : Blob.S3.Multipart.minimumPartSize ≤ partSize := by
        rcases hPartAlt with h1 | h1
        · omega
        · exact h1
      have hnotsmall : ¬ partSize < Blob.S3.Multipart.minimumPartSize := Nat.not_lt.mpr hmin
      simp [Blob.S3.Multipart.plan, hInputNe, hPartSizeNe, hObjNotLt, hlt, hnotsmall, hnotLarge, hnotMany] at hPlan
      exact (Except.ok.inj hPlan).symm
  subst hPlanned
  have hcount := partCount_bounds inputLength partSize hInputPos hPartSizePos
  dsimp only at hcount
  have hNonFinalMin : (inputLength + partSize - 1) / partSize = 1 ∨
      Blob.S3.Multipart.minimumPartSize ≤ partSize := by
    rcases hPartAlt with hle | hmin
    · left
      exact hcount.2.2.mpr hle
    · right
      exact hmin
  have hbuild := buildParts_from_empty_has_partition inputLength partSize
    ((inputLength + partSize - 1) / partSize) hInputPos hPartSizePos hLargestMax hNonFinalMin
    hcount.1 hcount.2.1
  dsimp only at hbuild
  refine ⟨rfl, rfl, hObjLe, ?_, hbuild.2.1, hbuild.2.2.1, hbuild.2.2.2⟩
  rw [hbuild.1]
  exact hCountLe

/-- The multi-part successful-plan witness: a `2 * minimumPartSize + 17` input at the minimum
part size succeeds and emits three parts of sizes `s, s, 17` at offsets `0, s, 2s`. -/
example :
    let inputLength := 2 * Blob.S3.Multipart.minimumPartSize + 17
    let partSize := Blob.S3.Multipart.minimumPartSize
    Blob.S3.Multipart.plan inputLength partSize =
        .ok { inputLength := inputLength, partSize := partSize, parts := Blob.S3.Multipart.buildParts inputLength partSize 3 1 0 #[] } ∧
      (Blob.S3.Multipart.buildParts inputLength partSize 3 1 0 #[]).toList =
        [{ partNumber := 1, offset := 0, length := partSize },
         { partNumber := 2, offset := partSize, length := partSize },
         { partNumber := 3, offset := 2 * partSize, length := 17 }] := by
  dsimp only
  exact ⟨by rfl, by decide⟩

/-- The single-part successful-plan witness: a `17`-byte input at the minimum part size
succeeds with one `17`-byte part, below the minimum, as the final-part exception. -/
example :
    let inputLength := 17
    let partSize := Blob.S3.Multipart.minimumPartSize
    Blob.S3.Multipart.plan inputLength partSize =
        .ok { inputLength := inputLength, partSize := partSize, parts := Blob.S3.Multipart.buildParts inputLength partSize 1 1 0 #[] } ∧
      (Blob.S3.Multipart.buildParts inputLength partSize 1 1 0 #[]).toList =
        [{ partNumber := 1, offset := 0, length := 17 }] ∧
      17 < Blob.S3.Multipart.minimumPartSize := by
  dsimp only
  exact ⟨by rfl, by decide, by decide⟩

end Blob.Proof.Plan
