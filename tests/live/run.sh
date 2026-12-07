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
#
# The retention and immutability probes need disposable provider resources. This script creates a
# temporary retention bucket with gcloud and a temporary immutable container with az, exports
# their names to the harness, and clears them in an exit trap. A missing CLI, project, or
# control-plane login skips that probe explicitly; a provisioning failure after those
# prerequisites are present fails the run, and the harness prints SKIP for an absent fixture.
set -euo pipefail
export GIT_ALLOW_PROTOCOL=file
export SSL_CERT_FILE="${SSL_CERT_FILE:-/etc/ssl/certs/ca-certificates.crt}"
export CLOUDSDK_CORE_DISABLE_PROMPTS=1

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

fixture_suffix="$(date -u +%Y%m%d%H%M%S)-$$"
gcs_retention_bucket=""
gcs_fixture_project=""
azure_fixture_container=""
azure_fixture_resource_group=""
azure_fixture_policy_created=0
fixture_failed=0

first_line() {
  printf '%s\n' "${1%%$'\n'*}"
}

cleanup() {
  local status=$?
  local cleanup_failed=0
  local etag=""
  set +e
  if [[ -n "$gcs_retention_bucket" ]]; then
    gcloud storage buckets update "gs://$gcs_retention_bucket" \
      --project="$gcs_fixture_project" --clear-retention-period --quiet >/dev/null 2>&1
    if gcloud storage rm --recursive --quiet "gs://$gcs_retention_bucket/" \
        --project="$gcs_fixture_project" >/dev/null 2>&1; then
      printf 'NOTE gcs retention fixture cleared: gs://%s\n' "$gcs_retention_bucket"
    else
      printf 'WARN gcs retention fixture cleanup incomplete: gs://%s\n' "$gcs_retention_bucket"
      cleanup_failed=1
    fi
  fi
  if [[ -n "$azure_fixture_container" ]]; then
    if ((azure_fixture_policy_created)); then
      etag="$(az storage container immutability-policy show \
          --account-name "$AZURE_STORAGE_ACCOUNT" \
          --resource-group "$azure_fixture_resource_group" \
          --container-name "$azure_fixture_container" \
          --query etag -o tsv --only-show-errors 2>/dev/null | tr -d '\r\n')"
      if [[ -z "$etag" ]] || ! az storage container immutability-policy delete \
          --account-name "$AZURE_STORAGE_ACCOUNT" \
          --resource-group "$azure_fixture_resource_group" \
          --container-name "$azure_fixture_container" \
          --if-match "$etag" --only-show-errors --output none >/dev/null 2>&1; then
        printf 'WARN azure immutability fixture policy cleanup incomplete: %s\n' "$azure_fixture_container"
        cleanup_failed=1
      fi
    fi
    az storage blob delete \
      --account-name "$AZURE_STORAGE_ACCOUNT" --auth-mode key \
      --container-name "$azure_fixture_container" \
      --name "retention.txt" --only-show-errors --output none >/dev/null 2>&1
    if az storage container delete \
      --account-name "$AZURE_STORAGE_ACCOUNT" --auth-mode key \
      --name "$azure_fixture_container" \
      --only-show-errors --output none >/dev/null 2>&1; then
      printf 'NOTE azure immutability fixture cleared: %s\n' "$azure_fixture_container"
    else
      printf 'WARN azure immutability fixture cleanup incomplete: %s\n' "$azure_fixture_container"
      cleanup_failed=1
    fi
  fi
  if ((cleanup_failed)) && ((status == 0)); then
    status=1
  fi
  exit "$status"
}
trap cleanup EXIT

cd "$repo_root/tests/live"
lake build live-interop

# A disposable bucket carries the retention policy, so the configured bucket is never mutated.
if [[ -z "${GCS_BUCKET:-}" ]]; then
  printf 'SKIP gcs retention fixture: GCS_BUCKET is unset\n'
elif ! command -v gcloud >/dev/null 2>&1; then
  printf 'SKIP gcs retention fixture: gcloud is not installed\n'
else
  project="${GCS_PROJECT:-${GOOGLE_CLOUD_PROJECT:-${CLOUDSDK_CORE_PROJECT:-}}}"
  if [[ -z "$project" ]]; then
    project="$(gcloud config get-value project 2>/dev/null | tr -d '\r\n' || true)"
    [[ "$project" == "(unset)" ]] && project=""
  fi
  if [[ -z "$project" ]]; then
    printf 'SKIP gcs retention fixture: no project is configured\n'
  else
    bucket="live-retention-${fixture_suffix}"
    if err="$(gcloud storage buckets create "gs://$bucket" --project="$project" \
        --retention-period=P1D --soft-delete-duration=0 --quiet 2>&1 >/dev/null)"; then
      gcs_retention_bucket="$bucket"
      gcs_fixture_project="$project"
      export LIVE_GCS_RETENTION_BUCKET="$bucket"
      printf 'NOTE gcs retention fixture created: gs://%s\n' "$bucket"
    else
      printf 'FAIL gcs retention fixture: gcloud bucket create failed: %s\n' \
        "$(first_line "${err:-no diagnostic}")"
      fixture_failed=1
    fi
  fi
fi

# A disposable container carries the container-scoped immutability policy.
if [[ -z "${AZURE_STORAGE_ACCOUNT:-}" || -z "${AZURE_STORAGE_KEY:-}" ]]; then
  printf 'SKIP azure immutability fixture: AZURE_STORAGE_ACCOUNT or AZURE_STORAGE_KEY is unset\n'
elif ! command -v az >/dev/null 2>&1; then
  printf 'SKIP azure immutability fixture: az is not installed\n'
else
  account="$AZURE_STORAGE_ACCOUNT"
  resource_group="$(az storage account show --name "$account" \
      --query resourceGroup -o tsv 2>/dev/null | tr -d '\r\n' || true)"
  if [[ -z "$resource_group" ]]; then
    printf 'SKIP azure immutability fixture: the storage account resource group is unavailable (az login required)\n'
  else
    container="live-interop-immutable-${fixture_suffix}"
    if az storage container create --name "$container" --account-name "$account" \
        --auth-mode key --only-show-errors --output none >/dev/null 2>&1; then
      azure_fixture_container="$container"
      azure_fixture_resource_group="$resource_group"
      if err="$(az storage container immutability-policy create --account-name "$account" \
          --resource-group "$resource_group" --container-name "$container" --period 1 \
          --only-show-errors --output none 2>&1 >/dev/null)"; then
        azure_fixture_policy_created=1
        export LIVE_AZURE_IMMUTABLE_CONTAINER="$container"
        printf 'NOTE azure immutability fixture created: %s\n' "$container"
      else
        printf 'FAIL azure immutability fixture: az immutability-policy create failed: %s\n' \
          "$(first_line "${err:-no diagnostic}")"
        fixture_failed=1
      fi
    else
      printf 'FAIL azure immutability fixture: az container create failed\n'
      fixture_failed=1
    fi
  fi
fi

lake exe live-interop
if ((fixture_failed)); then
  exit 1
fi
