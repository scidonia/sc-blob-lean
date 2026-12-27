#!/usr/bin/env bash
# Compile the loopback peers, build the async contract executable, and run it.
#
# Run this from the repository dev shell:
#   nix develop path:$PWD -c tests/transport-leanin-async/run.sh
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
mkdir -p "$repo_root/.lake/build"
artifacts=$(mktemp -d "$repo_root/.lake/build/blob-transport-leanin-async-check.XXXXXX")
trap 'rm -rf "$artifacts"' EXIT

cc -O2 -std=c11 -Wall -Wextra \
  -o "$artifacts/blob-transport-leanin-async-peer" "$repo_root/tests/transport-leanin-async/peer.c"
cc -O2 -std=c11 -Wall -Wextra \
  -o "$artifacts/blob-transport-leanin-async-h2c-peer" "$repo_root/tests/transport-leanin-async/h2c_peer.c"

cd "$repo_root/tests/transport-leanin-async"
lake build blob-transport-leanin-async-check
lake exe blob-transport-leanin-async-check \
  "$artifacts/blob-transport-leanin-async-peer" \
  "$artifacts/blob-transport-leanin-async-h2c-peer"
