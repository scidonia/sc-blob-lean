# Transfer benchmark protocol and retain lane contracts (PL1–PL6)

These scenarios state what a repository operator observes at the public boundary of
`tests/benchmark/run.sh`, invoked from the repository root in the dev shell, when selecting an
explicit LeanIn protocol preference or body-retention setting. The script starts the locked
nixpkgs RustFS package on `127.0.0.1` in a temporary volume with explicit non-production
credentials and region, builds `blob-transfer-benchmark`, and runs one benchmark process per
requested `mode × direction` through the `rusage` wrapper. The benchmark process receives a clean
environment built by the script; no ambient AWS or GCS endpoint, credential, or project setting
reaches it. The rows are printed on stdout as `BENCHMARK` lines with space-separated `key=value`
fields, including a `protocol` field and a `retain` field bound to the mode and invocation.

The scenario runner `tests/benchmark/protocol-contract.sh` invokes `tests/benchmark/run.sh` from
the repository root for each scenario, parses each `BENCHMARK` line into structured key/value
fields (rejecting malformed tokens and duplicate keys), prints one `PASS` or `FAIL` line per
assertion, and exits nonzero on any mismatch. No scenario reaches a real cloud service, model,
public network, or fixed assertion on elapsed time; the controlled local fixture is the loopback
RustFS service and timing fields are constrained only by structural and positive relations.

## Base revision observation (historical)

The invocation boundary `tests/benchmark/run.sh` exists at the pre-slice base revision
`0ef6e2e67f9b781c39cfaf623c8a79c2808f3140` (481 lines), so this is changed behavior at an existing
boundary and every scenario's reachability is `red`. The base script has no protocol or retain
setting: it ignores `BENCHMARK_PROTOCOL` and `BENCHMARK_RETAIN`, always runs the default HTTP/1.1
path, and emits rows without `protocol` or `retain` fields.

Absence of the settings in the base script:

```
$ git show 0ef6e2e67f9b781c39cfaf623c8a79c2808f3140:tests/benchmark/run.sh \
    | grep -n -E 'BENCHMARK_PROTOCOL|BENCHMARK_RETAIN|protocol=|retain='
exit 1 (no matches)
```

Detector-validity controls on the same base blob and detector:

```
$ git show 0ef6e2e67f9b781c39cfaf623c8a79c2808f3140:tests/benchmark/run.sh \
    | grep -n -E 'BENCHMARK_MODES|BENCHMARK_DIRECTIONS'
126:modes=${BENCHMARK_MODES:-std,leanin}
127:directions=${BENCHMARK_DIRECTIONS:-download,upload}
exit 0
$ git cat-file -e 0ef6e2e67f9b781c39cfaf623c8a79c2808f3140:tests/benchmark/run.sh
exit 0
```

Base blob anchors: base `run.sh:126-127` define the default mode and direction selection; base
`run.sh:195` is `if ! lake build blob-transfer-benchmark; then`; base `run.sh:252-254` resolves the
locked RustFS package; base `run.sh:351-353` lists the required row fields (`route mode direction
bytes iterations bytes_total wall_ns wall_ms throughput_mib_s latency_min_ms latency_median_ms
latency_max_ms cpu_user_ms cpu_sys_ms peak_rss_kib verified status`, with no `protocol` or
`retain`); base `run.sh:428-447` builds the clean `client_env` block, forwarding
`BENCHMARK_MODE`/`BENCHMARK_DIRECTION` at lines 438–439 with no protocol or retain forwarding.
Base `TransferBenchmark.lean:336` hardcodes `{ protocol := .http1` for the pooled LeanIn
configuration; base `TransferBenchmark.lean:613` is the row literal ending
`verified=PASS status=PASS` with no `protocol=` or `retain=` field; base `Pooled.lean:495` builds
`StreamOptions` with hardcoded `retainBody := false` and `retainBody` appears nowhere else in the
base `Pooled.lean` (no `Config` field). Consequently every base invocation with
`BENCHMARK_PROTOCOL` or `BENCHMARK_RETAIN` set ignores them and follows the default HTTP/1.1
path.

Equivalent exposure: no other protocol or retain setting or row-field path exists in the base
script or benchmark program (the grep above and the base `TransferBenchmark.lean:613` row
literal); this is not a vacuous pass and not a new surface.

