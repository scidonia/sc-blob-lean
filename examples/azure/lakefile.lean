import Lake
open Lake DSL

/-!
The B15 downstream package for the Azure client facade.

`FacadeConformance` imports the public `Blob.Azure.Facade` only and checks at compile time that
every facade operation is definitionally its landed `Blob.Azure.Client` operation with the same
typed result/error surface. `FacadeContract` is the AZF1–AZF11 route contract: one selected case
is built and run by `run-contract.sh`. `Client` is the runnable example: it drives PUT, GET, and
container listing through the facade against a scripted peer bound only to `127.0.0.1`, then
builds the supported service-SAS link without sending or logging it.

This is a consumer package, following the repository's existing example/test package idiom. The
root `blob` library stays pure; only this package requires the Std.Async adapter, and only its
executables link the adapter's TLS libraries.
-/

package «blob-azure-example» where
  version := v!"0.1.0"
  description := "The Azure client facade conformance check, route contract, and loopback example."
  keywords := #["blob", "azure", "client", "example"]
  license := "Apache-2.0"
  fixedToolchain := true

/-- The root library: the Azure facade and the operations it names. -/
require blob from "../.."

/-- The `Std.Async` adapter, required as the path package the example depends on. -/
require «blob-transport-std» from "../../packages/transport-std"

/-- The compile-only conformance check over the public facade. -/
@[default_target]
lean_lib FacadeConformance where
  roots := #[`FacadeConformance]

/-- The AZF1–AZF11 route contract. Built by name so its selected case cannot be masked by the
compile-only conformance target. -/
lean_exe «blob-azure-contract» where
  root := `FacadeContract
  moreLinkArgs := #["-lssl", "-lcrypto"]

/-- The runnable example. The compiled loopback peer, a scratch artifact directory, and the
fixture directory are passed as its arguments. -/
@[default_target]
lean_exe «blob-azure-example» where
  root := `Client
  moreLinkArgs := #["-lssl", "-lcrypto"]
