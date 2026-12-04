import Http.Value
import Blob.Crypto
import Blob.SigV4
import Blob.S3
import Blob.Time
import Blob.S3.Presign

namespace Blob.Proof.SigV4

theorem sortPairs_sorted_permutation (pairs : List (String × String)) :
    List.Perm (Blob.SigV4.sortPairs pairs) pairs ∧
      List.Pairwise
        (fun a b => Blob.SigV4.pairLt a b = true ∨ a = b)
        (Blob.SigV4.sortPairs pairs) := by
  exact ⟨Blob.SigV4.sortPairs_perm pairs, Blob.SigV4.sortPairs_pairwise pairs⟩

example :
    Blob.SigV4.sortPairs [("b", "2"), ("a", "1"), ("a", "1")] =
        [("a", "1"), ("a", "1"), ("b", "2")] ∧
      List.Perm
        (Blob.SigV4.sortPairs [("b", "2"), ("a", "1"), ("a", "1")])
        [("b", "2"), ("a", "1"), ("a", "1")] ∧
      List.Pairwise
        (fun a b => Blob.SigV4.pairLt a b = true ∨ a = b)
        (Blob.SigV4.sortPairs [("b", "2"), ("a", "1"), ("a", "1")]) := by
  decide

theorem signature_hmac_derivation (credentials : Blob.SigV4.Credentials)
    (timestamp : Blob.SigV4.Timestamp) (region service canonicalRequestText : String) :
    (Blob.SigV4.signature credentials timestamp region service canonicalRequestText =
      Blob.Crypto.hexLower
        (Blob.Crypto.hmacSha256
          (Blob.Crypto.hmacSha256
            (Blob.Crypto.hmacSha256
              (Blob.Crypto.hmacSha256
                (Blob.Crypto.hmacSha256
                  ("AWS4" ++ credentials.secretAccessKey).toUTF8
                  timestamp.date.toUTF8)
                region.toUTF8)
              service.toUTF8)
            "aws4_request".toUTF8)
          (Blob.SigV4.stringToSign timestamp region service
            (Blob.Crypto.sha256Hex canonicalRequestText.toUTF8)).toUTF8)) ∧
    (∀ (credentials₁ credentials₂ : Blob.SigV4.Credentials),
      credentials₁.secretAccessKey = credentials₂.secretAccessKey →
      credentials₁.accessKeyId ≠ credentials₂.accessKeyId →
      credentials₁.sessionToken ≠ credentials₂.sessionToken →
      Blob.SigV4.signature credentials₁ timestamp region service canonicalRequestText =
        Blob.SigV4.signature credentials₂ timestamp region service canonicalRequestText) := by
  constructor
  · rfl
  · intro credentials₁ credentials₂ hSecret _ _
    simp only [Blob.SigV4.signature, hSecret]

example :
    let secret := "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY"
    let timestamp : Blob.SigV4.Timestamp := { date := "20150830", time := "123600" }
    let canonical := Blob.SigV4.canonicalRequest "GET" "/"
      "Action=ListUsers&Version=2010-05-08"
      ("content-type:application/x-www-form-urlencoded; charset=utf-8\n" ++
        "host:iam.amazonaws.com\n" ++ "x-amz-date:20150830T123600Z\n")
      "content-type;host;x-amz-date"
      (Blob.Crypto.sha256Hex ByteArray.empty)
    let credentials₁ : Blob.SigV4.Credentials :=
      { accessKeyId := "AKIDEXAMPLE", secretAccessKey := secret, sessionToken := none }
    let credentials₂ : Blob.SigV4.Credentials :=
      { accessKeyId := "AKIDOTHER", secretAccessKey := secret, sessionToken := some "opaque" }
    credentials₁.accessKeyId ≠ credentials₂.accessKeyId ∧
      credentials₁.sessionToken ≠ credentials₂.sessionToken ∧
      Blob.SigV4.signature credentials₁ timestamp "us-east-1" "iam" canonical =
        Blob.SigV4.signature credentials₂ timestamp "us-east-1" "iam" canonical := by
  dsimp only
  refine ⟨by decide, by decide, ?_⟩
  exact (signature_hmac_derivation
    { accessKeyId := "AKIDEXAMPLE"
      secretAccessKey := "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY"
      sessionToken := none }
    { date := "20150830", time := "123600" } "us-east-1" "iam"
    (Blob.SigV4.canonicalRequest "GET" "/" "Action=ListUsers&Version=2010-05-08"
      ("content-type:application/x-www-form-urlencoded; charset=utf-8\n" ++
        "host:iam.amazonaws.com\n" ++ "x-amz-date:20150830T123600Z\n")
      "content-type;host;x-amz-date"
      (Blob.Crypto.sha256Hex ByteArray.empty))).2
    { accessKeyId := "AKIDEXAMPLE"
      secretAccessKey := "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY"
      sessionToken := none }
    { accessKeyId := "AKIDOTHER"
      secretAccessKey := "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY"
      sessionToken := some "opaque" }
    rfl (by decide) (by decide)


theorem canonicalQuery_sorted_permutation (pairs : Array (String × String)) :
    let encoded := pairs.toList.map fun (name, value) =>
      (Blob.SigV4.uriEncode name, Blob.SigV4.uriEncode value)
    let sorted := Blob.SigV4.sortPairs encoded
    List.Perm sorted encoded ∧
      List.Pairwise
        (fun a b => Blob.SigV4.pairLt a b = true ∨ a = b) sorted ∧
      Blob.SigV4.canonicalQuery pairs =
        String.intercalate "&"
          (sorted.map fun (name, value) => name ++ "=" ++ value) := by
  dsimp only
  refine ⟨?_, ?_, ?_⟩
  · exact (sortPairs_sorted_permutation _).1
  · exact (sortPairs_sorted_permutation _).2
  · rfl

-- Duplicate parameters survive encoding and sorting, and the canonical query serializes them in
-- encoded order: the repeated `a` pair is kept twice and the out-of-order input sorts to
-- `[("a", "1"), ("a", "1"), ("b", "2")]`, so the literal bytes are `a=1&a=1&b=2`.
example :
    let pairs : Array (String × String) := #[("b", "2"), ("a", "1"), ("a", "1")]
    let encoded := pairs.toList.map fun (name, value) =>
      (Blob.SigV4.uriEncode name, Blob.SigV4.uriEncode value)
    let sorted := Blob.SigV4.sortPairs encoded
    List.Perm sorted encoded ∧
      List.Pairwise
        (fun a b => Blob.SigV4.pairLt a b = true ∨ a = b) sorted ∧
      Blob.SigV4.canonicalQuery pairs = "a=1&a=1&b=2" := by
  have hA : ("a".toUTF8).toList = [97] := by
    show (([97] : List UInt8).toByteArray).toList = [97]
    simp [ByteArray.toList, ByteArray.toList.loop]
    decide
  have hB : ("b".toUTF8).toList = [98] := by
    show (([98] : List UInt8).toByteArray).toList = [98]
    simp [ByteArray.toList, ByteArray.toList.loop]
    decide
  have h1 : ("1".toUTF8).toList = [49] := by
    show (([49] : List UInt8).toByteArray).toList = [49]
    simp [ByteArray.toList, ByteArray.toList.loop]
    decide
  have h2 : ("2".toUTF8).toList = [50] := by
    show (([50] : List UInt8).toByteArray).toList = [50]
    simp [ByteArray.toList, ByteArray.toList.loop]
    decide
  have hUriA : Blob.SigV4.uriEncode "a" = "a" := by
    unfold Blob.SigV4.uriEncode Http.percentEncode
    rw [hA]; decide
  have hUriB : Blob.SigV4.uriEncode "b" = "b" := by
    unfold Blob.SigV4.uriEncode Http.percentEncode
    rw [hB]; decide
  have hUri1 : Blob.SigV4.uriEncode "1" = "1" := by
    unfold Blob.SigV4.uriEncode Http.percentEncode
    rw [h1]; decide
  have hUri2 : Blob.SigV4.uriEncode "2" = "2" := by
    unfold Blob.SigV4.uriEncode Http.percentEncode
    rw [h2]; decide
  dsimp only
  have hEncoded :
      ([("b", "2"), ("a", "1"), ("a", "1")] : List (String × String)).map
        (fun (name, value) => (Blob.SigV4.uriEncode name, Blob.SigV4.uriEncode value)) =
      [("b", "2"), ("a", "1"), ("a", "1")] := by
    simp only [List.map_cons, List.map_nil]
    rw [hUriB, hUri2, hUriA, hUri1]
  rw [hEncoded]
  refine ⟨?_, ?_, ?_⟩
  · decide
  · decide
  · unfold Blob.SigV4.canonicalQuery
    dsimp only
    rw [hEncoded]
    decide

theorem canonicalHeaders_exact (pairs : Array (String × String))
    (hNames : (pairs.toList.map fun pair => pair.1.toLower).Nodup) :
    let normalized := pairs.toList.map fun (name, value) =>
      (name.toLower, Blob.SigV4.canonicalizeValue value)
    let sorted := Blob.SigV4.sortPairs normalized
    let (block, names) := Blob.SigV4.canonicalHeaders pairs
    List.Perm sorted normalized ∧
      List.Pairwise
        (fun a b => Blob.SigV4.pairLt a b = true ∨ a = b) sorted ∧
      block = String.join
        (sorted.map fun (name, value) => name ++ ":" ++ value ++ "\n") ∧
      names = String.intercalate ";" (sorted.map Prod.fst) ∧
      (sorted.map Prod.fst).Nodup := by
  dsimp only
  have hsort := sortPairs_sorted_permutation (pairs.toList.map fun (name, value) =>
    (name.toLower, Blob.SigV4.canonicalizeValue value))
  refine ⟨hsort.1, hsort.2, rfl, rfl, ?_⟩
  have hperm : List.Perm
      ((Blob.SigV4.sortPairs (pairs.toList.map fun (name, value) =>
        (name.toLower, Blob.SigV4.canonicalizeValue value))).map Prod.fst)
      (pairs.toList.map fun pair => pair.1.toLower) := by
    simpa only [List.map_map, Function.comp_def] using hsort.1.map Prod.fst
  exact hperm.nodup_iff.mpr hNames

