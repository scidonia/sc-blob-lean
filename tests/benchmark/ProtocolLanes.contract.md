# Transfer benchmark protocol, retain, lane, and coalescing selection contracts (PL1–PL22)

These scenarios state what a repository operator observes at the public boundary of
`tests/benchmark/run.sh`, invoked from the repository root in the dev shell, when selecting an
explicit LeanIn protocol preference, body-retention setting, HTTP/2 DATA coalescing setting, or
named benchmark lane. The script starts the locked nixpkgs RustFS package on `127.0.0.1` in a
temporary volume with explicit non-production credentials and region, builds
`blob-transfer-benchmark`, and runs one benchmark process per requested `mode × direction` through
the `rusage` wrapper. The benchmark process receives a clean environment built by the script; no
ambient AWS or GCS endpoint, credential, or project setting reaches it. The rows are printed on
stdout as `BENCHMARK` lines with space-separated `key=value` fields, including `protocol`, `retain`,
and `coalesce` fields bound to the mode and invocation.

The scenario runner `tests/benchmark/protocol-contract.sh` invokes `tests/benchmark/run.sh` from
the repository root for each scenario, parses each `BENCHMARK` line into structured key/value
fields (rejecting malformed tokens and duplicate keys), prints one `PASS` or `FAIL` line per
assertion, and exits nonzero on any mismatch. No scenario reaches a real cloud service, model,
public network, or fixed assertion on elapsed time; the controlled local fixture is the loopback
RustFS service and timing fields are constrained only by structural and positive relations.

The lane selector scenarios (`PL7`–`PL15`) invoke `tests/benchmark/run.sh` with
`BENCHMARK_LANE` set to `h2-nonretaining`, `h2-retaining`, `negotiate`, an unknown value, or
`default`, with `BENCHMARK_PROTOCOL` and `BENCHMARK_RETAIN` unset unless the scenario states
otherwise. Each scenario uses the same common fixture and decoy credentials as `PL1`–`PL6`; the
scenario-specific geometry overrides are applied after the common overrides so they are effective.
No scenario claims a TLS or ALPN observation: the loopback RustFS peer is cleartext, and the
`negotiate` row records the cleartext negotiation result without a TLS/ALPN claim.

The coalescing scenarios (`PL16`–`PL22`) invoke `tests/benchmark/run.sh` with
`BENCHMARK_COALESCE_CHUNK_SIZE` unset, zero, positive, malformed, or negative, and with
`BENCHMARK_LANE` set to `h2-nonretaining-coalesce`, `h2-nonretaining`, `h2-retaining`,
`negotiate`, or unset, as each scenario states. Each uses the same common fixture and decoy
credentials, with `BENCHMARK_COALESCE_CHUNK_SIZE` cleared by the runner before scenario-specific
values are applied. The `h2-nonretaining-coalesce` row assertions observe cleartext h2c rows; no
scenario claims TLS or ALPN.

## Base revision observation (historical)

The invocation boundary `tests/benchmark/run.sh` exists at base revision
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

## Coalescing base revision observation

The invocation boundary `tests/benchmark/run.sh` exists at base revision
`08510d76746e532b13625c4868c6be724410ea70`, and that base already contains the subject
implementation and inputs: `BENCHMARK_PROTOCOL`, `BENCHMARK_RETAIN`, `BENCHMARK_LANE`, and the
`protocol=`/`retain=` row fields exist. The base script and benchmark program have no coalescing
setting, no `h2-nonretaining-coalesce` lane, and no `coalesce` row field, so every new or revised
scenario below is changed behavior at this existing boundary with reachability `red` at
`08510d76746e532b13625c4868c6be724410ea70`. None is `new surface`, `boundary-hang`, vacuous, or
prerequisite-blocked.

Absence evidence for the coalescing setting, lane, and row field at the base revision:

```
$ git grep -n -E 'COALESCE|coalesce' 08510d76746e532b13625c4868c6be724410ea70 -- tests/benchmark
exit 1 (no matches)
```

Detector-validity controls on the same base blob and detectors:

```
$ git grep -n -E 'BENCHMARK_PROTOCOL|BENCHMARK_RETAIN|BENCHMARK_LANE' \
    08510d76746e532b13625c4868c6be724410ea70 -- tests/benchmark/run.sh
31:#   BENCHMARK_LANE=default|h2-nonretaining|h2-retaining|negotiate
132:protocol=${BENCHMARK_PROTOCOL:-http1}
133:retain=${BENCHMARK_RETAIN:-0}
176:lane=${BENCHMARK_LANE:-}
183:  *) fail "config.BENCHMARK_LANE reason=BENCHMARK_LANE must be default, h2-nonretaining, h2-retaining, or negotiate, got '$lane'" ;;
exit 0
$ git grep -n 'retain' 08510d76746e532b13625c4868c6be724410ea70 -- tests/benchmark/TransferBenchmark.lean
exit 0 (row literal ends at protocol={rowProtocol} retain={rowRetain})
```

Base blob anchors: base `run.sh:31` documents the three-lane list and base `run.sh:183` is the
three-lane refusal line; base `run.sh` ignores `BENCHMARK_COALESCE_CHUNK_SIZE`; base
`run.sh:402-405` requires row fields
`route mode direction bytes iterations bytes_total wall_ns wall_ms throughput_mib_s
latency_min_ms latency_median_ms latency_max_ms cpu_user_ms cpu_sys_ms peak_rss_kib verified
status protocol retain` with no `coalesce`; base
`protocol-contract.sh:258` and `contract.sh` `required_fields` omit `coalesce`; base
`TransferBenchmark.lean:688` emits a row ending
`verified=PASS status=PASS protocol={rowProtocol} retain={rowRetain}` with no `coalesce=` field.

Equivalent exposure: the base `tests/benchmark` tree has no coalescing setting, lane, or row
field under another name (the no-match search above covers `COALESCE`/`coalesce` across the tree),
and the base benchmark suite runs and emits rows, so the missing-field and unknown-lane failures
are attributable to the absent setting, lane, and field rather than a broken harness.

## Lane selector base revision observation

The invocation boundary `tests/benchmark/run.sh` exists at base revision
`b621add1890946a88ce5932404a923c1b5ad2404`, and that base already contains the subject
implementation and inputs: `BENCHMARK_PROTOCOL`, `BENCHMARK_RETAIN`, and the `protocol=`/`retain=`
row fields exist in the base script and benchmark program. The base script has no named lane
selector: `BENCHMARK_LANE` has no match in the base `tests/benchmark/run.sh`, and the base script
considers no named lane under any other name, so every `PL7`–`PL15` scenario is changed behavior
at this existing boundary, with reachability `red` at `b621add1890946a88ce5932404a923c1b5ad2404`.
None is `new surface`, `boundary-hang`, or vacuous.

Absence evidence for the lane selector at the base revision:

```
$ git show b621add1890946a88ce5932404a923c1b5ad2404:tests/benchmark/run.sh \
    | grep -n BENCHMARK_LANE
exit 1 (no matches)
```

Detector-validity controls on the same base blob and detector:

```
$ git show b621add1890946a88ce5932404a923c1b5ad2404:tests/benchmark/run.sh \
    | grep -n -E 'BENCHMARK_PROTOCOL|BENCHMARK_RETAIN'
29:#   BENCHMARK_PROTOCOL=http1|http2|negotiate  LeanIn protocol preference (default http1)
30:#   BENCHMARK_RETAIN=0|1                 body retention (default 0; row retain=true|false)
130:protocol=${BENCHMARK_PROTOCOL:-http1}
131:retain=${BENCHMARK_RETAIN:-0}
176:  *) fail "config.BENCHMARK_PROTOCOL reason=BENCHMARK_PROTOCOL must be http1, http2, or negotiate, got '$protocol'" ;;
180:  *) fail "config.BENCHMARK_RETAIN reason=BENCHMARK_RETAIN must be 0 or 1, got '$retain'" ;;
477:      "BENCHMARK_PROTOCOL=$protocol"
478:      "BENCHMARK_RETAIN=$retain"
exit 0
```

Equivalent-exposure check for another lane selector name in the base benchmark tree:

```
$ git grep -n BENCHMARK_LANE b621add1890946a88ce5932404a923c1b5ad2404 -- tests/benchmark
exit 1 (no matches)
```

At base the script ignores `BENCHMARK_LANE` and defaults `protocol=http1`, `retain=0`. A bounded
`leanin/download` invocation therefore exits 0 and prints one verified row with
`protocol=http1 retain=false`; the refusal scenarios exit 0 with a row and print no
`config.BENCHMARK_LANE` line; and the `h2-retaining` over-budget invocation runs HTTP/1.1 and
emits a row instead of failing. Each new scenario's own `Then` assertions fail at base for those
observed reasons. Existing `PL1`–`PL6` behavior at this base remains that recorded above.

