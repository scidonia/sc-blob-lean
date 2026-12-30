import Lean.Data.Json

/-
  Materialized-manifest pin contract for the transport stack.

  Actor: a repository operator or downstream consumer of the materialized Lake package graph,
  reading the manifests a checkout ships.
  Boundary: the 24 `lake-manifest.json` files in this repository read as structured JSON. No Lake
  resolution, build, network, model, clock, or external service is involved.
  Given: the checkout contains all 24 manifests.
  When: the operator runs `tests/transport/manifest-pins.sh`, which parses each manifest as JSON
  and binds its package objects by `name`.
  Then: each manifest parses as a JSON object carrying a `packages` array; every `http`,
  `«transport-std»`, `«transport-leanin»`, `sc_tls`, and `leanin` package object binds to its
  target `url`, `rev`, and `inputRev`; each `leanin` manifest carries a sibling `«leanin-core»`
  path object (type `path`, inherited, dir `.lake/packages/leanin/leanin-core`); each manifest
  carries its required package objects; and no retired pin revision, inputRev, or raw literal
  remains, after an affirmative control shows the raw-text detector finds all twenty-eight literals in
  a synthetic string carrying them.
  Why: the materialized manifests are the resolution artifact every package and executable in
  the repository builds from; binding each package object's revision fields by name ensures
  every package in this repository resolves the target pins and carries no old pin.
-/

open Lean

namespace ManifestPins

/-- One named package object's expected git revision binding. -/
private structure PinSpec where
  name : String
  url : String
  rev : String
  inputRev : String

private def httpPin : PinSpec :=
  { name := "http",
    url := "https://github.com/scidonia/sc-http-lean.git",
    rev := "fa1034d25435b1f7f0cae1ead1d8fc0f149908b0",
    inputRev := "v0.36.0" }

private def transportStdPin : PinSpec :=
  { name := "«transport-std»",
    url := "https://github.com/scidonia/sc-http-lean.git",
    rev := "fa1034d25435b1f7f0cae1ead1d8fc0f149908b0",
    inputRev := "v0.36.0" }

private def transportLeaninPin : PinSpec :=
  { name := "«transport-leanin»",
    url := "https://github.com/scidonia/sc-http-lean.git",
    rev := "fa1034d25435b1f7f0cae1ead1d8fc0f149908b0",
    inputRev := "v0.36.0" }

private def scTlsPin : PinSpec :=
  { name := "sc_tls",
    url := "https://github.com/scidonia/sc-tls-lean.git",
    rev := "d6496a88f9a08288b9fb418a40144095175deb86",
    inputRev := "v0.9.0" }

private def leaninPin : PinSpec :=
  { name := "leanin",
    url := "https://github.com/scidonia/leanin",
    rev := "02b5feb520ee03e2a33eef7cb38591c84be6e70a",
    inputRev := "v0.36.0" }

private def leaninCoreDir : String := ".lake/packages/leanin/leanin-core"

private def oldRevs : List String :=
  [ "337aec8f443c59efdffd8f7e5a10880b7bb1b4aa",
    "10f532be87525381cd681fff1012ebaab7b8757b",
    "de0adf131e4ee262e2ec9777b2f5fe9084857970",
    "fba6003f499a8cd7fc6deeeb9bb158f2c369b27b",
    "bf55551a257b6e5f16b24fe1b19098efdf725bb9",
    "766d720d0cc55416b634772b192f807265c2e6c2",
    "b3e08795ea06af0ec02ef3d3d0487270b57b829f",
    "49e73fd50da0d53ab2f9dbf07b659b24ef84397d",
    "03b56b41dd8a80ef58566ed564f51e43c2d3ef3d",
    "55ecb905da71ba356c24df17735f8a45f51f22c6",
    "8fd028ee28d00368e40c2fcfad1c31258f4ef099",
    "f461ebf71a2f27a98aa57d7d94a9e51f393d353a",
    "10af664b9d93b25d63bb23b7f5d16472c01a5964",
    "705c54b8b8ded60cf364067d30e15096d7cffcb0",
    "919801f4aae2acb81992d727fce05d5dc84fe33e" ]

