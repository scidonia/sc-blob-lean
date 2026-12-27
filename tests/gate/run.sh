#!/usr/bin/env bash
# The repository gate: the build, the check executable, both axiom audits, the automatic
# loopback suites, the transfer checks and suites, and the loopback benchmark smoke. The
# standalone tests/s3-smoke exercise remains manual and is not part of this gate.
#
# Run it from the repository root in the dev shell:
#   nix develop path:$PWD -c tests/gate/run.sh
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$repo_root"

lake build
lake build blob-spike-check
lake exe blob-spike-check

bash tests/proof-plan/run-axiom-audit.sh
lake env lean tests/proof-sigv4/AxiomAudit.lean
lake build iam-vector-check >/dev/null
lake exe iam-vector-check

for suite in tests/{azure-auth,azure,driver,provider,s3-list,s3-multipart,s3-object,transport,xml}/run.sh; do
  if [[ $suite == tests/driver/run.sh ]]; then
    "$suite" --all
  else
    "$suite"
  fi
done

bash packages/transfer-leanin/check/run.sh

for suite in tests/{transfer-plan,transfer-std,transfer-leanin-download,transfer-leanin-upload,transport-leanin-pooled,transport-leanin-async}/run.sh; do
  "$suite"
done

BENCHMARK_BYTES=262144 \
  BENCHMARK_ITERATIONS=1 \
  BENCHMARK_CHUNK_SIZE=131072 \
  BENCHMARK_CONCURRENCY=1 \
  BENCHMARK_PART_SIZE=131072 \
  BENCHMARK_MULTIPART_THRESHOLD=1048576 \
  tests/benchmark/run.sh
