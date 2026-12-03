#!/usr/bin/env bash
# Run the Azure Shared Key and service-SAS public-route contract: one downstream consumer
# program importing Blob.Azure.Auth and asserting the exact published strings, the known-key
# signatures, the duplicate-header refusals, the versioned zero-length forms, and the redacted
# representations.
#
# Run this from the repository dev shell:
#   nix develop path:$PWD -c ./tests/azure-auth/run.sh
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$repo_root/tests/azure-auth"

lake build blob-azure-auth-contract
lake exe blob-azure-auth-contract
