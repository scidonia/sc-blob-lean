import Lake
open Lake DSL

/-!
The `blob-transfer-leanin` package: the shared file-transfer foundation over LeanIn's
`LeanIn.FS.File` positional API.

The local package is separate from the root `blob` library so the core stays free of runtime
imports. It requires the root package for `Blob.Transfer`, the shared HTTP package for `Http`
types, and LeanIn for the asynchronous file surface.
-/

package «blob-transfer-leanin» where
  version := v!"0.1.0"
  description := "Shared file-transfer foundation over LeanIn's filesystem API."
  keywords := #["blob", "transfer", "leanin"]
  license := "Apache-2.0"
  fixedToolchain := true

/-- The root library: the transfer capability and failure model this package builds on. -/
require blob from "../.."

/-- The pooled LeanIn transport the Download module consumes (`Blob.Transport.Leanin.Pooled`). -/
require «blob-transport-leanin» from "../transport-leanin"

/-- The shared HTTP package, pinned by the same `v0.28.0` tag the root `blob` package pins. Naming
it directly keeps this package's lock portable: a consumer inherits this git pin rather than a
path into the root package's build directory. -/
require http from git "https://github.com/scidonia/sc-http-lean.git" @ "v0.28.0"

/-- LeanIn is the concurrency runtime carrying the file surface, pinned to the `v0.34.0` release
tag. This package declares it directly so its manifest resolves the inherited `leanin-core`
package from its own LeanIn checkout in a clean tree. -/
require leanin from git "https://github.com/scidonia/leanin"@"v0.34.0"

/-- The transfer foundation library. Its import root is `BlobTransferLeanin`; the helpers live in
the `Blob.Transfer.Leanin` namespace. Download is implemented in the `Download` submodule and
Upload in the `Upload` submodule; import each submodule directly (this root does not re-export
them). -/
@[default_target]
lean_lib BlobTransferLeanin where
  globs := #[.one `BlobTransferLeanin, .submodules `BlobTransferLeanin]
  precompileModules := true

/-- The package-local check executable exercising the Common helpers over a fresh temporary
directory. -/
lean_exe «blob-transfer-leanin-check» where
  root := `Main
  srcDir := "check"
  moreLinkArgs := #["-luv", "-lssl", "-lcrypto"]
