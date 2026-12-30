# sc-blob-lean

A blob-storage client for Lean 4, built on `sc-http-lean` and independent of any particular
runtime.

- **S3-compatible core**: AWS S3 and Google Cloud Storage (XML API), plus other S3-compatible
  services. The core implements the S3 protocol; it does not certify or promise a specific
  provider's behavior.
- **Azure Blob Storage**: a separate backend, because Azure is not S3-compatible. It covers
  Shared Key, service SAS, block blobs, and customer-provided keys.
- **Crypto**: SHA-256 from OpenSSL through `sc-crypto-ffi`; HMAC-SHA256, lowercase hex, and
  base64 are Lean. SigV4 signing and presigning are pure value transformations over those.
- **Kernel-checked invariants**: client-side theorems about canonicalization, signing,
  presigning, and planning are checked by Lean's kernel, with an axiom audit limited to
  `propext`, `Classical.choice`, and `Quot.sound`. The theorems do not include a refinement
  proof of SHA-256.
- **Transport-agnostic**: operations are generic over `Blob.Transport`, with shipped adapters
  for `Std.Async` (`blob-transport-std`) and LeanIn (`blob-transport-leanin`). The core imports
  neither runtime. TLS in those adapters comes from `sc-http-lean`'s TLS session, implemented by
  `sc-tls-lean` as an OpenSSL binding.

## Status (v0.1.1)

| Backend | Protocol | Status |
| --- | --- | --- |
| AWS S3 | S3 | Descriptors and request surface; not live-verified in v0.1.1 |
| Google Cloud Storage | S3-compatible XML | Live-exercised for core operations; customer-provided keys, multi-object delete, and bucket retention unverified |
| Other S3-compatible services | S3 | Used as live test targets; no compatibility promise |
| Azure Blob Storage | Native Azure REST | Live-exercised for blobs, containers, listing, SAS, and customer-provided keys |

### Verified

- SHA-256 from OpenSSL and the Lean HMAC-SHA256, hex, and base64 implementations, checked
  against the published NIST/RFC vectors; SigV4 signing and presigning checked against the
  published AWS vectors.
- The repository gate: `lake build`, the vector and request-render checks, both kernel axiom
  audits, the IAM vector, and the scripted loopback contract suites, which bind the
  conditional-write chain on both backends: the write returns the version token the next
  same-key condition carries, with no intervening `HEAD`.
- The manual loopback S3 smoke against RustFS: bucket create/list, object put/get/head/delete,
  prefix listing, multipart upload/complete/read, presigned GET/PUT including an elapsed-link
  refusal, and a conditional-write sequence on a fresh key. A complete run prints one `PASS` row
  per call and exits nonzero when a row does not pass.
- Manual live exercises with real credentials against Google Cloud Storage, Azure Blob Storage,
  and additional S3-compatible services: objects, listings, multipart, presigning, missing-key
  codes, tag and ACL refusal behavior, region-scope behavior, SAS, customer-provided keys, and
  retention observations. The additional services are test targets, not compatibility claims.

### Not verified

- Conditional-write enforcement is unverified for every named provider: AWS S3 was not exercised,
  the live Google Cloud Storage benchmark transfer rows are download and upload observations only
  and leave conditional-write enforcement unverified, and the Azure Blob Storage live path stayed
  gated and unavailable in this release. The route contracts, the descriptor capability values,
  and the local RustFS smoke establish the client's side — the condition it sends, the token it
  returns, the typed lost race, and the fail-closed refusal before a request is built — not a
  provider's enforcement.
- AWS S3 has descriptors and request surface but no live runs in v0.1.1.
- Google Cloud Storage customer-provided keys are `unverified`: the signature-valid PUT returns
  a generic 400 `ExcessHeaderValues`, which establishes neither support nor refusal. Azure
  customer-provided keys are supported and verified.
- Google Cloud Storage multi-object delete is `unverified`; the service refuses the documented
  request. AWS multi-object delete is `unverified` because the documented request needs a
  checksum header this client does not add. Other S3-compatible services vary; capability values
  record what was observed.
- Google Cloud Storage bucket retention is an `unverified` provider-feature status: the policy
  is visible, but the S3 XML delete is not refused. Azure retention was observed working.
  Retention is a feature fact, not an operation this client issues.
