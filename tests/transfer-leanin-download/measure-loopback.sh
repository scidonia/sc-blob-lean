#!/usr/bin/env bash
# Measure LeanIn download write counts and throughput against a loopback RustFS service.
#
# The script builds the existing tests/benchmark LeanIn download executable for the current tree
# and, when --base <rev> is given, for an isolated `git archive` copy of that revision with local
# dependency checkouts reused when available. It starts the locked nixpkgs RustFS package on
# loopback only with temporary data and non-production credentials, then runs http1 and http2
# with retain=false for both revisions in one session.
#
# For each revision x protocol it records:
#   - writes: pwrite64 syscalls naming the downloaded temporary path, observed with
#     `strace -f -e trace=pwrite64 -y` over one benchmark iteration;
#   - wall_ms and throughput_mib_s from a separate plain run without strace overhead;
#   - bytes per download, revision, protocol and retain=false.
#
# Run this from the repository dev shell:
#   nix develop path:$PWD -c tests/transfer-leanin-download/measure-loopback.sh \
#     --base 08510d76746e532b13625c4868c6be724410ea70
#
# Limitations: single-host loopback (no network or provider storage), write counts are from a
# traced process while throughput is from a separate untraced run, and transport piece framing
# (and therefore H1 write counts) can vary between runs.
#
# Configuration overrides (all optional):
#   BENCHMARK_BYTES=16777216
#   BENCHMARK_ITERATIONS=3
#   BENCHMARK_CHUNK_SIZE=8388608
#   BENCHMARK_CONCURRENCY=4
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)

fail() {
  echo "FAIL measure-loopback $*" >&2
  exit 1
}

base_arg=""
while [ $# -gt 0 ]; do
  case "$1" in
    --base)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        fail "config --base reason=--base requires a revision"
      fi
      base_arg=$2
      shift 2
      ;;
    *)
      fail "config argument reason=unknown argument '$1'"
      ;;
  esac
done
if [ -z "$base_arg" ]; then
  fail "config --base reason=missing required --base <revision>"
fi
if ! base_rev=$(git -C "$repo_root" rev-parse --verify --quiet "${base_arg}^{commit}"); then
  fail "config --base reason=revision '$base_arg' does not resolve to a commit"
fi
head_rev=$(git -C "$repo_root" rev-parse HEAD)
head_label=$head_rev
if [ -n "$(git -C "$repo_root" status --porcelain)" ]; then
  head_label="${head_rev}-dirty"
fi

strace_bin=$(command -v strace || true)
if [ -z "$strace_bin" ] && [ -x /run/current-system/sw/bin/strace ]; then
  strace_bin=/run/current-system/sw/bin/strace
fi
if [ -z "$strace_bin" ] || [ ! -x "$strace_bin" ]; then
  fail "tool.strace reason=strace could not be resolved from PATH or /run/current-system/sw/bin/strace"
fi

bytes=${BENCHMARK_BYTES:-16777216}
iterations=${BENCHMARK_ITERATIONS:-3}
chunk_size=${BENCHMARK_CHUNK_SIZE:-8388608}
concurrency=${BENCHMARK_CONCURRENCY:-4}
part_size=8388608
max_attempts=3
multipart_threshold=4194304

