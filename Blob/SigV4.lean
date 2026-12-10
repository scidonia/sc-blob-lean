/-
  AWS Signature Version 4, as values over `Http.Request`.

  The signer is pure: the caller supplies the credential, the timestamp, the region, and the
  payload hash, and receives a request whose headers carry the signature. Nothing here reads a
  clock, a socket, or a native crypto library. That is what lets the canonicalization be checked
  against published vectors and, later, reasoned about.

  S3 is the service this signer targets. Two S3-specific choices are deliberate and are the
  usual source of `SignatureDoesNotMatch`:

  * the canonical URI is the request path **as already encoded**, encoded once rather than
    twice. `Http.Url.path` stores the encoded path, so it is used verbatim.
  * a presigned S3 URL signs the literal `UNSIGNED-PAYLOAD`, not the body digest, and signs only
    `host` unless the caller adds headers.

  The canonical query sorts by encoded name, then encoded value. `Query.params` supplies the
  constructing form; a `Query.raw` string cannot be re-canonicalized without changing its bytes,
  so a signed request refuses it rather than guessing.
-/
import Http.Value
import Http.Wire
import Http.Time
import ScCrypto

namespace Blob.SigV4

open Http

/-! ## Inputs -/

/-- One access key. A temporary credential carries a session token, which joins the signed
headers as `x-amz-security-token`. The value is bearer material: `Repr` is redacted rather than
derived, so printing a credential or a structure that holds one cannot disclose the key, secret,
or token. -/
structure Credentials where
  accessKeyId : String
  secretAccessKey : String
  sessionToken : Option String := none

/-- Credentials stay out of `Repr`: the access key, secret key, and session token are all
bearer material, so only the type is named. -/
instance : Repr Credentials where
  reprPrec _ _ := "<credentials redacted>"

/-- The request time. SigV4 uses `YYYYMMDD'T'HHMMSS'Z'` and the credential scope uses
`YYYYMMDD`; keeping the two fields explicit means no date arithmetic is hidden in the signer. A
production client derives both from one instant in UTC. -/
structure Timestamp where
  date : String
  time : String
deriving Repr, BEq

/-- The request timestamp for an explicit instant, taken from the shared ISO 8601 basic UTC
stamp. The date is the stamp's leading `YYYYMMDD` and the time its `HHMMSS`, so both fields name
the one instant; an instant past the four-digit-year range yields `none`. -/
def Timestamp.ofEpoch? (epochSeconds : Nat) : Option Timestamp :=
  (Http.Time.iso8601Basic epochSeconds).map fun stamp =>
    { date := (stamp.take 8).toString
      time := ((stamp.drop 9).take 6).toString }

/-- The `YYYYMMDD'T'HHMMSS'Z'` spelling. -/
def Timestamp.amzDate (t : Timestamp) : String := t.date ++ "T" ++ t.time ++ "Z"

/-- The credential scope `YYYYMMDD/region/service/aws4_request`. -/
def scope (t : Timestamp) (region service : String) : String :=
  t.date ++ "/" ++ region ++ "/" ++ service ++ "/aws4_request"

/-! ## Encoding -/

/-- AWS `UriEncode`: every byte except the RFC 3986 unreserved set, uppercase hex escapes, and
a space as `%20`. `Http.percentEncode` already has exactly those rules, including the uppercase
hex digits and `~` left unencoded. -/
def uriEncode (s : String) : String := Http.percentEncode s

/-- Lexicographic comparison over code points. For valid UTF-8 this agrees with byte order,
which is what AWS compares after encoding; the encoded forms are ASCII. -/
private def stringLt : List Char → List Char → Bool
  | [], [] => false
  | [], _ :: _ => true
  | _ :: _, [] => false
  | a :: as, b :: bs =>
      if a.toNat < b.toNat then true
      else if b.toNat < a.toNat then false
      else stringLt as bs

/-- Canonical pair order: encoded name, then encoded value. -/
def pairLt (a b : String × String) : Bool :=
  stringLt a.1.toList b.1.toList ||
    (a.1 == b.1 && stringLt a.2.toList b.2.toList)

/-- Insert one pair into an already ordered list. -/
private def insertPair (p : String × String) : List (String × String) → List (String × String)
  | [] => [p]
  | q :: qs => if pairLt p q then p :: q :: qs else q :: insertPair p qs

