#!/usr/bin/env bash
# Compile the loopback peers, build and run the downstream transfer contract, build and run the
# package-local check, and run the runtime-free/LeanIn-import detector with its affirmative
# control.
#
# Run this from the repository dev shell:
#   nix develop path:$PWD -c tests/transfer-std/run.sh
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
mkdir -p "$repo_root/.lake/build"
artifacts=$(mktemp -d "$repo_root/.lake/build/blob-transfer-check.XXXXXX")
trap 'rm -rf "$artifacts"' EXIT

cc -O2 -std=c11 -Wall -Wextra \
  -o "$artifacts/blob-transfer-contract-peer" "$repo_root/tests/transfer-std/peer.c"
cc -O2 -std=c11 -Wall -Wextra \
  -o "$artifacts/blob-transfer-std-peer" "$repo_root/packages/transfer-std/check/peer.c"

cd "$repo_root/tests/transfer-std"
lake build
lake exe blob-transfer-contract "$artifacts/blob-transfer-contract-peer"

cd "$repo_root/packages/transfer-std"
lake build
lake build blob-transfer-std-check
lake exe blob-transfer-std-check "$artifacts/blob-transfer-std-peer"

detector_pattern='Std\.Async|LeanIn|BlobTransportLeanin|TransportLeanin'
if ! printf 'import LeanIn\n' | grep -Eq "$detector_pattern"; then
  echo "import detector: the affirmative control was not detected" >&2
  exit 1
fi
if grep -Eq "$detector_pattern" "$repo_root/packages/transfer-std/BlobTransferStd.lean"; then
  echo "import detector: packages/transfer-std/BlobTransferStd.lean names a runtime or LeanIn module" >&2
  grep -En "$detector_pattern" "$repo_root/packages/transfer-std/BlobTransferStd.lean" >&2
  exit 1
fi
echo "PASS import detector: BlobTransferStd.lean is free of Std.Async and LeanIn imports"
