#!/usr/bin/env bash
# Compile the loopback peer, build the download contract executable, and run it.
#
# Run this from the repository dev shell:
#   nix develop path:$PWD -c tests/transfer-leanin-download/run.sh
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
mkdir -p "$repo_root/.lake/build"
artifacts=$(mktemp -d "$repo_root/.lake/build/blob-transfer-leanin-download-check.XXXXXX")
trap 'rm -rf "$artifacts"' EXIT

cc -O2 -std=c11 -Wall -Wextra \
  -o "$artifacts/blob-transfer-leanin-download-peer" "$repo_root/tests/transfer-leanin-download/peer.c"

cd "$repo_root/tests/transfer-leanin-download"
lake build blob-transfer-leanin-download-check
lake exe blob-transfer-leanin-download-check "$artifacts/blob-transfer-leanin-download-peer"
lake build blob-transfer-leanin-seam-check
lake exe blob-transfer-leanin-seam-check \
  "$artifacts/blob-transfer-leanin-download-peer" \
  "$repo_root/Blob/Telemetry.lean" \
  "$repo_root/Blob.lean"
lake build blob-transfer-leanin-download-telemetry-check
lake exe blob-transfer-leanin-download-telemetry-check \
  "$artifacts/blob-transfer-leanin-download-peer"
"$repo_root/tests/transfer-leanin-download/write-count.sh" "$artifacts/blob-transfer-leanin-download-peer"