/-- Insertion sort over canonical pair order. -/
def sortPairs : List (String × String) → List (String × String)
  | [] => []
  | p :: ps => insertPair p (sortPairs ps)

private theorem mem_insertPair (p q : String × String) (ps : List (String × String)) :
    q ∈ insertPair p ps ↔ q = p ∨ q ∈ ps := by
  induction ps with
  | nil => simp [insertPair]
  | cons r rs ih =>
      by_cases h : pairLt p r
      · simp [insertPair, h]
      · simp [insertPair, h, ih]
        constructor
        · intro hq
          rcases hq with hq | hq | hq
          · exact Or.inr (Or.inl hq)
          · exact Or.inl hq
          · exact Or.inr (Or.inr hq)
        · intro hq
          rcases hq with hq | hq | hq
          · exact Or.inr (Or.inl hq)
          · exact Or.inl hq
          · exact Or.inr (Or.inr hq)

private theorem stringLt_irrefl (s : List Char) : stringLt s s = false := by
  induction s with
  | nil => rfl
  | cons a as ih =>
      simp only [stringLt]
      rw [ite_eq_right (Nat.lt_irrefl a.toNat), ite_eq_right (Nat.lt_irrefl a.toNat)]
      exact ih

example : stringLt "a".toList "a".toList = false := by
  decide

