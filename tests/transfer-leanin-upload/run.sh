#!/usr/bin/env bash
# Compile the upload loopback peer, build the upload contract executable, and run it.
#
# Run this from the repository dev shell:
#   nix develop path:$PWD -c tests/transfer-leanin-upload/run.sh
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
mkdir -p "$repo_root/.lake/build"
artifacts=$(mktemp -d "$repo_root/.lake/build/blob-transfer-leanin-upload-check.XXXXXX")
trap 'rm -rf "$artifacts"' EXIT

cc -O2 -std=c11 -Wall -Wextra -pthread \
  -o "$artifacts/blob-transfer-leanin-upload-peer" \
  "$repo_root/tests/transfer-leanin-upload/peer.c"

cd "$repo_root/tests/transfer-leanin-upload"
lake build blob-transfer-leanin-upload-check
lake exe blob-transfer-leanin-upload-check \
  "$artifacts/blob-transfer-leanin-upload-peer" "$artifacts"
lake build blob-transfer-leanin-upload-telemetry-check
lake exe blob-transfer-leanin-upload-telemetry-check \
  "$artifacts/blob-transfer-leanin-upload-peer" "$artifacts"
