# Presigned URL contracts

The presign surface is pure. A caller supplies an endpoint, an object reference, the credential
the link carries, the epoch second the signature covers, the link lifetime in seconds, and the
extra header fields to sign. Each call returns either a typed refusal or a `PresignedUrl`, whose
complete text is written only by `render`.

These contracts state what a downstream caller observes at that boundary. Each is a downstream
Lean check in this directory. A check prints one `PASS` or `FAIL` line per case, never prints a
link, a credential, a token, a signature, or a signing key, and exits nonzero when a case fails.

### C1 — a presigned GET renders the published vector and a PUT signs the method

- **Actor:** a downstream S3 application caller.
- **Boundary:** `Blob.S3.objectUrl`, `Blob.S3.Presign.presignGet`, and
  `Blob.S3.Presign.presignPut`.
- **Given:** endpoint `s3.amazonaws.com` in virtual-host style, region `us-east-1`; object
  `examplebucket/test.txt`; the published example credential; epoch `1369353600`; lifetime
  `86400` seconds; no extra signed header.
- **When:** the caller builds the ordinary object URL and presigns the same object once as `GET`
  and once as `PUT`.
- **Then:** the ordinary object URL carries no `X-Amz-Expires` field; each presigned link carries
  exactly one; the rendered GET link is byte for byte the published AWS SigV4 example link; and
  the returned PUT link's signature, recomputed from that link's own path, query, and authority
  with method `PUT`, equals the signature the link carries and differs from the GET signature.
- **Why:** the method is part of the canonical request, so a PUT link must not carry a GET
  signature. No second published PUT link exists; the PUT case is bound by recomputation from the
  returned link.

### C2 — the accepted lifetime is one second through seven days

- **Actor:** a downstream S3 application caller.
- **Boundary:** `Blob.S3.Presign.presignGet`, varying only the lifetime.
- **Given:** the fixed endpoint, object, credential, and epoch second; lifetimes `1`, `604800`,
  `0`, and `604801` seconds.
- **When:** the caller presigns the object once per lifetime.
- **Then:** `1` and `604800` produce a successful result; `0` and `604801` produce the
  `expiryOutOfRange` refusal carrying exactly the rejected number.
- **Why:** S3 accepts a link lifetime of at least one second and at most seven days, and a refusal
  must be typed and carry the value it rejected rather than a free-form message.

### C3 — a selected header is signed into the returned link

- **Actor:** a downstream caller requesting a ranged GET.
- **Boundary:** `Blob.S3.Presign.presignGet` with the selected header `Range: bytes=0-9`, and the
  public SigV4 calculation helpers a caller can run independently.
- **Given:** the fixed endpoint, object, credential, epoch second, and lifetime; the exact caller
  header value `bytes=0-9`.
- **When:** the caller presigns the object with that one selected header and inspects the returned
  link through `render`.
- **Then:** the link's `X-Amz-SignedHeaders` is exactly `host;range`, and recomputing the
  signature from the link's own path, query, and authority, with `host` bound to that authority
  and `range` bound to the exact caller value, equals the signature parsed from the same link.
- **Why:** a ranged GET is only valid if the range the caller will send is the range the signature
  covers; the signature, not a token search, is what binds both operands.

### C4a — printing a signer credential discloses nothing

- **Actor:** a downstream signer caller that prints `Blob.SigV4.Credentials`.
- **Boundary:** the public `Repr` instance of `Blob.SigV4.Credentials`.
- **Given:** a credential whose access key, secret key, and session token are distinct sentinels.
- **When:** the caller renders the credential with `Repr`.
- **Then:** the rendered text contains no sentinel, while the same detector finds each sentinel in
  a raw field-bearing control text, so the absence is the redaction and not a blind detector.
- **Why:** a credential is bearer material; an accidental log or diagnostic must not disclose it.

### C4b — the derived signing key is not a public name

- **Actor:** a downstream Lean module that imports `Blob.SigV4`.
- **Boundary:** module compilation.
- **Given:** a module that names `Blob.SigV4.signingKey` and also names the public
  `Blob.SigV4.signature`.
- **When:** the module compiles.
- **Then:** compilation reports the unknown-identifier diagnostic for `signingKey`, and a compile
  guard pins that exact diagnostic; the same module pins the public `Blob.SigV4.signature` with
  its expected `#guard_msgs` result as the affirmative control, alongside the unchanged
  `signingKey` guard. A module that can name the key makes the private guard fail; a module that
  cannot reach the public name makes the control fail, so neither outcome reads as the other.
- **Why:** the key derived from the secret is as sensitive as the secret; only `signature` may
  consume it.

### C4c — presign data values redact their parts and render only on request

- **Actor:** a downstream Lean consumer of the presign data values.
- **Boundary:** the public `Repr` instances of `Blob.S3.Presign.Credentials`,
  `Blob.S3.Presign.PresignedUrl`, and `Blob.S3.Presign.Error`, and the explicit `render`
  operation of `PresignedUrl`. The case constructs data values only and calls no presign or sign
  operation.
- **Given:** a credential carrying distinct access-key, secret-key, and session-token sentinels; a
  link value whose query carries the access-key, token, and signature sentinels; and every typed
  error value.
- **When:** the consumer prints each value with `Repr` and renders the link once.
- **Then:** no printed value contains an access-key, secret-key, token, signing-key, or signature
  marker; `render` is the positive control that does carry the access key, token, and signature,
  and the raw secret input is the detector control for the secret key.
- **Why:** the data value is bearer material as soon as it is rendered, so only the deliberate
  `render` call may write it.

### C5 — a caller-selected host is refused, not signed

- **Actor:** a downstream S3 application caller.
- **Boundary:** `Blob.S3.Presign.presignGet`.
- **Given:** the fixed endpoint, object, credential, epoch second `1369353600`, lifetime `86400`
  seconds, and the selected header `("Host", "caller.example")`.
- **When:** the caller presigns the object as `GET` with that header selected.
- **Then:** the public result is exactly the typed refusal `.hostHeaderNotSelectable`.
- **Why:** the presigner supplies and signs `host` from the URL authority, so a caller-selected
  host could disagree with the authority the receiving server resolves.

### C6 — selected header names are unique ignoring letter case

- **Actor:** a downstream S3 application caller.
- **Boundary:** `Blob.S3.Presign.presignGet`.
- **Given:** the fixed endpoint, object, credential, epoch second `1369353600`, lifetime `86400`
  seconds, and the selected headers `("Range", "bytes=0-9")` and `("range", "bytes=10-19")`.
- **When:** the caller presigns the object as `GET` with both headers selected.
- **Then:** the public result is exactly the typed refusal `.duplicateHeader`.
- **Why:** a field signed twice under two spellings would let the signed bytes and the sent bytes
  disagree; the refusal is exact and carries no header text.