## Mock/fixture shape

No separate fixture file is used. The controlled local service is the locked nixpkgs RustFS package
started by `tests/benchmark/run.sh` on `127.0.0.1` in a fresh temporary volume with explicit
non-production credentials and region and clean server/client environments. Every invocation
clears inherited `BENCHMARK_GCS*`, `BENCHMARK_PROTOCOL`, `BENCHMARK_RETAIN`, `BENCHMARK_LANE`,
`BENCHMARK_COALESCE_CHUNK_SIZE`, `BENCHMARK_MODES`, and `BENCHMARK_DIRECTIONS` variables before
scenario-specific values are applied, sets decoy ambient AWS/GCS values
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

`PL7` uses the common fixture with `BENCHMARK_CONCURRENCY=2` applied after the common overrides so
the validated multi-range/concurrent geometry is effective. `PL8`–`PL12` use the common fixture
with the scenario's refusal inputs applied after the common overrides so the reported geometry in
any refusal line is the scenario's geometry. `PL13` uses the single-range override above.
`PL14` uses an over-budget single-range override
`BENCHMARK_BYTES=16777216 BENCHMARK_ITERATIONS=1 BENCHMARK_CHUNK_SIZE=16777216
BENCHMARK_CONCURRENCY=1 BENCHMARK_PART_SIZE=16777216 BENCHMARK_MULTIPART_THRESHOLD=1048576`
applied after the common overrides, producing one 16 MiB range. `PL15` uses the common fixture at
its bounded settings (bytes 262144, iterations 1, chunk 131072, concurrency 1, part 131072,
multipart threshold 1048576) for both invocations so their sizes and settings are identical.
`PL16`, `PL18`, and `PL22` use the common fixture with `BENCHMARK_CONCURRENCY=2` applied after the
common overrides. `PL17` uses the single-range override above. `PL19`, `PL20`, and `PL21` use the
common fixture with the scenario's refusal inputs applied after the common overrides so a base
fallback runs the bounded loopback path and any refusal line reports the scenario's values. All
lane and coalescing scenarios remain loopback-only, with no real cloud service, public network,
model, or fixed clock, and assert no timing or memory threshold.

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
     `verified`, `status`, `protocol`, `retain`, and `coalesce` are present with nonempty values.
  3. Each row's `route`, `mode`, and `direction` bind to the row key's mode and direction and the
     expected public route for that pair:
     - `std/download` → `Blob.Transfer.Std.downloadObjectToFile`
     - `std/upload` → `Blob.Transfer.Std.uploadFileToObject`
     - `leanin/download` → `Blob.Transfer.Leanin.download`
     - `leanin/upload` → `Blob.Transfer.Leanin.uploadFile`
  4. Relational binding to the invocation and mode, read from the row's parsed fields: each
     `leanin/*` row has `protocol` exactly equal to the invocation value `http1`, `retain`
     exactly equal to `false`, and `coalesce` exactly equal to `none`; each `std/*` row has
     `protocol` exactly equal to `std`, `retain` exactly equal to `std`, and `coalesce` exactly
     equal to `std`.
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
  emit. At base revision `08510d76746e532b13625c4868c6be724410ea70` the run also exits 0 with
  four rows, all lacking `coalesce=`; `fields_present` fails reporting `missing: coalesce` and
  `coalesce_bind` fails with observed empty expected `std` or `none` (red, not vacuous).

### PL4 — Explicit HTTP/1.1 retained loopback rows bind retain=true

- **Actor:** a repository operator running the loopback transfer benchmark from the repository
  root in the dev shell.
- **Boundary:** invocation of `tests/benchmark/run.sh` from the repository root in the dev shell,
  its structured stdout `BENCHMARK` rows, and its exit status.
- **Given:** the common fixture plus `BENCHMARK_PROTOCOL=http1`, `BENCHMARK_RETAIN=1`, default
  modes and directions (`std,leanin` and `download,upload`).
- **When:** the operator invokes `tests/benchmark/run.sh` once from the repository root.
- **Then:** the same numbered assertions as `PL3` items 1–3 and 5–7 (exit 0; four parsed structured
  rows with the complete field set including `protocol`, `retain`, and `coalesce`;
  route/mode/direction bindings; `verified=PASS` and `status=PASS`; bytes/iteration/numeric and
  latency-order relations; decoy credentials absent; no timing or memory threshold), with
  assertion 4 changed to: each `leanin/*` row has parsed `protocol` exactly equal to `http1`,
  parsed `retain` exactly equal to `true`, and parsed `coalesce` exactly equal to `none`; each
  `std/*` row has parsed `protocol` exactly equal to `std`, parsed `retain` exactly equal to
  `std`, and parsed `coalesce` exactly equal to `std`.
- **Why:** the additive retained setting must be accepted, forwarded to the client configuration,
  and reflected as `retain=true` on LeanIn rows while std rows stay `std`, with the same verified
  transfers and no fabricated metric.
- **Reachability:** `red` at base `0ef6e2e67f9b781c39cfaf623c8a79c2808f3140`. **Base observation:**
  base `run.sh` ignores `BENCHMARK_RETAIN=1` (no matches above), base
  `TransferBenchmark.lean:613` has no `retain=` field, base `TransferBenchmark.lean:336` hardcodes
  `.http1` for the pooled LeanIn configuration, and base `Pooled.lean:495` hardcodes
  `StreamOptions.retainBody := false` with no `Config` field. At base the run exits 0 with four
  default rows lacking the `retain` field, so the field-presence and `retain=true` binding
  assertions fail at the scenario's own assertion, not a vacuous pass. At base revision
  `08510d76746e532b13625c4868c6be724410ea70` the run exits 0 with four rows lacking `coalesce=`;
  `fields_present` fails reporting `missing: coalesce` and `coalesce_bind` fails with observed
  empty expected `std` or `none` (red, not vacuous).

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
     `protocol`, `retain`, and `coalesce`.
  4. Parsed fields bind to the row identity and the invocation: `route` exactly
     `Blob.Transfer.Leanin.download`, `mode` exactly `leanin`, `direction` exactly `download`,
     `protocol` exactly `http2` (bound to the invoked protocol, not silently downgraded to
     `http1` or `std`), `retain` exactly `false` (bound to `BENCHMARK_RETAIN=0`), and `coalesce`
     exactly `none` (bound to unset coalescing).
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
  of the required verified row. At base revision `08510d76746e532b13625c4868c6be724410ea70`
  the run exits 0 with one row lacking `coalesce=`; `fields_present` fails reporting
  `missing: coalesce` and `coalesce_bind` fails with observed empty expected `none` (red).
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
     `protocol`, `retain`, and `coalesce`.
  4. Parsed fields bind to the row identity and the invocation: `route` exactly
     `Blob.Transfer.Leanin.download`, `mode` exactly `leanin`, `direction` exactly `download`,
     `protocol` exactly `http2`, `retain` exactly `true`, and `coalesce` exactly `none`.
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
  own assertion; non-vacuous and not a new surface. At base revision
  `08510d76746e532b13625c4868c6be724410ea70` the run exits 0 with one row lacking `coalesce=`;
  `fields_present` fails reporting `missing: coalesce` and `coalesce_bind` fails with observed
  empty expected `none` (red, not vacuous).
- **Mock shape:** the common loopback RustFS fixture plus the single-range override; no separate
  fixture file; no real cloud service, public network, model, or fixed clock; no timing or memory
  threshold asserted. This is a cleartext h2c observation, not a TLS HTTP/2 claim.
- **Paths:** `tests/benchmark/ProtocolLanes.contract.md` (scenario `PL6`),
  `tests/benchmark/protocol-contract.sh` (`PL6` block).
- **Focused command:** `flock /tmp/maren-heavy-build.lock nix develop path:$PWD -c tests/benchmark/protocol-contract.sh`.

### PL7 — `h2-nonretaining` lane runs the bounded multi-range credit download and emits a verified h2c row

- **Actor:** a repository operator running the loopback transfer benchmark from the repository
  root in the dev shell.
- **Boundary:** invocation of `tests/benchmark/run.sh` from the repository root in the dev shell
  with explicit environment, its exit status, its structured stdout `BENCHMARK` row parsed as
  key=value fields, and its stdout/stderr for decoy-credential absence.
