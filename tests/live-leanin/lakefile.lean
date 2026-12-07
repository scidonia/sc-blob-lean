import Lake
open Lake DSL

/-!
The LeanIn live interop package.

This is a manual, gated exercise, not a CI target: it drives the blob operations against real
provider endpoints with the same environment the Std.Async live harness uses, but through
`BlobTransportLeanin` and `LeanIn.Runtime.run`.
-/
package «blob-live-leanin» where
  version := v!"0.1.0"
  description := "Live provider interop over the LeanIn Blob.Transport instance."
  license := "Apache-2.0"
  fixedToolchain := true

require blob from "../.."
require «blob-transport-leanin» from "../../packages/transport-leanin"

@[default_target]
lean_exe «live-leanin» where
  root := `LiveLeanin
  moreLinkArgs := #["-luv", "-lssl", "-lcrypto"]
