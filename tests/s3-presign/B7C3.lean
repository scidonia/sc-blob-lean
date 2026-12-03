/-
  A downstream caller requests a ranged GET and checks that the selected range is covered by the
  returned link's signature.

  The caller supplies the exact header `Range: bytes=0-9` to the public presign surface. The
  returned link must name `host;range` in `X-Amz-SignedHeaders`, and recomputing the signature
  from the link's own path, query, and authority — with `host` bound to that authority and
  `range` bound to the exact caller value — must reproduce the signature the link carries. A
  token search over concatenated text would not establish that relation.

  Each case prints one `PASS` or `FAIL` line, and the process exits nonzero on a mismatch. The
  check never prints the link, its query, the credential, or a signature.
-/
import Blob.S3.Presign
import Blob.SigV4
import Blob.Time

open Http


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

private def credentials : Blob.S3.Presign.Credentials :=
  Blob.S3.Presign.Credentials.of "AKIAIOSFODNN7EXAMPLE"
    "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"

private def signerCredentials : Blob.SigV4.Credentials :=
  { accessKeyId := "AKIAIOSFODNN7EXAMPLE"
    secretAccessKey := "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY" }

private def epochSeconds : Nat := 1369353600

private def expiresSeconds : Nat := 86400

/-- The one selected header this case signs, with the exact value the caller will send. -/
private def selectedRange : String × String := ("Range", "bytes=0-9")

private def timestamp? : Option Blob.SigV4.Timestamp :=
  match Blob.Time.dateStamp epochSeconds, Blob.Time.timeStamp epochSeconds with
  | some date, some time => some { date, time }
  | _, _ => none

/-- The returned link's query fields as encoded name/value pairs, in link order. -/
private def queryPairs (url : Url) : Array (String × String) :=
  match url.query with
  | .raw text =>
      if text.isEmpty then #[] else
        (text.splitOn "&").toArray.map fun part =>
          match part.splitOn "=" with
          | [name, value] => (name, value)
          | name :: rest => (name, String.intercalate "=" rest)
          | [] => ("", "")
  | _ => #[]

private def fieldOf (pairs : Array (String × String)) (name : String) : Option String :=
  pairs.toList.findSome? fun pair => if pair.1 == name then some pair.2 else none

/-- The canonical query over the returned link's fields except `X-Amz-Signature`, in canonical
order. The pairs arrive already encoded, so they are ordered but never re-encoded. -/
private def canonicalQueryOf (pairs : Array (String × String)) : String :=
  let unsigned := pairs.toList.filter fun pair => pair.1 != "X-Amz-Signature"
  String.intercalate "&"
    ((Blob.SigV4.sortPairs unsigned).map fun pair => pair.1 ++ "=" ++ pair.2)

/-- Recompute the ranged-GET signature over exactly the returned link's fields with `host` bound
to the link's authority and `range` bound to the exact caller value. -/
private def recomputedSignature (url : Url) (pairs : Array (String × String))
    (timestamp : Blob.SigV4.Timestamp) : String :=
  let (headersBlock, signedNames) :=
    Blob.SigV4.canonicalHeaders #[("host", Blob.SigV4.authority url), selectedRange]
  let canonical :=
    Blob.SigV4.canonicalRequest (Method.get.toString) url.path (canonicalQueryOf pairs)
      headersBlock signedNames "UNSIGNED-PAYLOAD"
  Blob.SigV4.signature signerCredentials timestamp "us-east-1" "s3" canonical

def main : IO Unit := do
  let failures ← IO.mkRef (0 : Nat)
  let total ← IO.mkRef (0 : Nat)

  match Blob.S3.Presign.presignGet endpoint objectRef credentials epochSeconds expiresSeconds
      #[selectedRange] with
  | .error _ =>
      check failures total "ranged-get-succeeds" false
      check failures total "signed-headers-bind-host-and-range" false
      check failures total "signature-matches-returned-fields" false
  | .ok presigned =>
      check failures total "ranged-get-succeeds" true
      let rendered := Blob.S3.Presign.PresignedUrl.render presigned
      match Url.parse? rendered with
      | none =>
          check failures total "signed-headers-bind-host-and-range" false
          check failures total "signature-matches-returned-fields" false
      | some url =>
          let pairs := queryPairs url
          check failures total "signed-headers-bind-host-and-range"
            (fieldOf pairs "X-Amz-SignedHeaders" ==
              some (Blob.SigV4.uriEncode "host;range"))
          match timestamp? with
          | none => check failures total "signature-matches-returned-fields" false
          | some timestamp =>
              let recomputed := recomputedSignature url pairs timestamp
              check failures total "signature-matches-returned-fields"
                (fieldOf pairs "X-Amz-Signature" == some recomputed)

  let failed ← failures.get
  let ran ← total.get
  IO.println s!"\n{ran - failed}/{ran} cases passed"
  if failed > 0 then
    IO.Process.exit 1

