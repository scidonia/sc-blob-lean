#!/usr/bin/env bash
# Build and run the transfer-leanin package check.
#
# Run this from the repository dev shell:
#   nix develop path:$PWD -c packages/transfer-leanin/check/run.sh
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
cd "$repo_root/packages/transfer-leanin"
lake build blob-transfer-leanin-check
lake exe blob-transfer-leanin-check
