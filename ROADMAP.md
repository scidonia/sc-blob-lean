# Roadmap: an S3-compatible blob client in Lean

This is the dependency plan for the library described in `SPIKE.md`. It names observable
outcomes, owned paths, shared interfaces, and the evidence that proves each item. The JSON block
at the end is the plan of record.

## Start now

Only one item is a prerequisite: **B0** pins `sc-http-lean` and re-baselines the spike; the
current pin is `v0.4.0`. The upstream issues that remain open do not block the first usable
client; each has a local fallback, and several are throughput or robustness improvements rather
than correctness requirements. The #36-#39 helpers landed in `v0.4.0` and are adopted where they
are byte-for-byte equivalent; #33 and #34 remain unadopted.

| Upstream issue | Blocks? | Local plan |
| --- | --- | --- |
| #33 effect-generic session/pool | No | `Blob.Transport m` plus a driver generic over the caller's effect; adopt the upstream session when its effect fits |
| #34 pooled streaming response | No | Stream object GET over the one-shot adapter route; use the pool for buffered operations only |
| #35 early response during a body write | No | Uploads still complete; an early error may waste a body until the adapter observes it |
| #36 pure UTC date/time formatting | No | Landed in `v0.4.0` as `Http.Time`; the B1 local formatter is retired and callers use the shared module directly |
| #37 public authority/target helpers | No | Landed in `v0.4.0`; the SigV4 signer uses `Http.Wire.requestAuthority` and the Azure client validates with `Http.Wire.requestTarget`; the canonical URI stays the already-encoded path |
| #38 all header values and a combine rule | No | Landed in `v0.4.0` as `Http.Request.headerValues`; the client signs its explicit unique header set and refuses a repeated signed header, so no production callsite adopts it and that refusal is unchanged |
| #39 encoded pairs from a raw query | No | Landed in `v0.4.0` as `Http.Query.encodedPairs`; the Azure client reads received-query fields through it while signing still refuses raw query text |
| #40 buffered response body bound | No | The blob layer caps the bodies it collects; adopt the shared limit when it lands |
| #14, #15, #29, #30, #31, #32 | No | Completion, an outer deadline, ASCII metadata, and documented limits cover the first client |

The smallest useful client is B0, B2, B3, B4, B5, and B7: object get/put/head/delete, listing,
presigning, and error mapping on AWS-shaped storage. Time formatting comes from the pinned
upstream `Http.Time`. Multipart (B6), the retry/redirect driver (B8), provider descriptors (B9),
Azure (B12, B13), and the proofs (B10, B11) follow.

The **B0** and **B1** records in the plan of record are historical: B0 pinned `v0.2.0` at the
time, and B1's local formatter has since been retired in favour of the pinned upstream
`Http.Time`.

## Format codecs

Parsers for common formats are dependencies, not this library's code. XML uses `lexpat`, pinned
at the release-candidate commit `4b3c6ed68342e577df441a698a178644a0fdb1d5` (the `v0.1.0` tag is
pending). JSON, if a provider path needs it, uses Lean's `Json` or a dedicated library. B2 is
re-scoped to the S3 schema/event layer over `lexpat` plus a bounded completion writer; its JSON
item outcome is amended when the item lands.

## Dependency graph

```mermaid
flowchart LR
  B0["B0 · pin sc-http-lean"] --> B1["B1 · time (upstream Http.Time)"]
  B0 --> B2["B2 · XML + errors"]
  B0 --> B3["B3 · transport + peer"]
  B1 --> B7["B7 · presign"]
  B1 --> B12["B12 · Azure auth"]
  B2 --> B4["B4 · object ops"]
  B3 --> B4
  B2 --> B5["B5 · listing"]
  B3 --> B5
  B2 --> B6["B6 · multipart"]
  B4 --> B6
  B4 --> B8["B8 · retry/redirect"]
  B5 --> B8
  B4 --> B9["B9 · providers"]
  B5 --> B9
  B6 --> B9
  B7 --> B9
  B7 --> B10["B10 · SigV4 proofs"]
  B5 --> B11["B11 · plan/list proofs"]
  B6 --> B11
  B2 --> B13["B13 · Azure backend"]
  B3 --> B13
  B12 --> B13
  B4 --> B14["B14 · S3 facade + examples"]
  B5 --> B14
  B6 --> B14
  B7 --> B14
  B8 --> B14
  B9 --> B14
  B13 --> B15["B15 · Azure facade"]
```

