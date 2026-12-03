/-
  A downstream S3 application caller asks the public presign surface for the published AWS
  example object link.

  The caller fixes the endpoint, the object, the published example credential, the instant
  `2013-05-24T00:00:00Z` as epoch second 1369353600, an 86400-second lifetime, and no extra
  signed header. The GET link must be exactly the published vector. The PUT link must carry a
  signature recomputed here from that returned link's own path, query, and authority with method
  `PUT`; since the method is part of the canonical request, that signature differs from the GET
  signature. There is no second published PUT vector, so the PUT case is bound by recomputation
  and the GET/PUT difference.

  The ordinary object URL from `Blob.S3.objectUrl` is unsigned and carries no expiry field, while
  each presigned link carries exactly one `X-Amz-Expires` field.

  Each case prints one `PASS` or `FAIL` line, and the process exits nonzero on a mismatch. The
  check never prints the link, its query, the credential, or a signature.
-/
import Blob.S3.Presign
import Blob.SigV4
import Blob.Time

open Http


/-- Record one case by label and status only; the link is bearer material. -/
private def check (failures total : IO.Ref Nat) (name : String) (ok : Bool) : IO Unit := do
  total.modify (· + 1)
  if ok then
    IO.println s!"PASS {name}"
  else do
    failures.modify (· + 1)
    IO.println s!"FAIL {name}"

private def endpoint : Blob.S3.Endpoint :=
  { host := "s3.amazonaws.com", region := "us-east-1", pathStyle := false }

private def objectRef : Blob.S3.ObjectRef :=
  { bucket := "examplebucket", key := "test.txt" }

private def epochSeconds : Nat := 1369353600

private def expiresSeconds : Nat := 86400

private def credentials : Blob.S3.Presign.Credentials :=
  Blob.S3.Presign.Credentials.of "AKIAIOSFODNN7EXAMPLE"
    "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"

private def signerCredentials : Blob.SigV4.Credentials :=
  { accessKeyId := "AKIAIOSFODNN7EXAMPLE"
    secretAccessKey := "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY" }

/-- The signer's timestamp derived from the one explicit instant this case supplies, so the
recomputation cannot disagree with the URL's signing date by a retyped value. -/
private def timestamp? : Option Blob.SigV4.Timestamp :=
  match Blob.Time.dateStamp epochSeconds, Blob.Time.timeStamp epochSeconds with
  | some date, some time => some { date, time }
  | _, _ => none

/-- The published AWS SigV4 example presigned GET link: virtual-host object URL for the example
bucket, the example credential, the 20130524 instant, an 86400-second lifetime, and only `host`
signed. -/
private def publishedGet : String :=
  "https://examplebucket.s3.amazonaws.com/test.txt?X-Amz-Algorithm=AWS4-HMAC-SHA256" ++
    "&X-Amz-Credential=AKIAIOSFODNN7EXAMPLE%2F20130524%2Fus-east-1%2Fs3%2Faws4_request" ++
    "&X-Amz-Date=20130524T000000Z&X-Amz-Expires=86400&X-Amz-SignedHeaders=host" ++
    "&X-Amz-Signature=aeeed9bbccd4d02ee5c0109b86d86835f995330da4c265957d157751f604d404"

/-- The query's name/value pairs, read from either representation: the constructing form's
decoded pairs or the received form's encoded text. -/
private def queryPairs (url : Url) : Array (String × String) :=
  match url.query with
  | .empty => #[]
  | .params pairs => pairs
  | .raw text =>
      if text.isEmpty then #[] else
        (text.splitOn "&").toArray.map fun part =>
          match part.splitOn "=" with
          | [name, value] => (name, value)
          | name :: rest => (name, String.intercalate "=" rest)
          | [] => ("", "")

/-- How many query fields carry `name`. -/
private def countField (pairs : Array (String × String)) (name : String) : Nat :=
  (pairs.toList.filter fun pair => pair.1 == name).length

/-- The signature a returned link carries, read from that link's query. -/
private def signatureOf (pairs : Array (String × String)) : Option String :=
  pairs.toList.findSome? fun pair =>
    if pair.1 == "X-Amz-Signature" then some pair.2 else none