is_uint() {
  [[ "$1" =~ ^[0-9]+$ ]]
}
for pair in "BENCHMARK_BYTES:$bytes" "BENCHMARK_ITERATIONS:$iterations" \
    "BENCHMARK_CHUNK_SIZE:$chunk_size" "BENCHMARK_CONCURRENCY:$concurrency"; do
  name=${pair%%:*}
  value=${pair#*:}
  if ! is_uint "$value" || [ "$value" -eq 0 ]; then
    fail "config.$name reason=$name must be a positive integer, got '$value'"
  fi
done

# Resolve the locked RustFS package before any build so an absent package fails loudly.
if ! rustfs_bin=$(nix shell --inputs-from "path:$repo_root" nixpkgs#rustfs \
    -c sh -c 'command -v rustfs'); then
  fail "server.binary reason=locked nixpkgs rustfs package could not be resolved"
fi
if [ -z "$rustfs_bin" ] || [ ! -x "$rustfs_bin" ]; then
  fail "server.binary reason=locked nixpkgs rustfs package did not provide an executable"
fi

mkdir -p "$repo_root/.lake/build"
artifacts=$(mktemp -d "$repo_root/.lake/build/blob-transfer-leanin-measure.XXXXXX")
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

# Build the current tree's benchmark executable.
if ! (cd "$repo_root/tests/benchmark" && lake build blob-transfer-benchmark) \
    >"$artifacts/build-current.log" 2>&1; then
  tail -n 40 "$artifacts/build-current.log" >&2 || true
  fail "build.current reason=lake build blob-transfer-benchmark failed"
fi
fix_exe="$repo_root/tests/benchmark/.lake/build/bin/blob-transfer-benchmark"
if [ ! -x "$fix_exe" ]; then
  fail "build.current reason=Lake build did not produce blob-transfer-benchmark"
fi

# Build the base revision in an isolated archive, reusing local pinned dependency checkouts so
# the base build needs no network when a matching checkout cache is present.
archive_dir="$artifacts/base-tree"
mkdir -p "$archive_dir"
if ! git -C "$repo_root" archive "$base_rev" | tar -x -C "$archive_dir"; then
  fail "build.base reason=git archive of $base_rev failed"
fi
checkout_cache=""
for candidate in \
    "$repo_root/tests/benchmark/.lake/packages" \
    "$repo_root/packages/transfer-leanin/.lake/packages" \
    "$repo_root/tests/transfer-leanin-download/.lake/packages"; do
  if [ -d "$candidate" ]; then
    checkout_cache=$candidate
    break
  fi
done
if [ -n "$checkout_cache" ]; then
  mkdir -p "$archive_dir/tests/benchmark/.lake"
  cp -a "$checkout_cache" "$archive_dir/tests/benchmark/.lake/packages"
  echo "INFO measure base_dependency_checkouts=reused source=$checkout_cache" >&2
else
  echo "WARN measure base_dependency_checkouts=missing base build may require network" >&2
fi
if ! (cd "$archive_dir/tests/benchmark" && lake build blob-transfer-benchmark) \
    >"$artifacts/build-base.log" 2>&1; then
  tail -n 40 "$artifacts/build-base.log" >&2 || true
  fail "build.base reason=lake build blob-transfer-benchmark failed for base $base_rev"
fi
base_exe="$archive_dir/tests/benchmark/.lake/build/bin/blob-transfer-benchmark"
if [ ! -x "$base_exe" ]; then
  fail "build.base reason=Lake build did not produce blob-transfer-benchmark for base $base_rev"
fi

if ! cc -O2 -std=c11 -Wall -Wextra \
    -o "$artifacts/blob-benchmark-rusage" "$repo_root/tests/benchmark/rusage.c"; then
  fail "client.rusage reason=cc could not compile rusage.c"
fi
rusage_exe="$artifacts/blob-benchmark-rusage"

mkdir -p "$artifacts/home" "$artifacts/tmp" "$artifacts/vol"
if ! port=$(pick_port); then
  fail "server.port reason=no free loopback port could be found"
fi
access_key="measurement-test-access-key"
secret_key="measurement-test-secret-key"
region="us-east-1"
bucket="blob-transfer-measurement"

# The server environment is built from scratch: no ambient AWS setting, endpoint, profile, or
# configuration file can reach it.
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
  tail -n 20 "$artifacts/rustfs.log" >&2 || true
  fail "server.ready reason=RustFS did not become ready on 127.0.0.1:$port"
fi

field_of() {
  local row=$1 key=$2 token
  for token in $row; do
    case "$token" in
      "$key"=*)
        printf '%s' "${token#*=}"
        return 0
        ;;
    esac
  done
  return 1
}

single_row() {
  local output=$1
  local line_count
  line_count=$(printf '%s\n' "$output" | awk 'NF { count++ } END { print count + 0 }')
  if [ "$line_count" -ne 1 ]; then
    return 1
  fi
  printf '%s\n' "$output" | awk 'NF { print; exit }'
}

client_env=(
  "$(command -v env)" -i
  "HOME=$artifacts/home"
  "TMPDIR=$artifacts/tmp"
  "BENCHMARK_SCHEME=http"
  "BENCHMARK_HOST=127.0.0.1"
  "BENCHMARK_PORT=$port"
  "BENCHMARK_REGION=$region"
  "BENCHMARK_BUCKET=$bucket"
  "BENCHMARK_ACCESS_KEY=$access_key"
  "BENCHMARK_SECRET_KEY=$secret_key"
  "BENCHMARK_MODE=leanin"
  "BENCHMARK_DIRECTION=download"
  "BENCHMARK_BYTES=$bytes"
  "BENCHMARK_CHUNK_SIZE=$chunk_size"
  "BENCHMARK_CONCURRENCY=$concurrency"
  "BENCHMARK_PART_SIZE=$part_size"
  "BENCHMARK_MAX_ATTEMPTS=$max_attempts"
  "BENCHMARK_MULTIPART_THRESHOLD=$multipart_threshold"
  "BENCHMARK_RETAIN=0"
)
if [ -n "${PATH:-}" ]; then
  client_env+=("PATH=$PATH")
