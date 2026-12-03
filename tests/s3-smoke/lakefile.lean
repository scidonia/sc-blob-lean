import Lake
open Lake DSL

/-!
The manual local S3 end-to-end smoke package.

This directory is its own Lake package, a downstream consumer of the root `blob` library and the
published `blob-transport-std` adapter. `LocalS3Smoke.lean` imports exactly those module roots and
drives the bucket, object, listing, multipart, and presigned operations against a real
S3-compatible server started on loopback by `run.sh`.

The executable lives here, not in the root library: the shell script is the route, and
the root package must stay free of runtime imports. The package requires the local packages by
path and names no HTTP dependency of its own; the generated manifest carries the transitive HTTP,
lexpat, and TLS pins.
-/

package «blob-s3-smoke» where
  version := v!"0.1.0"
  description := "The manual loopback S3 end-to-end smoke."
  keywords := #["blob", "s3", "smoke", "loopback"]
  license := "Apache-2.0"
  fixedToolchain := true

/-- The root `blob` library: the request builders, the signing client, and the operation values. -/
require blob from "../.."

/-- The `Std.Async` adapter, required as the path package a consumer depends on. -/
require «blob-transport-std» from "../../packages/transport-std"

/-- The smoke program. `run.sh` starts the local service and passes the loopback port and the
instant both the client and the service observe. -/
@[default_target]
lean_exe «blob-s3-smoke» where
  root := `LocalS3Smoke
  moreLinkArgs := #["-lssl", "-lcrypto"]
