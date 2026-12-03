# Spike: an S3-compatible blob library in Lean

**Question.** What goes into a Lean 4 client for S3-like object storage, layered on
`sc-http-lean`, covering AWS S3, Google Cloud Storage, Azure Blob, Cloudflare R2, Backblaze B2,
and Hetzner Object Storage, with client-side formal verification?

**Verdict.** The shape works, and the two risky unknowns are settled:

1. **Signing needs no native crypto.** SigV4 (and Azure SharedKey/SAS) is SHA-256,
   HMAC-SHA256, lowercase hex, and base64. A pure Lean implementation reproduces the published
   AWS vectors exactly, including the S3 presigned-URL example. No OpenSSL bridge is needed.
2. **`sc-http-lean` is the right base, with one structural limit.** Its `Request`/`Response`
   values, request renderer, pure engine, and streamed response body fit. Its request body is a
   single `ByteArray` written once, so uploads are bounded by memory. That is acceptable for
   multipart parts and needs an upstream streaming-request-body change for whole-object PUT of
   large bodies.

The spike also found substantial overlap with in-development Scidonia libraries: a duplicated
retry policy and, until the in-flight HTTP migration lands, a transitional duplication of the
HTTP values and transport adapters. Those are listed in
[Commonalities](#commonalities-with-other-in-development-libraries) with a recommendation for
each.

**Non-dependency.** sc-blob is standalone Lean. It does not depend on, invoke, or bind
`urlblob` (or any Python process). That project is read only as evidence for provider URL
patterns and range semantics; none of its code runs as part of this library.

## What the spike contains

| Path | What it establishes |
| --- | --- |
| `Blob/Crypto.lean` | SHA-256 (FIPS 180-4), HMAC-SHA256 (RFC 2104), lowercase hex, base64 (RFC 4648), in pure Lean. |
| `Blob/SigV4.lean` | AWS UriEncode, canonical query, canonical headers, canonical request, string to sign, signing key, header signing, presigning. One kernel-checked invariant. |
| `Blob/S3.lean` | Endpoint model, bucket/object URLs (path-style and virtual-host), and request builders for get/head/put/delete/list/list-buckets/create/upload-part/complete/abort. |
| `Blob/Transport.lean` | The runtime capability (`buffered` and `streaming`), and a signing client whose clock is an effect. |
| `check/SpikeCheck.lean` | 26 executable cases: primitive vectors, published SigV4 vectors, and request-render checks. |

Evidence, run after the last edit:

```bash
nix develop path:$PWD -c lake build
nix develop path:$PWD -c bash -c 'lake build blob-spike-check && lake exe blob-spike-check'
```

```text
✔ Built Blob, Blob.Crypto, Blob.SigV4, Blob.S3, Blob.Transport
26/26 cases passed
```

The published vectors that pass:

- SHA-256 of `""`, `"abc"`, and the two-block FIPS example.
- HMAC-SHA256 RFC 4231 cases 1 and 2.
- The AWS IAM `ListUsers` header-signing example: canonical-request hash
  `f536975d…`, signature `5d672d79…`, and the full `Authorization` header.
- The S3 presigned-URL example: signature `aeeed9bb…` and the exact rendered URL, including
  uppercase percent escapes and `UNSIGNED-PAYLOAD`.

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
- **The engine is clock-free.** Deadline and cancellation arrive as `Input.deadline`/`.cancel`.
  SigV4's timestamp belongs at the same seam: the spike's `Client.clock : m Timestamp`.
- **Request rendering is strict.** `renderRequestHead` validates `Host`, refuses conflicting or
  duplicate `Content-Length`, refuses `Transfer-Encoding`, and adds `Connection: close`.

### Gaps and consequences

| Gap | Consequence for `sc-blob` | Action |
| --- | --- | --- |
| `Request.body : ByteArray`, emitted once as `writeRequestBody` | A whole-object PUT or a multipart part is held in memory. Parts of 8–64 MiB are fine; a 5 GiB object is not one request. | Design for multipart; propose a streaming request-body producer upstream. |
| `renderRequestHead` refuses `Transfer-Encoding` | AWS SigV4 streaming (`aws-chunked`) is unavailable. | Do not use it; hash the body or use `UNSIGNED-PAYLOAD` where accepted. |
| Retry/redirect policies are pure but no adapter drives them | A 301/400 region redirect or a transient 503 must be handled above the adapter. | `sc-blob` owns the loop; it knows which operations are idempotent. |
| No XML codec | S3 listings, multipart completion responses, and errors are XML. | `sc-blob` needs a small strict XML reader for S3's restricted schema. |
| No digest/HMAC/base64 in the HTTP package | Signing is impossible without a crypto layer. | `sc-blob` carries pure primitives (this spike); keep them transport-independent. |
| No IPv6 URL authority, no userinfo | Fine for the provider endpoints here. | Keep endpoints DNS names; revisit only if a provider requires IPv6 literals. |

### Adapter fit

- **`TransportStd`** gives `exchange` (writes the request before returning) and `nextEvent`
  (head, body chunks, trailers, completion), with a per-exchange deadline and cancellation
  token. It reads no clock for signing, which is correct: the caller supplies the timestamp
  before the exchange starts.
- **`TransportLeanin`** gives `openStream` (returns after the response head) and `Stream.read?`,
  with caller-owned hooks, clock, stop token, and relative read bound. Its effect is
  `LeanIn.Task.EAsync Error`, so the blob client must be generic over `m`, not fixed to `IO`.
- The spike's `Blob.Transport` class is the common shape: `buffered` for small responses,
  `streaming` for object bodies. Implementing it for the two adapters is mechanical; the spike
  deliberately does not pull their native dependencies into the core library.

## Provider matrix

"Verified" means a primary provider page states it and is linked. "Verify" means the shape is
known but the exact operation must be confirmed during integration.

| Provider | S3 wire API | Signing | Endpoint / region | Multipart | Presign | ListBuckets | Notable differences |
| --- | --- | --- | --- | --- | --- | --- | --- |
| **AWS S3** | Native reference | SigV4 header and query | `s3.<region>.amazonaws.com`; virtual-host and path | Yes | Yes, max 7 days | Yes | `x-amz-content-sha256` required; 301/400 region redirect; checksum defaults; ACLs and policy subresources |
| **Google Cloud Storage** | XML API, S3-compatible with `x-amz-*` extensions | SigV4 with `AWS4-HMAC-SHA256`, scope service `s3`, `aws4_request`; HMAC keys | `storage.googleapis.com`; virtual-host and path | Yes | Yes | Yes (verify) | Native JSON API is separate; OAuth bearer also works on XML API; partial S3 feature set |
| **Azure Blob** | **Not S3-compatible** | SharedKey/SharedKeyLite HMAC-SHA256, service SAS, Entra bearer | `<account>.blob.core.windows.net`; account in path | Block blobs: Put Block + Put Block List | SAS | Container list | Different REST surface, `x-ms-version`, `comp=` subresources, XML/JSON bodies, base64 signature |
| **Cloudflare R2** | Yes | SigV4 | `<account>.r2.cloudflarestorage.com`; region `auto` (empty and `us-east-1` alias) | Yes | Yes | Yes (implemented) | ACL/GetBucketAcl unimplemented; checksum matrix limited; conditional writes are atomic |
| **Backblaze B2** | Yes | SigV4 | `s3.<region>.backblazeb2.com`; region is the cluster | Yes | GET and PUT | Verify | Object ACLs return the bucket ACL; no POST presigned uploads; no IAM roles, tags, or website config; bucket/file naming differs |
| **Hetzner Object Storage** | Yes, S3v4 | SigV4 | `<location>.your-objectstorage.com`; `fsn1`, `nbg1`, `hel1`; region is the location | Yes | Verify | Yes (`mc ls`, `s3cmd ls`) | Per-location, per-project credentials; virtual-host and path style both configured |

Sources:

- AWS SigV4 and presigning: <https://docs.aws.amazon.com/AmazonS3/latest/userguide/using-presigned-url.html>,
  <https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_sigv-create-signed-request.html>
- GCS signatures and HMAC keys: <https://cloud.google.com/storage/docs/authentication/signatures>,
  <https://cloud.google.com/storage/docs/authentication/hmackeys>
- Azure Shared Key: <https://learn.microsoft.com/en-us/rest/api/storageservices/authorize-with-shared-key>
- R2 compatibility: <https://developers.cloudflare.com/r2/api/s3/api/>
- B2 S3-compatible API: <https://www.backblaze.com/docs/cloud-storage-s3-compatible-api>
- Hetzner S3 tools and endpoints: <https://docs.hetzner.com/storage/object-storage/getting-started/using-s3-api-tools>

**Design conclusion.** Five of the six targets speak S3. Azure does not, and forcing it through
S3 operations would hide a different resource model, a different canonicalization, and different
error bodies. The library should have one **provider-neutral blob interface** with two protocol
backends: S3 (AWS, GCS, R2, B2, Hetzner) and Azure Blob. Credentials are a sum:
SigV4 key pair, Azure SharedKey, SAS, bearer token.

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
ACL and permission probes (AWS GetBucketAcl, R2 none, B2 limited, GCS IAM separate)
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

This is the part worth resolving before more code is written. There are currently two of nearly
everything.

| Concern | Existing implementations | Overlap | Recommendation |
| --- | --- | --- | --- |
| HTTP exchange values | `sc-http-lean` `Http.Value`; `scidonia-cloud-lean` `Cloud.Http` (being replaced) | Near-duplicate `Request`/`Response`/`Url`/`Header`/`Query`, same encoded-path/raw-query rule, same percent-encoding. `Http.Value` is stricter (`Header` private constructor, URL validation). | Already settled: `Cloud.Http` is being swapped for `sc-http-lean`; `sc-blob` uses `Http.Value`. Do not add a third copy. |
| Percent encoding | `Http.Value`; `Cloud.UriTemplate` | `Cloud.Http`'s copy goes away with the migration; `UriTemplate` still reimplements the unreserved set and uppercase-hex rule. | Keep the canonical one in `Http.Value`; `UriTemplate` may keep its reserved-set variant but should call the shared byte encoder. |
| Retry policy | `sc-http-lean` `Http.Policy.Retry`; `scidonia-cloud-lean` `Cloud.Retry` | Near-identical fields and decision (`maxAttempts`, exponential delay, jitter, idempotency, transport flag). Both have invariant modules. | Extract one shared policy, or make `Cloud` re-export `Http.Policy.Retry`; `sc-blob` supplies operation-specific idempotency and should not implement a third. |
| Redirect policy | `sc-http-lean` `Http.Policy.Redirect` | Handles method/body adjustment and cross-origin credential stripping; useful for provider redirects. | Reuse; add S3 region discovery (`x-amz-bucket-region`) above it. |
| Paging | `scidonia-cloud-lean` `Cloud.Paging`; S3 listing needs the same cursor idea | Origin-confined link following and query cursors. S3 uses continuation tokens, not links. | Reuse the `query` cursor; keep the S3-specific token extraction in `sc-blob`. |
| Transport capability | `scidonia-cloud-lean` `Cloud.Transport.Transport` and `CloudTransport` (being replaced); this spike's `Blob.Transport` (buffered + streaming); `TransportStd`; `TransportLeanin` | The adapter stacks are converging on `sc-http-lean`; what remains is the capability shape. `Cloud.Transport` is buffered-only, while blob needs `buffered` and `streaming`. | Put the shared capability in `sc-http-lean`: `buffered` and `streaming`, with buffered a derived convenience. `Blob.Transport` then extends it rather than duplicating it. |
| Auth capability | `Cloud.Auth.TokenSource` (bearer); SigV4 credential; Azure SharedKey/SAS | Different mechanisms, same seam: "give me the material the request needs". Azure and GCS OAuth still need bearer tokens. | Model credentials as a sum; reuse `TokenSource` for the bearer variants only. Do not generalize it into a signer. |
| Crypto | LeanIn `WebSocket/Crypto` (SHA-1 + base64, private, runtime-coupled); sc-tls OpenSSL bridge (no digest exports); this spike (SHA-256/HMAC/base64) | Base64 duplicated; SHA-1 is not enough for SigV4. | Keep `sc-blob`'s pure primitives; if a shared `sc-crypto-lean` appears, move them and keep the vectors as the contract. |
| Test harness | `sc-http-lean` `tests/suite` + C loopback peer; `scidonia-cloud-lean` `CloudTest` + mock transport | Two idioms for scripted HTTP behavior. | `sc-blob` uses the `sc-http-lean` peer for transport behavior and pure vector checks for signing; no live cloud in CI. |
| Presigned-URL surface | `urlblob` (Python, reference only): provider detection, stat/get/put, ranges, multipart planned | Direct precedent: provider URL patterns (`*.your-objectstorage.com`, `*.storage.googleapis.com`, `*.blob.core.windows.net`), range semantics, stat via range GET. | Read the patterns and semantics as evidence; implement the surface natively in Lean. No dependency, subprocess, or binding. Note the end-exclusive Python range versus inclusive HTTP `Range` when defining our own API. |

The **HTTP/transport consolidation is already in progress**: `scidonia-cloud-lean` is replacing
`Cloud.Http` and its adapter stack with `sc-http-lean`. That removes the largest duplication
before `sc-blob` adds provider code, and it means every later fix (streaming request bodies,
redirect handling, TLS behavior, deadline semantics) has one owner.

What remains is smaller but still worth settling once:

- the **capability shape** — `buffered` plus `streaming` in `sc-http-lean`, rather than a
  buffered-only class in one client and a different class in the other;
- **retry** — `Cloud.Retry` and `Http.Policy.Retry` are still near-identical; one should
  re-export the other;
- **encoding** — `Cloud.UriTemplate` should use `Http.Value`'s byte encoder rather than keep a
  third copy;
- **paging** — `Cloud.Paging`'s query cursor fits S3 continuation tokens; keep the S3 token
  extraction in `sc-blob` and reuse the cursor.

## Milestones

| Milestone | Outcome | Evidence |
| --- | --- | --- |
| **M0 (this spike)** | Crypto, SigV4, S3 request builders, transport shape, design and provider matrix. | 26/26 vectors and render checks; one kernel-checked invariant. |
| **M1** | S3 read/write core: get/head/put/delete, ListObjectsV2 with prefix and continuation, ListBuckets, strict XML reader, typed error mapping, `TransportStd` and `TransportLeanin` adapters. | Scripted peer contracts per operation; AWS vectors; two adapters run the same operation suite. |
| **M2** | Multipart: plan, part upload, completion document, ETag chaining, abort, list-parts; retry and region redirect with re-signing. | Plan theorems; peer scenarios for each part failure and completion; redirect scenario. |
| **M3** | Presigning: GET and PUT, expiry bounds, signed headers, exact rendering; a URL-only surface for stat/get/put. | Vector and theorem evidence; round-trip render/parse checks. |
| **M4** | Providers: R2, B2, Hetzner, GCS XML; capability table; gated live interop. | Per-provider matrix check; live report, not a CI gate. |
| **M5** | Azure Blob backend: SharedKey/SAS/bearer, block blobs, container listing, error mapping; shared neutral client interface. | Azure signing vectors; peer scenarios; cross-backend contract suite. |
| **M6** | Verification pass: sortedness/no-duplicate headers, signing determinism, key injectivity, multipart and listing invariants; axiom audit. | Kernel-checked theorems; audit output. |

## Open decisions

1. **Streaming uploads.** Accept the memory bound for M1–M4, or block on an upstream
   `sc-http-lean` request-body producer? Recommendation: accept for parts, design the API so the
   body source can become a stream without changing operations, and propose the upstream change
   separately.
2. **XML reader.** Hand-written strict reader for the S3 schema, or a general XML library? A
   general parser adds a dependency and attack surface; S3 responses are a small grammar.
   Recommendation: strict reader with explicit element whitelists and bounds.
3. **One client or two.** A neutral `Blob` interface with S3 and Azure backends, or an S3-only
   interface plus an Azure adapter that is explicitly different? Recommendation: neutral
   interface for get/put/list/delete/presign; Azure-only features stay behind capability-gated
   extensions.
4. **Credential providers.** Static keys first; then environment/file; then instance roles,
   workload identity, and Entra. Presigned URLs need no credential at use time, which is a good
   first public surface.
5. **`sc-http-lean` pin.** The spike uses a path dependency; the delivery must pin a commit or
   tag. The local checkout was 28 commits behind `origin/main`, so the pinned revision must be
   chosen deliberately and its streaming/redirect state recorded.
6. **Checksums.** AWS SDKs increasingly add `x-amz-checksum-*` by default; not every
   S3-compatible provider accepts them. Recommendation: send none unless requested, and add
   CRC32C/SHA-256 as an opt-in capability.
7. **Secret handling.** Credentials and presigned URLs are bearer material. The API must redact
   them in `Repr`/logs, never include them in error strings, and treat a presigned URL as a
   secret in examples. This is a security floor for the delivery, not a later hardening task.

## References

- `sc-http-lean`: `Http/Value.lean`, `Http/Engine.lean`, `Http/Wire`, `Http/Policy`,
  `packages/transport-std`, `packages/transport-leanin`.
- `scidonia-cloud-lean`: `Cloud/Paging.lean`, `Cloud/Retry.lean`, `Cloud/UriTemplate.lean`,
  `Cloud/Auth.lean`, `packages/transport`; `Cloud/Http.lean` until its migration to
  `sc-http-lean` lands.
- `urlblob`: reference reading only, no dependency or invocation. `urlblob/util.py` (provider
  detection), `urlblob/blob.py` (range/stat/get/put).
- AWS SigV4 test material: the IAM and S3 presigned examples above; RFC 4231, FIPS 180-4,
  RFC 4648 for the primitives.
