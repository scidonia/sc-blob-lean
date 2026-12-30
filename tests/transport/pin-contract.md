# Materialized-manifest pin contract

Every package in this repository builds from its materialized `lake-manifest.json`. The
transport stack pins live in those manifests as package objects: `http` and the adapter
subpackage entries come from `sc-http-lean`, `sc_tls` from `sc-tls-lean`, and `leanin` from
`leanin`, whose inherited `«leanin-core»` path entry is a sibling in the same manifest's
`packages` array.

`ManifestPins.lean` reads the 24 manifests in this repository as structured JSON, binds each package object
by `name` to that object's own `url`, `rev`, and `inputRev` fields, and binds `leanin` to the
sibling `«leanin-core»` object's `type`, `inherited`, and `dir` fields in the same manifest. It
prints one `PASS`/`FAIL` line per assertion and exits nonzero on any mismatch. No Lake
resolution, build, network, model, clock, or external service is involved.

`manifest-pins.sh` resolves the repository root from its own path, changes to it, and runs the
Lean checker with the dev shell's `lean`:

```bash
nix develop path:$PWD -c tests/transport/manifest-pins.sh
```

The 24 manifests under check are the 16 original manifests `lake-manifest.json`,
`packages/transport-std/lake-manifest.json`,
`packages/transport-leanin/lake-manifest.json`, `examples/s3/lake-manifest.json`,
`examples/azure/lake-manifest.json`, `tests/azure-auth/lake-manifest.json`,
`tests/azure/lake-manifest.json`, `tests/driver/lake-manifest.json`,
`tests/live-leanin/lake-manifest.json`, `tests/live/lake-manifest.json`,
`tests/provider/lake-manifest.json`, `tests/s3-list/lake-manifest.json`,
`tests/s3-multipart/lake-manifest.json`, `tests/s3-object/lake-manifest.json`,
`tests/s3-smoke/lake-manifest.json`, and `tests/transport/lake-manifest.json`.

The 8 additional manifests under check are `packages/transfer-leanin/lake-manifest.json`,
`packages/transfer-std/lake-manifest.json`, `tests/transfer-std/lake-manifest.json`,
`tests/transfer-leanin-download/lake-manifest.json`,
`tests/transfer-leanin-upload/lake-manifest.json`,
`tests/transport-leanin-pooled/lake-manifest.json`,
`tests/transport-leanin-async/lake-manifest.json`, and
`tests/benchmark/lake-manifest.json`.

### D1P1 — Materialized manifests resolve the upgraded transport stack (v0.30.0, superseded)

Historical scenario: its v0.30.0 expectations are superseded by `PIN7` below for the current
v0.36.0 pin.

- **Actor:** a repository operator or downstream consumer of the materialized Lake package
  graph, reading the manifests a checkout ships.
- **Boundary:** the 16 `lake-manifest.json` files in this repository read as structured JSON. No Lake
  resolution, build, network, model, clock, or external service is involved.
- **Given:** the checkout contains all 16 manifests listed above.
- **When:** the actor runs `nix develop path:$PWD -c tests/transport/manifest-pins.sh`, which
  parses each manifest as JSON and binds its package objects by `name`.
- **Then:**
  1. Each of the 16 files parses as a JSON object carrying a `packages` array.
  2. For every manifest, the package object named `"http"` is present with
     `url = "https://github.com/scidonia/sc-http-lean.git"`,
     `rev = "03b56b41dd8a80ef58566ed564f51e43c2d3ef3d"`, and `inputRev = "v0.30.0"`.
  3. Every package object named `"«transport-std»"` or `"«transport-leanin»"` in any manifest
     has `url = "https://github.com/scidonia/sc-http-lean.git"`,
     `rev = "03b56b41dd8a80ef58566ed564f51e43c2d3ef3d"`, and `inputRev = "v0.30.0"`.
  4. Every package object named `"sc_tls"` in any manifest has
     `url = "https://github.com/scidonia/sc-tls-lean.git"`,
     `rev = "d6496a88f9a08288b9fb418a40144095175deb86"`, and `inputRev = "v0.9.0"`.
  5. Every package object named `"leanin"` in any manifest has
     `url = "https://github.com/scidonia/leanin"`,
     `rev = "8fd028ee28d00368e40c2fcfad1c31258f4ef099"`, and `inputRev = "v0.34.1"`; the same
     manifest's `packages` array also contains a package object named `"«leanin-core»"` with
     `type = "path"`, `inherited = true`, and `dir = ".lake/packages/leanin/leanin-core"`.
     Co-presence is per manifest: the `leanin` object and the `«leanin-core»` object are
     siblings in that manifest's `packages` array.
  6. Required package-object presence per manifest, so a dropped entry cannot pass vacuously:
     - `lake-manifest.json`: `http`.
     - `packages/transport-std/lake-manifest.json`: `http`, `«transport-std»`, `sc_tls`.
     - `packages/transport-leanin/lake-manifest.json`: `http`, `«transport-leanin»`, `sc_tls`,
       `leanin`, `«leanin-core»`.
     - `examples/s3/lake-manifest.json`, `examples/azure/lake-manifest.json`:
       `http`, `«transport-std»`, `sc_tls`.
     - `tests/azure-auth/lake-manifest.json`, `tests/provider/lake-manifest.json`: `http`.
     - `tests/azure/lake-manifest.json`, `tests/driver/lake-manifest.json`,
       `tests/live/lake-manifest.json`, `tests/s3-list/lake-manifest.json`,
       `tests/s3-multipart/lake-manifest.json`, `tests/s3-object/lake-manifest.json`,
       `tests/s3-smoke/lake-manifest.json`: `http`, `«transport-std»`, `sc_tls`.
     - `tests/live-leanin/lake-manifest.json`: `http`, `«transport-leanin»`, `sc_tls`,
       `leanin`, `«leanin-core»`.
     - `tests/transport/lake-manifest.json`: `http`, `«transport-std»`, `«transport-leanin»`,
       `sc_tls`, `leanin`, `«leanin-core»`.
  7. No retired pin remains: no package object in any manifest has `rev` in
     `{"337aec8f443c59efdffd8f7e5a10880b7bb1b4aa", "10f532be87525381cd681fff1012ebaab7b8757b",
     "de0adf131e4ee262e2ec9777b2f5fe9084857970", "fba6003f499a8cd7fc6deeeb9bb158f2c369b27b",
     "bf55551a257b6e5f16b24fe1b19098efdf725bb9", "766d720d0cc55416b634772b192f807265c2e6c2",
     "b3e08795ea06af0ec02ef3d3d0487270b57b829f", "49e73fd50da0d53ab2f9dbf07b659b24ef84397d"}`
     or `inputRev` in
     `{"v0.15.1", "v0.9.2", "v0.6.0", "v0.27.0", "v0.28.0", "v0.8.0", "v0.29.0", "v0.34.0"}`;
     the same literals are absent from each manifest's raw text, with an affirmative control
     showing the raw-text detector finds all sixteen literals in a synthetic string carrying them
     before scanning the manifests.

Package name (looked up in the parsed `packages` array) binds to that object's own `url`,
`rev`, and `inputRev` fields; `leanin` binds by per-manifest co-presence to the sibling
`«leanin-core»` object's `type`, `inherited`, and `dir` fields. The check does not search for
tokens in concatenated text: each value is read from the named package object, so a
token-preserving near-miss — a target `rev` under the wrong `name`, or a `leanin` entry without
its sibling `«leanin-core»` path entry — fails.

**Why:** the materialized manifests are the resolution artifact every package and executable in
the repository builds from; binding each package object's revision fields by name, and binding
`leanin` to its inherited `«leanin-core»` path entry in the same manifest, ensures every
package resolves the three target pins and carries no old pin.

## Prior slice base observation (manifest coverage, 89d61065102beb3a70e4ee7825627315aae93e1d)
(historical)

This records the earlier manifest-coverage slice's base observation and does not describe the
current v0.36.0 pin expectations, whose base observation is under "v0.36.0 base revision
observation" below.

The scenario invocation boundary `tests/transport/manifest-pins.sh` exists at the pre-slice base
revision `89d61065102beb3a70e4ee7825627315aae93e1d`, so this is changed behavior at an existing
boundary and the reachability is `red`. The base checker reads only the 16 original manifests and
emits no rows for the 7 new manifest paths.

Absence of the transfer and benchmark coverage in the base checker:

```
$ git show 89d61065102beb3a70e4ee7825627315aae93e1d:tests/transport/ManifestPins.lean \
    | grep -n -E 'packages/transfer-leanin|packages/transfer-std|tests/transfer-std|tests/transfer-leanin-download|tests/transfer-leanin-upload|tests/transport-leanin-pooled|tests/benchmark'
exit 1 (no matches)
```

Base inventory: `git show 89d61065102beb3a70e4ee7825627315aae93e1d:tests/transport/ManifestPins.lean
| sed -n '79,98p'` shows `repositoryManifests` has exactly the 16 original entries, ending at
`tests/transport/lake-manifest.json`; base lines 10 and 283 state `all 16` manifests.

Detector-validity control on the same `git show | grep` detector and the same base file:

```
$ git show 89d61065102beb3a70e4ee7825627315aae93e1d:tests/transport/ManifestPins.lean \
    | grep -n -E 'repositoryManifests|all 16'
10:  Given: the checkout contains all 16 manifests.
79:private def repositoryManifests : List (String × List String) :=
244:  for (path, required) in repositoryManifests do
283:    IO.println "PASS manifest pins: all 16 materialized manifests resolve the transport stack"
exit 0
```

