/-
  Formal statements for the listing cursor.

  `pageKeys` and `pagesKeys` flatten decoded pages to their object keys. The prefix and ordering
  statements are conditional on the server contract for the supplied pages: the client keeps the
  keys each page carried and filters nothing locally, so the guarantees are stated as explicit
  assumptions on those pages rather than as properties of the request path.

  `ServerProgressTrace` links each supplied page to the request token that asked for it and
  requires the next request to use exactly the marker the previous truncated page returned.
  `runCursorTrace` runs the production pure transition `Blob.S3.List.cursorTransition` over such
  a linked trace, and `cursorTransition_finishes_on_server_progress_trace` states that the run
  emits every supplied page in order and ends in the terminal state.

  These statements cover the pure state transition only. Nothing here proves that `Cursor.next`
  sends those options, decodes a response, invokes the transition, or reattaches its
  client/bucket, and nothing here proves that a server returns a finite trace.
-/
import Blob.S3.List
import Init.Data.List.Pairwise

namespace Blob.Proof.List

/-- The object keys one page carries, in the order the page lists them. -/
def pageKeys (page : Blob.S3.ListPage) : List String :=
  page.objects.toList.map (fun object => object.key)

/-- The object keys of a page sequence, concatenated page by page. -/
def pagesKeys (pages : List Blob.S3.ListPage) : List String :=
  pages.flatMap pageKeys

/-- Every key a server-supplied page sequence carries starts with the requested prefix, provided
each supplied page honors the prefix filter. -/
theorem pages_keys_respect_server_prefix
    («prefix» : String) (pages : List Blob.S3.ListPage)
    (hPrefix : ∀ page ∈ pages, ∀ object ∈ page.objects.toList,
      ∃ suffix : String, object.key = «prefix» ++ suffix) :
    ∀ key ∈ pagesKeys pages, ∃ suffix : String, key = «prefix» ++ suffix := by
  rw [pagesKeys, List.forall_mem_flatMap]
  intro page hpage key hkey
  simp only [pageKeys, List.mem_map] at hkey
  obtain ⟨object, hobject, rfl⟩ := hkey
  exact hPrefix page hpage object hobject

