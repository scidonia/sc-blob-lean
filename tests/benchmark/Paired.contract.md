# Paired transfer comparison contracts (PR1–PR2)

These scenarios state what a repository operator observes at the public boundary of
`tests/benchmark/paired.sh`, invoked from the repository root in the dev shell. The script
measures the current tree's H1 baseline (`http1`, `retain=false`), H2 non-retaining with coalescing
off, and H2 non-retaining with coalescing on, and emits one structured `PAIRED` row per
revision × lane. When `--base <revision>` is supplied, it extracts the base revision with
`git archive` into an isolated temporary tree, builds it from the same local pinned dependency
checkouts, measures the base revision's H1 baseline and H2 non-retaining lanes in the same
loopback session, and pairs those pre-batching rows with the current batched-write rows. The rows
are printed on stdout as `PAIRED` lines with space-separated `key=value` fields.

The scenario runner `tests/benchmark/paired-contract.sh` invokes `tests/benchmark/paired.sh` from
the repository root for each scenario, parses each `PAIRED` line into structured key/value fields
(rejecting malformed tokens and duplicate keys), prints one `PASS` or `FAIL` line per assertion,
and exits nonzero on any mismatch. No scenario reaches a real cloud service, model, or public
network, and no timing, throughput, memory, write-count, or piece-count threshold or cross-lane
relation is asserted; timing fields are constrained only by structural and positive relations.

## Base revision observation

Reachability for both `PR1` and `PR2` is `new surface` at base revision
`8af56e219b6b03b38e74e50688626b281b4703a1`: the intended external boundary, a paired-comparison
harness at `tests/benchmark/paired.sh` emitting `PAIRED` rows, is genuinely absent at that
revision under any name, so there is no pre-change behavior to observe. The scenarios are
verified against the worktree that adds the boundary.

**Absence evidence** on the path-existence detector:

```
$ git cat-file -e 8af56e219b6b03b38e74e50688626b281b4703a1:tests/benchmark/paired.sh
fatal: path 'tests/benchmark/paired.sh' exists on disk, but not in '8af56e219b6b03b38e74e50688626b281b4703a1'
exit 128
```

Absence evidence on the search detector:

```
$ git grep -n -E -- '--base|PAIRED |BENCHMARK_PROBE_PIECES|paired\.sh' 8af56e219b6b03b38e74e50688626b281b4703a1 -- tests/benchmark
exit 1 (no matches)
```

**Detector-validity control** on the same path-existence and search detectors at the same base
revision:

```
$ git cat-file -e 8af56e219b6b03b38e74e50688626b281b4703a1:tests/benchmark/run.sh
exit 0
$ git grep -n 'BENCHMARK_LANE' 8af56e219b6b03b38e74e50688626b281b4703a1 -- tests/benchmark/run.sh
8af56e219b6b03b38e74e50688626b281b4703a1:tests/benchmark/run.sh:34:#   BENCHMARK_LANE=default|h2-nonretaining|h2-nonretaining-coalesce|h2-retaining|negotiate
8af56e219b6b03b38e74e50688626b281b4703a1:tests/benchmark/run.sh:190:lane=${BENCHMARK_LANE:-}
8af56e219b6b03b38e74e50688626b281b4703a1:tests/benchmark/run.sh:197:  *) fail "config.BENCHMARK_LANE reason=BENCHMARK_LANE must be default, h2-nonretaining, h2-nonretaining-coalesce, h2-retaining, or negotiate, got '$lane'" ;;
8af56e219b6b03b38e74e50688626b281b4703a1:tests/benchmark/run.sh:201:    fail "config.BENCHMARK_LANE reason=BENCHMARK_PROTOCOL and BENCHMARK_RETAIN must be unset when BENCHMARK_LANE is $lane"
8af56e219b6b03b38e74e50688626b281b4703a1:tests/benchmark/run.sh:206:        fail "config.BENCHMARK_LANE reason=BENCHMARK_COALESCE_CHUNK_SIZE must be unset or 0 when BENCHMARK_LANE is $lane"
8af56e219b6b03b38e74e50688626b281b4703a1:tests/benchmark/run.sh:211:        fail "config.BENCHMARK_LANE reason=BENCHMARK_LANE=h2-nonretaining requires BENCHMARK_BYTES > BENCHMARK_CHUNK_SIZE > 65535 and BENCHMARK_CONCURRENCY > 1, got bytes=$bytes chunk=$chunk_size concurrency=$concurrency"
8af56e219b6b03b38e74e50688626b281b4703a1:tests/benchmark/run.sh:221:        fail "config.BENCHMARK_LANE reason=BENCHMARK_LANE=h2-nonretaining-coalesce requires BENCHMARK_BYTES > BENCHMARK_CHUNK_SIZE > 65535 and BENCHMARK_CONCURRENCY > 1, got bytes=$bytes chunk=$chunk_size concurrency=$concurrency"
8af56e219b6b03b38e74e50688626b281b4703a1:tests/benchmark/run.sh:226:        fail "config.BENCHMARK_LANE reason=BENCHMARK_COALESCE_CHUNK_SIZE must be unset or 0 when BENCHMARK_LANE is $lane"
8af56e219b6b03b38e74e50688626b281b4703a1:tests/benchmark/run.sh:233:        fail "config.BENCHMARK_LANE reason=BENCHMARK_COALESCE_CHUNK_SIZE must be unset or 0 when BENCHMARK_LANE is $lane"
exit 0
```

