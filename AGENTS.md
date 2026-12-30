# Repository instructions

## Toolchain

`lean-toolchain` pins `leanprover/lean4:v4.35.0`. The flake builds that exact release and
provides it in the dev shell. Run every command that needs Lean or Lake through the flake:

```bash
nix develop path:$PWD -c lake build
nix develop path:$PWD -c bash -c 'lake build blob-spike-check && lake exe blob-spike-check'
```

`path:$PWD` names the flake source explicitly, so an uncommitted tree is exercised. Never depend
on an activated shell or `direnv`: each command brings its own environment. Where the flake
cannot be built, run the same command with the toolchain `lean-toolchain` names and say which of
the two ran.

## Build and checks

- `lake build` builds the `Blob` library: the root module `Blob` plus every module under
  `Blob/`. It compiles theorems; it runs no assertion and opens no socket.
- The spike check is a separate executable, built and run by name:
  `lake build blob-spike-check && lake exe blob-spike-check`.
- A check prints one `PASS` or `FAIL` line per case and exits nonzero on a mismatch. A case that
  silently skips is a defect.
- Crypto and signing use published vectors (FIPS 180-4, RFC 4231, RFC 4648, AWS SigV4
  examples). SHA-256 is provided by `sc-crypto-ffi` (OpenSSL); HMAC-SHA256, hex, and base64 are
  Lean. Provider behavior uses a scripted loopback peer. No check depends on a live cloud
  service, a language model, or the public network.
- Live provider interop is a manual, gated exercise reported as observed; it is not a CI gate.
  A local preflight refusal is reported as itself, never as a provider wire result: a provider
  path whose configuration is absent has no row, and an absent row is not evidence that the
  provider enforced anything.
- The local S3-compatible smoke is a separate manual, loopback-only exercise. It starts a pinned
  RustFS server with temporary data and non-production credentials, uses no cloud endpoints or
  credentials, and is not part of the default `lake build` or CI. Its conditional-write row is a
  loopback observation, not provider evidence.
- From the repository root, run `nix develop path:$PWD -c tests/s3-smoke/run.sh`.

## Conditional writes

- One write carries one key and one precondition: create-only, or a match against the version
  token the caller holds. A write that supplies two conditions, or a token kind the target does
  not compare, is refused before a request is built rather than having a condition dropped.
- The metadata-returning routes are `Blob.S3.Object.putObjectWithVersion` and
  `Blob.Azure.Client.putBlobWithVersion`. Each result carries the token the next same-key write
  compares, so a read-modify-write chain issues no `HEAD`.
- `Blob.Azure.Facade.putBlob` keeps its `Unit` result. The facade publishes no
  metadata-returning write, so a chaining Azure caller names the client route.
- A route sends the write once. `Blob.Driver` returns retry and redirect decisions as data the
  caller applies, so a conditional write's lost race comes back typed and the caller decides
  whether to re-read, re-create, or stop. Nothing in the client is retried on its own.
- A provider capability that does not establish conditional writes fails closed before any
  effect; it is never attempted optimistically.

## Package boundary

- The root package is runtime-agnostic. It may depend on `sc-http-lean` for `Http.Value`,
  `Http.Engine`, and the policy modules, and on `sc-crypto-ffi` for SHA-256. It must not import
  `Std.Async`, `LeanIn`, or an adapter package.
- A runtime adapter lives in its own package and implements `Blob.Transport` for its effect.
  The core never imports the adapter.
- The signing timestamp and credential acquisition are effects supplied by the caller. The
  signer itself reads no clock and no credential file.

## Proofs

- A pure invariant is established by a kernel-checked theorem, not sampled by a check.
- The accepted axioms are exactly `{propext, Classical.choice, Quot.sound}`. `sorry` and
  `native_decide` are not accepted in a delivered theorem.
- A theorem that claims protocol correctness must state its contract: what is proved about the
  client, and what is assumed about the server.
- Secrets and presigned URLs are bearer material: no `Repr`, log line, or error string may
  include an access key, secret key, session token, or signature.

## Dependencies