-- A mixed-case unique-name input whose padded value canonicalizes to `alpha beta`; the block is
-- the concrete canonical header block and the sorted order is `host` before `x-test`.
example :
    let pairs : Array (String × String) :=
      #[("X-Test", "  alpha   beta  "), ("host", "example.com")]
    let normalized := pairs.toList.map fun (name, value) =>
      (name.toLower, Blob.SigV4.canonicalizeValue value)
    let sorted := Blob.SigV4.sortPairs normalized
    let (block, names) := Blob.SigV4.canonicalHeaders pairs
    List.Perm sorted normalized ∧
      List.Pairwise
        (fun a b => Blob.SigV4.pairLt a b = true ∨ a = b) sorted ∧
      block = "host:example.com\nx-test:alpha beta\n" ∧
      names = "host;x-test" ∧
      (sorted.map Prod.fst).Nodup := by
  dsimp only
  have hXTest : ("X-Test".toLower) = "x-test" := by
    apply String.toList_injective
    show (String.map Char.toLower "X-Test").toList = "x-test".toList
    rw [String.toList_map,
        show ("X-Test" : String) = String.ofList ['X','-','T','e','s','t'] from rfl,
        String.toList_ofList]
    decide
  have hHost : ("host".toLower) = "host" := by
    apply String.toList_injective
    show (String.map Char.toLower "host").toList = "host".toList
    rw [String.toList_map,
        show ("host" : String) = String.ofList ['h','o','s','t'] from rfl,
        String.toList_ofList]
    decide
  have hNorm :
      ([("X-Test", "  alpha   beta  "), ("host", "example.com")].map
        (fun (name, value) => (name.toLower, Blob.SigV4.canonicalizeValue value))) =
      [("x-test", Blob.SigV4.canonicalizeValue "  alpha   beta  "),
        ("host", Blob.SigV4.canonicalizeValue "example.com")] := by
    simp only [List.map_cons, List.map_nil]
    rw [hXTest, hHost]
  rw [hNorm]
  have hSorted :
      Blob.SigV4.sortPairs
        [("x-test", Blob.SigV4.canonicalizeValue "  alpha   beta  "),
          ("host", Blob.SigV4.canonicalizeValue "example.com")] =
      [("host", Blob.SigV4.canonicalizeValue "example.com"),
        ("x-test", Blob.SigV4.canonicalizeValue "  alpha   beta  ")] := rfl
  have hsort := sortPairs_sorted_permutation
    ([("x-test", Blob.SigV4.canonicalizeValue "  alpha   beta  "),
      ("host", Blob.SigV4.canonicalizeValue "example.com")] : List (String × String))
  rw [hSorted] at hsort ⊢
  have hCanonXTest : Blob.SigV4.canonicalizeValue "  alpha   beta  " = "alpha beta" := by
    unfold Blob.SigV4.canonicalizeValue
    have hT : ("  alpha   beta  ".trimAscii).toString = "alpha   beta" := by
      let S : String := "  alpha   beta  "
      let ws : Char → Bool := Char.isWhitespace
      let p0 : S.toSlice.Pos := ⟨String.Pos.Raw.mk 2, by decide⟩
      let X : String.Slice := S.toSlice.sliceFrom p0
      let qp : X.Pos := X.startPos.nextn 11
      let q0 : X.Pos := qp.next (by decide)
      let q1 : X.Pos := q0.next (by decide)
      let q2 : X.Pos := q1.next (by decide)
      have skipWhile_step : ∀ {s : String.Slice} {p : Char → Bool} {pos next : s.Pos}
          (hs : pos.skip? p = some next) (hlt : pos < next),
          pos.skipWhile p = next.skipWhile p := by
        intro s p pos next hs hlt
        rw [String.Slice.Pos.skipWhile.eq_1, hs]; simp [hlt]
      have skipWhile_stop : ∀ {s : String.Slice} {p : Char → Bool} {pos : s.Pos}
          (hs : pos.skip? p = none), pos.skipWhile p = pos := by
        intro s p pos hs
        rw [String.Slice.Pos.skipWhile.eq_1, hs]
      have p_off : (S.toSlice.skipPrefixWhile ws).offset = String.Pos.Raw.mk 2 := by
        rw [String.Slice.skipPrefixWhile_eq_skipWhile_startPos]
        rw [skipWhile_step (next := S.toSlice.startPos.next (by decide))
          (hs := by decide) (hlt := by decide)]
        rw [skipWhile_step (next := (S.toSlice.startPos.next (by decide)).next (by decide))
          (hs := by decide) (hlt := by decide)]
        rw [skipWhile_stop (hs := by decide)]
        decide
      have p_eq : S.toSlice.skipPrefixWhile ws = p0 := by
        apply String.Slice.Pos.ext; simpa [p0] using p_off
      have p0_str : p0.str = (⟨String.Pos.Raw.mk 2, by decide⟩ : S.Pos) := by
        apply String.Pos.ext; rw [String.Slice.Pos.offset_str]; decide
      have q_eq : (X.skipSuffixWhile ws) = q0 := by
        rw [String.Slice.Pattern.Model.skipSuffixWhile_eq_iff ws X q0]
        constructor
        · have hend : q2 = X.endPos := by apply String.Slice.Pos.ext; decide
          rw [← hend]
          have h1 : String.Slice.Pattern.Model.IsLongestRevMatchAt ws q0 q1 := by
            simpa [q1, String.Slice.Pos.prev_next] using
              String.Slice.Pattern.Model.CharPred.isLongestRevMatchAt_of_get (p := ws) (pos := q1)
                (h := by decide) (by simp only [q1, String.Slice.Pos.prev_next]; decide)
          have h2 : String.Slice.Pattern.Model.IsLongestRevMatchAt ws q1 q2 := by
            simpa [q2, String.Slice.Pos.prev_next] using
              String.Slice.Pattern.Model.CharPred.isLongestRevMatchAt_of_get (p := ws) (pos := q2)
                (h := by decide) (by simp only [q2, String.Slice.Pos.prev_next]; decide)
          exact String.Slice.Pattern.Model.IsLongestRevMatchAtChain.cons q0 q1 q2
            (String.Slice.Pattern.Model.IsLongestRevMatchAtChain.cons q0 q0 q1
              (String.Slice.Pattern.Model.IsLongestRevMatchAtChain.nil q0) h1) h2
        · have hnot : ¬ String.Slice.Pattern.Model.RevMatchesAt ws q0 := by
            apply String.Slice.Pattern.Model.CharPred.not_revMatchesAt_of_get (p := ws) (pos := q0)
              (h := by decide)
            simp only [q0, String.Slice.Pos.prev_next]; decide
          exact Or.inl hnot
      have q0_str : q0.str = (⟨String.Pos.Raw.mk 14, by decide⟩ : S.Pos) := by
        apply String.Pos.ext; rw [String.Slice.Pos.offset_str]; decide
      have q0_copy : (X.sliceTo q0).copy = "alpha   beta" := by
        simp only [X, S, String.Slice.copy, String.Slice.str_sliceTo,
          String.Slice.startInclusive_sliceTo, String.Slice.endExclusive_sliceTo,
          String.Slice.str_sliceFrom, String.Slice.startInclusive_sliceFrom]
        rw [q0_str, p0_str]; decide
      have main : ((S.toSlice.dropWhile Char.isWhitespace).dropEndWhile Char.isWhitespace).copy =
          "alpha   beta" := by
        rw [String.Slice.dropWhile, String.Slice.dropEndWhile]
        rw [p_eq]
        rw [q_eq]
        exact q0_copy
      simpa [String.Slice.toString, String.trimAscii, String.Slice.trimAscii,
        String.Slice.trimAsciiStart, String.Slice.trimAsciiEnd, S] using main
    have hSplit : "alpha   beta".splitOn " " = ["alpha", "", "", "beta"] := by
      rw [String.splitOn.eq_1]
      simp only [show ((" " : String) == "") = false by decide, Bool.false_eq_true, ite_false]
      repeat (first
        | rw [if_neg (by decide)]
        | rw [if_pos (by decide)]
        | rw [String.splitOnAux.eq_1])
      decide
    rw [hT]
    dsimp only
    rw [hSplit]
    decide
  have hCanonHost : Blob.SigV4.canonicalizeValue "example.com" = "example.com" := by
    unfold Blob.SigV4.canonicalizeValue
    have hT : ("example.com".trimAscii).toString = "example.com" := by
      simp only [String.trimAscii, String.Slice.trimAscii, String.Slice.trimAsciiStart,
        String.Slice.trimAsciiEnd]
      rw [String.Slice.dropWhile_eq_self (s := "example.com".toSlice) (by decide)]
      have hDE : (("example.com".toSlice : String.Slice)).dropEndWhile Char.isWhitespace =
          "example.com".toSlice := by
        rw [String.Slice.Pattern.Model.dropEndWhile_eq_self_iff_or]
        left
        let q : ("example.com".toSlice).Pos := ("example.com".toSlice).startPos.nextn 10
        have hq : q.next (by decide) = ("example.com".toSlice).endPos := by
          apply String.Slice.Pos.ext; decide
        rw [← hq]
        apply String.Slice.Pattern.Model.CharPred.not_revMatchesAt_of_get
          (p := Char.isWhitespace) (pos := q.next (by decide)) (h := by decide)
        simp only [String.Slice.Pos.prev_next]
        decide
      rw [hDE]
      decide
    have hSplit : "example.com".splitOn " " = ["example.com"] := by
      rw [String.splitOn.eq_1]
      simp only [show ((" " : String) == "") = false by decide, Bool.false_eq_true, ite_false]
      repeat (first
        | rw [if_neg (by decide)]
        | rw [if_pos (by decide)]
        | rw [String.splitOnAux.eq_1])
      decide
    rw [hT]
    dsimp only
    rw [hSplit]
    decide
  refine ⟨hsort.1, hsort.2, ?_, ?_, ?_⟩
  · simp only [Blob.SigV4.canonicalHeaders, hNorm, hSorted]
    rw [hCanonXTest, hCanonHost]
    decide
  · simp only [Blob.SigV4.canonicalHeaders, hNorm, hSorted]
    decide
  · decide

