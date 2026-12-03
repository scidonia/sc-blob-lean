#!/usr/bin/env bash
# Build the conformance module and the facade example, compile the loopback peer, then run the
# PUT/GET/LIST round trip and the presign rendering against it.
#
# Run this from the repository root in the dev shell:
#   nix develop path:$PWD -c examples/s3/run.sh
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
mkdir -p "$repo_root/.lake/build"
artifacts=$(mktemp -d "$repo_root/.lake/build/blob-s3-example.XXXXXX")
trap 'rm -rf "$artifacts"' EXIT

cc -O2 -std=c11 -Wall -Wextra \
  -o "$artifacts/blob-s3-example-peer" "$repo_root/examples/s3/peer.c"

cd "$repo_root/examples/s3"
lake build
lake exe «blob-s3-example» "$artifacts/blob-s3-example-peer"
