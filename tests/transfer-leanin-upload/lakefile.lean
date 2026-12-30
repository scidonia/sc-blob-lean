import Lake
open Lake DSL

/-!
The downstream consumer package for the LeanIn concurrent upload route.

`UploadContract.lean` imports `BlobTransferLeanin.Upload`, `BlobTransferLeanin`,
`BlobTransportLeanin`, and `Blob.Transfer`, and drives the public `planUpload` and `uploadFile`
boundary over the loopback peer in `peer.c`. The executable lives in this consumer package, so
the upload route is exercised through the same public imports a dependent caller uses.
-/

package «blob-transfer-leanin-upload» where
  version := v!"0.1.0"
  description := "The LeanIn concurrent upload loopback contract."
  keywords := #["blob", "transfer", "leanin", "upload"]
  license := "Apache-2.0"
  fixedToolchain := true

/-- The root `blob` library: the transfer types, S3 multipart/object operations, and transport
seam under test. -/
require blob from "../.."

/-- The shared HTTP package, pinned by the same `v0.36.0` tag the root `blob` package pins. -/
require http from git "https://github.com/scidonia/sc-http-lean.git" @ "v0.36.0"

/-- The pooled HTTP/1.1 adapter package, pinned by the same `v0.36.0` tag. -/
require «transport-leanin» from git "https://github.com/scidonia/sc-http-lean.git" @ "v0.36.0" / "packages/transport-leanin"

/-- The `Blob.Transport` instance over the pooled LeanIn HTTP/1.1 route. -/
require «blob-transport-leanin» from "../../packages/transport-leanin"

/-- The transfer foundation and upload module under test. -/
require «blob-transfer-leanin» from "../../packages/transfer-leanin"

/-- LeanIn is the concurrency runtime the upload route runs over, pinned to `v0.36.0`. This
package declares it directly so its manifest resolves the inherited `leanin-core` package from
its own LeanIn checkout in a clean tree. -/
require leanin from git "https://github.com/scidonia/leanin"@"v0.36.0"

/-- The one consumer program: the upload contract. The compiled loopback peer and the artifact
directory are passed as its arguments. -/
@[default_target]
lean_exe «blob-transfer-leanin-upload-check» where
  root := `UploadContract
  moreLinkArgs := #["-luv", "-lssl", "-lcrypto"]

/-- The upload telemetry contract consumer. -/
lean_exe «blob-transfer-leanin-upload-telemetry-check» where
  root := `UploadTelemetryContract
  moreLinkArgs := #["-luv", "-lssl", "-lcrypto"]