private def oldInputRevs : List String :=
  [ "v0.15.1", "v0.9.2", "v0.6.0", "v0.27.0", "v0.28.0", "v0.8.0", "v0.29.0", "v0.34.0",
    "v0.30.0", "v0.33.0", "v0.34.1", "v0.34.2", "v0.35.0" ]

private def oldLiterals : List String := oldRevs ++ oldInputRevs

/-- Every manifest in this repository, with the package objects it must carry. -/
private def repositoryManifests : List (String × List String) :=
  [ ("lake-manifest.json", ["http"]),
    ("packages/transport-std/lake-manifest.json", ["http", "«transport-std»", "sc_tls"]),
    ("packages/transport-leanin/lake-manifest.json",
      ["http", "«transport-leanin»", "sc_tls", "leanin", "«leanin-core»"]),
    ("examples/s3/lake-manifest.json", ["http", "«transport-std»", "sc_tls"]),
    ("examples/azure/lake-manifest.json", ["http", "«transport-std»", "sc_tls"]),
    ("tests/azure-auth/lake-manifest.json", ["http"]),
    ("tests/azure/lake-manifest.json", ["http", "«transport-std»", "sc_tls"]),
    ("tests/driver/lake-manifest.json", ["http", "«transport-std»", "sc_tls"]),
    ("tests/live-leanin/lake-manifest.json",
      ["http", "«transport-leanin»", "sc_tls", "leanin", "«leanin-core»"]),
    ("tests/live/lake-manifest.json", ["http", "«transport-std»", "sc_tls"]),
    ("tests/provider/lake-manifest.json", ["http"]),
    ("tests/s3-list/lake-manifest.json", ["http", "«transport-std»", "sc_tls"]),
    ("tests/s3-multipart/lake-manifest.json", ["http", "«transport-std»", "sc_tls"]),
    ("tests/s3-object/lake-manifest.json", ["http", "«transport-std»", "sc_tls"]),
    ("tests/s3-smoke/lake-manifest.json", ["http", "«transport-std»", "sc_tls"]),
    ("tests/transport/lake-manifest.json",
      ["http", "«transport-std»", "«transport-leanin»", "sc_tls", "leanin", "«leanin-core»"]),
    ("packages/transfer-leanin/lake-manifest.json",
      ["http", "«transport-leanin»", "sc_tls", "leanin", "«leanin-core»"]),
    ("packages/transfer-std/lake-manifest.json", ["http", "«transport-std»", "sc_tls"]),
    ("tests/transfer-std/lake-manifest.json", ["http", "«transport-std»", "sc_tls"]),
    ("tests/transfer-leanin-download/lake-manifest.json",
      ["http", "«transport-leanin»", "sc_tls", "leanin", "«leanin-core»"]),
    ("tests/transfer-leanin-upload/lake-manifest.json",
      ["http", "«transport-leanin»", "sc_tls", "leanin", "«leanin-core»"]),
    ("tests/transport-leanin-pooled/lake-manifest.json",
      ["http", "«transport-leanin»", "sc_tls", "leanin", "«leanin-core»"]),
    ("tests/transport-leanin-async/lake-manifest.json",
      ["http", "«transport-leanin»", "sc_tls", "leanin", "«leanin-core»"]),
    ("tests/benchmark/lake-manifest.json",
      ["http", "«transport-std»", "«transport-leanin»", "sc_tls", "leanin", "«leanin-core»"]) ]

private def fieldRaw? (j : Json) (key : String) : Option Json :=
  match j.getObjVal? key with
  | .ok value => some value
  | .error _ => none

private def fieldStr? (j : Json) (key : String) : Option String :=
  match fieldRaw? j key with
  | some value =>
    match value.getStr? with
    | .ok s => some s
    | .error _ => none
  | none => none

