import Lake
open Lake DSL

/-!
The transfer benchmark package.

This directory is its own Lake package, a downstream consumer of the root `blob` library, the
two transport adapters, and the two transfer packages. `TransferBenchmark.lean` imports only the
public module roots of those packages, drives one transfer mode and direction per process, and
reports one structured row. `run.sh` starts a loopback S3-compatible server and invokes the
executable through the `rusage.c` wrapper so process CPU time and peak RSS join that row.

The benchmark lives here, not in the root library: the shell script is the route, and the root
package must stay free of runtime imports. The generated `lake-manifest.json` pins the shared
HTTP, LeanIn adapter, and LeanIn sources.
-/

package «blob-transfer-benchmark» where
  version := v!"0.1.0"
  description := "The transfer benchmark harness for the Blob transfer modes."
  keywords := #["blob", "transfer", "benchmark", "loopback"]
  license := "Apache-2.0"
  fixedToolchain := true

/-- The root `blob` library: the shared transfer types, plan, and object routes. -/
require blob from "../.."

/-- The `Std.Async` transport adapter. -/
require «blob-transport-std» from "../../packages/transport-std"

/-- The standalone Std file transfer package. -/
require «blob-transfer-std» from "../../packages/transfer-std"

/-- The pooled LeanIn transport adapter. -/
require «blob-transport-leanin» from "../../packages/transport-leanin"

/-- The LeanIn concurrent file transfer package. -/
require «blob-transfer-leanin» from "../../packages/transfer-leanin"

/-- The shared HTTP package, pinned by the same `v0.28.0` tag the root `blob` package pins. -/
require http from git "https://github.com/scidonia/sc-http-lean.git" @ "v0.28.0"

/-- The shared LeanIn adapter, pinned by the same `v0.28.0` tag. Its own `require http from
"../.."` resolves to the `http` package pinned above. -/
require «transport-leanin» from git "https://github.com/scidonia/sc-http-lean.git" @ "v0.28.0" / "packages/transport-leanin"

/-- LeanIn is the concurrency runtime carrying the LeanIn transport and file effects, pinned to
the `v0.34.0` release tag. This package declares it directly so its manifest resolves the
inherited `leanin-core` package from its own LeanIn checkout in a clean tree. -/
require leanin from git "https://github.com/scidonia/leanin"@"v0.34.0"

/-- The benchmark program. `run.sh` supplies the explicit endpoint, bucket, credential, and size
configuration through environment variables and wraps the process with `rusage.c`. -/
@[default_target]
lean_exe «blob-transfer-benchmark» where
  root := `TransferBenchmark
  moreLinkArgs := #["-luv", "-lssl", "-lcrypto"]