- The blob transport routes default to HTTP/1.1. The pooled LeanIn route passes an explicit
  `Pooled.Config.protocol` to `TransportLeanin.Client`: `.http2` serves buffered responses and
  both retaining and non-retaining streaming, and `.negotiate` selects cleartext h2c prior
  knowledge or, over HTTPS, one adaptive verified handshake offering `h2` and `http/1.1`.
  `Pooled.Config.retainBody` defaults to `false`; `true` retains the response body, bounded by
  the stream bound. `Pooled.Config.coalesceChunkSize` defaults to `none` (disabled) and opts into
  upstream HTTP/2 DATA coalescing: `none` and `some 0` stay disabled, a positive value enables
  merging of already-queued consecutive same-stream H2 DATA events, and HTTP/1.1 streaming and
  buffered responses ignore it. The async client-backed route `Blob.Transport.Leanin.Async`
  passes `Async.Config.protocol` (default `.http1`) to the same `TransportLeanin.Client`:
  `.http2` serves buffered responses and both retaining and non-retaining streaming, and
  `.negotiate` selects cleartext h2c prior knowledge or, over HTTPS, one adaptive verified
  handshake offering `h2` and `http/1.1`. `Async.Config.retainBody` defaults to `false`; `true`
  retains the response body, bounded by the stream bound. `Async.Config.coalesceChunkSize`
  defaults to `none` (disabled) and opts into upstream HTTP/2 DATA coalescing with the same
  `none`/`some 0`/positive and HTTP/1.1-ignored behavior. `Async.Config` carries the same
  defaults and pass-through as `Pooled.Config`, including the optional caller-owned shared
  `OriginPool`, and `Async.create` maps it to `TransportLeanin.Client.Config` with one request
  attempt (`retry.maxAttempts := 1`), no redirect following (`redirectLimits.maxRedirects := 0`),
  no profile or signer, and `now := pure 0`. `Pooled.Config.telemetry` and `Async.Config.telemetry`
  default to the inert `{}` and are forwarded unchanged to `TransportLeanin.Client.Config.telemetry`:
  no callback has an effect, no telemetry headers are injected, and request bytes, responses, and
  connection identity are unchanged; telemetry is excluded from pool keys and connection sharing.
  `Pooled.Config.destinationRole` and `Async.Config.destinationRole` default to `none` and are
  forwarded as `TransportLeanin.Client.CallOptions.destinationRole` on every `Client.run` and
  `Client.openStream` call; the role appears on telemetry records only and is excluded from pool
  keys and connection sharing. Ambient typed `Task.Local` context is captured upstream on async
  caller-lane calls, while the pooled blocking bridge does not propagate a caller `Task.Local`, so
  a pooled HTTP record's `parent` stays `none` unless an explicit parent is set with
  `Pooled.withParent` (which forwards it as `CallOptions.parent`; see below). TLS post-handshake
  authentication is not used yet.
- There is no CI workflow. The gate and the live harnesses are manual; the live harnesses need
  provider credentials.

## Features

- **Objects**: put (whole or replayable source body), get with a live body stream, head, delete;
  caller-supplied `Content-MD5` and `If-None-Match` on PUT.
- **Conditional writes**: one key, one `Blob.Condition` precondition per write — create-only, or a
  match against the version token the caller holds. The descriptor decides the wire form —
  `If-None-Match: *` or `If-Match: <etag>` where an ETag is compared, and
  `x-goog-if-generation-match` with a generation for the Google Cloud Storage XML API — and a
  capability that does not establish conditional writes is refused before any effect. The
  metadata-returning routes are
  `Blob.S3.Object.putObjectWithVersion` and `Blob.Azure.Client.putBlobWithVersion`: their result
  carries the token the next same-key write compares, so a revision chain issues no `HEAD`.
  `Blob.S3.Object.putObject` carries no descriptor, so it refuses a precondition rather than
  dropping it. `Blob.Azure.Facade.putBlob` stays `Unit`-returning, and the facade publishes no
  metadata-returning write, so a chaining Azure caller names the client route. Each route sends
  the write once: retry and redirect decisions are data the caller applies, and a lost race comes
  back typed rather than being retried.
- **Listings**: prefix, delimiter, continuation tokens, and version listing on S3-compatible
  services; Azure blob listing with version fields.
- **Multipart**: create, upload, complete, abort, and list parts; upload part copy; list
  multipart uploads. Operations that a service does not implement are descriptor-gated.
