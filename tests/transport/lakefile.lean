import Lake
open Lake DSL

/-!
The public-route contract for the two `Blob.Transport` adapters.

The adapters publish their import roots as `BlobTransportStd` and `BlobTransportLeanin`: the
root `blob` package's `submodules Blob` glob claims every `Blob.*` module name, so a dependent
workspace cannot name an adapter module `Blob.Transport.Std` or `Blob.Transport.Leanin`. A
consumer therefore reaches an adapter only through those package-local roots, and this package is
that consumer. It requires the two local adapter packages and drives their published classes from
one executable, so the advertised route is exercised from outside both adapter packages rather
than only by their in-package checks.

The executable lives here, in the consumer package, not in an adapter package: its imports are
the two public roots plus the root `Blob` library, and nothing under the adapters' private
sources.
-/

package «blob-transport-route» where
  version := v!"0.1.0"
  description := "The public-route contract for the Blob.Transport adapters."
  keywords := #["blob", "transport", "std", "leanin"]
  license := "Apache-2.0"
  fixedToolchain := true

/-- The root `blob` library: `RouteContract.lean` imports `Blob.S3` for the request builder, so
the consumer names the root package directly instead of inheriting it through an adapter. -/
require blob from "../.."

/-- The `Std.Async` adapter, required as the path package a consumer depends on. -/
require «blob-transport-std» from "../../packages/transport-std"

/-- The LeanIn adapter, required the same way. Its manifest carries the transitive `sc-http-lean`
and LeanIn pins. -/
require «blob-transport-leanin» from "../../packages/transport-leanin"

/-- LeanIn is the concurrency runtime the LeanIn adapter carries its exchange over, pinned to
the `v0.34.0` release tag. This package declares it directly so its manifest resolves the
inherited `leanin-core` package from its own LeanIn checkout in a clean tree. -/
require leanin from git "https://github.com/scidonia/leanin"@"v0.34.0"

/-- The one consumer program, the package root module. It imports both public roots and the root
`Blob` library; the shared loopback peer is passed as its argument. Both adapters link TLS and
LeanIn links libuv, so the consumer executable carries those libraries itself. -/
@[default_target]
lean_exe «blob-transport-route-check» where
  root := `RouteContract
  moreLinkArgs := #["-luv", "-lssl", "-lcrypto"]