The package pins `sc-http-lean` at tag `v0.36.0`, whose annotated tag object is
`2b4cad14c54c363a599429e3ad9f8c34c8ca9c3c` and whose manifest revision (the commit the tag
names) is `fa1034d25435b1f7f0cae1ead1d8fc0f149908b0`. The upstream LeanIn adapter pins LeanIn
at tag `v0.36.0`, whose manifest revision is
`02b5feb520ee03e2a33eef7cb38591c84be6e70a`; both adapters pin `sc_tls` at tag `v0.9.0`, whose
annotated tag object is `784ccd30a9c99d6d81b90dce89d148e4ee5d7503` and whose commit is
`d6496a88f9a08288b9fb418a40144095175deb86`. At these pins, on its fresh branch,
`LeanIn.Runtime.run` creates a loop for that call and shuts it down on return, so the LeanIn
transport's default pinned TCP client is owner-affine: callers open one
`LeanIn.Runtime.withCarrierLoop` per connection or stream lifecycle and dispatch each operation
through `LeanIn.Runtime.runOn` on the same executor. The blob adapters carry HTTP/1.1 by default;
`TransportStd.Config` and `TransportLeanin.Config` carry a defaulted `protocol := .negotiate`
preference for the exchange routes, while the pooled LeanIn `BlobTransportLeanin.Pooled.Config`
selects the multi-worker `TransportLeanin.Client` protocol (`.http1` default), response-body
retention (`retainBody` defaults to `false`, non-retaining streaming; `true` retains the body,
bounded by the configured stream bound), and opt-in HTTP/2 DATA coalescing (`coalesceChunkSize`
defaults to `none`, disabled). On that pooled client route, explicit `.http2` serves
buffered responses and both retaining and non-retaining streaming; `.negotiate` selects h2c prior
knowledge on cleartext and an adaptive verified TLS handshake offering `h2` and `http/1.1` on
HTTPS.
The async LeanIn `BlobTransportLeanin.Async.Config` route passes `protocol` to the same
multi-worker `TransportLeanin.Client` with the same `.http1` default, `retainBody := false`, and
`coalesceChunkSize := none` defaults and the same `.http2`/`.negotiate` protocol pass-through.
Both `Pooled.Config` and `Async.Config` carry `telemetry : Http.Telemetry.Observer := {}`
(inert default, excluded from pool keys) forwarded into `TransportLeanin.Client.Config`, and
`destinationRole : Option Http.Telemetry.DestinationRole := none` forwarded into every client
call's `CallOptions`; upstream ambient `Task.Local` capture supplies the trace parent, and the
pooled route additionally offers additive `Pooled.withParent`/`Pooled.destinationRole` for
explicit per-call parenting. A separate runtime-agnostic `Blob.Telemetry` observer seam (inert
by default) is accepted by the pooled LeanIn download and upload routes and emits transfer
observations that parent the HTTP attempts; `TransportStd` and the legacy direct
`openExchange`/`openStream` routes stay untelemetried. The async config route
runs on the caller-owned executor and lanes and starts no sc-blob-owned runtime, carrier loop,
executor, background task, timer, or blocking bridge, and it shares the failure mapping from
`BlobTransportLeanin/Pooled.lean` (`sessionFailureOf` and `streamPolicyErrorOf`, alongside the
pooled `clientErrorOf` mapping).
`BlobTransportStd.errorOf` maps an H2 refusal by class (`unsupported` for a caller
request, `failed` for carrier, peer-protocol, and header-compression refusals) because the seam's
`protocol` class is an HTTP/1.1 engine failure. On the pooled LeanIn client route,
`BlobTransportLeanin.Pooled.clientErrorOf` maps the H2 response frame-budget refusal
(`.h2ResponseFrameBudgetExceeded limit`) to a bounded `.failed` detail naming the frame limit;
`BlobTransportStd.errorOf` is unchanged. A tag or revision change requires re-running the
build, the check executable, the axiom probe, and `tests/transport/manifest-pins.sh`; a result
belongs to the pinned revision it observed. The sibling path checkout is no longer used.

The package pins `scidonia/sc-crypto-lean` package `sc-crypto-ffi` at tag `v0.1.0`, whose
manifest revision is `1183ccc29997213aeccc631367b389e5e61ec031` (annotated tag object
`ea5840bc7a42e7159008ddf97f12fe296b3e8b16`). It supplies SHA-256 through OpenSSL; its
HMAC-SHA256, hex, and base64 are Lean. Every executable that links the library adds `-lcrypto`.
The sibling `sc-crypto-pure` has the same API with a pure-Lean SHA-256 and is not a dependency.
A tag or revision change requires re-running the build, the check executable, the axiom probe,
and the RustFS smoke; a result belongs to the pinned revision it observed.

The package pins `scidonia/lexpat` at the `dag/xml-writer` branch commit
`5f9a8fb9b622670c67392866a3089c26f16edf3c`; the `v0.1.0` tag is not yet published because of
upstream CI churn. XML parsing and the multipart completion writer use that library, not an
in-tree parser or writer. Move to the tag when it is published.

The library is Lean at the blob layer; its only native dependency is the OpenSSL SHA-256
bridge in `sc-crypto-ffi`. It must not depend on, invoke, or bind a Python blob library or any
Python process. Another implementation may be read as evidence for provider URL patterns and
range semantics, but no Python runtime, build, or subprocess dependency is permitted.

It also must not depend on the organization's cloud-client package. Blob storage and cloud APIs
are independent clients over `sc-http-lean`; reading a sibling client for context is fine,
importing it is not.
Generic behavior shared by both belongs upstream in `sc-http-lean`, or is implemented here.

## Format codecs

A parser for a common format is never implemented in this package. Use a separately maintained
library, pinned like any other dependency; the blob layer owns the S3/Azure schema mapping,
signing, and request construction, not the grammar.

- XML parsing uses `lexpat`.
- JSON, when a provider path needs it, uses Lean's `Json` or a dedicated JSON library.
- If a needed format feature is missing from the chosen library, request it in that library's
  repository rather than implementing it here. Use a local exception only if the dependency
  declines, and then test and record it.
- A minimal bounded serializer for one fixed protocol document is the only permitted exception,
  and only when no maintained writer exists; test it and record why.
- Test-only parsers for fixed fixtures are outside this rule.
