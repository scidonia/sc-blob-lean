# Roadmap: a blob client in Lean with an S3-compatible core and an Azure backend

This is the dependency plan for the library described in `SPIKE.md`. It names observable
outcomes, owned paths, shared interfaces, and the evidence that proves each item. The JSON block
at the end is the plan of record.

## Start now

Only one item is a prerequisite: **B0** pins `sc-http-lean` and re-baselines the spike; the
current pin is `v0.12.0` (see `AGENTS.md`). The upstream issues that remain open do not block the first usable
client; each has a local fallback, and several are throughput or robustness improvements rather
than correctness requirements. The #36-#39 helpers landed in `v0.4.0` and are adopted where they
are byte-for-byte equivalent; #35 and #40 close in `v0.5.0` and are adopted by C2 and C3; #33
and #34 remain unadopted.

| Upstream issue | Blocks? | Local plan |
| --- | --- | --- |
| #33 effect-generic session/pool | No | `Blob.Transport m` plus a driver generic over the caller's effect; adopt the upstream session when its effect fits |
| #34 pooled streaming response | No | Stream object GET over the one-shot adapter route; use the pool for buffered operations only |
| #35 early response during a body write | No | C2 adopts the upstream early-response exchange; until then uploads still complete, and an early error may waste a body |
| #36 pure UTC date/time formatting | No | Landed in `v0.4.0` as `Http.Time`; the B1 local formatter is retired and callers use the shared module directly |
| #37 public authority/target helpers | No | Landed in `v0.4.0`; the SigV4 signer uses `Http.Wire.requestAuthority` and the Azure client validates with `Http.Wire.requestTarget`; the canonical URI stays the already-encoded path |
| #38 all header values and a combine rule | No | Landed in `v0.4.0` as `Http.Request.headerValues`; the client signs its explicit unique header set and refuses a repeated signed header, so no production callsite adopts it and that refusal is unchanged |
| #39 encoded pairs from a raw query | No | Landed in `v0.4.0` as `Http.Query.encodedPairs`; the Azure client reads received-query fields through it while signing still refuses raw query text |
| #40 buffered response body bound | No | C3 adopts the upstream bound; until then the blob layer caps the bodies it collects |
| #53 early response during a source-backed body write | No | Closes in `v0.6.0`; C2 resumes the early-response item on this base |
| #50 LeanIn `v0.7.0` migration | No | Pending upstream and postponed there; the pinned `sc-http-lean` `v0.6.0` keeps LeanIn `v0.6.1` |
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
at the `dag/xml-writer` branch commit `5f9a8fb9b622670c67392866a3089c26f16edf3c` (the `v0.1.0`
tag is pending). JSON, if a provider path needs it, uses Lean's `Json` or a dedicated library. B2 is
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
| `Crypto` | B0 | `ScCrypto` (`sc-crypto-ffi`) | B12 |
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

## v0.5.0 adoption

`sc-http-lean` `v0.5.0` (annotated tag object
`8611f026e4fbac3f0a372322662f8e62bf1a7956` resolving to commit
`ef92459f3da8972b062351fa286b85f9a1a5b0f4`) closes upstream #35
and #40 and wires the request renderer to the public `requestAuthority`/`requestTarget`
accessors, so the signer and the head read one definition. The B0–B16 work is delivered on
`main`; the current plan is three items:

- **C1** moves the pin from `v0.4.0` to `v0.5.0`, adapts the Azure SAS reader to
  `Http.Query.encodedPairs`' option values (a bare `sig` carries no value; `sig=` carries an
  explicit empty one) without changing which SAS URLs are accepted, and records the pin in the
  repository docs. The adapter packages, the example packages, and the test packages pin the
  same revision independently, so C1 updates their Lakefiles and manifests as well; the root
  build and the gate then resolve one revision. The focused raw-form regression in
  `tests/azure/ClientContract.lean` covers a bare `sig`, an explicit `sig=`, and the duplicate
  first-match admission, so the unchanged-acceptance claim is behaviorally witnessed. A
  dependency revision requires the build, the
  check executable, both axiom audits, and the automatic loopback suites to be re-run. Upstream #14 and #15 remain open,
  need core Lean and `sc-tls` changes, and are not on this path.
