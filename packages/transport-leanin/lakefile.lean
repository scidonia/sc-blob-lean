import Lake
open Lake DSL

/-!
The `blob-transport-leanin` package: the `Blob.Transport` instance over LeanIn's
`Task.EAsync`, backed by the shared `TransportLeanin` adapter.

The local package is separate from the root `blob` library so the core stays free of runtime
imports. It requires the root package for `Blob.Transport`, and the upstream adapter from the
pinned `sc-http-lean` revision, whose package carries its own LeanIn and TLS pins.
-/

package «blob-transport-leanin» where
  version := v!"0.1.0"
  description := "The Blob.Transport instance over LeanIn's Task.EAsync."
  keywords := #["blob", "transport", "leanin"]
  license := "Apache-2.0"
  fixedToolchain := true

/-- The root library: the transport capability this package implements. -/
require blob from "../.."

/-- The shared HTTP package, pinned by the same `v0.27.0` tag the root `blob` package pins. Naming
it directly keeps this package's lock portable: a consumer inherits this git pin rather than a
path into this package's own build directory. -/
require http from git "https://github.com/scidonia/sc-http-lean.git" @ "v0.27.0"

/-- The shared LeanIn adapter, pinned by the same `v0.27.0` tag the root package pins. The
adapter's own `require http from "../.."` resolves to the `http` package pinned above, so both
share the one HTTP source tree. -/
require «transport-leanin» from git "https://github.com/scidonia/sc-http-lean.git" @ "v0.27.0" / "packages/transport-leanin"

/-- LeanIn is the concurrency runtime the upstream adapter carries its exchange over, pinned to
the `v0.34.0` release tag. This package declares it directly so its manifest resolves the
inherited `leanin-core` package from its own LeanIn checkout in a clean tree. -/
require leanin from git "https://github.com/scidonia/leanin"@"v0.34.0"

/-- The adapter library. Its import root is `BlobTransportLeanin`; the implementation uses the
`Blob.Transport.Leanin` namespace. The root `Blob` package's `submodules Blob` glob makes a
`Blob.Transport.Leanin` module name unimportable from a dependent Lake target, so the import root
is spelled without the `Blob` prefix. -/
@[default_target]
lean_lib BlobTransportLeanin where
  globs := #[.one `BlobTransportLeanin, .submodules `BlobTransportLeanin]
  precompileModules := true

/-- The package-local loopback check. It is built by name and run with the shared
`tests/peer/peer.c` executable as its argument. -/
lean_exe «blob-transport-leanin-check» where
  root := `Main
  srcDir := "check"
  moreLinkArgs := #["-luv", "-lssl", "-lcrypto"]
