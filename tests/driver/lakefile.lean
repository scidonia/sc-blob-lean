import Lake
open Lake DSL

/-!
The `Blob.Driver` contract package.

`DriverContract.lean` invokes the public pure decision surface and, for the loopback cases,
carries the request a decision names through the `Std.Async` adapter to the scripted peer in
`peer.c`. The package requires the root library for `Blob.Driver` and the adapter package as a
consumer dependency; it names no `http` or `lexpat` dependency of its own.
-/

package «blob-driver-contract» where
  version := v!"0.1.0"
  description := "The Blob.Driver retry and redirect contract over Std.Async loopback."
  keywords := #["blob", "s3", "driver", "contract"]
  license := "Apache-2.0"
  fixedToolchain := true

/-- The root library: the pure decision surface under test. -/
require blob from "../.."

/-- The `Std.Async` adapter, used only to carry the request a decision names. -/
require «blob-transport-std» from "../../packages/transport-std"

/-- The one consumer program. The compiled peer and a capture directory are passed as
arguments; the executable carries the runtime's TLS libraries itself. -/
@[default_target]
lean_exe «blob-driver-contract» where
  root := `DriverContract
  moreLinkArgs := #["-lssl", "-lcrypto"]
