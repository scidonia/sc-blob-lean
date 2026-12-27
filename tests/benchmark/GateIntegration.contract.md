# Repository gate integration contract (GATE1)

This scenario states what a repository operator observes at the public boundary of
`tests/gate/run.sh`, invoked from the repository root in the dev shell. The gate builds the
library and check executables, runs the axiom audits and IAM vector, runs the existing loopback
suites (`tests/{azure-auth,azure,driver,provider,s3-list,s3-multipart,s3-object,transport,xml}/run.sh`,
with `tests/driver/run.sh --all`), then runs `packages/transfer-leanin/check/run.sh`, the transfer
suites `tests/{transfer-plan,transfer-std,transfer-leanin-download,transfer-leanin-upload,transport-leanin-pooled,transport-leanin-async}/run.sh`,
and the loopback benchmark smoke with small bounded overrides
`BENCHMARK_BYTES=262144 BENCHMARK_ITERATIONS=1 BENCHMARK_CHUNK_SIZE=131072
BENCHMARK_CONCURRENCY=1 BENCHMARK_PART_SIZE=131072 BENCHMARK_MULTIPART_THRESHOLD=1048576`.

The gate's own scripted loopback peers and the pinned nixpkgs RustFS service started by
`tests/benchmark/run.sh` on `127.0.0.1` in a temporary volume with non-production credentials are
the controlled fixtures. No real cloud endpoint, model, public network, or fixed timing threshold
is involved.

## Base revision observation

The gate invocation boundary `tests/gate/run.sh` exists at the pre-slice base revision
`f055f854ac8aa494defc8296f51626ff60f0df3e`, so this is changed behavior at an existing boundary and
the reachability is `red`. The base gate runs the existing build/audit/suite steps and exits 0
without invoking the transfer suites or the benchmark smoke.

Absence of transfer and benchmark steps in the base gate:

```
$ git show f055f854ac8aa494defc8296f51626ff60f0df3e:tests/gate/run.sh \
    | grep -n -E 'transfer|benchmark'
exit 1 (no matches)
```

Base inventory: the base gate consists of `lake build` through `lake exe iam-vector-check` and the
existing suite loop
`for suite in tests/{azure-auth,azure,driver,provider,s3-list,s3-multipart,s3-object,transport,xml}/run.sh; do`
with its `tests/driver/run.sh --all` branch, ending after that loop at line 26.

Detector-validity control on the same `git show | grep` detector at the base revision:

```
$ git show f055f854ac8aa494defc8296f51626ff60f0df3e:tests/gate/run.sh \
    | grep -n -E 'driver/run.sh --all|for suite in'
21:for suite in tests/{azure-auth,azure,driver,provider,s3-list,s3-multipart,s3-object,transport,xml}/run.sh; do
exit 0
```

Path-existence detector `git cat-file -e` at the base revision: exits 0 for the gate script
`tests/gate/run.sh` and for every added step's script:
`packages/transfer-leanin/check/run.sh`, `tests/benchmark/run.sh`,
`tests/transfer-plan/run.sh`, `tests/transfer-std/run.sh`,
`tests/transfer-leanin-download/run.sh`, `tests/transfer-leanin-upload/run.sh`, and
`tests/transport-leanin-pooled/run.sh`. Both the gate and the transfer/benchmark scripts exist at
the base; only the gate's invocation of them is absent.

Equivalent exposure: no other gate script or path invokes the transfer suites or the benchmark
smoke at the base (the base-gate grep above is empty). The transfer scripts exist but are absent
from the gate, so this is an omission at an existing boundary, not a missing subject prerequisite
and not a `new surface`.

Expected failure against the base: `tests/gate/run.sh` exits 0 after the existing
build/audit/existing-suite steps and prints no transfer-suite markers or `BENCHMARK` rows, so the
GATE1 assertions on `PASS XFER1.write.offset-0` and the four benchmark rows fail at the
assertion. For the red reconstruction, the isolated `f055...` tree may carry untracked `.lake`
build caches materialized from the worktree so the gate's build and existing suites run without a
cache miss; its tracked source remains exactly `f055...`, and the observation is the gate's output
assertions rather than a clean-build claim.

## Mock/fixture shape