- **Presigned URLs**: presigned GET and PUT with an explicit instant and lifetime.
- **Tags, ACLs, and multi-object delete**: descriptor-gated, with typed refusals where a service
  does not support the operation.
- **Azure**: containers and blobs, block upload, listing with versions, Shared Key and service
  SAS authentication, and customer-provided keys over HTTPS.
- **Typed failures**: transport, build, signing, decode, service, and unsupported-operation
  failures stay distinguishable; a capability check refuses before a request is sent.
- **Transfer foundation**: the runtime-free `Blob.Transfer` options, results, and failures, the
  runtime-agnostic `Blob.Telemetry` observation seam, and the LeanIn file-transfer helpers over
  `LeanIn.FS.File`. The pooled LeanIn download and upload routes take a trailing defaulted
  `Blob.Telemetry.Observer`.

## Transfer planning

`Blob.Transfer` is the runtime-free module that plans a declared byte length into contiguous,
non-overlapping ranges with a shorter final range, and defines the shared download and upload
options, results, and typed failures used by the transfer modes. A zero chunk size is refused as
a typed `PlanError.chunkSizeZero`, a zero input length plans an empty range list, and the plan
invariants are kernel-checked. See `docs/transfer-plan.md` for the API, algorithm, and proven
theorem, and `tests/transfer-plan/run.sh` for the checks.

## LeanIn transfer

`packages/transfer-leanin` is the `blob-transfer-leanin` LeanIn file-transfer foundation package,
import root `BlobTransferLeanin` (namespace `Blob.Transfer.Leanin`). It provides `FileEnv` and
`FileM` with shared helpers over `LeanIn.FS.File` — `failureOfFs`, `openDownloadTemp`,
`openUploadSource`, `writeAllAt`, `readExactAt`, and `commitRename` — reusing the `Blob.Transfer`
failure model. Download is implemented in `BlobTransferLeanin.Download` (parallel ranged download
over the pooled LeanIn transport) and Upload in `BlobTransferLeanin.Upload` (single streaming
`PUT` or multipart upload); consumers import each submodule directly because the root module does
not re-export them. Upload streams file bytes positionally through a bounded-chunk
`Http.BodySource`, uploads parts concurrently with bounded memory, retries retryable part
failures, and completes or aborts with typed failures. See `docs/transfer-leanin.md`,
`docs/transfer-leanin-download.md`, `docs/transfer-leanin-upload.md`, and
`packages/transfer-leanin/README.md`.

Both transfer routes run over the pooled LeanIn transport below, whose `Pooled.Config.protocol`
defaults to `.http1`. Each transfer call runs from an unpinned task over a `Pooled` built with
`Pooled.create` on a caller-owned executor whose carriers the caller starts and keeps running;
the pooled transport selects a worker lane per operation, so neither route needs an owner-thread
driver or a particular worker. Download takes `(pooled, env, request, observer := {})` and bounds
active ranges to `min options.concurrency (max 1 (workerCount * maxConnections))`; `uploadFile`
takes `(client, env, object, source, options := {}, observer := {})` and multipart upload spawns
`IO.asTask` part workers that each call `runPooled`. Download range streaming uses
`Pooled.Config.retainBody` (default `false`); download buffers each active range's stream pieces
up to an internal 256 KiB bound and writes bounded batches at their range offsets through
`LeanIn.FS.File`, flushing pending bytes at the threshold and range completion before the commit
rename. Uploads are buffered, so `retainBody` does not
affect upload bodies.

`Blob.Telemetry` (module `Blob/Telemetry.lean`, imported from the root `Blob` barrel) is a
separate runtime-agnostic transfer observation seam modeled on `Http.Telemetry`: it imports only
`Http.Telemetry`, reads no clock, socket, or randomness, and defines `Direction`, the bounded
`FailureKind` (including nullary `.service`), `Outcome`, `AttemptKind` (`.whole`, `.range`, and
`.part`), the bounded records `TransferStart`, `AttemptObservation`, `RetryObservation`,
`PayloadObservation`, and `TransferComplete`, and an `Observer` whose `Option` callbacks
`onTransferStart`, `onAttempt`, `onRetry`, `onPayload`, and `onTransferComplete` default to `none`.
`Observer.inert` is `{}` and `Observer.isInert` reports whether every callback is absent. No record
holds a URL, signed URL, host, path, object key, header, credential, token, or free-form provider
text. With the inert default observer, download and upload allocate no trace or counters, set no
parent, emit no callback, and leave wire requests, results, file writes, and failures unchanged.