## Mock/fixture shape

No separate fixture file is used. The controlled local service is the locked nixpkgs RustFS package
started by `tests/benchmark/run.sh` on `127.0.0.1` in a fresh temporary volume with explicit
non-production credentials and region and clean server/client environments. Every invocation
clears inherited `BENCHMARK_GCS*`, `BENCHMARK_PROTOCOL`, `BENCHMARK_RETAIN`, `BENCHMARK_MODES`, and
`BENCHMARK_DIRECTIONS` variables, sets decoy ambient AWS/GCS values
`AWS_ACCESS_KEY_ID=decoy-aws-access-key`, `AWS_SECRET_ACCESS_KEY=decoy-aws-secret-key`,
`AWS_ENDPOINT_URL=http://127.0.0.1:1`, `GCS_BUCKET=decoy-gcs-bucket`,
`GOOGLE_CLOUD_PROJECT=decoy-google-project`, and sets the bounded overrides
`BENCHMARK_BYTES=262144 BENCHMARK_ITERATIONS=1 BENCHMARK_CHUNK_SIZE=131072
BENCHMARK_CONCURRENCY=1 BENCHMARK_PART_SIZE=131072 BENCHMARK_MULTIPART_THRESHOLD=1048576`.
The refusal scenarios additionally set `BENCHMARK_MODES=leanin BENCHMARK_DIRECTIONS=download` so
that a base fallback runs a single bounded loopback row. Source and destination files are real
temporary files under the script's artifact directory. No scenario contacts a real cloud service,
public network, model, or fixed clock.

`PL5` and `PL6` use the same common fixture with a single-range override
`BENCHMARK_BYTES=262144 BENCHMARK_ITERATIONS=1 BENCHMARK_CHUNK_SIZE=262144
BENCHMARK_CONCURRENCY=1 BENCHMARK_PART_SIZE=262144 BENCHMARK_MULTIPART_THRESHOLD=1048576`
applied after the common overrides so `BENCHMARK_CHUNK_SIZE=262144` is effective and the run
exercises one range (`range 0`). The fixture remains the cleartext loopback RustFS service; `PL6`
is a cleartext h2c observation, not a TLS HTTP/2 claim.

## Paths and focused command

- Scenario text: `tests/benchmark/ProtocolLanes.contract.md`
- Scenario runner: `tests/benchmark/protocol-contract.sh`
- Focused command, from the repository root:
  `flock /tmp/maren-heavy-build.lock nix develop path:$PWD -c tests/benchmark/protocol-contract.sh`

## Scenarios

### PL1 — Invalid `BENCHMARK_PROTOCOL` is refused before any benchmark row

- **Actor:** a repository operator running the loopback transfer benchmark from the repository
  root in the dev shell.
- **Boundary:** invocation of `tests/benchmark/run.sh` from the repository root in the dev shell,
  with explicit environment, and its exit status, stdout rows, and failure output (stdout or
  stderr).
- **Given:** the common fixture plus `BENCHMARK_PROTOCOL=http3`, `BENCHMARK_MODES=leanin`,
  `BENCHMARK_DIRECTIONS=download`.
- **When:** the operator invokes `tests/benchmark/run.sh` once from the repository root.
- **Then:**
  1. The process exits nonzero.
  2. Stdout contains no `BENCHMARK` row.
  3. The failure output (stdout or stderr) contains the exact line
     `FAIL benchmark config.BENCHMARK_PROTOCOL reason=BENCHMARK_PROTOCOL must be http1, http2, or negotiate, got 'http3'`.
- **Why:** an unsupported protocol preference must be refused by configuration validation before
  the clean client environment is built, before the build, and before RustFS resolution/start.
- **Reachability:** `red` at base `0ef6e2e67f9b781c39cfaf623c8a79c2808f3140`. **Base observation:**
  base `run.sh` has no matches for `BENCHMARK_PROTOCOL` (above) and ignores the variable; with
  `BENCHMARK_MODES=leanin BENCHMARK_DIRECTIONS=download` it runs the default loopback path, emits
  one HTTP/1.1 `BENCHMARK` row, and exits 0 with no `config.BENCHMARK_PROTOCOL` line. The
  scenario's own assertions (1) nonzero exit, (2) no row, and (3) exact refusal line all fail at
  base.