/-- The canonical query over the returned link's fields except `X-Amz-Signature`, in canonical
order. The pairs arrive already encoded, so they are ordered but never re-encoded. -/
private def canonicalQueryOf (pairs : Array (String × String)) : String :=
  let unsigned := pairs.toList.filter fun pair => pair.1 != "X-Amz-Signature"
  String.intercalate "&"
    ((Blob.SigV4.sortPairs unsigned).map fun pair => pair.1 ++ "=" ++ pair.2)

/-- Recompute the signature over exactly the returned link's fields for one method. -/
private def recomputedSignature (method : String) (url : Url)
    (pairs : Array (String × String)) (timestamp : Blob.SigV4.Timestamp) : String :=
  let (headersBlock, signedNames) :=
    Blob.SigV4.canonicalHeaders #[("host", Blob.SigV4.authority url)]
  let canonical :=
    Blob.SigV4.canonicalRequest method url.path (canonicalQueryOf pairs) headersBlock
      signedNames "UNSIGNED-PAYLOAD"
  Blob.SigV4.signature signerCredentials timestamp "us-east-1" "s3" canonical

def main : IO Unit := do
  let failures ← IO.mkRef (0 : Nat)
  let total ← IO.mkRef (0 : Nat)

  -- The ordinary object URL is unsigned: its query carries no expiry field.
  let ordinaryPairs := queryPairs (Blob.S3.objectUrl endpoint objectRef)
  check failures total "ordinary-url-has-no-expiry-pair"
    (countField ordinaryPairs "X-Amz-Expires" == 0)

  -- Both query representations are read by the counter: a received-form control and a
  -- constructing-form control each carry one expiry pair, so neither form can hide behind an
  -- empty array.
  let rawControl :=
    { Blob.S3.objectUrl endpoint objectRef with query := .raw "X-Amz-Expires=86400" }
  check failures total "counter-reads-raw-query-form"
    (countField (queryPairs rawControl) "X-Amz-Expires" == 1)
  let paramsControl :=
    Blob.S3.withParams (Blob.S3.objectUrl endpoint objectRef) #[("X-Amz-Expires", "86400")]
  check failures total "counter-reads-params-query-form"
    (countField (queryPairs paramsControl) "X-Amz-Expires" == 1)

  -- The GET link must be the published vector with exactly one expiry field, and its signature is
  -- then parsed from it.
  let getSignature : Option String ←
    match Blob.S3.Presign.presignGet endpoint objectRef credentials epochSeconds
        expiresSeconds with
    | .error _ =>
        check failures total "get-published-vector" false
        check failures total "get-url-has-one-expiry-pair" false
        pure none
    | .ok presigned =>
        let rendered := Blob.S3.Presign.PresignedUrl.render presigned
        check failures total "get-published-vector" (rendered == publishedGet)
        match Url.parse? rendered with
        | none =>
            check failures total "get-url-has-one-expiry-pair" false
            pure none
        | some url =>
            let pairs := queryPairs url
            check failures total "get-url-has-one-expiry-pair"
              (countField pairs "X-Amz-Expires" == 1)
            pure (signatureOf pairs)

  -- The PUT link of the same object is bound by recomputation from its own fields.
  match Blob.S3.Presign.presignPut endpoint objectRef credentials epochSeconds
      expiresSeconds with
  | .error _ =>
      check failures total "put-url-has-one-expiry-pair" false
      check failures total "put-signature-matches-url" false
      check failures total "put-differs-from-get" false
  | .ok presigned =>
      let rendered := Blob.S3.Presign.PresignedUrl.render presigned
      match Url.parse? rendered with
      | none =>
          check failures total "put-url-has-one-expiry-pair" false
          check failures total "put-signature-matches-url" false
          check failures total "put-differs-from-get" false
      | some url =>
          let pairs := queryPairs url
          check failures total "put-url-has-one-expiry-pair"
            (countField pairs "X-Amz-Expires" == 1)
          match timestamp? with
          | none =>
              check failures total "put-signature-matches-url" false
              check failures total "put-differs-from-get" false
          | some timestamp =>
              let recomputed :=
                recomputedSignature (Method.put.toString) url pairs timestamp
              check failures total "put-signature-matches-url"
                (signatureOf pairs == some recomputed)
              check failures total "put-differs-from-get"
                (match signatureOf pairs, getSignature with
                 | some putSignature, some signedGet => putSignature != signedGet
                 | _, _ => false)

  let failed ← failures.get
  let ran ← total.get
  IO.println s!"\n{ran - failed}/{ran} cases passed"
  if failed > 0 then
    IO.Process.exit 1