With a non-inert observer, each transfer emits `onTransferStart` once at entry and
`onTransferComplete` once on every exit with the bounded outcome, accumulated payload bytes,
counts, retries, trace, and `destinationRole`. Download emits one `.range` attempt per planned
range, response `onPayload` increments for accepted body pieces, and bounded failure kinds for a
failed range and terminal failure; the root trace parents the length-discovery `HEAD` and each
range attempt span parents its range `GET` through `Pooled.withParent`. Upload emits a single
`.whole` attempt for the single streaming `PUT`, or one `.part` attempt per multipart part try
with request `onPayload` increments, `onRetry` between a retryable failed attempt and the next
attempt, and exhausted-failure observations; multipart create, complete, and abort parent to the
transfer root span while each part `PUT` parents to its attempt span. The transfer trace
identifiers come from a process-wide monotone counter allocated only when the observer is non-inert
(no clock or socket), and the configured `Pooled.Config.destinationRole` is read back with
`Pooled.destinationRole` and recorded on both transfer and HTTP telemetry records. Only the pooled
LeanIn transfer routes carry `Blob.Telemetry` observations: the async LeanIn transport route keeps
its transport telemetry and ambient `Task.Local` capture, no async download or upload route
exists, and `Blob.Transfer.Std`, `BlobTransportStd`, and the legacy direct `LeaninM` routes remain
untelemetried. The transfer checks are part of the repository gate and can also be run
directly:

```bash
nix develop path:$PWD -c tests/transfer-leanin-download/run.sh
nix develop path:$PWD -c tests/transfer-leanin-upload/run.sh
```

The LeanIn transport adapter (`packages/transport-leanin`, import `BlobTransportLeanin`) also
exports a pooled route in namespace `Blob.Transport.Leanin` (`Pooled`, `PooledM`, `runPooled`,
`Pooled.Config`, `Pooled.create`, `Pooled.close`, `Pooled.workerCount`, `Pooled.maxConnections`,
`Pooled.withParent`, `Pooled.destinationRole`) backed by the multi-worker
`TransportLeanin.Client`. The caller owns the executor and starts its carriers; operations choose
a worker lane round-robin, buffered responses use `Client.run`, streaming uses `Client.openStream`
with `.streaming` and `StreamOptions.retainBody := Pooled.Config.retainBody` (default `false`,
non-retaining; `true` retains the response body, bounded by the stream bound), and `Pooled.close`
drains and closes the client from an unpinned caller with no idle-eviction sweep.
`Pooled.Config.protocol` defaults to `.http1`; explicit `.http2` serves buffered responses and
both retaining and non-retaining streaming, and `.negotiate` selects cleartext h2c prior
knowledge or an adaptive HTTPS `h2`/`http/1.1` handshake. `Pooled.Config.coalesceChunkSize`
defaults to `none` (disabled) and is passed unchanged to `StreamOptions.coalesceChunkSize` for
both `retainBody` modes; a positive value opts into upstream H2 DATA coalescing, `none` and
`some 0` stay disabled, and HTTP/1.1 streaming and buffered responses ignore it.
`Pooled.Config.telemetry` defaults to the inert `{}` and is forwarded unchanged to the client;
`Pooled.Config.destinationRole` defaults to `none` and is forwarded as
`CallOptions.destinationRole` on every call, with `Pooled.destinationRole` reading it back. Both
are record-only and excluded from pool keys and connection sharing. Ambient `Task.Local` parenting
is not propagated across the pooled blocking bridge; `Pooled.withParent` carries an explicit
`Option Http.Telemetry.TraceContext` on an immutable copy (sharing the client, controls, executor,
counters, and configuration) and forwards it as `CallOptions.parent` on every subsequent
`Client.run` and `Client.openStream` call, with the default `none` leaving the parent unset and
the original pooled value unchanged. Streaming telemetry completion is finalized truthfully: a
stream that drains to terminal end is finalized once through `StreamHandle.await` on its opening
worker lane before `next` returns `none`, so an observer receives `onAttempt` and the terminal
`.response status` `onClientComplete`; a repeated `next` returns `none` without re-awaiting, and
closing before drain cancels the handle with `.failure .cancelled`. See
`packages/transport-leanin/README.md` for the pooled API, configuration, error mapping, stop
limits, and checks.