After B0 the frontier is B1, B2, and B3. B1 unlocks B7 and B12; B2 and B3 unlock B4 and B5; B4
unlocks B6 and B8; B5 unlocks B8 and B11 with B6; B9 waits for the operation surface; B14 is the S3 integration point, and B15 is the Azure
facade. B15 adds new files only and changes no S3 surface.

## Shared interfaces

| Interface | Owner | Surface | Consumers |
| --- | --- | --- | --- |
| `S3Base` | B0 | `Blob/S3.lean` | B4, B6, B7, B8, B9, B11, B14 |
| `SigV4` | B0 | `Blob/SigV4.lean` | B4, B5, B6, B7, B10 |
| `Crypto` | B0 | `Blob/Crypto.lean` | B12 |
| `HttpTransport` | B0 | `Blob/Transport.lean` | B3, B4, B5, B6, B8, B13, B14 |
| `Time` | upstream `sc-http-lean` | `Http.Time` | B7, B12 |
| `XmlCodec` | B2 | `Blob/Xml.lean` | B5, B6, B13 |
| `S3Error` | B2 | `Blob/S3/Error.lean` | B4, B5, B6, B8 |
| `TestPeer` | B3 | `tests/peer/` | B4, B5, B6 |
| `Provider` | B9 | `Blob/Provider.lean` | B14 |
| `AzureAuth` | B12 | `Blob/Azure/Auth.lean` | B13, B14 |

Every other type or module stays inside its owning item. A change to a shared surface is a
decision for the owner, not an edit from a consumer.

## Evidence policy

- Pure values and codecs use published vectors and golden documents: FIPS 180-4, RFC 4231,
  RFC 4648, the AWS SigV4 and S3 presigned-URL examples, Azure Shared Key examples, and
  hand-written XML fixtures.
- Network behavior uses the loopback peer. No check calls a live provider, a public network, or
  an external service.
- A theorem states its contract: what the client guarantees and what is assumed about the server.
  The accepted axioms are exactly `{propext, Classical.choice, Quot.sound}`; `sorry` and
  `native_decide` are not accepted.
- Secrets and presigned URLs are bearer material. A check fails if an access key, secret key,
  session token, or signature appears in `Repr`, a log line, or an error string.
- Live provider interop is a manual exercise with real credentials, reported as observed; it is not
  part of the common gate.

## Out of scope for this roadmap

Checksum headers, ACL and policy subresources, object tagging, object lock, copy operations,
HTTP/2, compression, the native GCS JSON API, and live multi-provider interop. Each becomes a new
item once the core S3 and Azure paths are delivered.

