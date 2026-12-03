#!/usr/bin/env bash
# Manual end-to-end smoke for the blob client against a real local S3-compatible server.
#
# The service is the locked nixpkgs RustFS package. It runs on loopback only, in a temporary
# volume, with explicit non-production credentials and region, and with its console disabled.
# The client is this package's executable; it reads only the two S3_SMOKE_* credential variables
# below. No cloud endpoint, ambient AWS setting, or CI job is involved.
#
# Run this from the repository root in the dev shell:
#   nix develop path:$PWD -c tests/s3-smoke/run.sh
#
# Setting S3_SMOKE_TEST_BAD_CREDENTIALS=1 replaces the client secret with a value the server does
# not hold, so the first operation reaches the server and is refused for authentication.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
smoke_dir="$repo_root/tests/s3-smoke"
mkdir -p "$repo_root/.lake/build"
artifacts=$(mktemp -d "$repo_root/.lake/build/blob-s3-smoke.XXXXXX")

server_pid=""
cleanup() {
  if [ -n "$server_pid" ] && kill -0 "$server_pid" 2>/dev/null; then
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
  fi
  rm -rf "$artifacts"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# The service package is resolved from the locked nixpkgs revision, never from PATH. If Nix cannot
# provide it, mark the exercise skipped with a reason and a nonzero status.
if ! rustfs_bin=$(nix shell --inputs-from "path:$repo_root" nixpkgs#rustfs \
    -c sh -c 'command -v rustfs'); then
  echo "SKIP server.binary reason=locked nixpkgs rustfs package could not be resolved" >&2
  exit 77
fi
if [ -z "$rustfs_bin" ] || [ ! -x "$rustfs_bin" ]; then
  echo "SKIP server.binary reason=locked nixpkgs rustfs package did not provide an executable" >&2
  exit 77
fi

# Build the client before starting the service, so a compile failure does not leave a server
# running. Lake generates this package's manifest on the first build.
cd "$smoke_dir"
if ! lake build blob-s3-smoke; then
  echo "FAIL client.build reason=lake build blob-s3-smoke failed" >&2
  exit 1
fi

pick_port() {
  local attempt candidate
  for attempt in $(seq 1 50); do
    candidate=$(shuf -i 20000-60000 -n 1)
    if ! (exec 3<>"/dev/tcp/127.0.0.1/$candidate") 2>/dev/null; then
      printf '%s' "$candidate"
      return 0
    fi
  done
  return 1
}

health_ready() {
  bash -c '
    port=$1
    exec 3<>"/dev/tcp/127.0.0.1/$port" || exit 1
    printf "GET /minio/health/ready HTTP/1.1\r\nHost: 127.0.0.1:%s\r\nConnection: close\r\n\r\n" \
      "$port" >&3 || exit 1
    IFS= read -r status <&3 || true
    exec 3<&- 3>&- || true
    case "$status" in
      *" 200 "*) exit 0 ;;
      *) exit 1 ;;
    esac
  ' _ "$1" 2>/dev/null
}

if ! port=$(pick_port); then
  echo "FAIL server.port reason=no free loopback port could be found" >&2
  exit 1
fi

access_key="smoke-test-access-key"
secret_key="smoke-test-secret-key"
region="us-east-1"

mkdir -p "$artifacts/home" "$artifacts/tmp" "$artifacts/vol"

# The server environment is built from scratch: no ambient AWS setting, endpoint, profile, or
# configuration file can reach it. Only the explicit loopback settings below are present.
"$(command -v env)" -i \
  "PATH=/usr/bin:/bin" \
  "HOME=$artifacts/home" \
  "TMPDIR=$artifacts/tmp" \
  "RUSTFS_VOLUMES=$artifacts/vol" \
  "RUSTFS_ADDRESS=127.0.0.1:$port" \
  "RUSTFS_REGION=$region" \
  "RUSTFS_OBS_ENDPOINT=" \
  "RUSTFS_CONSOLE_ENABLE=false" \
  "RUSTFS_ACCESS_KEY=$access_key" \
  "RUSTFS_SECRET_KEY=$secret_key" \
  "$rustfs_bin" >"$artifacts/rustfs.log" 2>&1 &
server_pid=$!

ready=0
for _ in $(seq 1 600); do
  if ! kill -0 "$server_pid" 2>/dev/null; then
    break
  fi
  if health_ready "$port"; then
    ready=1
    break
  fi
  sleep 0.2
done

if [ "$ready" -ne 1 ]; then
  echo "FAIL server.ready reason=RustFS did not become ready on 127.0.0.1:$port" >&2
  exit 1
fi

# The caller's clock: the server and the client observe the same host instant, and the presigned
# links name it explicitly.
if ! epoch=$(date -u +%s); then
  echo "FAIL client.clock reason=unable to read the host epoch time" >&2
  exit 1
fi

# The client gets a clean environment too. Only the test credentials are supplied; the client
# never reads an AWS variable, and the bad-credential switch changes nothing on the server.
client_env=("$(command -v env)" -i "HOME=$artifacts/home" "TMPDIR=$artifacts/tmp")
if [ -n "${PATH:-}" ]; then
  client_env+=("PATH=$PATH")
fi
if [ -n "${LD_LIBRARY_PATH:-}" ]; then
  client_env+=("LD_LIBRARY_PATH=$LD_LIBRARY_PATH")
fi
client_env+=(
  "S3_SMOKE_ACCESS_KEY=$access_key"
  "S3_SMOKE_SECRET_KEY=$secret_key"
  "S3_SMOKE_TEST_BAD_CREDENTIALS=${S3_SMOKE_TEST_BAD_CREDENTIALS:-}"
)

client_exe="$smoke_dir/.lake/build/bin/blob-s3-smoke"
if [ ! -x "$client_exe" ]; then
  echo "FAIL client.executable reason=Lake build did not produce blob-s3-smoke" >&2
  exit 1
fi

"${client_env[@]}" "$client_exe" "$port" "$epoch"
