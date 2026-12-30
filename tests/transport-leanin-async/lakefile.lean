import Lake
open Lake DSL

/-!
The async LeanIn transport contract suite.

A downstream consumer imports the published module root `BlobTransportLeanin` and drives
`Blob.Transport.buffered` and `Blob.Transport.streaming` in `Blob.Transport.Leanin.AsyncM` over a
transport created by `Async.create` on a caller-owned executor. The executable lives in this
consumer package rather than in the adapter package, so the async route is exercised through the
same public import root a dependent consumer uses. Its scripted loopback peers are `peer.c` (HTTP/
1.1) and `h2c_peer.c` (plaintext HTTP/2 prior knowledge) in this directory.
-/

package «blob-transport-leanin-async» where
  version := v!"0.1.0"
  description := "The async LeanIn transport loopback contract."
  keywords := #["blob", "transport", "leanin", "async"]
  license := "Apache-2.0"
  fixedToolchain := true

/-- The root `blob` library: `AsyncContract.lean` constructs `Http.Request` and calls the
runtime-free `Blob.Transport` class. -/
require blob from "../.."

/-- The shared HTTP package, pinned by the same `v0.36.0` tag the root `blob` package pins, so the
manifest resolves the async client route from its own pin in a clean tree. -/
require http from git "https://github.com/scidonia/sc-http-lean.git" @ "v0.36.0"

/-- The shared LeanIn adapter, pinned by the same `v0.36.0` tag. Its own `require http from
"../.."` resolves to the `http` package pinned above. -/
require «transport-leanin» from git "https://github.com/scidonia/sc-http-lean.git" @ "v0.36.0" / "packages/transport-leanin"

/-- The LeanIn adapter library under test. Its import root is `BlobTransportLeanin`. -/
require «blob-transport-leanin» from "../../packages/transport-leanin"

/-- LeanIn is the concurrency runtime the adapter carries its client over, pinned to the
`v0.36.0` release tag; this package declares it directly so its manifest resolves the inherited
`leanin-core` package from its own LeanIn checkout in a clean tree. -/
require leanin from git "https://github.com/scidonia/leanin"@"v0.36.0"

/-- The one consumer program: the async loopback contract. The scripted peers are passed as its
arguments. LeanIn links libuv and the adapter links TLS/OpenSSL, so the executable carries those
libraries itself. -/
@[default_target]
lean_exe «blob-transport-leanin-async-check» where
  root := `AsyncContract
  moreLinkArgs := #["-luv", "-lssl", "-lcrypto"]
