#!/usr/bin/env bash
# Build the B4-local loopback peer and the consumer contract executable, then run the
# object-operation contract against the peer.
#
# Run this from the repository dev shell:
#   nix develop path:$PWD -c tests/s3-object/run.sh
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
mkdir -p "$repo_root/.lake/build"
artifacts=$(mktemp -d "$repo_root/.lake/build/blob-s3-object-contract.XXXXXX")
trap 'rm -rf "$artifacts"' EXIT

cc -O2 -std=c11 -Wall -Wextra \
  -o "$artifacts/blob-s3-object-peer" "$repo_root/tests/s3-object/peer.c"

cd "$repo_root/tests/s3-object"
lake build «blob-s3-object-contract»
lake exe «blob-s3-object-contract» "$artifacts/blob-s3-object-peer" "$artifacts"
