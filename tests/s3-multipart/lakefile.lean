import Lake
open Lake DSL

/-!
The downstream Lake package for the `Blob.S3.Multipart` consumer API.

This directory is its own Lake package, a downstream consumer of the root `blob` library and
the `Std.Async` transport package. `MultipartPlanContract.lean` checks the pure planning
boundary: exact part ranges, the short final part, the S3 size limits, and the 10,000-part
limit. `MultipartLifecycleContract.lean` drives the signed lifecycle operations over TCP
loopback to the scripted peer in `peer.c`: create, upload with an explicit retry, complete with
the parts sorted by part number and their quoted ETags preserved, abort, and one ListParts
page, with the request values bound to each result.

The package requires the root library and `blob-transport-std` for the runtime that carries
the operations. It names no `http`, `lexpat`, or LeanIn dependency of its own: the root
package's pins are inherited through its manifest.
-/

package «blob-s3-multipart-contract» where
  version := v!"0.1.0"
  description := "The Blob.S3.Multipart planning and lifecycle consumer API."
  keywords := #["blob", "s3", "multipart", "contract"]
  license := "Apache-2.0"
  fixedToolchain := true

/-- The root library: the planning API under test. -/
require blob from "../.."

/-- The `Std.Async` adapter, required as the path package a consumer depends on. -/
require «blob-transport-std» from "../../packages/transport-std"

/-- The planning consumer program. It takes no arguments; the checks supply only declared
input lengths and selected part sizes. -/
@[default_target]
lean_exe «blob-s3-multipart-contract» where
  root := `MultipartPlanContract

/-- The lifecycle consumer program. The compiled peer and a capture directory are passed as
arguments; the executable carries the runtime's TLS libraries itself. -/
lean_exe «blob-s3-multipart-lifecycle» where
  root := `MultipartLifecycleContract
  moreLinkArgs := #["-lssl", "-lcrypto"]
