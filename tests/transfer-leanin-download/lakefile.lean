import Lake
open Lake DSL

/-!
The LeanIn download contract suite.

A downstream consumer imports `BlobTransferLeanin.Download` and `BlobTransportLeanin`, builds a
`Pooled` with `Pooled.create` over a caller-owned executor whose carriers the caller starts, and
invokes `Blob.Transfer.Leanin.download pooled env request` from an unpinned task; the pool is
closed with `Pooled.close` before the carriers stop. The executable lives in this consumer package
rather than in the transfer package, so the download route is exercised through the public module
and namespace a dependent consumer uses. Its scripted loopback peer is `peer.c` in this directory.
-/

package «blob-transfer-leanin-download» where
  version := v!"0.1.0"
  description := "The LeanIn download loopback contract."
  keywords := #["blob", "transfer", "leanin", "download"]
  license := "Apache-2.0"
  fixedToolchain := true

/-- The root `blob` library: `DownloadContract.lean` builds the transfer values and the signing
client. -/
require blob from "../.."

/-- The shared HTTP package, pinned by the same `v0.36.0` tag the root `blob` package pins, so the
manifest resolves the pooled pool route from its own pin in a clean tree. -/
require http from git "https://github.com/scidonia/sc-http-lean.git" @ "v0.36.0"

/-- The shared LeanIn adapter, pinned by the same `v0.36.0` tag. Its own `require http from
"../.."` resolves to the `http` package pinned above. -/
require «transport-leanin» from git "https://github.com/scidonia/sc-http-lean.git" @ "v0.36.0" / "packages/transport-leanin"

/-- The LeanIn adapter library supplying `Blob.Transport.Leanin.Pooled`. Its import root is
`BlobTransportLeanin`. -/
require «blob-transport-leanin» from "../../packages/transport-leanin"

/-- The transfer library under test. Its import root is `BlobTransferLeanin`; the download module
is `BlobTransferLeanin.Download`. -/
require «blob-transfer-leanin» from "../../packages/transfer-leanin"

/-- LeanIn is the concurrency runtime the transfer and transport packages carry their effects
over, pinned to the `v0.36.0` release tag; this package declares it directly so its manifest
resolves the inherited `leanin-core` package from its own LeanIn checkout in a clean tree. -/
require leanin from git "https://github.com/scidonia/leanin"@"v0.36.0"

/-- The one consumer program: the download loopback contract. The compiled peer is passed as its
argument. LeanIn links libuv and the adapter links TLS/OpenSSL, so the executable carries those
libraries itself. -/
@[default_target]
lean_exe «blob-transfer-leanin-download-check» where
  root := `DownloadContract
  moreLinkArgs := #["-luv", "-lssl", "-lcrypto"]

/-- The single-download write-count consumer program: runs one download per process at the public
boundary with a fixed destination, printing PASS/FAIL lines and exiting 0 iff zero failures. -/
lean_exe «blob-transfer-leanin-download-write-count» where
  root := `WriteCountContract
  moreLinkArgs := #["-luv", "-lssl", "-lcrypto"]
/-- The transfer telemetry seam and pooled parent/role contract consumer. -/
lean_exe «blob-transfer-leanin-seam-check» where
  root := `SeamContract
  moreLinkArgs := #["-luv", "-lssl", "-lcrypto"]
/-- The download telemetry contract consumer. -/
lean_exe «blob-transfer-leanin-download-telemetry-check» where
  root := `DownloadTelemetryContract
  moreLinkArgs := #["-luv", "-lssl", "-lcrypto"]
