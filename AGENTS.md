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

The spike requires `sc-http-lean` by path (`../sc-http-lean`). The first delivery milestone
replaces that with a pinned `require … from git` entry and records the pinned revision. The
local `sc-http-lean` checkout is a moving development tree, so a result obtained against a path
dependency belongs to that tree's revision and must be re-checked after a pin.

The library is Lean-only at the blob layer. It must not depend on, invoke, or bind `urlblob` or
any Python process. Another implementation may be read as evidence for provider URL patterns and
range semantics, but no runtime, build, or subprocess dependency is permitted.

It also must not depend on `scidonia-cloud-lean`. Blob storage and cloud APIs are independent
clients over `sc-http-lean`; reading the cloud client for context is fine, importing it is not.
Generic behavior shared by both belongs upstream in `sc-http-lean`, or is implemented here.
