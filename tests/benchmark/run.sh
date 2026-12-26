#!/usr/bin/env bash
# Transfer benchmark for the Std and LeanIn transfer modes, loopback by default.
#
# By default the service is the locked nixpkgs RustFS package, running on loopback only in a
# temporary volume with explicit non-production credentials and region. The benchmark program is
# built in this directory and run once per requested mode x direction through the compiled rusage
# wrapper, which merges the child's CPU milliseconds and peak RSS KiB into the row. Both the
# server and every benchmark process receive clean environments; no ambient AWS or GCS endpoint,
# credential, or profile reaches them.
#
# Setting BENCHMARK_GCS=1 selects the explicit GCS lane instead: no loopback server is resolved or
# started, and the benchmark runs against BENCHMARK_GCS_ENDPOINT (default
# https://storage.googleapis.com) with region `auto` and only the supplied GCS credentials. The
# configured bucket must already exist; the lane never creates it. Any other value of
# BENCHMARK_GCS leaves the default loopback lane and ignores GCS-related variables.
#
# Run this from the repository root in the dev shell:
#   nix develop path:$PWD -c tests/benchmark/run.sh
#
# Configuration overrides (all optional):
#   BENCHMARK_BYTES=16777216            bytes transferred per iteration
#   BENCHMARK_ITERATIONS=3              timed iterations per row
#   BENCHMARK_CHUNK_SIZE=8388608        download range chunk size
#   BENCHMARK_CONCURRENCY=4             download concurrency / upload part concurrency
#   BENCHMARK_PART_SIZE=8388608         multipart part size
#   BENCHMARK_MAX_ATTEMPTS=3            upload part attempts
#   BENCHMARK_MULTIPART_THRESHOLD=4194304  upload single-PUT threshold
#   BENCHMARK_MODES=std,leanin          comma-separated modes
#   BENCHMARK_DIRECTIONS=download,upload  comma-separated directions
#   BENCHMARK_PROTOCOL=http1|http2|negotiate  LeanIn protocol preference (default http1)
#   BENCHMARK_RETAIN=0|1                 body retention (default 0; row retain=true|false)
#   BENCHMARK_COALESCE_CHUNK_SIZE=<n>    H2 DATA coalescing target in octets; unset, empty, or 0
#                                       disables (row coalesce=none), a positive integer enables
#                                       (row coalesce=<n>; std rows report coalesce=std)
#   BENCHMARK_LANE=default|h2-nonretaining|h2-nonretaining-coalesce|h2-retaining|negotiate
#                                       named lane selector (default: manual settings). The
#                                       h2-nonretaining-coalesce lane enables coalescing with
#                                       BENCHMARK_COALESCE_CHUNK_SIZE when positive, else 65536;
#                                       the other named lanes refuse a positive coalescing value.
# GCS lane only (the default lane ignores these):
#   BENCHMARK_GCS=1                     select the GCS lane
#   BENCHMARK_GCS_BUCKET=<bucket>       required with BENCHMARK_GCS=1
#   BENCHMARK_GCS_ACCESS_KEY=<key>      required with BENCHMARK_GCS=1; never printed
#   BENCHMARK_GCS_SECRET_KEY=<secret>   required with BENCHMARK_GCS=1; never printed
#   BENCHMARK_GCS_ENDPOINT=https://storage.googleapis.com  optional endpoint override
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
bench_dir="$repo_root/tests/benchmark"
mkdir -p "$repo_root/.lake/build"
artifacts=$(mktemp -d "$repo_root/.lake/build/blob-transfer-benchmark.XXXXXX")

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

fail() {
  echo "FAIL benchmark $*" >&2
  exit 1
}

is_uint() {
  [[ "$1" =~ ^[0-9]+$ ]]
}

is_decimal() {
  [[ "$1" =~ ^[0-9]+(\.[0-9]+)?$ ]]
}

decimal_le() {
  awk -v a="$1" -v b="$2" 'BEGIN { exit !(a <= b) }'
}

decimal_gt() {
  awk -v a="$1" -v b="$2" 'BEGIN { exit !(a > b) }'
}

require_uint() {
  local name=$1 value=$2 positive=$3
  if ! is_uint "$value"; then
    fail "config.$name reason=$name must be a nonnegative integer, got '$value'"
  fi
  if [ "$positive" = "positive" ] && ! decimal_gt "$value" 0; then
    fail "config.$name reason=$name must be positive, got '$value'"
  fi
}

