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
import Blob.Crypto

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

/-- The authority as the `Host` header carries it, matching what the HTTP renderer writes:
`Http.Url.authorityHost` brackets colon-bearing host text (IPv6 literals), then the port is
appended in canonical decimal form. Signing the raw host would disagree with the rendered
`Host` field for such a URL. -/
def authority (url : Url) : String :=
  Url.authorityHost url.host ++
    (match url.port with
     | some port => ":" ++ toString port
     | none => "")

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
  let k1 := Crypto.hmacSha256 k0 date.toUTF8
  let k2 := Crypto.hmacSha256 k1 region.toUTF8
  let k3 := Crypto.hmacSha256 k2 service.toUTF8
  Crypto.hmacSha256 k3 "aws4_request".toUTF8

/-- Sign a canonical request and return the lowercase hex signature. -/
def signature (credentials : Credentials) (timestamp : Timestamp) (region service
    canonicalRequestText : String) : String :=
  let requestHash := Crypto.sha256Hex canonicalRequestText.toUTF8
  let toSign := stringToSign timestamp region service requestHash
  let key := signingKey credentials.secretAccessKey timestamp.date region service
  Crypto.hexLower (Crypto.hmacSha256 key toSign.toUTF8)

/-- The `Authorization` header value. -/
def authorization (credentials : Credentials) (timestamp : Timestamp) (region service
    signedNames signatureText : String) : String :=
  "AWS4-HMAC-SHA256 Credential=" ++ credentials.accessKeyId ++ "/" ++
    scope timestamp region service ++ ", SignedHeaders=" ++ signedNames ++
    ", Signature=" ++ signatureText

/-! ## Signing a request -/

/-- The headers this signer includes: the host, the content type, range and conditional
headers, and every `x-amz-*` header. Volatile transport headers are not signed. -/
def shouldSign (name : String) : Bool :=
  let n := name.toLower
  n == "content-type" || n == "content-md5" || n == "range" ||
    n == "if-match" || n == "if-none-match" || n == "if-modified-since" ||
    n == "if-unmodified-since" || n.startsWith "x-amz-"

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
          | none => pure (Crypto.sha256Hex input.request.body)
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
