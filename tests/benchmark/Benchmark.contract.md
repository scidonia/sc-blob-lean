# Transfer benchmark loopback contracts (D7B1–D7B2)

These scenarios state what a repository operator observes at the public boundary of
`tests/benchmark/run.sh`, invoked from the repository root in the dev shell. The script starts the
locked nixpkgs RustFS package on `127.0.0.1` in a temporary volume with explicit non-production
credentials and region, compiles `rusage.c`, builds `blob-transfer-benchmark`, and runs one
benchmark process per requested `mode × direction` through the `rusage` wrapper. The benchmark
process receives a clean environment built by the script; no ambient AWS or GCS endpoint,
credential, or project setting reaches it. The rows are printed on stdout as `BENCHMARK` lines with
space-separated `key=value` fields.

The scenario runner `tests/benchmark/contract.sh` invokes `tests/benchmark/run.sh` from the
repository root for each scenario, parses each `BENCHMARK` line into structured key/value fields
(rejecting malformed tokens and duplicate keys), prints one `PASS` or `FAIL` line per assertion, and
exits nonzero on any mismatch. No scenario reaches a real cloud service, model, public network, or
fixed assertion on elapsed time; the controlled local fixture is the loopback RustFS service and
timing fields are constrained only by structural and positive relations.

## Base revision observation

The script boundary `tests/benchmark/run.sh` and any benchmark row producer are a new surface at
base revision `9ddf794f4ba85c74042482132b5d76b9d3bf7a41`.

At base revision `08510d76746e532b13625c4868c6be724410ea70` the boundary exists and already emits
verified rows with `protocol=` and `retain=` fields, but has no `coalesce` row field and ignores
`BENCHMARK_COALESCE_CHUNK_SIZE`: base `run.sh:402-405` requires no `coalesce` field, base
`TransferBenchmark.lean:688` emits a row ending
`verified=PASS status=PASS protocol={rowProtocol} retain={rowRetain}`, and
`git grep -n -E 'COALESCE|coalesce' 08510d76746e532b13625c4868c6be724410ea70 -- tests/benchmark`
exits 1 with no matches. Detector controls at the same revision:
`git grep -n -E 'BENCHMARK_PROTOCOL|BENCHMARK_RETAIN|retain=' 08510d76746e532b13625c4868c6be724410ea70 -- tests/benchmark/run.sh`
exits 0 with matches at `run.sh:29-30,132-133,433-436`. At that base `D7B1` exits 0 with four
rows lacking `coalesce`; `fields_present` fails reporting `missing: coalesce` and
`coalesce_bind` fails with observed empty expected `std` (std rows) or `none` (leanin rows), so
this is changed behavior with an assertion red at the existing boundary, not a vacuous pass.

Absence evidence on the repository tree and path detectors:

```
$ git ls-tree -r --name-only 9ddf794f4ba85c74042482132b5d76b9d3bf7a41 -- tests/benchmark
exit 0 (empty output)
$ git cat-file -e 9ddf794f4ba85c74042482132b5d76b9d3bf7a41:tests/benchmark/run.sh
fatal: path 'tests/benchmark/run.sh' exists on disk, but not in '9ddf794f4ba85c74042482132b5d76b9d3bf7a41'
exit 128
$ git grep -n -E 'BENCHMARK_|throughput_mib_s|peak_rss_kib|latency_min_ms|transfer benchmark|transfer-benchmark' 9ddf794f4ba85c74042482132b5d76b9d3bf7a41 -- . ':!ROADMAP.md'
exit 1 (no matches)
```

Detector-validity control on the same path-existence and grep detectors at the base revision:

```
$ git cat-file -e 9ddf794f4ba85c74042482132b5d76b9d3bf7a41:tests/s3-smoke/run.sh    # exit 0
$ git cat-file -e 9ddf794f4ba85c74042482132b5d76b9d3bf7a41:tests/gate/run.sh       # exit 0
$ git grep -n 'S3_SMOKE_ACCESS_KEY' 9ddf794f4ba85c74042482132b5d76b9d3bf7a41 -- tests/s3-smoke/run.sh
9ddf794f4ba85c74042482132b5d76b9d3bf7a41:tests/s3-smoke/run.sh:141:  "S3_SMOKE_ACCESS_KEY=$access_key"
exit 0
```

Equivalent-exposure check at the base revision: the `tests/` tree contains `tests/s3-smoke/`
(a manual loopback S3 smoke with no benchmark metric or row vocabulary) and `tests/time/Check.lean`
(fixed timestamp formatting checks, not transfer throughput/latency/CPU/memory rows); the base-tree
grep above found no benchmark row vocabulary (`BENCHMARK_`, `throughput_mib_s`, `peak_rss_kib`,
`latency_min_ms`) or alternate harness name outside `ROADMAP.md`. No equivalent benchmark boundary
exists under another name at the base revision.

## Mock/fixture shape

No separate fixture file is used. The controlled local service is the locked nixpkgs RustFS package
started by `tests/benchmark/run.sh` on `127.0.0.1` in a fresh temporary volume with explicit
non-production credentials and region and clean server/client environments. The scenarios supply
small `BENCHMARK_*` overrides through the invocation environment; source and destination files are
real temporary files under the script's artifact directory. `D7B1` and `D7B2` clear inherited
`BENCHMARK_COALESCE_CHUNK_SIZE` with `env -u` before applying scenario-specific variables so the
manual coalescing setting is unset for both.

## Paths and focused command