private def fieldBool? (j : Json) (key : String) : Option Bool :=
  match fieldRaw? j key with
  | some value =>
    match value.getBool? with
    | .ok b => some b
    | .error _ => none
  | none => none

private def packageName? (j : Json) : Option String :=
  fieldStr? j "name"

/-- The package objects in one manifest's `packages` array whose `name` field equals `name`. -/
private def packagesNamed (packages : Array Json) (name : String) : List Json :=
  packages.toList.filter fun j => packageName? j == some name

private def showStr? (o : Option String) : String :=
  match o with
  | some s => s
  | none => "<missing>"

private def showBool? (o : Option Bool) : String :=
  match o with
  | some b => toString b
  | none => "<missing>"

private def record (failures : IO.Ref Nat) (ok : Bool) (label : String) (detail : String) : IO Unit := do
  if ok then
    IO.println s!"PASS {label}"
  else
    IO.println s!"FAIL {label}: {detail}"
    failures.modify (· + 1)

/-- A mismatch description when one package object's `url`, `rev`, and `inputRev` differ from
`spec`. -/
private def checkPin (spec : PinSpec) (obj : Json) : Option String :=
  let url := fieldStr? obj "url"
  let rev := fieldStr? obj "rev"
  let inputRev := fieldStr? obj "inputRev"
  if url == some spec.url && rev == some spec.rev && inputRev == some spec.inputRev then
    none
  else
    some
      (s!"observed (url={showStr? url}, rev={showStr? rev}, inputRev={showStr? inputRev}) " ++
        s!"expected (url={spec.url}, rev={spec.rev}, inputRev={spec.inputRev})")

private def checkPresence (failures : IO.Ref Nat) (packages : Array Json) (path : String)
    (required : List String) : IO Unit := do
  let missing := required.filter fun name => (packagesNamed packages name).isEmpty
  if missing.isEmpty then
    record failures true s!"required packages {path}" ""
  else
    record failures false s!"required packages {path}"
      s!"missing {String.intercalate ", " missing}"

/-- Assert every package object named `spec.name` binds to `spec`'s fields. Manifests that
neither carry the name nor require it have no line for it; a required-but-missing entry fails. -/
private def checkPinAssertion (failures : IO.Ref Nat) (spec : PinSpec) (packages : Array Json)
    (path : String) (required : List String) : IO Unit := do
  let objs := packagesNamed packages spec.name
  if objs.isEmpty && !required.contains spec.name then
    return
  match objs with
  | [] =>
    record failures false s!"{spec.name} pin {path}" s!"no package object named {spec.name}"
  | _ =>
    match objs.filterMap (checkPin spec) with
    | [] => record failures true s!"{spec.name} pin {path}" ""
    | bad => record failures false s!"{spec.name} pin {path}" (String.intercalate "; " bad)

/-- A mismatch description when a `«leanin-core»` object does not carry the inherited path
entry. -/
private def checkLeaninCore (obj : Json) : Option String :=
  let ty := fieldStr? obj "type"
  let inherited := fieldBool? obj "inherited"
  let dir := fieldStr? obj "dir"
  if ty == some "path" && inherited == some true && dir == some leaninCoreDir then
    none
  else
    some
      (s!"observed (type={showStr? ty}, inherited={showBool? inherited}, dir={showStr? dir}) " ++
        s!"expected (type=path, inherited=true, dir={leaninCoreDir})")