/-- Two supplied pages carry the distinct keys `photos/2024/a` and `photos/2024/b`; flattening
them yields exactly those keys, and each has the explicit suffix `2024/a` or `2024/b` under the
requested `photos/` prefix. -/
example :
    let pages : List Blob.S3.ListPage :=
      [{ objects := #[{ key := "photos/2024/a", etag := "\"a\"", size := 1, lastModified := "2026-01-01T00:00:00Z" }] },
       { objects := #[{ key := "photos/2024/b", etag := "\"b\"", size := 2, lastModified := "2026-01-01T00:00:01Z" }] }]
    pagesKeys pages = ["photos/2024/a", "photos/2024/b"] ∧
      (∀ key ∈ pagesKeys pages, ∃ suffix : String, key = "photos/" ++ suffix) := by
  dsimp only
  refine ⟨by decide, ?_⟩
  apply pages_keys_respect_server_prefix
  intro page hpage object hobject
  simp only [List.mem_cons, List.mem_nil_iff, or_false] at hpage
  rcases hpage with rfl | rfl
  · simp only [List.mem_singleton] at hobject
    subst hobject
    exact ⟨"2024/a", rfl⟩
  · simp only [List.mem_singleton] at hobject
    subst hobject
    exact ⟨"2024/b", rfl⟩

/-- A server-supplied page sequence whose pages are strictly ordered internally, and whose keys
are strictly ordered across page pairs, flattens to a strictly ordered key list and therefore
carries no duplicate key. -/
theorem pages_keys_strictlySorted_and_nodup
    (pages : List Blob.S3.ListPage)
    (hWithinPage : ∀ page ∈ pages,
      (pageKeys page).Pairwise (fun left right => left < right))
    (hAcrossPages : (pages.map pageKeys).Pairwise
      (fun earlier later =>
        ∀ earlierKey ∈ earlier, ∀ laterKey ∈ later,
          earlierKey < laterKey)) :
    (pagesKeys pages).Pairwise (fun left right => left < right) ∧
      (pagesKeys pages).Nodup := by
  have hStrict : (pagesKeys pages).Pairwise (fun left right => left < right) := by
    rw [pagesKeys, List.pairwise_flatMap]
    exact ⟨hWithinPage, List.pairwise_map.mp hAcrossPages⟩
  refine ⟨hStrict, ?_⟩
  exact hStrict.imp (fun {a b} h heq => by
    rw [heq] at h
    exact String.lt_irrefl b h)

/-- Two supplied pages carry the keys `["a", "b"]` and `["c", "d"]`; each page is strictly
ordered, every key of the earlier page is less than every key of the later page, and the
flattened key list is therefore `["a", "b", "c", "d"]`, strictly ordered and duplicate-free. -/
example :
    let pages : List Blob.S3.ListPage :=
      [{ objects := #[{ key := "a", etag := "\"a\"", size := 1, lastModified := "2026-01-01T00:00:00Z" },
                       { key := "b", etag := "\"b\"", size := 2, lastModified := "2026-01-01T00:00:01Z" }] },
       { objects := #[{ key := "c", etag := "\"c\"", size := 3, lastModified := "2026-01-01T00:00:02Z" },
                       { key := "d", etag := "\"d\"", size := 4, lastModified := "2026-01-01T00:00:03Z" }] }]
    pagesKeys pages = ["a", "b", "c", "d"] ∧
      (pagesKeys pages).Pairwise (fun left right => left < right) ∧
      (pagesKeys pages).Nodup := by
  dsimp only
  refine ⟨by decide, ?_⟩
  apply pages_keys_strictlySorted_and_nodup
  · intro page hpage
    simp only [List.mem_cons, List.mem_nil_iff, or_false] at hpage
    rcases hpage with rfl | rfl <;> decide
  · decide

/-- A finite request-linked trace of supplied pages. Every entry names the continuation token
with which it was requested, which must be the state's current token, and the production
transition must emit that page. A truncated page must carry a non-empty marker different from
the token that asked for it, the state adopts it, and the next entry must request it. A
non-truncated page ends the trace and leaves a terminal state. Older markers may recur; no
global token-freshness condition is imposed. -/
def ServerProgressTrace (state : Blob.S3.List.CursorState) :
    List (Option String × Blob.S3.ListPage) → Prop
  | [] => state.done = true
  | (requestedToken, page) :: rest =>
      state.done = false ∧
        requestedToken = state.options.continuationToken ∧
        ∃ nextState,
          Blob.S3.List.cursorTransition state page =
            .ok (some (page, nextState)) ∧
          (if page.isTruncated then
            ∃ marker,
              page.nextContinuationToken = some marker ∧
              marker ≠ "" ∧
              marker ≠ requestedToken.getD "" ∧
              nextState.options.continuationToken = some marker ∧
              nextState.done = false ∧
              match rest with
              | (nextRequestedToken, _) :: _ =>
                  nextRequestedToken = some marker ∧
                    ServerProgressTrace nextState rest
              | [] => False
          else
            rest = [] ∧ nextState.done = true)

/-- Run the production pure transition over a supplied trace, collecting the emitted pages and
the final state. A transition error stops the run; a terminal transition consumes the remaining
trace. -/
def runCursorTrace (state : Blob.S3.List.CursorState) :
    List (Option String × Blob.S3.ListPage) →
      Except Blob.S3.List.Error
        (List Blob.S3.ListPage × Blob.S3.List.CursorState)
  | [] => .ok ([], state)
  | (_, page) :: rest =>
      match Blob.S3.List.cursorTransition state page with
      | .error error => .error error
      | .ok none => .ok ([], state)
      | .ok (some (emitted, next)) =>
          match runCursorTrace next rest with
          | .error error => .error error
          | .ok (emittedRest, final) =>
              .ok (emitted :: emittedRest, final)

/-- Under the stated server prefix and ordering assumptions, a linked finite progress trace runs
to completion: the pure transition emits every supplied page in order, the final state is
terminal, the emitted keys are duplicate-free, and they all carry the requested prefix. -/
theorem cursorTransition_finishes_on_server_progress_trace
    («prefix» : String) (initial : Blob.S3.List.CursorState)
    (trace : List (Option String × Blob.S3.ListPage))
    (hActive : initial.done = false)
    (hRequestedPrefix : initial.options.keyPrefix = some «prefix»)
    (hTrace : ServerProgressTrace initial trace)
    (hPrefix : ∀ page ∈ trace.map Prod.snd, ∀ object ∈ page.objects.toList,
      ∃ suffix : String, object.key = «prefix» ++ suffix)
    (hWithinPage : ∀ page ∈ trace.map Prod.snd,
      (pageKeys page).Pairwise (fun left right => left < right))
    (hAcrossPages : ((trace.map Prod.snd).map pageKeys).Pairwise
      (fun earlier later =>
        ∀ earlierKey ∈ earlier, ∀ laterKey ∈ later,
          earlierKey < laterKey)) :
    ∃ final : Blob.S3.List.CursorState,
      runCursorTrace initial trace =
        .ok (trace.map Prod.snd, final) ∧
      final.done = true ∧
      (pagesKeys (trace.map Prod.snd)).Nodup ∧
      (∀ key ∈ pagesKeys (trace.map Prod.snd),
        ∃ suffix : String, key = «prefix» ++ suffix) := by
  have hRun : ∀ (trace : List (Option String × Blob.S3.ListPage))
      (state : Blob.S3.List.CursorState),
      ServerProgressTrace state trace →
        ∃ final : Blob.S3.List.CursorState,
          runCursorTrace state trace = .ok (trace.map Prod.snd, final) ∧
            final.done = true := by
    have hStep : ∀ (state : Blob.S3.List.CursorState) (requestedToken : Option String)
        (page : Blob.S3.ListPage) (rest : List (Option String × Blob.S3.ListPage))
        (next final : Blob.S3.List.CursorState),
        Blob.S3.List.cursorTransition state page = .ok (some (page, next)) →
          runCursorTrace next rest = .ok (rest.map Prod.snd, final) →
            runCursorTrace state ((requestedToken, page) :: rest) =
              .ok (page :: rest.map Prod.snd, final) := by
      intro state requestedToken page rest next final hTrans hRest
      simp only [runCursorTrace, hTrans, hRest]
    intro trace
    induction trace with
    | nil =>
        intro state hTrace
        exact ⟨state, rfl, hTrace⟩
    | cons head tail ih =>
        intro state hTrace
        obtain ⟨requestedToken, page⟩ := head
        unfold ServerProgressTrace at hTrace
        obtain ⟨_, _, nextState, hTrans, hLink⟩ := hTrace
        cases hTrunc : page.isTruncated with
        | true =>
            simp only [hTrunc] at hLink
            obtain ⟨marker, hToken, hNe, hNeRequested, hContinuation, hNextDone,
              hRestLink⟩ := hLink
            cases tail with
            | nil => exact hRestLink.elim
            | cons nextEntry tail' =>
                obtain ⟨nextRequested, nextPage⟩ := nextEntry
                obtain ⟨hNextRequested, hTrace'⟩ := hRestLink
                obtain ⟨final, hRunRest, hFinalDone⟩ := ih nextState hTrace'
                exact ⟨final, hStep state requestedToken page
                  ((nextRequested, nextPage) :: tail') nextState final hTrans hRunRest,
                  hFinalDone⟩
        | false =>
            simp only [hTrunc] at hLink
            obtain ⟨hTailNil, hNextDone⟩ := hLink
            subst hTailNil
            exact ⟨nextState, hStep state requestedToken page [] nextState nextState
              hTrans rfl, hNextDone⟩
  obtain ⟨final, hRunAll, hFinalDone⟩ := hRun trace initial hTrace
  have hNodup : (pagesKeys (trace.map Prod.snd)).Nodup :=
    (pages_keys_strictlySorted_and_nodup (trace.map Prod.snd)
      hWithinPage hAcrossPages).2
  exact ⟨final, hRunAll, hFinalDone, hNodup,
    pages_keys_respect_server_prefix «prefix» (trace.map Prod.snd) hPrefix⟩

/-- A concrete progress instance: the initial state requests the `photos/` prefix from
`photos/2024/`, the first two pages are truncated and return `token-A` and `token-B`, and the last
page is complete. The linked trace satisfies the transition and marker premises, and the production
transition emits all three pages in order and ends in the terminal state. -/
example :
    let pageA : Blob.S3.ListPage :=
      { objects := #[{ key := "photos/2024/a", etag := "\"a\"", size := 1, lastModified := "2026-01-01T00:00:00Z" }],
        isTruncated := true, nextContinuationToken := some "token-A" }
    let pageB : Blob.S3.ListPage :=
      { objects := #[{ key := "photos/2024/b", etag := "\"b\"", size := 2, lastModified := "2026-01-01T00:00:01Z" }],
        isTruncated := true, nextContinuationToken := some "token-B" }
    let pageC : Blob.S3.ListPage :=
      { objects := #[{ key := "photos/2024/c", etag := "\"c\"", size := 3, lastModified := "2026-01-01T00:00:02Z" }] }
    let initial : Blob.S3.List.CursorState :=
      { options := { keyPrefix := some "photos/", startAfter := some "photos/2024/" } }
    let trace : List (Option String × Blob.S3.ListPage) :=
      [(none, pageA), (some "token-A", pageB), (some "token-B", pageC)]
    let terminal : Blob.S3.List.CursorState :=
      { options := { keyPrefix := some "photos/", continuationToken := some "token-B" }, done := true }
    ServerProgressTrace initial trace ∧
      initial.done = false ∧
      initial.options.keyPrefix = some "photos/" ∧
      (∀ page ∈ trace.map Prod.snd, ∀ object ∈ page.objects.toList,
        ∃ suffix : String, object.key = "photos/" ++ suffix) ∧
      (∀ page ∈ trace.map Prod.snd,
        (pageKeys page).Pairwise (fun left right => left < right)) ∧
      ((trace.map Prod.snd).map pageKeys).Pairwise
        (fun earlier later =>
          ∀ earlierKey ∈ earlier, ∀ laterKey ∈ later, earlierKey < laterKey) ∧
      runCursorTrace initial trace = .ok ([pageA, pageB, pageC], terminal) ∧
      terminal.done = true ∧
      (pagesKeys [pageA, pageB, pageC]).Nodup ∧
      (∀ key ∈ pagesKeys [pageA, pageB, pageC],
        ∃ suffix : String, key = "photos/" ++ suffix) := by
  dsimp only
  let pageA : Blob.S3.ListPage :=
    { objects := #[{ key := "photos/2024/a", etag := "\"a\"", size := 1, lastModified := "2026-01-01T00:00:00Z" }],
      isTruncated := true, nextContinuationToken := some "token-A" }
  let pageB : Blob.S3.ListPage :=
    { objects := #[{ key := "photos/2024/b", etag := "\"b\"", size := 2, lastModified := "2026-01-01T00:00:01Z" }],
      isTruncated := true, nextContinuationToken := some "token-B" }
  let pageC : Blob.S3.ListPage :=
    { objects := #[{ key := "photos/2024/c", etag := "\"c\"", size := 3, lastModified := "2026-01-01T00:00:02Z" }] }
  let initial : Blob.S3.List.CursorState :=
    { options := { keyPrefix := some "photos/", startAfter := some "photos/2024/" } }
  let trace : List (Option String × Blob.S3.ListPage) :=
    [(none, pageA), (some "token-A", pageB), (some "token-B", pageC)]
  let terminal : Blob.S3.List.CursorState :=
    { options := { keyPrefix := some "photos/", continuationToken := some "token-B" }, done := true }
  change ServerProgressTrace initial trace ∧
    initial.done = false ∧
    initial.options.keyPrefix = some "photos/" ∧
    (∀ page ∈ [pageA, pageB, pageC], ∀ object ∈ page.objects.toList,
      ∃ suffix : String, object.key = "photos/" ++ suffix) ∧
    (∀ page ∈ [pageA, pageB, pageC],
      (pageKeys page).Pairwise (fun left right => left < right)) ∧
    (([pageA, pageB, pageC]).map pageKeys).Pairwise
      (fun earlier later =>
        ∀ earlierKey ∈ earlier, ∀ laterKey ∈ later, earlierKey < laterKey) ∧
    runCursorTrace initial trace = .ok ([pageA, pageB, pageC], terminal) ∧
    terminal.done = true ∧
    (pagesKeys [pageA, pageB, pageC]).Nodup ∧
    (∀ key ∈ pagesKeys [pageA, pageB, pageC],
      ∃ suffix : String, key = "photos/" ++ suffix)
  have hkeys : pagesKeys [pageA, pageB, pageC] =
      ["photos/2024/a", "photos/2024/b", "photos/2024/c"] := rfl
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · unfold ServerProgressTrace
    refine ⟨rfl, rfl, ?_⟩
    refine ⟨{ options := { keyPrefix := some "photos/", continuationToken := some "token-A" } }, rfl, ?_⟩
    refine ⟨"token-A", rfl, by decide, by decide, rfl, rfl, ?_⟩
    refine ⟨rfl, ?_⟩
    unfold ServerProgressTrace
    refine ⟨rfl, rfl, ?_⟩
    refine ⟨{ options := { keyPrefix := some "photos/", continuationToken := some "token-B" } }, rfl, ?_⟩
    refine ⟨"token-B", rfl, by decide, by decide, rfl, rfl, ?_⟩
    refine ⟨rfl, ?_⟩
    unfold ServerProgressTrace
    refine ⟨rfl, rfl, ?_⟩
    refine ⟨terminal, rfl, ?_⟩
    exact ⟨rfl, rfl⟩
  · rfl
  · rfl
  · intro page hpage object hobject
    simp only [List.mem_cons, List.mem_nil_iff, or_false] at hpage
    rcases hpage with rfl | rfl | rfl
    · simp only [pageA, List.mem_singleton] at hobject
      subst hobject
      exact ⟨"2024/a", rfl⟩
    · simp only [pageB, List.mem_singleton] at hobject
      subst hobject
      exact ⟨"2024/b", rfl⟩
    · simp only [pageC, List.mem_singleton] at hobject
      subst hobject
      exact ⟨"2024/c", rfl⟩
  · intro page hpage
    simp only [List.mem_cons, List.mem_nil_iff, or_false] at hpage
    rcases hpage with rfl | rfl | rfl <;> decide
  · decide
  · rfl
  · rfl
  · rw [hkeys]
    decide
  · intro key hkey
    rw [hkeys] at hkey
    simp only [List.mem_cons, List.mem_nil_iff, or_false] at hkey
    rcases hkey with rfl | rfl | rfl
    · exact ⟨"2024/a", rfl⟩
    · exact ⟨"2024/b", rfl⟩
    · exact ⟨"2024/c", rfl⟩

end Blob.Proof.List