# Parse an explicit GCS endpoint into scheme, host, and optional port. Returns nonzero when the
# endpoint is not http(s)://host[:port]. The values are left in gcs_scheme/gcs_host/gcs_port.
parse_gcs_endpoint() {
  local endpoint=$1 remainder
  gcs_scheme=""
  gcs_host=""
  gcs_port=""
  case "$endpoint" in
    https://*) gcs_scheme=https; remainder=${endpoint#https://} ;;
    http://*) gcs_scheme=http; remainder=${endpoint#http://} ;;
    *) return 1 ;;
  esac
  case "$remainder" in
    "" | */* | *:*:*) return 1 ;;
  esac
  if [[ "$remainder" =~ ^([^:@]+):([0-9]+)$ ]]; then
    gcs_host=${BASH_REMATCH[1]}
    gcs_port=$((10#${BASH_REMATCH[2]}))
  elif [[ "$remainder" =~ ^[^:@]+$ ]]; then
    gcs_host=$remainder
  else
    return 1
  fi
  if [ -z "$gcs_host" ] || [[ "$gcs_host" =~ [[:space:]] ]]; then
    return 1
  fi
  if [ -n "$gcs_port" ]; then
    if [ "$gcs_port" -lt 1 ] || [ "$gcs_port" -gt 65535 ]; then
      return 1
    fi
  fi
  return 0
}

bytes=${BENCHMARK_BYTES:-16777216}
iterations=${BENCHMARK_ITERATIONS:-3}
chunk_size=${BENCHMARK_CHUNK_SIZE:-8388608}
concurrency=${BENCHMARK_CONCURRENCY:-4}
part_size=${BENCHMARK_PART_SIZE:-8388608}
max_attempts=${BENCHMARK_MAX_ATTEMPTS:-3}
multipart_threshold=${BENCHMARK_MULTIPART_THRESHOLD:-4194304}
modes=${BENCHMARK_MODES:-std,leanin}
directions=${BENCHMARK_DIRECTIONS:-download,upload}
protocol=${BENCHMARK_PROTOCOL:-http1}
retain=${BENCHMARK_RETAIN:-0}
retain_bool=false

# The GCS lane is reachable only through the explicit BENCHMARK_GCS=1 opt-in. Required inputs
# are checked here, before any build, RustFS resolution, server start, or network contact.
gcs_lane=0
gcs_scheme=""
gcs_host=""
gcs_port=""
gcs_bucket=""
gcs_access_key=""
gcs_secret_key=""
gcs_endpoint="https://storage.googleapis.com"
if [ "${BENCHMARK_GCS:-}" = "1" ]; then
  gcs_lane=1
  if [ -z "${BENCHMARK_GCS_BUCKET:-}" ]; then
    fail "config.BENCHMARK_GCS_BUCKET reason=missing required environment variable BENCHMARK_GCS_BUCKET"
  fi
  if [ -z "${BENCHMARK_GCS_ACCESS_KEY:-}" ]; then
    fail "config.BENCHMARK_GCS_ACCESS_KEY reason=missing required environment variable BENCHMARK_GCS_ACCESS_KEY"
  fi
  if [ -z "${BENCHMARK_GCS_SECRET_KEY:-}" ]; then
    fail "config.BENCHMARK_GCS_SECRET_KEY reason=missing required environment variable BENCHMARK_GCS_SECRET_KEY"
  fi
  gcs_bucket=$BENCHMARK_GCS_BUCKET
  gcs_access_key=$BENCHMARK_GCS_ACCESS_KEY
  gcs_secret_key=$BENCHMARK_GCS_SECRET_KEY
  if [ -n "${BENCHMARK_GCS_ENDPOINT:-}" ]; then
    gcs_endpoint=$BENCHMARK_GCS_ENDPOINT
  fi
  if ! parse_gcs_endpoint "$gcs_endpoint"; then
    fail "config.BENCHMARK_GCS_ENDPOINT reason=endpoint must be http(s)://host[:port]"
  fi
fi

require_uint BENCHMARK_BYTES "$bytes" positive
require_uint BENCHMARK_ITERATIONS "$iterations" positive
require_uint BENCHMARK_CHUNK_SIZE "$chunk_size" positive
require_uint BENCHMARK_CONCURRENCY "$concurrency" positive
require_uint BENCHMARK_PART_SIZE "$part_size" positive
require_uint BENCHMARK_MAX_ATTEMPTS "$max_attempts" positive
require_uint BENCHMARK_MULTIPART_THRESHOLD "$multipart_threshold" nonnegative

# Effective HTTP/2 DATA coalescing target: 0 means disabled, a positive integer enables.
coalesce_raw=${BENCHMARK_COALESCE_CHUNK_SIZE:-}
coalesce_chunk_size=0
if [ -n "$coalesce_raw" ]; then
  require_uint BENCHMARK_COALESCE_CHUNK_SIZE "$coalesce_raw" nonnegative
  coalesce_chunk_size=$((10#$coalesce_raw))
fi

lane=${BENCHMARK_LANE:-}
if [ -z "$lane" ]; then
  lane=default
fi
case "$lane" in
  default) ;;
  h2-nonretaining | h2-nonretaining-coalesce | h2-retaining | negotiate) ;;
  *) fail "config.BENCHMARK_LANE reason=BENCHMARK_LANE must be default, h2-nonretaining, h2-nonretaining-coalesce, h2-retaining, or negotiate, got '$lane'" ;;
esac
if [ "$lane" != "default" ]; then
  if [ -n "${BENCHMARK_PROTOCOL:-}" ] || [ -n "${BENCHMARK_RETAIN:-}" ]; then
    fail "config.BENCHMARK_LANE reason=BENCHMARK_PROTOCOL and BENCHMARK_RETAIN must be unset when BENCHMARK_LANE is $lane"
  fi
  case "$lane" in
    h2-nonretaining)
      if decimal_gt "$coalesce_chunk_size" 0; then
        fail "config.BENCHMARK_LANE reason=BENCHMARK_COALESCE_CHUNK_SIZE must be unset or 0 when BENCHMARK_LANE is $lane"
      fi
      protocol=http2
      retain=0
      if ! decimal_gt "$bytes" "$chunk_size" || ! decimal_gt "$chunk_size" 65535 || ! decimal_gt "$concurrency" 1; then
        fail "config.BENCHMARK_LANE reason=BENCHMARK_LANE=h2-nonretaining requires BENCHMARK_BYTES > BENCHMARK_CHUNK_SIZE > 65535 and BENCHMARK_CONCURRENCY > 1, got bytes=$bytes chunk=$chunk_size concurrency=$concurrency"
      fi
      ;;
    h2-nonretaining-coalesce)
      if ! decimal_gt "$coalesce_chunk_size" 0; then
        coalesce_chunk_size=65536
      fi
      protocol=http2
      retain=0
      if ! decimal_gt "$bytes" "$chunk_size" || ! decimal_gt "$chunk_size" 65535 || ! decimal_gt "$concurrency" 1; then
        fail "config.BENCHMARK_LANE reason=BENCHMARK_LANE=h2-nonretaining-coalesce requires BENCHMARK_BYTES > BENCHMARK_CHUNK_SIZE > 65535 and BENCHMARK_CONCURRENCY > 1, got bytes=$bytes chunk=$chunk_size concurrency=$concurrency"
      fi
      ;;
    h2-retaining)
      if decimal_gt "$coalesce_chunk_size" 0; then
        fail "config.BENCHMARK_LANE reason=BENCHMARK_COALESCE_CHUNK_SIZE must be unset or 0 when BENCHMARK_LANE is $lane"
      fi
      protocol=http2
      retain=1
      ;;
    negotiate)
      if decimal_gt "$coalesce_chunk_size" 0; then
        fail "config.BENCHMARK_LANE reason=BENCHMARK_COALESCE_CHUNK_SIZE must be unset or 0 when BENCHMARK_LANE is $lane"
      fi
      protocol=negotiate
      retain=0
      ;;
  esac
fi

case "$protocol" in
  http1 | http2 | negotiate) ;;
  *) fail "config.BENCHMARK_PROTOCOL reason=BENCHMARK_PROTOCOL must be http1, http2, or negotiate, got '$protocol'" ;;
esac
case "$retain" in
  0 | 1) ;;
  *) fail "config.BENCHMARK_RETAIN reason=BENCHMARK_RETAIN must be 0 or 1, got '$retain'" ;;
esac
if [ "$retain" = "1" ]; then
  retain_bool=true
fi

IFS=',' read -r -a mode_list <<< "$modes"
IFS=',' read -r -a direction_list <<< "$directions"
if [ "${#mode_list[@]}" -eq 0 ] || [ "${#direction_list[@]}" -eq 0 ]; then
  fail "config.modes reason=modes and directions must not be empty"
fi
for mode in "${mode_list[@]}"; do
  case "$mode" in
    std | leanin) ;;
    *) fail "config.modes reason=unknown mode '$mode'" ;;
  esac
done
for direction in "${direction_list[@]}"; do
  case "$direction" in
    download | upload) ;;
    *) fail "config.directions reason=unknown direction '$direction'" ;;
  esac
done

# Compile the resource wrapper and build the benchmark before starting the service, so a build
# failure does not leave a server running.
if ! cc -O2 -std=c11 -Wall -Wextra \
    -o "$artifacts/blob-benchmark-rusage" "$bench_dir/rusage.c"; then
  fail "client.rusage reason=cc could not compile rusage.c"
fi

cd "$bench_dir"
if ! lake build blob-transfer-benchmark; then
  fail "client.build reason=lake build blob-transfer-benchmark failed"
fi
bench_exe="$bench_dir/.lake/build/bin/blob-transfer-benchmark"
if [ ! -x "$bench_exe" ]; then
  fail "client.executable reason=Lake build did not produce blob-transfer-benchmark"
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

mkdir -p "$artifacts/home" "$artifacts/tmp"

endpoint_scheme=""
endpoint_host=""
endpoint_port=""
endpoint_region=""
client_bucket=""
client_access_key=""
client_secret_key=""

if [ "$gcs_lane" -eq 1 ]; then
  endpoint_scheme=$gcs_scheme
  endpoint_host=$gcs_host
  endpoint_port=$gcs_port
  endpoint_region="auto"
  client_bucket=$gcs_bucket
  client_access_key=$gcs_access_key
  client_secret_key=$gcs_secret_key
  echo "INFO benchmark lane=gcs endpoint=$endpoint_scheme://$endpoint_host region=auto" >&2
else
  # The service package is resolved from the locked nixpkgs revision, never from PATH.
  if ! rustfs_bin=$(nix shell --inputs-from "path:$repo_root" nixpkgs#rustfs \
      -c sh -c 'command -v rustfs'); then
    fail "server.binary reason=locked nixpkgs rustfs package could not be resolved"
  fi
  if [ -z "$rustfs_bin" ] || [ ! -x "$rustfs_bin" ]; then
    fail "server.binary reason=locked nixpkgs rustfs package did not provide an executable"
  fi

  if ! port=$(pick_port); then
    fail "server.port reason=no free loopback port could be found"
  fi

  access_key="benchmark-test-access-key"
  secret_key="benchmark-test-secret-key"
  region="us-east-1"
  bucket="blob-transfer-benchmark"

  mkdir -p "$artifacts/vol"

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

  endpoint_scheme="http"
  endpoint_host="127.0.0.1"
  endpoint_port=$port
  endpoint_region=$region
  client_bucket=$bucket
  client_access_key=$access_key
  client_secret_key=$secret_key
fi

declare -A seen_routes=()
row_count=0

assert_row() {
  local expected_mode=$1 expected_direction=$2 output=$3
  local line_count row
  line_count=$(printf '%s\n' "$output" | awk 'NF { count++ } END { print count + 0 }')
  if [ "$line_count" -ne 1 ]; then
    fail "row.$expected_mode.$expected_direction reason=expected one nonempty row, got $line_count"
  fi
  row=$(printf '%s\n' "$output" | awk 'NF { print; exit }')
  case "$row" in
    BENCHMARK\ *) ;;
    *) fail "row.$expected_mode.$expected_direction reason=row does not start with BENCHMARK: $row" ;;
  esac

  local -A fields=()
  local token key value
  for token in $row; do
    if [ "$token" = "BENCHMARK" ]; then
      continue
    fi
    case "$token" in
      *=*)
        key=${token%%=*}
        value=${token#*=}
        if [ -n "${fields[$key]+x}" ]; then
          fail "row.$expected_mode.$expected_direction reason=duplicate field '$key'"
        fi
        fields[$key]=$value
        ;;
      *)
        fail "row.$expected_mode.$expected_direction reason=malformed field '$token'"
        ;;
    esac
  done

  local required
  for required in route mode direction bytes iterations bytes_total wall_ns wall_ms \
      throughput_mib_s latency_min_ms latency_median_ms latency_max_ms cpu_user_ms \
      cpu_sys_ms peak_rss_kib verified status protocol retain coalesce; do
    if [ -z "${fields[$required]+x}" ] || [ -z "${fields[$required]}" ]; then
      fail "row.$expected_mode.$expected_direction reason=missing field '$required'"
    fi
  done

  local expected_route
  case "$expected_mode/$expected_direction" in
    std/download) expected_route="Blob.Transfer.Std.downloadObjectToFile" ;;
    std/upload) expected_route="Blob.Transfer.Std.uploadFileToObject" ;;
    leanin/download) expected_route="Blob.Transfer.Leanin.download" ;;
    leanin/upload) expected_route="Blob.Transfer.Leanin.uploadFile" ;;
    *) fail "row.$expected_mode.$expected_direction reason=unsupported combination" ;;
  esac

  [ "${fields[route]}" = "$expected_route" ] ||
    fail "row.$expected_mode.$expected_direction reason=route '${fields[route]}' does not match '$expected_route'"
  [ "${fields[mode]}" = "$expected_mode" ] ||
    fail "row.$expected_mode.$expected_direction reason=mode '${fields[mode]}' does not match '$expected_mode'"
  [ "${fields[direction]}" = "$expected_direction" ] ||
    fail "row.$expected_mode.$expected_direction reason=direction '${fields[direction]}' does not match '$expected_direction'"
  [ "${fields[status]}" = "PASS" ] ||
    fail "row.$expected_mode.$expected_direction reason=status '${fields[status]}' is not PASS"
  [ "${fields[verified]}" = "PASS" ] ||
    fail "row.$expected_mode.$expected_direction reason=verified '${fields[verified]}' is not PASS"

  local expected_protocol expected_retain expected_coalesce
  if [ "$expected_mode" = "std" ]; then
    expected_protocol="std"
    expected_retain="std"
    expected_coalesce="std"
  else
    expected_protocol=$protocol
    expected_retain=$retain_bool
    if decimal_gt "$coalesce_chunk_size" 0; then
      expected_coalesce=$coalesce_chunk_size
    else
      expected_coalesce="none"
    fi
  fi
  [ "${fields[protocol]}" = "$expected_protocol" ] ||
    fail "row.$expected_mode.$expected_direction reason=protocol '${fields[protocol]}' does not match '$expected_protocol'"
  [ "${fields[retain]}" = "$expected_retain" ] ||
    fail "row.$expected_mode.$expected_direction reason=retain '${fields[retain]}' does not match '$expected_retain'"
  [ "${fields[coalesce]}" = "$expected_coalesce" ] ||
    fail "row.$expected_mode.$expected_direction reason=coalesce '${fields[coalesce]}' does not match '$expected_coalesce'"

  local expected_bytes_total=$(( bytes * iterations ))
  [ "${fields[bytes]}" = "$bytes" ] ||
    fail "row.$expected_mode.$expected_direction reason=bytes '${fields[bytes]}' != '$bytes'"
  [ "${fields[iterations]}" = "$iterations" ] ||
    fail "row.$expected_mode.$expected_direction reason=iterations '${fields[iterations]}' != '$iterations'"
  [ "${fields[bytes_total]}" = "$expected_bytes_total" ] ||
    fail "row.$expected_mode.$expected_direction reason=bytes_total '${fields[bytes_total]}' != '$expected_bytes_total'"

  is_uint "${fields[wall_ns]}" && decimal_gt "${fields[wall_ns]}" 0 ||
    fail "row.$expected_mode.$expected_direction reason=wall_ns '${fields[wall_ns]}' is not a positive integer"
  is_decimal "${fields[wall_ms]}" && decimal_gt "${fields[wall_ms]}" 0 ||
    fail "row.$expected_mode.$expected_direction reason=wall_ms '${fields[wall_ms]}' is not positive"
  is_decimal "${fields[throughput_mib_s]}" && decimal_gt "${fields[throughput_mib_s]}" 0 ||
    fail "row.$expected_mode.$expected_direction reason=throughput_mib_s '${fields[throughput_mib_s]}' is not positive"

  local latency_field
  for latency_field in latency_min_ms latency_median_ms latency_max_ms; do
    is_decimal "${fields[$latency_field]}" ||
      fail "row.$expected_mode.$expected_direction reason=$latency_field '${fields[$latency_field]}' is not a finite nonnegative number"
  done
  decimal_le "${fields[latency_min_ms]}" "${fields[latency_median_ms]}" ||
    fail "row.$expected_mode.$expected_direction reason=latency_min_ms exceeds latency_median_ms"
  decimal_le "${fields[latency_median_ms]}" "${fields[latency_max_ms]}" ||
    fail "row.$expected_mode.$expected_direction reason=latency_median_ms exceeds latency_max_ms"

  for latency_field in cpu_user_ms cpu_sys_ms; do
    is_decimal "${fields[$latency_field]}" ||
      fail "row.$expected_mode.$expected_direction reason=$latency_field '${fields[$latency_field]}' is not a finite nonnegative number"
  done

  is_uint "${fields[peak_rss_kib]}" && decimal_gt "${fields[peak_rss_kib]}" 0 ||
    fail "row.$expected_mode.$expected_direction reason=peak_rss_kib '${fields[peak_rss_kib]}' is not a positive integer"

  local route_key="$expected_mode/$expected_direction"
  if [ -n "${seen_routes[$route_key]+x}" ]; then
    fail "row.$route_key reason=duplicate row for $route_key"
  fi
  seen_routes[$route_key]=1
  row_count=$((row_count + 1))
  echo "$row"
}

for mode in "${mode_list[@]}"; do
  for direction in "${direction_list[@]}"; do
    work_dir="$artifacts/work/$mode-$direction"
    mkdir -p "$work_dir"

    # The benchmark process gets a clean environment too: only the explicit BENCHMARK_* inputs
    # below are present, never an ambient AWS or GCS setting.
    client_env=("$(command -v env)" -i
      "HOME=$artifacts/home"
      "TMPDIR=$artifacts/tmp"
      "BENCHMARK_SCHEME=$endpoint_scheme"
      "BENCHMARK_HOST=$endpoint_host"
      "BENCHMARK_PORT=$endpoint_port"
      "BENCHMARK_REGION=$endpoint_region"
      "BENCHMARK_BUCKET=$client_bucket"
      "BENCHMARK_ACCESS_KEY=$client_access_key"
      "BENCHMARK_SECRET_KEY=$client_secret_key"
      "BENCHMARK_MODE=$mode"
      "BENCHMARK_DIRECTION=$direction"
      "BENCHMARK_BYTES=$bytes"
      "BENCHMARK_ITERATIONS=$iterations"
      "BENCHMARK_CHUNK_SIZE=$chunk_size"
      "BENCHMARK_CONCURRENCY=$concurrency"
      "BENCHMARK_PART_SIZE=$part_size"
      "BENCHMARK_MAX_ATTEMPTS=$max_attempts"
      "BENCHMARK_MULTIPART_THRESHOLD=$multipart_threshold"
      "BENCHMARK_PROTOCOL=$protocol"
      "BENCHMARK_RETAIN=$retain"
      "BENCHMARK_COALESCE_CHUNK_SIZE=$coalesce_chunk_size"
      "BENCHMARK_WORK_DIR=$work_dir")
    if [ -n "${PATH:-}" ]; then
      client_env+=("PATH=$PATH")
    fi
    if [ -n "${LD_LIBRARY_PATH:-}" ]; then
      client_env+=("LD_LIBRARY_PATH=$LD_LIBRARY_PATH")
    fi
    if [ "$gcs_lane" -eq 1 ]; then
      # The GCS bucket is pre-created by the operator and is never created by the benchmark.
      client_env+=("BENCHMARK_PREEXISTING_BUCKET=1")
      # TLS trust settings are not cloud credentials; forward them so an HTTPS endpoint verifies.
      if [ -n "${SSL_CERT_FILE:-}" ]; then
        client_env+=("SSL_CERT_FILE=$SSL_CERT_FILE")
      fi
      if [ -n "${SSL_CERT_DIR:-}" ]; then
        client_env+=("SSL_CERT_DIR=$SSL_CERT_DIR")
      fi
      if [ -n "${NIX_SSL_CERT_FILE:-}" ]; then
        client_env+=("NIX_SSL_CERT_FILE=$NIX_SSL_CERT_FILE")
      fi
    fi

    if ! output=$("${client_env[@]}" "$rusage_exe" "$bench_exe" 2>"$artifacts/benchmark-$mode-$direction.err"); then
      cat "$artifacts/benchmark-$mode-$direction.err" >&2 || true
      fail "run.$mode.$direction reason=benchmark process failed"
    fi
    if [ -s "$artifacts/benchmark-$mode-$direction.err" ]; then
      cat "$artifacts/benchmark-$mode-$direction.err" >&2 || true
    fi
    assert_row "$mode" "$direction" "$output"
  done
done

expected_rows=$(( ${#mode_list[@]} * ${#direction_list[@]} ))
if [ "$row_count" -ne "$expected_rows" ]; then
  fail "rows.count reason=expected $expected_rows rows, observed $row_count"
fi
