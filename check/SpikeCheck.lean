/-
  The spike check.

  Three kinds of evidence, each independent of a network:

  * the primitive vectors: FIPS 180-4 SHA-256, RFC 4231 HMAC-SHA256, RFC 4648 base64;
  * the published SigV4 vectors: the IAM `ListUsers` header-signing example and the S3
    presigned-URL example;
  * the request builders: a built request must render through `Http.Wire.renderRequestHead`,
    and the signed headers must name the same host the renderer writes.

  Each case prints one `PASS` or `FAIL` line and the process exits nonzero on a mismatch.
-/
import Blob
import Http.Wire.Head

open Blob

/-- `n` copies of one byte. -/
private def repeatByte (n : Nat) (value : UInt8) : ByteArray := Id.run do
  let mut out := ByteArray.empty
  for _ in [0:n] do
    out := out.push value
  return out

/-- The rendered request head as text, or `""` when the renderer refused the request. -/
private def headText (request : Http.Request) : String :=
  match Http.Wire.renderRequestHead request with
  | .ok bytes => (String.fromUTF8? bytes).getD ""
  | .error _ => ""

/-- The request's header value, matched case-insensitively. -/
private def headerValue? (request : Http.Request) (name : String) : Option String :=
  request.headers.findSome? fun header =>
    if header.name.toLower == name.toLower then some header.value else none

/-- The `Host` field's value from a rendered request head, or `none` when the head carries no
such field. -/
private def hostHeader? (head : String) : Option String :=
  let rec find : List String → Option String
    | [] => none
    | line :: rest =>
        if line.startsWith "Host: " then
          some (String.ofList (line.toList.drop 6))
        else find rest
  find (head.splitOn "\r\n")

