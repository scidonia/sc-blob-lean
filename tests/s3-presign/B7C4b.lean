/-
  A downstream Lean module checks which signer names it can reach.

  `Blob.SigV4.signingKey` derives the HMAC chain from the secret, so it is as sensitive as the
  secret itself; only the public `signature` operation may consume it. This module names the key
  and pins the compile-time diagnostic: the guard succeeds only when the name is refused. A
  module that can name the key produces no such diagnostic, and the guard fails.

  The second guard pins a name that must stay public: `Blob.SigV4.signature`. It proves that the
  module compiles and that the refusal above is specific to the private name rather than a broken
  import, a missing module, or another unrelated compile error.

  The expected messages are the whole assertion; a shell test that accepts any compilation
  failure would not distinguish an inaccessible name from an unrelated error.
-/
import Blob.SigV4

/-- error: Unknown identifier `Blob.SigV4.signingKey` -/
#guard_msgs in
#check Blob.SigV4.signingKey

/-- info: Blob.SigV4.signature (credentials : Blob.SigV4.Credentials) (timestamp : Blob.SigV4.Timestamp) (region service canonicalRequestText : String) : String -/
#guard_msgs (whitespace := lax) in
#check Blob.SigV4.signature