```json
{
  "version": 2,
  "collector": "dag/blob-core",
  "base": "main",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop path:$PWD -c bash -c 'lake build && lake build blob-spike-check && lake exe blob-spike-check'",
  "interfaces": [
    {
      "id": "S3Base",
      "name": "S3 endpoint, bucket, and object values",
      "owner": "B0",
      "surface": ["Blob/S3.lean"]
    },
    {
      "id": "SigV4",
      "name": "SigV4 canonicalization and signing",
      "owner": "B0",
      "surface": ["Blob/SigV4.lean"]
    },
    {
      "id": "Crypto",
      "name": "SHA-256, HMAC-SHA256, hex, and base64",
      "owner": "B0",
      "surface": ["Blob/Crypto.lean"]
    },
    {
      "id": "HttpTransport",
      "name": "Buffered and streaming transport capability",
      "owner": "B0",
      "surface": ["Blob/Transport.lean"]
    },
    {
      "id": "Time",
      "name": "UTC date and time formatting",
      "owner": "upstream",
      "surface": ["Http.Time"]
    },
    {
      "id": "XmlCodec",
      "name": "Bounded XML reader and writer",
      "owner": "B2",
      "surface": ["Blob/Xml.lean"]
    },
    {
      "id": "S3Error",
      "name": "Typed S3 error decoding and classification",
      "owner": "B2",
      "surface": ["Blob/S3/Error.lean"]
    },
    {
      "id": "TestPeer",
      "name": "Loopback HTTP peer and fixture responses",
      "owner": "B3",
      "surface": ["tests/peer/"]
    },
    {
      "id": "Provider",
      "name": "Provider descriptors and capability flags",
      "owner": "B9",
      "surface": ["Blob/Provider.lean"]
    },
    {
      "id": "AzureAuth",
      "name": "Azure Shared Key and SAS signing",
      "owner": "B12",
      "surface": ["Blob/Azure/Auth.lean"]
    }
  ],
  "settlements": [],
  "items": [
    {
      "id": "B0",
      "title": "Pin sc-http-lean v0.2.0 and re-baseline the spike",
      "outcome": "The package builds against a pinned sc-http-lean v0.2.0 or later, the spike checks pass on that revision, and a source-backed request without a payload strategy is refused by the signer.",
      "dependsOn": [],
      "ownedPaths": [
        "lakefile.lean",
        "lake-manifest.json",
        "Blob/S3.lean",
        "Blob/SigV4.lean",
        "Blob/Crypto.lean",
        "Blob/Transport.lean",
        "check/",
        "SPIKE.md"
      ],
      "profile": "Standard",
      "workflow": "build-first",
      "branch": "wi/b0-pin",
      "evidence": [
        "lake build on the pinned revision",
        "blob-spike-check passes on the pinned revision",
        "#print axioms for mem_sortPairs",
        "a check refuses a BodySource request without payloadHash or unsignedPayload"
      ],
      "commit": "blob: pin sc-http-lean v0.2.0 and re-baseline the spike"
    },
    {
      "id": "B1",
      "title": "Add pure UTC time formatting",
      "outcome": "Blob.Time formats epoch seconds as RFC 1123 and ISO 8601 basic UTC, with date and time stamps, and reads no clock.",
      "dependsOn": ["B0"],
      "ownedPaths": ["Blob/Time.lean", "tests/time/"],
      "profile": "Standard",
      "workflow": "build-first",
      "branch": "wi/b1-time",
      "evidence": [
        "vectors for epoch 0, 2024-02-29, 2038-01-19, 2100-03-01, and year end",
        "the module imports no runtime clock"
      ],
      "commit": "blob: add pure UTC time formatting"
    },
    {
      "id": "B2",
      "title": "Add the bounded XML codec and S3 error mapping",
      "outcome": "A strict, bounded XML reader and writer covers the S3 response and completion documents, and S3 error bodies decode to a typed class carrying the provider code and message.",
      "dependsOn": ["B0"],
      "ownedPaths": [
        "Blob/Xml.lean",
        "Blob/S3/Xml.lean",
        "Blob/S3/Error.lean",
        "tests/xml/",
        "tests/s3-errors/"
      ],
      "profile": "Standard",
      "workflow": "build-first",
      "branch": "wi/b2-xml",
      "evidence": [
        "golden ListBucketResult, ListAllMyBucketsResult, CompleteMultipartUpload, and Error documents",
        "malformed, bare-LF, entity, and oversize refusals",
        "an error-code to class table"
      ],
      "commit": "blob: add the XML codec and S3 error mapping"
    },
    {
      "id": "B3",
      "title": "Add transport adapters and the loopback peer",
      "outcome": "Blob.Transport has Std.Async and LeanIn instances: buffered responses for small exchanges, streamed bodies for GET, source-backed bodies for PUT, deadlines, cancellation, and a scripted loopback peer.",
      "dependsOn": ["B0"],
      "ownedPaths": [
        "Blob/Transport/Std.lean",
        "Blob/Transport/Leanin.lean",
        "packages/transport-std/",
        "packages/transport-leanin/",
        "tests/peer/",
        "tests/transport/"
      ],
      "consumes": ["HttpTransport"],
      "profile": "Standard",
      "workflow": "build-first",
      "branch": "wi/b3-transport",
      "evidence": [
        "loopback GET with a chunked body on both adapters",
        "source-backed PUT with a declared length on both adapters",
        "deadline and cancellation cases",
        "no public network"
      ],
      "commit": "blob: add transport adapters and the loopback peer"
    },
    {
      "id": "B4",
      "title": "Implement object operations",
      "outcome": "Get, Head, Put, and Delete work against the loopback peer with range, conditional, and metadata headers; GET streams; PUT accepts a whole body or a BodySource; failures map to S3Error.",
      "dependsOn": ["B2", "B3"],
      "ownedPaths": ["Blob/S3/Object.lean", "tests/s3-object/"],
      "consumes": ["S3Base", "SigV4", "HttpTransport", "S3Error", "TestPeer"],
      "profile": "Standard",
      "workflow": "build-first",
      "branch": "wi/b4-object",
      "evidence": [
        "peer GET, HEAD, range GET, conditional GET, PUT, and DELETE",
        "a PUT over a BodySource",
        "404, 403, and 412 error cases",
        "streamed GET body pieces"
      ],
      "commit": "blob: implement object operations"
    },
    {
      "id": "B5",
      "title": "Implement ListObjectsV2 and paging",
      "outcome": "A bucket listing with prefix, delimiter, continuation, start-after, and max-keys returns objects, common prefixes, and the next token; a cursor yields each page once and terminates on isTruncated=false.",
      "dependsOn": ["B2", "B3"],
      "ownedPaths": ["Blob/S3/List.lean", "tests/s3-list/"],
      "consumes": ["S3Base", "SigV4", "HttpTransport", "S3Error", "XmlCodec", "TestPeer"],
      "profile": "Standard",
      "workflow": "build-first",
      "branch": "wi/b5-list",
      "evidence": [
        "multi-page peer listing with a prefix and delimiter",
        "an empty page with isTruncated=true",
        "termination and no duplicate keys",
        "malformed and truncated XML"
      ],
      "commit": "blob: implement ListObjectsV2 paging"
    },
    {
      "id": "B6",
      "title": "Implement multipart upload",
      "outcome": "Create, UploadPart, Complete, Abort, and ListParts work with a plan that covers the input contiguously, respects part size and count, and completes with ETags in ascending part order.",
      "dependsOn": ["B2", "B4"],
      "ownedPaths": ["Blob/S3/Multipart.lean", "tests/s3-multipart/"],
      "consumes": ["S3Base", "SigV4", "HttpTransport", "S3Error", "XmlCodec", "TestPeer"],
      "profile": "Standard",
      "workflow": "build-first",
      "branch": "wi/b6-multipart",
      "evidence": [
        "peer create, upload, complete, abort, and list-parts",
        "a failed part and a retried part",
        "completion XML order and ETag quoting",
        "plan boundary cases: minimum part, last part, and 10,000 parts"
      ],
      "commit": "blob: implement multipart upload"
    },
    {
      "id": "B7",
      "title": "Implement presigned GET and PUT",
      "outcome": "Presigned GET and PUT URLs render exactly, carry a bounded expiry, sign only the selected headers, and never expose a secret in Repr, logs, or errors.",
      "dependsOn": ["B0", "B1"],
      "ownedPaths": ["Blob/S3/Presign.lean", "tests/s3-presign/"],
      "consumes": ["S3Base", "SigV4", "Time"],
      "profile": "Assurance",
      "workflow": "build-first",
      "branch": "wi/b7-presign",
      "evidence": [
        "the published S3 presigned-URL vector",
        "expiry 1 and 604800 accepted; 0 and 604801 refused",
        "a signed Range header round-trip",
        "redaction checks for credentials and signatures"
      ],
      "commit": "blob: implement presigned GET and PUT"
    },
    {
      "id": "B8",
      "title": "Add the retry and redirect driver",
      "outcome": "A driver over Blob.Transport applies Http.Policy.Retry and Redirect with per-operation idempotency, follows a bounded redirect chain with re-signing, and reads no clock or random source.",
      "dependsOn": ["B3", "B4", "B5"],
      "ownedPaths": ["Blob/Driver.lean", "tests/driver/"],
      "consumes": ["S3Base", "HttpTransport", "S3Error"],
      "profile": "Standard",
      "workflow": "build-first",
      "branch": "wi/b8-driver",
      "evidence": [
        "a retryable 503 followed by 200",
        "a non-idempotent POST is not replayed",
        "a 301 or 400 region redirect with x-amz-bucket-region and a fresh signature",
        "hop cap and cross-origin credential stripping"
      ],
      "commit": "blob: add the retry and redirect driver"
    },
    {
      "id": "B9",
      "title": "Add provider descriptors and capabilities",
      "outcome": "AWS S3, GCS XML, R2, B2, and Hetzner are described by endpoint, style, region, service, and capability flags; an unsupported operation fails with a typed refusal naming the provider.",
      "dependsOn": ["B4", "B5", "B6", "B7"],
      "ownedPaths": ["Blob/Provider.lean", "tests/provider/"],
      "consumes": ["S3Base"],
      "profile": "Standard",
      "workflow": "build-first",
      "branch": "wi/b9-provider",
      "evidence": [
        "a descriptor per provider with endpoint and style cases",
        "capability checks for ListBuckets, multipart, presign, and ACL",
        "an unsupported-operation refusal"
      ],
      "commit": "blob: add provider descriptors and capabilities"
    },
    {
      "id": "B10",
      "title": "Prove SigV4 canonicalization and signing invariants",
      "outcome": "Kernel-checked theorems state that canonical query construction is a sorted permutation, canonical headers contain exactly the signed fields with no duplicates, and signing is deterministic; the axiom audit is within the accepted set.",
      "dependsOn": ["B7"],
      "ownedPaths": ["Blob/Proof/SigV4.lean", "tests/proof-sigv4/"],
      "consumes": ["SigV4", "S3Base"],
      "profile": "Assurance",
      "workflow": "lean-proof",
      "branch": "wi/b10-proof-sigv4",
      "evidence": [
        "theorems with non-triviality witnesses",
        "#print axioms within propext, Classical.choice, and Quot.sound",
        "no sorry or native_decide"
      ],
      "commit": "blob: prove SigV4 canonicalization invariants"
    },
    {
      "id": "B11",
      "title": "Prove multipart and listing invariants",
      "outcome": "Kernel-checked theorems state that a multipart plan covers the input contiguously within size and count bounds, completion lists every part once in ascending order, and listing paging emits each key once and terminates under the stated server contract.",
      "dependsOn": ["B5", "B6"],
      "ownedPaths": [
        "Blob/Proof/Plan.lean",
        "Blob/Proof/List.lean",
        "tests/proof-plan/"
      ],
      "consumes": ["S3Base"],
      "profile": "Assurance",
      "workflow": "lean-proof",
      "branch": "wi/b11-proof-plan",
      "evidence": [
        "theorems with a stated server contract",
        "non-triviality witnesses",
        "the axiom audit"
      ],
      "commit": "blob: prove multipart and listing invariants"
    },
    {
      "id": "B12",
      "title": "Add Azure Shared Key and SAS signing",
      "outcome": "Azure Shared Key and service SAS strings are built from the documented canonicalized headers and resource, signed with HMAC-SHA256 and base64, and checked against published vectors.",
      "dependsOn": ["B0", "B1"],
      "ownedPaths": ["Blob/Azure/Auth.lean", "tests/azure-auth/"],
      "consumes": ["Crypto", "Time"],
      "profile": "Assurance",
      "workflow": "build-first",
      "branch": "wi/b12-azure-auth",
      "evidence": [
        "the published Shared Key example",
        "a service SAS string-to-sign vector",
        "duplicate-header and zero-length cases",
        "no secret in Repr or errors"
      ],
      "commit": "blob: add Azure Shared Key and SAS signing"
    },
    {
      "id": "B13",
      "title": "Add the Azure block blob backend",
      "outcome": "Put Blob, Get Blob, Head Blob, Delete Blob, block upload, and container listing work against the loopback peer, with Azure XML and error mapping and a capability descriptor.",
      "dependsOn": ["B2", "B3", "B12"],
      "ownedPaths": ["Blob/Azure/Client.lean", "Blob/Azure/Xml.lean", "tests/azure/"],
      "consumes": ["XmlCodec", "HttpTransport", "AzureAuth"],
      "profile": "Standard",
      "workflow": "build-first",
      "branch": "wi/b13-azure",
      "evidence": [
        "peer put, get, head, delete, and block upload",
        "container listing with a marker",
        "Azure error mapping",
        "a SAS URL round-trip"
      ],
      "commit": "blob: add the Azure block blob backend"
    },
    {
      "id": "B14",
      "title": "Add the S3 client facade and examples",
      "outcome": "An S3 client facade exposes get, head, put, delete, list, multipart, presign, and the retry/redirect driver behind one endpoint and credential value; Blob.lean re-exports it, and an example runs against the loopback peer.",
      "dependsOn": ["B4", "B5", "B6", "B7", "B8", "B9"],
      "ownedPaths": ["Blob.lean", "Blob/Client.lean", "examples/s3/", "README.md"],
      "consumes": ["Provider", "HttpTransport", "S3Base"],
      "profile": "Standard",
      "workflow": "build-first",
      "branch": "wi/b14-client",
      "evidence": [
        "the example runs against the loopback peer",
        "README build and usage commands execute",
        "the public surface compiles with no adapter import in the core"
      ],
      "commit": "blob: add the S3 client facade and examples"
    },
    {
      "id": "B15",
      "title": "Add the Azure client facade and example",
      "outcome": "An Azure facade exposes container and block blob operations behind the same client shape, with its own error mapping and example, without changing the S3 surface.",
      "dependsOn": ["B13"],
      "ownedPaths": ["Blob/Azure/Facade.lean", "examples/azure/", "docs/azure.md"],
      "consumes": ["AzureAuth", "HttpTransport"],
      "profile": "Standard",
      "workflow": "build-first",
      "branch": "wi/b15-azure-facade",
      "evidence": [
        "the Azure example runs against the loopback peer",
        "docs/azure.md commands execute",
        "the S3 example and public surface are unchanged"
      ],
      "commit": "blob: add the Azure client facade and example"
    }
  ]
}
```
