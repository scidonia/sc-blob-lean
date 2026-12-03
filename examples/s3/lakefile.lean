import Lake
open Lake DSL

/-!
The B14 downstream package.

`FacadeConformance` imports the public `Blob` barrel only and checks at compile time that every
`Blob.S3.Client` operation is definitionally its landed operation with the same typed
result/error surface. `Client` is the runnable example: it drives PUT, GET, and LIST through the
facade against a scripted peer bound only to `127.0.0.1`, then renders explicit-instant
presigned GET and PUT links without sending or logging them.

This is a consumer package, following the repository's existing example/test package idiom. The
root `blob` library stays pure; only this package requires the Std.Async adapter, and only its
executable links the adapter's TLS libraries.
-/

package «blob-s3-example» where
  version := v!"0.1.0"
  description := "The S3 client facade conformance check and loopback example."
  keywords := #["blob", "s3", "client", "example"]
  license := "Apache-2.0"
  fixedToolchain := true

/-- The root library: the facade and the operations it names. -/
require blob from "../.."

/-- The `Std.Async` adapter, required as the path package the example depends on. -/
require «blob-transport-std» from "../../packages/transport-std"

/-- The compile-only conformance check over the public facade. -/
@[default_target]
lean_lib FacadeConformance where
  roots := #[`FacadeConformance]

/-- The runnable example. The compiled loopback peer is passed as its only argument. -/
@[default_target]
lean_exe «blob-s3-example» where
  root := `Client
  moreLinkArgs := #["-lssl", "-lcrypto"]
