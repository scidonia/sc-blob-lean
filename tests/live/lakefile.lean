import Lake
open Lake DSL

/-!
The live provider interop package.

This directory is its own Lake package, a downstream consumer of the root `blob` library and
the `blob-transport-std` adapter. `LiveInterop.lean` drives the same operations the card tests
drive against the scripted peer, but against real GCS (XML/S3), Cloudflare R2, and Azure
Storage endpoints whose credentials arrive through the environment.

The harness is a manual, gated exercise: it is not part of `lake build`, and it never runs in CI.
It prints one PASS or FAIL line per case and exits nonzero on a mismatch. No credential, key, or
signed URL is printed.
-/

package «blob-live-interop» where
  version := v!"0.1.0"
  description := "Live GCS/R2/Azure interop harness for the blob client."
  keywords := #["blob", "s3", "azure", "interop"]
  license := "Apache-2.0"
  fixedToolchain := true

/-- The root library: the S3 and Azure operations under test. -/
require blob from "../.."

/-- The `Std.Async` adapter, required as the path package a consumer depends on. -/
require «blob-transport-std» from "../../packages/transport-std"

@[default_target]
lean_exe «live-interop» where
  root := `LiveInterop
  moreLinkArgs := #["-lssl", "-lcrypto"]
