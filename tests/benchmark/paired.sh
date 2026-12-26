#!/usr/bin/env bash
# Paired H1/H2 coalescing and download-write batching comparison, loopback by default.
#
# In one loopback RustFS session, this script measures the current tree's H1 baseline
# (http1, retain=false), H2 non-retaining with coalescing off, and H2 non-retaining with
# coalescing on, then emits one structured PAIRED row per revision x lane. When --base <revision>
# is supplied, the base revision is extracted with `git archive` into an isolated temporary tree,
# built from the same local pinned dependency checkouts, and measured for the H1 baseline and H2
# non-retaining lanes, pairing pre-batching rows with the current batched-write rows.
#
# For each revision x lane the script records:
#   - wall_ms, throughput_mib_s, and peak_rss_kib from a plain run through the rusage wrapper
#     (and for the current tree, pieces from an opt-in whole-object streaming probe);
#   - writes: pwrite64 syscalls naming the downloaded temporary path, observed with
#     `strace -f -e trace=pwrite64 -y` over a separate one-iteration run.
#
# The base revision is expected to predate the coalescing setting and the piece probe, so base
# rows carry only H1 baseline and H2 non-retaining lanes with pieces=unavailable. Child
# BENCHMARK and PIECES lines are captured and validated; only validated PAIRED rows reach stdout.
# No timing, throughput, memory, write-count, or piece-count threshold is asserted.
#
# Run this from the repository root in the dev shell:
#   nix develop path:$PWD -c tests/benchmark/paired.sh
#   nix develop path:$PWD -c tests/benchmark/paired.sh --base <revision>
#
# Configuration overrides (all optional):
#   BENCHMARK_BYTES=16777216
#   BENCHMARK_ITERATIONS=3
#   BENCHMARK_CHUNK_SIZE=8388608
#   BENCHMARK_CONCURRENCY=4
#   BENCHMARK_PART_SIZE=8388608
#   BENCHMARK_MAX_ATTEMPTS=3
#   BENCHMARK_MULTIPART_THRESHOLD=4194304
#   BENCHMARK_COALESCE_CHUNK_SIZE=<n>   coalescing-on target; unset, empty, or 0 uses 65536
#
# Limitations: single-host loopback (no network, TLS, ALPN, or provider storage); write counts
# come from a traced separate one-iteration run; peak RSS is process-scoped and includes setup and
# verification; piece counts come from a separate whole-object streaming probe and framing can
# vary between runs.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
bench_dir="$repo_root/tests/benchmark"

fail() {
  echo "FAIL paired $*" >&2
  exit 1
}

is_uint() {
  [[ "$1" =~ ^[0-9]+$ ]]
}

is_decimal() {
  [[ "$1" =~ ^[0-9]+(\.[0-9]+)?$ ]]
}

decimal_gt() {
  awk -v a="$1" -v b="$2" 'BEGIN { exit !(a > b) }'
}

