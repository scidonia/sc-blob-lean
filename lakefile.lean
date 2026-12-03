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
  version := v!"0.1.0"
  description := "An S3-compatible blob-storage client for Lean 4."
  keywords := #["s3", "blob", "object-storage", "sigv4"]
  license := "Apache-2.0"
  licenseFiles := #["LICENSE", "NOTICE"]
  fixedToolchain := true

/-- The shared HTTP package: the exchange as data, the request renderer, and the response
codecs. The pin is the `v0.2.0` tag, the revision that carries `BodySource`/`BodyReader`,
`Http.Session`, and `Http.Session.Pool`; `lake-manifest.json` records the commit the tag
resolves to. -/
require http from git "https://github.com/scidonia/sc-http-lean.git" @ "v0.2.0"

/-- XML 1.0 parsing for untrusted input, used by the S3 response decoders. Pinned to the
release-candidate commit; the `v0.1.0` tag is not yet visible on the public remote, tracked in
`scidonia/lexpat#1`. -/
require lexpat from git "https://github.com/scidonia/lexpat.git"@"4b3c6ed68342e577df441a698a178644a0fdb1d5"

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