Path-existence detector `git cat-file -e` at the base revision: exits 0 for the base checker
`tests/transport/ManifestPins.lean` and entry point `tests/transport/manifest-pins.sh`, and exits
0 for all seven new manifest inputs: `packages/transfer-leanin/lake-manifest.json`,
`packages/transfer-std/lake-manifest.json`, `tests/transfer-std/lake-manifest.json`,
`tests/transfer-leanin-download/lake-manifest.json`,
`tests/transfer-leanin-upload/lake-manifest.json`,
`tests/transport-leanin-pooled/lake-manifest.json`, and
`tests/benchmark/lake-manifest.json`. Both the checker and its new inputs exist at the base.

Equivalent exposure: no alternate checker covers the 7 new manifests in the base tree (the grep
above is empty); the `manifest-pins.sh` boundary exists and checks only the original 16 manifests.
This is changed behavior at an existing boundary, not a `new surface` and not a vacuous pass.

Expected failure against the base: `manifest-pins.sh` exits 0 after parsing the 16 original
manifests and printing `PASS manifest pins: all 16 materialized manifests resolve the transport
stack`; it emits no parse, required-package, pin, co-presence, or old-pin rows for the 7 new
manifest paths, so the D7P1 assertions on those rows and on the 23-manifest final line fail at the
assertion.

### D7P1 — Transfer and benchmark manifests resolve the transport stack (v0.30.0, superseded)

Historical scenario: its v0.30.0 expectations are superseded by `PIN7` below for the current
v0.36.0 pin.

- **Actor:** a repository operator or downstream consumer of the materialized Lake package
  graph, reading the manifests a checkout ships.
- **Boundary:** the 7 additional `lake-manifest.json` files in this repository read as structured
  JSON. No Lake resolution, build, network, model, clock, or external service is involved.
- **Given:** the checkout contains all 23 manifests listed above, including the 7 additional
  transfer and benchmark manifests.
- **When:** the actor runs `nix develop path:$PWD -c tests/transport/manifest-pins.sh`, which
  parses each manifest as JSON and binds its package objects by `name`.
- **Then:**
  1. The process exits 0, and the original 16 manifests still emit all their D1P1 parse,
     required-package, pin, `leanin` / `«leanin-core»` co-presence, and old-pin rows unchanged.
  2. Each of the 7 additional files parses as a JSON object carrying a `packages` array, emitting
     `PASS parse <path>`.
  3. Each of the 7 additional manifests emits `PASS required packages <path>` only when it carries
     its required package objects:
     - `packages/transfer-leanin/lake-manifest.json`: `http`, `«transport-leanin»`, `sc_tls`,
       `leanin`, `«leanin-core»`.
     - `packages/transfer-std/lake-manifest.json`, `tests/transfer-std/lake-manifest.json`:
       `http`, `«transport-std»`, `sc_tls`.
     - `tests/transfer-leanin-download/lake-manifest.json`,
       `tests/transfer-leanin-upload/lake-manifest.json`, and
       `tests/transport-leanin-pooled/lake-manifest.json`: `http`, `«transport-leanin»`, `sc_tls`,
       `leanin`, `«leanin-core»`.
     - `tests/benchmark/lake-manifest.json`: `http`, `«transport-std»`, `«transport-leanin»`,
       `sc_tls`, `leanin`, `«leanin-core»`.
  4. Each of the 7 additional manifests emits a `PASS <name> pin <path>` row for every package
     object present and required in it, binding that object's own `url`, `rev`, and `inputRev`
     fields:
     - `http` and every present `«transport-std»` or `«transport-leanin»` object:
       `url = "https://github.com/scidonia/sc-http-lean.git"`,
       `rev = "03b56b41dd8a80ef58566ed564f51e43c2d3ef3d"`, and `inputRev = "v0.30.0"`.
     - `sc_tls`: `url = "https://github.com/scidonia/sc-tls-lean.git"`,
       `rev = "d6496a88f9a08288b9fb418a40144095175deb86"`, and `inputRev = "v0.9.0"`.
     - `leanin`: `url = "https://github.com/scidonia/leanin"`,
       `rev = "8fd028ee28d00368e40c2fcfad1c31258f4ef099"`, and `inputRev = "v0.34.1"`.
  5. Every additional manifest carrying `leanin` also emits
     `PASS leanin-core co-presence <path>`, binding the sibling `«leanin-core»` package object in
     the same `packages` array to `type = "path"`, `inherited = true`, and
     `dir = ".lake/packages/leanin/leanin-core"`.
  6. Each of the 7 additional manifests emits `PASS no old pin rev/inputRev <path>` (no package
     object's own `rev` or `inputRev` is in the old sets
     `{"337aec8f443c59efdffd8f7e5a10880b7bb1b4aa", "10f532be87525381cd681fff1012ebaab7b8757b",
     "de0adf131e4ee262e2ec9777b2f5fe9084857970", "fba6003f499a8cd7fc6deeeb9bb158f2c369b27b",
     "bf55551a257b6e5f16b24fe1b19098efdf725bb9", "766d720d0cc55416b634772b192f807265c2e6c2",
     "b3e08795ea06af0ec02ef3d3d0487270b57b829f", "49e73fd50da0d53ab2f9dbf07b659b24ef84397d"}`
     and `{"v0.15.1", "v0.9.2", "v0.6.0", "v0.27.0", "v0.28.0", "v0.8.0", "v0.29.0", "v0.34.0"}`)
     and
     `PASS no old literal in raw text <path>` (no old literal in the raw manifest text, using the
     affirmative-control-protected raw-text detector).
  7. The final line is
     `PASS manifest pins: all 23 materialized manifests resolve the transport stack`.

Package name (looked up in the parsed `packages` array) binds to that object's own `url`, `rev`,
and `inputRev` fields; `leanin` binds by per-manifest co-presence to the sibling `«leanin-core»`
object's `type`, `inherited`, and `dir` fields. The check reads each value from the named package
object rather than searching for tokens in concatenated text, so a token-preserving near-miss
fails.

- **Why:** the transfer and benchmark packages and suites build from materialized manifests that
  must resolve the same transport stack pins and carry no old pin as the original 16, while the
  original manifests' assertions remain intact.
- **Reachability:** `red` at base revision
  `b11120f4ce7c23dff3613b3a6c5d1170b33409a9`; base observation under "v0.30.0 base revision
  observation" (historical; the current expectations are under "v0.36.0 base revision
  observation" and `PIN7` below). Historical: the earlier v0.29.0 pin expectations were `red` at base
  `253f60b263b577b33ca3b541f73bec3eed98014f` under "v0.29.0 base revision observation
  (historical)"; the v0.28.0 pin expectations were `red` at the E1 base
  `a85e1442a0b81c3c36ad81db4f75f07c27a51eaa` under "E1 base revision observation (historical)",
  and the manifest-coverage addition was `red` at
  `89d61065102beb3a70e4ee7825627315aae93e1d` under "Prior slice base observation
  (manifest coverage, 89d61065102beb3a70e4ee7825627315aae93e1d)" (historical).

## E1 base revision observation (historical)

The scenario invocation boundary `tests/transport/manifest-pins.sh` exists at the E1 base
revision `a85e1442a0b81c3c36ad81db4f75f07c27a51eaa`, and its 23 manifest inputs exist there. The
behavior expected of it changed: the base manifests resolve `http`, `«transport-std»`, and
`«transport-leanin»` to `rev = fba6003f499a8cd7fc6deeeb9bb158f2c369b27b`, `inputRev = v0.27.0`,
which are old-pin values under the v0.28.0 contract. Running the drafted updated checker against
an isolated copy of the base tree therefore fails its own pin assertions and its old-pin
assertions. This is changed behavior at an existing boundary, not `new surface`, not
`boundary-hang`, and not vacuous; the reachability is `red`.

Expected failure at base: exit status nonzero; per-manifest `FAIL` rows for `http pin`,
`«transport-std» pin`, and/or `«transport-leanin» pin` reporting observed
`(url=..., rev=fba6003f..., inputRev=v0.27.0)` expected `(..., rev=bf55551a..., inputRev=v0.28.0)`,
plus `FAIL no old pin rev/inputRev` and `FAIL no old literal in raw text` rows reporting
`fba6003f...` / `v0.27.0`, and `FAIL manifest pins: ... assertion(s) failed`; the
affirmative-control row passes.

The reconstruction took the drafted `tests/transport/ManifestPins.lean` with unchanged
`tests/transport/manifest-pins.sh` into an isolated throwaway copy extracted from
`a85e1442a0b81c3c36ad81db4f75f07c27a51eaa` and ran the checker through the dev shell:

```bash
nix develop path:$PWD -c bash -c 'tmp=$(mktemp -d); git archive a85e1442a0b81c3c36ad81db4f75f07c27a51eaa | tar -x -C "$tmp"; cp tests/transport/ManifestPins.lean "$tmp/tests/transport/ManifestPins.lean"; (cd "$tmp" && lean --run tests/transport/ManifestPins.lean); s=$?; rm -rf "$tmp"; exit $s'
```

### PIN1 — Materialized manifests resolve the upgraded transport stack (v0.28.0, superseded)

This prior scenario records the v0.28.0 pin expectations and their base observation; the current
expectations are under "v0.36.0 base revision observation" and `PIN7` below.

- **Actor:** a repository operator or downstream consumer of the materialized Lake package
  graph, reading the manifests a checkout ships.
