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
- Crypto and signing use published vectors (FIPS 180-4, RFC 4231, RFC 4648, AWS SigV4 examples).
  Provider behavior uses a scripted loopback peer. No check depends on a live cloud service, a
  language model, or the public network.
- Live provider interop is a manual, gated exercise reported as observed; it is not a CI gate.
- The local S3-compatible smoke is a separate manual, loopback-only exercise. It starts a pinned
  RustFS server with temporary data and non-production credentials, uses no cloud endpoints or
  credentials, and is not part of the default `lake build` or CI.
- From the repository root, run `nix develop path:$PWD -c tests/s3-smoke/run.sh`.

## Package boundary

- The root package is pure. It may depend on `sc-http-lean` for `Http.Value`, `Http.Engine`, and
  the policy modules. It must not import `Std.Async`, `LeanIn`, or an adapter package.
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

The package pins `sc-http-lean` at tag `v0.12.0`, whose manifest revision is
`d58f3c419be5b82794a45f9854973884f56051c0` (annotated tag object
`b7dbbe322f46a56cff6462dab8514259f6152ecb`). The tag keeps the earlier v0.5.1 `sc_tls` v0.3.0
TLS change and the #53 early-response exchange, and adds one-shot HTTP/2 and TLS post-handshake
authentication. The blob adapters still carry HTTP/1.1; `BlobTransportStd.errorOf` maps an H2
refusal by class (`unsupported` for a caller request, `failed` for carrier, peer-protocol, and
header-compression refusals) because the seam's `protocol` class is an HTTP/1.1 engine failure.
A tag or revision change requires re-running the build, the check executable, and the axiom
probe; a result belongs to the pinned revision it observed. The sibling path checkout is no
longer used.

The package pins `scidonia/lexpat` at the `dag/xml-writer` branch commit
`5f9a8fb9b622670c67392866a3089c26f16edf3c`; the `v0.1.0` tag is not yet published because of
upstream CI churn. XML parsing and the multipart completion writer use that library, not an
in-tree parser or writer. Move to the tag when it is published.

The library is Lean-only at the blob layer. It must not depend on, invoke, or bind a Python blob
library or any Python process. Another implementation may be read as evidence for provider URL patterns and
range semantics, but no runtime, build, or subprocess dependency is permitted.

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