- Scenario text: `tests/benchmark/Benchmark.contract.md`
- Scenario runner: `tests/benchmark/contract.sh`
- Focused command, from the repository root:
  `nix develop path:$PWD -c tests/benchmark/contract.sh`

## Scenarios

### D7B1 — Loopback rows have the promised schema and verified transfers

- **Actor:** a repository operator running the loopback transfer benchmark from the repository
  root in the dev shell.
- **Boundary:** invocation of `tests/benchmark/run.sh` from the repository root in the dev shell
  and its structured stdout rows and exit status; the script starts the pinned loopback RustFS
  service and runs one `blob-transfer-benchmark` process per requested mode and direction.
- **Given:** the dev shell with decoy ambient AWS/GCS variables set to non-cloud values
  `AWS_ACCESS_KEY_ID=decoy-aws-access-key`, `AWS_SECRET_ACCESS_KEY=decoy-aws-secret-key`,
  `AWS_ENDPOINT_URL=http://127.0.0.1:1`, `GCS_BUCKET=decoy-gcs-bucket`,
  `GOOGLE_CLOUD_PROJECT=decoy-google-project`, with `BENCHMARK_COALESCE_CHUNK_SIZE` unset
  (`env -u`), and small overrides
  `BENCHMARK_BYTES=262144 BENCHMARK_ITERATIONS=1 BENCHMARK_CHUNK_SIZE=131072
  BENCHMARK_CONCURRENCY=1 BENCHMARK_PART_SIZE=131072 BENCHMARK_MULTIPART_THRESHOLD=1048576`;
  default modes and directions (`std,leanin` and `download,upload`).
- **When:** the operator invokes `tests/benchmark/run.sh` once from the repository root.
- **Then:**
  1. The process exits 0.
  2. Stdout contains exactly four `BENCHMARK` rows, one for each mode and direction in
     `{std, leanin} × {download, upload}`: keys `std/download`, `std/upload`, `leanin/download`,
     `leanin/upload`, each present once with no duplicates and no extra row key.
  3. Each `BENCHMARK` row is parsed into structured `key=value` fields: every token after the
     `BENCHMARK` marker has the form `key=value`, no field key repeats, and all of `route`, `mode`,
     `direction`, `bytes`, `iterations`, `bytes_total`, `wall_ns`, `wall_ms`, `throughput_mib_s`,
     `latency_min_ms`, `latency_median_ms`, `latency_max_ms`, `cpu_user_ms`, `cpu_sys_ms`,
     `peak_rss_kib`, `verified`, `status`, and `coalesce` are present with nonempty values.
  4. Each row's `mode` binds to the row key's mode and its `direction` binds to the row key's
     direction; its `route` binds to the expected public route for that pair:
     - `std/download` → `Blob.Transfer.Std.downloadObjectToFile`
     - `std/upload` → `Blob.Transfer.Std.uploadFileToObject`
     - `leanin/download` → `Blob.Transfer.Leanin.download`
     - `leanin/upload` → `Blob.Transfer.Leanin.uploadFile`
     Each `std/*` row's `coalesce` field is exactly `std`; each `leanin/*` row's `coalesce`
     field is exactly `none` (coalescing unset in the invocation).
  5. Each row's numeric fields satisfy the configured and structural relations: `bytes = 262144`,
     `iterations = 1`, and `bytes_total = bytes × iterations = 262144`; `wall_ns` is a positive
     integer; `wall_ms` and `throughput_mib_s` are positive finite decimals (plain decimal notation,
     not negative, zero, or non-numeric); `latency_min_ms ≤ latency_median_ms ≤ latency_max_ms`,
     each a finite nonnegative decimal; `cpu_user_ms` and `cpu_sys_ms` are finite nonnegative
     decimals; `peak_rss_kib` is a positive integer.
  6. Each row reports `verified=PASS` and `status=PASS`.
  7. The decoy credential values `decoy-aws-access-key` and `decoy-aws-secret-key` do not appear
     in the emitted output (stdout or stderr).
  8. No minimum throughput, maximum latency, or other timing threshold is asserted; timing fields
     are constrained only by the structural and positive relations above.
- **Why:** the loopback default must produce one verified, correctly attributed structured row per
  public transfer route with complete metrics, while isolating the loopback run from ambient cloud
  settings.
- **Reachability:** `new surface` for the baseline row-schema boundary recorded under "Base
  revision observation"; at base revision `08510d76746e532b13625c4868c6be724410ea70` the
  boundary exists and the coalesce row field is changed behavior with the assertion red recorded
  above.

### D7B2 — Invalid benchmark configuration is refused before any benchmark row

- **Actor:** a repository operator running the loopback transfer benchmark from the repository
  root in the dev shell.
- **Boundary:** invocation of `tests/benchmark/run.sh` from the repository root in the dev shell,
  its exit status, stdout, and failure output.
- **Given:** the dev shell, `BENCHMARK_MODES=bogus`, and `BENCHMARK_COALESCE_CHUNK_SIZE` unset
  (`env -u`).
- **When:** the operator invokes `tests/benchmark/run.sh` once from the repository root.
- **Then:**
  1. The process exits nonzero.
  2. Stdout contains no `BENCHMARK` row.
  3. The failure output names the refused configuration with the exact line
     `FAIL benchmark config.modes reason=unknown mode 'bogus'`.
- **Why:** an unknown mode selection must be refused as a configuration failure rather than
  producing a benchmark row or contacting the transfer service.
- **Reachability:** `new surface`; absent boundary recorded under "Base revision observation".