- **Boundary:** the 23 `lake-manifest.json` files in this repository read as structured JSON by
  `tests/transport/manifest-pins.sh` (`lean --run tests/transport/ManifestPins.lean`). No Lake
  resolution, build, network, model, clock, or external service is involved.
- **Observable outcome:** the command exits 0; each of the 23 manifests parses as a JSON object
  with a `packages` array; every required package object is present; every package object named
  `http`, `«transport-std»`, or `«transport-leanin»` binds
  `rev = bf55551a257b6e5f16b24fe1b19098efdf725bb9` and `inputRev = v0.28.0` with the
  sc-http-lean URL; every `sc_tls` object binds
  `rev = 766d720d0cc55416b634772b192f807265c2e6c2`, `inputRev = v0.8.0`; every `leanin` object
  binds `rev = 49e73fd50da0d53ab2f9dbf07b659b24ef84397d`, `inputRev = v0.34.0` and has the
  sibling `«leanin-core»` path object; no manifest contains the old revisions
  `337aec8f443c59efdffd8f7e5a10880b7bb1b4aa`, `10f532be87525381cd681fff1012ebaab7b8757b`,
  `de0adf131e4ee262e2ec9777b2f5fe9084857970`, `fba6003f499a8cd7fc6deeeb9bb158f2c369b27b` or
  old inputRevs `v0.15.1`, `v0.9.2`, `v0.6.0`, `v0.27.0` in any package object or raw text
  (with an affirmative control showing the detector finds all eight literals in a synthetic
  string); the final line is
  `PASS manifest pins: all 23 materialized manifests resolve the transport stack`.
- **Reachability:** `red` at base revision `a85e1442a0b81c3c36ad81db4f75f07c27a51eaa`.
- **Base observation:** the boundary exists at the base
  (`tests/transport/manifest-pins.sh` and `ManifestPins.lean` exist there), and the base
  manifests resolve `http`/`«transport-std»`/`«transport-leanin»` to
  `rev = fba6003f499a8cd7fc6deeeb9bb158f2c369b27b`, `inputRev = v0.27.0`. Running the drafted
  updated checker against the extracted base tree therefore fails its own pin assertions and
  its old-pin assertions. This is changed behavior at an existing boundary, not `new surface`,
  not `boundary-hang`, and not vacuous.
- **Expected failure at base:** exit status nonzero; per-manifest `FAIL` rows for `http pin`,
  `«transport-std» pin`, and/or `«transport-leanin» pin` reporting observed
  `(url=..., rev=fba6003f..., inputRev=v0.27.0)` expected
  `(..., rev=bf55551a..., inputRev=v0.28.0)`, plus `FAIL no old pin rev/inputRev` and
  `FAIL no old literal in raw text` rows reporting `fba6003f...` / `v0.27.0`, and
  `FAIL manifest pins: ... assertion(s) failed`; the affirmative-control row passes.
- **Mock shape:** none; pure file/JSON/Lean check with no external system. The synthetic string
  is the detector's affirmative control, not a mock of an external system.
- **Paths:** `tests/transport/manifest-pins.sh` (unchanged),
  `tests/transport/ManifestPins.lean`, `tests/transport/pin-contract.md`; reader pin paragraph
  in `tests/transfer-leanin-download/Download.contract.md` lines 17–21.
- **Focused commands:**
  - Red reconstruction (isolated temp copy of base):
    `nix develop path:$PWD -c bash -c 'tmp=$(mktemp -d); git archive a85e1442a0b81c3c36ad81db4f75f07c27a51eaa | tar -x -C "$tmp"; cp tests/transport/ManifestPins.lean "$tmp/tests/transport/ManifestPins.lean"; (cd "$tmp" && lean --run tests/transport/ManifestPins.lean); s=$?; rm -rf "$tmp"; exit $s'`
  - Green on worktree: `nix develop path:$PWD -c tests/transport/manifest-pins.sh`
- **Why:** the materialized manifests are the resolution artifact every package and executable
  in the repository builds from; binding each package object's revision fields by name ensures
  every package resolves the v0.28.0 transport stack pins and carries no old pin, including the
  retired v0.27.0 revision.

## v0.29.0 base revision observation (historical)

The scenario invocation boundary `tests/transport/manifest-pins.sh` exists at the base revision
`253f60b263b577b33ca3b541f73bec3eed98014f`, and its 23 manifest inputs exist there. The base
manifests resolve `http`, `«transport-std»`, and `«transport-leanin»` to
`rev = bf55551a257b6e5f16b24fe1b19098efdf725bb9`, `inputRev = v0.28.0`, and `sc_tls` to
`rev = 766d720d0cc55416b634772b192f807265c2e6c2`, `inputRev = v0.8.0`, which are retired-pin
values under the v0.29.0 contract. Running the updated checker against an isolated copy of the
base tree therefore fails its own pin assertions and its old-pin assertions. This is changed
behavior at an existing boundary, not `new surface`, not `boundary-hang`, and not vacuous; the
reachability is `red`.

Expected failure at base: exit status nonzero; per-manifest `FAIL` rows for `http pin`,
`«transport-std» pin`, and/or `«transport-leanin» pin` reporting observed
`(url=..., rev=bf55551a..., inputRev=v0.28.0)` expected
`(..., rev=b3e08795..., inputRev=v0.29.0)`; `FAIL sc_tls pin` rows reporting observed
`(url=..., rev=766d720d..., inputRev=v0.8.0)` expected `(..., rev=d6496a88..., inputRev=v0.9.0)`;
`FAIL no old pin rev/inputRev` rows naming the retired `bf55551a...`, `766d720d...`, `v0.28.0`,
and `v0.8.0` hits; `FAIL no old literal in raw text` rows naming the retired literals; the
affirmative-control row passes; and the final line reports assertion failures rather than the
all-23 PASS line.

The reconstruction takes the updated `tests/transport/ManifestPins.lean` with unchanged
`tests/transport/manifest-pins.sh` into an isolated throwaway copy extracted from the base
revision and runs the checker through its dev shell:

```bash
nix develop path:$PWD -c bash -c 'tmp=$(mktemp -d); git archive 253f60b263b577b33ca3b541f73bec3eed98014f | tar -x -C "$tmp"; cp tests/transport/ManifestPins.lean "$tmp/tests/transport/ManifestPins.lean"; (cd "$tmp" && lean --run tests/transport/ManifestPins.lean); s=$?; rm -rf "$tmp"; exit $s'
```

### PIN2 — Materialized manifests resolve the upgraded transport stack (v0.29.0, superseded)

This prior scenario records the v0.29.0 pin expectations and their base observation; the current
expectations are under "v0.36.0 base revision observation" and `PIN7` below.

- **Actor:** a repository operator or downstream consumer of the materialized Lake package
  graph, reading the 23 manifests a checkout ships.
- **Boundary:** the 23 `lake-manifest.json` files in this repository, read as structured JSON by
  `tests/transport/manifest-pins.sh` (`lean --run tests/transport/ManifestPins.lean`). No Lake
  resolution, build, network, model, clock, or external service is involved.
- **Given:** the checkout contains all 23 manifests listed above.
- **When:** the actor runs `nix develop path:$PWD -c tests/transport/manifest-pins.sh`, which
  parses each manifest as JSON and binds its package objects by `name`.
- **Then:** the command exits 0; each of the 23 manifests parses as a JSON object with a
  `packages` array; every required package object is present per manifest; every package object
  whose own `name` is `http`, `«transport-std»`, or `«transport-leanin»` binds
  `url = "https://github.com/scidonia/sc-http-lean.git"`,
  `rev = "b3e08795ea06af0ec02ef3d3d0487270b57b829f"`, and `inputRev = "v0.29.0"`; every package
  object named `sc_tls` binds `url = "https://github.com/scidonia/sc-tls-lean.git"`,
  `rev = "d6496a88f9a08288b9fb418a40144095175deb86"`, and `inputRev = "v0.9.0"`; every package
  object named `leanin` binds `url = "https://github.com/scidonia/leanin"`,
  `rev = "49e73fd50da0d53ab2f9dbf07b659b24ef84397d"`, `inputRev = "v0.34.0"`, and has the
  sibling `«leanin-core»` object in the same `packages` array with `type = "path"`,
  `inherited = true`, `dir = ".lake/packages/leanin/leanin-core"`; each package object's own
  `rev` and `inputRev` are absent from the retired rev set
  `{"337aec8f443c59efdffd8f7e5a10880b7bb1b4aa", "10f532be87525381cd681fff1012ebaab7b8757b",
  "de0adf131e4ee262e2ec9777b2f5fe9084857970", "fba6003f499a8cd7fc6deeeb9bb158f2c369b27b",
  "bf55551a257b6e5f16b24fe1b19098efdf725bb9", "766d720d0cc55416b634772b192f807265c2e6c2"}`
  and the retired inputRev set
  `{"v0.15.1", "v0.9.2", "v0.6.0", "v0.27.0", "v0.28.0", "v0.8.0"}`; no manifest's raw text
  contains any of those 12 literals, with the affirmative control showing the raw-text detector
  finds all 12 literals in a synthetic string carrying them before scanning the manifests; the
  final line is
  `PASS manifest pins: all 23 materialized manifests resolve the transport stack`. Each value is
  read from the named package object, so a token-preserving near-miss under another name fails.
