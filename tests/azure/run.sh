#!/usr/bin/env bash
# Build the scripted loopback peer and the Azure consumer contract executable, run the
# operation cases against the peer, then compile the separate `SasUrl` opacity probe and
# report its status and diagnostic directly.
#
# Run this from the repository root:
#   GIT_ALLOW_PROTOCOL=file nix develop path:$PWD -c tests/azure/run.sh
#
# The script also exports GIT_ALLOW_PROTOCOL=file, so a bare invocation inside the dev shell
# cannot fetch a dependency remotely.
#
# The peer binds only 127.0.0.1 on an ephemeral port. The capture directory is a temporary
# directory under `.lake/build` and is removed on exit; captures hold no Authorization, SAS
# signature, or complete signed URL.
set -euo pipefail
export GIT_ALLOW_PROTOCOL=file

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
mkdir -p "$repo_root/.lake/build"
artifacts=$(mktemp -d "$repo_root/.lake/build/blob-azure-contract.XXXXXX")
trap 'rm -rf "$artifacts"' EXIT

cc -O2 -std=c11 -Wall -Wextra \
  -o "$artifacts/blob-azure-peer" "$repo_root/tests/azure/peer.c"

fixtures="$repo_root/tests/azure/fixtures"

cd "$repo_root/tests/azure"
lake build blob-azure-contract blob-azure-listblobs-contract

status=0
lake exe blob-azure-contract \
  "$artifacts/blob-azure-peer" "$artifacts" "$fixtures" || status=$?
echo "azure-contract exit status: $status"

lake exe blob-azure-listblobs-contract \
  "$artifacts/blob-azure-peer" "$artifacts" "$fixtures" || status=$?
echo "azure-listblobs-contract exit status: $status"

# The opacity probe is its own target. Its expected rejection is a compile error, so its build
# status and diagnostic are reported verbatim and are not piped through a filter.
probe_log="$artifacts/sasurl-probe.log"
if lake build blob-azure-sasurl-probe >"$probe_log" 2>&1; then
  echo "PROBE-PASS SasUrl opacity guard held"
else
  echo "PROBE-FAIL SasUrl opacity guard did not hold; diagnostic follows"
  cat "$probe_log"
  status=1
fi

exit "$status"
