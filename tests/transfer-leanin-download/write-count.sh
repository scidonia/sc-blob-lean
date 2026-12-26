#!/usr/bin/env bash
# Observe process-level pwrite64 syscalls of the single-download consumer program for DL7.
#
# Run this from the repository dev shell, after the loopback peer is compiled:
#   nix develop path:$PWD -c tests/transfer-leanin-download/write-count.sh <peer-executable>
set -euo pipefail

strace=$(command -v strace || true)
if [ -z "$strace" ] && [ -x /run/current-system/sw/bin/strace ]; then
  strace=/run/current-system/sw/bin/strace
fi
if [ -z "$strace" ]; then
  echo "FAIL write-count: strace not found (looked on PATH and /run/current-system/sw/bin/strace)" >&2
  exit 1
fi

if [ "$#" -lt 1 ] || [ -z "$1" ]; then
  echo "FAIL write-count: usage: write-count.sh <peer-executable>" >&2
  exit 1
fi
peer=$1
if [ ! -x "$peer" ]; then
  echo "FAIL write-count: peer executable not found or not executable: $peer" >&2
  exit 1
fi

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
suite="$repo_root/tests/transfer-leanin-download"

cd "$suite"
lake build blob-transfer-leanin-download-write-count

program="$suite/.lake/build/bin/blob-transfer-leanin-download-write-count"
if [ ! -x "$program" ]; then
  echo "FAIL write-count: consumer program not found: $program" >&2
  exit 1
fi

failures=0
for mode in dl7-short good8; do
  dir=$(mktemp -d)
  trace="$dir/pwrite64.trace"
  log="$dir/program.out"
  dest="$dir/object.bin"
  temp="$dest.part"

  set +e
  "$strace" -f -e trace=pwrite64 -y -o "$trace" "$program" "$peer" "$mode" "$dest" >"$log" 2>&1
  status=$?
  set -e
  cat "$log"

  if [ "$status" -ne 0 ]; then
    echo "FAIL $mode program exit status: expected 0, observed $status"
    failures=$((failures + 1))
  fi
  if grep -q '^FAIL ' "$log"; then
    echo "FAIL $mode program printed a FAIL line"
    failures=$((failures + 1))
  fi

  count=$(grep -F -c -- "$temp" "$trace" || true)
  if [ "$mode" = "dl7-short" ]; then
    if [ "$count" -eq 0 ]; then
      echo "PASS $mode pwrite64 to $temp: expected 0, observed $count"
    else
      echo "FAIL $mode pwrite64 to $temp: expected 0, observed $count"
      failures=$((failures + 1))
    fi
  else
    if [ "$count" -ge 1 ]; then
      echo "PASS $mode pwrite64 to $temp: expected >= 1, observed $count"
    else
      echo "FAIL $mode pwrite64 to $temp: expected >= 1, observed $count"
      failures=$((failures + 1))
    fi
  fi

  rm -rf "$dir"
done

if [ "$failures" -ne 0 ]; then
  echo "$failures write-count checks failed"
  exit 1
fi
echo "write-count checks passed"
