#!/usr/bin/env bash
# Compile the private provider peer, then build and run the provider and conditional-write
# contracts. Each executable prints one PASS or FAIL line per case and exits nonzero on a
# mismatch.
#
# Run this from the repository root in the dev shell:
#   nix develop path:$PWD -c tests/provider/run.sh
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
mkdir -p "$repo_root/.lake/build"
artifacts=$(mktemp -d "$repo_root/.lake/build/blob-provider-check.XXXXXX")
trap 'rm -rf "$artifacts"' EXIT

cc -O2 -std=c11 -Wall -Wextra \
  -o "$artifacts/blob-provider-peer" "$repo_root/tests/provider/peer.c"

cd "$repo_root/tests/provider"
lake build blob-provider-check blob-conditional-write-check
lake exe blob-provider-check "$artifacts/blob-provider-peer"
lake exe blob-conditional-write-check