**Equivalent-exposure check:** the base `tests/benchmark` tree contains:

```
$ git ls-tree -r --name-only 8af56e219b6b03b38e74e50688626b281b4703a1 -- tests/benchmark
tests/benchmark/Benchmark.contract.md
tests/benchmark/GateIntegration.contract.md
tests/benchmark/GcsLane.contract.md
tests/benchmark/ProtocolLanes.contract.md
tests/benchmark/TransferBenchmark.lean
tests/benchmark/contract.sh
tests/benchmark/gcs-contract.sh
tests/benchmark/lake-manifest.json
tests/benchmark/lakefile.lean
tests/benchmark/lean-toolchain
tests/benchmark/protocol-contract.sh
tests/benchmark/run.sh
tests/benchmark/rusage.c
```

No script or flag in `tests/benchmark` at the base revision accepts `--base`, emits `PAIRED` rows,
or exposes a piece probe; `tests/benchmark/run.sh` emits only `BENCHMARK` rows for one
mode × direction per invocation. Outside `tests/benchmark`, the base tree also contains
`tests/transfer-leanin-download/measure-loopback.sh` (`git cat-file -e
8af56e219b6b03b38e74e50688626b281b4703a1:tests/transfer-leanin-download/measure-loopback.sh` exits
0), which accepts `--base` but is a different boundary in a different suite: it emits
`MEASURE revision=<revision> protocol=<protocol> retain=false bytes=<n> writes=<n> wall_ms=<decimal> throughput_mib_s=<decimal>` rows (`measure-loopback.sh:342`), with no coalescing lanes, no
piece probe, and no `PAIRED` schema. It is not equivalent exposure to the `tests/benchmark`
paired-comparison boundary.

## Mock/fixture shape

No separate fixture file is used. The controlled local service is the locked nixpkgs RustFS package
started by `tests/benchmark/paired.sh` on `127.0.0.1` in a fresh temporary volume with explicit
non-production credentials and region, with server and client environments built from scratch
(`env -i`). The scenario runner supplies decoy ambient cloud settings and small bounded
`BENCHMARK_*` overrides through the invocation environment; the scenario clears every ambient
`BENCHMARK_*` variable before applying those values. The base pair run uses `git archive` of
`08510d76746e532b13625c4868c6be724410ea70` into an isolated temporary tree with the local pinned
dependency checkouts reused. The write count is an external detector (`strace -f -e trace=pwrite64
-y`) over a separate one-iteration run of the same executable. No external model, fixed clock, or
public network is used.

## Paths and focused command

- Scenario text: `tests/benchmark/Paired.contract.md`
- Scenario runner: `tests/benchmark/paired-contract.sh`
- Boundary script under test: `tests/benchmark/paired.sh`
- Focused command, from the repository root:
  `nix develop path:$PWD -c tests/benchmark/paired-contract.sh`

## Scenarios

### PR1 — Paired comparison emits current and base rows with bound fields

- **Actor:** a repository operator running the loopback paired transfer comparison from the
  repository root in the dev shell.
- **Boundary:** invocation of `tests/benchmark/paired.sh --base
  08510d76746e532b13625c4868c6be724410ea70` from the repository root with the explicit bounded
  environment and decoy ambient cloud settings below; the observable outcome is its exit status,
  stdout parsed as `PAIRED` key=value rows, and stderr.
- **Given:** a clean environment with every ambient `BENCHMARK_*` variable unset except the bounded
  overrides `BENCHMARK_BYTES=262144 BENCHMARK_ITERATIONS=1 BENCHMARK_CHUNK_SIZE=131072
  BENCHMARK_CONCURRENCY=2 BENCHMARK_PART_SIZE=131072 BENCHMARK_MULTIPART_THRESHOLD=1048576` (no
  `BENCHMARK_COALESCE_CHUNK_SIZE`), and decoy ambient cloud settings
  `AWS_ACCESS_KEY_ID=decoy-aws-access-key`, `AWS_SECRET_ACCESS_KEY=decoy-aws-secret-key`,
  `AWS_ENDPOINT_URL=http://127.0.0.1:1`, `GCS_BUCKET=decoy-gcs-bucket`,
  `GOOGLE_CLOUD_PROJECT=decoy-google-project`.