-- Duplicate lowercased names violate the uniqueness premise of `canonicalHeaders_exact`.
example :
    ¬ ((#[("Host", "a"), ("host", "b")].toList.map fun pair => pair.1.toLower).Nodup) := by
  have hHostUpper : ("Host".toLower) = "host" := by
    apply String.toList_injective
    show (String.map Char.toLower "Host").toList = "host".toList
    rw [String.toList_map,
        show ("Host" : String) = String.ofList ['H','o','s','t'] from rfl,
        String.toList_ofList]
    decide
  have hHost : ("host".toLower) = "host" := by
    apply String.toList_injective
    show (String.map Char.toLower "host").toList = "host".toList
    rw [String.toList_map,
        show ("host" : String) = String.ofList ['h','o','s','t'] from rfl,
        String.toList_ofList]
    decide
  dsimp only
  simp only [List.map_cons, List.map_nil]
  rw [hHostUpper, hHost]
  decide

theorem signature_deterministic
    (credentials₁ credentials₂ : Blob.SigV4.Credentials)
    (timestamp₁ timestamp₂ : Blob.SigV4.Timestamp)
    (region₁ region₂ service₁ service₂ canonical₁ canonical₂ : String)
    (hCredentials : credentials₁ = credentials₂)
    (hTimestamp : timestamp₁ = timestamp₂)
    (hRegion : region₁ = region₂) (hService : service₁ = service₂)
    (hCanonical : canonical₁ = canonical₂) :
    Blob.SigV4.signature credentials₁ timestamp₁ region₁ service₁ canonical₁ =
      Blob.SigV4.signature credentials₂ timestamp₂ region₂ service₂ canonical₂ := by
  subst hCredentials hTimestamp hRegion hService hCanonical
  rfl

-- The IAM ListUsers vector, with the complete credentials, timestamp, scope and canonical
-- request supplied to both tuples and all five equalities discharged by reflexivity.
example :
    let credentials : Blob.SigV4.Credentials :=
      { accessKeyId := "AKIDEXAMPLE"
        secretAccessKey := "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY"
        sessionToken := none }
    let timestamp : Blob.SigV4.Timestamp := { date := "20150830", time := "123600" }
    let canonical := Blob.SigV4.canonicalRequest "GET" "/"
      "Action=ListUsers&Version=2010-05-08"
      ("content-type:application/x-www-form-urlencoded; charset=utf-8\n" ++
        "host:iam.amazonaws.com\n" ++ "x-amz-date:20150830T123600Z\n")
      "content-type;host;x-amz-date"
      (Blob.Crypto.sha256Hex ByteArray.empty)
    Blob.SigV4.signature credentials timestamp "us-east-1" "iam" canonical =
      Blob.SigV4.signature credentials timestamp "us-east-1" "iam" canonical := by
  exact signature_deterministic
    { accessKeyId := "AKIDEXAMPLE"
      secretAccessKey := "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY"
      sessionToken := none }
    { accessKeyId := "AKIDEXAMPLE"
      secretAccessKey := "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY"
      sessionToken := none }
    { date := "20150830", time := "123600" } { date := "20150830", time := "123600" }
    "us-east-1" "us-east-1" "iam" "iam"
    (Blob.SigV4.canonicalRequest "GET" "/" "Action=ListUsers&Version=2010-05-08"
      ("content-type:application/x-www-form-urlencoded; charset=utf-8\n" ++
        "host:iam.amazonaws.com\n" ++ "x-amz-date:20150830T123600Z\n")
      "content-type;host;x-amz-date"
      (Blob.Crypto.sha256Hex ByteArray.empty))
    (Blob.SigV4.canonicalRequest "GET" "/" "Action=ListUsers&Version=2010-05-08"
      ("content-type:application/x-www-form-urlencoded; charset=utf-8\n" ++
        "host:iam.amazonaws.com\n" ++ "x-amz-date:20150830T123600Z\n")
      "content-type;host;x-amz-date"
      (Blob.Crypto.sha256Hex ByteArray.empty))
    rfl rfl rfl rfl rfl

theorem sigv4Presign_exact (input : Blob.SigV4.PresignInput)
    (hExpiry : 1 ≤ input.expiresSeconds ∧ input.expiresSeconds ≤ 604800) :
    let basePairs : Array (String × String) :=
      #[("X-Amz-Algorithm", "AWS4-HMAC-SHA256"),
        ("X-Amz-Credential", input.credentials.accessKeyId ++ "/" ++
          Blob.SigV4.scope input.timestamp input.region input.service),
        ("X-Amz-Date", input.timestamp.amzDate),
        ("X-Amz-Expires", toString input.expiresSeconds),
        ("X-Amz-SignedHeaders", "host")]
    let pairs : Array (String × String) :=
      basePairs ++
        (match input.credentials.sessionToken with
         | some token => #[("X-Amz-Security-Token", token)]
         | none => #[])
    let (headersBlock, signedNames) :=
      Blob.SigV4.canonicalHeaders #[("host", Blob.SigV4.authority input.url)]
    let uri := if input.url.path.isEmpty then "/" else input.url.path
    let canonical := input.method.toString ++ "\n" ++ uri ++ "\n" ++
      Blob.SigV4.canonicalQuery pairs ++ "\n" ++ headersBlock ++ "\n" ++
      signedNames ++ "\nUNSIGNED-PAYLOAD"
    ∃ result : Http.Url,
      Blob.SigV4.presign input = .ok result ∧
      (pairs.toList.filter (fun pair => pair.1 == "X-Amz-Expires")).length = 1 ∧
      (pairs.toList.filter (fun pair => pair.1 == "X-Amz-Signature")).length = 0 ∧
      List.Perm (Blob.SigV4.sortPairs
        (pairs.toList.map fun (name, value) =>
          (Blob.SigV4.uriEncode name, Blob.SigV4.uriEncode value)))
        (pairs.toList.map fun (name, value) =>
          (Blob.SigV4.uriEncode name, Blob.SigV4.uriEncode value)) ∧
      result = { input.url with query := .raw (
        Blob.SigV4.canonicalQuery pairs ++ "&X-Amz-Signature=" ++
          Blob.SigV4.signature input.credentials input.timestamp input.region input.service
            canonical) } := by
  dsimp only
  have hguard : ((input.expiresSeconds == 0) || decide (input.expiresSeconds > 604800)) = false := by
    have h1 : input.expiresSeconds ≠ 0 := by omega
    have h2 : ¬ input.expiresSeconds > 604800 := by omega
    rw [beq_eq_false_iff_ne.mpr h1, decide_eq_false_iff_not.mpr h2]
    rfl
  simp only [Blob.SigV4.presign, hguard, Bool.false_eq_true, ite_false]
  cases htok : input.credentials.sessionToken with
  | some token =>
    simp only
    let base : Array (String × String) :=
      #[("X-Amz-Algorithm", "AWS4-HMAC-SHA256"),
        ("X-Amz-Credential", input.credentials.accessKeyId ++ "/" ++
          Blob.SigV4.scope input.timestamp input.region input.service),
        ("X-Amz-Date", input.timestamp.amzDate),
        ("X-Amz-Expires", toString input.expiresSeconds),
        ("X-Amz-SignedHeaders", "host")]
    let impl : Http.Url :=
      { input.url with query := .raw (
        Blob.SigV4.canonicalQuery (base.push ("X-Amz-Security-Token", token)) ++
        "&X-Amz-Signature=" ++
        Blob.SigV4.signature input.credentials input.timestamp input.region input.service
          (Blob.SigV4.canonicalRequest input.method.toString
            (if input.url.path.isEmpty then "/" else input.url.path)
            (Blob.SigV4.canonicalQuery (base.push ("X-Amz-Security-Token", token)))
            (Blob.SigV4.canonicalHeaders #[("host", Blob.SigV4.authority input.url)]).fst
            (Blob.SigV4.canonicalHeaders #[("host", Blob.SigV4.authority input.url)]).snd
            "UNSIGNED-PAYLOAD")) }
    refine ⟨impl, rfl, ?_, ?_, ?_, ?_⟩
    · rfl
    · rfl
    · exact (sortPairs_sorted_permutation _).1
    · dsimp only [impl]
      rw [Array.push_eq_append]
      unfold Blob.SigV4.canonicalRequest
      simp only [String.append_assoc, base]
      rfl
  | none =>
    simp only
    let base : Array (String × String) :=
      #[("X-Amz-Algorithm", "AWS4-HMAC-SHA256"),
        ("X-Amz-Credential", input.credentials.accessKeyId ++ "/" ++
          Blob.SigV4.scope input.timestamp input.region input.service),
        ("X-Amz-Date", input.timestamp.amzDate),
        ("X-Amz-Expires", toString input.expiresSeconds),
        ("X-Amz-SignedHeaders", "host")]
    let impl : Http.Url :=
      { input.url with query := .raw (
        Blob.SigV4.canonicalQuery base ++
        "&X-Amz-Signature=" ++
        Blob.SigV4.signature input.credentials input.timestamp input.region input.service
          (Blob.SigV4.canonicalRequest input.method.toString
            (if input.url.path.isEmpty then "/" else input.url.path)
            (Blob.SigV4.canonicalQuery base)
            (Blob.SigV4.canonicalHeaders #[("host", Blob.SigV4.authority input.url)]).fst
            (Blob.SigV4.canonicalHeaders #[("host", Blob.SigV4.authority input.url)]).snd
            "UNSIGNED-PAYLOAD")) }
    refine ⟨impl, rfl, ?_, ?_, ?_, ?_⟩
    · rfl
    · rfl
    · exact (sortPairs_sorted_permutation _).1
    · dsimp only [impl]
      rw [Array.append_empty]
      unfold Blob.SigV4.canonicalRequest
      simp only [String.append_assoc, base]
      rfl

-- A concrete empty-path PUT presign: the canonical method line is `PUT`, the empty path signs as
-- `/`, the unsigned pairs hold exactly one `X-Amz-Expires` and no `X-Amz-Signature`, and the
-- returned raw query appends exactly one `&X-Amz-Signature=` suffix.
example :
    let input : Blob.SigV4.PresignInput :=
      { credentials :=
          { accessKeyId := "AKIDEXAMPLE"
            secretAccessKey := "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY"
            sessionToken := none }
        timestamp := { date := "20150830", time := "123600" }
        region := "us-east-1"
        service := "s3"
        method := .put
        url := { scheme := "https", host := "examplebucket.s3.amazonaws.com"
                 port := none, path := "", query := .empty }
        expiresSeconds := 1 }
    let basePairs : Array (String × String) :=
      #[("X-Amz-Algorithm", "AWS4-HMAC-SHA256"),
        ("X-Amz-Credential", input.credentials.accessKeyId ++ "/" ++
          Blob.SigV4.scope input.timestamp input.region input.service),
        ("X-Amz-Date", input.timestamp.amzDate),
        ("X-Amz-Expires", toString input.expiresSeconds),
        ("X-Amz-SignedHeaders", "host")]
    let pairs : Array (String × String) :=
      basePairs ++
        (match input.credentials.sessionToken with
         | some token => #[("X-Amz-Security-Token", token)]
         | none => #[])
    let (headersBlock, signedNames) :=
      Blob.SigV4.canonicalHeaders #[("host", Blob.SigV4.authority input.url)]
    let uri := if input.url.path.isEmpty then "/" else input.url.path
    let canonical := input.method.toString ++ "\n" ++ uri ++ "\n" ++
      Blob.SigV4.canonicalQuery pairs ++ "\n" ++ headersBlock ++ "\n" ++
      signedNames ++ "\nUNSIGNED-PAYLOAD"
    input.method.toString = "PUT" ∧
      uri = "/" ∧
      canonical = "PUT" ++ "\n" ++ "/" ++ "\n" ++
        Blob.SigV4.canonicalQuery pairs ++ "\n" ++ headersBlock ++ "\n" ++
        signedNames ++ "\nUNSIGNED-PAYLOAD" ∧
      ∃ result : Http.Url,
        Blob.SigV4.presign input = .ok result ∧
        (pairs.toList.filter (fun pair => pair.1 == "X-Amz-Expires")).length = 1 ∧
        (pairs.toList.filter (fun pair => pair.1 == "X-Amz-Signature")).length = 0 ∧
        List.Perm (Blob.SigV4.sortPairs
          (pairs.toList.map fun (name, value) =>
            (Blob.SigV4.uriEncode name, Blob.SigV4.uriEncode value)))
          (pairs.toList.map fun (name, value) =>
            (Blob.SigV4.uriEncode name, Blob.SigV4.uriEncode value)) ∧
        result = { input.url with query := .raw (
          Blob.SigV4.canonicalQuery pairs ++ "&X-Amz-Signature=" ++
            Blob.SigV4.signature input.credentials input.timestamp input.region input.service
              canonical) } := by
  dsimp only
  refine ⟨?_, ?_, ?_, ?_⟩
  · rfl
  · simp
  · have hEmpty : ("" : String).isEmpty = true := by simp
    simp only [hEmpty, if_true]
    rfl
  · exact sigv4Presign_exact
      { credentials :=
          { accessKeyId := "AKIDEXAMPLE"
            secretAccessKey := "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY"
            sessionToken := none }
        timestamp := { date := "20150830", time := "123600" }
        region := "us-east-1"
        service := "s3"
        method := .put
        url := { scheme := "https", host := "examplebucket.s3.amazonaws.com"
                 port := none, path := "", query := .empty }
        expiresSeconds := 1 }
      (by decide)

/-- A proof-local transcription of the shared presign construction at the arguments the public
`presignGet` supplies: method `GET`, no caller-selected headers, and the credential's three parts
in place of the private projection. The kernel checks it equal to `presignGet` by `rfl`, so this
file can reason about the public builder's result without naming the private implementation. -/
private def presignGetBody (endpoint : Blob.S3.Endpoint) (object : Blob.S3.ObjectRef)
    (method : Http.Method) (accessKey secret : String) (sessionToken : Option String)
    (epochSeconds expiresSeconds : Nat) :
    Except Blob.S3.Presign.Error Blob.S3.Presign.PresignedUrl := do
  if expiresSeconds == 0 || expiresSeconds > 604800 then
    throw (.expiryOutOfRange expiresSeconds)
  let date ←
    match Blob.Time.dateStamp epochSeconds with
    | some date => pure date
    | none => throw (.timestampOutOfRange epochSeconds)
  let time ←
    match Blob.Time.timeStamp epochSeconds with
    | some time => pure time
    | none => throw (.timestampOutOfRange epochSeconds)
  let timestamp : Blob.SigV4.Timestamp := { date, time }
  let selected : Array (String × String) := #[]
  let signerCredentials : Blob.SigV4.Credentials :=
    { accessKeyId := accessKey, secretAccessKey := secret, sessionToken := sessionToken }
  let url := Blob.S3.objectUrl endpoint object
  let mut signedPairs : Array (String × String) := #[("host", Blob.SigV4.authority url)]
  for pair in selected do
    signedPairs := signedPairs.push pair
  let (headersBlock, signedNames) := Blob.SigV4.canonicalHeaders signedPairs
  let mut pairs : Array (String × String) := #[
    ("X-Amz-Algorithm", "AWS4-HMAC-SHA256"),
    ("X-Amz-Credential", signerCredentials.accessKeyId ++ "/" ++
      Blob.SigV4.scope timestamp endpoint.region endpoint.service),
    ("X-Amz-Date", timestamp.amzDate),
    ("X-Amz-Expires", toString expiresSeconds),
    ("X-Amz-SignedHeaders", signedNames)]
  match signerCredentials.sessionToken with
  | some token => pairs := pairs.push ("X-Amz-Security-Token", token)
  | none => pure ()
  let query := Blob.SigV4.canonicalQuery pairs
  let uri := if url.path.isEmpty then "/" else url.path
  let canonical := Blob.SigV4.canonicalRequest method.toString uri query headersBlock signedNames
    "UNSIGNED-PAYLOAD"
  let signatureText :=
    Blob.SigV4.signature signerCredentials timestamp endpoint.region endpoint.service canonical
  pure ⟨{ url with query := .raw (query ++ "&X-Amz-Signature=" ++ signatureText) }⟩

theorem presignGet_exact (endpoint : Blob.S3.Endpoint) (object : Blob.S3.ObjectRef)
    (accessKey secret : String) (sessionToken : Option String)
    (epochSeconds expiresSeconds : Nat) (date time : String)
    (hDate : Blob.Time.dateStamp epochSeconds = some date)
    (hTime : Blob.Time.timeStamp epochSeconds = some time)
    (hExpiry : 1 ≤ expiresSeconds ∧ expiresSeconds ≤ 604800) :
    let credentials : Blob.SigV4.Credentials :=
      { accessKeyId := accessKey, secretAccessKey := secret, sessionToken := sessionToken }
    let timestamp : Blob.SigV4.Timestamp := { date := date, time := time }
    let baseUrl := Blob.S3.objectUrl endpoint object
    let (headersBlock, signedNames) := Blob.SigV4.canonicalHeaders
      #[("host", Blob.SigV4.authority baseUrl)]
    let pairs : Array (String × String) :=
      #[("X-Amz-Algorithm", "AWS4-HMAC-SHA256"),
        ("X-Amz-Credential", accessKey ++ "/" ++
          Blob.SigV4.scope timestamp endpoint.region endpoint.service),
        ("X-Amz-Date", timestamp.amzDate),
        ("X-Amz-Expires", toString expiresSeconds),
        ("X-Amz-SignedHeaders", signedNames)] ++
        (match sessionToken with
         | some token => #[("X-Amz-Security-Token", token)]
         | none => #[])
    let uri := if baseUrl.path.isEmpty then "/" else baseUrl.path
    let unsignedQuery := Blob.SigV4.canonicalQuery pairs
    let canonical := Http.Method.get.toString ++ "\n" ++ uri ++ "\n" ++
      unsignedQuery ++ "\n" ++ headersBlock ++ "\n" ++ signedNames ++
      "\nUNSIGNED-PAYLOAD"
    ∃ result : Blob.S3.Presign.PresignedUrl,
      Blob.S3.Presign.presignGet endpoint object
        (Blob.S3.Presign.Credentials.of accessKey secret sessionToken)
        epochSeconds expiresSeconds #[] = .ok result ∧
      signedNames = "host" ∧
      (pairs.toList.filter (fun pair => pair.1 == "X-Amz-Expires")).length = 1 ∧
      (pairs.toList.filter (fun pair => pair.1 == "X-Amz-Signature")).length = 0 ∧
      List.Perm (Blob.SigV4.sortPairs
        (pairs.toList.map fun (name, value) =>
          (Blob.SigV4.uriEncode name, Blob.SigV4.uriEncode value)))
        (pairs.toList.map fun (name, value) =>
          (Blob.SigV4.uriEncode name, Blob.SigV4.uriEncode value)) ∧
      result.render =
        ({ baseUrl with query := .raw (
          unsignedQuery ++ "&X-Amz-Signature=" ++
            Blob.SigV4.signature credentials timestamp endpoint.region endpoint.service
              canonical) }).render := by
  dsimp only
  have hCanon : ∀ (v : String),
      (Blob.SigV4.canonicalHeaders #[("host", v)]).2 = "host" := by
    intro v
    have hHost : ("host".toLower) = "host" := by
      apply String.toList_injective
      show (String.map Char.toLower "host").toList = "host".toList
      rw [String.toList_map,
          show ("host" : String) = String.ofList ['h','o','s','t'] from rfl,
          String.toList_ofList]
      decide
    rw [show (Blob.SigV4.canonicalHeaders #[("host", v)]).2 = "host".toLower from rfl, hHost]
  have hEq : Blob.S3.Presign.presignGet endpoint object
      (Blob.S3.Presign.Credentials.of accessKey secret sessionToken)
      epochSeconds expiresSeconds #[] =
      presignGetBody endpoint object .get accessKey secret sessionToken epochSeconds
        expiresSeconds := rfl
  have hguard :
      ((expiresSeconds == 0) || decide (expiresSeconds > 604800)) = false := by
    have h1 : expiresSeconds ≠ 0 := by omega
    have h2 : ¬ expiresSeconds > 604800 := by omega
    rw [beq_eq_false_iff_ne.mpr h1, decide_eq_false_iff_not.mpr h2]
    rfl
  cases sessionToken with
  | none =>
      let base : Array (String × String) := #[
        ("X-Amz-Algorithm", "AWS4-HMAC-SHA256"),
        ("X-Amz-Credential", accessKey ++ "/" ++
          Blob.SigV4.scope { date := date, time := time } endpoint.region endpoint.service),
        ("X-Amz-Date", ({ date := date, time := time } : Blob.SigV4.Timestamp).amzDate),
        ("X-Amz-Expires", toString expiresSeconds),
        ("X-Amz-SignedHeaders", (Blob.SigV4.canonicalHeaders
          #[("host", Blob.SigV4.authority (Blob.S3.objectUrl endpoint object))]).2)]
      let impl : Blob.S3.Presign.PresignedUrl :=
        ⟨{ Blob.S3.objectUrl endpoint object with query := .raw (
          Blob.SigV4.canonicalQuery base ++ "&X-Amz-Signature=" ++
          Blob.SigV4.signature
            { accessKeyId := accessKey, secretAccessKey := secret, sessionToken := none }
            { date := date, time := time } endpoint.region endpoint.service
            (Blob.SigV4.canonicalRequest Http.Method.get.toString
              (if (Blob.S3.objectUrl endpoint object).path.isEmpty then "/"
               else (Blob.S3.objectUrl endpoint object).path)
              (Blob.SigV4.canonicalQuery base)
              (Blob.SigV4.canonicalHeaders
                #[("host", Blob.SigV4.authority (Blob.S3.objectUrl endpoint object))]).1
              (Blob.SigV4.canonicalHeaders
                #[("host", Blob.SigV4.authority (Blob.S3.objectUrl endpoint object))]).2
              "UNSIGNED-PAYLOAD")) }⟩
      refine ⟨impl, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · rw [hEq]
        unfold presignGetBody
        rw [hDate, hTime, hguard]
        rfl
      · exact hCanon _
      · rfl
      · rfl
      · exact (sortPairs_sorted_permutation _).1
      · dsimp only [impl]
        simp only [Array.append_empty]
        unfold Blob.SigV4.canonicalRequest
        simp only [String.append_assoc, base]
        rfl
  | some token =>
      let base : Array (String × String) := #[
        ("X-Amz-Algorithm", "AWS4-HMAC-SHA256"),
        ("X-Amz-Credential", accessKey ++ "/" ++
          Blob.SigV4.scope { date := date, time := time } endpoint.region endpoint.service),
        ("X-Amz-Date", ({ date := date, time := time } : Blob.SigV4.Timestamp).amzDate),
        ("X-Amz-Expires", toString expiresSeconds),
        ("X-Amz-SignedHeaders", (Blob.SigV4.canonicalHeaders
          #[("host", Blob.SigV4.authority (Blob.S3.objectUrl endpoint object))]).2)]
      let impl : Blob.S3.Presign.PresignedUrl :=
        ⟨{ Blob.S3.objectUrl endpoint object with query := .raw (
          Blob.SigV4.canonicalQuery (base.push ("X-Amz-Security-Token", token)) ++
          "&X-Amz-Signature=" ++
          Blob.SigV4.signature
            { accessKeyId := accessKey, secretAccessKey := secret, sessionToken := some token }
            { date := date, time := time } endpoint.region endpoint.service
            (Blob.SigV4.canonicalRequest Http.Method.get.toString
              (if (Blob.S3.objectUrl endpoint object).path.isEmpty then "/"
               else (Blob.S3.objectUrl endpoint object).path)
              (Blob.SigV4.canonicalQuery (base.push ("X-Amz-Security-Token", token)))
              (Blob.SigV4.canonicalHeaders
                #[("host", Blob.SigV4.authority (Blob.S3.objectUrl endpoint object))]).1
              (Blob.SigV4.canonicalHeaders
                #[("host", Blob.SigV4.authority (Blob.S3.objectUrl endpoint object))]).2
              "UNSIGNED-PAYLOAD")) }⟩
      refine ⟨impl, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · rw [hEq]
        unfold presignGetBody
        rw [hDate, hTime, hguard]
        rfl
      · exact hCanon _
      · rfl
      · rfl
      · exact (sortPairs_sorted_permutation _).1
      · dsimp only [impl]
        simp only [Array.push_eq_append]
        unfold Blob.SigV4.canonicalRequest
        simp only [String.append_assoc, base]
        rfl

-- The B7C1 published GET vector: instant `1369353600` is `20130524T000000Z`, and the one-day
-- lifetime is inside S3's seven-day presign cap, so `presignGet_exact` applies to the published
-- values rather than only to symbolic ones.
example :
    Blob.Time.dateStamp 1369353600 = some "20130524" ∧
      Blob.Time.timeStamp 1369353600 = some "000000" ∧
      (1 ≤ 86400 ∧ 86400 ≤ 604800) := by
  exact ⟨rfl, rfl, by decide⟩

example :
    ∃ result : Blob.S3.Presign.PresignedUrl,
      Blob.S3.Presign.presignGet
        { host := "s3.amazonaws.com", region := "us-east-1", pathStyle := false }
        { bucket := "examplebucket", key := "test.txt" }
        (Blob.S3.Presign.Credentials.of "AKIAIOSFODNN7EXAMPLE"
          "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY" none)
        1369353600 86400 #[] = .ok result := by
  obtain ⟨result, hPresign, _⟩ :=
    Blob.Proof.SigV4.presignGet_exact
      { host := "s3.amazonaws.com", region := "us-east-1", pathStyle := false }
      { bucket := "examplebucket", key := "test.txt" }
      "AKIAIOSFODNN7EXAMPLE" "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"
      none 1369353600 86400 "20130524" "000000" (by rfl) (by rfl) (by decide)
  exact ⟨result, hPresign⟩

theorem presignPut_exact (endpoint : Blob.S3.Endpoint) (object : Blob.S3.ObjectRef)
    (accessKey secret : String) (sessionToken : Option String)
    (epochSeconds expiresSeconds : Nat) (date time : String)
    (hDate : Blob.Time.dateStamp epochSeconds = some date)
    (hTime : Blob.Time.timeStamp epochSeconds = some time)
    (hExpiry : 1 ≤ expiresSeconds ∧ expiresSeconds ≤ 604800) :
    let credentials : Blob.SigV4.Credentials :=
      { accessKeyId := accessKey, secretAccessKey := secret, sessionToken := sessionToken }
    let timestamp : Blob.SigV4.Timestamp := { date := date, time := time }
    let baseUrl := Blob.S3.objectUrl endpoint object
    let (headersBlock, signedNames) := Blob.SigV4.canonicalHeaders
      #[("host", Blob.SigV4.authority baseUrl)]
    let pairs : Array (String × String) :=
      #[("X-Amz-Algorithm", "AWS4-HMAC-SHA256"),
        ("X-Amz-Credential", accessKey ++ "/" ++
          Blob.SigV4.scope timestamp endpoint.region endpoint.service),
        ("X-Amz-Date", timestamp.amzDate),
        ("X-Amz-Expires", toString expiresSeconds),
        ("X-Amz-SignedHeaders", signedNames)] ++
        (match sessionToken with
         | some token => #[("X-Amz-Security-Token", token)]
         | none => #[])
    let uri := if baseUrl.path.isEmpty then "/" else baseUrl.path
    let unsignedQuery := Blob.SigV4.canonicalQuery pairs
    let canonical := Http.Method.put.toString ++ "\n" ++ uri ++ "\n" ++
      unsignedQuery ++ "\n" ++ headersBlock ++ "\n" ++ signedNames ++
      "\nUNSIGNED-PAYLOAD"
    ∃ result : Blob.S3.Presign.PresignedUrl,
      Blob.S3.Presign.presignPut endpoint object
        (Blob.S3.Presign.Credentials.of accessKey secret sessionToken)
        epochSeconds expiresSeconds #[] = .ok result ∧
      signedNames = "host" ∧
      (pairs.toList.filter (fun pair => pair.1 == "X-Amz-Expires")).length = 1 ∧
      (pairs.toList.filter (fun pair => pair.1 == "X-Amz-Signature")).length = 0 ∧
      List.Perm (Blob.SigV4.sortPairs
        (pairs.toList.map fun (name, value) =>
          (Blob.SigV4.uriEncode name, Blob.SigV4.uriEncode value)))
        (pairs.toList.map fun (name, value) =>
          (Blob.SigV4.uriEncode name, Blob.SigV4.uriEncode value)) ∧
      result.render =
        ({ baseUrl with query := .raw (
          unsignedQuery ++ "&X-Amz-Signature=" ++
            Blob.SigV4.signature credentials timestamp endpoint.region endpoint.service
              canonical) }).render := by
  dsimp only
  have hCanon : ∀ (v : String),
      (Blob.SigV4.canonicalHeaders #[("host", v)]).2 = "host" := by
    intro v
    have hHost : ("host".toLower) = "host" := by
      apply String.toList_injective
      show (String.map Char.toLower "host").toList = "host".toList
      rw [String.toList_map,
          show ("host" : String) = String.ofList ['h','o','s','t'] from rfl,
          String.toList_ofList]
      decide
    rw [show (Blob.SigV4.canonicalHeaders #[("host", v)]).2 = "host".toLower from rfl, hHost]
  have hEq : Blob.S3.Presign.presignPut endpoint object
      (Blob.S3.Presign.Credentials.of accessKey secret sessionToken)
      epochSeconds expiresSeconds #[] =
      presignGetBody endpoint object .put accessKey secret sessionToken epochSeconds
        expiresSeconds := rfl
  have hguard :
      ((expiresSeconds == 0) || decide (expiresSeconds > 604800)) = false := by
    have h1 : expiresSeconds ≠ 0 := by omega
    have h2 : ¬ expiresSeconds > 604800 := by omega
    rw [beq_eq_false_iff_ne.mpr h1, decide_eq_false_iff_not.mpr h2]
    rfl
  cases sessionToken with
  | none =>
      let base : Array (String × String) := #[
        ("X-Amz-Algorithm", "AWS4-HMAC-SHA256"),
        ("X-Amz-Credential", accessKey ++ "/" ++
          Blob.SigV4.scope { date := date, time := time } endpoint.region endpoint.service),
        ("X-Amz-Date", ({ date := date, time := time } : Blob.SigV4.Timestamp).amzDate),
        ("X-Amz-Expires", toString expiresSeconds),
        ("X-Amz-SignedHeaders", (Blob.SigV4.canonicalHeaders
          #[("host", Blob.SigV4.authority (Blob.S3.objectUrl endpoint object))]).2)]
      let impl : Blob.S3.Presign.PresignedUrl :=
        ⟨{ Blob.S3.objectUrl endpoint object with query := .raw (
          Blob.SigV4.canonicalQuery base ++ "&X-Amz-Signature=" ++
          Blob.SigV4.signature
            { accessKeyId := accessKey, secretAccessKey := secret, sessionToken := none }
            { date := date, time := time } endpoint.region endpoint.service
            (Blob.SigV4.canonicalRequest Http.Method.put.toString
              (if (Blob.S3.objectUrl endpoint object).path.isEmpty then "/"
               else (Blob.S3.objectUrl endpoint object).path)
              (Blob.SigV4.canonicalQuery base)
              (Blob.SigV4.canonicalHeaders
                #[("host", Blob.SigV4.authority (Blob.S3.objectUrl endpoint object))]).1
              (Blob.SigV4.canonicalHeaders
                #[("host", Blob.SigV4.authority (Blob.S3.objectUrl endpoint object))]).2
              "UNSIGNED-PAYLOAD")) }⟩
      refine ⟨impl, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · rw [hEq]
        unfold presignGetBody
        rw [hDate, hTime, hguard]
        rfl
      · exact hCanon _
      · rfl
      · rfl
      · exact (sortPairs_sorted_permutation _).1
      · dsimp only [impl]
        simp only [Array.append_empty]
        unfold Blob.SigV4.canonicalRequest
        simp only [String.append_assoc, base]
        rfl
  | some token =>
      let base : Array (String × String) := #[
        ("X-Amz-Algorithm", "AWS4-HMAC-SHA256"),
        ("X-Amz-Credential", accessKey ++ "/" ++
          Blob.SigV4.scope { date := date, time := time } endpoint.region endpoint.service),
        ("X-Amz-Date", ({ date := date, time := time } : Blob.SigV4.Timestamp).amzDate),
        ("X-Amz-Expires", toString expiresSeconds),
        ("X-Amz-SignedHeaders", (Blob.SigV4.canonicalHeaders
          #[("host", Blob.SigV4.authority (Blob.S3.objectUrl endpoint object))]).2)]
      let impl : Blob.S3.Presign.PresignedUrl :=
        ⟨{ Blob.S3.objectUrl endpoint object with query := .raw (
          Blob.SigV4.canonicalQuery (base.push ("X-Amz-Security-Token", token)) ++
          "&X-Amz-Signature=" ++
          Blob.SigV4.signature
            { accessKeyId := accessKey, secretAccessKey := secret, sessionToken := some token }
            { date := date, time := time } endpoint.region endpoint.service
            (Blob.SigV4.canonicalRequest Http.Method.put.toString
              (if (Blob.S3.objectUrl endpoint object).path.isEmpty then "/"
               else (Blob.S3.objectUrl endpoint object).path)
              (Blob.SigV4.canonicalQuery (base.push ("X-Amz-Security-Token", token)))
              (Blob.SigV4.canonicalHeaders
                #[("host", Blob.SigV4.authority (Blob.S3.objectUrl endpoint object))]).1
              (Blob.SigV4.canonicalHeaders
                #[("host", Blob.SigV4.authority (Blob.S3.objectUrl endpoint object))]).2
              "UNSIGNED-PAYLOAD")) }⟩
      refine ⟨impl, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · rw [hEq]
        unfold presignGetBody
        rw [hDate, hTime, hguard]
        rfl
      · exact hCanon _
      · rfl
      · rfl
      · exact (sortPairs_sorted_permutation _).1
      · dsimp only [impl]
        simp only [Array.push_eq_append]
        unfold Blob.SigV4.canonicalRequest
        simp only [String.append_assoc, base]
        rfl

-- The B7C1 published PUT example: the same object, credential, and one-day lifetime as the GET
-- vector, signed with method `PUT`, so `presignPut_exact` applies to the published values rather
-- than only to symbolic ones.
example :
    ∃ result : Blob.S3.Presign.PresignedUrl,
      Blob.S3.Presign.presignPut
        { host := "s3.amazonaws.com", region := "us-east-1", pathStyle := false }
        { bucket := "examplebucket", key := "test.txt" }
        (Blob.S3.Presign.Credentials.of "AKIAIOSFODNN7EXAMPLE"
          "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY" none)
        1369353600 86400 #[] = .ok result := by
  obtain ⟨result, hPresign, _⟩ :=
    Blob.Proof.SigV4.presignPut_exact
      { host := "s3.amazonaws.com", region := "us-east-1", pathStyle := false }
      { bucket := "examplebucket", key := "test.txt" }
      "AKIAIOSFODNN7EXAMPLE" "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"
      none 1369353600 86400 "20130524" "000000" (by rfl) (by rfl) (by decide)
  exact ⟨result, hPresign⟩

/-- One header append, transcribed from the private signer step so this file can reason about the
`Authorization` field the public `signRequest` returns. The proof-local mirror stays
non-theorem and unexported. -/
private def addHeader (request : Http.Request) (name value : String) :
    Except String Http.Request := do
  let header ←
    match Http.Header.of? name value with
    | .ok header => pure header
    | .error _ => throw s!"the signer produced an invalid header {name}"
  pure { request with headers := request.headers.push header }

section

open Blob.SigV4

/-- The signing step after the payload hash is selected: query canonicalization, header
collection, signature, and the four appended headers. It is the public signer's tail at the same
arguments, kept local so the proof can relate it to `signRequest` by `rfl`. -/
private def tail (input : Input) (payloadHash : String) : Except String Http.Request := do
  let pairs ← queryPairs input.request.url.query
  let mut signedPairs : Array (String × String) := #[("host", authority input.request.url)]
  for header in input.request.headers do
    if shouldSign header.name then
      signedPairs := signedPairs.push (header.name, header.value)
  signedPairs := signedPairs.push ("x-amz-date", input.timestamp.amzDate)
  signedPairs := signedPairs.push ("x-amz-content-sha256", payloadHash)
  match input.credentials.sessionToken with
  | some token => signedPairs := signedPairs.push ("x-amz-security-token", token)
  | none => pure ()
  let (headersBlock, signedNames) := canonicalHeaders signedPairs
  let uri := if input.request.url.path.isEmpty then "/" else input.request.url.path
  let canonical := canonicalRequest input.request.method.toString uri
    (canonicalQuery pairs) headersBlock signedNames payloadHash
  let signatureText := signature input.credentials input.timestamp input.region input.service
    canonical
  let authorized := authorization input.credentials input.timestamp input.region input.service
    signedNames signatureText
  let request ← addHeader input.request "x-amz-date" input.timestamp.amzDate
  let request ← addHeader request "x-amz-content-sha256" payloadHash
  let request ←
    match input.credentials.sessionToken with
    | some token => addHeader request "x-amz-security-token" token
    | none => pure request
  addHeader request "Authorization" authorized

/-- A proof-local transcription of the public signer, including the payload-hash selection.
`signRequestMirror_eq` below checks it equal to `Blob.SigV4.signRequest` by `rfl`. -/
private def signRequestMirror (input : Input) : Except String Http.Request := do
  let payloadHash ←
    match input.payloadHash with
    | some hash => pure hash
    | none =>
        if input.unsignedPayload then pure "UNSIGNED-PAYLOAD"
        else
          match input.request.bodySource with
          | some _ =>
              throw "a source-backed request must supply payloadHash or select unsignedPayload; \
                the signer does not open the body source"
          | none => pure (Blob.Crypto.sha256Hex input.request.body)
  let pairs ← queryPairs input.request.url.query
  let mut signedPairs : Array (String × String) := #[("host", authority input.request.url)]
  for header in input.request.headers do
    if shouldSign header.name then
      signedPairs := signedPairs.push (header.name, header.value)
  signedPairs := signedPairs.push ("x-amz-date", input.timestamp.amzDate)
  signedPairs := signedPairs.push ("x-amz-content-sha256", payloadHash)
  match input.credentials.sessionToken with
  | some token => signedPairs := signedPairs.push ("x-amz-security-token", token)
  | none => pure ()
  let (headersBlock, signedNames) := canonicalHeaders signedPairs
  let uri := if input.request.url.path.isEmpty then "/" else input.request.url.path
  let canonical := canonicalRequest input.request.method.toString uri
    (canonicalQuery pairs) headersBlock signedNames payloadHash
  let signatureText := signature input.credentials input.timestamp input.region input.service
    canonical
  let authorized := authorization input.credentials input.timestamp input.region input.service
    signedNames signatureText
  let request ← addHeader input.request "x-amz-date" input.timestamp.amzDate
  let request ← addHeader request "x-amz-content-sha256" payloadHash
  let request ←
    match input.credentials.sessionToken with
    | some token => addHeader request "x-amz-security-token" token
    | none => pure request
  addHeader request "Authorization" authorized

end

/-- The lowercase hexadecimal digit at `n`, mirrored from the private helper inside
`Blob.Crypto.hexLower` so this file can prove the signer's generated `Authorization` value is a
valid header value. The mirror is a non-theorem definition and is not exported. -/
private def hexDigitProof (n : Nat) : Char :=
  if n < 10 then Char.ofNat (48 + n) else Char.ofNat (87 + n)

/-- A proof-local transcription of `Blob.Crypto.hexLower`. `hexLowerProof_eq` below checks it
equal to the public hash formatter by `rfl`, so the character-safety argument covers the string
the signer actually validates. -/
private def hexLowerProof (bytes : ByteArray) : String := Id.run do
  let mut out : Array Char := #[]
  for i in [0:bytes.size] do
    let b := bytes[i]!.toNat
    out := out.push (hexDigitProof (b / 16))
    out := out.push (hexDigitProof (b % 16))
  return String.ofList out.toList

set_option maxHeartbeats 2000000 in
theorem signRequest_authorization_exact (input : Blob.SigV4.Input)
    (pairs : Array (String × String)) (payloadHash : String) (result : Http.Request)
    (hQuery : Blob.SigV4.queryPairs input.request.url.query = .ok pairs)
    (hPayload :
      match input.payloadHash with
      | some hash => payloadHash = hash
      | none =>
          if input.unsignedPayload then payloadHash = "UNSIGNED-PAYLOAD"
          else
            match input.request.bodySource with
            | some _ => False
            | none => payloadHash = Blob.Crypto.sha256Hex input.request.body)
    (hNoAuthorization :
      ∀ header ∈ input.request.headers.toList,
        header.name.toLower ≠ "authorization")
    (hResult : Blob.SigV4.signRequest input = .ok result) :
    let selectedHeaders := input.request.headers.filter
      (fun header => Blob.SigV4.shouldSign header.name)
    let selectedPairs := selectedHeaders.map
      (fun header => (header.name, header.value))
    let signedPairs : Array (String × String) :=
      #[("host", Blob.SigV4.authority input.request.url)] ++ selectedPairs ++
        #[("x-amz-date", input.timestamp.amzDate),
          ("x-amz-content-sha256", payloadHash)] ++
        (match input.credentials.sessionToken with
         | some token => #[("x-amz-security-token", token)]
         | none => #[])
    let (headersBlock, signedNames) := Blob.SigV4.canonicalHeaders signedPairs
    let uri := if input.request.url.path.isEmpty then "/" else input.request.url.path
    let canonical := Blob.SigV4.canonicalRequest input.request.method.toString uri
      (Blob.SigV4.canonicalQuery pairs) headersBlock signedNames payloadHash
    let signatureText := Blob.SigV4.signature input.credentials input.timestamp
      input.region input.service canonical
    let authorizationText := Blob.SigV4.authorization input.credentials input.timestamp
      input.region input.service signedNames signatureText
    result.url = input.request.url ∧
      (result.headers.toList.filter
        (fun header => header.name.toLower == "authorization")).length = 1 ∧
      (∀ header ∈ result.headers.toList,
        header.name.toLower = "authorization" →
          header.value = authorizationText) ∧
      (∀ hNames : (signedPairs.toList.map
          (fun pair => pair.1.toLower)).Nodup,
        let normalized := signedPairs.toList.map fun (name, value) =>
          (name.toLower, Blob.SigV4.canonicalizeValue value)
        let sorted := Blob.SigV4.sortPairs normalized
        let (block, names) := Blob.SigV4.canonicalHeaders signedPairs
        List.Perm sorted normalized ∧
          List.Pairwise
            (fun a b => Blob.SigV4.pairLt a b = true ∨ a = b) sorted ∧
          block = String.join
            (sorted.map fun (name, value) => name ++ ":" ++ value ++ "\n") ∧
          names = String.intercalate ";" (sorted.map Prod.fst) ∧
          (sorted.map Prod.fst).Nodup) := by
  have bind_ok_inv : ∀ {ε α β : Type} (ma : Except ε α) (f : α → Except ε β) {b : β},
      Except.bind ma f = .ok b → ∃ a, ma = .ok a ∧ f a = .ok b := by
    intro ε α β ma f b h
    cases ma with
    | error e =>
        have h' : Except.error e = Except.ok b := h
        cases h'
    | ok a => exact ⟨a, rfl, h⟩
  have of?_inv : ∀ {name value : String} {hdr : Http.Header},
      Http.Header.of? name value = .ok hdr → hdr.name = name ∧ hdr.value = value := by
    intro name value hdr h
    unfold Http.Header.of? at h
    split at h
    · cases h
    · cases h
      exact ⟨rfl, rfl⟩
  have addHeader_ok : ∀ {request : Http.Request} {name value : String} {out : Http.Request},
      addHeader request name value = .ok out →
      ∃ hdr, Http.Header.of? name value = .ok hdr ∧
        out.headers = request.headers.push hdr ∧ out.url = request.url ∧
        hdr.name = name ∧ hdr.value = value := by
    intro request name value out h
    unfold addHeader at h
    rcases hd : Http.Header.of? name value with _ | hdr
    · rw [hd] at h
      dsimp only at h
      cases h
    · rw [hd] at h
      injection h with h
      subst out
      exact ⟨hdr, rfl, rfl, rfl, of?_inv hd⟩
  have forIn_mirror_eq : ∀ (headers : Array Http.Header) (init : Array (String × String)),
      ((forIn headers init fun (header : Http.Header) __s =>
          if Blob.SigV4.shouldSign header.name = true then
            pure (ForInStep.yield (__s.push (header.name, header.value)))
          else pure (ForInStep.yield __s)) : Except String (Array (String × String))) =
        .ok (init ++ (headers.filter (fun header => Blob.SigV4.shouldSign header.name)).map
          (fun header => (header.name, header.value))) := by
    intro headers init
    simp only [← apply_ite]
    rw [Array.forIn_pure_yield_eq_foldl]
    rw [← Array.foldl_filter]
    rw [Array.foldl_push_eq_append (w := rfl)]
    rfl
  have filter_authorization_snoc : ∀ (hs : List Http.Header) (h : Http.Header),
      (∀ x ∈ hs, x.name.toLower ≠ "authorization") →
      h.name.toLower = "authorization" →
      ((hs ++ [h]).filter (fun x => x.name.toLower == "authorization")) = [h] := by
    intro hs h hNot hH
    rw [List.filter_append]
    have hnil : hs.filter (fun x => x.name.toLower == "authorization") = [] := by
      apply List.filter_eq_nil_iff.mpr
      intro x hx
      have hx' := hNot x hx
      simp [hx']
    rw [hnil]
    simp [hH]
  have authorization_header_unique : ∀ (hs : List Http.Header) (hAuth : Http.Header),
      (∀ x ∈ hs, x.name.toLower ≠ "authorization") →
      hAuth.name.toLower = "authorization" →
      ((hs ++ [hAuth]).filter (fun h => h.name.toLower == "authorization")).length = 1 ∧
      (∀ h ∈ hs ++ [hAuth], h.name.toLower = "authorization" → h.value = hAuth.value) := by
    intro hs hAuth hNot hName
    constructor
    · rw [filter_authorization_snoc hs hAuth hNot hName]
      rfl
    · intro h hx hh
      rw [List.mem_append, List.mem_singleton] at hx
      rcases hx with hx | rfl
      · exact absurd hh (hNot h hx)
      · rfl
  have date_lower : ("x-amz-date".toLower) = "x-amz-date" := by
    apply String.toList_injective
    show (String.map Char.toLower "x-amz-date").toList = "x-amz-date".toList
    rw [String.toList_map,
        show ("x-amz-date" : String) =
          String.ofList ['x','-','a','m','z','-','d','a','t','e'] from rfl,
        String.toList_ofList]
    decide
  have hash_lower : ("x-amz-content-sha256".toLower) = "x-amz-content-sha256" := by
    apply String.toList_injective
    show (String.map Char.toLower "x-amz-content-sha256").toList = "x-amz-content-sha256".toList
    rw [String.toList_map,
        show ("x-amz-content-sha256" : String) =
          String.ofList ['x','-','a','m','z','-','c','o','n','t','e','n','t','-','s','h','a','2','5','6'] from rfl,
        String.toList_ofList]
    decide
  have token_lower : ("x-amz-security-token".toLower) = "x-amz-security-token" := by
    apply String.toList_injective
    show (String.map Char.toLower "x-amz-security-token").toList = "x-amz-security-token".toList
    rw [String.toList_map,
        show ("x-amz-security-token" : String) =
          String.ofList ['x','-','a','m','z','-','s','e','c','u','r','i','t','y','-','t','o','k','e','n'] from rfl,
        String.toList_ofList]
    decide
  have date_lower_ne : ("x-amz-date".toLower) ≠ "authorization" := by
    rw [date_lower]; decide
  have hash_lower_ne : ("x-amz-content-sha256".toLower) ≠ "authorization" := by
    rw [hash_lower]; decide
  have token_lower_ne : ("x-amz-security-token".toLower) ≠ "authorization" := by
    rw [token_lower]; decide
  have auth_lower : ("Authorization".toLower) = "authorization" := by
    apply String.toList_injective
    show (String.map Char.toLower "Authorization").toList = "authorization".toList
    rw [String.toList_map,
        show ("Authorization" : String) =
          String.ofList ['A','u','t','h','o','r','i','z','a','t','i','o','n'] from rfl,
        String.toList_ofList,
        show ("authorization" : String) =
          String.ofList ['a','u','t','h','o','r','i','z','a','t','i','o','n'] from rfl,
        String.toList_ofList]
    decide
  have tail_exact : ∀ (input : Blob.SigV4.Input) (pairs : Array (String × String))
      (payloadHash : String) (result : Http.Request),
      Blob.SigV4.queryPairs input.request.url.query = .ok pairs →
      (∀ header ∈ input.request.headers.toList,
        header.name.toLower ≠ "authorization") →
      tail input payloadHash = .ok result →
      let selectedHeaders := input.request.headers.filter
        (fun header => Blob.SigV4.shouldSign header.name)
      let selectedPairs := selectedHeaders.map
        (fun header => (header.name, header.value))
      let signedPairs : Array (String × String) :=
        #[("host", Blob.SigV4.authority input.request.url)] ++ selectedPairs ++
          #[("x-amz-date", input.timestamp.amzDate),
            ("x-amz-content-sha256", payloadHash)] ++
          (match input.credentials.sessionToken with
           | some token => #[("x-amz-security-token", token)]
           | none => #[])
      let (headersBlock, signedNames) := Blob.SigV4.canonicalHeaders signedPairs
      let uri := if input.request.url.path.isEmpty then "/" else input.request.url.path
      let canonical := Blob.SigV4.canonicalRequest input.request.method.toString uri
        (Blob.SigV4.canonicalQuery pairs) headersBlock signedNames payloadHash
      let signatureText := Blob.SigV4.signature input.credentials input.timestamp
        input.region input.service canonical
      let authorizationText := Blob.SigV4.authorization input.credentials input.timestamp
        input.region input.service signedNames signatureText
      result.url = input.request.url ∧
      (result.headers.toList.filter
        (fun header => header.name.toLower == "authorization")).length = 1 ∧
      (∀ header ∈ result.headers.toList,
        header.name.toLower = "authorization" →
          header.value = authorizationText) := by
    intro input pairs payloadHash result hQuery hNoAuthorization h
    dsimp only
    unfold tail at h
    rw [hQuery] at h
    rcases bind_ok_inv (Except.ok pairs) _ h with ⟨pr, hpr, h2⟩
    cases hpr
    rcases bind_ok_inv _ _ h2 with ⟨s, hs, h3⟩
    rw [forIn_mirror_eq] at hs
    cases hs
    rcases st : input.credentials.sessionToken with _ | token
    · rw [st] at h3
      dsimp only at h3 ⊢
      rcases bind_ok_inv _ _ h3 with ⟨r1, h1ok, h3'⟩
      rcases bind_ok_inv _ _ h3' with ⟨r2, h2ok, h3''⟩
      rcases addHeader_ok h1ok with ⟨hD, hdD, hhD, huD, hnD, hvD⟩
      rcases addHeader_ok h2ok with ⟨hH, hdH, hhH, huH, hnH, hvH⟩
      rcases addHeader_ok h3'' with ⟨hA, hdA, hhA, huA, hnA, hvA⟩
      have hSignedEq :
          ((#[("host", Blob.SigV4.authority input.request.url)] ++
              (input.request.headers.filter
                (fun header => Blob.SigV4.shouldSign header.name)).map
                (fun header => (header.name, header.value))).push
            ("x-amz-date", input.timestamp.amzDate)).push
            ("x-amz-content-sha256", payloadHash) =
          #[("host", Blob.SigV4.authority input.request.url)] ++
            (input.request.headers.filter
              (fun header => Blob.SigV4.shouldSign header.name)).map
              (fun header => (header.name, header.value)) ++
            #[("x-amz-date", input.timestamp.amzDate),
              ("x-amz-content-sha256", payloadHash)] := by
        rw [Array.push_eq_append, Array.push_eq_append, Array.append_assoc]
        rfl
      rw [hSignedEq] at hvA
      have hlist : result.headers.toList =
          (input.request.headers.toList ++ [hD, hH]) ++ [hA] := by
        rw [hhA, hhH, hhD]
        simp [Array.toList_push, List.append_assoc]
      have hDname : hD.name = "x-amz-date" := (of?_inv hdD).1
      have hHname : hH.name = "x-amz-content-sha256" := (of?_inv hdH).1
      have hAname : hA.name = "Authorization" := (of?_inv hdA).1
      have hNot : ∀ x ∈ input.request.headers.toList ++ [hD, hH],
          x.name.toLower ≠ "authorization" := by
        intro x hx
        rw [List.mem_append, List.mem_cons, List.mem_cons, List.mem_nil_iff] at hx
        rcases hx with hx | rfl | rfl | hx
        · exact hNoAuthorization x hx
        · rw [hDname]; exact date_lower_ne
        · rw [hHname]; exact hash_lower_ne
        · cases hx
      have hAName : hA.name.toLower = "authorization" := by
        rw [hAname]; exact auth_lower
      have hauth := authorization_header_unique
        (input.request.headers.toList ++ [hD, hH]) hA hNot hAName
      refine ⟨?_, ?_, ?_⟩
      · exact huA.trans (huH.trans huD)
      · rw [hlist]; exact hauth.1
      · rw [hlist]
        intro x hx hname
        exact (hauth.2 x hx hname).trans hvA
    · rw [st] at h3
      dsimp only at h3 ⊢
      rcases bind_ok_inv _ _ h3 with ⟨r1, h1ok, h3'⟩
      rcases bind_ok_inv _ _ h3' with ⟨r2, h2ok, h3''⟩
      rcases bind_ok_inv _ _ h3'' with ⟨r3, h3ok, h3'''⟩
      rcases addHeader_ok h1ok with ⟨hD, hdD, hhD, huD, hnD, hvD⟩
      rcases addHeader_ok h2ok with ⟨hH, hdH, hhH, huH, hnH, hvH⟩
      rcases addHeader_ok h3ok with ⟨hT, hdT, hhT, huT, hnT, hvT⟩
      rcases addHeader_ok h3''' with ⟨hA, hdA, hhA, huA, hnA, hvA⟩
      have hSignedEq :
          (((#[("host", Blob.SigV4.authority input.request.url)] ++
              (input.request.headers.filter
                (fun header => Blob.SigV4.shouldSign header.name)).map
                (fun header => (header.name, header.value))).push
            ("x-amz-date", input.timestamp.amzDate)).push
            ("x-amz-content-sha256", payloadHash)).push
            ("x-amz-security-token", token) =
          #[("host", Blob.SigV4.authority input.request.url)] ++
            (input.request.headers.filter
              (fun header => Blob.SigV4.shouldSign header.name)).map
              (fun header => (header.name, header.value)) ++
            #[("x-amz-date", input.timestamp.amzDate),
              ("x-amz-content-sha256", payloadHash)] ++
            #[("x-amz-security-token", token)] := by
        rw [Array.push_eq_append, Array.push_eq_append, Array.push_eq_append,
            Array.append_assoc, Array.append_assoc]
        rfl
      rw [hSignedEq] at hvA
      have hlist : result.headers.toList =
          (input.request.headers.toList ++ [hD, hH, hT]) ++ [hA] := by
        rw [hhA, hhT, hhH, hhD]
        simp [Array.toList_push, List.append_assoc]
      have hDname : hD.name = "x-amz-date" := (of?_inv hdD).1
      have hHname : hH.name = "x-amz-content-sha256" := (of?_inv hdH).1
      have hTname : hT.name = "x-amz-security-token" := (of?_inv hdT).1
      have hAname : hA.name = "Authorization" := (of?_inv hdA).1
      have hNot : ∀ x ∈ input.request.headers.toList ++ [hD, hH, hT],
          x.name.toLower ≠ "authorization" := by
        intro x hx
        rw [List.mem_append, List.mem_cons, List.mem_cons, List.mem_cons,
          List.mem_nil_iff] at hx
        rcases hx with hx | rfl | rfl | rfl | hx
        · exact hNoAuthorization x hx
        · rw [hDname]; exact date_lower_ne
        · rw [hHname]; exact hash_lower_ne
        · rw [hTname]; exact token_lower_ne
        · cases hx
      have hAName : hA.name.toLower = "authorization" := by
        rw [hAname]; exact auth_lower
      have hauth := authorization_header_unique
        (input.request.headers.toList ++ [hD, hH, hT]) hA hNot hAName
      refine ⟨?_, ?_, ?_⟩
      · exact huA.trans (huT.trans (huH.trans huD))
      · rw [hlist]; exact hauth.1
      · rw [hlist]
        intro x hx hname
        exact (hauth.2 x hx hname).trans hvA
  have signRequestMirror_eq : Blob.SigV4.signRequest = signRequestMirror := rfl
  have payload_to_tail : ∀ (input : Blob.SigV4.Input) (payloadHash : String)
      (result : Http.Request),
      (match input.payloadHash with
      | some hash => payloadHash = hash
      | none =>
          if input.unsignedPayload then payloadHash = "UNSIGNED-PAYLOAD"
          else
            match input.request.bodySource with
            | some _ => False
            | none => payloadHash = Blob.Crypto.sha256Hex input.request.body) →
      signRequestMirror input = .ok result →
      tail input payloadHash = .ok result := by
    intro input payloadHash result hPayload h
    unfold signRequestMirror at h
    rcases hp : input.payloadHash with _ | hash
    · rw [hp] at h
      dsimp only at h
      rw [hp] at hPayload
      dsimp only at hPayload
      by_cases hu : input.unsignedPayload
      · rw [if_pos hu] at h hPayload
        rcases bind_ok_inv (pure "UNSIGNED-PAYLOAD" : Except String String) _ h with
          ⟨ph, hph, h1⟩
        cases hph
        rw [← hPayload] at h1
        change tail input payloadHash = .ok result at h1
        exact h1
      · rw [if_neg hu] at h hPayload
        rcases hs : input.request.bodySource with _ | src
        · rw [hs] at h hPayload
          dsimp only at h hPayload
          rcases bind_ok_inv
            (pure (Blob.Crypto.sha256Hex input.request.body) : Except String String) _ h with
            ⟨ph, hph, h1⟩
          cases hph
          rw [← hPayload] at h1
          change tail input payloadHash = .ok result at h1
          exact h1
        · rw [hs] at hPayload
          dsimp only at hPayload
    · rw [hp] at h hPayload
      dsimp only at h hPayload
      rcases bind_ok_inv (pure hash : Except String String) _ h with ⟨ph, hph, h1⟩
      cases hph
      rw [← hPayload] at h1
      change tail input payloadHash = .ok result at h1
      exact h1
  have hMirror : signRequestMirror input = .ok result := by
    rw [← signRequestMirror_eq]
    exact hResult
  have hTail : tail input payloadHash = .ok result :=
    payload_to_tail input payloadHash result hPayload hMirror
  have hmain := tail_exact input pairs payloadHash result hQuery hNoAuthorization hTail
  dsimp only
  refine ⟨hmain.1, hmain.2.1, hmain.2.2, ?_⟩
  intro hNames
  exact canonicalHeaders_exact _ hNames

-- A concrete `GET` request exercises signing with an empty path, an out-of-order query, no prior
-- `Authorization` field, and an explicit unsigned payload hash. The public signer succeeds, keeps
-- the URL, and appends exactly one `Authorization` field whose value is `authorizationText`; unique
-- signed names establish the canonical header ordering, block, and names.
set_option maxHeartbeats 4000000 in
example :
    let credentials : Blob.SigV4.Credentials :=
      { accessKeyId := "AKIDEXAMPLE"
        secretAccessKey := "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY"
        sessionToken := none }
    let timestamp : Blob.SigV4.Timestamp := { date := "20150830", time := "123600" }
    let url : Http.Url :=
      { scheme := "https", host := "examplebucket.s3.amazonaws.com", port := none,
        path := "", query := .params #[("z", "2"), ("a", "1")] }
    let payloadHash : String := "UNSIGNED-PAYLOAD"
    let input : Blob.SigV4.Input :=
      { request :=
          { method := .get, url := url, headers := #[], body := .empty, bodySource := none }
        credentials := credentials, timestamp := timestamp, region := "us-east-1",
        service := "s3", payloadHash := some payloadHash, unsignedPayload := false }
    let pairs : Array (String × String) := #[("z", "2"), ("a", "1")]
    let selectedHeaders := input.request.headers.filter
      (fun header => Blob.SigV4.shouldSign header.name)
    let selectedPairs := selectedHeaders.map
      (fun header => (header.name, header.value))
    let signedPairs : Array (String × String) :=
      #[("host", Blob.SigV4.authority input.request.url)] ++ selectedPairs ++
        #[("x-amz-date", input.timestamp.amzDate),
          ("x-amz-content-sha256", payloadHash)] ++
        (match input.credentials.sessionToken with
         | some token => #[("x-amz-security-token", token)]
         | none => #[])
    let (headersBlock, signedNames) := Blob.SigV4.canonicalHeaders signedPairs
    let uri := if input.request.url.path.isEmpty then "/" else input.request.url.path
    let canonical := Blob.SigV4.canonicalRequest input.request.method.toString uri
      (Blob.SigV4.canonicalQuery pairs) headersBlock signedNames payloadHash
    let signatureText := Blob.SigV4.signature input.credentials input.timestamp
      input.region input.service canonical
    let authorizationText := Blob.SigV4.authorization input.credentials input.timestamp
      input.region input.service signedNames signatureText
    Blob.SigV4.queryPairs input.request.url.query = .ok pairs ∧
    (∀ header ∈ input.request.headers.toList,
      header.name.toLower ≠ "authorization") ∧
    payloadHash = "UNSIGNED-PAYLOAD" ∧
    ∃ result : Http.Request,
      Blob.SigV4.signRequest input = .ok result ∧
      result.url = input.request.url ∧
      (result.headers.toList.filter
        (fun header => header.name.toLower == "authorization")).length = 1 ∧
      (∀ header ∈ result.headers.toList,
        header.name.toLower = "authorization" →
          header.value = authorizationText) ∧
      (∀ hNames : (signedPairs.toList.map
          (fun pair => pair.1.toLower)).Nodup,
        let normalized := signedPairs.toList.map fun (name, value) =>
          (name.toLower, Blob.SigV4.canonicalizeValue value)
        let sorted := Blob.SigV4.sortPairs normalized
        let (block, names) := Blob.SigV4.canonicalHeaders signedPairs
        List.Perm sorted normalized ∧
          List.Pairwise
            (fun a b => Blob.SigV4.pairLt a b = true ∨ a = b) sorted ∧
          block = String.join
            (sorted.map fun (name, value) => name ++ ":" ++ value ++ "\n") ∧
          names = String.intercalate ";" (sorted.map Prod.fst) ∧
          (sorted.map Prod.fst).Nodup) := by
  let credentials : Blob.SigV4.Credentials :=
    { accessKeyId := "AKIDEXAMPLE"
      secretAccessKey := "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY"
      sessionToken := none }
  let timestamp : Blob.SigV4.Timestamp := { date := "20150830", time := "123600" }
  let url : Http.Url :=
    { scheme := "https", host := "examplebucket.s3.amazonaws.com", port := none,
      path := "", query := .params #[("z", "2"), ("a", "1")] }
  let payloadHash : String := "UNSIGNED-PAYLOAD"
  let input : Blob.SigV4.Input :=
    { request := { method := .get, url := url, headers := #[], body := .empty,
                   bodySource := none }
      credentials := credentials, timestamp := timestamp, region := "us-east-1",
      service := "s3", payloadHash := some payloadHash, unsignedPayload := false }
  let pairs : Array (String × String) := #[("z", "2"), ("a", "1")]
  let signedPairs : Array (String × String) :=
    #[("host", Blob.SigV4.authority input.request.url)] ++
      (input.request.headers.filter
        (fun header => Blob.SigV4.shouldSign header.name)).map
          (fun header => (header.name, header.value)) ++
      #[("x-amz-date", input.timestamp.amzDate),
        ("x-amz-content-sha256", payloadHash)] ++
      (match input.credentials.sessionToken with
       | some token => #[("x-amz-security-token", token)]
       | none => #[])
  let canonicalHeadersResult := Blob.SigV4.canonicalHeaders signedPairs
  let headersBlock := canonicalHeadersResult.1
  let signedNames := canonicalHeadersResult.2
  let uri := if input.request.url.path.isEmpty then "/" else input.request.url.path
  let canonical := Blob.SigV4.canonicalRequest input.request.method.toString uri
    (Blob.SigV4.canonicalQuery pairs) headersBlock signedNames payloadHash
  let signatureText := Blob.SigV4.signature input.credentials input.timestamp
    input.region input.service canonical
  let authorizationText := Blob.SigV4.authorization input.credentials input.timestamp
    input.region input.service signedNames signatureText
  have hHost : ("host".toLower) = "host" := by
    apply String.toList_injective
    show (String.map Char.toLower "host").toList = "host".toList
    rw [String.toList_map,
        show ("host" : String) = String.ofList ['h','o','s','t'] from rfl,
        String.toList_ofList]
    decide
  have hDate : ("x-amz-date".toLower) = "x-amz-date" := by
    apply String.toList_injective
    show (String.map Char.toLower "x-amz-date").toList = "x-amz-date".toList
    rw [String.toList_map,
        show ("x-amz-date" : String) =
          String.ofList ['x','-','a','m','z','-','d','a','t','e'] from rfl,
        String.toList_ofList]
    decide
  have hHash : ("x-amz-content-sha256".toLower) = "x-amz-content-sha256" := by
    apply String.toList_injective
    show (String.map Char.toLower "x-amz-content-sha256").toList =
      "x-amz-content-sha256".toList
    rw [String.toList_map,
        show ("x-amz-content-sha256" : String) =
          String.ofList ['x','-','a','m','z','-','c','o','n','t','e','n','t','-','s','h','a','2','5','6'] from rfl,
        String.toList_ofList]
    decide
  have hnames : ∀ pair ∈ (#[("host", Blob.SigV4.authority input.request.url),
      ("x-amz-date", input.timestamp.amzDate),
      ("x-amz-content-sha256", payloadHash)] : Array (String × String)).toList,
      pair.1.toLower.toList.all Http.isFieldValueChar = true := by
    intro pair hpair
    simp at hpair
    rcases hpair with rfl | rfl | rfl
    · rw [hHost]; decide
    · rw [hDate]; decide
    · rw [hHash]; decide
  have list_intercalate_safe (sep : List Char) (l : List (List Char))
      (hsep : sep.all Http.isFieldValueChar = true)
      (hl : ∀ s ∈ l, s.all Http.isFieldValueChar = true) :
      (List.intercalate sep l).all Http.isFieldValueChar = true := by
    unfold List.intercalate
    rw [List.all_flatten]
    have h : (List.intersperse sep l).all
        (fun s => s.all Http.isFieldValueChar) = true := by
      induction l with
      | nil => simp
      | cons x xs ih =>
          cases xs with
          | nil => simpa [List.intersperse_singleton] using hl x (by simp)
          | cons y ys =>
              rw [List.intersperse_cons_cons, List.all_cons, List.all_cons]
              rw [hl x (by simp), hsep]
              simp only [Bool.true_and]
              exact ih (fun s hs => hl s (by simp [hs]))
    exact h
  have intercalate_safe (sep : String) (l : List String)
      (hsep : sep.toList.all Http.isFieldValueChar = true)
      (hl : ∀ s ∈ l, s.toList.all Http.isFieldValueChar = true) :
      (String.intercalate sep l).toList.all Http.isFieldValueChar = true := by
    rw [String.toList_intercalate]
    exact list_intercalate_safe sep.toList (l.map String.toList) hsep
      (by
        intro s hs
        rw [List.mem_map] at hs
        obtain ⟨t, ht, rfl⟩ := hs
        exact hl t ht)
  have canonicalHeaders_names_safe (pairs : Array (String × String))
      (hUnique : (pairs.toList.map fun pair => pair.1.toLower).Nodup)
      (hnames : ∀ pair ∈ pairs.toList,
        pair.1.toLower.toList.all Http.isFieldValueChar = true) :
      (Blob.SigV4.canonicalHeaders pairs).2.toList.all Http.isFieldValueChar = true := by
    unfold Blob.SigV4.canonicalHeaders
    dsimp only
    apply intercalate_safe
    · decide
    · intro s hs
      rw [List.mem_map] at hs
      obtain ⟨pair, hpair, rfl⟩ := hs
      have hperm := (Blob.Proof.SigV4.canonicalHeaders_exact pairs hUnique).1.mem_iff.mp hpair
      rw [List.mem_map] at hperm
      obtain ⟨orig, horig, hpairEq⟩ := hperm
      rw [← hpairEq]
      dsimp only
      exact hnames orig horig
  have charOfNat_toNat (n : Nat) (hn : n < 55296) :
      (Char.ofNat n).toNat = n := by
    unfold Char.ofNat
    have hvalid : n.isValidChar := by
      unfold Nat.isValidChar
      omega
    rw [dif_pos hvalid]
    simp only [Char.ofNatAux, Char.toNat_mk, UInt32.toNat]
    exact BitVec.toNat_ofNatLT n _
  have hexDigitProof_safe (n : Nat) (hn : n < 16) :
      Http.isFieldValueChar (hexDigitProof n) = true := by
    unfold hexDigitProof
    by_cases h : n < 10
    · rw [if_pos h]
      unfold Http.isFieldValueChar
      rw [charOfNat_toNat (48 + n) (by omega)]
      simp
      omega
    · rw [if_neg h]
      unfold Http.isFieldValueChar
      rw [charOfNat_toNat (87 + n) (by omega)]
      simp
      omega
  have hexLowerProof_safe (bytes : ByteArray) :
      (hexLowerProof bytes).toList.all Http.isFieldValueChar = true := by
    have hfold : ∀ (l : List Nat) (out : Array Char),
        out.toList.all Http.isFieldValueChar = true →
        (List.foldl (fun b a =>
          (b.push (hexDigitProof (bytes[a]!.toNat / 16))).push
            (hexDigitProof (bytes[a]!.toNat % 16))) out l).toList.all
          Http.isFieldValueChar = true := by
      intro l
      induction l with
      | nil => intro out hout; simpa using hout
      | cons a as ih =>
          intro out hout
          simp only [List.foldl_cons]
          apply ih
          have hb : bytes[a]!.toNat < 256 := by
            have := UInt8.toNat_lt bytes[a]!
            simpa using this
          rw [Array.toList_push, Array.toList_push, List.all_append, List.all_append]
          simp only [List.all_cons, List.all_nil, Bool.true_and, Bool.and_true]
          rw [hexDigitProof_safe _ (by omega), hexDigitProof_safe _ (by omega)]
          simpa using hout
    unfold hexLowerProof
    simp only [Id.run]
    rw [Std.Legacy.Range.forIn_eq_forIn_range']
    rw [List.forIn_pure_yield_eq_foldl]
    change (String.ofList (List.foldl
      (fun b a => (b.push (hexDigitProof (bytes[a]!.toNat / 16))).push
        (hexDigitProof (bytes[a]!.toNat % 16))) #[] (List.range' [:bytes.size].start
          [:bytes.size].size [:bytes.size].step)).toList).toList.all
      Http.isFieldValueChar = true
    rw [String.toList_ofList]
    exact hfold _ #[] rfl
  have authorization_safe (credentials : Blob.SigV4.Credentials)
      (timestamp : Blob.SigV4.Timestamp) (region service signedNames signatureText : String)
      (hAccess : credentials.accessKeyId.toList.all Http.isFieldValueChar = true)
      (hScope : (Blob.SigV4.scope timestamp region service).toList.all
        Http.isFieldValueChar = true)
      (hSigned : signedNames.toList.all Http.isFieldValueChar = true)
      (hSig : signatureText.toList.all Http.isFieldValueChar = true) :
      (Blob.SigV4.authorization credentials timestamp region service signedNames
        signatureText).toList.all Http.isFieldValueChar = true := by
    unfold Blob.SigV4.authorization
    simp only [String.toList_append, List.all_append]
    simp [hAccess, hScope, hSigned, hSig]
    decide
  have signedPairs_eq : signedPairs =
      #[("host", Blob.SigV4.authority input.request.url),
        ("x-amz-date", input.timestamp.amzDate),
        ("x-amz-content-sha256", payloadHash)] := by
    simp [signedPairs, input, credentials]
  have hnamesSigned : ∀ pair ∈ signedPairs.toList,
      pair.1.toLower.toList.all Http.isFieldValueChar = true := by
    intro pair hpair
    rw [signedPairs_eq] at hpair
    exact hnames pair hpair
  have hNamesEq : signedPairs.toList.map
      (fun pair => pair.1.toLower) =
      ["host", "x-amz-date", "x-amz-content-sha256"] := by
    simp [signedPairs_eq, hHost, hDate, hHash]
  have hNames : (signedPairs.toList.map
      (fun pair => pair.1.toLower)).Nodup := by
    rw [hNamesEq]
    decide
  have hSignedSafe : signedNames.toList.all Http.isFieldValueChar = true := by
    dsimp only [signedNames, canonicalHeadersResult]
    exact canonicalHeaders_names_safe signedPairs hNames hnamesSigned
  have hAccess : credentials.accessKeyId.toList.all Http.isFieldValueChar = true := by
    decide
  have hScope : (Blob.SigV4.scope timestamp input.region input.service).toList.all
      Http.isFieldValueChar = true := by
    unfold Blob.SigV4.scope
    simp only [String.toList_append, List.all_append]
    decide
  have hSig : signatureText.toList.all Http.isFieldValueChar = true := by
    unfold signatureText Blob.SigV4.signature
    rw [show Blob.Crypto.hexLower = hexLowerProof from rfl]
    exact hexLowerProof_safe _
  have hAuthSafe : authorizationText.toList.all Http.isFieldValueChar = true := by
    unfold authorizationText
    exact authorization_safe _ _ _ _ _ _ hAccess hScope hSignedSafe hSig
  have hAuthExists : ∃ hA : Http.Header,
      Http.Header.of? "Authorization" authorizationText = .ok hA := by
    have hval : Http.Header.validateNameValue "Authorization" authorizationText = .ok () := by
      have hEmpty : "Authorization".isEmpty = false := by rfl
      unfold Http.Header.validateNameValue
      simp [hEmpty, hAuthSafe]
      unfold Http.isTokenChar
      decide
    unfold Http.Header.of?
    rw [hval]
    exact ⟨_, rfl⟩
  obtain ⟨hA, hAok⟩ := hAuthExists
  have hAuthorizationMirror :
      Blob.SigV4.authorization input.credentials input.timestamp input.region input.service
        (Blob.SigV4.canonicalHeaders signedPairs).2
        (Blob.SigV4.signature input.credentials input.timestamp input.region input.service
          (Blob.SigV4.canonicalRequest input.request.method.toString uri
            (Blob.SigV4.canonicalQuery pairs)
            (Blob.SigV4.canonicalHeaders signedPairs).1
            (Blob.SigV4.canonicalHeaders signedPairs).2 payloadHash)) = authorizationText := by
    rfl
  have hAokMirror : Http.Header.of? "Authorization"
      (Blob.SigV4.authorization input.credentials input.timestamp input.region input.service
        (Blob.SigV4.canonicalHeaders signedPairs).2
        (Blob.SigV4.signature input.credentials input.timestamp input.region input.service
          (Blob.SigV4.canonicalRequest input.request.method.toString uri
            (Blob.SigV4.canonicalQuery pairs)
            (Blob.SigV4.canonicalHeaders signedPairs).1
            (Blob.SigV4.canonicalHeaders signedPairs).2 payloadHash))) = .ok hA := by
    rw [hAuthorizationMirror]
    exact hAok
  rw [signedPairs_eq] at hAokMirror
  simp [input, credentials, timestamp, url, payloadHash, pairs, uri] at hAokMirror
  have hMirrorEq : Blob.SigV4.signRequest = signRequestMirror := rfl
  have header_of_valid (name value : String)
      (hvalid : Http.Header.validateNameValue name value = .ok ()) :
      ∃ hdr, Http.Header.of? name value = .ok hdr := by
    unfold Http.Header.of?
    rw [hvalid]
    exact ⟨_, rfl⟩
  have hDvalid : Http.Header.validateNameValue "x-amz-date"
      input.timestamp.amzDate = .ok () := by
    simp [Http.Header.validateNameValue, Http.isTokenChar, Http.isFieldValueChar,
      Blob.SigV4.Timestamp.amzDate, input, timestamp]
  obtain ⟨hD, hDok⟩ := header_of_valid _ _ hDvalid
  have hHvalid : Http.Header.validateNameValue "x-amz-content-sha256"
      payloadHash = .ok () := by
    simp [Http.Header.validateNameValue, Http.isTokenChar, Http.isFieldValueChar,
      payloadHash]
  obtain ⟨hH, hHok⟩ := header_of_valid _ _ hHvalid
  let result : Http.Request :=
    { method := .get, url := url,
      headers := (((#[] : Array Http.Header).push hD).push hH).push hA,
      body := .empty, bodySource := none }
  have hSign : Blob.SigV4.signRequest input = .ok result := by
    rw [hMirrorEq]
    unfold signRequestMirror
    simp [addHeader, hDok, hHok, hAokMirror, result, input, credentials,
      timestamp, url, payloadHash, Blob.SigV4.queryPairs,
      Bind.bind, Except.bind, Pure.pure, Except.pure]
  refine ⟨?_, ?_, ?_, result, hSign, ?_⟩
  · rfl
  · intro header hx
    simp at hx
  · rfl
  have hmain := Blob.Proof.SigV4.signRequest_authorization_exact input pairs payloadHash result
    rfl rfl (by intro header hx; simp [input] at hx) hSign
  have hF3Concrete := hmain.2.2.2 hNames
  refine ⟨hmain.1, hmain.2.1, hmain.2.2.1, ?_⟩
  intro _
  exact hF3Concrete

end Blob.Proof.SigV4
