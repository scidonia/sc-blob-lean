#!/usr/bin/env bash
# Compile the shared loopback peer, run both package-local transport checks, then run the
# public-route contract: one consumer program importing BlobTransportStd and
# BlobTransportLeanin and driving Blob.Transport.buffered and Blob.Transport.streaming.
#
# Run this from the repository dev shell:
#   nix develop path:$PWD -c tests/transport/run.sh
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
mkdir -p "$repo_root/.lake/build"
artifacts=$(mktemp -d "$repo_root/.lake/build/blob-transport-check.XXXXXX")
trap 'rm -rf "$artifacts"' EXIT

cc -O2 -std=c11 -Wall -Wextra \
  -o "$artifacts/blob-transport-peer" "$repo_root/tests/peer/peer.c"

cd "$repo_root/packages/transport-std"
lake build blob-transport-std-check
lake exe blob-transport-std-check "$artifacts/blob-transport-peer"

cd "$repo_root/packages/transport-leanin"
lake build blob-transport-leanin-check
lake exe blob-transport-leanin-check "$artifacts/blob-transport-peer"

cd "$repo_root/tests/transport"
lake build blob-transport-route-check
lake exe blob-transport-route-check "$artifacts/blob-transport-peer"
