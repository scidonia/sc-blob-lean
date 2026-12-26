import Lake
open Lake DSL

/-!
The LeanIn live interop package.

This is a manual, gated exercise, not a CI target: it drives the blob operations against real
provider endpoints with the same environment the Std.Async live harness uses, but through
`BlobTransportLeanin` on one caller-owned carrier loop (`LeanIn.Runtime.withCarrierLoop` and
`LeanIn.Runtime.runOn`).
-/
package «blob-live-leanin» where
  version := v!"0.1.0"
  description := "Live provider interop over the LeanIn Blob.Transport instance."
  license := "Apache-2.0"
  fixedToolchain := true

require blob from "../.."
require «blob-transport-leanin» from "../../packages/transport-leanin"

/-- LeanIn is the concurrency runtime the LeanIn adapter carries its exchange over, pinned to
the `v0.34.1` release tag. This package declares it directly so its manifest resolves the
inherited `leanin-core` package from its own LeanIn checkout in a clean tree. -/
require leanin from git "https://github.com/scidonia/leanin"@"v0.34.1"

@[default_target]
lean_exe «live-leanin» where
  root := `LiveLeanin
  moreLinkArgs := #["-luv", "-lssl", "-lcrypto"]
