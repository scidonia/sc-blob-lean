#!/usr/bin/env bash
# Compile the pooled loopback peer, build the pooled contract executable, and run it.
#
# Run this from the repository dev shell:
#   nix develop path:$PWD -c tests/transport-leanin-pooled/run.sh
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
mkdir -p "$repo_root/.lake/build"
artifacts=$(mktemp -d "$repo_root/.lake/build/blob-transport-leanin-pooled-check.XXXXXX")
trap 'rm -rf "$artifacts"' EXIT

cc -O2 -std=c11 -Wall -Wextra \
  -o "$artifacts/blob-transport-leanin-pooled-peer" "$repo_root/tests/transport-leanin-pooled/peer.c"

cd "$repo_root/tests/transport-leanin-pooled"
lake build blob-transport-leanin-pooled-check
lake exe blob-transport-leanin-pooled-check "$artifacts/blob-transport-leanin-pooled-peer"
