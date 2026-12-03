#!/usr/bin/env bash
# Build the downstream multipart consumers and the local loopback peer, then run the planning
# checks and the lifecycle checks against the peer.
#
# Run this from the repository dev shell:
#   nix develop path:$PWD -c tests/s3-multipart/run.sh
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
mkdir -p "$repo_root/.lake/build"
artifacts=$(mktemp -d "$repo_root/.lake/build/blob-s3-multipart-contract.XXXXXX")
trap 'rm -rf "$artifacts"' EXIT

cc -O2 -std=c11 -Wall -Wextra \
  -o "$artifacts/blob-s3-multipart-peer" "$repo_root/tests/s3-multipart/peer.c"

cd "$repo_root/tests/s3-multipart"
lake build «blob-s3-multipart-contract»
lake exe «blob-s3-multipart-contract»
lake build «blob-s3-multipart-lifecycle»
lake exe «blob-s3-multipart-lifecycle» "$artifacts/blob-s3-multipart-peer" "$artifacts"
