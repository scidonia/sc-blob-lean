#!/usr/bin/env bash
# Live provider interop for the blob client.
#
# Manual, gated exercise: real GCS (XML/S3), Cloudflare R2, and Azure Storage endpoints are
# contacted with the credentials in the repository's .env and the interop env file. This is not
# part of `lake build` and not a CI gate.
#
# Run from the repository root:
#   nix develop path:$PWD -c tests/live/run.sh
#
# Credentials are read from the environment; nothing here prints them. `AZURE_ENV_FILE` defaults
# to the interop env file created for this exercise.
set -euo pipefail
export GIT_ALLOW_PROTOCOL=file
export SSL_CERT_FILE="${SSL_CERT_FILE:-/etc/ssl/certs/ca-certificates.crt}"

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
env_file="$repo_root/.env"
azure_env="${AZURE_ENV_FILE:-$env_file}"
csek_env="${CSEK_ENV_FILE:-}"

if [[ -f "$env_file" ]]; then
  set -a
  # shellcheck disable=SC1090
  . "$env_file"
  set +a
fi
if [[ -f "$azure_env" && "$azure_env" != "$env_file" ]]; then
  set -a
  # shellcheck disable=SC1090
  . "$azure_env"
  set +a
fi
if [[ -n "$csek_env" && -f "$csek_env" ]]; then
  set -a
  # shellcheck disable=SC1090
  . "$csek_env"
  set +a
fi

cd "$repo_root/tests/live"
lake build live-interop
lake exe live-interop
