import Lake
open Lake DSL

/-!
The pooled LeanIn transport contract suite.

A downstream consumer imports the published module root `BlobTransportLeanin` and drives
`Blob.Transport.buffered` and `Blob.Transport.streaming` in `Blob.Transport.Leanin.PooledM` over a
pool created by `Pooled.create`. The executable lives in this consumer package rather than in the
adapter package, so the pooled route is exercised through the same public import root a dependent
consumer uses. Its scripted loopback peer is `peer.c` in this directory.
-/

package «blob-transport-leanin-pooled» where
  version := v!"0.1.0"
  description := "The pooled LeanIn transport loopback contract."
  keywords := #["blob", "transport", "leanin", "pooled"]
  license := "Apache-2.0"
  fixedToolchain := true

/-- The root `blob` library: `PooledContract.lean` constructs `Http.Request` and calls the
runtime-free `Blob.Transport` class. -/
require blob from "../.."

/-- The shared HTTP package, pinned by the same `v0.27.0` tag the root `blob` package pins, so the
manifest resolves the pooled pool route from its own pin in a clean tree. -/
require http from git "https://github.com/scidonia/sc-http-lean.git" @ "v0.27.0"

/-- The shared LeanIn adapter, pinned by the same `v0.27.0` tag. Its own `require http from
"../.."` resolves to the `http` package pinned above. -/
require «transport-leanin» from git "https://github.com/scidonia/sc-http-lean.git" @ "v0.27.0" / "packages/transport-leanin"

/-- The LeanIn adapter library under test. Its import root is `BlobTransportLeanin`. -/
require «blob-transport-leanin» from "../../packages/transport-leanin"

/-- LeanIn is the concurrency runtime the adapter carries its exchange over, pinned to the
`v0.34.0` release tag; this package declares it directly so its manifest resolves the inherited
`leanin-core` package from its own LeanIn checkout in a clean tree. -/
require leanin from git "https://github.com/scidonia/leanin"@"v0.34.0"

/-- The one consumer program: the pooled loopback contract. The scripted peer is passed as its
argument. LeanIn links libuv and the adapter links TLS/OpenSSL, so the executable carries those
libraries itself. -/
@[default_target]
lean_exe «blob-transport-leanin-pooled-check» where
  root := `PooledContract
  moreLinkArgs := #["-luv", "-lssl", "-lcrypto"]