- **Given:** the common fixture with `BENCHMARK_CONCURRENCY=2` applied after the common overrides
  (so `BENCHMARK_BYTES=262144 BENCHMARK_ITERATIONS=1 BENCHMARK_CHUNK_SIZE=131072
  BENCHMARK_CONCURRENCY=2 BENCHMARK_PART_SIZE=131072 BENCHMARK_MULTIPART_THRESHOLD=1048576`)
  plus `BENCHMARK_LANE=h2-nonretaining`, `BENCHMARK_PROTOCOL` and `BENCHMARK_RETAIN` unset,
  `BENCHMARK_MODES=leanin`, `BENCHMARK_DIRECTIONS=download`.
- **When:** the operator invokes `tests/benchmark/run.sh` once from the repository root.
- **Then:**
  1. The process exits 0.
  2. Stdout contains exactly one `BENCHMARK` row; every token after `BENCHMARK` has the form
     `key=value` with no duplicate keys and no extra rows.
  3. The row has nonempty `route`, `mode`, `direction`, `bytes`, `iterations`, `bytes_total`,
     `wall_ns`, `wall_ms`, `throughput_mib_s`, `latency_min_ms`, `latency_median_ms`,
     `latency_max_ms`, `cpu_user_ms`, `cpu_sys_ms`, `peak_rss_kib`, `verified`, `status`,
     `protocol`, `retain`, and `coalesce`.
  4. Parsed fields bind to the row identity and the invocation: `route` exactly
     `Blob.Transfer.Leanin.download`, `mode` exactly `leanin`, `direction` exactly `download`,
     `protocol` exactly `http2`, `retain` exactly `false`, and `coalesce` exactly `none`.
  5. `verified=PASS` and `status=PASS`; numeric fields satisfy `bytes=262144`, `iterations=1`,
     `bytes_total = bytes × iterations = 262144`; `wall_ns` is a positive integer; `wall_ms` and
     `throughput_mib_s` are positive finite decimals; `latency_min_ms ≤ latency_median_ms ≤
     latency_max_ms`, each a finite nonnegative decimal; `cpu_user_ms` and `cpu_sys_ms` are finite
     nonnegative decimals; `peak_rss_kib` is a positive integer.
  6. The decoy credential values `decoy-aws-access-key` and `decoy-aws-secret-key` do not appear
     in stdout or stderr.
  7. No minimum throughput, maximum latency, RSS, or other timing or memory threshold is asserted;
     timing fields are constrained only by the structural and positive relations above.
- **Why:** the explicit non-retaining lane must select HTTP/2 with `retain=false` and complete a
  verified multi-range download whose ranges each exceed the default 65535-octet stream window
  under concurrency 2.
- **Reachability:** `red` at base `b621add1890946a88ce5932404a923c1b5ad2404`. **Base
  observation:** the base script ignores `BENCHMARK_LANE` (no match above), defaults protocol to
  `http1` and retain to `false`, and the bounded run exits 0 with one verified row
  `protocol=http1 retain=false`. The scenario's own parsed `protocol` binding assertion fails at
  base because it expects `http2`.
- **Expected failure at base:** `PL7.leanin/download.protocol_bind` fails with observed
  `protocol='http1' expected='http2'`; other row checks may pass; exit is 0 and one row exists.
  At base revision `08510d76746e532b13625c4868c6be724410ea70` the lane and protocol/retain
  behavior already matches; the row lacks `coalesce=`, so `fields_present` fails reporting
  `missing: coalesce` and `coalesce_bind` fails with observed empty expected `none` (red, not
  vacuous).
- **Mock shape:** the common loopback RustFS fixture with the concurrency override; no separate
  fixture file; loopback only; decoy credentials; no real cloud service, public network, model, or
  fixed clock; no timing or memory threshold. This is a cleartext h2c observation, not a TLS
  HTTP/2 claim.
- **Paths:** `tests/benchmark/ProtocolLanes.contract.md` (scenario `PL7`),
  `tests/benchmark/protocol-contract.sh` (`PL7` block).
- **Focused command:** `flock /tmp/maren-heavy-build.lock nix develop path:$PWD -c tests/benchmark/protocol-contract.sh`.

### PL8 — Unknown `BENCHMARK_LANE` is refused before build, server, or row

- **Actor:** a repository operator running the loopback transfer benchmark from the repository
  root in the dev shell.
- **Boundary:** invocation of `tests/benchmark/run.sh` from the repository root in the dev shell
  with explicit environment, and its exit status, stdout rows, and failure output (stdout or
  stderr).
- **Given:** the common fixture plus `BENCHMARK_LANE=bogus`, `BENCHMARK_MODES=leanin`,
  `BENCHMARK_DIRECTIONS=download`.
- **When:** the operator invokes `tests/benchmark/run.sh` once from the repository root.
- **Then:**
  1. The process exits nonzero.
  2. Stdout contains no `BENCHMARK` row.
  3. The failure output (stdout or stderr) contains the exact line
     `FAIL benchmark config.BENCHMARK_LANE reason=BENCHMARK_LANE must be default, h2-nonretaining, h2-nonretaining-coalesce, h2-retaining, or negotiate, got 'bogus'`.
- **Why:** invalid lane selection must be refused as configuration before any compile/build,
  RustFS resolution/start, or network contact.
- **Reachability:** `red` at base `b621add1890946a88ce5932404a923c1b5ad2404`. **Base
  observation:** the base script ignores `BENCHMARK_LANE`, runs the bounded HTTP/1.1 download,
  exits 0 with one `BENCHMARK` row, and prints no `config.BENCHMARK_LANE` line. The scenario's own
  nonzero-exit, no-row, and exact-line assertions all fail at base.
- **Expected failure at base:** `PL8.run.exit_nonzero`, `PL8.stdout.no_benchmark_row`, and
  `PL8.failure.names_refused_config` fail; exit is 0 and one row is present.
- **Base observation at revision `08510d76746e532b13625c4868c6be724410ea70`:**
  `BENCHMARK_LANE` exists and `h2-nonretaining-coalesce` is absent from the base case statement;
  base exits nonzero with no row and prints the old three-lane line
  `FAIL benchmark config.BENCHMARK_LANE reason=BENCHMARK_LANE must be default, h2-nonretaining, h2-retaining, or negotiate, got 'bogus'`.
  `failure.names_refused_config` fails at the exact-line comparison against the four-lane line,
  while exit-nonzero and no-row pass; red, not vacuous. The historical base observation above is
  the earlier lane-less base.
- **Mock shape:** refusal exits before any build, server, or network; bounded overrides protect
  only the base fallback loopback run; decoy credentials supplied.
- **Paths:** `tests/benchmark/ProtocolLanes.contract.md` (scenario `PL8`),
  `tests/benchmark/protocol-contract.sh` (`PL8` block).
- **Focused command:** `flock /tmp/maren-heavy-build.lock nix develop path:$PWD -c tests/benchmark/protocol-contract.sh`.

### PL9 — Non-default lane refuses explicit `BENCHMARK_PROTOCOL` or `BENCHMARK_RETAIN`

- **Actor:** a repository operator running the loopback transfer benchmark from the repository
  root in the dev shell.
- **Boundary:** invocation of `tests/benchmark/run.sh` from the repository root in the dev shell
  with explicit environment, and its exit status, stdout rows, and failure output.
- **Given:** the common fixture plus `BENCHMARK_LANE=h2-nonretaining`,
  `BENCHMARK_RETAIN=1` (explicit), `BENCHMARK_PROTOCOL` unset, `BENCHMARK_CONCURRENCY=2` applied
  after the common overrides so the lane geometry is satisfied, `BENCHMARK_MODES=leanin`,
  `BENCHMARK_DIRECTIONS=download`.
- **When:** the operator invokes `tests/benchmark/run.sh` once from the repository root.
- **Then:**
  1. The process exits nonzero.
  2. Stdout contains no `BENCHMARK` row.
  3. The failure output contains the exact line
     `FAIL benchmark config.BENCHMARK_LANE reason=BENCHMARK_PROTOCOL and BENCHMARK_RETAIN must be unset when BENCHMARK_LANE is h2-nonretaining`.
- **Why:** a non-default lane selects protocol and retention itself and must not silently ignore a
  conflicting explicit protocol or retain flag.
- **Reachability:** `red` at base `b621add1890946a88ce5932404a923c1b5ad2404`. **Base
  observation:** the base script ignores the lane, honors the bounded `BENCHMARK_RETAIN=1` as
  HTTP/1.1 retain=true, exits 0 with one row, and prints no config line. The scenario's own
  nonzero-exit, no-row, and exact-line assertions fail at base.