### PL2 — Invalid `BENCHMARK_RETAIN` is refused before any benchmark row

- **Actor:** a repository operator running the loopback transfer benchmark from the repository
  root in the dev shell.
- **Boundary:** invocation of `tests/benchmark/run.sh` from the repository root in the dev shell,
  with explicit environment, and its exit status, stdout rows, and failure output (stdout or
  stderr).
- **Given:** the common fixture plus `BENCHMARK_RETAIN=2`, `BENCHMARK_MODES=leanin`,
  `BENCHMARK_DIRECTIONS=download` (`BENCHMARK_PROTOCOL` unset, default `http1`).
- **When:** the operator invokes `tests/benchmark/run.sh` once from the repository root.
- **Then:**
  1. The process exits nonzero.
  2. Stdout contains no `BENCHMARK` row.
  3. The failure output (stdout or stderr) contains the exact line
     `FAIL benchmark config.BENCHMARK_RETAIN reason=BENCHMARK_RETAIN must be 0 or 1, got '2'`.
- **Why:** an unsupported retention setting must be refused by configuration validation before the
  build, server start, or any row.
- **Reachability:** `red` at base `0ef6e2e67f9b781c39cfaf623c8a79c2808f3140`. **Base observation:**
  base `run.sh` has no matches for `BENCHMARK_RETAIN` (above) and ignores the variable; with the
  bounded `leanin/download` selection it runs the default loopback path, emits one row, and exits 0
  with no `config.BENCHMARK_RETAIN` line. The scenario's own exit-nonzero, no-row, and exact-line
  assertions fail at base.

### PL3 — Explicit HTTP/1.1 non-retaining loopback rows bind protocol and retain

- **Actor:** a repository operator running the loopback transfer benchmark from the repository
  root in the dev shell.
- **Boundary:** invocation of `tests/benchmark/run.sh` from the repository root in the dev shell,
  its structured stdout `BENCHMARK` rows, and its exit status.
- **Given:** the common fixture plus `BENCHMARK_PROTOCOL=http1`, `BENCHMARK_RETAIN=0`, default
  modes and directions (`std,leanin` and `download,upload`).
