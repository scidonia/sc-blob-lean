#!/usr/bin/env bash
# Build and run one Azure facade route-contract case.
#
#   examples/azure/run-contract.sh AZF1|AZF2|AZF3|AZF4|AZF5|AZF6|AZF7|AZF8|AZF9|AZF10|AZF11
#
# Run this from the repository root in the dev shell:
#   GIT_ALLOW_PROTOCOL=file nix develop path:$PWD -c examples/azure/run-contract.sh AZF1
#
# Only the contract executable is built: the compile-only `FacadeConformance` library is not a
# dependency of it, so a conformance build cannot mask the selected case's assertion. The script
# also exports GIT_ALLOW_PROTOCOL=file, so a bare invocation inside the dev shell cannot fetch a
# dependency remotely.
#
# The scripted peer binds only 127.0.0.1 on an ephemeral port. Its capture is a temporary
# directory under `.lake/build`, removed on exit; it never holds Authorization, a SAS signature,
# or a complete signed URL. AZF4 is pure and starts no peer.
set -euo pipefail
export GIT_ALLOW_PROTOCOL=file

scenario="${1:-}"
case "$scenario" in
  AZF1) peer_mode=put ;;
  AZF2) peer_mode=roundtrip ;;
  AZF3) peer_mode=list ;;
  AZF4) peer_mode=pure ;;
  AZF5) peer_mode=sas-error ;;
  AZF6) peer_mode=head ;;
  AZF7) peer_mode=delete-blob ;;
  AZF8) peer_mode=upload ;;
  AZF9) peer_mode=create-container ;;
  AZF10) peer_mode=delete-container ;;
  AZF11) peer_mode=sas-read-error ;;
  *)
    echo "usage: run-contract.sh AZF1|AZF2|AZF3|AZF4|AZF5|AZF6|AZF7|AZF8|AZF9|AZF10|AZF11" >&2
    exit 2
    ;;
esac

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
mkdir -p "$repo_root/.lake/build"
artifacts=$(mktemp -d "$repo_root/.lake/build/blob-azure-facade-contract.XXXXXX")
trap 'rm -rf "$artifacts"' EXIT

fixtures="$repo_root/examples/azure/fixtures"
peer="$artifacts/blob-azure-facade-peer"
if [ "$scenario" != "AZF4" ]; then
  cc -O2 -std=c11 -Wall -Wextra \
    -o "$peer" "$repo_root/examples/azure/peer.c"
fi

cd "$repo_root/examples/azure"
lake build blob-azure-contract
lake exe blob-azure-contract "$scenario" "$peer_mode" "$peer" "$artifacts" "$fixtures"