- **Expected failure at base:** `PL9.run.exit_nonzero`, `PL9.stdout.no_benchmark_row`, and
  `PL9.failure.names_refused_config` fail; exit is 0 and one row is present.
- **Mock shape:** refusal exits before any build, server, or network; bounded overrides protect
  only the base fallback loopback run; decoy credentials supplied.
- **Paths:** `tests/benchmark/ProtocolLanes.contract.md` (scenario `PL9`),
  `tests/benchmark/protocol-contract.sh` (`PL9` block).
- **Focused command:** `flock /tmp/maren-heavy-build.lock nix develop path:$PWD -c tests/benchmark/protocol-contract.sh`.

### PL10 — `h2-nonretaining` refuses a chunk size not above the 65535-octet window

- **Actor:** a repository operator running the loopback transfer benchmark from the repository
  root in the dev shell.
- **Boundary:** invocation of `tests/benchmark/run.sh` from the repository root in the dev shell
  with explicit environment, and its exit status, stdout rows, and failure output.
- **Given:** the common fixture plus `BENCHMARK_LANE=h2-nonretaining`,
  `BENCHMARK_CHUNK_SIZE=65535` and `BENCHMARK_CONCURRENCY=2` applied after the common overrides
  (`BENCHMARK_BYTES=262144`), `BENCHMARK_MODES=leanin`, `BENCHMARK_DIRECTIONS=download`.
- **When:** the operator invokes `tests/benchmark/run.sh` once from the repository root.
- **Then:**
  1. The process exits nonzero.
  2. Stdout contains no `BENCHMARK` row.
  3. The failure output contains the exact line
     `FAIL benchmark config.BENCHMARK_LANE reason=BENCHMARK_LANE=h2-nonretaining requires BENCHMARK_BYTES > BENCHMARK_CHUNK_SIZE > 65535 and BENCHMARK_CONCURRENCY > 1, got bytes=262144 chunk=65535 concurrency=2`.
- **Why:** the lane must refuse geometry that does not exceed the default per-stream receive
  window.
- **Reachability:** `red` at base `b621add1890946a88ce5932404a923c1b5ad2404`. **Base
  observation:** the base script ignores the lane, runs the bounded HTTP/1.1 download, exits 0
  with one row, and prints no config line. The scenario's own assertions fail at base.
- **Expected failure at base:** `PL10.run.exit_nonzero`, `PL10.stdout.no_benchmark_row`, and
  `PL10.failure.names_refused_config` fail; exit is 0 and one row is present.
- **Mock shape:** refusal exits before any build, server, or network; bounded overrides protect
  only the base fallback loopback run; decoy credentials supplied.
- **Paths:** `tests/benchmark/ProtocolLanes.contract.md` (scenario `PL10`),
  `tests/benchmark/protocol-contract.sh` (`PL10` block).
- **Focused command:** `flock /tmp/maren-heavy-build.lock nix develop path:$PWD -c tests/benchmark/protocol-contract.sh`.

### PL11 — `h2-nonretaining` refuses concurrency 1

- **Actor:** a repository operator running the loopback transfer benchmark from the repository
  root in the dev shell.
- **Boundary:** invocation of `tests/benchmark/run.sh` from the repository root in the dev shell
  with explicit environment, and its exit status, stdout rows, and failure output.
- **Given:** the common fixture plus `BENCHMARK_LANE=h2-nonretaining`,
  `BENCHMARK_CONCURRENCY=1` applied after the common overrides
  (`BENCHMARK_BYTES=262144 BENCHMARK_CHUNK_SIZE=131072`), `BENCHMARK_MODES=leanin`,
  `BENCHMARK_DIRECTIONS=download`.
- **When:** the operator invokes `tests/benchmark/run.sh` once from the repository root.
- **Then:**
  1. The process exits nonzero.
  2. Stdout contains no `BENCHMARK` row.
  3. The failure output contains the exact line
     `FAIL benchmark config.BENCHMARK_LANE reason=BENCHMARK_LANE=h2-nonretaining requires BENCHMARK_BYTES > BENCHMARK_CHUNK_SIZE > 65535 and BENCHMARK_CONCURRENCY > 1, got bytes=262144 chunk=131072 concurrency=1`.
- **Why:** the credit/backpressure lane requires concurrent active ranges.
- **Reachability:** `red` at base `b621add1890946a88ce5932404a923c1b5ad2404`. **Base
  observation:** the base script ignores the lane, runs the bounded HTTP/1.1 download, exits 0
  with one row, and prints no config line. The scenario's own assertions fail at base.
- **Expected failure at base:** `PL11.run.exit_nonzero`, `PL11.stdout.no_benchmark_row`, and
  `PL11.failure.names_refused_config` fail; exit is 0 and one row is present.
- **Mock shape:** refusal exits before any build, server, or network; bounded overrides protect
  only the base fallback loopback run; decoy credentials supplied.
- **Paths:** `tests/benchmark/ProtocolLanes.contract.md` (scenario `PL11`),
  `tests/benchmark/protocol-contract.sh` (`PL11` block).
- **Focused command:** `flock /tmp/maren-heavy-build.lock nix develop path:$PWD -c tests/benchmark/protocol-contract.sh`.

### PL12 — `h2-nonretaining` refuses a stored size not above chunk size

- **Actor:** a repository operator running the loopback transfer benchmark from the repository
  root in the dev shell.
- **Boundary:** invocation of `tests/benchmark/run.sh` from the repository root in the dev shell
  with explicit environment, and its exit status, stdout rows, and failure output.
- **Given:** the common fixture plus `BENCHMARK_LANE=h2-nonretaining`,
  `BENCHMARK_BYTES=131072` and `BENCHMARK_CONCURRENCY=2` applied after the common overrides
  (`BENCHMARK_CHUNK_SIZE=131072`), `BENCHMARK_MODES=leanin`, `BENCHMARK_DIRECTIONS=download`.
- **When:** the operator invokes `tests/benchmark/run.sh` once from the repository root.
- **Then:**
  1. The process exits nonzero.
  2. Stdout contains no `BENCHMARK` row.
  3. The failure output contains the exact line
     `FAIL benchmark config.BENCHMARK_LANE reason=BENCHMARK_LANE=h2-nonretaining requires BENCHMARK_BYTES > BENCHMARK_CHUNK_SIZE > 65535 and BENCHMARK_CONCURRENCY > 1, got bytes=131072 chunk=131072 concurrency=2`.
- **Why:** the lane must have more than one range.
- **Reachability:** `red` at base `b621add1890946a88ce5932404a923c1b5ad2404`. **Base
  observation:** the base script ignores the lane, runs the bounded HTTP/1.1 download, exits 0
  with one row, and prints no config line. The scenario's own assertions fail at base.
- **Expected failure at base:** `PL12.run.exit_nonzero`, `PL12.stdout.no_benchmark_row`, and
  `PL12.failure.names_refused_config` fail; exit is 0 and one row is present.
- **Mock shape:** refusal exits before any build, server, or network; bounded overrides protect
  only the base fallback loopback run; decoy credentials supplied.
- **Paths:** `tests/benchmark/ProtocolLanes.contract.md` (scenario `PL12`),
  `tests/benchmark/protocol-contract.sh` (`PL12` block).
- **Focused command:** `flock /tmp/maren-heavy-build.lock nix develop path:$PWD -c tests/benchmark/protocol-contract.sh`.

### PL13 — `h2-retaining` lane small single-range download emits a verified h2c retaining row

- **Actor:** a repository operator running the loopback transfer benchmark from the repository
  root in the dev shell.
- **Boundary:** invocation of `tests/benchmark/run.sh` from the repository root in the dev shell
  with explicit environment, its exit status, its structured stdout `BENCHMARK` row parsed as
  key=value fields, and its stdout/stderr for decoy-credential absence.
- **Given:** the common fixture plus the single-range overrides
  `BENCHMARK_BYTES=262144 BENCHMARK_ITERATIONS=1 BENCHMARK_CHUNK_SIZE=262144
  BENCHMARK_CONCURRENCY=1 BENCHMARK_PART_SIZE=262144 BENCHMARK_MULTIPART_THRESHOLD=1048576`
  applied after the common overrides, plus `BENCHMARK_LANE=h2-retaining`,
  `BENCHMARK_PROTOCOL` and `BENCHMARK_RETAIN` unset, `BENCHMARK_MODES=leanin`,
  `BENCHMARK_DIRECTIONS=download`.