The same LeanIn transport adapter also exports the async client-backed route in namespace
`Blob.Transport.Leanin` (`Async`, `Async.Config`, `AsyncM`, `runAsync`, `Async.create`,
`Async.close`, `Async.workerCount`, `Async.maxConnections`, `Async.retainBody`,
`Async.coalesceChunkSize`, and `instance : Blob.Transport AsyncM`) over the multi-worker
`TransportLeanin.Client` on a caller-supplied executor. The caller owns the executor and starts
its carriers once; the route starts no sc-blob-owned runtime, carrier loop, executor, thread,
background task, timer, or blocking bridge. `AsyncM` operations run as
`LeanIn.Task.EAsync TransportError` computations on the task's current owner lane, and `runAsync`
applies the transport so the task can await the result. `Async.create` maps the configured
protocol preference, limits, connection settings, body bound, connection limit,
pending limit, drain deadline, telemetry observer, destination role, and optional shared
`OriginPool` onto `TransportLeanin.Client.Config` with one attempt and no redirects; retention
and coalescing are passed unchanged to the streaming `StreamOptions`. `Async.Config.telemetry`
defaults to the inert `{}` and is forwarded unchanged; `Async.Config.destinationRole` defaults to
`none` and is passed as `CallOptions.destinationRole` on every call, with both excluded from pool
keys and connection sharing. `Async` passes no explicit parent, so the upstream client captures
any ambient typed `Task.Local` parent on the caller lane. `.http1` is the default, `.http2` serves
buffered responses and both streaming modes, and `.negotiate` selects cleartext h2c prior
knowledge or an adaptive verified HTTPS `h2`/`http/1.1` handshake.
`Async.Config.maxConnections` bounds the per-worker HTTP/1.1 connection pool, while HTTP/2
multiplexes concurrent streams over one connection per worker and origin.
`streaming` pulls the response head before returning; `next` and `close` are owner-lane
operations (a wrong-lane `next` is a typed `.failed` refusal and a wrong-lane `close` raises the
mapped failure through the effect error channel). A stream that drains to terminal end is
finalized once through `StreamHandle.await` on its owner lane before `next` returns `none`, so an
observer receives `onAttempt` and the terminal `.response status` `onClientComplete`; a repeated
`next` returns `none` without re-awaiting, and a close before drain cancels with `.failure
.cancelled`. Unpinned `Async.close` drains and closes idempotently, refuses an on-lane call as
`.busy`, stops no carrier, and has no idle-eviction sweep. A program using one shared
`LeanIn.Runtime.Executor` with N worker lanes and carriers can
run Blob operations through `runAsync` on its lanes and REST-style requests through
`TransportLeanin.Client` on the same lanes, closing both the `Async` transport and the REST
`Client` unpinned before stopping the carriers. See `packages/transport-leanin/README.md` for the
async API, configuration, rules, and checks, and `tests/transport-leanin-async/run.sh` for the
loopback suite.

The repository gate runs the transfer package check (`packages/transfer-leanin/check/run.sh`),
the transfer planning and Std transfer suites (`tests/transfer-plan/run.sh`,
`tests/transfer-std/run.sh`), the LeanIn download and upload loopback suites
(`tests/transfer-leanin-download/run.sh`, `tests/transfer-leanin-upload/run.sh`, including the
transfer seam and telemetry contract executables), the pooled
loopback suite (`tests/transport-leanin-pooled/run.sh`), the async loopback suite
(`tests/transport-leanin-async/run.sh`), and a loopback benchmark smoke. Each check or suite can
also be run on its own from the repository root in the dev shell.

## Standalone Std file transfers

