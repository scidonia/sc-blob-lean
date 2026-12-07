/-
  Azure customer-provided encryption keys (CSEK).

  Azure's blob protocol carries a caller-supplied AES-256 key on a write and the same key on a
  read as three request headers: the base64 text of the decoded key, the base64 text of that
  key's SHA-256 digest, and the algorithm name `AES256`. Azure recomputes the digest from the key
  it receives, so a digest that disagrees with its key is the caller's mistake rather than a
  second input: this module takes the decoded key octets and derives both header values itself.

  Key material is bearer material. The public `CustomerProvidedKey` is a projection of a private
  opaque carrier, so no accessor returns the octets and `Repr` names only the value. `headers`
  is the deliberate wire output.
-/
import Blob.Crypto

namespace Blob.Azure.Csek

/-- The decoded key size Azure's `AES256` algorithm requires. -/
def keyBytes : Nat := 32

/-- The algorithm name an AES-256 customer-provided key sends. -/
def algorithm : String := "AES256"

private structure CustomerProvidedKeyImpl where
  KeyType : Type
  ofBytes : ByteArray → KeyType
  toBytes : KeyType → ByteArray

private opaque csekImpl : CustomerProvidedKeyImpl :=
  { KeyType := ByteArray, ofBytes := id, toBytes := id }

/-- One AES-256 customer-provided encryption key. The decoded octets are private: `ofBytes` is
the only constructor and no public accessor returns them. -/
def CustomerProvidedKey : Type := csekImpl.KeyType

namespace CustomerProvidedKey

/-- Construct the key from its 32 decoded octets. Any other length cannot be AES-256, so it is
refused here rather than sent; the detail names the length and never a key byte. -/
def ofBytes (bytes : ByteArray) : Except String CustomerProvidedKey :=
  if bytes.size == keyBytes then
    .ok (csekImpl.ofBytes bytes)
  else
    .error s!"the customer-provided key is {bytes.size} bytes; AES-256 requires {keyBytes}"

/-- The decoded octets, available only to this module. -/
private def toBytes (key : CustomerProvidedKey) : ByteArray := csekImpl.toBytes key

/-- The three request headers that carry this key: the base64 key text, the base64 text of its
SHA-256 digest, and the algorithm name. The digest is computed from the key octets, so it always
matches the key sent beside it. This is wire output and carries key material. -/
def headers (key : CustomerProvidedKey) : Array (String × String) :=
  let bytes := toBytes key
  #[ ("x-ms-encryption-key", Blob.Crypto.base64 bytes),
     ("x-ms-encryption-key-sha256", Blob.Crypto.base64 (Blob.Crypto.sha256 bytes)),
     ("x-ms-encryption-algorithm", algorithm) ]

end CustomerProvidedKey

/-- No key octet, base64 text, or digest is rendered. -/
instance : Repr CustomerProvidedKey where
  reprPrec _ _ := "CustomerProvidedKey(<redacted>)"

end Blob.Azure.Csek