- **Reachability:** `red` at `253f60b263b577b33ca3b541f73bec3eed98014f`.
- **Base observation:** the boundary exists at the base (`tests/transport/manifest-pins.sh` and
  `tests/transport/ManifestPins.lean` exist, all 23 manifests exist), and the base manifests
  carry the retired pins: `http`, `«transport-std»`, and `«transport-leanin»` objects bind
  `rev = "bf55551a257b6e5f16b24fe1b19098efdf725bb9"`, `inputRev = "v0.28.0"`, and `sc_tls`
  objects bind `rev = "766d720d0cc55416b634772b192f807265c2e6c2"`, `inputRev = "v0.8.0"`. The
  updated checker copied into an isolated base archive therefore fails its own pin assertions
  and its own old-pin assertions. This is changed behavior at an existing boundary, not
  `new surface`, not `boundary-hang`, and not vacuous.
- **Expected failure at base:** nonzero exit; per-manifest `FAIL http pin <path>`,
  `FAIL «transport-std» pin <path>`, and/or `FAIL «transport-leanin» pin <path>` rows reporting
  observed `(url=https://github.com/scidonia/sc-http-lean.git, rev=bf55551a..., inputRev=v0.28.0)`
  expected `(..., rev=b3e08795..., inputRev=v0.29.0)`; `FAIL sc_tls pin <path>` rows reporting
  observed `(url=https://github.com/scidonia/sc-tls-lean.git, rev=766d720d..., inputRev=v0.8.0)`
  expected `(..., rev=d6496a88..., inputRev=v0.9.0)`; `FAIL no old pin rev/inputRev <path>` rows
  naming the observed retired `bf55551a...`, `766d720d...`, `v0.28.0`, and `v0.8.0` hits;
  `FAIL no old literal in raw text <path>` rows naming the retired literals; the
  affirmative-control row passes; and the final line reports assertion failures rather than the
  all-23 PASS line.
- **Mock shape:** none; pure file/JSON/Lean check with no external system. The synthetic string is
  the raw-text detector's affirmative control, not a mock of an external system.
- **Paths:** `tests/transport/ManifestPins.lean`, `tests/transport/pin-contract.md`,
  `tests/transport/manifest-pins.sh` (unchanged invocation).
- **Focused command:** `nix develop path:$PWD -c tests/transport/manifest-pins.sh`.
- **Why:** the materialized manifests are the resolution artifact every package and executable
  in the repository builds from; binding each package object's revision fields by name ensures
  every package resolves the v0.29.0 transport stack and sc_tls v0.9.0 pins and carries no
  retired pin.

## v0.30.0 base revision observation (historical)

The scenario invocation boundary `tests/transport/manifest-pins.sh` exists at the base revision
`b11120f4ce7c23dff3613b3a6c5d1170b33409a9`, and its 23 manifest inputs exist there. The base
manifests carry the retired pins: `http`, `«transport-std»`, and `«transport-leanin»` bind
`rev = b3e08795ea06af0ec02ef3d3d0487270b57b829f`, `inputRev = v0.29.0`; `sc_tls` binds
`rev = d6496a88f9a08288b9fb418a40144095175deb86`, `inputRev = v0.9.0`; and `leanin` binds
`rev = 49e73fd50da0d53ab2f9dbf07b659b24ef84397d`, `inputRev = v0.34.0`. Running the updated
checker against an isolated copy of the base tree therefore fails its own pin assertions and its
old-pin assertions. This is changed behavior at an existing boundary, not `new surface`, not
`boundary-hang`, and not vacuous; the reachability is `red`.

Expected failure at base: nonzero exit; per-manifest `FAIL http pin`, `FAIL «transport-std»
pin`, and `FAIL «transport-leanin» pin` rows showing observed `rev=b3e08795...`,
`inputRev=v0.29.0` expected `rev=03b56b41...`, `inputRev=v0.30.0`; `FAIL leanin pin` rows
showing `rev=49e73fd5...`, `inputRev=v0.34.0` expected `rev=8fd028ee...`, `inputRev=v0.34.1`;
`FAIL no old pin rev/inputRev` and `FAIL no old literal in raw text` rows naming the retired
`b3e08795...`, `49e73fd5...`, `v0.29.0`, `v0.34.0` hits; the affirmative-control row passes; and
the final line reports assertion failures rather than the all-23 PASS line.

The reconstruction takes the updated `tests/transport/ManifestPins.lean` with unchanged
`tests/transport/manifest-pins.sh` into an isolated throwaway copy extracted from the base
revision and runs the checker through its dev shell:

```bash
nix develop path:$PWD -c bash -c 'tmp=$(mktemp -d); git archive b11120f4ce7c23dff3613b3a6c5d1170b33409a9 | tar -x -C "$tmp"; cp tests/transport/ManifestPins.lean "$tmp/tests/transport/ManifestPins.lean"; (cd "$tmp" && lean --run tests/transport/ManifestPins.lean); s=$?; rm -rf "$tmp"; exit $s'
```

### PIN3 — Materialized manifests resolve the upgraded transport stack (v0.30.0, superseded)

This prior scenario records the v0.30.0 pin expectations and their base observation; the current
expectations are under "v0.36.0 base revision observation" and `PIN7` below.

- **Actor:** a repository operator or downstream consumer of the materialized Lake package
  graph, reading the 23 manifests a checkout ships.
- **Boundary:** `tests/transport/manifest-pins.sh`, which runs
  `lean --run tests/transport/ManifestPins.lean` over the 23 manifests as structured JSON. No
  Lake resolution, build, network, model, clock, or external service is involved.
- **Given:** the checkout contains all 23 manifests listed above.
- **When:** the actor runs `nix develop path:$PWD -c tests/transport/manifest-pins.sh`, which
  parses each manifest as JSON and binds its package objects by `name`.
- **Then:**
  1. The command exits 0, and each of the 23 manifests parses as a JSON object carrying a
     `packages` array.
  2. Each manifest carries its required package objects (same per-manifest table as above; a
     dropped entry fails).
  3. Every package object whose own `name` is `http`, `«transport-std»`, or
     `«transport-leanin»` binds `url = "https://github.com/scidonia/sc-http-lean.git"`,
     `rev = "03b56b41dd8a80ef58566ed564f51e43c2d3ef3d"`, `inputRev = "v0.30.0"`.
  4. Every `sc_tls` object binds `url = "https://github.com/scidonia/sc-tls-lean.git"`,
     `rev = "d6496a88f9a08288b9fb418a40144095175deb86"`, `inputRev = "v0.9.0"`.
  5. Every `leanin` object binds `url = "https://github.com/scidonia/leanin"`,
     `rev = "8fd028ee28d00368e40c2fcfad1c31258f4ef099"`, `inputRev = "v0.34.1"` and has the
     sibling `«leanin-core»` object in the same `packages` array with `type = "path"`,
     `inherited = true`, `dir = ".lake/packages/leanin/leanin-core"`.
  6. No package object's own `rev` is in the retired rev set
     `{"337aec8f443c59efdffd8f7e5a10880b7bb1b4aa", "10f532be87525381cd681fff1012ebaab7b8757b",
     "de0adf131e4ee262e2ec9777b2f5fe9084857970", "fba6003f499a8cd7fc6deeeb9bb158f2c369b27b",
     "bf55551a257b6e5f16b24fe1b19098efdf725bb9", "766d720d0cc55416b634772b192f807265c2e6c2",
     "b3e08795ea06af0ec02ef3d3d0487270b57b829f", "49e73fd50da0d53ab2f9dbf07b659b24ef84397d"}`
     and no `inputRev` is in
     `{"v0.15.1", "v0.9.2", "v0.6.0", "v0.27.0", "v0.28.0", "v0.8.0", "v0.29.0", "v0.34.0"}`;
     neither set of sixteen literals appears in any manifest's raw text, with the affirmative
     control showing the raw-text detector finds all sixteen literals in a synthetic string
     carrying them before scanning the manifests.
  7. The final line is
     `PASS manifest pins: all 23 materialized manifests resolve the transport stack`.
  Values bind to the named package object's own fields (not token search in concatenated text),
  so a token-preserving near-miss under another name or a `leanin` object without its sibling
  fails.
- **Reachability:** `red` at base revision
  `b11120f4ce7c23dff3613b3a6c5d1170b33409a9`.
- **Base observation:** the boundary (`tests/transport/manifest-pins.sh` and
  `tests/transport/ManifestPins.lean`) and all 23 manifest inputs exist at the base. The base
  manifests carry the retired pins: `http`/`«transport-std»`/`«transport-leanin»` at
  `rev = b3e08795...`, `inputRev = v0.29.0`; `sc_tls` at `rev = d6496a88...`,
  `inputRev = v0.9.0`; `leanin` at `rev = 49e73fd5...`, `inputRev = v0.34.0`. The updated checker
  copied into an isolated archive of the base therefore fails its own pin assertions and old-pin
  assertions. Changed behavior at an existing boundary, not `new surface`, not `boundary-hang`,
  not vacuous.
- **Expected failure at base:** nonzero exit; per-manifest `FAIL http pin`, `FAIL
  «transport-std» pin`, `FAIL «transport-leanin» pin` rows showing observed `rev=b3e08795...`,
  `inputRev=v0.29.0` expected `rev=03b56b41...`, `inputRev=v0.30.0`; `FAIL leanin pin` rows
  showing `rev=49e73fd5...`, `inputRev=v0.34.0` expected `rev=8fd028ee...`, `inputRev=v0.34.1`;
  `FAIL no old pin rev/inputRev` and `FAIL no old literal in raw text` rows naming the retired
  `b3e08795...`, `49e73fd5...`, `v0.29.0`, `v0.34.0` hits; the affirmative-control row passes;
  and the final line reports assertion failures.
