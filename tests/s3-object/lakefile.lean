import Lake
open Lake DSL

/-!
The B4 public-route contract for `Blob.S3.Object`.

This directory is its own Lake package, a downstream consumer of the root `blob` library and
the `Std.Async` transport package. `ObjectContract.lean` imports `Blob.S3.Object` and
`BlobTransportStd`, builds a fixed-clock client, and drives the four object operations across
actual TCP loopback to the B4-local scripted peer in `peer.c`.

The package requires the root library for the object operations, and `blob-transport-std` for
the runtime that carries them. It names no `http`, `lexpat`, or LeanIn dependency of its own:
the root package's pins are inherited through its manifest.
-/

package «blob-s3-object-contract» where
  version := v!"0.1.0"
  description := "The Blob.S3.Object operation contract over Std.Async loopback."
  keywords := #["blob", "s3", "object", "contract"]
  license := "Apache-2.0"
  fixedToolchain := true

/-- The root library: the object operations under test. -/
require blob from "../.."

/-- The `Std.Async` adapter, required as the path package a consumer depends on. -/
require «blob-transport-std» from "../../packages/transport-std"

/-- The one consumer program. The compiled peer and a capture directory are passed as
arguments; the executable carries the runtime's TLS libraries itself. -/
@[default_target]
lean_exe «blob-s3-object-contract» where
  root := `ObjectContract
  moreLinkArgs := #["-lssl", "-lcrypto"]
