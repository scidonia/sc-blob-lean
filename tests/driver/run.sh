#!/usr/bin/env bash
# Build the driver loopback peer and the contract executable, then run the selected scenario.
#
# Run this from the repository dev shell:
#   nix develop path:$PWD -c tests/driver/run.sh --scenario S1
#   nix develop path:$PWD -c tests/driver/run.sh --all
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
mkdir -p "$repo_root/.lake/build"
artifacts=$(mktemp -d "$repo_root/.lake/build/blob-driver-contract.XXXXXX")
trap 'rm -rf "$artifacts"' EXIT

cc -O2 -std=c11 -Wall -Wextra \
  -o "$artifacts/blob-driver-peer" "$repo_root/tests/driver/peer.c"

cd "$repo_root/tests/driver"
lake build «blob-driver-contract»
lake exe «blob-driver-contract» "$artifacts/blob-driver-peer" "$artifacts" "$@"