- **When:** the operator invokes `tests/benchmark/paired.sh --base
  08510d76746e532b13625c4868c6be724410ea70` once from the repository root.
- **Then:**
  1. The process exits 0.
  2. Stdout has exactly five `PAIRED` rows and no `BENCHMARK` rows; each `PAIRED` row is parsed as
     space-separated `key=value` tokens after the literal `PAIRED` marker with no malformed token
     and no duplicate key.
  3. Three current rows bind `revision` to the repository `HEAD` label (exact `git rev-parse HEAD`,
     suffixed `-dirty` when the worktree is dirty) and cover lanes `h1-baseline`,
     `h2-nonretaining`, and `h2-nonretaining-coalesce` exactly once each; two base rows bind
     `revision` to `08510d76746e532b13625c4868c6be724410ea70` and cover lanes `h1-baseline` and
     `h2-nonretaining` exactly once each; no other revision × lane rows appear.
  4. Every row has nonempty fields `revision`, `lane`, `protocol`, `retain`, `coalesce`, `bytes`,
     `iterations`, `bytes_total`, `wall_ms`, `throughput_mib_s`, `peak_rss_kib`, `writes`,
     `pieces`, `verified`, and `status`.
  5. Field bindings hold on every row: `h1-baseline` rows have `protocol=http1`; `h2-*` rows have
     `protocol=http2`; all rows have `retain=false`; `h1-baseline` and `h2-nonretaining` rows
     (current and base) have `coalesce=none`; the current `h2-nonretaining-coalesce` row has
     `coalesce=65536`; all rows have `bytes=262144`, `iterations=1`, `bytes_total=262144`,
     `verified=PASS`, and `status=PASS`.
  6. `writes` is a positive integer for all five rows; `pieces` is a positive integer for the three
     current rows and exactly `unavailable` for the two base rows.
  7. `wall_ms` and `throughput_mib_s` are positive finite decimals and `peak_rss_kib` is a positive
     integer for every row; no relation between lanes and no timing, throughput, memory,
     write-count, or piece-count threshold is asserted.
  8. The decoy credential values `decoy-aws-access-key` and `decoy-aws-secret-key` do not appear in
     stdout or stderr.
- **Why:** the paired comparison must run the H1 baseline and H2 non-retaining coalescing
  off/on lanes and pair current batched-write rows with pre-batching base rows in one loopback
  session, emitting verified attributed structured rows without a timing threshold.
- **Reachability:** `new surface`; absence evidence, detector-validity control, and equivalent
  exposure are recorded under "Base revision observation" at revision
  `8af56e219b6b03b38e74e50688626b281b4703a1`.

### PR2 — Invalid arguments and geometry are refused before any paired row

- **Actor:** a repository operator running the loopback paired transfer comparison from the
  repository root in the dev shell.
- **Boundary:** invocation of `tests/benchmark/paired.sh` from the repository root in the dev
  shell; the observable outcome is its exit status, stdout, and failure output.
- **Given:** a clean environment with every ambient `BENCHMARK_*` variable unset and the decoy
  ambient cloud settings `AWS_ACCESS_KEY_ID=decoy-aws-access-key`,
  `AWS_SECRET_ACCESS_KEY=decoy-aws-secret-key`, `AWS_ENDPOINT_URL=http://127.0.0.1:1`,
  `GCS_BUCKET=decoy-gcs-bucket`, `GOOGLE_CLOUD_PROJECT=decoy-google-project`, and three
  invocations:
  (a) `tests/benchmark/paired.sh --base not-a-revision`;
  (b) `tests/benchmark/paired.sh --bogus`;
  (c) `BENCHMARK_BYTES=131072 BENCHMARK_CHUNK_SIZE=131072 BENCHMARK_CONCURRENCY=2
  tests/benchmark/paired.sh`.
- **When:** each command runs once from the repository root.
- **Then:**
  1. Each invocation exits nonzero.
  2. Each invocation's stdout contains no `PAIRED` row and no `BENCHMARK` row.
  3. The failure output (stdout or stderr) of each invocation contains the exact line:
     (a) `FAIL paired config --base reason=revision 'not-a-revision' does not resolve to a commit`
     (b) `FAIL paired config argument reason=unknown argument '--bogus'`
     (c) `FAIL paired config.geometry reason=BENCHMARK_BYTES > BENCHMARK_CHUNK_SIZE > 65535 and BENCHMARK_CONCURRENCY > 1 are required, got bytes=131072 chunk=131072 concurrency=2`
- **Why:** invalid arguments and geometry must be refused before any build, server resolve or
  start, or emitted row.
- **Reachability:** `new surface`; absence evidence, detector-validity control, and equivalent
  exposure are recorded under "Base revision observation" at revision
  `8af56e219b6b03b38e74e50688626b281b4703a1`.