- **Mock shape:** none; pure file/JSON/Lean check, no external system. The synthetic string is
  the raw-text detector's affirmative control.
- **Paths:** `tests/transport/ManifestPins.lean`, `tests/transport/pin-contract.md`
  (`manifest-pins.sh` unchanged).
- **Focused command:** `nix develop path:$PWD -c tests/transport/manifest-pins.sh`.
- **Why:** the materialized manifests are the resolution artifact every package and executable
  in the repository builds from; binding each package object's revision fields by name ensures
  every package resolves the v0.30.0 transport stack, LeanIn v0.34.1, and sc_tls v0.9.0 pins and
  carries no retired pin.

## v0.33.0 base revision observation (historical)

The scenario invocation boundary `tests/transport/manifest-pins.sh` exists at the base revision
`97ebbb2f5b8ce168a3804d681e7afeed14f3b9f3`, and its 23 manifest inputs exist there. The base
manifests bind `http`, `«transport-std»`, and `«transport-leanin»` to
`rev = 03b56b41dd8a80ef58566ed564f51e43c2d3ef3d`, `inputRev = v0.30.0`; `sc_tls` to
`rev = d6496a88f9a08288b9fb418a40144095175deb86`, `inputRev = v0.9.0`; and `leanin` to
`rev = 8fd028ee28d00368e40c2fcfad1c31258f4ef099`, `inputRev = v0.34.1`. Running the updated
checker against an isolated copy of the base tree therefore fails its own pin assertions and its
old-pin assertions. This is changed behavior at an existing boundary, not `new surface`, not
`boundary-hang`, and not vacuous; the reachability is `red`.

Expected failure at base: nonzero exit; per-manifest `FAIL http pin <path>`,
`FAIL «transport-std» pin <path>`, and/or `FAIL «transport-leanin» pin <path>` rows reporting
observed
`(url=https://github.com/scidonia/sc-http-lean.git, rev=03b56b41dd8a80ef58566ed564f51e43c2d3ef3d, inputRev=v0.30.0)`
expected
`(url=https://github.com/scidonia/sc-http-lean.git, rev=55ecb905da71ba356c24df17735f8a45f51f22c6, inputRev=v0.33.0)`;
`FAIL no old pin rev/inputRev <path>` rows naming the retired `03b56b41...` and `v0.30.0` hits;
`FAIL no old literal in raw text <path>` rows naming the retired literals; the affirmative-control
row passes (all eighteen literals found in the synthetic string); and the final line
`FAIL manifest pins: <N> assertion(s) failed` rather than the all-23 PASS line.

The reconstruction takes the updated `tests/transport/ManifestPins.lean` with unchanged
`tests/transport/manifest-pins.sh` into an isolated throwaway copy extracted from the base
revision and runs the checker through its dev shell:

```bash
nix develop path:$PWD -c bash -c 'tmp=$(mktemp -d); git archive 97ebbb2f5b8ce168a3804d681e7afeed14f3b9f3 | tar -x -C "$tmp"; cp tests/transport/ManifestPins.lean "$tmp/tests/transport/ManifestPins.lean"; (cd "$tmp" && lean --run tests/transport/ManifestPins.lean); s=$?; rm -rf "$tmp"; exit $s'
```

### PIN4 — Materialized manifests resolve the upgraded transport stack (v0.33.0, superseded)

Historical scenario: its v0.33.0 expectations are superseded by `PIN7` below for the current
v0.36.0 pin.

- **Actor:** a repository operator or downstream consumer of the materialized Lake package
  graph, reading the manifests a checkout ships.
- **Boundary:** `tests/transport/manifest-pins.sh`, which runs
  `lean --run tests/transport/ManifestPins.lean` over the 23 `lake-manifest.json` files read as
  structured JSON. No Lake resolution, build, network, model, clock, or external service is
  involved.
- **Given:** the checkout contains all 23 manifests listed above.
- **When:** the actor runs `nix develop path:$PWD -c tests/transport/manifest-pins.sh`, which
  parses each manifest as JSON and binds its package objects by `name`.
- **Then:**
  1. The command exits 0, and each of the 23 manifests parses as a JSON object carrying a
     `packages` array.
  2. Each manifest carries its required package objects (same per-manifest table as before; a
     dropped entry fails).
  3. Every package object whose own `name` is `http`, `«transport-std»`, or
     `«transport-leanin»` binds `url = "https://github.com/scidonia/sc-http-lean.git"`,
     `rev = "55ecb905da71ba356c24df17735f8a45f51f22c6"`, `inputRev = "v0.33.0"`. The relation
     is bound by package name: each operand is read from that named package object's own `url`,
     `rev`, and `inputRev` fields in the same manifest, never by searching concatenated text.
  4. Every `sc_tls` object binds `url = "https://github.com/scidonia/sc-tls-lean.git"`,
     `rev = "d6496a88f9a08288b9fb418a40144095175deb86"`, `inputRev = "v0.9.0"`.
  5. Every `leanin` object binds `url = "https://github.com/scidonia/leanin"`,
     `rev = "8fd028ee28d00368e40c2fcfad1c31258f4ef099"`, `inputRev = "v0.34.1"` and has the
     sibling `«leanin-core»` object in the same `packages` array with `type = "path"`,
     `inherited = true`, `dir = ".lake/packages/leanin/leanin-core"`.
  6. No package object's own `rev` is in the retired rev set of 9 literals —
     `{"337aec8f443c59efdffd8f7e5a10880b7bb1b4aa",
     "10f532be87525381cd681fff1012ebaab7b8757b",
     "de0adf131e4ee262e2ec9777b2f5fe9084857970",
     "fba6003f499a8cd7fc6deeeb9bb158f2c369b27b",
     "bf55551a257b6e5f16b24fe1b19098efdf725bb9",
     "766d720d0cc55416b634772b192f807265c2e6c2",
     "b3e08795ea06af0ec02ef3d3d0487270b57b829f",
     "49e73fd50da0d53ab2f9dbf07b659b24ef84397d",
     "03b56b41dd8a80ef58566ed564f51e43c2d3ef3d"}` — and no `inputRev` is in the retired
     inputRev set of 9 literals —
     `{"v0.15.1", "v0.9.2", "v0.6.0", "v0.27.0", "v0.28.0", "v0.8.0", "v0.29.0", "v0.34.0",
     "v0.30.0"}`; neither set of eighteen literals appears in any manifest's raw text, with
     the affirmative control showing the raw-text detector finds all eighteen literals in a
     synthetic string carrying them before scanning the manifests.
  7. The final line is
     `PASS manifest pins: all 23 materialized manifests resolve the transport stack`.
  Values bind to the named package object's own fields (not token search in concatenated text),
  so a token-preserving near-miss under another name or a `leanin` object without its sibling
  fails.
- **Reachability:** `red` at base revision `97ebbb2f5b8ce168a3804d681e7afeed14f3b9f3`.
- **Base observation:** the boundary (`tests/transport/manifest-pins.sh` and
  `tests/transport/ManifestPins.lean`) and all 23 manifest inputs exist at the base. The base
  manifests bind `http`, `«transport-std»`, and `«transport-leanin»` to
  `rev = 03b56b41dd8a80ef58566ed564f51e43c2d3ef3d`, `inputRev = v0.30.0`; `sc_tls` to
  `rev = d6496a88f9a08288b9fb418a40144095175deb86`, `inputRev = v0.9.0`; `leanin` to
  `rev = 8fd028ee28d00368e40c2fcfad1c31258f4ef099`, `inputRev = v0.34.1`. The updated
  `ManifestPins.lean` (v0.33.0 expectations and 03b56b41…/v0.30.0 in the retired sets) copied
  into an isolated `git archive 97ebbb2f…` copy therefore fails its own pin assertions and its
  own old-pin assertions. This is changed behavior at an existing boundary, not `new surface`,
  not `boundary-hang`, and not vacuous.
- **Expected failure at base (isolated reconstruction):** nonzero exit; per-manifest
  `FAIL http pin <path>`, `FAIL «transport-std» pin <path>`, and/or
  `FAIL «transport-leanin» pin <path>` rows reporting observed
  `(url=https://github.com/scidonia/sc-http-lean.git, rev=03b56b41dd8a80ef58566ed564f51e43c2d3ef3d, inputRev=v0.30.0)`
  expected
  `(url=https://github.com/scidonia/sc-http-lean.git, rev=55ecb905da71ba356c24df17735f8a45f51f22c6, inputRev=v0.33.0)`;
  `FAIL no old pin rev/inputRev <path>` rows naming the retired `03b56b41…` and `v0.30.0` hits;
  `FAIL no old literal in raw text <path>` rows naming the retired literals; the
  affirmative-control row `PASS old-pin raw-text detector affirmative control` (all eighteen
  literals found in the synthetic string); and the final line
  `FAIL manifest pins: <N> assertion(s) failed` instead of the all-23 PASS line.
- **Mock shape:** none; pure file/JSON/Lean check with no external system. The synthetic string
  is the raw-text detector's affirmative control, not a mock of an external system.
- **Paths:** `tests/transport/ManifestPins.lean`, `tests/transport/pin-contract.md`,
  `tests/transport/manifest-pins.sh` (unchanged invocation); reader pin paragraph in
  `tests/transfer-leanin-download/Download.contract.md` lines 22–28.
