import Lake
open Lake DSL

/-!
The downstream provider-contract package.

This directory is its own Lake package, a consumer of the root `blob` library. `ProviderContract`
imports the published `Blob.Provider` and `Blob.S3` modules, constructs the five provider
descriptors, and passes each descriptor's endpoint to the existing request builders. One supported
request is carried to the scripted loopback peer over `Std.Async`; the peer binds only
`127.0.0.1`.

The package requires the local `blob` package by path and names no HTTP dependency of its own; the
manifest carries the transitive HTTP and lexpat pins. The executable lives here, in the consumer
package, not in the root library.
-/

package «blob-provider» where
  version := v!"0.1.0"
  description := "The downstream provider descriptor and capability contract."
  keywords := #["blob", "s3", "provider"]
  license := "Apache-2.0"
  fixedToolchain := true

/-- The root `blob` library: the provider descriptors, the S3 request builders, and the
runtime-free transport seam. -/
require blob from "../.."

/-- The provider contract: descriptor fields, capability decisions, URL construction, and the
loopback exchange. -/
@[default_target]
lean_exe «blob-provider-check» where
  root := `ProviderContract

/-- The conditional-write contract: the shared token and precondition model, the provider
capability matrix, the ETag and generation wire mappings, and the fail-closed preflight
refusals. -/
lean_exe «blob-conditional-write-check» where
  root := `ConditionalWriteContract