No separate fixture file is created. The gate's scripted loopback peers and the pinned nixpkgs
RustFS service started by the benchmark smoke on `127.0.0.1` in a temporary volume with explicit
non-production credentials and clean environments are the controlled local fixtures. The benchmark
smoke receives the bounded `BENCHMARK_*` overrides above so the gate runs four small rows in
seconds; the gate script owns its temporary artifact cleanup.

## Paths and focused command

- Scenario text: `tests/benchmark/GateIntegration.contract.md`
- Focused command, from the repository root, runs the full gate and asserts its required markers
  and benchmark rows:

```bash
nix develop path:$PWD -c bash -c 'set -euo pipefail
out=$(tests/gate/run.sh 2>&1)
printf "%s\n" "$out"
printf "%s\n" "$out" | grep -Fx "PASS XFER1.write.offset-0" >/dev/null
printf "%s\n" "$out" | grep -Fx "PASS transfer-plan suite" >/dev/null
printf "%s\n" "$out" | grep -Fx "PASS import detector: BlobTransferStd.lean is free of Std.Async and LeanIn imports" >/dev/null
printf "%s\n" "$out" | grep -E "^PASS DL1" >/dev/null
printf "%s\n" "$out" | grep -E "^PASS UP1" >/dev/null
printf "%s\n" "$out" | grep -E "^PASS POOL1" >/dev/null
mapfile -t rows < <(printf "%s\n" "$out" | grep "^BENCHMARK " || true)
[ "${#rows[@]}" -eq 4 ]
for m in std leanin; do
  for d in download upload; do
    printf "%s\n" "${rows[@]}" | grep -F "mode=$m direction=$d " >/dev/null || exit 1
  done
done
for row in "${rows[@]}"; do
  printf "%s\n" "$row" | grep -F "bytes=262144 iterations=1 bytes_total=262144" >/dev/null || exit 1
  printf "%s\n" "$row" | grep -F "verified=PASS status=PASS" >/dev/null || exit 1
done'
```

## Scenarios

### GATE1 — Repository gate runs transfer suites and benchmark smoke

- **Actor:** a repository operator running the repository gate from the repository root in the
  dev shell.
- **Boundary:** invocation of `tests/gate/run.sh` from the repository root in the dev shell, which
  runs the build, check executable, axiom audits, IAM vector, existing loopback suites, the added
  transfer check and suites, and the benchmark smoke, observed through its exit status and
  stdout/stderr output.
- **Given:** the checkout contains the existing gate, the transfer check and suites, and the
  benchmark smoke.
- **When:** the operator runs `nix develop path:$PWD -c tests/gate/run.sh` from the repository
  root.
- **Then:**
  1. The process exits 0.
  2. Output contains the exact line `PASS XFER1.write.offset-0` from
     `packages/transfer-leanin/check/run.sh`.
  3. Output contains the exact line `PASS transfer-plan suite`.
  4. Output contains a `PASS` row from `tests/transfer-std/run.sh`, including the exact line
     `PASS import detector: BlobTransferStd.lean is free of Std.Async and LeanIn imports`.
  5. Output contains at least one line beginning `PASS DL1` from
     `tests/transfer-leanin-download/run.sh`.
  6. Output contains at least one line beginning `PASS UP1` from
     `tests/transfer-leanin-upload/run.sh`.
  7. Output contains at least one line beginning `PASS POOL1` from
     `tests/transport-leanin-pooled/run.sh`.
  8. Output contains exactly four `BENCHMARK` rows, one for each `mode × direction` combination in
     `{std, leanin} × {download, upload}`, each carrying
     `bytes=262144 iterations=1 bytes_total=262144` and `verified=PASS status=PASS`.
  9. The existing gate steps still run under `set -euo pipefail`: the run reaches and reports the
     added steps only if the prior build, audit, IAM, and existing-suite steps succeeded.
  10. No timing threshold is asserted; the benchmark rows are constrained only by the structural
      fields above.
- **Why:** the repository gate is the public boundary that must run every transfer check, suite,
  and the loopback benchmark smoke after the preserved existing steps, failing loudly on any
  missing or failed row rather than skipping.
- **Reachability:** `red` at pre-slice base `f055f854ac8aa494defc8296f51626ff60f0df3e`; base
  observation under "Base revision observation".
