# Transfer benchmark GCS opt-in lane contracts (GCS1–GCS4)

These scenarios state what a repository operator observes at the public boundary of
`tests/benchmark/run.sh`, invoked from the repository root in the dev shell to select or configure
the optional GCS lane. The lane is reachable only through `BENCHMARK_GCS=1`; the refusal paths run
before any compile/build, RustFS resolution or start, client creation, or network contact. No
scenario contacts a real GCS endpoint, public network, or external service. Test invocation
identifiers are decoy strings and the endpoint in the malformed-endpoint scenario is a non-routable
`ftp://` value.

Every invocation in these scenarios includes the small bounded benchmark overrides
`BENCHMARK_BYTES=262144 BENCHMARK_ITERATIONS=1 BENCHMARK_CHUNK_SIZE=131072
BENCHMARK_CONCURRENCY=1 BENCHMARK_PART_SIZE=131072 BENCHMARK_MULTIPART_THRESHOLD=1048576`
so that an implementation without the GCS refusal that falls through to the default loopback path
remains bounded. The scenario runner `tests/benchmark/gcs-contract.sh` invokes
`tests/benchmark/run.sh` from the repository root for each scenario, captures exit status, stdout,
and stderr in a temporary directory removed on exit, prints one `PASS` or `FAIL` line per
assertion, and exits nonzero on any mismatch.

## Base revision observation

The scenario invocation boundary `tests/benchmark/run.sh` exists at the pre-slice base revision
`4078a900be69747c37c8984693e58117f4accc0b`, so this is changed behavior at an existing boundary
and the reachability is `red`. The base script has no GCS opt-in branch: it ignores the GCS
variables and follows the default loopback configuration, build, and RustFS path.

Absence of the GCS lane in the base script:

```
$ git show 4078a900be69747c37c8984693e58117f4accc0b:tests/benchmark/run.sh \
    | grep -n -E 'BENCHMARK_GCS|gcs_lane|parse_gcs_endpoint'
exit 1 (no matches)
```

Detector-validity control on the same `git show | grep` detector and the same base script:

```
$ git show 4078a900be69747c37c8984693e58117f4accc0b:tests/benchmark/run.sh \
    | grep -n 'BENCHMARK_MODES'
22:#   BENCHMARK_MODES=std,leanin          comma-separated modes
81:modes=${BENCHMARK_MODES:-std,leanin}
exit 0
$ git cat-file -e 4078a900be69747c37c8984693e58117f4accc0b:tests/benchmark/run.sh
exit 0
```

Base behavior anchors: base `run.sh` line 81 defines `modes=${BENCHMARK_MODES:-std,leanin}`, line
84 validates numeric configuration, line 118 runs `lake build blob-transfer-benchmark`, and line
128 resolves the locked RustFS package. With `BENCHMARK_GCS=1`, the base ignores the GCS variables
and follows the default loopback path (configuration validation, build, RustFS, rows) instead of
the required GCS refusal; if the host lacks RustFS it instead fails at `server.binary`, still not
the required `config.BENCHMARK_GCS_*` refusal. In either case each scenario's own assertions on the
nonzero refusal and exact refusal line fail against the base.

