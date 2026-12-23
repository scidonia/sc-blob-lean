/-
  Transfer-plan invariants: the contiguous, ordered, bounded partition produced by a successful
  range plan.

  The predicates state what a range plan promises a transfer: `CoversFrom` walks the ranges from
  an offset to the declared input length, each range positive and beginning where the previous
  one ended, so the walk covers the input exactly once; `OrderedDisjoint` states that no later
  range starts before an earlier range ends; and `BoundedRangeSizes` states that every
  non-final range has the selected chunk size and the final range is positive and at most that
  size. The theorem below connects those predicates to `planRanges`: a successful plan has the
  declared length and chunk size, the ceiling-division range count, and satisfies all three
  predicates.
-/
import Blob.Transfer
import Blob.Transfer.Plan

namespace Blob.Proof.Transfer

/-- The ranges cover the declared input contiguously from `offset`: each range begins exactly
where the previous one ended, every range is nonempty, and the walk ends at `inputLength`. -/
def CoversFrom (inputLength offset : Nat) :
    List Blob.Transfer.Plan.Range → Prop
  | [] => offset = inputLength
  | range :: rest =>
      range.offset = offset ∧ range.length > 0 ∧
        CoversFrom inputLength (offset + range.length) rest

/-- No later range starts before the end of an earlier range: every range is ordered after the
ones before it and disjoint from them. -/
def OrderedDisjoint : List Blob.Transfer.Plan.Range → Prop
  | [] => True
  | range :: rest =>
      (∀ later ∈ rest, range.offset + range.length ≤ later.offset) ∧
        OrderedDisjoint rest

/-- A list of ranges whose non-final ranges have exactly `chunkSize` bytes and whose final range
is positive and at most `chunkSize`. -/
def BoundedRangeSizes (chunkSize : Nat) :
    List Blob.Transfer.Plan.Range → Prop
  | [] => True
  | [last] =>
      last.length > 0 ∧ last.length ≤ chunkSize
  | range :: next :: rest =>
      range.length = chunkSize ∧
        BoundedRangeSizes chunkSize (next :: rest)

/-- Every range in a contiguous cover starts at or after the walk's starting offset. -/
private theorem coversFrom_ge (inputLength offset : Nat)
    (list : List Blob.Transfer.Plan.Range)
    (h : CoversFrom inputLength offset list) :
    ∀ range ∈ list, offset ≤ range.offset := by
  induction list generalizing offset with
  | nil =>
    intro range hmem
    cases hmem
  | cons head tail ih =>
    intro range hmem
    simp only [CoversFrom] at h
    obtain ⟨hoff, _hlen, htail⟩ := h
    rcases List.mem_cons.mp hmem with rfl | hmemTail
    · rw [hoff]
      exact Nat.le_refl _
    · have hge := ih (offset + head.length) htail range hmemTail
      omega