- **C2** surfaces a final response that arrives during an upload before the request body is
  complete, through both runtime adapters (upstream #35), so an error does not wait for the
  remaining body.
- **C3** bounds a buffered response body (upstream #40): a body over the configured bound fails
  with a typed error instead of being assembled without limit.

C2 and C3 both touch the adapter packages and the `Blob.Transport` seam, so they land serialized
after C1. The gate is `tests/gate/run.sh`: the build, the check executable, both axiom audits,
and the automatic loopback suites. The RustFS smoke stays a manual exercise.

Upstream #50, the migration of `sc-http-lean` to LeanIn `v0.7.0`, is pending and the upstream
project has postponed it. C1 therefore does not move LeanIn: the pinned revision resolves
LeanIn `v0.6.1`, and that is the runtime the adapter packages build against.

## v0.6.0 early response

`sc-http-lean` `v0.6.0` (annotated tag object
`e4fd76b9ff55acfb7ffcb316a68ae347c4df45e3`, peeled commit
`d3648cf651880d97af92c22ba94886f9bd43c6f9`) closes #53: the exchange
observes a final response while a source-backed request body is being written. It includes the
v0.5.1 `sc_tls` v0.3.0 change, so the TLS-only bump needs no separate step.

- **P1** moves the pin from `v0.5.0` to `v0.6.0` across the workspace and re-runs the build, the
  check executable, both axiom audits and the automatic loopback suites; existing behavior is
  preserved.
- **C2** resumes the parked early-response item on that base: a peer reads part of a source-backed
  upload body, sends the final response while the write is active, and stops; each adapter
  surfaces the response and stops the remaining source, instead of writing it all or deadlocking.
  The v0.6.0 exchange is available upstream; C2 will use it on this base, and the blob adapters do
  not expose early-response behavior yet.

Upstream #14 and #15 remain open behind core Lean and `sc-tls` changes; #50 (LeanIn 0.7.0) and
#19 (HTTP/2) are unrelated to this path.




## Work DAG: remaining surface, tests and fixes

This section is the plan of record for the remaining blob work: the untested new surface,
the test-harness setup, the filed defects, and the provider matrix once the extra accounts
exist. Each item is an independently reviewable slice with its own branch and evidence;
the collector is `dag/blob-remaining`, and `main` is only reached by the final pull request.

A prefixed `A` item adds surface and tests; `F` items close the filed defects; `P1` runs
the matrix on the additional providers once their credentials exist. Every fix item owes a
behavior contract for the externally visible outcome, and the live harness row that
observes it.

```json
{
  "version": 2,
  "collector": "dag/blob-remaining",
  "base": "origin/main",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop path:$PWD -c lake build",
  "interfaces": [
    {
      "id": "LIVE",
      "name": "live interop harness and its provider rows",
      "owner": "A3",
      "surface": ["tests/live/", "tests/live-leanin/"]
    }
  ],
  "settlements": [],
  "items": [
    {
      "id": "A3",
      "title": "Live harness shared setup and remaining probes",
      "outcome": "The live harness sets and clears its own retention/immutability fixtures, and the Azure container-metadata, container-list marker and copy-status rows observe the provider outcomes.",
      "dependsOn": [],
      "ownedPaths": ["tests/live/", "tests/live-leanin/"],
      "overlap": "serialize",
      "order": 1,
      "profile": "Focused",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/a3-live-setup",
      "evidence": ["live harness run against GCS/R2/Azure with the probe fixtures self-contained"],
      "commit": "tests: make the live fixtures self-contained and record Azure metadata rows"
    },
    {
      "id": "A1",
      "title": "Azure blob listing and object versions",
      "outcome": "Callers list blobs with prefix, delimiter, marker and versions through the Azure client, and the live harness observes the listing and version rows.",
      "dependsOn": ["A3"],
      "consumes": ["LIVE"],
      "ownedPaths": ["Blob/Azure/", "tests/azure/"],
      "overlap": "serialize",
      "order": 7,
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/a1-azure-list",
      "evidence": ["Azure client contract tests for the listing parse", "live listing/versions rows"],
      "commit": "azure: add blob listing with prefixes, markers and versions"
    },
    {
      "id": "A2",
      "title": "S3 conditional, checksum, ACL and part-copy surface",
      "outcome": "The S3 client carries Content-MD5 and If-None-Match on a put, exposes object/bucket ACLs, UploadPartCopy and ListMultipartUploads, each with a contract and a live row.",
      "dependsOn": ["A3"],
      "consumes": ["LIVE"],
      "ownedPaths": ["Blob/S3/", "tests/s3-"],
      "overlap": "serialize",
      "order": 8,
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/a2-s3-surface",
      "evidence": ["scripted-peer contract cases", "live rows for the conditional/checksum/ACL/part-copy cases"],
      "commit": "s3: add conditional, checksum, ACL and multipart copy surface"
    },
    {
      "id": "F1",
      "title": "Delete semantics and Azure delete mapping",
      "outcome": "An absent-key delete succeeds on the S3 surface for GCS as it does for R2/AWS while a missing bucket remains a typed failure, and the Azure delete maps the missing-blob 404 to its documented outcome; both have contracts and live rows.",
      "dependsOn": ["A3"],
      "consumes": ["LIVE"],
      "ownedPaths": ["Blob/S3/Object.lean", "Blob/Azure/Client.lean", "tests/s3-", "tests/azure/"],
      "overlap": "serialize",
      "order": 2,
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/f1-delete",
      "evidence": ["behavior contract: 204, 404 NoSuchKey, 404 NoSuchBucket", "live delete-missing rows on GCS/R2/Azure"],
      "commit": "delete: normalize a missing-key 404 and map the Azure missing blob"
    },
    {
      "id": "F2",
      "title": "Bucket-level capability and error codes",
      "outcome": "The S3 client and provider descriptors state ListBuckets/CreateBucket support per provider, and the missing-bucket code (GCS NoSuchBucket vs R2 AccessDenied) is observable without guessing.",
      "dependsOn": ["A3"],
      "consumes": ["LIVE"],
      "ownedPaths": ["Blob/S3/", "Blob/Provider.lean", "tests/s3-"],
      "overlap": "serialize",
      "order": 3,
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/f2-bucket",
      "evidence": ["provider capability table tests", "live ListBuckets and missing-bucket rows"],
      "commit": "s3: declare bucket capabilities and preserve missing-bucket codes"
    },
    {
      "id": "F3",
      "title": "Object tags and multi-object delete capability",
      "outcome": "Tagging and multi-object delete are declared supported or unsupported per provider, and an unsupported call fails with a documented error rather than a bare service error.",
      "dependsOn": ["A3"],
      "consumes": ["LIVE"],
      "ownedPaths": ["Blob/S3/", "tests/s3-"],
      "overlap": "serialize",
      "order": 4,
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/f3-tags",
      "evidence": ["capability contract per provider", "live tag and multi-delete rows"],
      "commit": "s3: declare tagging and multi-delete capability"
    },
    {
      "id": "F4",
      "title": "Region scope and direct SAS",
      "outcome": "A wrong-region signature is observable as the provider's own refusal or redirect, and the direct Azure service-SAS GET is either honoured or refused for a stated reason, with contracts and live rows.",
      "dependsOn": ["A3"],
      "consumes": ["LIVE"],
      "ownedPaths": ["Blob/S3/", "Blob/Azure/", "tests/s3-", "tests/azure/"],
      "overlap": "serialize",
      "order": 5,
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/f4-region-sas",
      "evidence": ["wrong-region and SAS contracts", "live wrong-region and direct-SAS rows"],
      "commit": "s3: observe region scope; azure: settle the direct service-SAS path"
    },
    {
      "id": "F5",
      "title": "Customer-supplied keys",
      "outcome": "The GCS CSEK put/get is either supported through the S3 client or declared unsupported with the provider's refusal, and the same decision is recorded for Azure CSEK.",
      "dependsOn": ["A3"],
      "consumes": ["LIVE"],
      "ownedPaths": ["Blob/S3/", "Blob/Azure/", "tests/s3-", "tests/azure/"],
      "overlap": "serialize",
      "order": 6,
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/f5-csek",
      "evidence": ["CSEK contract with the provider refusal captured", "live CSEK rows"],
      "commit": "s3: settle the customer-supplied-key path"
    },
    {
      "id": "F6",
      "title": "Retention and versioning surface",
      "outcome": "Bucket retention and object versioning are declared per provider, the GCS version listing works, R2 is declared unsupported, and Azure versions are reachable through the listing from A1.",
      "dependsOn": ["A1", "A3"],
      "consumes": ["LIVE"],
      "ownedPaths": ["Blob/S3/", "Blob/Azure/", "tests/s3-", "tests/azure/"],
      "overlap": "serialize",
      "order": 9,
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/f6-versioning",
      "evidence": ["versioning capability contract", "GCS version listing, R2 refusal, Azure version rows"],
      "commit": "s3: settle retention and versioning capability; azure: use the versioned listing"
    },
    {
      "id": "P1",
      "title": "Provider matrix on the additional backends",
      "outcome": "The live matrix runs on AWS S3, Backblaze B2 and Hetzner Object Storage once their test buckets and credentials exist, and the observed differences are recorded against the same rows.",
      "dependsOn": ["A1", "A2", "F1", "F2", "F3", "F4", "F5", "F6"],
      "consumes": ["LIVE"],
      "ownedPaths": ["tests/live/", "tests/live-leanin/"],
      "overlap": "serialize",
      "order": 10,
      "profile": "Standard",
      "workflow": "build-first",
      "delivery": "branch",
      "branch": "wi/p1-provider-matrix",
      "evidence": ["live matrix results for AWS/B2/Hetzner", "provider-difference notes recorded"],
      "commit": "tests: extend the live matrix to the additional providers"
    }
  ]
}
```