require_positive_int() {
  local name=$1 value=$2
  if ! is_uint "$value" || ! decimal_gt "$value" 0; then
    fail "config.$name reason=$name must be a positive integer, got '$value'"
  fi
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

base_rev=""
if [ -n "$base_arg" ]; then
  if ! base_rev=$(git -C "$repo_root" rev-parse --verify --quiet "${base_arg}^{commit}"); then
    fail "config --base reason=revision '$base_arg' does not resolve to a commit"
  fi
fi
head_rev=$(git -C "$repo_root" rev-parse HEAD)
head_label=$head_rev
if [ -n "$(git -C "$repo_root" status --porcelain)" ]; then
  head_label="${head_rev}-dirty"
fi

bytes=${BENCHMARK_BYTES:-16777216}
iterations=${BENCHMARK_ITERATIONS:-3}
chunk_size=${BENCHMARK_CHUNK_SIZE:-8388608}
concurrency=${BENCHMARK_CONCURRENCY:-4}
part_size=${BENCHMARK_PART_SIZE:-8388608}
max_attempts=${BENCHMARK_MAX_ATTEMPTS:-3}
multipart_threshold=${BENCHMARK_MULTIPART_THRESHOLD:-4194304}
coalesce_raw=${BENCHMARK_COALESCE_CHUNK_SIZE:-}

require_positive_int BENCHMARK_BYTES "$bytes"
require_positive_int BENCHMARK_ITERATIONS "$iterations"
require_positive_int BENCHMARK_CHUNK_SIZE "$chunk_size"
require_positive_int BENCHMARK_CONCURRENCY "$concurrency"
require_positive_int BENCHMARK_PART_SIZE "$part_size"
require_positive_int BENCHMARK_MAX_ATTEMPTS "$max_attempts"
require_positive_int BENCHMARK_MULTIPART_THRESHOLD "$multipart_threshold"

coalesce_target=65536
if [ -n "$coalesce_raw" ]; then
  if ! is_uint "$coalesce_raw"; then
    fail "config.BENCHMARK_COALESCE_CHUNK_SIZE reason=BENCHMARK_COALESCE_CHUNK_SIZE must be a positive integer, got '$coalesce_raw'"
  fi
  if decimal_gt "$coalesce_raw" 0; then
    coalesce_target=$((10#$coalesce_raw))
  fi
fi

bytes=$((10#$bytes))
iterations=$((10#$iterations))
chunk_size=$((10#$chunk_size))
concurrency=$((10#$concurrency))
part_size=$((10#$part_size))
max_attempts=$((10#$max_attempts))
multipart_threshold=$((10#$multipart_threshold))

if ! decimal_gt "$bytes" "$chunk_size" || ! decimal_gt "$chunk_size" 65535 || \
    ! decimal_gt "$concurrency" 1; then
  fail "config.geometry reason=BENCHMARK_BYTES > BENCHMARK_CHUNK_SIZE > 65535 and BENCHMARK_CONCURRENCY > 1 are required, got bytes=$bytes chunk=$chunk_size concurrency=$concurrency"
fi

strace_bin=$(command -v strace || true)
if [ -z "$strace_bin" ] && [ -x /run/current-system/sw/bin/strace ]; then
  strace_bin=/run/current-system/sw/bin/strace
fi
if [ -z "$strace_bin" ] || [ ! -x "$strace_bin" ]; then
  fail "tool.strace reason=strace could not be resolved from PATH or /run/current-system/sw/bin/strace"
fi

# The service package is resolved from the locked nixpkgs revision, never from PATH.
if ! rustfs_bin=$(nix shell --inputs-from "path:$repo_root" nixpkgs#rustfs \
    -c sh -c 'command -v rustfs'); then
  fail "server.binary reason=locked nixpkgs rustfs package could not be resolved"
fi
if [ -z "$rustfs_bin" ] || [ ! -x "$rustfs_bin" ]; then
  fail "server.binary reason=locked nixpkgs rustfs package did not provide an executable"
fi

mkdir -p "$repo_root/.lake/build"
artifacts=$(mktemp -d "$repo_root/.lake/build/blob-transfer-benchmark-paired.XXXXXX")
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

# Build the current tree's benchmark executable before starting the service.
if ! (cd "$bench_dir" && lake build blob-transfer-benchmark) \
    >"$artifacts/build-current.log" 2>&1; then
  tail -n 40 "$artifacts/build-current.log" >&2 || true
  fail "build.current reason=lake build blob-transfer-benchmark failed"
fi
current_exe="$bench_dir/.lake/build/bin/blob-transfer-benchmark"
if [ ! -x "$current_exe" ]; then
  fail "build.current reason=Lake build did not produce blob-transfer-benchmark"
fi

# Build the base revision in an isolated archive, reusing local pinned dependency checkouts so
# the base build needs no network when a matching checkout cache is present.
base_exe=""
if [ -n "$base_rev" ]; then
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
    echo "INFO paired base_dependency_checkouts=reused source=$checkout_cache" >&2
  else
    echo "WARN paired base_dependency_checkouts=missing base build may require network" >&2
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
fi

if ! cc -O2 -std=c11 -Wall -Wextra \
    -o "$artifacts/blob-benchmark-rusage" "$bench_dir/rusage.c"; then
  fail "client.rusage reason=cc could not compile rusage.c"
fi
rusage_exe="$artifacts/blob-benchmark-rusage"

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

mkdir -p "$artifacts/home" "$artifacts/tmp" "$artifacts/vol"
if ! port=$(pick_port); then
  fail "server.port reason=no free loopback port could be found"
fi
access_key="benchmark-test-access-key"
secret_key="benchmark-test-secret-key"
region="us-east-1"
bucket="blob-transfer-benchmark"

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

# The benchmark process gets a clean environment too: only the explicit BENCHMARK_* inputs below
# are present, never an ambient AWS or GCS setting.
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
)
if [ -n "${PATH:-}" ]; then
  client_env+=("PATH=$PATH")
fi
if [ -n "${LD_LIBRARY_PATH:-}" ]; then
  client_env+=("LD_LIBRARY_PATH=$LD_LIBRARY_PATH")
fi

single_row() {
  local output=$1 line_count
  line_count=$(printf '%s\n' "$output" | awk 'NF { count++ } END { print count + 0 }')
  if [ "$line_count" -ne 1 ]; then
    return 1
  fi
  printf '%s\n' "$output" | awk 'NF { print; exit }'
}

declare -A parsed_fields=()

parse_kv_row() {
  local first=$1 row=$2 token key value first_seen=0
  parsed_fields=()
  for token in $row; do
    if [ "$first_seen" -eq 0 ]; then
      if [ "$token" != "$first" ]; then
        return 1
      fi
      first_seen=1
      continue
    fi
    case "$token" in
      *=*) ;;
      *) return 1 ;;
    esac
    key=${token%%=*}
    value=${token#*=}
    if [ -z "$key" ] || [ -n "${parsed_fields[$key]+x}" ]; then
      return 1
    fi
    parsed_fields[$key]=$value
  done
  if [ "$first_seen" -ne 1 ]; then
    return 1
  fi
  return 0
}

field_ok_positive_int() {
  local value=$1
  is_uint "$value" && decimal_gt "$value" 0
}

field_ok_positive_decimal() {
  local value=$1
  is_decimal "$value" && decimal_gt "$value" 0
}

check_row_secrets() {
  local text=$1 var value
  for var in access_key secret_key AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY \
      AWS_SESSION_TOKEN BENCHMARK_GCS_ACCESS_KEY BENCHMARK_GCS_SECRET_KEY; do
    value=${!var:-}
    if [ -n "$value" ] && [[ "$text" == *"$value"* ]]; then
      return 1
    fi
  done
  return 0
}

# Validate one child BENCHMARK row: exactly one explicit row, PASS status and verification,
# expected byte total, and positive wall/throughput values (plus peak RSS when wrapped).
check_benchmark_row() {
  local label=$1 row=$2 expected_total=$3 require_rss=$4
  if ! parse_kv_row BENCHMARK "$row"; then
    fail "$label reason=malformed BENCHMARK row"
  fi
  local status verified total wall_ms throughput peak_rss
  status=${parsed_fields[status]:-}
  verified=${parsed_fields[verified]:-}
  total=${parsed_fields[bytes_total]:-}
  wall_ms=${parsed_fields[wall_ms]:-}
  throughput=${parsed_fields[throughput_mib_s]:-}
  peak_rss=${parsed_fields[peak_rss_kib]:-}
  if [ "$status" != "PASS" ] || [ "$verified" != "PASS" ]; then
    fail "$label reason=row status='$status' verified='$verified'"
  fi
  if [ "$total" != "$expected_total" ]; then
    fail "$label reason=row bytes_total '$total' != '$expected_total'"
  fi
  if ! field_ok_positive_decimal "$wall_ms"; then
    fail "$label reason=row wall_ms '$wall_ms' is not a positive decimal"
  fi
  if ! field_ok_positive_decimal "$throughput"; then
    fail "$label reason=row throughput_mib_s '$throughput' is not a positive decimal"
  fi
  if [ "$require_rss" = "1" ] && ! field_ok_positive_int "$peak_rss"; then
    fail "$label reason=row peak_rss_kib '$peak_rss' is not a positive integer"
  fi
}

# Validate one child PIECES row from the current executable's opt-in streaming probe.
check_pieces_row() {
  local label=$1 row=$2 expected_protocol=$3 expected_retain=$4 expected_coalesce=$5
  if ! parse_kv_row PIECES "$row"; then
    fail "$label reason=malformed PIECES row"
  fi
  local pieces protocol retain coalesce row_bytes verified
  pieces=${parsed_fields[pieces]:-}
  protocol=${parsed_fields[protocol]:-}
  retain=${parsed_fields[retain]:-}
  coalesce=${parsed_fields[coalesce]:-}
  row_bytes=${parsed_fields[bytes]:-}
  verified=${parsed_fields[verified]:-}
  if [ "$verified" != "PASS" ]; then
    fail "$label reason=probe verified='$verified'"
  fi
  if [ "$protocol" != "$expected_protocol" ]; then
    fail "$label reason=probe protocol '$protocol' != '$expected_protocol'"
  fi
  if [ "$retain" != "$expected_retain" ]; then
    fail "$label reason=probe retain '$retain' != '$expected_retain'"
  fi
  if [ "$coalesce" != "$expected_coalesce" ]; then
    fail "$label reason=probe coalesce '$coalesce' != '$expected_coalesce'"
  fi
  if [ "$row_bytes" != "$bytes" ]; then
    fail "$label reason=probe bytes '$row_bytes' != '$bytes'"
  fi
  if ! field_ok_positive_int "$pieces"; then
    fail "$label reason=probe pieces '$pieces' is not a positive integer"
  fi
  probe_pieces=$pieces
}

# Validate one PAIRED row structurally and against its expected revision, lane, and bindings.
validate_row() {
  local role=$1 row=$2
  if ! parse_kv_row PAIRED "$row"; then
    fail "paired.row reason=malformed PAIRED row"
  fi
  local key required
  for key in "${!parsed_fields[@]}"; do
    case "$key" in
      revision | lane | protocol | retain | coalesce | bytes | iterations | bytes_total | \
      wall_ms | throughput_mib_s | peak_rss_kib | writes | pieces | verified | status) ;;
      *) fail "paired.row reason=unexpected field '$key'" ;;
    esac
  done
  for required in revision lane protocol retain coalesce bytes iterations bytes_total wall_ms \
      throughput_mib_s peak_rss_kib writes pieces verified status; do
    if [ -z "${parsed_fields[$required]:-}" ]; then
      fail "paired.row reason=missing field '$required'"
    fi
  done
  local revision lane protocol retain coalesce row_bytes row_iterations row_total
  local wall_ms throughput peak_rss writes pieces verified status
  revision=${parsed_fields[revision]:-}
  lane=${parsed_fields[lane]:-}
  protocol=${parsed_fields[protocol]:-}
  retain=${parsed_fields[retain]:-}
  coalesce=${parsed_fields[coalesce]:-}
  row_bytes=${parsed_fields[bytes]:-}
  row_iterations=${parsed_fields[iterations]:-}
  row_total=${parsed_fields[bytes_total]:-}
  wall_ms=${parsed_fields[wall_ms]:-}
  throughput=${parsed_fields[throughput_mib_s]:-}
  peak_rss=${parsed_fields[peak_rss_kib]:-}
  writes=${parsed_fields[writes]:-}
  pieces=${parsed_fields[pieces]:-}
  verified=${parsed_fields[verified]:-}
  status=${parsed_fields[status]:-}

  local expected_revision=$head_label
  if [ "$role" = "base" ]; then
    expected_revision=$base_rev
  fi
  if [ "$revision" != "$expected_revision" ]; then
    fail "paired.row reason=revision '$revision' does not bind to '$expected_revision'"
  fi

  local expected_protocol expected_coalesce
  case "$lane" in
    h1-baseline)
      expected_protocol=http1
      expected_coalesce=none
      ;;
    h2-nonretaining)
      expected_protocol=http2
      expected_coalesce=none
      ;;
    h2-nonretaining-coalesce)
      if [ "$role" = "base" ]; then
        fail "paired.row reason=base rows cannot claim lane '$lane'"
      fi
      expected_protocol=http2
      expected_coalesce=$coalesce_target
      ;;
    *) fail "paired.row reason=unknown lane '$lane'" ;;
  esac
  if [ "$protocol" != "$expected_protocol" ]; then
    fail "paired.row reason=lane '$lane' protocol '$protocol' != '$expected_protocol'"
  fi
  if [ "$retain" != "false" ]; then
    fail "paired.row reason=retain '$retain' != 'false'"
  fi
  if [ "$coalesce" != "$expected_coalesce" ]; then
    fail "paired.row reason=lane '$lane' coalesce '$coalesce' != '$expected_coalesce'"
  fi

  if [ "$row_bytes" != "$bytes" ]; then
    fail "paired.row reason=bytes '$row_bytes' != '$bytes'"
  fi
  if [ "$row_iterations" != "$iterations" ]; then
    fail "paired.row reason=iterations '$row_iterations' != '$iterations'"
  fi
  local expected_total=$((bytes * iterations))
  if [ "$row_total" != "$expected_total" ]; then
    fail "paired.row reason=bytes_total '$row_total' != '$expected_total'"
  fi
  if ! field_ok_positive_decimal "$wall_ms"; then
    fail "paired.row reason=wall_ms '$wall_ms' is not a positive decimal"
  fi
  if ! field_ok_positive_decimal "$throughput"; then
    fail "paired.row reason=throughput_mib_s '$throughput' is not a positive decimal"
  fi
  if ! field_ok_positive_int "$peak_rss"; then
    fail "paired.row reason=peak_rss_kib '$peak_rss' is not a positive integer"
  fi
  if ! field_ok_positive_int "$writes"; then
    fail "paired.row reason=writes '$writes' is not a positive integer"
  fi
  if [ "$role" = "base" ]; then
    if [ "$pieces" != "unavailable" ]; then
      fail "paired.row reason=base pieces '$pieces' != 'unavailable'"
    fi
  elif ! field_ok_positive_int "$pieces"; then
    fail "paired.row reason=pieces '$pieces' is not a positive integer"
  fi
  if [ "$verified" != "PASS" ] || [ "$status" != "PASS" ]; then
    fail "paired.row reason=verified '$verified' status '$status'"
  fi
  if ! check_row_secrets "$row"; then
    fail "paired.row reason=row contains credential material"
  fi
}

rows=()
declare -A seen_rows=()

measure_lane() {
  local role=$1 revision_label=$2 lane=$3 exe=$4 protocol=$5 retain=$6
  local coalesce_env=$7 coalesce_field=$8 with_probe=$9
  local retain_bool=false
  local work_prefix="$artifacts/work/$role-$lane"
  local plain_work="$work_prefix/plain"
  local trace_work="$work_prefix/trace"
  local probe_work="$work_prefix/probe"
  mkdir -p "$plain_work" "$trace_work" "$probe_work"

  local lane_env=(
    "BENCHMARK_PROTOCOL=$protocol"
    "BENCHMARK_RETAIN=$retain"
    "BENCHMARK_COALESCE_CHUNK_SIZE=$coalesce_env"
  )

  local plain_out
  if ! plain_out=$("${client_env[@]}" "${lane_env[@]}" \
      "BENCHMARK_ITERATIONS=$iterations" \
      "BENCHMARK_WORK_DIR=$plain_work" \
      "$rusage_exe" "$exe" 2>"$artifacts/plain-$role-$lane.err"); then
    cat "$artifacts/plain-$role-$lane.err" >&2 || true
    fail "run.$role.$lane reason=plain benchmark process failed"
  fi
  local plain_row
  if ! plain_row=$(single_row "$plain_out"); then
    fail "run.$role.$lane reason=plain run did not emit exactly one row"
  fi
  check_benchmark_row "run.$role.$lane" "$plain_row" $((bytes * iterations)) 1
  if ! parse_kv_row BENCHMARK "$plain_row"; then
    fail "run.$role.$lane reason=malformed BENCHMARK row"
  fi
  local wall_ms=${parsed_fields[wall_ms]:-}
  local throughput=${parsed_fields[throughput_mib_s]:-}
  local peak_rss=${parsed_fields[peak_rss_kib]:-}

  local trace_file="$artifacts/trace-$role-$lane.txt"
  local trace_out="$artifacts/strace-$role-$lane.out"
  if ! "$strace_bin" -f -e trace=pwrite64 -y -o "$trace_file" \
      "${client_env[@]}" "${lane_env[@]}" \
      "BENCHMARK_ITERATIONS=1" \
      "BENCHMARK_WORK_DIR=$trace_work" \
      "$exe" >"$trace_out" 2>"$artifacts/strace-$role-$lane.err"; then
    cat "$artifacts/strace-$role-$lane.err" >&2 || true
    fail "run.$role.$lane reason=traced benchmark process failed"
  fi
  local trace_row
  if ! trace_row=$(single_row "$(cat "$trace_out")"); then
    fail "run.$role.$lane reason=traced run did not emit exactly one row"
  fi
  check_benchmark_row "run.$role.$lane.trace" "$trace_row" "$bytes" 0
  local temp_path="$trace_work/download.bin.part"
  local writes
  writes=$(awk -v path="$temp_path" 'index($0, path) > 0 { count++ } END { print count + 0 }' "$trace_file")
  if ! field_ok_positive_int "$writes"; then
    fail "run.$role.$lane reason=writes '$writes' is not a positive integer"
  fi

  local pieces_value=unavailable
  if [ "$with_probe" = "1" ]; then
    local probe_out
    if ! probe_out=$("${client_env[@]}" "${lane_env[@]}" \
        "BENCHMARK_PROBE_PIECES=1" \
        "BENCHMARK_ITERATIONS=$iterations" \
        "BENCHMARK_WORK_DIR=$probe_work" \
        "$exe" 2>"$artifacts/probe-$role-$lane.err"); then
      cat "$artifacts/probe-$role-$lane.err" >&2 || true
      fail "run.$role.$lane reason=piece probe process failed"
    fi
    local probe_row
    if ! probe_row=$(single_row "$probe_out"); then
      fail "run.$role.$lane reason=piece probe did not emit exactly one row"
    fi
    probe_pieces=""
    check_pieces_row "run.$role.$lane" "$probe_row" "$protocol" "$retain_bool" "$coalesce_field"
    pieces_value=$probe_pieces
  fi

  local row
  row="PAIRED revision=$revision_label lane=$lane protocol=$protocol retain=$retain_bool coalesce=$coalesce_field bytes=$bytes iterations=$iterations bytes_total=$((bytes * iterations)) wall_ms=$wall_ms throughput_mib_s=$throughput peak_rss_kib=$peak_rss writes=$writes pieces=$pieces_value verified=PASS status=PASS"
  validate_row "$role" "$row"
  local key="$role|$lane"
  if [ -n "${seen_rows[$key]+x}" ]; then
    fail "paired.row reason=duplicate row for $role lane $lane"
  fi
  seen_rows[$key]=1
  rows+=("$row")
}

measure_lane current "$head_label" h1-baseline "$current_exe" http1 0 0 none 1
measure_lane current "$head_label" h2-nonretaining "$current_exe" http2 0 0 none 1
measure_lane current "$head_label" h2-nonretaining-coalesce "$current_exe" http2 0 \
  "$coalesce_target" "$coalesce_target" 1

if [ -n "$base_rev" ]; then
  measure_lane base "$base_rev" h1-baseline "$base_exe" http1 0 0 none 0
  measure_lane base "$base_rev" h2-nonretaining "$base_exe" http2 0 0 none 0
fi

expected_rows=3
if [ -n "$base_rev" ]; then
  expected_rows=5
fi
if [ "${#rows[@]}" -ne "$expected_rows" ]; then
  fail "rows.count reason=expected $expected_rows rows, observed ${#rows[@]}"
fi
for row in "${rows[@]}"; do
  printf '%s\n' "$row"
done
