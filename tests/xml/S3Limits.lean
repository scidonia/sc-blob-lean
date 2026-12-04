import Blob.S3.Xml

/-
Scenario: an S3 document consumer gets an oversized or over-budget response refused.

Actor: an S3 document consumer calling the public `Blob.S3.Xml` API.
Boundary: `Blob.S3.Xml.parseListBucketResult`, applied to the UTF-8 bytes of one response body.

Given a body one byte above the 8 MiB document bound, a body nested deeper than the parser's
depth budget, a text token longer than its token budget, and a text token whose references exceed
its expansion budget, when the consumer invokes the decoder, then each is refused at the matching
budget: `tooLarge` with the observed size, `limitDepth`, `limitToken`, and `limitEntityExpansion`
— never a decoded listing value. The same run first decodes a small, well-formed body far enough
to reach the schema check, so a refusal helper cannot pass by matching every document.

Why: S3 answers are provider-controlled bytes. A size, depth, token, or expansion budget that is
not enforced before the work is done is not a bound.
-/

/-- `count` repeats of one byte pattern, built by doubling the block. -/
private def repeatUnit (unit : ByteArray) (count : Nat) : ByteArray := Id.run do
  let mut result := ByteArray.empty
  let mut block := unit
  let mut remaining := count
  while remaining > 0 do
    if remaining % 2 == 1 then
      result := result.append block
    remaining := remaining / 2
    if remaining > 0 then
      block := block.append block
  return result

/-- `count` ASCII `a` bytes. -/
private def asciiRun (count : Nat) : ByteArray :=
  ByteArray.mk (Array.replicate count (0x61 : UInt8))

private def refusedCode (result : Except Blob.S3.Xml.Error α) : Option Blob.Xml.ParseCode :=
  match result with
  | .error (.xml (.parse code _ _)) => some code
  | _ => none

private def tooLarge (result : Except Blob.S3.Xml.Error α) : Option (Nat × Nat) :=
  match result with
  | .error (.xml (.tooLarge limit actual)) => some (limit, actual)
  | _ => none

private def reachedSchema (result : Except Blob.S3.Xml.Error α) : Bool :=
  match result with
  | .error (.missingField "IsTruncated") => true
  | _ => false

private def smallDocument : ByteArray :=
  "<ListBucketResult><Key>k</Key></ListBucketResult>".toUTF8

private def overBound : ByteArray :=
  let openingBytes := "<ListBucketResult>".toUTF8
  let padding :=
    ByteArray.mk (Array.replicate (Blob.Xml.maxDocumentBytes + 1 - openingBytes.size) (0x61 : UInt8))
  openingBytes.append padding

private def tooDeep : ByteArray :=
  ("<ListBucketResult>" ++ String.join (List.replicate 300 "<d>") ++
    String.join (List.replicate 300 "</d>") ++ "</ListBucketResult>").toUTF8

private def longToken : ByteArray :=
  let openingBytes := "<ListBucketResult><Key>".toUTF8
  let closingBytes := "</Key></ListBucketResult>".toUTF8
  (openingBytes.append (asciiRun (1024 * 1024 + 1))).append closingBytes

private def expandingToken : ByteArray :=
  let openingBytes := "<ListBucketResult>".toUTF8
  let closingBytes := "</ListBucketResult>".toUTF8
  (openingBytes.append (repeatUnit "&amp;".toUTF8 (1024 * 1024 + 1))).append closingBytes

def main : IO Unit := do
  let limit := Blob.Xml.maxDocumentBytes
  let schemaControl := reachedSchema (Blob.S3.Xml.parseListBucketResult smallDocument)
  let boundResult := tooLarge (Blob.S3.Xml.parseListBucketResult overBound)
  let depthCode := refusedCode (Blob.S3.Xml.parseListBucketResult tooDeep)
  let tokenCode := refusedCode (Blob.S3.Xml.parseListBucketResult longToken)
  let expansionCode := refusedCode (Blob.S3.Xml.parseListBucketResult expandingToken)
  if schemaControl &&
      boundResult == some (limit, limit + 1) &&
      depthCode == some .limitDepth &&
      tokenCode == some .limitToken &&
      expansionCode == some .limitEntityExpansion then
    IO.println
      "PASS S3X10: input, depth, token, and expansion budgets are enforced through the decoder"
  else
    IO.eprintln
      s!"FAIL S3X10: expected control=true, tooLarge=({limit}, {limit + 1}), limitDepth, limitToken, limitEntityExpansion; got control={schemaControl}, tooLarge={repr boundResult}, depth={repr depthCode}, token={repr tokenCode}, expansion={repr expansionCode}"
    IO.Process.exit 1
