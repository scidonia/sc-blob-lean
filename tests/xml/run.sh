#!/usr/bin/env bash
# Run every kept XML reader and S3 error check in this directory.
#
# Each check is a standalone Lean file that prints one PASS or FAIL line and exits nonzero on a
# mismatch. The script stops only after every check has run, so one failure does not hide the
# others. The library is rebuilt first so the checks observe the current sources.
set -u -o pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.." || exit 1

if ! lake build Blob; then
  echo "the Blob library did not build" >&2
  exit 1
fi

checks=(
  tests/xml/S3ErrorDocument.lean
  tests/xml/S3ErrorRefusal.lean
  tests/xml/S3ErrorTable.lean
  tests/xml/S3InvalidField.lean
  tests/xml/S3Limits.lean
  tests/xml/S3ListAllMyBucketsResult.lean
  tests/xml/S3ListBucketResult.lean
  tests/xml/S3MalformedDocument.lean
  tests/xml/S3RefusedConstructs.lean
  tests/xml/S3TruncatedListWithoutToken.lean
)

status=0
failed=()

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

if [ "$status" -ne 0 ]; then
  printf 'FAILED (%d of %d): %s\n' "${#failed[@]}" "${#checks[@]}" "${failed[*]}" >&2
fi

exit "$status"
