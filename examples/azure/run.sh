#!/usr/bin/env bash
# Build the conformance module and the facade example, compile the loopback peer,
# then run the PUT/GET/container-list round trip and the service-SAS rendering against it.
#
# Run this from the repository root in the dev shell:
#   GIT_ALLOW_PROTOCOL=file nix develop path:$PWD -c examples/azure/run.sh
set -euo pipefail
export GIT_ALLOW_PROTOCOL=file

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
mkdir -p "$repo_root/.lake/build"
artifacts=$(mktemp -d "$repo_root/.lake/build/blob-azure-example.XXXXXX")
trap 'rm -rf "$artifacts"' EXIT

cc -O2 -std=c11 -Wall -Wextra \
  -o "$artifacts/blob-azure-facade-peer" "$repo_root/examples/azure/peer.c"

fixtures="$repo_root/examples/azure/fixtures"

cd "$repo_root/examples/azure"
lake build
lake exe «blob-azure-example» "$artifacts/blob-azure-facade-peer" "$artifacts" "$fixtures"
