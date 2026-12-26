import Lake
open Lake DSL

/-!
The `blob` package: a client for S3-compatible object storage, written as values and pure
transformations over `sc-http-lean`'s HTTP exchange types.

The `Blob` library is the default target. It imports `Http` for `Request`/`Response`/`Url`, and
carries the pure request builders, the SigV4 signer, and the transport capability. The transport
adapters live in their own packages; the library itself names no runtime.

The `blob-spike-check` executable is not a default target: it is built and run by name, and a
plain `lake build` compiles the library and its theorems only.
-/

package blob where
  version := v!"0.6.0"
  description := "A blob-storage client for Lean 4 with an S3-compatible core and an Azure Blob backend."
  keywords := #["s3", "blob", "object-storage", "sigv4"]
  license := "Apache-2.0"
  licenseFiles := #["LICENSE", "NOTICE"]
  fixedToolchain := true

/-- The shared HTTP package: the exchange as data, the request renderer, the response codecs,
and the clock-free UTC time spellings. The pin is the `v0.30.0` tag, which carries the
early-response exchange, the one-shot HTTP/2 and TLS post-handshake work, the LeanIn
carrier's typed close and deadline outcomes, opt-in HTTP/2 DATA coalescing
(`Http.Session.StreamOptions.coalesceChunkSize : Option Nat := none`), and the typed HTTP/2
retaining-budget refusal; `lake-manifest.json` records the commit the tag resolves to. -/
require http from git "https://github.com/scidonia/sc-http-lean.git" @ "v0.30.0"

/-- SHA-256, HMAC-SHA256, lowercase hex, and base64. The FFI package supplies SHA-256 through
OpenSSL; HMAC, hex, and base64 are Lean. Its pure sibling is not a dependency. Executables that
link this package add `-lcrypto`. -/
require «sc-crypto-ffi» from git "https://github.com/scidonia/sc-crypto-lean.git" @ "v0.1.0" / "packages/sc-crypto-ffi"

/-- XML 1.0 parsing and writing for untrusted input, used by the S3 response decoders and the
multipart completion writer. Pinned to the `dag/xml-writer` branch commit; the `v0.1.0` tag is
not yet published. Move to the tag when available. -/
require lexpat from git "https://github.com/scidonia/lexpat.git"@"5f9a8fb9b622670c67392866a3089c26f16edf3c"

/-- The blob library. The root module is `Blob`, and the submodule glob adds every module under
`Blob/` as it lands. -/
@[default_target]
lean_lib Blob where
  globs := #[.one `Blob, .submodules `Blob]

/-- The spike check: the primitive vectors, the published SigV4 vectors, and the request-builder
render checks. Built and run by name. -/
lean_exe «blob-spike-check» where
  root := `SpikeCheck
  srcDir := "check"
  moreLinkArgs := #["-lcrypto"]

/-- The published SigV4 IAM vector, linked as an executable because the signer's SHA-256 comes
from OpenSSL. Built and run by name. -/
lean_exe «iam-vector-check» where
  root := `IAMVector
  srcDir := "tests/proof-sigv4"
  moreLinkArgs := #["-lcrypto"]