/-- Building into an accumulator yields the accumulator's ranges followed by the ranges a fresh
build would emit. -/
private theorem buildRanges_toList_append (inputLength chunkSize : Nat)
    (count offset : Nat) (ranges : Array Blob.Transfer.Plan.Range) :
    (Blob.Transfer.Plan.buildRanges inputLength chunkSize count offset
        ranges).toList =
      ranges.toList ++
        (Blob.Transfer.Plan.buildRanges inputLength chunkSize count offset
          #[]).toList := by
  induction count generalizing offset ranges with
  | zero => simp [Blob.Transfer.Plan.buildRanges]
  | succ n ih =>
    let length := min chunkSize (inputLength - offset)
    let range : Blob.Transfer.Plan.Range := { offset := offset, length := length }
    have hStepRanges :
        Blob.Transfer.Plan.buildRanges inputLength chunkSize (n + 1) offset ranges =
          Blob.Transfer.Plan.buildRanges inputLength chunkSize n (offset + length)
            (ranges.push range) := rfl
    have hStepEmpty :
        Blob.Transfer.Plan.buildRanges inputLength chunkSize (n + 1) offset #[] =
          Blob.Transfer.Plan.buildRanges inputLength chunkSize n (offset + length)
            (#[].push range) := rfl
    rw [hStepRanges, hStepEmpty]
    rw [ih (offset + length) (ranges.push range)]
    rw [ih (offset + length) (#[].push range)]
    simp [Array.toList_push, List.append_assoc]

/-- Building `count` ranges into an accumulator adds exactly `count` ranges to its size. -/
private theorem buildRanges_size (inputLength chunkSize count offset : Nat)
    (ranges : Array Blob.Transfer.Plan.Range) :
    (Blob.Transfer.Plan.buildRanges inputLength chunkSize count offset ranges).size =
      ranges.size + count := by
  induction count generalizing offset ranges with
  | zero => simp [Blob.Transfer.Plan.buildRanges]
  | succ n ih =>
    simp only [Blob.Transfer.Plan.buildRanges]
    rw [ih (offset + min chunkSize (inputLength - offset))
      (ranges.push { offset, length := min chunkSize (inputLength - offset) })]
    simp [Array.size_push]
    omega

/-- The ceiling-division range count of a positive input and positive chunk size: one less than
the count fits within the input, and the count covers it. -/
private theorem rangeCount_bounds (inputLength chunkSize : Nat)
    (hInput : 0 < inputLength) (hChunk : 0 < chunkSize) :
    let count := (inputLength + chunkSize - 1) / chunkSize
    (count - 1) * chunkSize < inputLength ∧
      inputLength ≤ count * chunkSize := by
  let c := (inputLength + chunkSize - 1) / chunkSize
  have hc : c = (inputLength + chunkSize - 1) / chunkSize := rfl
  change (c - 1) * chunkSize < inputLength ∧
    inputLength ≤ c * chunkSize
  have hdiv : chunkSize * c + (inputLength + chunkSize - 1) % chunkSize
      = inputLength + chunkSize - 1 := by
    rw [hc]
    exact Nat.div_add_mod _ _
  have hmodlt := Nat.mod_lt (inputLength + chunkSize - 1) hChunk
  have hkle : chunkSize * c ≤ inputLength + chunkSize - 1 := by
    rw [← hdiv]
    exact Nat.le_add_right _ _
  have hupper : inputLength + chunkSize - 1 < chunkSize * c + chunkSize := by
    have h := Nat.add_lt_add_left hmodlt (chunkSize * c)
    simpa only [hdiv] using h
  have hB : inputLength ≤ c * chunkSize := by
    rw [Nat.mul_comm c chunkSize]
    apply Nat.le_of_not_lt
    intro hlt
    have hstep : chunkSize * c + chunkSize < inputLength + chunkSize :=
      Nat.add_lt_add_right hlt chunkSize
    have hnk : inputLength + chunkSize = (inputLength + chunkSize - 1) + 1 := by omega
    have hle : chunkSize * c + chunkSize ≤ inputLength + chunkSize - 1 := by
      rw [hnk] at hstep
      exact Nat.le_of_lt_succ hstep
    exact absurd hle (Nat.not_le_of_gt hupper)
  have hA : (c - 1) * chunkSize < inputLength := by
    have hsub : c * chunkSize - chunkSize ≤ (inputLength + chunkSize - 1) - chunkSize := by
      rw [Nat.mul_comm c chunkSize]
      exact Nat.sub_le_sub_right hkle chunkSize
    have h2 : (inputLength + chunkSize - 1) - chunkSize = inputLength - 1 := by omega
    have h3 : (c - 1) * chunkSize = c * chunkSize - chunkSize := by
      simp only [Nat.sub_mul, Nat.one_mul]
    rw [h3]
    rw [h2] at hsub
    exact Nat.lt_of_le_of_lt hsub (Nat.sub_one_lt (by omega))
  exact ⟨hA, hB⟩

/-- A fresh build of a positive range count under the count bounds emits a contiguous cover, an
ordered disjoint list, and bounded range sizes. -/
private theorem buildRanges_fresh_props
    (inputLength chunkSize : Nat) (hChunk : 0 < chunkSize) :
    ∀ (count offset : Nat), 0 < count →
      offset + (count - 1) * chunkSize < inputLength →
      inputLength ≤ offset + count * chunkSize →
      let list :=
        (Blob.Transfer.Plan.buildRanges inputLength chunkSize count offset #[]).toList
      CoversFrom inputLength offset list ∧
        OrderedDisjoint list ∧
        BoundedRangeSizes chunkSize list := by
  intro count
  induction count with
  | zero =>
    intro offset hCount
    omega
  | succ n ih =>
    intro offset _hCount hBefore hCovered
    cases n with
    | zero =>
      have hOffsetLt : offset < inputLength := by simpa using hBefore
      have hRemLe : inputLength - offset ≤ chunkSize := by
        have hc : inputLength ≤ offset + chunkSize := by simpa using hCovered
        omega
      have hMin : min chunkSize (inputLength - offset) = inputLength - offset :=
        Nat.min_eq_right hRemLe
      have hBuildFresh :
          Blob.Transfer.Plan.buildRanges inputLength chunkSize 1 offset #[] =
            #[{ offset := offset, length := min chunkSize (inputLength - offset) }] :=
        rfl
      have hBuild :
          (Blob.Transfer.Plan.buildRanges inputLength chunkSize 1 offset #[]).toList =
            [{ offset := offset, length := min chunkSize (inputLength - offset) }] := by
        rw [hBuildFresh]
      dsimp only
      rw [hBuild]
      refine ⟨?_, ?_, ?_⟩
      · refine ⟨rfl, ?_, ?_⟩
        · rw [hMin]
          exact Nat.sub_pos_of_lt hOffsetLt
        · show offset + min chunkSize (inputLength - offset) = inputLength
          rw [hMin]
          exact Nat.add_sub_of_le (Nat.le_of_lt hOffsetLt)
      · simp [OrderedDisjoint]
      · show min chunkSize (inputLength - offset) > 0 ∧
            min chunkSize (inputLength - offset) ≤ chunkSize
        rw [hMin]
        exact ⟨Nat.sub_pos_of_lt hOffsetLt, hRemLe⟩
    | succ k =>
      have hBefore0 : offset + (k + 1) * chunkSize < inputLength := by
        simpa using hBefore
      have hCovered0 : inputLength ≤ offset + (k + 2) * chunkSize := by
        simpa using hCovered
      have hOffsetChunkLt : offset + chunkSize < inputLength := by
        have hmul : chunkSize ≤ (k + 1) * chunkSize := by
          have := Nat.mul_le_mul_right chunkSize (show 1 ≤ k + 1 by omega)
          simpa using this
        omega
      have hMin : min chunkSize (inputLength - offset) = chunkSize := by
        apply Nat.min_eq_left
        omega
      have hStep :
          Blob.Transfer.Plan.buildRanges inputLength chunkSize (k + 2) offset #[] =
            Blob.Transfer.Plan.buildRanges inputLength chunkSize (k + 1)
              (offset + chunkSize)
              #[{ offset := offset, length := chunkSize }] := by
        have hRed :
            Blob.Transfer.Plan.buildRanges inputLength chunkSize (k + 2) offset #[] =
              Blob.Transfer.Plan.buildRanges inputLength chunkSize (k + 1)
                (offset + min chunkSize (inputLength - offset))
                #[{ offset := offset, length := min chunkSize (inputLength - offset) }] :=
          rfl
        rw [hRed, hMin]
      have hTargetList :
          (Blob.Transfer.Plan.buildRanges inputLength chunkSize (k + 2) offset #[]).toList =
            ({ offset := offset, length := chunkSize } :
                Blob.Transfer.Plan.Range) ::
              (Blob.Transfer.Plan.buildRanges inputLength chunkSize (k + 1)
                (offset + chunkSize) #[]).toList := by
        rw [hStep]
        rw [buildRanges_toList_append inputLength chunkSize (k + 1)
          (offset + chunkSize) #[{ offset := offset, length := chunkSize }]]
        simp
      have hmulSucc : (k + 1) * chunkSize = k * chunkSize + chunkSize := by
        rw [Nat.add_mul, Nat.one_mul]
      have hmulTwo : (k + 2) * chunkSize = (k + 1) * chunkSize + chunkSize := by
        rw [show k + 2 = (k + 1) + 1 from rfl, Nat.add_mul, Nat.one_mul]
      have hBeforeRec :
          (offset + chunkSize) + (k + 1 - 1) * chunkSize < inputLength := by
        have hk : k + 1 - 1 = k := by omega
        rw [hk]
        have h := hBefore0
        rw [hmulSucc] at h
        omega
      have hCoveredRec :
          inputLength ≤ (offset + chunkSize) + (k + 1) * chunkSize := by
        rw [hmulTwo] at hCovered0
        omega
      have hRec :
          CoversFrom inputLength (offset + chunkSize)
              (Blob.Transfer.Plan.buildRanges inputLength chunkSize (k + 1)
                (offset + chunkSize) #[]).toList ∧
            OrderedDisjoint
              (Blob.Transfer.Plan.buildRanges inputLength chunkSize (k + 1)
                (offset + chunkSize) #[]).toList ∧
            BoundedRangeSizes chunkSize
              (Blob.Transfer.Plan.buildRanges inputLength chunkSize (k + 1)
                (offset + chunkSize) #[]).toList := by
        have h := ih (offset + chunkSize) (by omega) hBeforeRec hCoveredRec
        simpa using h
      dsimp only
      rw [hTargetList]
      refine ⟨?_, ?_, ?_⟩
      · exact ⟨rfl, hChunk, hRec.1⟩
      · refine ⟨?_, hRec.2.1⟩
        intro later hmem
        exact coversFrom_ge inputLength (offset + chunkSize) _ hRec.1 later hmem
      · cases hfresh :
            (Blob.Transfer.Plan.buildRanges inputLength chunkSize (k + 1)
              (offset + chunkSize) #[]).toList with
        | nil =>
          exact ⟨hChunk, Nat.le_refl chunkSize⟩
        | cons next rest =>
          exact ⟨rfl, by simpa [hfresh] using hRec.2.2⟩

/-- A successful `planRanges` call has the declared length and chunk size, the ceiling-division
range count, contiguous coverage from zero, ordered disjoint ranges, and bounded sizes with
every non-final range equal to the chunk size and the final range positive and at most it. -/
theorem planRanges_success_is_partition
    (inputLength chunkSize : Nat)
    (plan : Blob.Transfer.Plan.RangePlan)
    (hPlan : Blob.Transfer.Plan.planRanges inputLength chunkSize = .ok plan) :
    plan.inputLength = inputLength ∧
      plan.chunkSize = chunkSize ∧
      plan.ranges.size = (inputLength + chunkSize - 1) / chunkSize ∧
      CoversFrom inputLength 0 plan.ranges.toList ∧
      OrderedDisjoint plan.ranges.toList ∧
      BoundedRangeSizes chunkSize plan.ranges.toList := by
  have hChunkNe : chunkSize ≠ 0 := by
    intro h
    subst h
    simp [Blob.Transfer.Plan.planRanges] at hPlan
    cases hPlan
  have hChunk : 0 < chunkSize := Nat.pos_of_ne_zero hChunkNe
  have hPlanned :
      plan = { inputLength := inputLength, chunkSize := chunkSize,
               ranges := Blob.Transfer.Plan.buildRanges inputLength chunkSize
                 ((inputLength + chunkSize - 1) / chunkSize) 0 #[] } := by
    simp [Blob.Transfer.Plan.planRanges, hChunkNe] at hPlan
    exact (Except.ok.inj hPlan).symm
  subst hPlanned
  by_cases hInputZero : inputLength = 0
  · subst inputLength
    have hDiv : (chunkSize - 1) / chunkSize = 0 :=
      Nat.div_eq_of_lt (by omega)
    simp [Blob.Transfer.Plan.buildRanges, hDiv, CoversFrom, OrderedDisjoint,
      BoundedRangeSizes]
  · have hInputPos : 0 < inputLength := Nat.pos_of_ne_zero hInputZero
    have hBounds := rangeCount_bounds inputLength chunkSize hInputPos hChunk
    dsimp only at hBounds
    have hCountPos : 0 < (inputLength + chunkSize - 1) / chunkSize := by
      rcases Nat.eq_zero_or_pos ((inputLength + chunkSize - 1) / chunkSize) with hc | hc
      · have hle := hBounds.2
        rw [hc] at hle
        simp at hle
        omega
      · exact hc
    have hProps := buildRanges_fresh_props inputLength chunkSize hChunk
      ((inputLength + chunkSize - 1) / chunkSize) 0 hCountPos
      (by simpa using hBounds.1) (by simpa using hBounds.2)
    have hProps' :
        CoversFrom inputLength 0
            (Blob.Transfer.Plan.buildRanges inputLength chunkSize
              ((inputLength + chunkSize - 1) / chunkSize) 0 #[]).toList ∧
          OrderedDisjoint
            (Blob.Transfer.Plan.buildRanges inputLength chunkSize
              ((inputLength + chunkSize - 1) / chunkSize) 0 #[]).toList ∧
          BoundedRangeSizes chunkSize
            (Blob.Transfer.Plan.buildRanges inputLength chunkSize
              ((inputLength + chunkSize - 1) / chunkSize) 0 #[]).toList := by
      simpa using hProps
    obtain ⟨hCov, hOrd, hBnd⟩ := hProps'
    have hSize :
        (Blob.Transfer.Plan.buildRanges inputLength chunkSize
          ((inputLength + chunkSize - 1) / chunkSize) 0 #[]).size =
          (inputLength + chunkSize - 1) / chunkSize := by
      have h := buildRanges_size inputLength chunkSize
        ((inputLength + chunkSize - 1) / chunkSize) 0 #[]
      simpa using h
    exact ⟨rfl, rfl, hSize, hCov, hOrd, hBnd⟩

/-- The concrete witness: an 11-byte input at chunk size 4 succeeds with ranges of sizes
4, 4, and 3 at offsets 0, 4, and 8, satisfying the theorem's conclusion. -/
example :
    let plan : Blob.Transfer.Plan.RangePlan :=
      { inputLength := 11
        chunkSize := 4
        ranges := #[{ offset := 0, length := 4 }, { offset := 4, length := 4 },
          { offset := 8, length := 3 }] }
    Blob.Transfer.Plan.planRanges 11 4 = .ok plan ∧
      plan.inputLength = 11 ∧
      plan.chunkSize = 4 ∧
      plan.ranges.size = (11 + 4 - 1) / 4 ∧
      CoversFrom 11 0 plan.ranges.toList ∧
      OrderedDisjoint plan.ranges.toList ∧
      BoundedRangeSizes 4 plan.ranges.toList := by
  have hPlan : Blob.Transfer.Plan.planRanges 11 4 = .ok
      { inputLength := 11
        chunkSize := 4
        ranges := #[{ offset := 0, length := 4 }, { offset := 4, length := 4 },
          { offset := 8, length := 3 }] } := by rfl
  exact ⟨hPlan, planRanges_success_is_partition 11 4 _ hPlan⟩

end Blob.Proof.Transfer
