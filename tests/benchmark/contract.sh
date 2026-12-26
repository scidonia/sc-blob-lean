#!/usr/bin/env bash
# Behavior contract runner for tests/benchmark/run.sh (D7B1 and D7B2).
#
# Invokes the loopback transfer benchmark from the repository root for each scenario, parses
# BENCHMARK rows as structured key=value fields, prints one PASS/FAIL line per assertion, and exits
# nonzero on any mismatch.
set -uo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$repo_root"

failures=0

record() {
  local name=$1 ok=$2 detail=${3:-}
  if [ "$ok" = "1" ]; then
    printf 'PASS %s\n' "$name"
  else
    failures=$((failures + 1))
    if [ -n "$detail" ]; then
      printf 'FAIL %s: %s\n' "$name" "$detail"
    else
      printf 'FAIL %s\n' "$name"
    fi
  fi
}

ok_if() {
  if "$@"; then
    printf '1'
  else
    printf '0'
  fi
}

is_uint() { [[ "$1" =~ ^[0-9]+$ ]]; }
is_decimal() { [[ "$1" =~ ^[0-9]+(\.[0-9]+)?$ ]]; }
dec_gt() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a > b) }'; }
dec_le() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a <= b) }'; }
is_positive_uint() { is_uint "$1" && dec_gt "$1" 0; }
is_positive_decimal() { is_decimal "$1" && dec_gt "$1" 0; }
is_nonneg_decimal() { is_decimal "$1"; }

tmp_dir=$(mktemp -d)
trap 'rm -rf "$tmp_dir"' EXIT

# ---------------------------------------------------------------------------
# D7B1 — loopback rows have the promised schema and verified transfers
# ---------------------------------------------------------------------------

out1="$tmp_dir/d7b1.out"
err1="$tmp_dir/d7b1.err"

env \
  -u BENCHMARK_COALESCE_CHUNK_SIZE \
  AWS_ACCESS_KEY_ID=decoy-aws-access-key \
  AWS_SECRET_ACCESS_KEY=decoy-aws-secret-key \
  AWS_ENDPOINT_URL=http://127.0.0.1:1 \
  GCS_BUCKET=decoy-gcs-bucket \
  GOOGLE_CLOUD_PROJECT=decoy-google-project \
  BENCHMARK_BYTES=262144 \
  BENCHMARK_ITERATIONS=1 \
  BENCHMARK_CHUNK_SIZE=131072 \
  BENCHMARK_CONCURRENCY=1 \
  BENCHMARK_PART_SIZE=131072 \
  BENCHMARK_MULTIPART_THRESHOLD=1048576 \
  tests/benchmark/run.sh >"$out1" 2>"$err1"
status1=$?

record "D7B1.run.exit_zero" "$(ok_if [ "$status1" -eq 0 ])" \
  "exit=$status1; stderr tail: $(tail -n 5 "$err1" | tr '\n' ' ')"

declare -A F_FIELD F_DETAIL F_PARSE_OK

mapfile -t raw_rows < <(grep -E '^BENCHMARK' "$out1" || true)
row_total=${#raw_rows[@]}

record "D7B1.rows.count_four" "$(ok_if [ "$row_total" -eq 4 ])" \
  "observed $row_total BENCHMARK rows"

parse_row() {
  local idx=$1 row=${raw_rows[$1]}
  local -a tokens
  read -r -a tokens <<< "$row"
  F_PARSE_OK[$idx]=1
  F_DETAIL[$idx]=""
  local position=0 token key value fk
  for token in "${tokens[@]}"; do
    position=$((position + 1))
    if [ "$position" -eq 1 ]; then
      if [ "$token" != "BENCHMARK" ]; then
        F_PARSE_OK[$idx]=0
        F_DETAIL[$idx]="first token '$token' is not BENCHMARK"
      fi
      continue
    fi
    if [[ "$token" != *=* ]]; then
      F_PARSE_OK[$idx]=0
      F_DETAIL[$idx]="malformed field '$token'"
      continue
    fi
    key=${token%%=*}
    value=${token#*=}
    if [ -z "$key" ]; then
      F_PARSE_OK[$idx]=0
      F_DETAIL[$idx]="empty field key"
      continue
    fi
    fk="${idx}/${key}"
    if [ -n "${F_FIELD[$fk]+x}" ]; then
      F_PARSE_OK[$idx]=0
      F_DETAIL[$idx]="duplicate field '$key'"
      continue
    fi
    F_FIELD[$fk]="$value"
  done
}

has_field() {
  local fk="$1/$2"
  [ -n "${F_FIELD[$fk]+x}" ]
}

field() {
  local fk="$1/$2"
  printf '%s' "${F_FIELD[$fk]-}"
}

required_fields=(route mode direction bytes iterations bytes_total wall_ns wall_ms \
  throughput_mib_s latency_min_ms latency_median_ms latency_max_ms cpu_user_ms cpu_sys_ms \
  peak_rss_kib verified status coalesce)

expected_route_for() {
  case "$1" in
    std/download) printf '%s' "Blob.Transfer.Std.downloadObjectToFile" ;;
    std/upload) printf '%s' "Blob.Transfer.Std.uploadFileToObject" ;;
    leanin/download) printf '%s' "Blob.Transfer.Leanin.download" ;;
    leanin/upload) printf '%s' "Blob.Transfer.Leanin.uploadFile" ;;
  esac
}

