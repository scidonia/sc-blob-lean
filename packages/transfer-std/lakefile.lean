import Lake
open Lake DSL

/-!
The `blob-transfer-std` package: sequential file download and upload over the configured
`Blob.Transport.Std.StdM` adapter.

The package is separate from the root `blob` library so the core stays free of runtime imports.
It requires the root package for the shared transfer types and object routes, and the Std
adapter package for the `StdM` effect and its `Blob.Transport` instance. The public module root is
`BlobTransferStd` rather than a `Blob.*` name, because the root package's `submodules Blob` glob
claims every module under `Blob/`.
-/

package «blob-transfer-std» where
  version := v!"0.1.0"
  description := "Sequential file download and upload over the Std.Async transport adapter."
  keywords := #["blob", "transfer", "std", "download", "upload"]
  license := "Apache-2.0"
  fixedToolchain := true

/-- The root library: the shared transfer types, planning, and object routes. -/
require blob from "../.."

/-- The Std adapter package: the `StdM` effect and its `Blob.Transport` instance. -/
require «blob-transport-std» from "../transport-std"

/-- The public module. Its import root is `BlobTransferStd`; the implementation uses the
`Blob.Transfer.Std` namespace. -/
@[default_target]
lean_lib BlobTransferStd where
  globs := #[.one `BlobTransferStd]

/-- The package-local loopback check. It is built by name and run with the compiled check peer
as its argument. -/
lean_exe «blob-transfer-std-check» where
  root := `Main
  srcDir := "check"
  moreLinkArgs := #["-lssl", "-lcrypto"]