`packages/transfer-std` (package `«blob-transfer-std»`, import root `BlobTransferStd`, namespace
`Blob.Transfer.Std`) adds sequential file transfer over the configured Std adapter.
`downloadObjectToFile` reads the object's `Content-Length` with a `HEAD`, plans ranges with
`Blob.Transfer.Plan.planRanges`, requests them in ascending order, streams each `206` body to
`<destination><temporarySuffix>`, and commits by renaming the temporary file only after every
range completed with its exact byte count; a failure removes the temporary file best-effort and
leaves the destination untouched. `uploadFileToObject` sends the local file in one streaming
`PUT` whose file-backed `Http.BodySource` reads 64 KiB pieces, declaring the exact
`Content-Length` and signing as `UNSIGNED-PAYLOAD` through `Blob.S3.Object.putObject`. The mode
is sequential: no multipart upload, automatic retry, redirect following, or concurrent ranges;
`UploadOptions.partSize`, `concurrency`, and `maxAttempts` are validated without changing the
single `PUT`, and `multipartThreshold` has no effect. See `docs/transfer-std.md` for the API,
failure mapping, option use, and limits; the suite runs in the repository gate and can be run
directly from the repository root:

```bash
nix develop path:$PWD -c tests/transfer-std/run.sh
```

## Build

Every command runs through the flake; no activated shell is needed.

```bash
nix develop path:$PWD -c lake build
nix develop path:$PWD -c bash -c 'lake build blob-spike-check && lake exe blob-spike-check'
nix develop path:$PWD -c tests/gate/run.sh
nix develop path:$PWD -c tests/benchmark/run.sh
```

`lake build` compiles the library and its theorems. The check executable prints one `PASS`/`FAIL`
line per case and exits nonzero on a mismatch. The gate adds both axiom audits, the IAM and
SigV4 vectors, the loopback contract suites, the transfer checks and suites, and a small loopback
benchmark smoke. The benchmark command runs the default loopback measurement; see
[Benchmark](#benchmark).

The manual loopback exercise against a real S3-compatible server (RustFS, temporary data,
non-production credentials, no cloud endpoint) is separate:

```bash
nix develop path:$PWD -c tests/s3-smoke/run.sh
```

## Benchmark

The benchmark measures download and upload rows for the Std and LeanIn transfer modes against
the locked loopback RustFS service by default:

```bash
nix develop path:$PWD -c tests/benchmark/run.sh
```

The default run is loopback-only and uses no cloud endpoint or ambient credential. The paired
comparison compares H1 baseline against H2 non-retaining with coalescing off and on, and pairs
those rows with pre-batching base-revision rows when `--base <revision>` is supplied:

```bash
nix develop path:$PWD -c tests/benchmark/paired.sh --base <revision>
```

Paired `PAIRED` rows report `wall_ms`, `throughput_mib_s`, `peak_rss_kib`, positional write
counts observed with `strace`, and transport piece counts from an opt-in whole-object streaming
probe for H1 baseline versus H2 non-retaining with and without coalescing on the current
batched-download-write tree, plus H1 baseline and H2 non-retaining base rows when `--base` is
given. They are report-only loopback observations with no threshold and make no TLS/ALPN or
provider claim; see `docs/benchmark.md` for the paired method, row schema, recorded rows, and
limitations.

`BENCHMARK_*` variables override bytes, iterations, chunk and part sizes, concurrency, attempts, modes,
directions, and the LeanIn protocol/body-retention/coalescing settings (`BENCHMARK_PROTOCOL`
default `http1` accepting `http1`, `http2`, or `negotiate`; `BENCHMARK_RETAIN` default `0`
accepting `0` or `1`; `BENCHMARK_COALESCE_CHUNK_SIZE` unset or `0` disabled, positive integer
enabled). `BENCHMARK_LANE` selects a named lane instead: `default` preserves the manual
protocol/retain/coalescing settings, while `h2-nonretaining` (`http2`, non-retaining,
coalescing off), `h2-nonretaining-coalesce` (`http2`, non-retaining, coalescing on with
`BENCHMARK_COALESCE_CHUNK_SIZE` when positive else `65536`), `h2-retaining` (`http2`, retaining,
coalescing off), and `negotiate` (`negotiate`, non-retaining, coalescing off) set them themselves
and require `BENCHMARK_PROTOCOL` and `BENCHMARK_RETAIN` to be unset; `h2-nonretaining` and
`h2-nonretaining-coalesce` also require `BENCHMARK_BYTES > BENCHMARK_CHUNK_SIZE > 65535` and
`BENCHMARK_CONCURRENCY > 1`. Unknown lanes, conflicting settings (including a positive
coalescing value on the non-coalescing named lanes), and invalid lane geometry are refused before
build or server start. LeanIn rows bind `protocol=`, `retain=`, and `coalesce=` to the invocation,
while std rows carry `protocol=std retain=std coalesce=std`. `docs/benchmark.md` records the
observed paired HTTP/1.1 non-retaining and retained loopback rows, the paired 16 MiB H2
non-retaining and cleartext `negotiate` rows against the HTTP/1.1 baseline, the bounded
credit-lane row, and the paired H2 coalescing-off, coalescing-on, and HTTP/1.1 baseline rows
(report-only). The HTTP/2 retaining-response
limitation is that non-retaining DATA is exempt from the 1024-frame per-stream response budget
with per-stream receive credit withheld against the 65535-octet default window, while retaining
responses count every frame against `maxFramesPerStreamResponse = 1024` so an over-budget
retaining single range fails without a row and reports the typed HTTP/2 response frame-budget
`.failed` detail (`HTTP/2 response frame budget exceeded: <limit> frames`) rather than the
generic connection-lost line. The loopback `negotiate` lane is cleartext `h2c` prior knowledge
with no TLS/ALPN observation (no local TLS peer exists; TLS and provider rows are the live GCS
HTTPS rows recorded in `docs/benchmark.md` on the `sc-http-lean` v0.33.0 pin, the latest live
run recorded). Those rows are
report-only, not thresholds. The GCS lane is a manual, explicitly
gated comparison exercise: set `BENCHMARK_GCS=1` plus `BENCHMARK_GCS_BUCKET`,
`BENCHMARK_GCS_ACCESS_KEY`, and `BENCHMARK_GCS_SECRET_KEY` (optional `BENCHMARK_GCS_ENDPOINT`,
default `https://storage.googleapis.com`), with `BENCHMARK_PROTOCOL`, `BENCHMARK_RETAIN`, and
`BENCHMARK_COALESCE_CHUNK_SIZE` (or a named `BENCHMARK_LANE` resolved into protocol, retention,
and coalescing) forwarded in the clean client environment. The GCS lane requires
`BENCHMARK_GCS_BUCKET` to name a pre-existing bucket and never creates it: it checks the bucket
with a `HEAD` request before timing and fails loudly with a typed
`bucket preflight failed: bucket '<bucket>' must pre-exist: <reason>` line (and the existing
typed object-preparation failure for download rows) rather than creating a bucket. The
`sc-http-lean` v0.33.0 pin brought upstream #253 (the fix for the `TransportStd` deferred HTTPS
`BodySource` upload hang), and the recorded live Std upload row confirms Std HTTPS upload now
works at 16 MiB; the current v0.36.0 pin carries the same fix. The
default run and the repository gate never contact GCS, and no provider result is claimed unless
an operator runs the lane and records the observed rows; the observed live rows for std and
leanin (HTTP/1.1) are recorded in `docs/benchmark.md`.
The repository gate runs a small loopback benchmark smoke. See `docs/benchmark.md` for the row
schema, measurement method, configuration defaults, recorded results, GCS gating, limitations,
and the optional comparison matrix for rclone, s5cmd, the AWS CLI, and gcloud storage.

