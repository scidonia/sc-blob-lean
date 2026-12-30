/-
# `Blob`

The public barrel. It imports the runtime-agnostic modules and the crypto dependency:

* `ScCrypto` — SHA-256 from OpenSSL (`sc-crypto-ffi`), HMAC-SHA256, lowercase hex, base64.
* `Blob.SigV4` — canonicalization, signing, presigning, and the first kernel-checked invariant.
* `Blob.S3` — endpoints, object and bucket URLs, and the operation request builders.
* `Blob.Transport` — the runtime capability and the signing client.
* `Blob.Client` — the high-level S3 client surface over those operations.
* `Blob.Telemetry` — the runtime-agnostic transfer observation seam.

A transport adapter imports `Blob` and implements `Transport` for its runtime; the library
never imports the adapter.
-/
import ScCrypto
import Blob.SigV4
import Blob.S3
import Blob.Transport
import Blob.Client
import Blob.Telemetry