- **When:** the operator invokes `tests/benchmark/run.sh` once from the repository root.
- **Then:**
  1. The process exits 0.
  2. Stdout contains exactly one `BENCHMARK` row; every token after `BENCHMARK` has the form
     `key=value` with no duplicate keys and no extra rows.
  3. The row has nonempty `route`, `mode`, `direction`, `bytes`, `iterations`, `bytes_total`,
     `wall_ns`, `wall_ms`, `throughput_mib_s`, `latency_min_ms`, `latency_median_ms`,
     `latency_max_ms`, `cpu_user_ms`, `cpu_sys_ms`, `peak_rss_kib`, `verified`, `status`,
     `protocol`, `retain`, and `coalesce`.
  4. Parsed fields bind to the row identity and the invocation: `route` exactly
     `Blob.Transfer.Leanin.download`, `mode` exactly `leanin`, `direction` exactly `download`,
     `protocol` exactly `http2`, `retain` exactly `true`, and `coalesce` exactly `none`.
  5. `verified=PASS` and `status=PASS`; numeric fields satisfy `bytes=262144`, `iterations=1`,
     `bytes_total = bytes × iterations = 262144`; `wall_ns` is a positive integer; `wall_ms` and
     `throughput_mib_s` are positive finite decimals; `latency_min_ms ≤ latency_median_ms ≤
     latency_max_ms`, each a finite nonnegative decimal; `cpu_user_ms` and `cpu_sys_ms` are finite
     nonnegative decimals; `peak_rss_kib` is a positive integer.
  6. The decoy credential values `decoy-aws-access-key` and `decoy-aws-secret-key` do not appear
     in stdout or stderr.
  7. No minimum throughput, maximum latency, RSS, or other timing or memory threshold is asserted.
- **Why:** the retaining lane must map to explicit HTTP/2 with retained response bodies before
  the over-budget scenario can rely on it.
- **Reachability:** `red` at base `b621add1890946a88ce5932404a923c1b5ad2404`. **Base
  observation:** the base script ignores the lane, runs the bounded HTTP/1.1 retain=false
  download, and emits `protocol=http1 retain=false`. The scenario's own parsed `protocol` and
  `retain` binding assertions fail at base.
- **Expected failure at base:** `PL13.leanin/download.protocol_bind` fails with observed
  `protocol='http1' expected='http2'`, and `PL13.leanin/download.retain_bind` fails with observed
  `retain='false' expected='true'`; exit is 0 and one row exists. At base revision
  `08510d76746e532b13625c4868c6be724410ea70` the lane and protocol/retain behavior already
  matches; the row lacks `coalesce=`, so `fields_present` fails reporting `missing: coalesce` and
  `coalesce_bind` fails with observed empty expected `none` (red, not vacuous).
- **Mock shape:** the common loopback RustFS fixture with single-range overrides; no separate
  fixture file; loopback only; decoy credentials; no real cloud service, public network, model, or
  fixed clock; no timing or memory threshold. This is a cleartext h2c observation, not a TLS
  HTTP/2 claim.
- **Paths:** `tests/benchmark/ProtocolLanes.contract.md` (scenario `PL13`),
  `tests/benchmark/protocol-contract.sh` (`PL13` block).
- **Focused command:** `flock /tmp/maren-heavy-build.lock nix develop path:$PWD -c tests/benchmark/protocol-contract.sh`.

### PL14 — `h2-retaining` single-range response over the 1024-frame budget fails with no row

- **Actor:** a repository operator running the loopback transfer benchmark from the repository
  root in the dev shell.
- **Boundary:** invocation of `tests/benchmark/run.sh` from the repository root in the dev shell
  with explicit environment, its exit status, its stdout for `BENCHMARK` rows, and its failure
  output (stdout or stderr).
- **Given:** the common fixture with the over-budget single-range overrides
  `BENCHMARK_BYTES=16777216 BENCHMARK_ITERATIONS=1 BENCHMARK_CHUNK_SIZE=16777216
  BENCHMARK_CONCURRENCY=1 BENCHMARK_PART_SIZE=16777216 BENCHMARK_MULTIPART_THRESHOLD=1048576`
  applied after the common overrides, plus `BENCHMARK_LANE=h2-retaining`,
  `BENCHMARK_PROTOCOL` and `BENCHMARK_RETAIN` unset, `BENCHMARK_MODES=leanin`,
  `BENCHMARK_DIRECTIONS=download`; the fixture is the locked loopback RustFS peer and the
  scenario asserts the observed failure for that peer.
- **When:** the operator invokes `tests/benchmark/run.sh` once from the repository root.
- **Then:**
  1. The process exits nonzero.
  2. Stdout contains no `BENCHMARK` row.
  3. The failure output contains the exact line
     `FAIL benchmark: download failed: range 0 failure: transport failure: failed: HTTP/2 response frame budget exceeded: 1024 frames`.
  4. The failure output contains the exact line
     `FAIL benchmark run.leanin.download reason=benchmark process failed`.
  The scenario asserts the typed bounded `.failed` frame-budget detail outcome: the transport
  refusal surfaces as a bounded `.failed` detail naming the HTTP/2 response frame budget, rather
  than a flattened connection-lost detail.
- **Why:** a retaining response spanning more than the upstream 1024-frame per-stream response
  budget must fail without printing a fabricated benchmark row, and the limitation is pinned
  through the reproducible lane selector.
- **Reachability:** `red` at base revision
  `b11120f4ce7c23dff3613b3a6c5d1170b33409a9`. **Base observation:** at the base revision the
  v0.29.0 client flattens the H2 retaining-response budget refusal to the generic
  connection-lost detail; the base `PL14` invocation prints
  `FAIL benchmark: download failed: range 0 failure: transport failure: failed: the connection was lost while carrying the request`
  (the old contract line) and not the typed frame-budget line, so the updated
  `PL14.failure.names_download_failure` assertion fails at the exact-line comparison. This is
  changed behavior at an existing boundary, not `new surface`, not `boundary-hang`, and not
  vacuous. Historical: the initial `PL14` contract was `red` at base
  `b621add1890946a88ce5932404a923c1b5ad2404`, where the base script ignores
  `BENCHMARK_LANE=h2-retaining`, defaults to HTTP/1.1 retain=false, completes the bounded
  16 MiB single-range download, exits 0, and emits one row `protocol=http1 retain=false`; the
  nonzero-exit and no-row assertions failed at that base.
- **Expected failure at base:** at `b11120f4ce7c23dff3613b3a6c5d1170b33409a9` the script exits
  nonzero; `PL14.failure.names_download_failure` fails reporting observed
  `the connection was lost while carrying the request` expected
  `HTTP/2 response frame budget exceeded: 1024 frames`; the exit-nonzero, no-row, and
  run-failure-line assertions pass because the old refusal still fails nonzero with no row.
  Historical, at `b621add1890946a88ce5932404a923c1b5ad2404`: `PL14.run.exit_nonzero` failed with
  observed exit 0, `PL14.stdout.no_benchmark_row` failed with one row present, and the two
  failure-line assertions failed because the base emitted no failure lines; the bounded HTTP/1.1
  download succeeded.
- **Mock shape:** the locked loopback RustFS fixture with a temporary volume and decoy
  credentials; a bounded 16 MiB single-range source/destination; no separate fixture file; no real
  cloud service, public network, model, or fixed clock; no timing threshold.
- **Paths:** `tests/benchmark/ProtocolLanes.contract.md` (scenario `PL14`),
  `tests/benchmark/protocol-contract.sh` (`PL14` block).
- **Focused command:** `flock /tmp/maren-heavy-build.lock nix develop path:$PWD -c tests/benchmark/protocol-contract.sh`.

### PL15 — `negotiate` lane cleartext loopback row compared with the HTTP/1.1 baseline

- **Actor:** a repository operator running the loopback transfer benchmark from the repository
  root in the dev shell.
- **Boundary:** two invocations of `tests/benchmark/run.sh` from the repository root in the dev
  shell with explicit environment, their exit statuses, their structured stdout `BENCHMARK` rows
  parsed as key=value fields, and their stdout/stderr for decoy-credential absence.
- **Given:** the common fixture at its bounded settings (`BENCHMARK_BYTES=262144
  BENCHMARK_ITERATIONS=1 BENCHMARK_CHUNK_SIZE=131072 BENCHMARK_CONCURRENCY=1
  BENCHMARK_PART_SIZE=131072 BENCHMARK_MULTIPART_THRESHOLD=1048576`), `BENCHMARK_MODES=leanin`,
  `BENCHMARK_DIRECTIONS=download`; invocation (a) sets `BENCHMARK_LANE=negotiate` with
  `BENCHMARK_PROTOCOL` and `BENCHMARK_RETAIN` unset; invocation (b) sets
  `BENCHMARK_LANE=default` with `BENCHMARK_PROTOCOL=http1` and `BENCHMARK_RETAIN=0`.