fi
if [ -n "${LD_LIBRARY_PATH:-}" ]; then
  client_env+=("LD_LIBRARY_PATH=$LD_LIBRARY_PATH")
fi

measure_case() {
  local role=$1 rev=$2 exe=$3 protocol=$4
  local plain_work="$artifacts/work/$role-$protocol-plain"
  local trace_work="$artifacts/work/$role-$protocol-strace"
  mkdir -p "$plain_work" "$trace_work"

  local plain_out
  if ! plain_out=$("${client_env[@]}" \
      "BENCHMARK_PROTOCOL=$protocol" \
      "BENCHMARK_ITERATIONS=$iterations" \
      "BENCHMARK_WORK_DIR=$plain_work" \
      "$rusage_exe" "$exe" 2>"$artifacts/plain-$role-$protocol.err"); then
    cat "$artifacts/plain-$role-$protocol.err" >&2 || true
    fail "run.$role.$protocol reason=plain benchmark process failed"
  fi
  if ! row=$(single_row "$plain_out"); then
    fail "row.$role.$protocol reason=plain run did not emit exactly one row"
  fi
  local status verified wall_ms throughput bytes_total
  status=$(field_of "$row" status || true)
  verified=$(field_of "$row" verified || true)
  wall_ms=$(field_of "$row" wall_ms || true)
  throughput=$(field_of "$row" throughput_mib_s || true)
  bytes_total=$(field_of "$row" bytes_total || true)
  if [ "$status" != "PASS" ] || [ "$verified" != "PASS" ]; then
    fail "row.$role.$protocol reason=plain run status=$status verified=$verified"
  fi
  if [ -z "$wall_ms" ] || [ -z "$throughput" ] || [ -z "$bytes_total" ]; then
    fail "row.$role.$protocol reason=plain run omitted wall_ms, throughput_mib_s, or bytes_total"
  fi

  local trace_file="$artifacts/trace-$role-$protocol.txt"
  local strace_out="$artifacts/strace-$role-$protocol.out"
  if ! "$strace_bin" -f -e trace=pwrite64 -y -o "$trace_file" \
      "${client_env[@]}" \
      "BENCHMARK_PROTOCOL=$protocol" \
      "BENCHMARK_ITERATIONS=1" \
      "BENCHMARK_WORK_DIR=$trace_work" \
      "$exe" >"$strace_out" 2>"$artifacts/strace-$role-$protocol.err"; then
    cat "$artifacts/strace-$role-$protocol.err" >&2 || true
    fail "run.$role.$protocol reason=traced benchmark process failed"
  fi
  local trace_output trace_row trace_status trace_verified
  trace_output=$(cat "$strace_out")
  if ! trace_row=$(single_row "$trace_output"); then
    fail "row.$role.$protocol reason=traced run did not emit exactly one row"
  fi
  trace_status=$(field_of "$trace_row" status || true)
  trace_verified=$(field_of "$trace_row" verified || true)
  if [ "$trace_status" != "PASS" ] || [ "$trace_verified" != "PASS" ]; then
    fail "row.$role.$protocol reason=traced run status=$trace_status verified=$trace_verified"
  fi

  local temp_path="$trace_work/download.bin.part"
  local writes
  writes=$(awk -v path="$temp_path" 'index($0, path) > 0 { count++ } END { print count + 0 }' "$trace_file")
  echo "MEASURE revision=$rev protocol=$protocol retain=false bytes=$bytes writes=$writes wall_ms=$wall_ms throughput_mib_s=$throughput"
}

measure_case base "$base_rev" "$base_exe" http1
measure_case base "$base_rev" "$base_exe" http2
measure_case fix "$head_label" "$fix_exe" http1
measure_case fix "$head_label" "$fix_exe" http2

echo "LIMIT loopback single host; writes traced with strace on a separate one-iteration run; throughput from an untraced ${iterations}-iteration run; transport piece framing and H1 write counts can vary between runs"