## Use

Depend on the library from a Lake package:

```lean
require blob from git "https://github.com/scidonia/sc-blob-lean.git" @ "v0.1.1"

-- One transport adapter, in the package that runs the client:
require «blob-transport-std» from git "https://github.com/scidonia/sc-blob-lean.git" @ "v0.1.1" / "packages/transport-std"
```

Use `packages/transport-leanin` instead of `packages/transport-std` for the LeanIn adapter. The
LeanIn file-transfer foundation is `packages/transfer-leanin`. The core package itself imports no
adapter.

Sequential file download and upload over the Std adapter lives in `packages/transfer-std`
(package `«blob-transfer-std»`, import root `BlobTransferStd`); see `docs/transfer-std.md` for
its API and limits.

Signing uses SHA-256 from `sc-crypto-ffi`, so every executable that links the library adds the
OpenSSL library. The bridge archive is linked automatically through the dependency; only the
native library argument is explicit:

```lean
lean_exe my-app where
  root := `Main
  moreLinkArgs := #["-lcrypto"]
```

The compiled `examples/s3` and `examples/azure` packages show the wiring: a facade conformance
check, a loopback PUT/GET/LIST round trip, rendered presigned links, and the Azure facade route.
They build with the same flake:

```bash
nix develop path:$PWD -c bash -c 'cd examples/s3 && lake build'
nix develop path:$PWD -c examples/s3/run.sh
```

## Modules

```text
Blob/SigV4.lean         canonical request, header signing, presigning
Blob/Provider.lean      provider descriptors: endpoint, capability values, feature status
Blob/Telemetry.lean     runtime-agnostic transfer observation seam and bounded records
Blob/Transport.lean     buffered/streaming transport seam and signing client
Blob/Condition.lean     one write's shared precondition: token, wire header, capability refusal
Blob/S3.lean            endpoints, URLs, operation request builders
Blob/S3/                object, list, multipart, presign, XML decoding, errors
Blob/Client.lean        high-level S3 client facade
Blob/Azure/             native Azure Blob backend: client, facade, XML, CSEK, auth
Blob/Driver.lean        retry and redirect decisions
Blob/Proof/             kernel-checked invariants and axiom-audited theorems
packages/               Std.Async and LeanIn transport adapters; LeanIn transfer foundation
```

The `ScCrypto` module (SHA-256, HMAC-SHA256, hex, and base64) comes from the
`sc-crypto-ffi` dependency.

## Design constraints

- The core is runtime-agnostic: no socket, clock, randomness, or TLS. A clock is an effect
  supplied by the caller through the signing client. SHA-256 is an FFI call supplied by
  `sc-crypto-ffi`, so an executable that signs links OpenSSL; HMAC, hex, and base64 are Lean.
- Operations produce `Http.Request` values; signing and response decoding are pure
  transformations.
- The only runtime seam is `Blob.Transport`, with `buffered` and `streaming` capabilities. The
  adapters own every effect, including TLS, which the shipped adapters delegate to
  `sc-tls-lean`'s OpenSSL binding.
- An S3 object PUT and a multipart part upload accept either a whole `ByteArray` or a replayable
  body source with a declared length. A source is signed as `UNSIGNED-PAYLOAD` and its declared
  length supplies `Content-Length`; the signer refuses a source without an explicit payload hash
  or `UNSIGNED-PAYLOAD`.
- Common-format parsers are dependencies, not in-tree code. XML uses `lexpat`; JSON uses Lean's
  `Json` or a dedicated library.

## Dependencies

The package pins `sc-http-lean` at tag `v0.36.0`:

```lean
require http from git "https://github.com/scidonia/sc-http-lean.git" @ "v0.36.0"
```

`lake-manifest.json` records the commit `fa1034d25435b1f7f0cae1ead1d8fc0f149908b0`; the tag is
annotated (tag object `2b4cad14c54c363a599429e3ad9f8c34c8ca9c3c`), so the revision is the
commit the tag names. The transport adapters' dependency chain pins LeanIn at tag `v0.36.0`,
whose manifest revision is `02b5feb520ee03e2a33eef7cb38591c84be6e70a`, and `sc_tls` at tag
`v0.9.0`, whose annotated tag object is `784ccd30a9c99d6d81b90dce89d148e4ee5d7503` and whose
commit is `d6496a88f9a08288b9fb418a40144095175deb86`.

It also pins `sc-crypto-lean` package `sc-crypto-ffi` at tag `v0.1.0`:

```lean
require «sc-crypto-ffi» from git "https://github.com/scidonia/sc-crypto-lean.git" @ "v0.1.0" / "packages/sc-crypto-ffi"
```

That package supplies SHA-256 through OpenSSL; HMAC-SHA256, hex, and base64 are Lean. Its
sibling `sc-crypto-pure` has the same API with a pure-Lean SHA-256 and can replace it, but it is
not a dependency of this release.

The transport adapters use `sc-http-lean`'s TLS session, which requires `sc-tls-lean`. That
project also binds OpenSSL. Both native links are confined to executables, not the library's
Lean code; every executable that signs or uses TLS adds `-lcrypto`.

XML parsing and the multipart completion writer use `scidonia/lexpat`, pinned at the
`dag/xml-writer` branch commit `5f9a8fb9b622670c67392866a3089c26f16edf3c` (the `v0.1.0` tag is
not yet published).

The library is standalone Lean at the blob layer: no Python dependency, no subprocess, and no
binding to a Python blob library.

## License

Apache License 2.0. See `LICENSE` and `NOTICE`; the copyright holder is Scidonia Limited.
