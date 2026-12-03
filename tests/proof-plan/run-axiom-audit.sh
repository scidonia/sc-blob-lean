#!/usr/bin/env bash
# Build the proof modules, then run the executable transitive-axiom audit over the multipart and
# listing theorems. The audit prints one PASS line per theorem and exits nonzero on a missing
# declaration, a non-theorem, `sorryAx`, or any axiom outside the allowed set.
#
# Run this from the repository root in the dev shell:
#   nix develop path:$PWD -c bash tests/proof-plan/run-axiom-audit.sh
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$repo_root"

# Refresh the oleans the audit reads so the result describes the current sources.
lake build Blob.Proof.Plan Blob.Proof.List

lake env lean tests/proof-plan/AxiomAudit.lean