- **Focused command:** `nix develop path:$PWD -c tests/transport/manifest-pins.sh`.
- **Why:** the materialized manifests are the resolution artifact every package and executable
  in the repository builds from; binding each package object's revision fields by name ensures
  every package resolves the v0.33.0 transport stack, LeanIn v0.34.1, and sc_tls v0.9.0 pins and
  carries no retired pin, including the newly retired v0.30.0 revision.

## v0.34.1 base revision observation

The scenario invocation boundary `tests/transport/manifest-pins.sh` exists at the base revision
`c8cb24c21524a0861dec9588604cfada52f1f0ab`, and all 24 manifest inputs exist there (the async
manifest was added with L1 and is tracked at `c8cb24c`). The base checker reads only 23 manifests
and lacks the async entries; the base manifests bind `http`, `«transport-std»`, and
`«transport-leanin»` to `rev = 55ecb905da71ba356c24df17735f8a45f51f22c6`, `inputRev = v0.33.0`;
`sc_tls` to `rev = d6496a88f9a08288b9fb418a40144095175deb86`, `inputRev = v0.9.0`; and `leanin`
to `rev = 8fd028ee28d00368e40c2fcfad1c31258f4ef099`, `inputRev = v0.34.1`. In addition,
`tests/transport-leanin-async/lake-manifest.json` carries `http` and `«transport-leanin»` at
`rev = 03b56b41dd8a80ef58566ed564f51e43c2d3ef3d`, `inputRev = v0.30.0`, and `leanin` at
`8fd028ee…`/`v0.34.1`. Running the updated checker against an isolated copy of the base tree
therefore fails its own pin assertions and its old-pin assertions. This is changed behavior at an
existing boundary, not `new surface`, not `boundary-hang`, and not vacuous; the reachability is
`red`.

Expected failure at base: nonzero exit; per-manifest `FAIL http pin <path>`,
`FAIL «transport-std» pin <path>`, and/or `FAIL «transport-leanin» pin <path>` rows reporting
observed `(url=..., rev=55ecb905..., inputRev=v0.33.0)` expected
`(url=https://github.com/scidonia/sc-http-lean.git, rev=f461ebf71a2f27a98aa57d7d94a9e51f393d353a, inputRev=v0.34.1)`
(and async rows showing observed `03b56b41...`/`v0.30.0`); `FAIL leanin pin <path>` rows reporting
observed `(url=..., rev=8fd028ee..., inputRev=v0.34.1)` expected
`(url=https://github.com/scidonia/leanin, rev=10af664b9d93b25d63bb23b7f5d16472c01a5964, inputRev=v0.34.2)`;
`FAIL no old pin rev/inputRev <path>` rows naming the retired `55ecb905...`, `8fd028ee...`, and
`v0.33.0` hits plus existing async `03b56b41...`/`v0.30.0` (a base `leanin` inputRev `v0.34.1`
is not in the global retired inputRev set; it is reported by `FAIL leanin pin` above and by
retired rev `8fd028ee...`); `FAIL no old literal in raw text <path>` rows naming retired
literals; the affirmative-control row passes (all 21 literals); and the final line reports
`FAIL manifest pins: <N> assertion(s) failed` rather than the all-24 PASS line.

The reconstruction takes the updated `tests/transport/ManifestPins.lean` with unchanged
`tests/transport/manifest-pins.sh` into an isolated throwaway copy extracted from the base
revision and runs the checker through its dev shell:

```bash
nix develop path:$PWD -c bash -c 'tmp=$(mktemp -d); git archive c8cb24c21524a0861dec9588604cfada52f1f0ab | tar -x -C "$tmp"; cp tests/transport/ManifestPins.lean "$tmp/tests/transport/ManifestPins.lean"; (cd "$tmp" && lean --run tests/transport/ManifestPins.lean); s=$?; rm -rf "$tmp"; exit $s'
```

### PIN5 — Materialized manifests resolve the upgraded transport stack (v0.34.1, historical)

Historical scenario: its v0.34.1 expectations are superseded by `PIN7` below for the current
v0.36.0 pin.

- **Actor:** a repository operator or downstream consumer of the materialized Lake package
  graph, reading the manifests a checkout ships.
- **Boundary:** `tests/transport/manifest-pins.sh`, which runs
  `lean --run tests/transport/ManifestPins.lean` over the 24 `lake-manifest.json` files read as
  structured JSON. No Lake resolution, build, network, model, clock, or external service is
  involved.
- **Given:** the checkout contains all 24 manifests listed above, including
  `tests/transport-leanin-async/lake-manifest.json`.
- **When:** the actor runs `nix develop path:$PWD -c tests/transport/manifest-pins.sh`, which
  parses each manifest as JSON and binds its package objects by `name`.
- **Then:**
  1. The process exits 0; each of the 24 manifests parses as a JSON object carrying a `packages`
     array; each manifest carries its required package objects per the inventory table above
     (notably `tests/transport-leanin-async/lake-manifest.json`: `http`, `«transport-leanin»`,
     `sc_tls`, `leanin`, `«leanin-core»`).
  2. Every package object whose own `name` is `http`, `«transport-std»`, or `«transport-leanin»`
     binds `url = "https://github.com/scidonia/sc-http-lean.git"`,
     `rev = "f461ebf71a2f27a98aa57d7d94a9e51f393d353a"`, `inputRev = "v0.34.1"`.
  3. Every `sc_tls` object binds `url = "https://github.com/scidonia/sc-tls-lean.git"`,
     `rev = "d6496a88f9a08288b9fb418a40144095175deb86"`, `inputRev = "v0.9.0"`.
  4. Every `leanin` object binds `url = "https://github.com/scidonia/leanin"`,
     `rev = "10af664b9d93b25d63bb23b7f5d16472c01a5964"`, `inputRev = "v0.34.2"`, and its sibling
     `«leanin-core»` object in the same `packages` array binds `type = "path"`, `inherited = true`,
     and `dir = ".lake/packages/leanin/leanin-core"`.
  5. No package object's own `rev` is in the retired rev set of 11 literals — the existing 9
     plus `55ecb905da71ba356c24df17735f8a45f51f22c6` and
     `8fd028ee28d00368e40c2fcfad1c31258f4ef099` — and no `inputRev` is in the retired inputRev
     set of 10 literals — the existing 9 plus `v0.33.0` (`v0.34.1` is excluded from the global
     retired inputRev and raw-text literal sets because it is the required new sc-http-lean
     `inputRev`; a `leanin` object still at `v0.34.1` fails assertion 4, which expects `v0.34.2`,
     and assertion 5 via retired rev `8fd028ee…`). Neither set of 21 literals appears in any
     manifest's raw text, after an affirmative control shows the raw-text detector finds all 21
     literals in a synthetic string carrying them.
  6. The final line is
     `PASS manifest pins: all 24 materialized manifests resolve the transport stack`.
  Each relational value is read from the named package object's own field in the same manifest (a
  token-preserving near-miss under another name, or a `leanin` without its sibling, fails). A
  dropped required entry fails its presence row.
- **Reachability:** `red` at base revision `c8cb24c21524a0861dec9588604cfada52f1f0ab`.
- **Base observation:** the boundary (`tests/transport/manifest-pins.sh` and
  `tests/transport/ManifestPins.lean`) and all 24 manifest inputs exist at the base (see
  "v0.34.1 base revision observation" above). The base checker reads only 23 manifests and lacks
  the async entries; the base manifests carry the superseded pins: `http`/`«transport-std»`/
  `«transport-leanin»` at `rev = 55ecb905…`, `inputRev = v0.33.0`; `sc_tls` at `rev = d6496a88…`,
  `inputRev = v0.9.0`; `leanin` at `rev = 8fd028ee…`, `inputRev = v0.34.1`;
  `tests/transport-leanin-async/lake-manifest.json` additionally carries `http` and
  `«transport-leanin»` at `rev = 03b56b41…`, `inputRev = v0.30.0`, and `leanin` at
  `8fd028ee…`/`v0.34.1`. Running the updated `ManifestPins.lean` copied into an isolated
  `git archive c8cb24c…` copy therefore fails its own pin assertions and its old-pin assertions.
  Changed behavior at an existing boundary, not `new surface`, not `boundary-hang`, not vacuous.
- **Expected failure at base (isolated reconstruction):** nonzero exit; per-manifest `FAIL http
  pin <path>`, `FAIL «transport-std» pin <path>`, and/or `FAIL «transport-leanin» pin <path>`
  rows reporting observed `(rev=55ecb905…, inputRev=v0.33.0)` expected
  `(rev=f461ebf7…, inputRev=v0.34.1)` (and async rows showing observed `03b56b41…`/`v0.30.0`);
  `FAIL leanin pin <path>` rows reporting observed `(rev=8fd028ee…, inputRev=v0.34.1)` expected
  `(rev=10af664b…, inputRev=v0.34.2)`; `FAIL no old pin rev/inputRev <path>` rows naming the
  retired `55ecb905…`, `8fd028ee…`, `v0.33.0` hits plus existing async `03b56b41…`/`v0.30.0`;
  `FAIL no old literal in raw text <path>` rows naming retired literals; the affirmative-control
  row passes (all 21 literals); and the final line reports
  `FAIL manifest pins: <N> assertion(s) failed` rather than the all-24 PASS line.
- **Mock shape:** none; pure file/JSON/Lean check with no external system. The synthetic string
  is the raw-text detector's affirmative control, not a mock of an external system.
- **Paths:** `tests/transport/ManifestPins.lean`, `tests/transport/pin-contract.md`,
  `tests/transport/manifest-pins.sh` (unchanged invocation and bytes); reader pin paragraph in
  `tests/transfer-leanin-download/Download.contract.md` lines 22–27 at base.
