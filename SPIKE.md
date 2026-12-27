# Spike: an S3-compatible blob library in Lean

**Historical scope.** This page records the spike and the conclusions it reached at the time.
Two of them describe that moment rather than the shipped package: the Verdict's "No OpenSSL
bridge is needed" and the Commonalities recommendation to "Keep `sc-blob-lean`'s pure
primitives". The released package takes SHA-256 from OpenSSL through `sc-crypto-ffi`, implements
HMAC-SHA256, lowercase hex, and base64 in Lean, and does not depend on the sibling
`sc-crypto-pure`, which carries the pure-Lean SHA-256 variant (`README.md`, `AGENTS.md`).

**Question.** What goes into a Lean 4 client for S3-like object storage, layered on
`sc-http-lean`, covering AWS S3, Google Cloud Storage, and Azure Blob, with unnamed
S3-compatible systems treated only as test targets, and with client-side formal verification?

**Verdict.** The shape works, and the two risky unknowns are settled:

1. **Signing needs no native crypto.** SigV4 (and Azure SharedKey/SAS) is SHA-256,
   HMAC-SHA256, lowercase hex, and base64. A pure Lean implementation reproduces the published
   AWS vectors exactly, including the S3 presigned-URL example. No OpenSSL bridge is needed.
2. **`sc-http-lean` is the right base.** At spike time the package pinned upstream tag
   `v0.6.0`, resolved to commit `d3648cf651880d97af92c22ba94886f9bd43c6f9`. This revision carries streamed request
   bodies, connection reuse, and the shared `Http.Time`, authority/target, header-values, and
   encoded-pair helpers, plus the upstream #35 early-response exchange, #40 buffered body
   bound, and #53 early response while a source-backed body is written.
   `Blob.SigV4.signRequest` refuses a source-backed request without
   explicit `payloadHash` or `UNSIGNED-PAYLOAD`, so it cannot sign the empty whole-body field
   while a `BodySource` supplies bytes. The signer uses `Http.Wire.requestAuthority` so its
   canonical Host matches the wire renderer.