- **When:** the operator invokes `tests/benchmark/run.sh` once from the repository root.
- **Then:**
  1. The process exits 0.
  2. Stdout contains exactly four `BENCHMARK` rows, one each for `std/download`, `std/upload`,
     `leanin/download`, and `leanin/upload`, no duplicates and no extra row keys. Each row parses
     into structured `key=value` fields (every token after `BENCHMARK` has the form `key=value`,
     no duplicate keys), and all of `route`, `mode`, `direction`, `bytes`, `iterations`,
     `bytes_total`, `wall_ns`, `wall_ms`, `throughput_mib_s`, `latency_min_ms`,
     `latency_median_ms`, `latency_max_ms`, `cpu_user_ms`, `cpu_sys_ms`, `peak_rss_kib`,
     `verified`, `status`, `protocol`, and `retain` are present with nonempty values.
  3. Each row's `route`, `mode`, and `direction` bind to the row key's mode and direction and the
     expected public route for that pair:
     - `std/download` → `Blob.Transfer.Std.downloadObjectToFile`
     - `std/upload` → `Blob.Transfer.Std.uploadFileToObject`
     - `leanin/download` → `Blob.Transfer.Leanin.download`
     - `leanin/upload` → `Blob.Transfer.Leanin.uploadFile`
  4. Relational binding to the invocation and mode, read from the row's parsed fields: each
     `leanin/*` row has `protocol` exactly equal to the invocation value `http1` and `retain`
     exactly equal to `false`; each `std/*` row has `protocol` exactly equal to `std` and `retain`
     exactly equal to `std`.
  5. Each row reports `verified=PASS` and `status=PASS` (the verified flag binds to the row's
     direction's chunked download or upload verification). Numeric fields satisfy
     `bytes=262144`, `iterations=1`, and `bytes_total = bytes × iterations = 262144`; `wall_ns` is
     a positive integer; `wall_ms` and `throughput_mib_s` are positive finite decimals (plain
     decimal notation, not negative, zero, or non-numeric); `latency_min_ms ≤ latency_median_ms ≤
     latency_max_ms`, each a finite nonnegative decimal; `cpu_user_ms` and `cpu_sys_ms` are finite
     nonnegative decimals; `peak_rss_kib` is a positive integer.
  6. The decoy credential values `decoy-aws-access-key` and `decoy-aws-secret-key` do not appear
     in stdout or stderr.
  7. No minimum throughput, maximum latency, RSS, or other timing or memory threshold is asserted;
     timing fields are constrained only by the structural and positive relations above.
- **Why:** the explicit non-retaining HTTP/1.1 settings must be accepted and reflected exactly in
  the structured rows for the LeanIn mode while the std control rows stay labelled `std`, with
  verified downloads and uploads.
- **Reachability:** `red` at base `0ef6e2e67f9b781c39cfaf623c8a79c2808f3140`. **Base observation:**
  base `run.sh` ignores `BENCHMARK_PROTOCOL=http1` and `BENCHMARK_RETAIN=0` (no matches above) and
  base `TransferBenchmark.lean:613` emits rows ending at `verified=PASS status=PASS` with no
  `protocol=` or `retain=` fields; base `run.sh:351-353` does not require those fields either. At
  base the run exits 0 with the four default rows, so assertion (2)'s field presence and
  assertion (4)'s parsed `protocol`/`retain` bindings fail at the scenario's own assertion. This
  is not a vacuous pass: the tested row contract requires the new fields, which base does not
  emit.

### PL4 — Explicit HTTP/1.1 retained loopback rows bind retain=true

- **Actor:** a repository operator running the loopback transfer benchmark from the repository
  root in the dev shell.
- **Boundary:** invocation of `tests/benchmark/run.sh` from the repository root in the dev shell,
  its structured stdout `BENCHMARK` rows, and its exit status.
- **Given:** the common fixture plus `BENCHMARK_PROTOCOL=http1`, `BENCHMARK_RETAIN=1`, default
  modes and directions (`std,leanin` and `download,upload`).
- **When:** the operator invokes `tests/benchmark/run.sh` once from the repository root.
- **Then:** the same numbered assertions as `PL3` items 1–3 and 5–7 (exit 0; four parsed structured
  rows with the complete field set including `protocol` and `retain`; route/mode/direction
  bindings; `verified=PASS` and `status=PASS`; bytes/iteration/numeric and latency-order relations;
  decoy credentials absent; no timing or memory threshold), with assertion 4 changed to: each
  `leanin/*` row has parsed `protocol` exactly equal to `http1` and parsed `retain` exactly equal
  to `true`; each `std/*` row has parsed `protocol` exactly equal to `std` and parsed `retain`
  exactly equal to `std`.
- **Why:** the additive retained setting must be accepted, forwarded to the client configuration,
  and reflected as `retain=true` on LeanIn rows while std rows stay `std`, with the same verified
  transfers and no fabricated metric.
- **Reachability:** `red` at base `0ef6e2e67f9b781c39cfaf623c8a79c2808f3140`. **Base observation:**
  base `run.sh` ignores `BENCHMARK_RETAIN=1` (no matches above), base
  `TransferBenchmark.lean:613` has no `retain=` field, base `TransferBenchmark.lean:336` hardcodes
  `.http1` for the pooled LeanIn configuration, and base `Pooled.lean:495` hardcodes
  `StreamOptions.retainBody := false` with no `Config` field. At base the run exits 0 with four
  default rows lacking the `retain` field, so the field-presence and `retain=true` binding
  assertions fail at the scenario's own assertion, not a vacuous pass.

### PL5 — Explicit HTTP/2 non-retaining single-range download emits a verified h2c row

- **Actor:** a repository operator running the loopback transfer benchmark from the repository
  root in the dev shell.
- **Boundary:** invocation of `tests/benchmark/run.sh` from the repository root in the dev shell
  with explicit environment, its exit status, its structured stdout `BENCHMARK` row parsed as
  key=value fields, and its stdout/stderr for decoy-credential absence and failure lines.
- **Given:** the common fixture plus the single-range overrides
  `BENCHMARK_BYTES=262144 BENCHMARK_ITERATIONS=1 BENCHMARK_CHUNK_SIZE=262144
  BENCHMARK_CONCURRENCY=1 BENCHMARK_PART_SIZE=262144 BENCHMARK_MULTIPART_THRESHOLD=1048576`,
  and `BENCHMARK_PROTOCOL=http2`, `BENCHMARK_RETAIN=0`, `BENCHMARK_MODES=leanin`,
  `BENCHMARK_DIRECTIONS=download`, with GCS variables unset and decoy AWS/GCS credentials
  supplied.
- **When:** the operator invokes `tests/benchmark/run.sh` once from the repository root.
- **Then:**
  1. The process exits 0.
  2. Stdout contains exactly one `BENCHMARK` row; every token after `BENCHMARK` has the form
     `key=value` with no duplicate keys and no extra rows.
  3. The row has nonempty `route`, `mode`, `direction`, `bytes`, `iterations`, `bytes_total`,
     `wall_ns`, `wall_ms`, `throughput_mib_s`, `latency_min_ms`, `latency_median_ms`,
     `latency_max_ms`, `cpu_user_ms`, `cpu_sys_ms`, `peak_rss_kib`, `verified`, `status`,
     `protocol`, and `retain`.
  4. Parsed fields bind to the row identity and the invocation: `route` exactly
     `Blob.Transfer.Leanin.download`, `mode` exactly `leanin`, `direction` exactly `download`,
     `protocol` exactly `http2` (bound to the invoked protocol, not silently downgraded to
     `http1` or `std`), and `retain` exactly `false` (bound to `BENCHMARK_RETAIN=0`).
  5. `verified=PASS` and `status=PASS`; numeric fields satisfy `bytes=262144`, `iterations=1`,
     `bytes_total = bytes × iterations = 262144`; `wall_ns` is a positive integer; `wall_ms` and
     `throughput_mib_s` are positive finite decimals; `latency_min_ms ≤ latency_median_ms ≤
     latency_max_ms`, each a finite nonnegative decimal; `cpu_user_ms` and `cpu_sys_ms` are finite
     nonnegative decimals; `peak_rss_kib` is a positive integer.
  6. The decoy credential values `decoy-aws-access-key` and `decoy-aws-secret-key` do not appear
     in stdout or stderr.
  7. No minimum throughput, maximum latency, RSS, or other timing or memory threshold is asserted.
     The reliances mirror PL6's structured row checks with `retain = false`.
- **Why:** an explicit `.http2` preference with `BENCHMARK_RETAIN=0` must be forwarded to
  `Pooled.Config.protocol` without silent downgrade or a fabricated row; with the non-retaining
  HTTP/2 streaming refusal removed, the single-range download is carried over cleartext h2c to
  loopback RustFS and the harness emits the real verified row bound to `protocol=http2` and
  `retain=false` while verifying the downloaded bytes.
- **Reachability:** `red` at `253f60b263b577b33ca3b541f73bec3eed98014f`. **Base observation:**
  at the base revision v0.28.0 refuses the non-retaining HTTP/2 range open client-side: the
  process exits nonzero with no `BENCHMARK` row and the failure output contains
  `FAIL benchmark: download failed: range 0 failure: object transport failure: unsupported: non-retaining streaming is not supported by the selected protocol`
  and `FAIL benchmark run.leanin.download reason=benchmark process failed`. The revised scenario's
  own exit-zero and single-row assertions therefore fail. This is changed behavior at an existing
  boundary, not `new surface`, not `boundary-hang`, and not vacuous.
- **Expected failure at base:** nonzero exit with zero `BENCHMARK` rows; assertions
  `PL5.run.exit_zero` and `PL5.rows.count_one` (and field/row assertions dependent on the missing
  row) fail at their own assertions, while the old refusal lines are what the base prints instead
  of the required verified row.
- **Mock shape:** the common loopback RustFS fixture plus the single-range override; no separate
  fixture file; no real cloud service, public network, model, or fixed clock; no timing or memory
  threshold asserted. This is a cleartext h2c observation, not a TLS HTTP/2 claim.
- **Paths:** `tests/benchmark/ProtocolLanes.contract.md` (scenario `PL5`),
  `tests/benchmark/protocol-contract.sh` (`PL5` block).
- **Focused command:** `flock /tmp/maren-heavy-build.lock nix develop path:$PWD -c tests/benchmark/protocol-contract.sh`.

### PL6 — Explicit HTTP/2 retained single-range loopback download emits a verified h2c row

- **Actor:** a repository operator running the loopback transfer benchmark from the repository
  root in the dev shell.
- **Boundary:** invocation of `tests/benchmark/run.sh` from the repository root in the dev shell,
  its structured stdout `BENCHMARK` rows, and its exit status.
- **Given:** the common fixture plus the single-range overrides
  `BENCHMARK_BYTES=262144 BENCHMARK_ITERATIONS=1 BENCHMARK_CHUNK_SIZE=262144
  BENCHMARK_CONCURRENCY=1 BENCHMARK_PART_SIZE=262144 BENCHMARK_MULTIPART_THRESHOLD=1048576`,
  and `BENCHMARK_PROTOCOL=http2`, `BENCHMARK_RETAIN=1`, `BENCHMARK_MODES=leanin`,
  `BENCHMARK_DIRECTIONS=download`.
- **When:** the operator invokes `tests/benchmark/run.sh` once from the repository root.
- **Then:**
  1. The process exits 0.
  2. Stdout contains exactly one `BENCHMARK` row; every token after `BENCHMARK` has the form
     `key=value` with no duplicate keys and no extra rows.
  3. The row has nonempty `route`, `mode`, `direction`, `bytes`, `iterations`, `bytes_total`,
     `wall_ns`, `wall_ms`, `throughput_mib_s`, `latency_min_ms`, `latency_median_ms`,
     `latency_max_ms`, `cpu_user_ms`, `cpu_sys_ms`, `peak_rss_kib`, `verified`, `status`,
     `protocol`, and `retain`.
  4. Parsed fields bind to the row identity and the invocation: `route` exactly
     `Blob.Transfer.Leanin.download`, `mode` exactly `leanin`, `direction` exactly `download`,
     `protocol` exactly `http2`, and `retain` exactly `true`.
  5. `verified=PASS` and `status=PASS`; numeric fields satisfy `bytes=262144`, `iterations=1`,
     `bytes_total = bytes × iterations = 262144`; `wall_ns` is a positive integer; `wall_ms` and
     `throughput_mib_s` are positive finite decimals; `latency_min_ms ≤ latency_median_ms ≤
     latency_max_ms`, each a finite nonnegative decimal; `cpu_user_ms` and `cpu_sys_ms` are finite
     nonnegative decimals; `peak_rss_kib` is a positive integer.
  6. The decoy credential values `decoy-aws-access-key` and `decoy-aws-secret-key` do not appear
     in stdout or stderr.
  7. No minimum throughput, maximum latency, RSS, or other timing or memory threshold is asserted.
- **Why:** with the additive `retainBody := true` setting the explicit `.http2` single-range
  download is accepted by the upstream client and carried over cleartext h2c to loopback RustFS,
  so the harness must emit the real verified row bound to `protocol=http2` and `retain=true`
  rather than downgrading to an HTTP/1.1 row or failing, while verifying the downloaded bytes.
- **Reachability:** `red` at base `0ef6e2e67f9b781c39cfaf623c8a79c2808f3140`. **Base
  observation:** base `run.sh` ignores `BENCHMARK_PROTOCOL=http2` and `BENCHMARK_RETAIN=1`
  (no matches for either variable in base `run.sh`; base `run.sh:438-439` forwards only mode and
  direction), runs the default HTTP/1.1 loopback path, exits 0, and emits a row ending at
  `verified=PASS status=PASS` from base `TransferBenchmark.lean:613` with no `protocol=` or
  `retain=` fields; base `TransferBenchmark.lean:336` hardcodes `.http1` and base
  `Pooled.lean:495` hardcodes `retainBody := false` with no `Config` field. Assertions 2/3/4's
  field presence and the `protocol=http2`/`retain=true` bindings fail at base at the scenario's
  own assertion; non-vacuous and not a new surface.
- **Mock shape:** the common loopback RustFS fixture plus the single-range override; no separate
  fixture file; no real cloud service, public network, model, or fixed clock; no timing or memory
  threshold asserted. This is a cleartext h2c observation, not a TLS HTTP/2 claim.
- **Paths:** `tests/benchmark/ProtocolLanes.contract.md` (scenario `PL6`),
  `tests/benchmark/protocol-contract.sh` (`PL6` block).
- **Focused command:** `flock /tmp/maren-heavy-build.lock nix develop path:$PWD -c tests/benchmark/protocol-contract.sh`.
