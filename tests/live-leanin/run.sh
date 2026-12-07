#!/usr/bin/env bash
# Live interop over the LeanIn transport. Manual and gated: not CI.
set -euo pipefail
repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
env_file="$repo_root/.env"
azure_env="${AZURE_ENV_FILE:-$env_file}"
if [[ -f "$env_file" ]]; then
  set -a; . "$env_file"; set +a
fi
if [[ -f "$azure_env" && "$azure_env" != "$env_file" ]]; then
  set -a; . "$azure_env"; set +a
fi
export SSL_CERT_FILE="${SSL_CERT_FILE:-/etc/ssl/certs/ca-certificates.crt}"
export GIT_ALLOW_PROTOCOL=file
cd "$repo_root/tests/live-leanin"
lake build live-leanin
lake exe live-leanin