expected_coalesce_for() {
  local mode=${1%%/*}
  if [ "$mode" = "std" ]; then
    printf '%s' "std"
  else
    printf '%s' "none"
  fi
}

check_row() {
  local key=$1 idx=${2:-}
  local mode=${key%%/*}
  local direction=${key#*/}
  local prefix="D7B1.$key"
  local parse_ok parse_detail missing_fields field_name expected_route
  local expected_coalesce actual_coalesce
  local bytes iterations bytes_total expected_total relation
  local wall_ns wall_ms throughput
  local lmin lmed lmax
  local cpu_user cpu_sys peak_rss verified status
  local order

  if [ -n "$idx" ]; then
    parse_ok=${F_PARSE_OK[$idx]:-0}
    parse_detail=${F_DETAIL[$idx]:-}
  else
    parse_ok=0
    parse_detail="row missing"
  fi
  record "$prefix.row_parse" "$(ok_if [ "$parse_ok" = "1" ])" "${parse_detail:-}"

  missing_fields=""
  for field_name in "${required_fields[@]}"; do
    if [ -z "$idx" ] || ! has_field "$idx" "$field_name" || \
        [ -z "$(field "$idx" "$field_name")" ]; then
      missing_fields+="$field_name "
    fi
  done
  record "$prefix.fields_present" "$(ok_if [ -z "$missing_fields" ])" \
    "missing: ${missing_fields:-none}"

  expected_route=$(expected_route_for "$key")
  local actual_route actual_mode actual_direction
  actual_route=$(field "$idx" route)
  actual_mode=$(field "$idx" mode)
  actual_direction=$(field "$idx" direction)

  record "$prefix.route_bind" "$(ok_if [ "$actual_route" = "$expected_route" ])" \
    "route='$actual_route' expected='$expected_route'"
  record "$prefix.mode_bind" "$(ok_if [ "$actual_mode" = "$mode" ])" \
    "mode='$actual_mode' expected='$mode'"
  record "$prefix.direction_bind" "$(ok_if [ "$actual_direction" = "$direction" ])" \
    "direction='$actual_direction' expected='$direction'"

  expected_coalesce=$(expected_coalesce_for "$key")
  actual_coalesce=$(field "$idx" coalesce)
  record "$prefix.coalesce_bind" "$(ok_if [ "$actual_coalesce" = "$expected_coalesce" ])" \
    "coalesce='$actual_coalesce' expected='$expected_coalesce'"

  bytes=$(field "$idx" bytes)
  iterations=$(field "$idx" iterations)
  bytes_total=$(field "$idx" bytes_total)

  record "$prefix.bytes_eq" "$(ok_if [ "$bytes" = "262144" ])" \
    "bytes='$bytes' expected='262144'"
  record "$prefix.iterations_eq" "$(ok_if [ "$iterations" = "1" ])" \
    "iterations='$iterations' expected='1'"

  relation=0
  if is_uint "$bytes" && is_uint "$iterations" && is_uint "$bytes_total"; then
    expected_total=$((10#$bytes * 10#$iterations))
    if [ "$bytes_total" = "$expected_total" ] && [ "$bytes_total" = "262144" ]; then
      relation=1
    fi
  fi
  record "$prefix.bytes_total_relation" "$relation" \
    "bytes_total='$bytes_total' bytes='$bytes' iterations='$iterations'"

  wall_ns=$(field "$idx" wall_ns)
  wall_ms=$(field "$idx" wall_ms)
  throughput=$(field "$idx" throughput_mib_s)

  record "$prefix.wall_ns_positive_integer" "$(ok_if is_positive_uint "$wall_ns")" \
    "wall_ns='$wall_ns'"
  record "$prefix.wall_ms_positive_decimal" "$(ok_if is_positive_decimal "$wall_ms")" \
    "wall_ms='$wall_ms'"
  record "$prefix.throughput_positive_decimal" \
    "$(ok_if is_positive_decimal "$throughput")" "throughput_mib_s='$throughput'"

  lmin=$(field "$idx" latency_min_ms)
  lmed=$(field "$idx" latency_median_ms)
  lmax=$(field "$idx" latency_max_ms)

  record "$prefix.latency_min_finite_nonnegative" \
    "$(ok_if is_nonneg_decimal "$lmin")" "latency_min_ms='$lmin'"
  record "$prefix.latency_median_finite_nonnegative" \
    "$(ok_if is_nonneg_decimal "$lmed")" "latency_median_ms='$lmed'"
  record "$prefix.latency_max_finite_nonnegative" \
    "$(ok_if is_nonneg_decimal "$lmax")" "latency_max_ms='$lmax'"

  order=0
  if is_decimal "$lmin" && is_decimal "$lmed" && is_decimal "$lmax" && \
      dec_le "$lmin" "$lmed" && dec_le "$lmed" "$lmax"; then
    order=1
  fi
  record "$prefix.latency_order" "$order" \
    "min='$lmin' median='$lmed' max='$lmax'"

  cpu_user=$(field "$idx" cpu_user_ms)
  cpu_sys=$(field "$idx" cpu_sys_ms)

  record "$prefix.cpu_user_finite_nonnegative" \
    "$(ok_if is_nonneg_decimal "$cpu_user")" "cpu_user_ms='$cpu_user'"
  record "$prefix.cpu_sys_finite_nonnegative" \
    "$(ok_if is_nonneg_decimal "$cpu_sys")" "cpu_sys_ms='$cpu_sys'"

  peak_rss=$(field "$idx" peak_rss_kib)
  record "$prefix.peak_rss_positive_integer" "$(ok_if is_positive_uint "$peak_rss")" \
    "peak_rss_kib='$peak_rss'"

  verified=$(field "$idx" verified)
  status=$(field "$idx" status)
  record "$prefix.verified_pass" "$(ok_if [ "$verified" = "PASS" ])" \
    "verified='$verified'"
  record "$prefix.status_pass" "$(ok_if [ "$status" = "PASS" ])" \
    "status='$status'"
}

declare -A SLOT KEY_COUNT

for ((idx = 0; idx < row_total; idx++)); do
  parse_row "$idx"
  row_mode=$(field "$idx" mode)
  row_direction=$(field "$idx" direction)
  if [ -n "$row_mode" ] && [ -n "$row_direction" ]; then
    row_key="$row_mode/$row_direction"
    KEY_COUNT[$row_key]=$(( ${KEY_COUNT[$row_key]:-0} + 1 ))
    if [ -z "${SLOT[$row_key]+x}" ]; then
      SLOT[$row_key]="$idx"
    fi
  fi
done

expected_keys=(std/download std/upload leanin/download leanin/upload)

for key in "${expected_keys[@]}"; do
  count=${KEY_COUNT[$key]:-0}
  record "D7B1.$key.row_present_once" "$(ok_if [ "$count" -eq 1 ])" \
    "observed $count rows for $key"
done

extra_keys=""
duplicate_keys=""
for key in "${!KEY_COUNT[@]}"; do
  case " ${expected_keys[*]} " in
    *" $key "*) ;;
    *) extra_keys+="$key " ;;
  esac
  if [ "${KEY_COUNT[$key]}" -gt 1 ]; then
    duplicate_keys+="$key "
  fi
