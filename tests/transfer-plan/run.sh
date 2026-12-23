#!/usr/bin/env bash
# Run every transfer-plan check, the plan theorem axiom audit, and the runtime-free import
# detector.
#
# Each check is a standalone Lean file that prints one PASS or FAIL line and exits nonzero on a
# mismatch. The script runs every check before exiting, so one failure does not hide the others.
# The library is rebuilt first so the checks observe the current sources.
set -u -o pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd) || exit 1
cd "$repo_root" || exit 1

status=0
failed=()

if ! lake build Blob; then
  echo "the Blob library did not build" >&2
  status=1
  failed+=("lake build Blob")
fi

checks=(
  tests/transfer-plan/TP1.lean
  tests/transfer-plan/TP2.lean
  tests/transfer-plan/TP3.lean
  tests/transfer-plan/TP4.lean
  tests/transfer-plan/TP5.lean
  tests/transfer-plan/TypesCheck.lean
)

for check in "${checks[@]}"; do
  if [ ! -f "$check" ]; then
    echo "missing check: $check" >&2
    status=1
    failed+=("$check")
    continue
  fi
  printf '== %s\n' "$check"
  if ! lake env lean --run "$check"; then
    status=1
    failed+=("$check")
  fi
done

if [ ! -f tests/transfer-plan/AxiomAudit.lean ]; then
  echo "missing check: tests/transfer-plan/AxiomAudit.lean" >&2
  status=1
  failed+=("tests/transfer-plan/AxiomAudit.lean")
else
  printf '== %s\n' tests/transfer-plan/AxiomAudit.lean
  if ! lake env lean tests/transfer-plan/AxiomAudit.lean; then
    status=1
    failed+=("tests/transfer-plan/AxiomAudit.lean")
  fi
fi

# Runtime-free boundary: the transfer modules must not import a runtime or adapter module.
# The detector reads only import declarations; the affirmative control carries an adapter import
# and must be detected by the same grep before the transfer modules are reported clean.
forbidden='Std\.Async|LeanIn|BlobTransport|TransportStd|TransportLeanin'

detect_imports() {
  grep -nE "^[[:space:]]*import[[:space:]]+.*(${forbidden})"
}

if printf '%s\n' 'import LeanIn' | detect_imports >/dev/null; then
  echo "PASS boundary control: import LeanIn is detected"
else
  echo "FAIL boundary control: import LeanIn is not detected" >&2
  status=1
  failed+=("boundary control")
fi

boundary_files=(
  Blob/Transfer.lean
  Blob/Transfer/Plan.lean
)

for file in "${boundary_files[@]}"; do
  if [ ! -f "$file" ]; then
    echo "missing boundary file: $file" >&2
    status=1
    failed+=("boundary:$file")
    continue
  fi
  if matches=$(detect_imports "$file"); then
    echo "FAIL boundary: $file imports a runtime or adapter module" >&2
    printf '%s\n' "$matches" >&2
    status=1
    failed+=("boundary:$file")
  else
    echo "PASS boundary: $file imports no runtime or adapter module"
  fi
done

if [ "$status" -ne 0 ]; then
  printf 'FAILED (%d): %s\n' "${#failed[@]}" "${failed[*]}" >&2
else
  echo "PASS transfer-plan suite"
fi

exit "$status"