- **Focused commands:**
  - Red reconstruction (isolated copy of base `c8cb24c` with updated checker):
    `nix develop path:$PWD -c bash -c 'tmp=$(mktemp -d); git archive c8cb24c21524a0861dec9588604cfada52f1f0ab | tar -x -C "$tmp"; cp tests/transport/ManifestPins.lean "$tmp/tests/transport/ManifestPins.lean"; (cd "$tmp" && lean --run tests/transport/ManifestPins.lean); s=$?; rm -rf "$tmp"; exit $s'`
  - Green on worktree: `nix develop path:$PWD -c tests/transport/manifest-pins.sh`
- **Why:** the materialized manifests are the resolution artifact every package and executable
  in the repository builds from; binding each package object's revision fields by name ensures
  every package resolves the v0.34.1 transport stack, LeanIn v0.34.2, and sc_tls v0.9.0 pins and
  carries no retired pin, including the newly retired v0.33.0 revision and LeanIn v0.34.1.

## v0.34.2 base revision observation

The scenario invocation boundary `tests/transport/manifest-pins.sh` exists at the base revision
`7a619e72da07ceef0848b399d279fef72956eb4e`, and all 24 manifest inputs exist there (the async
manifest is tracked). The base manifests carry the superseded pins: `http`, `«transport-std»`, and
`«transport-leanin»` at `rev = f461ebf71a2f27a98aa57d7d94a9e51f393d353a`, `inputRev = v0.34.1`;
`sc_tls` at `rev = d6496a88f9a08288b9fb418a40144095175deb86`, `inputRev = v0.9.0`; and `leanin`
at `rev = 10af664b9d93b25d63bb23b7f5d16472c01a5964`, `inputRev = v0.34.2`. Running the updated
checker against an isolated copy of the base tree therefore fails its own pin assertions and its
old-pin assertions. This is changed behavior at an existing boundary, not `new surface`, not
`boundary-hang`, and not vacuous; the reachability is `red`.

Expected failure at base: nonzero exit; per-manifest `FAIL http pin <path>`,
`FAIL «transport-std» pin <path>`, and/or `FAIL «transport-leanin» pin <path>` rows reporting
observed `(url=..., rev=f461ebf7..., inputRev=v0.34.1)` expected
`(url=https://github.com/scidonia/sc-http-lean.git, rev=705c54b8b8ded60cf364067d30e15096d7cffcb0, inputRev=v0.34.2)`;
`FAIL leanin pin <path>` rows reporting observed `(url=..., rev=10af664b..., inputRev=v0.34.2)`
expected
`(url=https://github.com/scidonia/leanin, rev=919801f4aae2acb81992d727fce05d5dc84fe33e, inputRev=v0.35.0)`;
`FAIL no old pin rev/inputRev <path>` rows naming the retired `f461ebf7...`, `10af664b...`, and
`v0.34.1` hits; `FAIL no old literal in raw text <path>` rows naming retired literals; the
affirmative-control row passes (all 24 literals); and the final line reports
`FAIL manifest pins: <N> assertion(s) failed` rather than the all-24 PASS line.

The reconstruction takes the updated `tests/transport/ManifestPins.lean` with unchanged
`tests/transport/manifest-pins.sh` into an isolated throwaway copy extracted from the base
revision and runs the checker through its dev shell:

```bash
nix develop path:$PWD -c bash -c 'tmp=$(mktemp -d); git archive 7a619e72da07ceef0848b399d279fef72956eb4e | tar -x -C "$tmp"; cp tests/transport/ManifestPins.lean "$tmp/tests/transport/ManifestPins.lean"; (cd "$tmp" && lean --run tests/transport/ManifestPins.lean); s=$?; rm -rf "$tmp"; exit $s'
```

### PIN6 — Materialized manifests resolve the upgraded transport stack (v0.34.2, historical)

Historical scenario: its v0.34.2 expectations are superseded by `PIN7` below for the current
v0.36.0 pin.

- **Actor:** a repository operator or downstream consumer of the materialized Lake package
  graph, reading the manifests a checkout ships.
- **Boundary:** `tests/transport/manifest-pins.sh`, which runs
  `lean --run tests/transport/ManifestPins.lean` over the 24 `lake-manifest.json` files read as
  structured JSON. No Lake resolution, build, network, model, clock, or external service is
  involved.
- **Given:** the checkout contains all 24 manifests listed above, including
  `tests/transport-leanin-async/lake-manifest.json`.
- **When:** the actor runs `nix develop path:$PWD -c tests/transport/manifest-pins.sh`, which
  parses each manifest as JSON and binds its package objects by `name`.
- **Then:**
  1. The process exits 0; each of the 24 manifests parses as a JSON object carrying a `packages`
     array; each manifest carries its required package objects per the inventory table above
     (notably `tests/transport-leanin-async/lake-manifest.json`: `http`, `«transport-leanin»`,
     `sc_tls`, `leanin`, `«leanin-core»`).
  2. Every package object whose own `name` is `http`, `«transport-std»`, or `«transport-leanin»`
     binds `url = "https://github.com/scidonia/sc-http-lean.git"`,
     `rev = "705c54b8b8ded60cf364067d30e15096d7cffcb0"`, `inputRev = "v0.34.2"`.
  3. Every `sc_tls` object binds `url = "https://github.com/scidonia/sc-tls-lean.git"`,
     `rev = "d6496a88f9a08288b9fb418a40144095175deb86"`, `inputRev = "v0.9.0"`.
  4. Every `leanin` object binds `url = "https://github.com/scidonia/leanin"`,
     `rev = "919801f4aae2acb81992d727fce05d5dc84fe33e"`, `inputRev = "v0.35.0"`, and its sibling
     `«leanin-core»` object in the same `packages` array binds `type = "path"`, `inherited = true`,
     and `dir = ".lake/packages/leanin/leanin-core"`.
  5. No package object's own `rev` is in the retired rev set of 13 literals — the existing 11
     plus `f461ebf71a2f27a98aa57d7d94a9e51f393d353a` and
     `10af664b9d93b25d63bb23b7f5d16472c01a5964` — and no `inputRev` is in the retired inputRev
     set of 11 literals — the existing 10 plus `v0.34.1` (`v0.34.2` is excluded from the global
     retired inputRev and raw-text literal sets because it is the required new sc-http-lean
     `inputRev`; a `leanin` object still at `v0.34.2` fails assertion 4, which expects `v0.35.0`,
     and assertion 5 via retired rev `10af664b…`; `v0.34.1` is no longer a required inputRev
     anywhere, so its retirement conflicts with no required pin). Neither set of 24 literals
     appears in any manifest's raw text, after an affirmative control shows the raw-text detector
     finds all 24 literals in a synthetic string carrying them.
  6. The final line is
     `PASS manifest pins: all 24 materialized manifests resolve the transport stack`.
  Each relational value is read from the named package object's own field in the same manifest (a
  token-preserving near-miss under another name, or a `leanin` without its sibling, fails). A
  dropped required entry fails its presence row.
- **Reachability:** `red` at base revision `7a619e72da07ceef0848b399d279fef72956eb4e`.
- **Base observation:** the boundary (`tests/transport/manifest-pins.sh` and
  `tests/transport/ManifestPins.lean`) and all 24 manifest inputs exist at the base (see
  "v0.34.2 base revision observation" above). The base manifests carry the superseded pins:
  `http`/`«transport-std»`/`«transport-leanin»` at `rev = f461ebf7…`, `inputRev = v0.34.1`;
  `sc_tls` at `rev = d6496a88…`, `inputRev = v0.9.0`; `leanin` at `rev = 10af664b…`,
  `inputRev = v0.34.2`. Running the updated `ManifestPins.lean` copied into an isolated
  `git archive 7a619e7…` copy therefore fails its own pin assertions and its old-pin assertions.
  Changed behavior at an existing boundary, not `new surface`, not `boundary-hang`, not vacuous.
- **Expected failure at base (isolated reconstruction):** nonzero exit; per-manifest `FAIL http
  pin <path>`, `FAIL «transport-std» pin <path>`, and/or `FAIL «transport-leanin» pin <path>`
  rows reporting observed `(rev=f461ebf7…, inputRev=v0.34.1)` expected
  `(rev=705c54b8…, inputRev=v0.34.2)`; `FAIL leanin pin <path>` rows reporting observed
  `(rev=10af664b…, inputRev=v0.34.2)` expected `(rev=919801f4…, inputRev=v0.35.0)`; `FAIL no old
  pin rev/inputRev <path>` rows naming the retired `f461ebf7…`, `10af664b…`, `v0.34.1` hits;
  `FAIL no old literal in raw text <path>` rows naming retired literals; the affirmative-control
  row passes (all 24 literals); and the final line reports
  `FAIL manifest pins: <N> assertion(s) failed` rather than the all-24 PASS line.
- **Mock shape:** none; pure file/JSON/Lean check with no external system. The synthetic string
  is the raw-text detector's affirmative control, not a mock of an external system.
- **Paths:** `tests/transport/ManifestPins.lean`, `tests/transport/pin-contract.md`,
  `tests/transport/manifest-pins.sh` (unchanged invocation and bytes); reader pin paragraph in
  `tests/transfer-leanin-download/Download.contract.md` lines 22–27 at base.
