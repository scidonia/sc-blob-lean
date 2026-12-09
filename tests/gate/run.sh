#!/usr/bin/env bash
# The repository gate: the build, the check executable, both axiom audits, and the automatic
# loopback suites. The local RustFS smoke is a manual exercise and is not part of this gate.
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