- **When:** the operator invokes `tests/benchmark/run.sh` for the negotiate lane and the baseline
  lane at the identical bounded settings (one comparison pair).
- **Then:**
  1. Both invocations exit 0 and each emits exactly one `BENCHMARK` row; each row's tokens after
     `BENCHMARK` have the form `key=value` with no duplicate keys and no extra rows.
  2. Each row has nonempty `route`, `mode`, `direction`, `bytes`, `iterations`, `bytes_total`,
     `wall_ns`, `wall_ms`, `throughput_mib_s`, `latency_min_ms`, `latency_median_ms`,
     `latency_max_ms`, `cpu_user_ms`, `cpu_sys_ms`, `peak_rss_kib`, `verified`, `status`,
     `protocol`, `retain`, and `coalesce`.
  3. Parsed fields of each row bind to its identity and invocation: `route` exactly
     `Blob.Transfer.Leanin.download`, `mode` exactly `leanin`, `direction` exactly `download`,
     `bytes=262144`, `iterations=1`, `bytes_total = bytes × iterations = 262144`, and `coalesce`
     exactly `none`; the negotiate row has `protocol` exactly `negotiate` and `retain` exactly
     `false`; the baseline row has `protocol` exactly `http1` and `retain` exactly `false`.
  4. Both rows report `verified=PASS` and `status=PASS` and satisfy the structural numeric
     relations: `wall_ns` is a positive integer; `wall_ms` and `throughput_mib_s` are positive
     finite decimals; `latency_min_ms ≤ latency_median_ms ≤ latency_max_ms`, each a finite
     nonnegative decimal; `cpu_user_ms` and `cpu_sys_ms` are finite nonnegative decimals;
     `peak_rss_kib` is a positive integer.
  5. The two rows agree on parsed `bytes`, `iterations`, and `bytes_total`.
  6. The decoy credential values `decoy-aws-access-key` and `decoy-aws-secret-key` do not appear
     in either invocation's stdout or stderr.
  7. No minimum throughput, maximum latency, RSS, or other timing or memory threshold is asserted,
     and no TLS or ALPN claim is made because the loopback peer is cleartext.
- **Why:** the negotiation lane must select the negotiation preference and emit a verified row at
  the same settings as the HTTP/1.1 baseline so an operator can compare cleartext h2c prior
  knowledge against HTTP/1.1 without silent downgrade.
- **Reachability:** `red` at base `b621add1890946a88ce5932404a923c1b5ad2404`. **Base
  observation:** the base script ignores `BENCHMARK_LANE=negotiate`, defaults to HTTP/1.1, so the
  negotiate invocation emits `protocol=http1` and fails its own `protocol=negotiate` binding
  assertion; the baseline invocation matches `http1`. This is changed behavior at the existing
  run.sh boundary, not a vacuous pass.
- **Expected failure at base:** `PL15.negotiate.leanin/download.protocol_bind` fails with
  observed `protocol='http1' expected='negotiate'`; the baseline row checks and the row-agreement
  checks pass. At base revision `08510d76746e532b13625c4868c6be724410ea70` both rows lack
  `coalesce=`, so both rows' `fields_present` fail reporting `missing: coalesce` and both
  `coalesce_bind` assertions fail with observed empty expected `none` (red, not vacuous).
- **Mock shape:** the common loopback RustFS fixture at bounded settings; no separate fixture
  file; loopback only; decoy credentials; no real cloud service, public network, model, or fixed
  clock; no timing or memory threshold. This is a cleartext h2c negotiation observation, not a
  TLS/ALPN observation.
- **Paths:** `tests/benchmark/ProtocolLanes.contract.md` (scenario `PL15`),
  `tests/benchmark/protocol-contract.sh` (`PL15` block).
- **Focused command:** `flock /tmp/maren-heavy-build.lock nix develop path:$PWD -c tests/benchmark/protocol-contract.sh`.

### PL16 — `h2-nonretaining-coalesce` lane emits a verified h2c row with default `coalesce=65536`

- **Actor:** a repository operator running the loopback transfer benchmark from the repository
  root in the dev shell.
- **Boundary:** invocation of `tests/benchmark/run.sh` from the repository root with explicit
  environment, its exit status, structured stdout `BENCHMARK` row parsed as key=value fields,
  and stdout/stderr.
- **Given:** the common fixture with `BENCHMARK_CONCURRENCY=2` applied after the common overrides
  (bytes `262144`, iterations `1`, chunk `131072`, concurrency `2`, part `131072`, multipart
  threshold `1048576`), `BENCHMARK_LANE=h2-nonretaining-coalesce`, `BENCHMARK_PROTOCOL`,
  `BENCHMARK_RETAIN`, and `BENCHMARK_COALESCE_CHUNK_SIZE` unset, `BENCHMARK_MODES=leanin`,
  `BENCHMARK_DIRECTIONS=download`.
- **When:** the operator invokes `tests/benchmark/run.sh` once from the repository root.
- **Then:**
  1. The process exits 0.
  2. Stdout contains exactly one parsed `BENCHMARK` row with no duplicate keys and no malformed
     tokens.
  3. The row has nonempty `route`, `mode`, `direction`, `bytes`, `iterations`, `bytes_total`,
     `wall_ns`, `wall_ms`, `throughput_mib_s`, `latency_min_ms`, `latency_median_ms`,
     `latency_max_ms`, `cpu_user_ms`, `cpu_sys_ms`, `peak_rss_kib`, `verified`, `status`,
     `protocol`, `retain`, and `coalesce`.
  4. Parsed fields bind to the row identity, lane, and invocation: `route` exactly
     `Blob.Transfer.Leanin.download`, `mode` exactly `leanin`, `direction` exactly `download`,
     `protocol` exactly `http2`, `retain` exactly `false`, and `coalesce` exactly `65536` (the
     lane default).
  5. `verified=PASS` and `status=PASS`; numeric fields satisfy `bytes=262144`, `iterations=1`,
     `bytes_total = bytes × iterations = 262144`; `wall_ns` is a positive integer; `wall_ms` and
     `throughput_mib_s` are positive finite decimals; `latency_min_ms ≤ latency_median_ms ≤
     latency_max_ms`, each a finite nonnegative decimal; `cpu_user_ms` and `cpu_sys_ms` are finite
     nonnegative decimals; `peak_rss_kib` is a positive integer.
  6. The decoy credential values `decoy-aws-access-key` and `decoy-aws-secret-key` do not appear
     in stdout or stderr.
  7. No minimum throughput, maximum latency, RSS, or other timing or memory threshold is asserted.
- **Why:** the named coalescing-on lane must select HTTP/2 non-retaining streaming with the
  default `65536`-octet coalescing target and complete a verified multi-range download over h2c.
- **Reachability:** `red` at `08510d76746e532b13625c4868c6be724410ea70`. **Base observation:**
  base refuses `h2-nonretaining-coalesce` as an unknown lane with the old three-lane line, exits
  nonzero, and emits no row; `PL16.run.exit_zero`, `PL16.rows.count_one`, and dependent row
  assertions fail.
- **Mock shape:** the common loopback RustFS fixture with `BENCHMARK_CONCURRENCY=2`; cleartext
  h2c; no separate fixture file; no real cloud service, public network, model, or fixed clock; no
  timing or memory threshold.
- **Paths:** `tests/benchmark/protocol-contract.sh` (`PL16` block),
  `tests/benchmark/ProtocolLanes.contract.md` (scenario `PL16`).
- **Focused command:** `flock /tmp/maren-heavy-build.lock nix develop path:$PWD -c tests/benchmark/protocol-contract.sh`.

### PL17 — Manual positive `BENCHMARK_COALESCE_CHUNK_SIZE` emits a verified row with that value

- **Actor:** a repository operator running the loopback transfer benchmark from the repository
  root in the dev shell.
- **Boundary:** invocation of `tests/benchmark/run.sh` from the repository root with explicit
  environment, its exit status, structured stdout row, and stdout/stderr.
- **Given:** the common fixture with the single-range overrides
  `BENCHMARK_BYTES=262144 BENCHMARK_ITERATIONS=1 BENCHMARK_CHUNK_SIZE=262144
  BENCHMARK_CONCURRENCY=1 BENCHMARK_PART_SIZE=262144 BENCHMARK_MULTIPART_THRESHOLD=1048576`
  applied after the common overrides, plus `BENCHMARK_PROTOCOL=http2`, `BENCHMARK_RETAIN=0`,
  `BENCHMARK_COALESCE_CHUNK_SIZE=65536`, `BENCHMARK_MODES=leanin`,
  `BENCHMARK_DIRECTIONS=download`, and `BENCHMARK_LANE` unset.