- **Focused commands:**
  - Red reconstruction (isolated copy of base `7a619e7` with updated checker):
    `nix develop path:$PWD -c bash -c 'tmp=$(mktemp -d); git archive 7a619e72da07ceef0848b399d279fef72956eb4e | tar -x -C "$tmp"; cp tests/transport/ManifestPins.lean "$tmp/tests/transport/ManifestPins.lean"; (cd "$tmp" && lean --run tests/transport/ManifestPins.lean); s=$?; rm -rf "$tmp"; exit $s'`
  - Green on worktree: `nix develop path:$PWD -c tests/transport/manifest-pins.sh`
- **Why:** the materialized manifests are the resolution artifact every package and executable
  in the repository builds from; binding each package object's revision fields by name ensures
  every package resolves the v0.34.2 transport stack, LeanIn v0.35.0, and sc_tls v0.9.0 pins and
  carries no retired pin, including the newly retired v0.34.1 revision and LeanIn v0.34.2.

## v0.36.0 base revision observation

The scenario invocation boundary `tests/transport/manifest-pins.sh` exists at the base revision
`829ecd30512b331826ef48471e506fa0616c7f8f`, and all 24 manifest inputs exist there. The base
checker carries the v0.34.2 expectations (`http`, `«transport-std»`, and `«transport-leanin»` at
`rev = 705c54b8b8ded60cf364067d30e15096d7cffcb0`, `inputRev = v0.34.2`; `leanin` at
`rev = 919801f4aae2acb81992d727fce05d5dc84fe33e`, `inputRev = v0.35.0`; `sc_tls` at
`rev = d6496a88f9a08288b9fb418a40144095175deb86`, `inputRev = v0.9.0`), and the base manifests
carry those old pins. Running the updated `ManifestPins.lean` copied into an isolated
`git archive 829ecd…` copy therefore fails its own pin assertions and its own old-pin assertions.
This is changed behavior at an existing boundary, not `new surface`, not `boundary-hang`, and not
vacuous; the reachability is `red`.

Expected failure at base: nonzero exit; per-manifest `FAIL http pin <path>`, `FAIL «transport-std»
pin <path>`, and/or `FAIL «transport-leanin» pin <path>` rows reporting observed
`(rev=705c54b8…, inputRev=v0.34.2)` expected `(rev=fa1034d2…, inputRev=v0.36.0)`; `FAIL leanin pin
<path>` rows reporting observed `(rev=919801f4…, inputRev=v0.35.0)` expected
`(rev=02b5feb5…, inputRev=v0.36.0)`; `FAIL no old pin rev/inputRev <path>` rows naming the retired
`705c54b8…`, `919801f4…`, `v0.34.2`, `v0.35.0` hits; `FAIL no old literal in raw text <path>` rows
naming those literals; the affirmative-control row passes (all 28 literals); and the final line is
`FAIL manifest pins: <N> assertion(s) failed` instead of the all-24 PASS line.

The reconstruction takes the updated `tests/transport/ManifestPins.lean` with unchanged
`tests/transport/manifest-pins.sh` into an isolated throwaway copy extracted from the base
revision and runs the checker through its dev shell:

```bash
nix develop path:$PWD -c bash -c 'tmp=$(mktemp -d); git archive 829ecd30512b331826ef48471e506fa0616c7f8f | tar -x -C "$tmp"; cp tests/transport/ManifestPins.lean "$tmp/tests/transport/ManifestPins.lean"; (cd "$tmp" && lean --run tests/transport/ManifestPins.lean); s=$?; rm -rf "$tmp"; exit $s'
```

### PIN7 — Materialized manifests resolve the upgraded transport stack (v0.36.0)

- **Actor:** a repository operator or downstream consumer of the materialized Lake package
  graph, reading the manifests a checkout ships.
- **Boundary:** `tests/transport/manifest-pins.sh`, which runs
  `lean --run tests/transport/ManifestPins.lean` over all 24 `lake-manifest.json` files as
  structured JSON. No Lake resolution, build, network, model, clock, or external service is
  involved.
- **Given:** the checkout contains all 24 manifests listed above, including
  `tests/transport-leanin-async/lake-manifest.json` and
  `tests/transport-leanin-pooled/lake-manifest.json`.
- **When:** the actor runs `nix develop path:$PWD -c tests/transport/manifest-pins.sh`, which
  parses each manifest as JSON and binds its package objects by `name`.
- **Then:**
  1. The command exits 0, and each of the 24 manifests parses as a JSON object carrying a
     `packages` array.
  2. Each manifest carries its required package objects per the inventory table above; a dropped
     entry fails its presence row.
  3. Every package object whose own `name` is `http`, `«transport-std»`, or `«transport-leanin»`
     binds `url = "https://github.com/scidonia/sc-http-lean.git"`,
     `rev = "fa1034d25435b1f7f0cae1ead1d8fc0f149908b0"`, `inputRev = "v0.36.0"`.
  4. Every `sc_tls` object binds `url = "https://github.com/scidonia/sc-tls-lean.git"`,
     `rev = "d6496a88f9a08288b9fb418a40144095175deb86"`, `inputRev = "v0.9.0"`.
  5. Every `leanin` object binds `url = "https://github.com/scidonia/leanin"`,
     `rev = "02b5feb520ee03e2a33eef7cb38591c84be6e70a"`, `inputRev = "v0.36.0"`, and has the
     sibling `«leanin-core»` object in the same `packages` array with `type = "path"`,
     `inherited = true`, `dir = ".lake/packages/leanin/leanin-core"`.
  6. No package object's own `rev` is in the retired rev set of 15 literals — the existing 13
     plus `705c54b8b8ded60cf364067d30e15096d7cffcb0` and
     `919801f4aae2acb81992d727fce05d5dc84fe33e` — and no `inputRev` is in the retired inputRev
     set of 13 literals — the existing 11 plus `v0.34.2` and `v0.35.0`. Neither set of 28
     literals appears in any manifest's raw text, after an affirmative control shows the
     raw-text detector finds all 28 literals in a synthetic string carrying them. Neither
     `v0.36.0` nor the new revs is in the retired sets.
  7. The final line is
     `PASS manifest pins: all 24 materialized manifests resolve the transport stack`.
  Each relational value is read from the named package object's own field in the same manifest (a
  token-preserving near-miss under another name, or a `leanin` without its sibling, fails).
- **Reachability:** `red` at base revision `829ecd30512b331826ef48471e506fa0616c7f8f`.
- **Base observation:** the boundary (`tests/transport/manifest-pins.sh` and
  `tests/transport/ManifestPins.lean`) and all 24 manifest inputs exist at the base (see
  "v0.36.0 base revision observation" above). The base checker carries the v0.34.2 expectations
  (`http`/`«transport-std»`/`«transport-leanin»` at `rev = 705c54b8…`, `inputRev = v0.34.2`;
  `sc_tls` at `rev = d6496a88…`, `inputRev = v0.9.0`; `leanin` at `rev = 919801f4…`,
  `inputRev = v0.35.0`), and the base manifests carry those old pins. Running the updated
  `ManifestPins.lean` copied into an isolated `git archive 829ecd…` copy therefore fails its own
  pin assertions and its old-pin assertions. Changed behavior at an existing boundary, not
  `new surface`, not `boundary-hang`, not vacuous.
- **Expected failure at base (isolated reconstruction):** nonzero exit; per-manifest `FAIL http
  pin <path>`, `FAIL «transport-std» pin <path>`, and/or `FAIL «transport-leanin» pin <path>`
  rows reporting observed `(rev=705c54b8…, inputRev=v0.34.2)` expected
  `(rev=fa1034d2…, inputRev=v0.36.0)`; `FAIL leanin pin <path>` rows reporting observed
  `(rev=919801f4…, inputRev=v0.35.0)` expected `(rev=02b5feb5…, inputRev=v0.36.0)`; `FAIL no old
  pin rev/inputRev <path>` rows naming the retired `705c54b8…`, `919801f4…`, `v0.34.2`, `v0.35.0`
  hits; `FAIL no old literal in raw text <path>` rows naming those literals; the
  affirmative-control row passes (all 28 literals); and the final line is
  `FAIL manifest pins: <N> assertion(s) failed` instead of the all-24 PASS line.
- **Mock shape:** none; pure file/JSON/Lean check with no external system. The synthetic string
  is the raw-text detector's affirmative control, not a mock of an external system.
- **Paths:** `tests/transport/ManifestPins.lean`, `tests/transport/pin-contract.md`,
  `tests/transport/manifest-pins.sh` (unchanged invocation and bytes); reader pin paragraph in
  `tests/transfer-leanin-download/Download.contract.md` lines 22–27.
- **Focused commands:**
  - Red reconstruction (isolated copy of base `829ecd…` with updated checker):
    `nix develop path:$PWD -c bash -c 'tmp=$(mktemp -d); git archive 829ecd30512b331826ef48471e506fa0616c7f8f | tar -x -C "$tmp"; cp tests/transport/ManifestPins.lean "$tmp/tests/transport/ManifestPins.lean"; (cd "$tmp" && lean --run tests/transport/ManifestPins.lean); s=$?; rm -rf "$tmp"; exit $s'`
  - Green on worktree: `nix develop path:$PWD -c tests/transport/manifest-pins.sh`
- **Why:** the materialized manifests are the resolution artifact every package and executable
  in the repository builds from; binding each package object's revision fields by name ensures
  every package resolves the v0.36.0 transport stack, LeanIn v0.36.0, and sc_tls v0.9.0 pins and
  carries no retired pin, including the newly retired v0.34.2 and v0.35.0 pins.