done

record "D7B1.rows.no_extra_keys" "$(ok_if [ -z "$extra_keys" ])" \
  "extra row keys: ${extra_keys:-none}"
record "D7B1.rows.no_duplicates" "$(ok_if [ -z "$duplicate_keys" ])" \
  "duplicate row keys: ${duplicate_keys:-none}"

for key in "${expected_keys[@]}"; do
  check_row "$key" "${SLOT[$key]:-}"
done

leaked=""
for decoy in decoy-aws-access-key decoy-aws-secret-key; do
  if grep -Fq -- "$decoy" "$out1" "$err1"; then
    leaked+="$decoy "
  fi
done
record "D7B1.output.decoy_credentials_absent" "$(ok_if [ -z "$leaked" ])" \
  "present: ${leaked:-none}"

# ---------------------------------------------------------------------------
# D7B2 — invalid benchmark configuration is refused before any benchmark row
# ---------------------------------------------------------------------------

out2="$tmp_dir/d7b2.out"
err2="$tmp_dir/d7b2.err"

env -u BENCHMARK_COALESCE_CHUNK_SIZE BENCHMARK_MODES=bogus tests/benchmark/run.sh >"$out2" 2>"$err2"
status2=$?

record "D7B2.run.exit_nonzero" "$(ok_if [ "$status2" -ne 0 ])" "exit=$status2"

has_row=0
if grep -Eq '^BENCHMARK' "$out2"; then
  has_row=1
fi
record "D7B2.stdout.no_benchmark_row" "$(ok_if [ "$has_row" -eq 0 ])" \
  "stdout: $(tr '\n' ' ' <"$out2")"

expected_message="FAIL benchmark config.modes reason=unknown mode 'bogus'"
named=0
if grep -Fxq -- "$expected_message" "$out2" "$err2"; then
  named=1
fi
record "D7B2.failure.names_refused_config_modes" "$named" \
  "expected line '$expected_message'; stderr: $(tr '\n' ' ' <"$err2")"

if [ "$failures" -ne 0 ]; then
  exit 1
fi
exit 0