/-- The `Authorization` value a correct signer produces for a request whose canonical `Host` is
`host`, composed from the signer's own canonicalization steps. -/
private def expectedAuthorization (credentials : SigV4.Credentials)
    (timestamp : SigV4.Timestamp) (region method path payloadHash host : String) : String :=
  let (headersBlock, signedNames) := SigV4.canonicalHeaders
    #[("host", host), ("x-amz-date", timestamp.amzDate),
      ("x-amz-content-sha256", payloadHash)]
  let canonical := SigV4.canonicalRequest method path (SigV4.canonicalQuery #[])
    headersBlock signedNames payloadHash
  let signature := SigV4.signature credentials timestamp region "s3" canonical
  SigV4.authorization credentials timestamp region "s3" signedNames signature

def main : IO Unit := do
  let failures ← IO.mkRef (0 : Nat)
  let total ← IO.mkRef (0 : Nat)
  let check (name : String) (condition : Bool) : IO Unit := do
    total.modify (· + 1)
    if condition then
      IO.println s!"PASS {name}"
    else do
      failures.modify (· + 1)
      IO.println s!"FAIL {name}"

  -- SHA-256
  check "sha256-empty" <| ScCrypto.sha256Hex ByteArray.empty ==
    "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
  check "sha256-abc" <| ScCrypto.sha256Hex "abc".toUTF8 ==
    "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
  check "sha256-two-block" <| ScCrypto.sha256Hex
      "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".toUTF8 ==
    "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"

  -- HMAC-SHA256 (RFC 4231)
  check "hmac-rfc4231-1" <| ScCrypto.hexLower
      (ScCrypto.hmacSha256 (repeatByte 20 0x0b) "Hi There".toUTF8) ==
    "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7"
  check "hmac-rfc4231-2" <| ScCrypto.hexLower
      (ScCrypto.hmacSha256 "Jefe".toUTF8 "what do ya want for nothing?".toUTF8) ==
    "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"

  -- Base64 (RFC 4648)
  check "base64-empty" <| ScCrypto.base64 ByteArray.empty == ""
  check "base64-f" <| ScCrypto.base64 "f".toUTF8 == "Zg=="
  check "base64-fo" <| ScCrypto.base64 "fo".toUTF8 == "Zm8="
  check "base64-foo" <| ScCrypto.base64 "foo".toUTF8 == "Zm9v"
  check "base64-foob" <| ScCrypto.base64 "foob".toUTF8 == "Zm9vYg=="
  check "base64-fooba" <| ScCrypto.base64 "fooba".toUTF8 == "Zm9vYmE="
  check "base64-foobar" <| ScCrypto.base64 "foobar".toUTF8 == "Zm9vYmFy"

  -- Canonical query
  check "canonical-query-sorted" <|
    SigV4.canonicalQuery #[("b", "2"), ("a", "1")] == "a=1&b=2"
  check "canonical-query-encodes" <|
    SigV4.canonicalQuery #[("prefix", "a b/c")] == "prefix=a%20b%2Fc"
  check "canonical-query-permutation" <| Id.run do
    let pairs : List (String × String) := [("b", "2"), ("a", "1"), ("a", "0")]
    let sorted := SigV4.sortPairs pairs
    return pairs.all (fun pair => sorted.contains pair) && sorted.length == pairs.length

  -- SigV4: the IAM ListUsers header-signing example
  let credentials : SigV4.Credentials :=
    { accessKeyId := "AKIDEXAMPLE"
      secretAccessKey := "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY" }
  let timestamp : SigV4.Timestamp := { date := "20150830", time := "123600" }
  let signed : String := "content-type;host;x-amz-date"
  let headersBlock :=
    "content-type:application/x-www-form-urlencoded; charset=utf-8\n" ++
      "host:iam.amazonaws.com\n" ++ "x-amz-date:20150830T123600Z\n"
  let canonical := SigV4.canonicalRequest "GET" "/"
    "Action=ListUsers&Version=2010-05-08" headersBlock signed
    (ScCrypto.sha256Hex ByteArray.empty)
  check "sigv4-iam-canonical-request-hash" <| ScCrypto.sha256Hex canonical.toUTF8 ==
    "f536975d06c0309214f805bb90ccff089219ecd68b2577efef23edd43b7e1a59"
  let iamSignature := SigV4.signature credentials timestamp "us-east-1" "iam" canonical
  check "sigv4-iam-signature" <| iamSignature ==
    "5d672d79c15b13162d9279b0855cfba6789a8edb4c82c400e06b5924a6f2b5d7"
  let iamAuthorization :=
    SigV4.authorization credentials timestamp "us-east-1" "iam" signed iamSignature
  check "sigv4-iam-authorization" <| iamAuthorization ==
    "AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/20150830/us-east-1/iam/aws4_request, " ++
      "SignedHeaders=content-type;host;x-amz-date, " ++
      "Signature=5d672d79c15b13162d9279b0855cfba6789a8edb4c82c400e06b5924a6f2b5d7"

  -- SigV4: the S3 presigned-URL example
  let presignCredentials : SigV4.Credentials :=
    { accessKeyId := "AKIAIOSFODNN7EXAMPLE"
      secretAccessKey := "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY" }
  let presignTimestamp : SigV4.Timestamp := { date := "20130524", time := "000000" }
  let objectUrl : Http.Url :=
    { scheme := "https", host := "examplebucket.s3.amazonaws.com", path := "/test.txt" }
  match SigV4.presign {
      url := objectUrl
      credentials := presignCredentials
      timestamp := presignTimestamp
      region := "us-east-1"
      expiresSeconds := 86400 } with
  | .error _ => check "sigv4-presign" false
  | .ok signedUrl =>
      check "sigv4-presign" <| signedUrl.render ==
        "https://examplebucket.s3.amazonaws.com/test.txt?" ++
          "X-Amz-Algorithm=AWS4-HMAC-SHA256" ++
          "&X-Amz-Credential=AKIAIOSFODNN7EXAMPLE%2F20130524%2Fus-east-1%2Fs3%2Faws4_request" ++
          "&X-Amz-Date=20130524T000000Z&X-Amz-Expires=86400&X-Amz-SignedHeaders=host" ++
          "&X-Amz-Signature=aeeed9bbccd4d02ee5c0109b86d86835f995330da4c265957d157751f604d404"

  -- The S3 request builders
  let endpoint : S3.Endpoint :=
    { host := "s3.example.com", region := "us-east-1", pathStyle := true }
  let object : S3.ObjectRef := { bucket := "my-bucket", key := "dir/a b.txt" }
  match S3.getObject endpoint object with
  | .error _ => check "s3-get-renders" false
  | .ok request =>
      check "s3-get-renders" <|
        headText request == "GET /my-bucket/dir/a%20b.txt HTTP/1.1\r\nHost: s3.example.com\r\nConnection: close\r\n\r\n"
  let virtualEndpoint : S3.Endpoint :=
    { host := "s3.example.com", region := "us-east-1", pathStyle := false }
  match S3.getObject virtualEndpoint object with
  | .error _ => check "s3-virtual-host" false
  | .ok request =>
      let head := headText request
      check "s3-virtual-host" <|
        head.startsWith "GET /dir/a%20b.txt HTTP/1.1\r\n" &&
          head.contains "Host: my-bucket.s3.example.com\r\n"
  match S3.listObjectsV2 endpoint "my-bucket" { keyPrefix := some "a b/", maxKeys := some 10 } with
  | .error _ => check "s3-list-renders" false
  | .ok request =>
      let head := headText request
      check "s3-list-renders" <|
        head.startsWith "GET /my-bucket?list-type=2&prefix=a%20b%2F&max-keys=10 HTTP/1.1\r\n"
  match S3.putObject endpoint object "hello".toUTF8 (some "text/plain") with
  | .error _ => check "s3-put-renders" false
  | .ok request =>
      match SigV4.signRequest {
          request
          credentials
          timestamp := presignTimestamp
          region := "us-east-1" } with
      | .error _ => check "s3-put-signs" false
      | .ok signedRequest =>
          let head := headText signedRequest
          check "s3-put-signs" <|
            head.startsWith "PUT /my-bucket/dir/a%20b.txt HTTP/1.1\r\n" &&
              head.contains "x-amz-content-sha256:" &&
              head.contains "Authorization: AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/" &&
              head.contains "Content-Length: 5\r\n"
          check "s3-put-payload-hash" <|
            headerValue? signedRequest "x-amz-content-sha256" ==
              some (ScCrypto.sha256Hex "hello".toUTF8)

  -- A source-backed request with neither a payload hash nor `unsignedPayload` is refused: the
  -- signer does not open the source, so it cannot digest bytes it never read. The whole-body
  -- array is empty, which is what an unfixed signer would have hashed instead.
  let sourcePiece : ByteArray := "payload".toUTF8
  let source : Http.BodySource :=
    { length := some sourcePiece.size
      openReader := do
        let cursor ← IO.mkRef (some sourcePiece)
        pure { next := do
          match ← cursor.get with
          | some bytes =>
            cursor.set none
            pure (.piece bytes)
          | none => pure .end } }
  let sourceUrl : Http.Url :=
    { scheme := "https", host := "s3.example.com", path := "/my-bucket/dir/a%20b.txt" }
  let sourceRequest : Http.Request :=
    { method := .put, url := sourceUrl, bodySource := some source }
  match SigV4.signRequest {
      request := sourceRequest
      credentials
      timestamp := presignTimestamp
      region := "us-east-1" } with
  | .error _ =>
      check "sigv4-source-backed-refused" true
  | .ok _ =>
      check "sigv4-source-backed-refused" false

  -- A source-backed request that names the digest of the bytes it will stream signs exactly that
  -- hash, and the canonical `Host` is the rendered DNS authority.
  let sourceHash : String := ScCrypto.sha256Hex sourcePiece
  match SigV4.signRequest {
      request := sourceRequest
      credentials
      timestamp := presignTimestamp
      region := "us-east-1"
      payloadHash := some sourceHash
      unsignedPayload := false } with
  | .error _ => check "sigv4-source-backed-explicit-hash" false
  | .ok signedSourceRequest =>
      let sourceUri := if sourceUrl.path.isEmpty then "/" else sourceUrl.path
      check "sigv4-source-backed-explicit-hash" <|
        headerValue? signedSourceRequest "x-amz-content-sha256" == some sourceHash &&
          (match hostHeader? (headText signedSourceRequest) with
           | some host =>
               headerValue? signedSourceRequest "Authorization" ==
                 some (expectedAuthorization credentials presignTimestamp "us-east-1"
                   sourceRequest.method.toString sourceUri sourceHash host)
           | none => false)

  -- A source-backed request that selects the unsigned payload signs the S3 literal instead of a
  -- digest, over the same rendered DNS authority.
  match SigV4.signRequest {
      request := sourceRequest
      credentials
      timestamp := presignTimestamp
      region := "us-east-1"
      payloadHash := none
      unsignedPayload := true } with
  | .error _ => check "sigv4-source-backed-unsigned" false
  | .ok signedSourceRequest =>
      let sourceUri := if sourceUrl.path.isEmpty then "/" else sourceUrl.path
      check "sigv4-source-backed-unsigned" <|
        headerValue? signedSourceRequest "x-amz-content-sha256" == some "UNSIGNED-PAYLOAD" &&
          (match hostHeader? (headText signedSourceRequest) with
           | some host =>
               headerValue? signedSourceRequest "Authorization" ==
                 some (expectedAuthorization credentials presignTimestamp "us-east-1"
                   sourceRequest.method.toString sourceUri "UNSIGNED-PAYLOAD" host)
           | none => false)

  -- Signing an IPv6 URL: the canonical `Host` is what the HTTP renderer writes, brackets and
  -- port included, so the signed authority is the one the request carries.
  let ipv6Url : Http.Url :=
    { scheme := "https", host := "2001:db8::1", port := some 9000,
      path := "/my-bucket/dir/a%20b.txt" }
  let ipv6Body : ByteArray := "hello".toUTF8
  let ipv6PayloadHash : String := ScCrypto.sha256Hex ipv6Body
  let ipv6Request : Http.Request := { method := .put, url := ipv6Url, body := ipv6Body }
  match SigV4.signRequest {
      request := ipv6Request
      credentials
      timestamp := presignTimestamp
      region := "us-east-1"
      payloadHash := some ipv6PayloadHash } with
  | .error _ => check "sigv4-ipv6-host-matches-render" false
  | .ok signedRequest =>
      let renderedHost := hostHeader? (headText signedRequest)
      check "sigv4-ipv6-host-matches-render" <|
        renderedHost == some (SigV4.authority ipv6Url)
      match renderedHost with
      | none => check "sigv4-ipv6-signature-uses-rendered-host" false
      | some host =>
          let uri := if ipv6Url.path.isEmpty then "/" else ipv6Url.path
          check "sigv4-ipv6-signature-uses-rendered-host" <|
            headerValue? signedRequest "Authorization" ==
              some (expectedAuthorization credentials presignTimestamp "us-east-1"
                ipv6Request.method.toString uri ipv6PayloadHash host)

  -- Control: a DNS host with a port signs the plain `host:port` authority the renderer writes,
  -- and the signature covers exactly that field.
  let plainUrl : Http.Url :=
    { scheme := "https", host := "s3.example.com", port := some 9000,
      path := "/my-bucket/dir/a%20b.txt" }
  let plainRequest : Http.Request := { method := .put, url := plainUrl, body := ipv6Body }
  match SigV4.signRequest {
      request := plainRequest
      credentials
      timestamp := presignTimestamp
      region := "us-east-1"
      payloadHash := some ipv6PayloadHash } with
  | .error _ => check "sigv4-host-plain-port-unchanged" false
  | .ok signedRequest =>
      let renderedHost := hostHeader? (headText signedRequest)
      check "sigv4-host-plain-port-unchanged" <|
        renderedHost == some "s3.example.com:9000" &&
          SigV4.authority plainUrl == "s3.example.com:9000"
      let uri := if plainUrl.path.isEmpty then "/" else plainUrl.path
      check "sigv4-plain-host-signature-uses-rendered-host" <|
        match renderedHost with
        | some host =>
            headerValue? signedRequest "Authorization" ==
              some (expectedAuthorization credentials presignTimestamp "us-east-1"
                plainRequest.method.toString uri ipv6PayloadHash host)
        | none => false

  match S3.uploadPart endpoint object "upload-1" 0 ByteArray.empty with
  | .ok _ => check "s3-part-number-refused" false
  | .error _ => check "s3-part-number-refused" true
  match S3.completeMultipartUpload endpoint object "upload-1" #[(1, "\"etag-1\"")] with
  | .error _ => check "s3-complete-body" false
  | .ok request =>
      check "s3-complete-body" <| (String.fromUTF8? request.body).getD "" ==
        "<CompleteMultipartUpload><Part><PartNumber>1</PartNumber>" ++
          "<ETag>&quot;etag-1&quot;</ETag></Part></CompleteMultipartUpload>"

  let failed ← failures.get
  let ran ← total.get
  IO.println s!"\n{ran - failed}/{ran} cases passed"
  if failed > 0 then
    IO.Process.exit 1