Equivalent exposure: no other GCS opt-in or refusal path exists in the base script (the grep above
and the base tree's `tests/benchmark/run.sh`); this is not a vacuous pass and not a new surface.

## Mock/fixture shape

No separate fixture file is used and no external service or real network is contacted. The
scenario runner invokes `tests/benchmark/run.sh` with an explicit environment that clears any
inherited `BENCHMARK_GCS*` variables and sets only the scenario's decoy values plus the small
bounded overrides. During the pre-fix red reconstruction only, the base script may fall through to
its loopback RustFS fixture (temporary volume, non-production credentials, loopback only), bounded
by those overrides; it never reaches GCS. Refusal paths exit before any build, server, client, or
network action.

## Paths and focused command

- Scenario text: `tests/benchmark/GcsLane.contract.md`
- Scenario runner: `tests/benchmark/gcs-contract.sh`
- Focused command, from the repository root:
  `nix develop path:$PWD -c tests/benchmark/gcs-contract.sh`

## Scenarios

### GCS1 — Missing bucket is refused at opt-in

- **Actor:** a repository operator running the transfer benchmark script from the repository root
  in the dev shell to select or configure the optional GCS lane.
- **Boundary:** invocation of `tests/benchmark/run.sh` with explicit `BENCHMARK_GCS*` environment
  variables, and its exit status, stdout rows, and failure output.
- **Given:** `BENCHMARK_GCS=1`, none of `BENCHMARK_GCS_BUCKET`, `BENCHMARK_GCS_ACCESS_KEY`, or
  `BENCHMARK_GCS_SECRET_KEY` set, and the small bounded benchmark overrides.
- **When:** the operator invokes `tests/benchmark/run.sh` once from the repository root.
- **Then:**
  1. The process exits nonzero.
  2. Stdout contains no `BENCHMARK` row.
  3. The failure output (stdout or stderr) contains the exact line
     `FAIL benchmark config.BENCHMARK_GCS_BUCKET reason=missing required environment variable BENCHMARK_GCS_BUCKET`.
- **Why:** selecting the GCS lane without a bucket must be refused naming the missing variable
  before any build, server start, client creation, or network contact.
- **Reachability:** `red` at pre-slice base `4078a900be69747c37c8984693e58117f4accc0b`; base
  observation under "Base revision observation".

### GCS2 — Missing access key is refused after the bucket

- **Actor:** a repository operator running the transfer benchmark script from the repository root
  in the dev shell to select or configure the optional GCS lane.
- **Boundary:** invocation of `tests/benchmark/run.sh` with explicit `BENCHMARK_GCS*` environment
  variables, and its exit status, stdout rows, and failure output.
- **Given:** `BENCHMARK_GCS=1`, `BENCHMARK_GCS_BUCKET=decoy-bucket`, neither
  `BENCHMARK_GCS_ACCESS_KEY` nor `BENCHMARK_GCS_SECRET_KEY` set, and the small bounded benchmark
  overrides.
- **When:** the operator invokes `tests/benchmark/run.sh` once from the repository root.
- **Then:**
  1. The process exits nonzero.
  2. Stdout contains no `BENCHMARK` row.
  3. The failure output (stdout or stderr) contains the exact line
     `FAIL benchmark config.BENCHMARK_GCS_ACCESS_KEY reason=missing required environment variable BENCHMARK_GCS_ACCESS_KEY`.
- **Why:** selecting the GCS lane with a bucket but no access key must be refused naming the
  missing access key before any build, server start, client creation, or network contact.
- **Reachability:** `red` at pre-slice base `4078a900be69747c37c8984693e58117f4accc0b`; base
  observation under "Base revision observation".

### GCS3 — Missing secret key is refused after bucket and access key

- **Actor:** a repository operator running the transfer benchmark script from the repository root
  in the dev shell to select or configure the optional GCS lane.
- **Boundary:** invocation of `tests/benchmark/run.sh` with explicit `BENCHMARK_GCS*` environment
  variables, and its exit status, stdout rows, and failure output.
- **Given:** `BENCHMARK_GCS=1`, `BENCHMARK_GCS_BUCKET=decoy-bucket`,
  `BENCHMARK_GCS_ACCESS_KEY=decoy-access-key`, `BENCHMARK_GCS_SECRET_KEY` unset, and the small
  bounded benchmark overrides.
- **When:** the operator invokes `tests/benchmark/run.sh` once from the repository root.
- **Then:**
  1. The process exits nonzero.
  2. Stdout contains no `BENCHMARK` row.
  3. The failure output (stdout or stderr) contains the exact line
     `FAIL benchmark config.BENCHMARK_GCS_SECRET_KEY reason=missing required environment variable BENCHMARK_GCS_SECRET_KEY`.
- **Why:** selecting the GCS lane with a bucket and access key but no secret key must be refused
  naming the missing secret key before any build, server start, client creation, or network
  contact.
- **Reachability:** `red` at pre-slice base `4078a900be69747c37c8984693e58117f4accc0b`; base
  observation under "Base revision observation".

### GCS4 — Malformed endpoint is refused without contacting a GCS endpoint

- **Actor:** a repository operator running the transfer benchmark script from the repository root
  in the dev shell to select or configure the optional GCS lane.
- **Boundary:** invocation of `tests/benchmark/run.sh` with explicit `BENCHMARK_GCS*` environment
  variables, and its exit status, stdout rows, and failure output.
- **Given:** `BENCHMARK_GCS=1`, `BENCHMARK_GCS_BUCKET=decoy-bucket`,
  `BENCHMARK_GCS_ACCESS_KEY=decoy-access-key`,
  `BENCHMARK_GCS_SECRET_KEY=decoy-secret-key`, `BENCHMARK_GCS_ENDPOINT=ftp://example.invalid`, and
  the small bounded benchmark overrides.
- **When:** the operator invokes `tests/benchmark/run.sh` once from the repository root.
- **Then:**
  1. The process exits nonzero.
  2. Stdout contains no `BENCHMARK` row.
  3. The failure output (stdout or stderr) contains the exact line
     `FAIL benchmark config.BENCHMARK_GCS_ENDPOINT reason=endpoint must be http(s)://host[:port]`.
  4. Neither `decoy-access-key` nor `decoy-secret-key` appears in stdout or stderr.
- **Why:** a malformed GCS endpoint must be refused before any network contact, and the refusal
  must not disclose the supplied credential material.
- **Reachability:** `red` at pre-slice base `4078a900be69747c37c8984693e58117f4accc0b`; base
  observation under "Base revision observation".