- **When:** the operator invokes `tests/benchmark/run.sh` once from the repository root.
- **Then:**
  1. The process exits 0.
  2. Stdout contains exactly one parsed `BENCHMARK` row with the complete field set including
     `coalesce`, no duplicate keys, and no malformed tokens.
  3. Parsed fields bind to the row identity and invocation: `route` exactly
     `Blob.Transfer.Leanin.download`, `mode` exactly `leanin`, `direction` exactly `download`,
     `protocol` exactly `http2`, `retain` exactly `false`, and `coalesce` exactly `65536`.
  4. `verified=PASS` and `status=PASS`; numeric fields satisfy `bytes=262144`, `iterations=1`,
     `bytes_total = bytes × iterations = 262144`; `wall_ns` is a positive integer; `wall_ms` and
     `throughput_mib_s` are positive finite decimals; `latency_min_ms ≤ latency_median_ms ≤
     latency_max_ms`, each a finite nonnegative decimal; `cpu_user_ms` and `cpu_sys_ms` are finite
     nonnegative decimals; `peak_rss_kib` is a positive integer.
  5. The decoy credential values `decoy-aws-access-key` and `decoy-aws-secret-key` do not appear
     in stdout or stderr.
  6. No minimum throughput, maximum latency, RSS, or other timing or memory threshold is asserted.
- **Why:** the manual setting must map a positive integer to `some n`, reach the pooled client,
  and be bound into the row's `coalesce` field on the default lane.
- **Reachability:** `red` at `08510d76746e532b13625c4868c6be724410ea70`. **Base observation:**
  base ignores `BENCHMARK_COALESCE_CHUNK_SIZE=65536`, exits 0 with one row
  `protocol=http2 retain=false` and no `coalesce` field; `fields_present` fails reporting
  `missing: coalesce` and `coalesce_bind` fails with observed empty expected `65536`.
- **Mock shape:** the common loopback RustFS fixture with the single-range override; cleartext
  h2c; no separate fixture file; no real cloud service, public network, model, or fixed clock; no
  timing or memory threshold.
- **Paths:** `tests/benchmark/protocol-contract.sh` (`PL17` block),
  `tests/benchmark/ProtocolLanes.contract.md` (scenario `PL17`).
- **Focused command:** `flock /tmp/maren-heavy-build.lock nix develop path:$PWD -c tests/benchmark/protocol-contract.sh`.

### PL18 — Paired control: `h2-nonretaining` with explicit `BENCHMARK_COALESCE_CHUNK_SIZE=0` emits `coalesce=none`

- **Actor:** a repository operator running the loopback transfer benchmark from the repository
  root in the dev shell.
- **Boundary:** invocation of `tests/benchmark/run.sh` from the repository root with explicit
  environment, its exit status, structured stdout row, and stdout/stderr.
- **Given:** the same geometry as `PL16` (common fixture with `BENCHMARK_CONCURRENCY=2` applied
  after the common overrides: bytes `262144`, iterations `1`, chunk `131072`, concurrency `2`,
  part `131072`, multipart threshold `1048576`) plus `BENCHMARK_LANE=h2-nonretaining`,
  `BENCHMARK_COALESCE_CHUNK_SIZE=0`, `BENCHMARK_PROTOCOL` and `BENCHMARK_RETAIN` unset,
  `BENCHMARK_MODES=leanin`, `BENCHMARK_DIRECTIONS=download`.
- **When:** the operator invokes `tests/benchmark/run.sh` once from the repository root.
- **Then:**
  1. The process exits 0.
  2. Stdout contains exactly one parsed `BENCHMARK` row with the complete field set including
     `coalesce`, no duplicate keys, and no malformed tokens.
  3. Parsed fields bind to the row identity and invocation: `route` exactly
     `Blob.Transfer.Leanin.download`, `mode` exactly `leanin`, `direction` exactly `download`,
     `protocol` exactly `http2`, `retain` exactly `false`, and `coalesce` exactly `none`.
  4. `verified=PASS` and `status=PASS`; numeric fields satisfy `bytes=262144`, `iterations=1`,
     `bytes_total = bytes × iterations = 262144`; `wall_ns` is a positive integer; `wall_ms` and
     `throughput_mib_s` are positive finite decimals; `latency_min_ms ≤ latency_median_ms ≤
     latency_max_ms`, each a finite nonnegative decimal; `cpu_user_ms` and `cpu_sys_ms` are finite
     nonnegative decimals; `peak_rss_kib` is a positive integer.
  5. The decoy credential values `decoy-aws-access-key` and `decoy-aws-secret-key` do not appear
     in stdout or stderr.
  6. No minimum throughput, maximum latency, RSS, or other timing or memory threshold is asserted.
  `PL16` and `PL18` use identical geometry, differing only in lane and coalescing setting,
  forming the on/off pair.
- **Why:** the coalescing-off lane must be accepted with an explicit `0` (disabled) and report
  `coalesce=none`, giving the paired control for `PL16`.
- **Reachability:** `red` at `08510d76746e532b13625c4868c6be724410ea70`. **Base observation:**
  base accepts the lane and the explicit value but ignores it, exits 0 with one row
  `protocol=http2 retain=false` and no `coalesce` field; `fields_present` fails reporting
  `missing: coalesce` and `coalesce_bind` fails with observed empty expected `none`.
- **Mock shape:** the common loopback RustFS fixture with `BENCHMARK_CONCURRENCY=2`; cleartext
  h2c; no separate fixture file; no real cloud service, public network, model, or fixed clock; no
  timing or memory threshold.
- **Paths:** `tests/benchmark/protocol-contract.sh` (`PL18` block),
  `tests/benchmark/ProtocolLanes.contract.md` (scenario `PL18`).
- **Focused command:** `flock /tmp/maren-heavy-build.lock nix develop path:$PWD -c tests/benchmark/protocol-contract.sh`.

### PL19 — Malformed and negative `BENCHMARK_COALESCE_CHUNK_SIZE` are refused before build, server, or row

- **Actor:** a repository operator running the loopback transfer benchmark from the repository
  root in the dev shell.
- **Boundary:** invocation of `tests/benchmark/run.sh` from the repository root with explicit
  environment, its exit status, stdout rows, and failure output (stdout or stderr).
- **Given:** the common fixture and two invocations with `BENCHMARK_MODES=leanin`,
  `BENCHMARK_DIRECTIONS=download`: (a) `BENCHMARK_COALESCE_CHUNK_SIZE=not-a-number`;
  (b) `BENCHMARK_COALESCE_CHUNK_SIZE=-1`.
- **When:** the operator invokes `tests/benchmark/run.sh` once per case from the repository root.
- **Then:**
  1. Each invocation exits nonzero.
  2. Each invocation's stdout contains no `BENCHMARK` row.
  3. Each invocation's failure output contains the exact line
     `FAIL benchmark config.BENCHMARK_COALESCE_CHUNK_SIZE reason=BENCHMARK_COALESCE_CHUNK_SIZE must be a nonnegative integer, got 'not-a-number'`
     for (a) and
     `FAIL benchmark config.BENCHMARK_COALESCE_CHUNK_SIZE reason=BENCHMARK_COALESCE_CHUNK_SIZE must be a nonnegative integer, got '-1'`
     for (b).
- **Why:** malformed and negative coalescing settings must be refused by configuration
  validation before compile, server resolution/start, or any row.
- **Reachability:** `red` at `08510d76746e532b13625c4868c6be724410ea70`. **Base observation:**
  base ignores the variable, runs the bounded loopback download, exits 0 with one row, and
  prints no config line; each invocation's `run.exit_nonzero`, `stdout.no_benchmark_row`, and
  `failure.names_refused_config` fail for both cases.
- **Mock shape:** refusal exits before build/server/network; bounded overrides protect only the
  base fallback loopback run; decoy credentials supplied; no separate fixture file; no real cloud
  service, public network, model, or fixed clock.
- **Paths:** `tests/benchmark/protocol-contract.sh` (`PL19` block),
  `tests/benchmark/ProtocolLanes.contract.md` (scenario `PL19`).
- **Focused command:** `flock /tmp/maren-heavy-build.lock nix develop path:$PWD -c tests/benchmark/protocol-contract.sh`.

### PL20 — Non-coalescing named lanes refuse a positive `BENCHMARK_COALESCE_CHUNK_SIZE`

