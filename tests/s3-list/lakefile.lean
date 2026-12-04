import Lake
open Lake DSL

/-!
The downstream listing contract package.

This directory is its own Lake package, a consumer of the root `blob` library and the published
`blob-transport-std` adapter. `ListCursorContract.lean` imports exactly those published module
roots and drains `Blob.S3.List.Cursor` in `Blob.Transport.Std.StdM` against the scripted loopback
peer. `ListDecodeErrors.lean` drives the one-page operation over the same public surface and
checks that malformed and truncated listing bodies arrive as the typed listing XML refusal.

The executable lives here, in the consumer package, not in the root library: the root `blob`
package's `submodules Blob` glob claims every `Blob.*` module name in a dependent workspace, so
an outside consumer reaches the adapter only through `BlobTransportStd`. The package requires the
local packages by path and names no HTTP dependency of its own; the generated manifest carries
the transitive HTTP, lexpat, and TLS pins.
-/

package «blob-s3-list» where
  version := v!"0.1.0"
  description := "The downstream ListObjectsV2 cursor and decode-error checks."
  keywords := #["blob", "s3", "list", "cursor"]
  license := "Apache-2.0"
  fixedToolchain := true

/-- The root `blob` library: request builder, listing values, and the transport capability. -/
require blob from "../.."

/-- The `Std.Async` adapter, required as the path package a consumer depends on. -/
require «blob-transport-std» from "../../packages/transport-std"

/-- The public-route listing contract: drains the cursor and asserts the exact page sequence. -/
@[default_target]
lean_exe «blob-s3-list-check» where
  root := `ListCursorContract
  moreLinkArgs := #["-lssl", "-lcrypto"]

/-- The decode-error propagation check through the public one-page operation. -/
lean_exe «blob-s3-list-decode-errors» where
  root := `ListDecodeErrors
  moreLinkArgs := #["-lssl", "-lcrypto"]
