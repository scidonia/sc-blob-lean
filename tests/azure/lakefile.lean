import Lake
open Lake DSL

/-!
The Azure client public-route contract for `Blob.Azure.Client`.

This directory is its own Lake package, a downstream consumer of the root `blob` library and
the `blob-transport-std` adapter. `ClientContract.lean` imports the Azure client, builds a
fixed-clock client, and drives the blob and container operations across actual TCP loopback to
the scripted loopback peer in `peer.c`.

`SasUrlOpacityProbe.lean` is a separate structural module: an executable target of its own, so a
guard on `SasUrl`'s opacity is compiled and its diagnostic observed independently of the
operation cases. It names no transport.

The package requires the root library for the operations, and `blob-transport-std` for the
runtime that carries them. It names no `http`, `lexpat`, or LeanIn dependency of its own: the
root package's pins are inherited through its manifest.
-/

package «blob-azure-contract» where
  version := v!"0.1.0"
  description := "The Blob.Azure.Client operation contract over Std.Async loopback."
  keywords := #["blob", "azure", "contract"]
  license := "Apache-2.0"
  fixedToolchain := true

/-- The root library: the Azure operations under test, and only its own modules. -/
require blob from "../.."

/-- The `Std.Async` adapter, required as the path package a consumer depends on. -/
require «blob-transport-std» from "../../packages/transport-std"

/-- The operation contract. The compiled peer, a capture directory, and the fixture directory
are passed as arguments. -/
@[default_target]
lean_exe «blob-azure-contract» where
  root := `ClientContract
  moreLinkArgs := #["-lssl", "-lcrypto"]

/-- The List Blobs public-route contract. It drives the facade's one-page listing through the
same loopback peer, with its own fixtures and peer modes. -/
lean_exe «blob-azure-listblobs-contract» where
  root := `ListBlobsContract
  moreLinkArgs := #["-lssl", "-lcrypto"]

/-- The structural opacity probe. Built by name: a satisfied guard leaves no message, and a
guard that does not hold is a compile error reported by `run.sh`. -/
lean_exe «blob-azure-sasurl-probe» where
  root := `SasUrlOpacityProbe