private theorem stringLt_trans (s : List Char) :
    ∀ t u : List Char, stringLt s t = true → stringLt t u = true →
      stringLt s u = true := by
  induction s with
  | nil =>
      intro t u h1 h2
      cases t <;> cases u <;> simp [stringLt] at h1 h2 ⊢
  | cons a as ih =>
      intro t u h1 h2
      cases t with
      | nil => simp [stringLt] at h1
      | cons b bs =>
          cases u with
          | nil => simp [stringLt] at h2
          | cons c cs =>
              simp only [stringLt] at h1 h2 ⊢
              by_cases hab : a.toNat < b.toNat
              · rw [ite_eq_left hab] at h1
                by_cases hbc : b.toNat < c.toNat
                · rw [ite_eq_left (Nat.lt_trans hab hbc)]
                · rw [ite_eq_right hbc] at h2
                  by_cases hcb : c.toNat < b.toNat
                  · rw [ite_eq_left hcb] at h2
                    simp at h2
                  · rw [ite_eq_right hcb] at h2
                    have hceq : b.toNat = c.toNat :=
                      Nat.le_antisymm (Nat.le_of_not_lt hcb) (Nat.le_of_not_lt hbc)
                    have hac : a.toNat < c.toNat := by
                      rw [← hceq]
                      exact hab
                    rw [ite_eq_left hac]
              · rw [ite_eq_right hab] at h1
                by_cases hba : b.toNat < a.toNat
                · rw [ite_eq_left hba] at h1
                  simp at h1
                · rw [ite_eq_right hba] at h1
                  have hab' : a.toNat = b.toNat :=
                    Nat.le_antisymm (Nat.le_of_not_lt hba) (Nat.le_of_not_lt hab)
                  by_cases hbc : b.toNat < c.toNat
                  · have hac : a.toNat < c.toNat := by
                      rw [hab']
                      exact hbc
                    rw [ite_eq_left hac]
                  · rw [ite_eq_right hbc] at h2
                    by_cases hcb : c.toNat < b.toNat
                    · rw [ite_eq_left hcb] at h2
                      simp at h2
                    · rw [ite_eq_right hcb] at h2
                      have hceq : b.toNat = c.toNat :=
                        Nat.le_antisymm (Nat.le_of_not_lt hcb) (Nat.le_of_not_lt hbc)
                      have hac : ¬ a.toNat < c.toNat := by
                        rw [hab', hceq]
                        exact Nat.lt_irrefl c.toNat
                      have hca : ¬ c.toNat < a.toNat := by
                        rw [← hceq, ← hab']
                        exact Nat.lt_irrefl a.toNat
                      rw [ite_eq_right hac, ite_eq_right hca]
                      exact ih bs cs h1 h2

example :
    stringLt "a".toList "b".toList = true ∧
      stringLt "b".toList "c".toList = true ∧
      stringLt "a".toList "c".toList = true := by
  decide

private theorem stringLt_eq_of_false (s : List Char) :
    ∀ t : List Char, stringLt s t = false → stringLt t s = false → s = t := by
  induction s with
  | nil =>
      intro t h1 h2
      cases t with
      | nil => rfl
      | cons b bs => simp [stringLt] at h1
  | cons a as ih =>
      intro t h1 h2
      cases t with
      | nil => simp [stringLt] at h2
      | cons b bs =>
          simp only [stringLt] at h1 h2
          by_cases hab : a.toNat < b.toNat
          · rw [ite_eq_left hab] at h1
            simp at h1
          · rw [ite_eq_right hab] at h1
            by_cases hba : b.toNat < a.toNat
            · rw [ite_eq_left hba] at h2
              simp at h2
            · rw [ite_eq_right hba] at h1
              rw [ite_eq_right hba, ite_eq_right hab] at h2
              have hab' : a = b :=
                Char.toNat_inj.mp
                  (Nat.le_antisymm (Nat.le_of_not_lt hba) (Nat.le_of_not_lt hab))
              have has : as = bs := ih bs h1 h2
              rw [hab', has]

example :
    stringLt "ab".toList "ab".toList = false ∧
      stringLt "ab".toList "ab".toList = false ∧
      "ab".toList = "ab".toList := by
  decide

private theorem stringLt_gt_of_false {s t : List Char} (h : stringLt s t = false)
    (hne : s ≠ t) : stringLt t s = true := by
  cases ht : stringLt t s with
  | true => rfl
  | false => exact absurd (stringLt_eq_of_false s t h ht) hne

example :
    stringLt "b".toList "a".toList = false ∧
      "b".toList ≠ "a".toList ∧
      stringLt "a".toList "b".toList = true := by
  decide

private theorem pairLt_trans {a b c : String × String} (hab : pairLt a b = true)
    (hbc : pairLt b c = true) : pairLt a c = true := by
  simp only [pairLt, Bool.or_eq_true, Bool.and_eq_true, beq_iff_eq] at hab hbc ⊢
  rcases hab with hf1 | ⟨heq1, hs1⟩
  · rcases hbc with hf2 | ⟨heq2, hs2⟩
    · exact Or.inl (stringLt_trans _ _ _ hf1 hf2)
    · rw [heq2] at hf1
      exact Or.inl hf1
  · rcases hbc with hf2 | ⟨heq2, hs2⟩
    · rw [← heq1] at hf2
      exact Or.inl hf2
    · exact Or.inr ⟨heq1.trans heq2, stringLt_trans _ _ _ hs1 hs2⟩

example :
    pairLt ("a", "1") ("a", "2") = true ∧
      pairLt ("a", "2") ("b", "1") = true ∧
      pairLt ("a", "1") ("b", "1") = true := by
  decide

private theorem pairLt_gt_of_false {a b : String × String} (h : pairLt a b = false)
    (hne : a ≠ b) : pairLt b a = true := by
  simp only [pairLt] at h
  have hor := Bool.or_eq_false_iff.mp h
  have hfst : stringLt a.1.toList b.1.toList = false := hor.1
  have hsnd : (a.1 == b.1 && stringLt a.2.toList b.2.toList) = false := hor.2
  by_cases hhead : a.1 = b.1
  · have hs2 : stringLt a.2.toList b.2.toList = false := by
      rcases Bool.and_eq_false_iff.mp hsnd with h1 | h1
      · rw [hhead] at h1
        simp at h1
      · exact h1
    have htail : a.2.toList ≠ b.2.toList := by
      intro h2
      exact hne (Prod.ext hhead (String.toList_injective h2))
    have hgt := stringLt_gt_of_false hs2 htail
    simp only [pairLt]
    rw [← hhead, stringLt_irrefl, hgt]
    simp
  · have hneList : a.1.toList ≠ b.1.toList := by
      intro htl
      exact hhead (String.toList_injective htl)
    have hgt := stringLt_gt_of_false hfst hneList
    simp only [pairLt]
    rw [hgt]
    rfl

example :
    pairLt ("b", "1") ("a", "1") = false ∧
      ("b", "1") ≠ ("a", "1") ∧
      pairLt ("a", "1") ("b", "1") = true := by
  decide

private theorem perm_insertPair (p : String × String) (l : List (String × String)) :
    List.Perm (insertPair p l) (p :: l) := by
  induction l with
  | nil => simp [insertPair]
  | cons q qs ih =>
      simp only [insertPair]
      split
      · exact List.Perm.refl _
      · exact (List.Perm.cons q ih).trans (List.Perm.swap p q qs)

example :
    List.Perm (insertPair ("b", "2") [("a", "1"), ("a", "1")])
      [("b", "2"), ("a", "1"), ("a", "1")] := by
  decide

private theorem pairwise_insertPair (p : String × String) (l : List (String × String))
    (h : List.Pairwise (fun a b => pairLt a b = true ∨ a = b) l) :
    List.Pairwise (fun a b => pairLt a b = true ∨ a = b) (insertPair p l) := by
  revert h
  induction l with
  | nil => intro _; simp [insertPair]
  | cons q qs ih =>
      intro h
      have hq : ∀ r ∈ qs, pairLt q r = true ∨ q = r := (List.pairwise_cons.mp h).1
      have hqs : List.Pairwise (fun a b => pairLt a b = true ∨ a = b) qs :=
        (List.pairwise_cons.mp h).2
      simp only [insertPair]
      split
      · rename_i hp
        apply List.Pairwise.cons
        · intro r hr
          rcases List.mem_cons.mp hr with rfl | hr
          · exact Or.inl hp
          · rcases hq r hr with hqr | her
            · exact Or.inl (pairLt_trans hp hqr)
            · exact Or.inl (her ▸ hp)
        · exact h
      · rename_i hp
        apply List.Pairwise.cons
        · intro r hr
          rw [mem_insertPair] at hr
          rcases hr with h_eq | hr
          · rw [h_eq]
            by_cases hqp : pairLt q p = true
            · exact Or.inl hqp
            · have hqpf : pairLt q p = false := by
                cases h' : pairLt q p with
                | false => rfl
                | true => exact absurd h' hqp
              by_cases hqp_eq : q = p
              · exact Or.inr hqp_eq
              · exact absurd (pairLt_gt_of_false hqpf hqp_eq) hp
          · exact hq r hr
        · exact ih hqs

example :
    List.Pairwise (fun a b => pairLt a b = true ∨ a = b) [("a", "1"), ("c", "1")] ∧
      List.Pairwise (fun a b => pairLt a b = true ∨ a = b)
        (insertPair ("b", "2") [("a", "1"), ("c", "1")]) := by
  decide

/-- Canonicalization is a permutation: it neither drops nor invents a parameter. Sorting is the
only transformation. This is the first kernel-checked invariant of the signer; the production
module extends it to sortedness, header canonicalization, and the presign query. -/
theorem mem_sortPairs (ps : List (String × String)) (p : String × String) :
    p ∈ sortPairs ps ↔ p ∈ ps := by
  induction ps with
  | nil => simp [sortPairs]
  | cons q qs ih =>
      simp only [sortPairs, List.mem_cons]
      rw [mem_insertPair]
      simp [ih]

/-- The canonical order is a permutation of its input: sorting drops no pair and invents none. -/
theorem sortPairs_perm (pairs : List (String × String)) :
    List.Perm (sortPairs pairs) pairs := by
  induction pairs with
  | nil => simp [sortPairs]
  | cons p ps ih =>
      simp only [sortPairs]
      exact (perm_insertPair p (sortPairs ps)).trans (List.Perm.cons p ih)

/-- The canonical order is sorted: every pair comes before only pairs it is strictly smaller
than, or equal to. -/
theorem sortPairs_pairwise (pairs : List (String × String)) :
    List.Pairwise (fun a b => pairLt a b = true ∨ a = b) (sortPairs pairs) := by
  induction pairs with
  | nil => simp [sortPairs]
  | cons p ps ih =>
      simp only [sortPairs]
      exact pairwise_insertPair p (sortPairs ps) ih

/-- The canonical query: each name and value encoded, pairs sorted by encoded name and then
encoded value, joined with `&`. -/
def canonicalQuery (pairs : Array (String × String)) : String :=
  let encoded := pairs.toList.map fun (name, value) => (uriEncode name, uriEncode value)
  String.intercalate "&" (sortPairs encoded |>.map fun (name, value) => name ++ "=" ++ value)


/-- Collapse a header value the way SigV4 canonicalization does: trim the ends, then turn a run
of spaces into one. Tabs in field values are outside the requests this client builds. -/
def canonicalizeValue (value : String) : String :=
  let trimmed := value.trimAscii.toString
  String.intercalate " " ((trimmed.splitOn " ").filter fun part => !part.isEmpty)

/-- Canonical headers and the `SignedHeaders` list. Names are lowercased and sorted; each value
is trimmed and its internal space runs collapsed. The caller supplies unique names. -/
def canonicalHeaders (pairs : Array (String × String)) : String × String :=
  let normalized := pairs.toList.map fun (name, value) =>
    (name.toLower, canonicalizeValue value)
  let sorted := sortPairs normalized
  let block := String.join (sorted.map fun (name, value) => name ++ ":" ++ value ++ "\n")
  let names := String.intercalate ";" (sorted.map fun pair => pair.1)
  (block, names)

/-- The authority as the `Host` header carries it, taken from the upstream
`Http.Wire.requestAuthority` helper so the signed value and the rendered field share one
composition. It brackets colon-bearing host text (IPv6 literals) and appends the port in
canonical decimal form; signing the raw host would disagree with the rendered `Host` field for
such a URL. -/
def authority (url : Url) : String :=
  Http.Wire.requestAuthority url

/-! ## The signing steps -/

/-- The canonical request: method, canonical URI, canonical query, canonical headers (each line
ending in a newline), the signed-header list, and the payload hash. -/
def canonicalRequest (method uri query headers signedNames payloadHash : String) : String :=
  method ++ "\n" ++ uri ++ "\n" ++ query ++ "\n" ++ headers ++ "\n" ++ signedNames ++ "\n" ++
    payloadHash

/-- The string to sign. -/
def stringToSign (timestamp : Timestamp) (region service canonicalRequestHash : String) : String :=
  "AWS4-HMAC-SHA256\n" ++ timestamp.amzDate ++ "\n" ++
    scope timestamp region service ++ "\n" ++ canonicalRequestHash

/-- Derive the signing key: HMAC chain over date, region, service, and `aws4_request`. It is
private because the derived key is as sensitive as the secret it comes from; `signature` is the
public operation that consumes it. -/
private def signingKey (secretAccessKey date region service : String) : ByteArray :=
  let k0 := ("AWS4" ++ secretAccessKey).toUTF8
  let k1 := ScCrypto.hmacSha256 k0 date.toUTF8
  let k2 := ScCrypto.hmacSha256 k1 region.toUTF8
  let k3 := ScCrypto.hmacSha256 k2 service.toUTF8
  ScCrypto.hmacSha256 k3 "aws4_request".toUTF8

/-- Sign a canonical request and return the lowercase hex signature. -/
def signature (credentials : Credentials) (timestamp : Timestamp) (region service
    canonicalRequestText : String) : String :=
  let requestHash := ScCrypto.sha256Hex canonicalRequestText.toUTF8
  let toSign := stringToSign timestamp region service requestHash
  let key := signingKey credentials.secretAccessKey timestamp.date region service
  ScCrypto.hexLower (ScCrypto.hmacSha256 key toSign.toUTF8)

/-- The `Authorization` header value. -/
def authorization (credentials : Credentials) (timestamp : Timestamp) (region service
    signedNames signatureText : String) : String :=
  "AWS4-HMAC-SHA256 Credential=" ++ credentials.accessKeyId ++ "/" ++
    scope timestamp region service ++ ", SignedHeaders=" ++ signedNames ++
    ", Signature=" ++ signatureText

/-! ## Signing a request -/

/-- The headers this signer includes: the host, the content type, range and conditional
headers, every `x-amz-*` header, and the exact `x-goog-if-generation-match` field a GCS XML
conditional write carries. The GCS field is named exactly rather than by its `x-goog-` prefix:
the generation condition is the only GCS header this client signs, and any other `x-goog-*`
field stays unsigned. Volatile transport headers are not signed. -/
def shouldSign (name : String) : Bool :=
  let n := name.toLower
  n == "content-type" || n == "content-md5" || n == "range" ||
    n == "if-match" || n == "if-none-match" || n == "if-modified-since" ||
    n == "if-unmodified-since" || n.startsWith "x-amz-" ||
    n == "x-goog-if-generation-match"

/-- A request to sign, and the caller's signing parameters. `payloadHash` overrides the body
digest when supplied; `unsignedPayload` selects the literal `UNSIGNED-PAYLOAD` that S3 accepts
for a presigned URL and for streaming. A source-backed request must name one of the two: the
signer does not open `bodySource`, so it refuses rather than digesting the empty `body` array
standing in for bytes it never read. -/
structure Input where
  request : Http.Request
  credentials : Credentials
  timestamp : Timestamp
  region : String
  service : String := "s3"
  payloadHash : Option String := none
  unsignedPayload : Bool := false

/-- The constructing query pairs of a request, or a refusal for raw query text. -/
def queryPairs (query : Http.Query) : Except String (Array (String × String)) :=
  match query with
  | .empty => .ok #[]
  | .params pairs => .ok pairs
  | .raw _ =>
      .error "a signed request must carry constructing query parameters; raw query text cannot \
        be canonicalized without changing its bytes"

/-- Add one header, refusing an invalid name or value instead of writing it. -/
private def addHeader (request : Http.Request) (name value : String) :
    Except String Http.Request := do
  let header ←
    match Header.of? name value with
    | .ok header => pure header
    | .error _ => throw s!"the signer produced an invalid header {name}"
  pure { request with headers := request.headers.push header }

/-- Sign a request in its `Authorization` header. The returned request carries
`x-amz-date`, `x-amz-content-sha256`, the session token when there is one, and `Authorization`;
its URL is unchanged. A source-backed request whose input names neither `payloadHash` nor
`unsignedPayload` is refused before anything is written: the signer does not open the source, so
there is no payload digest to sign. -/
def signRequest (input : Input) : Except String Http.Request := do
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
          | none => pure (ScCrypto.sha256Hex input.request.body)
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

/-! ## Presigning -/

/-- A presigned request. `expiresSeconds` is the query-parameter lifetime; S3 caps it at seven
days. `unsignedPayload` is fixed to the S3 literal. -/
structure PresignInput where
  method : Http.Method := .get
  url : Http.Url
  credentials : Credentials
  timestamp : Timestamp
  region : String
  expiresSeconds : Nat := 3600
  service : String := "s3"

/-- Build one presigned URL: the SigV4 query parameters, the signature, and a `Query.raw` that
renders exactly the signed bytes. Only `host` is signed, which is the S3 presigned-URL default;
a caller that needs `Range` or a conditional header signs it by constructing the request and
using `signRequest` instead. -/
def presign (input : PresignInput) : Except String Http.Url := do
  if input.expiresSeconds == 0 || input.expiresSeconds > 604800 then
    throw s!"presign expiry {input.expiresSeconds} is outside 1..604800 seconds"
  let mut pairs : Array (String × String) := #[
    ("X-Amz-Algorithm", "AWS4-HMAC-SHA256"),
    ("X-Amz-Credential",
      input.credentials.accessKeyId ++ "/" ++
        scope input.timestamp input.region input.service),
    ("X-Amz-Date", input.timestamp.amzDate),
    ("X-Amz-Expires", toString input.expiresSeconds),
    ("X-Amz-SignedHeaders", "host")
  ]
  match input.credentials.sessionToken with
  | some token => pairs := pairs.push ("X-Amz-Security-Token", token)
  | none => pure ()
  let (headersBlock, signedNames) := canonicalHeaders #[("host", authority input.url)]
  let uri := if input.url.path.isEmpty then "/" else input.url.path
  let canonical := canonicalRequest input.method.toString uri (canonicalQuery pairs)
    headersBlock signedNames "UNSIGNED-PAYLOAD"
  let signatureText := signature input.credentials input.timestamp input.region input.service
    canonical
  let query := canonicalQuery pairs ++ "&X-Amz-Signature=" ++ signatureText
  pure { input.url with query := .raw query }

end Blob.SigV4
