# Materialized-manifest pin contract

Every package in this repository builds from its materialized `lake-manifest.json`. The
transport stack pins live in those manifests as package objects: `http` and the adapter
subpackage entries come from `sc-http-lean`, `sc_tls` from `sc-tls-lean`, and `leanin` from
`leanin`, whose inherited `«leanin-core»` path entry is a sibling in the same manifest's
`packages` array.

`ManifestPins.lean` reads the 16 manifests in this repository as structured JSON, binds each package object
by `name` to that object's own `url`, `rev`, and `inputRev` fields, and binds `leanin` to the
sibling `«leanin-core»` object's `type`, `inherited`, and `dir` fields in the same manifest. It
prints one `PASS`/`FAIL` line per assertion and exits nonzero on any mismatch. No Lake
resolution, build, network, model, clock, or external service is involved.

`manifest-pins.sh` resolves the repository root from its own path, changes to it, and runs the
Lean checker with the dev shell's `lean`:

```bash
nix develop path:$PWD -c tests/transport/manifest-pins.sh
```

The 16 manifests under check are `lake-manifest.json`, `packages/transport-std/lake-manifest.json`,
`packages/transport-leanin/lake-manifest.json`, `examples/s3/lake-manifest.json`,
`examples/azure/lake-manifest.json`, `tests/azure-auth/lake-manifest.json`,
`tests/azure/lake-manifest.json`, `tests/driver/lake-manifest.json`,
`tests/live-leanin/lake-manifest.json`, `tests/live/lake-manifest.json`,
`tests/provider/lake-manifest.json`, `tests/s3-list/lake-manifest.json`,
`tests/s3-multipart/lake-manifest.json`, `tests/s3-object/lake-manifest.json`,
`tests/s3-smoke/lake-manifest.json`, and `tests/transport/lake-manifest.json`.

### D1P1 — Materialized manifests resolve the upgraded transport stack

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
     `rev = "fba6003f499a8cd7fc6deeeb9bb158f2c369b27b"`, and `inputRev = "v0.27.0"`.
  3. Every package object named `"«transport-std»"` or `"«transport-leanin»"` in any manifest
     has `url = "https://github.com/scidonia/sc-http-lean.git"`,
     `rev = "fba6003f499a8cd7fc6deeeb9bb158f2c369b27b"`, and `inputRev = "v0.27.0"`.
  4. Every package object named `"sc_tls"` in any manifest has
     `url = "https://github.com/scidonia/sc-tls-lean.git"`,
     `rev = "766d720d0cc55416b634772b192f807265c2e6c2"`, and `inputRev = "v0.8.0"`.
  5. Every package object named `"leanin"` in any manifest has
     `url = "https://github.com/scidonia/leanin"`,
     `rev = "49e73fd50da0d53ab2f9dbf07b659b24ef84397d"`, and `inputRev = "v0.34.0"`; the same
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
  7. No old pin remains: no package object in any manifest has `rev` in
     `{"337aec8f443c59efdffd8f7e5a10880b7bb1b4aa", "10f532be87525381cd681fff1012ebaab7b8757b",
     "de0adf131e4ee262e2ec9777b2f5fe9084857970"}` or `inputRev` in
     `{"v0.15.1", "v0.9.2", "v0.6.0"}`; the same literals are absent from each manifest's raw
     text, with an affirmative control showing the raw-text detector finds all six literals in
     a synthetic string carrying them before scanning the manifests.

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
