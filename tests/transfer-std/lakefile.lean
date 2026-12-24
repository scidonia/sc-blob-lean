import Lake
open Lake DSL

/-!
The downstream consumer contract package for the standalone Std file transfer API.

This package sits outside `packages/transfer-std`: it requires the root `blob` package and the two
local Std packages by path, imports their public module roots `BlobTransferStd` and
`BlobTransportStd`, and drives `downloadObjectToFile` and `uploadFileToObject` over loopback TCP
and the local filesystem.
-/

package «blob-transfer-std-contract» where
  version := v!"0.1.0"
  description := "Downstream consumer contract for the standalone Std file transfer API."
  keywords := #["blob", "transfer", "std", "contract"]
  license := "Apache-2.0"
  fixedToolchain := true

/-- The root library: the shared transfer types and object routes. -/
require blob from "../.."

/-- The standalone Std transfer package. -/
require «blob-transfer-std» from "../../packages/transfer-std"

/-- The Std transport adapter. -/
require «blob-transport-std» from "../../packages/transport-std"

/-- The consumer contract executable. -/
@[default_target]
lean_exe «blob-transfer-contract» where
  root := `TransferContract
  moreLinkArgs := #["-lssl", "-lcrypto"]