- **Actor:** a repository operator running the loopback transfer benchmark from the repository
  root in the dev shell.
- **Boundary:** invocation of `tests/benchmark/run.sh` from the repository root with explicit
  environment, its exit status, stdout rows, and failure output.
- **Given:** the common fixture and three invocations with `BENCHMARK_COALESCE_CHUNK_SIZE=65536`,
  `BENCHMARK_MODES=leanin`, `BENCHMARK_DIRECTIONS=download`: (a) `BENCHMARK_LANE=h2-nonretaining`
  with `BENCHMARK_CONCURRENCY=2` applied after the common overrides; (b)
  `BENCHMARK_LANE=h2-retaining` with the single-range overrides
  `BENCHMARK_BYTES=262144 BENCHMARK_ITERATIONS=1 BENCHMARK_CHUNK_SIZE=262144
  BENCHMARK_CONCURRENCY=1 BENCHMARK_PART_SIZE=262144 BENCHMARK_MULTIPART_THRESHOLD=1048576`;
  (c) `BENCHMARK_LANE=negotiate`.
- **When:** the operator invokes `tests/benchmark/run.sh` once per lane from the repository root.
- **Then:**
  1. Each invocation exits nonzero.
  2. Each invocation emits no `BENCHMARK` row.
  3. Each invocation's failure output contains the exact line
     `FAIL benchmark config.BENCHMARK_LANE reason=BENCHMARK_COALESCE_CHUNK_SIZE must be unset or 0 when BENCHMARK_LANE is <lane>`
     for `<lane>` equal to `h2-nonretaining`, `h2-retaining`, and `negotiate` respectively.
     Unset or `0` remains allowed on these lanes (`PL7`/`PL13`/`PL15` unset; `PL18` explicit `0`).
- **Why:** a non-coalescing named lane must not silently ignore a positive coalescing flag.
- **Reachability:** `red` at `08510d76746e532b13625c4868c6be724410ea70`. **Base observation:**
  base ignores positive coalescing, runs each bounded lane invocation, exits 0 with one row, and
  prints no conflict line; every per-lane exit-nonzero, no-row, and exact-line assertion fails.
- **Mock shape:** refusal exits before build/server/network; bounded overrides protect only the
  base fallback loopback run; decoy credentials supplied; no separate fixture file; no real cloud
  service, public network, model, or fixed clock.
- **Paths:** `tests/benchmark/protocol-contract.sh` (`PL20` block),
  `tests/benchmark/ProtocolLanes.contract.md` (scenario `PL20`).
- **Focused command:** `flock /tmp/maren-heavy-build.lock nix develop path:$PWD -c tests/benchmark/protocol-contract.sh`.

### PL21 — `h2-nonretaining-coalesce` refuses geometry not above the 65535-octet window and concurrency 1

- **Actor:** a repository operator running the loopback transfer benchmark from the repository
  root in the dev shell.
- **Boundary:** invocation of `tests/benchmark/run.sh` from the repository root with explicit
  environment, its exit status, stdout rows, and failure output.
- **Given:** the common fixture and two invocations with
  `BENCHMARK_LANE=h2-nonretaining-coalesce`, `BENCHMARK_MODES=leanin`,
  `BENCHMARK_DIRECTIONS=download`: (a) `BENCHMARK_CHUNK_SIZE=65535` and
  `BENCHMARK_CONCURRENCY=2` applied after the common overrides (common `BENCHMARK_BYTES=262144`);
  (b) `BENCHMARK_CONCURRENCY=1` applied after the common overrides (common chunk `131072`).
- **When:** the operator invokes `tests/benchmark/run.sh` once per case from the repository root.
- **Then:**
  1. Each invocation exits nonzero.
  2. Each invocation emits no `BENCHMARK` row.
  3. Each invocation's failure output contains the exact line
     `FAIL benchmark config.BENCHMARK_LANE reason=BENCHMARK_LANE=h2-nonretaining-coalesce requires BENCHMARK_BYTES > BENCHMARK_CHUNK_SIZE > 65535 and BENCHMARK_CONCURRENCY > 1, got bytes=262144 chunk=65535 concurrency=2`
     for (a) and
     `FAIL benchmark config.BENCHMARK_LANE reason=BENCHMARK_LANE=h2-nonretaining-coalesce requires BENCHMARK_BYTES > BENCHMARK_CHUNK_SIZE > 65535 and BENCHMARK_CONCURRENCY > 1, got bytes=262144 chunk=131072 concurrency=1`
     for (b).
- **Why:** the coalescing lane must enforce the same multi-range over-window geometry as
  `h2-nonretaining`.
- **Reachability:** `red` at `08510d76746e532b13625c4868c6be724410ea70`. **Base observation:**
  base refuses the lane as unknown with the old three-lane line; exit nonzero and no-row pass,
  but `failure.names_refused_config` fails at the exact-line comparison for both cases.
- **Mock shape:** refusal exits before build/server/network; bounded overrides protect only the
  base fallback loopback run; decoy credentials supplied; no separate fixture file; no real cloud
  service, public network, model, or fixed clock.
- **Paths:** `tests/benchmark/protocol-contract.sh` (`PL21` block),
  `tests/benchmark/ProtocolLanes.contract.md` (scenario `PL21`).
- **Focused command:** `flock /tmp/maren-heavy-build.lock nix develop path:$PWD -c tests/benchmark/protocol-contract.sh`.

### PL22 — `h2-nonretaining-coalesce` lane uses an explicit positive `BENCHMARK_COALESCE_CHUNK_SIZE` instead of the default

- **Actor:** a repository operator running the loopback transfer benchmark from the repository
  root in the dev shell.
- **Boundary:** invocation of `tests/benchmark/run.sh` from the repository root with explicit
  environment, its exit status, structured stdout row, and stdout/stderr.
- **Given:** the common fixture with `BENCHMARK_CONCURRENCY=2` applied after the common overrides
  (bytes `262144`, iterations `1`, chunk `131072`, concurrency `2`, part `131072`, multipart
  threshold `1048576`), `BENCHMARK_LANE=h2-nonretaining-coalesce`,
  `BENCHMARK_COALESCE_CHUNK_SIZE=32768`, `BENCHMARK_PROTOCOL` and `BENCHMARK_RETAIN` unset,
  `BENCHMARK_MODES=leanin`, `BENCHMARK_DIRECTIONS=download`.
- **When:** the operator invokes `tests/benchmark/run.sh` once from the repository root.
- **Then:**
  1. The process exits 0.
  2. Stdout contains exactly one parsed `BENCHMARK` row with the complete field set including
     `coalesce`, no duplicate keys, and no malformed tokens.
  3. Parsed fields bind to the row identity and invocation: `route` exactly
     `Blob.Transfer.Leanin.download`, `mode` exactly `leanin`, `direction` exactly `download`,
     `protocol` exactly `http2`, `retain` exactly `false`, and `coalesce` exactly `32768`.
  4. `verified=PASS` and `status=PASS`; numeric fields satisfy `bytes=262144`, `iterations=1`,
     `bytes_total = bytes × iterations = 262144`; `wall_ns` is a positive integer; `wall_ms` and
     `throughput_mib_s` are positive finite decimals; `latency_min_ms ≤ latency_median_ms ≤
     latency_max_ms`, each a finite nonnegative decimal; `cpu_user_ms` and `cpu_sys_ms` are finite
     nonnegative decimals; `peak_rss_kib` is a positive integer.
  5. The decoy credential values `decoy-aws-access-key` and `decoy-aws-secret-key` do not appear
     in stdout or stderr.
  6. No minimum throughput, maximum latency, RSS, or other timing or memory threshold is asserted.
- **Why:** the coalescing lane must honor an explicitly supplied positive coalescing target, not
  only its `65536` default.
- **Reachability:** `red` at `08510d76746e532b13625c4868c6be724410ea70`. **Base observation:**
  base refuses the lane as unknown with the old three-lane line, exits nonzero, and emits no row;
  `PL22.run.exit_zero`, `PL22.rows.count_one`, and dependent row assertions fail.
- **Mock shape:** the common loopback RustFS fixture with `BENCHMARK_CONCURRENCY=2`; cleartext
  h2c; no separate fixture file; no real cloud service, public network, model, or fixed clock; no
  timing or memory threshold.
- **Paths:** `tests/benchmark/protocol-contract.sh` (`PL22` block),
  `tests/benchmark/ProtocolLanes.contract.md` (scenario `PL22`).
- **Focused command:** `flock /tmp/maren-heavy-build.lock nix develop path:$PWD -c tests/benchmark/protocol-contract.sh`.