**Pinned upstream state at spike time.** Tag `v0.6.0` is annotated: tag object
`e4fd76b9ff55acfb7ffcb316a68ae347c4df45e3` resolves to commit
`d3648cf651880d97af92c22ba94886f9bd43c6f9`. The pinned revision provides `Request.bodySource`,
replayable `BodySource` and `BodyReader`, `Http.Session`, `Http.Session.Pool`,
`ConnectionMode`, `Http.Time`, `Http.Wire.requestAuthority` and `requestTarget`,
`Http.Request.headerValues`, `Http.Query.encodedPairs`, the early final-response exchange
(#35), the buffered response body bound (#40), and the early response while a source-backed
request body is written (#53); it includes the v0.5.1 `sc_tls` v0.3.0 TLS change. The local
`Blob.Time` formatter is retired in favour of `Http.Time`. Still open: deterministic socket
release on an abandoned `TransportStd` exchange (#14), deadline/cancellation during
DNS/connect/TLS write (#15), a LeanIn exchange-wide absolute deadline (#29), header construction
ergonomics (#30), UTF-8 header text (#31), and a `TransportStd` connect timeout (#32); the
effect-generic session/pool (#33) and pooled streaming (#34) remain unadopted. Upstream #50, the
migration to LeanIn `v0.7.0`, is pending and postponed upstream, so the pinned revision keeps
LeanIn `v0.6.1` and the adapter packages build against that; #19 (HTTP/2) is unrelated to this
path.

**Historical baseline.** The earlier pin was tag `v0.2.0`, annotated tag object
`b8f4693c7166e91d950b8309472c07f67f158575`, resolving to commit
`4dd0a6e1704892fc523855f64c47dae681872a6c`. At that pin, `origin/main` was
`7d461ca64a40ece86d71dc7ed99a910d95154385`, two documentation commits past the tag. The
previous local baseline was `ba60693`; its 26/26 check result is historical and is not evidence
for the current pin.

The spike also found overlap with in-development Scidonia libraries. The HTTP-value and adapter
duplication is resolved: the sibling cloud client now depends on `sc-http-lean` rather than
defining a second model. What remains is listed in
[Commonalities](#commonalities-with-other-in-development-libraries).

**Dependency boundary.** sc-blob-lean depends only on `sc-http-lean` (and, in adapter packages, its
transport packages). It does not depend on the sibling cloud client; that project is context for
how Google and Azure APIs are shaped, not a code dependency. Both clients sit on
`sc-http-lean`, and generic behavior shared by both belongs upstream there rather than in a
client-to-client edge.

**Non-dependency (Python reference).** sc-blob-lean is standalone Lean. It does not depend on,
invoke, or bind a Python blob library (or any Python process). That project is read only as evidence for provider URL
patterns and range semantics; none of its code runs as part of this library.

## What the spike contains

| Path | What it establishes |
| --- | --- |
| `ScCrypto` (`sc-crypto-ffi`) | SHA-256 (FIPS 180-4) from OpenSSL through that package's bridge; HMAC-SHA256 (RFC 2104), lowercase hex, and base64 (RFC 4648) in Lean. The pure-Lean SHA-256 the spike wrote now lives in the sibling `sc-crypto-pure` package, which shares the same API and is not a dependency. |
| `Blob/SigV4.lean` | AWS UriEncode, canonical query, canonical headers, canonical request, string to sign, signing key, header signing, presigning. One kernel-checked invariant. |
| `Blob/S3.lean` | Endpoint model, bucket/object URLs (path-style and virtual-host), and request builders for get/head/put/delete/list/list-buckets/create/upload-part/complete/abort. |
| `Blob/Transport.lean` | The runtime capability (`buffered` and `streaming`), and a signing client whose clock is an effect. |
| `check/SpikeCheck.lean` | 33 executable cases: primitive vectors, published SigV4 vectors, source-backed strategy refusal/acceptance, and request-render checks. |

Evidence after the final code changes:

```bash
nix develop path:$PWD -c lake build
nix develop path:$PWD -c bash -c 'lake build blob-spike-check && lake exe blob-spike-check'
```

```text
Build completed successfully; 33/33 cases passed.
```

The published vectors that pass:

- SHA-256 of `""`, `"abc"`, and the two-block FIPS example.
- HMAC-SHA256 RFC 4231 cases 1 and 2.
- The AWS IAM `ListUsers` header-signing example: canonical-request hash
  `f536975d…`, signature `5d672d79…`, and the full `Authorization` header.
- The S3 presigned-URL example: signature `aeeed9bb…` and the exact rendered URL, including
  uppercase percent escapes and `UNSIGNED-PAYLOAD`.

The pinned spike check also confirms that a source-backed request without either payload
strategy is refused, that the IPv6 signer Host matches the rendered Host and its signature, and
that the existing DNS host-and-port spelling is unchanged.

The theorem `Blob.SigV4.mem_sortPairs` is kernel-checked; `#print axioms` reports
`[propext, Classical.choice, Quot.sound]`. It states that canonical query construction is a
permutation of the input parameters, so sorting neither drops nor invents a parameter.

## How `sc-http-lean` fits

### What is already right

- **The exchange is data.** `Http.Request`, `Http.Response`, `Http.Url`, `Http.Header`, and
  `Http.Query` let an operation be built, signed, and inspected without a socket.
- **Encoding is already correct for SigV4.** `Http.percentEncode` is byte-wise, leaves the RFC
  3986 unreserved set alone (including `~`), encodes space as `%20`, and writes uppercase hex.
  `Http.encodePath` preserves `/`. The presigned vector passing is direct evidence.
- **Signed links survive.** `Url.path` is stored encoded and `Query.raw` is byte-exact, which is
  the property a presigned URL needs.
- **Response bodies stream.** `Http.Engine` emits `bodyChunk` as bytes arrive; the adapters
  expose `nextEvent`/`Stream.read?`. Object GET does not need to buffer.
- **Request bodies stream, upstream.** `Request.bodySource` carries a replayable
  `BodySource`/`BodyReader`; the adapters pull one piece at a time. A declared length becomes
  `Content-Length`, and an absent length is framed with chunked coding. This is the large-upload
  path, and the object PUT and multipart part-upload builders accept both forms.
- **A session and a pool exist, upstream.** `Http.Session` applies the retry and redirect
  decisions; `Http.Session.Pool` reuses a connection by origin once the prior response is
  complete. `TransportStd` and `TransportLeanin` expose pooled routes, and
  `renderRequestHead` takes a `ConnectionMode` (`.closing` or `.keepAlive`) instead of always
  writing `Connection: close`.
- **The engine is clock-free.** Deadline and cancellation arrive as `Input.deadline`/`.cancel`.
  SigV4's timestamp belongs at the same seam: the spike's `Client.clock : m Timestamp`.
- **Request rendering is strict.** `renderRequestHead` validates `Host`, refuses conflicting or
  duplicate `Content-Length`, refuses a caller-supplied `Transfer-Encoding`, and writes the
  connection field from its mode.

### Gaps and consequences

| Status | Consequence for `sc-blob-lean` | Action |
| --- | --- | --- |
| Delivered upstream: `Request.bodySource` with `BodySource`/`BodyReader` (#18) | The S3 object PUT (`PutBody.source`) and multipart part upload (`PartBody.source`) accept a replayable source; other S3 operations remain whole-body only. A source is never opened or hashed here, so it is signed as `UNSIGNED-PAYLOAD` and its declared length supplies `Content-Length`. | `signRequest` refuses a source without explicit `payloadHash` or `UNSIGNED-PAYLOAD`, so a source-taking operation must select the policy explicitly. |
| Delivered upstream: `Http.Session` applies retry and redirect (#11); `Http.Session.Pool` reuses connections (#12); `ConnectionMode.keepAlive` exists | These APIs are present in the pinned dependency; this spike retains the generic `Blob.Transport` seam and does not yet integrate the session or pool. | Use the session/pool for buffered operations when those operation and adapter paths land. |
| The renderer still refuses a caller-supplied `Transfer-Encoding` | AWS SigV4 streaming (`aws-chunked`) is unavailable; a source without a declared length uses ordinary chunked framing, not signed chunks. | Use a declared length and `UNSIGNED-PAYLOAD` (or a two-pass hash); do not use `aws-chunked`. |
| XML parsing | S3 listings, multipart completion responses, and errors are XML. | Use pinned `lexpat`; `sc-blob-lean` keeps only the S3 schema mapping and a bounded completion writer. |
| No digest/HMAC/base64 in the HTTP package | Signing is impossible without a crypto layer. | `sc-blob-lean` carries pure primitives (this spike); keep them transport-independent. |
| Open #14: no deterministic socket close for an abandoned `TransportStd` exchange | A deadline, cancellation, or dropped stream can hold the socket and TLS session until GC. | Prefer completion; cap abandoned work; track #14. |
| Open #15: DNS, connect, and TLS write can outlast a deadline or cancellation | A stalled connect or write is bounded only by the operating system. | Use the exchange deadline plus an outer bound; track #15. |
| Open #29: LeanIn `readDeadline` is per-read, not exchange-wide | An exchange whose reads each fit can exceed the caller's total budget. | Pass an outer bound where the caller can; track #29. |
| Open #30/#31: `Header.of?` is the only constructor; no UTF-8 header-text helper | Fixed headers are fine; user-supplied `Content-Type` metadata may need conversion. | Keep metadata ASCII; track #30/#31 if a provider needs otherwise. |
| Open #32: no `TransportStd` connect timeout | Endpoint failover can spend the whole exchange deadline on one connect. | Use the exchange deadline; track #32. |
| Delivered upstream: IPv6 authorities and noncanonical ports (#20, PR #25) | Not needed for the provider endpoints here. | Keep endpoints as DNS names. |

### Adapter fit

- **`TransportStd`** gives `exchange` (writes the request before returning) and `nextEvent`
  (head, body chunks, trailers, completion), with a per-exchange deadline and cancellation
  token. It reads no clock for signing, which is correct: the caller supplies the timestamp
  before the exchange starts. Its `Pool` module supplies `Http.Session.Pool` carriers over
  `Std.Async`, including a `Connection` that records its reuse disposition.
- **`TransportLeanin`** gives `openStream` (returns after the response head) and `Stream.read?`,
  with caller-owned hooks, clock, stop token, and relative read bound. Its effect is
  `LeanIn.Task.EAsync Error`, so the blob client must be generic over `m`, not fixed to `IO`.
  Its `Pool` module supplies the same pool seam and runs every carrier operation on the caller's
  executor.
- **The session seam is buffered and IO.** `Http.Session.Transport` is
  `Request → IO (Except Error Response)`, and `Http.Session`/`Pool` run in `IO`. That fits
  buffered operations and the pooled routes, but not a LeanIn-native streaming operation.
  `Blob.Transport m` therefore remains useful for `streaming` and for effect genericity; when a
  generic capability lands upstream, `Blob.Transport` should extend it rather than duplicate it.

## Provider matrix

"Verified" means a primary provider page states it and is linked. "Verify" means the shape is
known but the exact operation must be confirmed during integration. The unnamed test-target row
records assumptions for local interoperability checks only: those entries are unverified and are
not a support claim.

| Provider | S3 wire API | Signing | Endpoint / region | Multipart | Presign | ListBuckets | Notable differences |
| --- | --- | --- | --- | --- | --- | --- | --- |
| **AWS S3** | Native reference | SigV4 header and query | `s3.<region>.amazonaws.com`; virtual-host and path | Yes | Yes, max 7 days | Yes | `x-amz-content-sha256` required; 301/400 region redirect; checksum defaults; ACLs and policy subresources |
| **Google Cloud Storage** | XML API, S3-compatible with `x-amz-*` extensions | SigV4 with `AWS4-HMAC-SHA256`, scope service `s3`, `aws4_request`; HMAC keys | `storage.googleapis.com`; virtual-host and path | Yes | Yes | Yes (verify) | Native JSON API is separate; OAuth bearer also works on XML API; partial S3 feature set |
| **Azure Blob** | **Not S3-compatible** | SharedKey/SharedKeyLite HMAC-SHA256, service SAS, Entra bearer | `<account>.blob.core.windows.net`; account in path | Block blobs: Put Block + Put Block List | SAS | Container list | Different REST surface, `x-ms-version`, `comp=` subresources, XML/JSON bodies, base64 signature |
| **Unnamed S3-compatible test targets** | S3 wire API for basic operations | SigV4 in principle; unverified | Caller-supplied; style, region, and aliasing unverified | Unverified | Unverified | Unverified | Local interoperability test targets only; no compatibility promise; conditional-write and precondition behavior unverified |

Sources:

- AWS SigV4 and presigning: <https://docs.aws.amazon.com/AmazonS3/latest/userguide/using-presigned-url.html>,
  <https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_sigv-create-signed-request.html>
- GCS signatures and HMAC keys: <https://cloud.google.com/storage/docs/authentication/signatures>,
  <https://cloud.google.com/storage/docs/authentication/hmackeys>
- Azure Shared Key: <https://learn.microsoft.com/en-us/rest/api/storageservices/authorize-with-shared-key>

**Design conclusion.** AWS S3 and Google Cloud Storage speak the S3 wire API, and unnamed
S3-compatible test targets are exercised through that same API. Azure does not, and forcing it
through S3 operations would hide a different resource model, a different canonicalization, and
different error bodies. The library should have one **provider-neutral blob interface** with two
protocol backends: S3 (AWS S3, GCS, and the unnamed test targets) and Azure Blob. Credentials are
a sum: SigV4 key pair, Azure SharedKey, SAS, bearer token.

## Proposed architecture

```mermaid
flowchart LR
  OP["Operation<br/>get / put / list / multipart / presign"] --> BLD["Request builder<br/>provider endpoint + encoding"]
  BLD --> AUTH["Credential & signer<br/>SigV4 / SharedKey / SAS / bearer"]
  AUTH --> TR["Transport m<br/>buffered + streaming"]
  TR --> DEC["Response decoder<br/>XML / errors / metadata"]
  DEC --> PLAN["Plan layer<br/>paging / multipart / retry / redirect"]
  PLAN --> OP
```

- **Core (`Blob.*`) is pure.** Operations are `Http.Request` values; signing is a pure function
  of request, credential, timestamp, region, service, and payload hash. No `IO`, socket, clock,
  or TLS.
- **Clock and credential acquisition are effects.** `Client m` carries `clock : m Timestamp`
  and a credential source; the signer stays pure.
- **`Transport m` is the only runtime seam.** `buffered` carries small exchanges; `streaming`
  carries object bodies. `TransportStd` and `TransportLeanin` instances live in separate adapter
  packages, so the core does not import either runtime.
- **The plan layer owns protocol policy.** Listing pagination, multipart planning/completion,
  retry, and region-redirect re-signing are operations over responses, not raw HTTP concerns.
- **Provider descriptors are data.** Endpoint, style, region, service, capability flags, and
  quirks (`x-amz-content-sha256` requirement, checksum support, ACL support) live in one table
  rather than conditionals scattered through operations.

### Operation surface

First class:

```text
getObject, headObject, putObject, deleteObject
listObjectsV2 (prefix, delimiter, continuation, start-after, max-keys)
listBuckets
createMultipartUpload, uploadPart, completeMultipartUpload, abortMultipartUpload, listParts
presignGet, presignPut
```

Second class, capability-gated per provider:

```text
copyObject, deleteObjects, listMultipartUploads
bucket location / region discovery
ACL and permission probes (AWS GetBucketAcl, GCS IAM separate; S3-compatible test targets unverified)
object tagging, lifecycle, encryption, object lock
```

The second class is where "generic" stops. A provider advertises capabilities, and a call that
is not supported fails with a typed `Unsupported` naming the provider and operation, rather than
silently degrading or returning a plausible empty value.

## Formal verification plan

The honest scope is **the client against a stated protocol contract**, not the server. We can
prove that the bytes the client builds have the properties the protocol requires; we cannot
prove that a provider accepts them, that a listing is complete under eventual consistency, or
that an ETag means what a caller hopes.

Client-side propositions worth proving:

| Area | Proposition | Why it matters |
| --- | --- | --- |
| Canonical query | Output is a permutation of the encoded input pairs, sorted by encoded name then value, with no duplicates introduced. | A dropped, reordered, or invented parameter is a signature mismatch. The permutation half is already proven. |
| Canonical headers | Output contains exactly the selected headers, lowercased, sorted, trimmed, with space runs collapsed; `SignedHeaders` names exactly those. | Silent divergence from the wire request causes `SignatureDoesNotMatch`. |
| Signing | `sign` is deterministic; the same inputs produce the same signature; changing any covered byte changes it (collision-freedom assumed from HMAC). | Determinism is provable; unforgeability is a cryptographic assumption. |
| Presign | Expiry is present and within `1..604800`; `X-Amz-Signature` is excluded from the canonical query; signed headers include `host`; rendered URL re-parses to the same query bytes. | Expiry and exact-byte rendering are frequent bugs. |
| Object keys | `encodePath` is injective on keys and preserves exactly the separators; no key can escape its bucket path (`..`, `/`, empty segment). | Path traversal and signature drift. |
| Multipart plan | Parts are contiguous, non-overlapping, cover the input; all but the last meet the minimum size; count ≤ 10,000; completion lists each part once in ascending order. | Server rejection and silent data loss. |
| Listing | With a server contract of "keys in lexicographic order, continuation resumes after the last key", pagination emits each matching key once, in order, and terminates. | Duplicate or missing objects across pages. |
| Error mapping | Every HTTP status and provider error code maps to exactly one typed class; no failure becomes a success default. | Near-silent failure. |

Non-goals, stated so they are not mistaken for gaps: server-side authorization outcomes,
eventual consistency, ETag semantics, signature acceptance, and provider-side durability.

Evidence layers:

1. **Kernel-checked theorems** for the pure propositions above, with the axiom audit restricted
   to `{propext, Classical.choice, Quot.sound}` and no `sorry`/`native_decide`.
2. **Published vectors** for crypto and signing, as in this spike, plus provider-specific
   signing examples (Azure SharedKey, GCS `GOOG4` if the native path is added).
3. **Scripted loopback peer** for request/response behavior: listing pages, multipart completion,
   301/400 region redirect, error bodies, truncated bodies. Reuse the `sc-http-lean` C-peer
   pattern; no live cloud in CI.
4. **Gated live interop** for each provider, run manually with real credentials, reported as
   observed rather than as a CI gate.

## Commonalities with other in-development libraries

Read this as context for how the other client is shaped, not as a dependency graph. sc-blob-lean
depends only on `sc-http-lean`; the sibling cloud client is another client over the same HTTP base.
Generic behavior both need belongs upstream in `sc-http-lean`, or is implemented here; it is
never imported from another client.

| Concern | Existing implementations | Overlap | Recommendation |
| --- | --- | --- | --- |
| HTTP exchange values | `sc-http-lean` `Http.Value`; the sibling cloud client depends on it | The duplicate value model is gone. | No action for `sc-blob-lean`; use `Http.Value`, no cloud dependency. |
| Percent encoding | `Http.Value`; the sibling's URI-template module (context) | `UriTemplate` still reimplements the unreserved set and uppercase-hex rule. | Use `Http.Value`. If a shared encoder is wanted, upstream it; `sc-blob-lean` does not import the sibling's URI-template module. |
| Retry policy | `Http.Policy.Retry`; the sibling's retry module (context) | Near-identical fields and decision. | `sc-blob-lean` uses `Http.Policy.Retry` directly. the sibling's retry module is not a dependency; a remaining copy there is that client's own migration. |
| Redirect policy | `Http.Policy.Redirect` and `Http.Session` | The session applies the decision; S3 region discovery is above it. | Reuse both; add `x-amz-bucket-region` handling in `sc-blob-lean`. |
| Paging | the sibling's paging module (context); S3 needs a continuation-token cursor | Same cursor idea, different token source. | Implement the S3 cursor in `sc-blob-lean`. If both clients need it, upstream a neutral cursor; do not import the sibling's paging module. |
| Transport capability | `Http.Session.Transport` (IO, buffered), `Http.Session.Pool`, adapter `pooledPool`; this spike's `Blob.Transport` | The cloud adapter stack is gone; what remains is the effect-generic streaming shape. | Use the session and pool for buffered operations and the adapter stream routes for object bodies. Keep `Blob.Transport m` for LeanIn genericity until a shared capability lands upstream. |
| Auth capability | the sibling's token source (context); the blob credential sum | The same seam only for bearer modes; SigV4 and SharedKey sign rather than present a token. | Define the blob credential sum here. that token source is context, not a dependency; upstream a neutral interface if both clients need it. |
| Crypto | LeanIn `WebSocket/Crypto` (SHA-1 + base64, private, runtime-coupled); sc-tls OpenSSL bridge (no digest exports); this spike (SHA-256/HMAC/base64) | Base64 duplicated; SHA-1 is not enough for SigV4. | Keep `sc-blob-lean`'s pure primitives; if a shared `sc-crypto-lean` appears, move them and keep the vectors as the contract. No cloud dependency. |
| Test harness | `sc-http-lean` `tests/suite` + C loopback peer; the sibling's test harness (context) | Two idioms for scripted HTTP behavior. | `sc-blob-lean` uses the `sc-http-lean` peer and pure vector checks; no sibling test-harness dependency and no live cloud in CI. |
| Presigned-URL surface | a Python blob reference (not a dependency) | Provider URL patterns, range semantics, stat via range GET. | Read the patterns and semantics as evidence; implement the surface natively in Lean. No dependency, subprocess, or binding. |

The **HTTP/transport consolidation is delivered**: the sibling cloud client depends on
`sc-http-lean` rather than defining a second model. sc-blob-lean follows the same rule: one base, no
client-to-client edge. Every later fix (streaming request bodies, redirect handling, TLS
behavior, deadline semantics) has one owner.

Filed upstream, so the client does not carry a private workaround for each; the `v0.6.0` pin now
supplies #35-#40 and #53:

| Issue | Gap |
| --- | --- |
| #33 | Effect-generic session/pool driver |
| #34 | Streamed response over a pooled carrier |
| #35 | Early final response during a request-body write. Landed in `v0.5.0`. |
| #36 | Pure UTC date/time formatting. Landed as `Http.Time`; the local formatter is retired. |
| #37 | Public authority and origin-form target helpers. Landed; SigV4 signs `Http.Wire.requestAuthority`, the Azure client validates `Http.Wire.requestTarget`, and the canonical URI stays the already-encoded path. |
| #38 | All header values and a combine rule. Landed as `Http.Request.headerValues`; the client signs its explicit unique header set and refuses a repeated signed header, so it has no callsite. |
| #39 | Encoded pairs from a raw query. Landed as `Http.Query.encodedPairs`; used for received-query field inspection, while signing still refuses raw query text. |
| #40 | Buffered response body bound. Landed upstream. |
| #53 | Early final response while a source-backed request body is written. Landed in `v0.6.0`. |
| #50 | LeanIn `v0.7.0` migration. Pending: postponed upstream, so the pin keeps LeanIn `v0.6.1`. |

Already open and not duplicated: #14 (abandoned `TransportStd` socket), #15 (deadline during
DNS/connect/TLS write), #29 (LeanIn absolute deadline), #30 (header construction), #31 (UTF-8
header text), #32 (`TransportStd` connect timeout).

## Milestones

| Milestone | Outcome | Evidence |
| --- | --- | --- |
| **M0 (this spike)** | Crypto, SigV4, S3 request builders, transport shape, design and provider matrix. | Historical: 33/33 vector, signing and render checks on the earlier `v0.2.0` pin, revision `4dd0a6e1704892fc523855f64c47dae681872a6c`; one kernel-checked invariant. |
| **M1** | S3 read/write core: get/head/put/delete, ListObjectsV2 with prefix and continuation, ListBuckets, S3 XML decoding over `lexpat`, typed error mapping, `Http.Session`/pool over both adapters, and object-body streaming. | Scripted peer contracts per operation; AWS vectors; buffered operations through the session and object bodies through the streaming route. |
| **M2** | Multipart: plan, part upload, completion document, ETag chaining, abort, list-parts; S3 region discovery and re-signing above `Http.Session`. | Plan theorems; peer scenarios for each part failure and completion; redirect scenario. |
| **M3** | Presigning: GET and PUT, expiry bounds, signed headers, exact rendering; a URL-only surface for stat/get/put. | Vector and theorem evidence; round-trip render/parse checks. |
| **M4** | Providers: GCS XML, AWS S3, and unnamed S3-compatible test targets; capability table; gated live interop. | Per-provider matrix check; live report, not a CI gate. |
| **M5** | Azure Blob backend: SharedKey/SAS/bearer, block blobs, container listing, error mapping; shared neutral client interface. | Azure signing vectors; peer scenarios; cross-backend contract suite. |
| **M6** | Verification pass: sortedness/no-duplicate headers, signing determinism, key injectivity, multipart and listing invariants; axiom audit. | Kernel-checked theorems; audit output. |

## Open decisions

1. **Streaming uploads. Resolved for the object PUT and multipart part upload.**
   `sc-http-lean` v0.6.0 provides `Request.bodySource` with replayable
   `BodySource`/`BodyReader`; the package was pinned at
   `d3648cf651880d97af92c22ba94886f9bd43c6f9` (now `v0.33.0`,
   `55ecb905da71ba356c24df17735f8a45f51f22c6`, annotated tag object
   `f680641b1b3a249846be1c82561db15001bde656`, with LeanIn `v0.34.1` and `sc_tls` `v0.9.0`;
   earlier interim pins were `v0.30.0`, `03b56b41dd8a80ef58566ed564f51e43c2d3ef3d`, annotated
   tag object `01b9ff80e9dc85755c6ed035df37d6139c906bf0`, `v0.29.0`,
   `b3e08795ea06af0ec02ef3d3d0487270b57b829f`, annotated
   tag object `8d976b36ebe74de3d1b070fb1168aefa09baea40`, with LeanIn `v0.34.0`, `v0.28.0`,
   `bf55551a257b6e5f16b24fe1b19098efdf725bb9` and `v0.27.0`,
   `fba6003f499a8cd7fc6deeeb9bb158f2c369b27b`). Those two operations accept either a whole
   `ByteArray` or a source, while other S3 operations remain whole-body only. A source request
   is signed as `UNSIGNED-PAYLOAD` because the builders never open or hash it, its declared
   length supplies `Content-Length`, and an undeclared length uses ordinary chunked framing
   rather than `aws-chunked`. `signRequest` refuses a source-backed request unless an explicit
   payload hash or `UNSIGNED-PAYLOAD` is selected.
2. **XML reader and writer. Resolved: use `scidonia/lexpat`.** A hand-written parser was
   rejected; common format parsers are dependencies, not this library's code. `lexpat` is pinned
   at the `dag/xml-writer` branch commit `5f9a8fb9b622670c67392866a3089c26f16edf3c` (the
   `v0.1.0` tag is not yet published; move to the tag when available). The S3-compatible
   response events map onto the S3 types; the multipart completion writer uses lexpat's writer,
   not an in-tree writer.
3. **One client or two.** A neutral `Blob` interface with S3 and Azure backends, or an S3-only
   interface plus an Azure adapter that is explicitly different? Recommendation: neutral
   interface for get/put/list/delete/presign; Azure-only features stay behind capability-gated
   extensions.
4. **Credential providers.** Static keys first; then environment/file; then instance roles,
   workload identity, and Entra. Presigned URLs need no credential at use time, which is a good
   first public surface.
5. **`sc-http-lean` pin.** At spike time, `lakefile.lean` required tag `v0.6.0`; the annotated
   tag object was `e4fd76b9ff55acfb7ffcb316a68ae347c4df45e3`, and the Lake-generated manifest
   recorded `inputRev: v0.6.0` and peeled revision
   `d3648cf651880d97af92c22ba94886f9bd43c6f9`. The pin has since moved to `v0.33.0`
   (`55ecb905da71ba356c24df17735f8a45f51f22c6`, annotated tag object
   `f680641b1b3a249846be1c82561db15001bde656`), after the interim `v0.30.0`
   (`03b56b41dd8a80ef58566ed564f51e43c2d3ef3d`, annotated tag object
   `01b9ff80e9dc85755c6ed035df37d6139c906bf0`), `v0.29.0`
   (`b3e08795ea06af0ec02ef3d3d0487270b57b829f`, annotated tag object
   `8d976b36ebe74de3d1b070fb1168aefa09baea40`, with LeanIn `v0.34.0`), `v0.28.0`
   (`bf55551a257b6e5f16b24fe1b19098efdf725bb9`, annotated tag object
   `d686161ad1564aa7f8488767d2a46011c7b78417`) and `v0.27.0`
   (`fba6003f499a8cd7fc6deeeb9bb158f2c369b27b`) pins, with LeanIn `v0.34.1` and `sc_tls` `v0.9.0`; this section records the spike-time baseline. The
   earlier `v0.5.0` pin (`8611f026e4fbac3f0a372322662f8e62bf1a7956` →
   `ef92459f3da8972b062351fa286b85f9a1a5b0f4`), the `v0.4.0` pin
   (`b843d56fc1be36d369307204cf60d8d8726250ee` →
   `2124189bc88689db7ae9b40f71579b0c6db29cd8`), the `v0.2.0` pin
   (`b8f4693c7166e91d950b8309472c07f67f158575` →
   `4dd0a6e1704892fc523855f64c47dae681872a6c`), and the prior path baseline `ba60693` are
   historical. The vectors, request checks, source-refusal guard, authority parity, and axiom
   audit are run against the revision a result names.
6. **Checksums.** AWS SDKs increasingly add `x-amz-checksum-*` by default; not every
   S3-compatible provider accepts them. Recommendation: send none unless requested, and add
   CRC32C/SHA-256 as an opt-in capability.
7. **Secret handling.** Credentials and presigned URLs are bearer material. The API must redact
   them in `Repr`/logs, never include them in error strings, and treat a presigned URL as a
   secret in examples. This is a security floor for the delivery, not a later hardening task.

## References

- `sc-http-lean`: `Http/Value.lean`, `Http/Engine.lean`, `Http/Wire`, `Http/Policy`,
  `packages/transport-std`, `packages/transport-leanin`.
- The sibling cloud client: context only, not a dependency. Its paging, retry, URI-template,
  and auth modules describe how that Google-shaped client solved adjacent problems; its HTTP
  module is gone as the client moves onto `sc-http-lean`.
- A Python blob reference: reading only, no dependency or invocation; its provider detection
  and range/stat/get/put code were read as evidence.
- AWS SigV4 test material: the IAM and S3 presigned examples above; RFC 4231, FIPS 180-4,
  RFC 4648 for the primitives.