/-- Assert that a manifest carrying `leanin` also carries a sibling `«leanin-core»` package
object with the inherited path entry in the same `packages` array. -/
private def checkLeaninCoreAssertion (failures : IO.Ref Nat) (packages : Array Json)
    (path : String) (required : List String) : IO Unit := do
  let carriesLeanin := !(packagesNamed packages "leanin").isEmpty
  if !carriesLeanin && !required.contains "«leanin-core»" then
    return
  let cores := packagesNamed packages "«leanin-core»"
  match cores with
  | [] =>
    record failures false s!"leanin-core co-presence {path}"
      "no sibling package object named «leanin-core» in a manifest carrying leanin"
  | _ =>
    match cores.filterMap checkLeaninCore with
    | [] => record failures true s!"leanin-core co-presence {path}" ""
    | bad => record failures false s!"leanin-core co-presence {path}" (String.intercalate "; " bad)

/-- Structured old-pin hits: for every package object, its own `rev` and `inputRev` fields. -/
private def oldPinHits (packages : Array Json) : List String :=
  packages.toList.flatMap fun j =>
    let name := (packageName? j).getD "<unnamed>"
    let revHits :=
      match fieldStr? j "rev" with
      | some r => if oldRevs.contains r then [s!"{name}.rev={r}"] else []
      | none => []
    let inputHits :=
      match fieldStr? j "inputRev" with
      | some r => if oldInputRevs.contains r then [s!"{name}.inputRev={r}"] else []
      | none => []
    revHits ++ inputHits

/-- Raw-text old-literal detector: every old revision and inputRev literal present in `text`. -/
private def oldLiteralsFound (text : String) : List String :=
  oldLiterals.filter fun literal => text.contains literal

def main : IO Unit := do
  let failures ← IO.mkRef (0 : Nat)

  -- Affirmative control: the raw-text detector finds all twenty-eight literals in a synthetic string
  -- carrying them, before it scans the manifests.
  let synthetic := String.intercalate " " oldLiterals
  let controlFound := oldLiteralsFound synthetic
  let controlOk := oldLiterals.all fun literal => controlFound.contains literal
  if controlOk then
    record failures true "old-pin raw-text detector affirmative control" ""
  else
    record failures false "old-pin raw-text detector affirmative control"
      s!"detected {String.intercalate ", " controlFound} of {oldLiterals.length} literals in synthetic string"

  for (path, required) in repositoryManifests do
    let raw ← IO.FS.readFile path
    match Json.parse raw with
    | .error err =>
      record failures false s!"parse {path}" s!"JSON parse failed: {err}"
    | .ok json =>
      match json.getObjVal? "packages" with
      | .error err =>
        record failures false s!"parse {path}" s!"not a JSON object carrying a packages array: {err}"
      | .ok packagesJson =>
        match packagesJson.getArr? with
        | .error err =>
          record failures false s!"parse {path}" s!"packages is not an array: {err}"
        | .ok packages =>
          record failures true s!"parse {path}" ""
          checkPresence failures packages path required
          checkPinAssertion failures httpPin packages path required
          checkPinAssertion failures transportStdPin packages path required
          checkPinAssertion failures transportLeaninPin packages path required
          checkPinAssertion failures scTlsPin packages path required
          checkPinAssertion failures leaninPin packages path required
          checkLeaninCoreAssertion failures packages path required
          -- Old pin absence, structured: every package object's own rev/inputRev fields.
          let structuredHits := oldPinHits packages
          if structuredHits.isEmpty then
            record failures true s!"no old pin rev/inputRev {path}" ""
          else
            record failures false s!"no old pin rev/inputRev {path}"
              s!"found {String.intercalate ", " structuredHits}"
          -- Old pin absence, raw text: the same detector proven by the affirmative control.
          let rawHits := oldLiteralsFound raw
          if rawHits.isEmpty then
            record failures true s!"no old literal in raw text {path}" ""
          else
            record failures false s!"no old literal in raw text {path}"
              s!"found {String.intercalate ", " rawHits}"

  let failedCount ← failures.get
  if failedCount == 0 then
    IO.println "PASS manifest pins: all 24 materialized manifests resolve the transport stack"
  else
    IO.println s!"FAIL manifest pins: {failedCount} assertion(s) failed"
    IO.Process.exit 1

end ManifestPins

def main : IO Unit := ManifestPins.main
