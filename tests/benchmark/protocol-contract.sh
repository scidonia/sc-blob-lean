#!/usr/bin/env bash
# Behavior contract runner for the protocol and retain lanes of tests/benchmark/run.sh
# (PL1-PL6).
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

base_overrides=(
  BENCHMARK_BYTES=262144
  BENCHMARK_ITERATIONS=1
  BENCHMARK_CHUNK_SIZE=131072
  BENCHMARK_CONCURRENCY=1
  BENCHMARK_PART_SIZE=131072
  BENCHMARK_MULTIPART_THRESHOLD=1048576
)

# Single-range overrides for the PL5 and PL6 HTTP/2 scenarios; applied after base_overrides so
# BENCHMARK_CHUNK_SIZE=262144 is effective.
single_range_overrides=(
  BENCHMARK_BYTES=262144
  BENCHMARK_ITERATIONS=1
  BENCHMARK_CHUNK_SIZE=262144
  BENCHMARK_CONCURRENCY=1
  BENCHMARK_PART_SIZE=262144
  BENCHMARK_MULTIPART_THRESHOLD=1048576
)

# Run tests/benchmark/run.sh with inherited GCS, protocol, retain, mode, and direction variables
# cleared, then the scenario's explicit variables and the bounded overrides.
run_scenario() {
  local out=$1 err=$2
  shift 2
  env \
    -u BENCHMARK_GCS \
    -u BENCHMARK_GCS_BUCKET \
    -u BENCHMARK_GCS_ACCESS_KEY \
    -u BENCHMARK_GCS_SECRET_KEY \
    -u BENCHMARK_GCS_ENDPOINT \
    -u BENCHMARK_PROTOCOL \
    -u BENCHMARK_RETAIN \
    -u BENCHMARK_MODES \
    -u BENCHMARK_DIRECTIONS \
    AWS_ACCESS_KEY_ID=decoy-aws-access-key \
    AWS_SECRET_ACCESS_KEY=decoy-aws-secret-key \
    AWS_ENDPOINT_URL=http://127.0.0.1:1 \
    GCS_BUCKET=decoy-gcs-bucket \
    GOOGLE_CLOUD_PROJECT=decoy-google-project \
    "$@" \
    "${base_overrides[@]}" \
    tests/benchmark/run.sh >"$out" 2>"$err"
}

# Same clean environment and decoy credentials, but with the single-range override set applied
# after the common overrides.
run_single_range_scenario() {
  local out=$1 err=$2
  shift 2
  env \
    -u BENCHMARK_GCS \
    -u BENCHMARK_GCS_BUCKET \
    -u BENCHMARK_GCS_ACCESS_KEY \
    -u BENCHMARK_GCS_SECRET_KEY \
    -u BENCHMARK_GCS_ENDPOINT \
    -u BENCHMARK_PROTOCOL \
    -u BENCHMARK_RETAIN \
    -u BENCHMARK_MODES \
    -u BENCHMARK_DIRECTIONS \
    AWS_ACCESS_KEY_ID=decoy-aws-access-key \
    AWS_SECRET_ACCESS_KEY=decoy-aws-secret-key \
    AWS_ENDPOINT_URL=http://127.0.0.1:1 \
    GCS_BUCKET=decoy-gcs-bucket \
    GOOGLE_CLOUD_PROJECT=decoy-google-project \
    "$@" \
    "${base_overrides[@]}" \
    "${single_range_overrides[@]}" \
    tests/benchmark/run.sh >"$out" 2>"$err"
}

check_refusal() {
  local name=$1 status=$2 out=$3 err=$4 expected=$5
  record "$name.run.exit_nonzero" "$(ok_if [ "$status" -ne 0 ])" "exit=$status"

  local has_row=0
  if grep -Eq '^BENCHMARK' "$out"; then
    has_row=1
  fi
  record "$name.stdout.no_benchmark_row" "$(ok_if [ "$has_row" -eq 0 ])" \
    "stdout: $(tr '\n' ' ' <"$out")"

  local named=0
  if grep -Fxq -- "$expected" "$out" "$err"; then
    named=1
  fi
  record "$name.failure.names_refused_config" "$named" \
    "expected line '$expected'; stderr: $(tr '\n' ' ' <"$err")"
}

# ---------------------------------------------------------------------------
# PL1 — invalid BENCHMARK_PROTOCOL is refused before any benchmark row
# ---------------------------------------------------------------------------

out1="$tmp_dir/pl1.out"
err1="$tmp_dir/pl1.err"
run_scenario "$out1" "$err1" \
  BENCHMARK_PROTOCOL=http3 \
  BENCHMARK_MODES=leanin \
  BENCHMARK_DIRECTIONS=download
status1=$?
check_refusal "PL1" "$status1" "$out1" "$err1" \
  "FAIL benchmark config.BENCHMARK_PROTOCOL reason=BENCHMARK_PROTOCOL must be http1, http2, or negotiate, got 'http3'"

# ---------------------------------------------------------------------------
# PL2 — invalid BENCHMARK_RETAIN is refused before any benchmark row
# ---------------------------------------------------------------------------

out2="$tmp_dir/pl2.out"
err2="$tmp_dir/pl2.err"
run_scenario "$out2" "$err2" \
  BENCHMARK_RETAIN=2 \
  BENCHMARK_MODES=leanin \
  BENCHMARK_DIRECTIONS=download
status2=$?
check_refusal "PL2" "$status2" "$out2" "$err2" \
  "FAIL benchmark config.BENCHMARK_RETAIN reason=BENCHMARK_RETAIN must be 0 or 1, got '2'"

# ---------------------------------------------------------------------------
# PL3 and PL4 — structured rows bind protocol and retain
# ---------------------------------------------------------------------------

declare -A F_FIELD F_DETAIL F_PARSE_OK SLOT KEY_COUNT
declare -a raw_rows

reset_rows() {
  F_FIELD=()
  F_DETAIL=()
  F_PARSE_OK=()
  SLOT=()
  KEY_COUNT=()
  raw_rows=()
}

has_field() {
  local fk="$1/$2"
  [ -n "${F_FIELD[$fk]+x}" ]
}

field() {
  local fk="$1/$2"
  printf '%s' "${F_FIELD[$fk]-}"
}

parse_row() {
  local idx=$1 row=${raw_rows[$1]}
  local -a tokens
  read -r -a tokens <<<"$row"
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

required_fields=(route mode direction bytes iterations bytes_total wall_ns wall_ms \
  throughput_mib_s latency_min_ms latency_median_ms latency_max_ms cpu_user_ms cpu_sys_ms \
  peak_rss_kib verified status protocol retain)

expected_route_for() {
  case "$1" in
    std/download) printf '%s' "Blob.Transfer.Std.downloadObjectToFile" ;;
    std/upload) printf '%s' "Blob.Transfer.Std.uploadFileToObject" ;;
    leanin/download) printf '%s' "Blob.Transfer.Leanin.download" ;;
    leanin/upload) printf '%s' "Blob.Transfer.Leanin.uploadFile" ;;
  esac
}

expected_protocol_for() {
  local mode=${1%%/*}
  if [ "$mode" = "std" ]; then
    printf '%s' "std"
  else
    printf '%s' "$2"
  fi
}

expected_retain_for() {
  local mode=${1%%/*}
  if [ "$mode" = "std" ]; then
    printf '%s' "std"
  else
    printf '%s' "$2"
  fi
}

check_row() {
  local name=$1 key=$2 idx=${3:-} expected_protocol_invocation=$4 expected_retain_invocation=$5
  local mode=${key%%/*}
  local direction=${key#*/}
  local prefix="$name.$key"
  local parse_ok parse_detail missing_fields field_name expected_route
  local expected_protocol expected_retain actual_protocol actual_retain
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

  expected_protocol=$(expected_protocol_for "$key" "$expected_protocol_invocation")
  expected_retain=$(expected_retain_for "$key" "$expected_retain_invocation")
  actual_protocol=$(field "$idx" protocol)
  actual_retain=$(field "$idx" retain)

  record "$prefix.protocol_bind" "$(ok_if [ "$actual_protocol" = "$expected_protocol" ])" \
    "protocol='$actual_protocol' expected='$expected_protocol'"
  record "$prefix.retain_bind" "$(ok_if [ "$actual_retain" = "$expected_retain" ])" \
    "retain='$actual_retain' expected='$expected_retain'"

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

check_lane_scenario() {
  local name=$1 out=$2 err=$3 status=$4 expected_protocol=$5 expected_retain=$6

  reset_rows

  record "$name.run.exit_zero" "$(ok_if [ "$status" -eq 0 ])" \
    "exit=$status; stderr tail: $(tail -n 5 "$err" | tr '\n' ' ')"

  mapfile -t raw_rows < <(grep -E '^BENCHMARK' "$out" || true)
  local row_total=${#raw_rows[@]}

  record "$name.rows.count_four" "$(ok_if [ "$row_total" -eq 4 ])" \
    "observed $row_total BENCHMARK rows"

  local idx row_mode row_direction row_key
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

  local expected_keys=(std/download std/upload leanin/download leanin/upload)
  local key count extra_keys duplicate_keys

  for key in "${expected_keys[@]}"; do
    count=${KEY_COUNT[$key]:-0}
    record "$name.$key.row_present_once" "$(ok_if [ "$count" -eq 1 ])" \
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

  record "$name.rows.no_extra_keys" "$(ok_if [ -z "$extra_keys" ])" \
    "extra row keys: ${extra_keys:-none}"
  record "$name.rows.no_duplicates" "$(ok_if [ -z "$duplicate_keys" ])" \
    "duplicate row keys: ${duplicate_keys:-none}"

  for key in "${expected_keys[@]}"; do
    check_row "$name" "$key" "${SLOT[$key]:-}" "$expected_protocol" "$expected_retain"
  done

  local leaked=""
  local decoy
  for decoy in decoy-aws-access-key decoy-aws-secret-key; do
    if grep -Fq -- "$decoy" "$out" "$err"; then
      leaked+="$decoy "
    fi
  done
  record "$name.output.decoy_credentials_absent" "$(ok_if [ -z "$leaked" ])" \
    "present: ${leaked:-none}"
}

# ---------------------------------------------------------------------------
# PL3 — explicit HTTP/1.1 non-retaining loopback rows bind protocol and retain
# ---------------------------------------------------------------------------

out3="$tmp_dir/pl3.out"
err3="$tmp_dir/pl3.err"
run_scenario "$out3" "$err3" \
  BENCHMARK_PROTOCOL=http1 \
  BENCHMARK_RETAIN=0
status3=$?
check_lane_scenario "PL3" "$out3" "$err3" "$status3" "http1" "false"

# ---------------------------------------------------------------------------
# PL4 — explicit HTTP/1.1 retained loopback rows bind retain=true
# ---------------------------------------------------------------------------

out4="$tmp_dir/pl4.out"
err4="$tmp_dir/pl4.err"
run_scenario "$out4" "$err4" \
  BENCHMARK_PROTOCOL=http1 \
  BENCHMARK_RETAIN=1
status4=$?
check_lane_scenario "PL4" "$out4" "$err4" "$status4" "http1" "true"

# ---------------------------------------------------------------------------
# PL5 — explicit HTTP/2 retain=0 single-range download emits a verified h2c row
# ---------------------------------------------------------------------------

out5="$tmp_dir/pl5.out"
err5="$tmp_dir/pl5.err"
run_single_range_scenario "$out5" "$err5" \
  BENCHMARK_PROTOCOL=http2 \
  BENCHMARK_RETAIN=0 \
  BENCHMARK_MODES=leanin \
  BENCHMARK_DIRECTIONS=download
status5=$?

reset_rows
record "PL5.run.exit_zero" "$(ok_if [ "$status5" -eq 0 ])" \
  "exit=$status5; stderr tail: $(tail -n 5 "$err5" | tr '\n' ' ')"

mapfile -t raw_rows < <(grep -E '^BENCHMARK' "$out5" || true)
row_total5=${#raw_rows[@]}
record "PL5.rows.count_one" "$(ok_if [ "$row_total5" -eq 1 ])" \
  "observed $row_total5 BENCHMARK rows"

if [ "$row_total5" -eq 1 ]; then
  parse_row 0
fi
check_row "PL5" "leanin/download" "$(if [ "$row_total5" -eq 1 ]; then printf '0'; fi)" "http2" "false"

leaked5=""
for decoy in decoy-aws-access-key decoy-aws-secret-key; do
  if grep -Fq -- "$decoy" "$out5" "$err5"; then
    leaked5+="$decoy "
  fi
done
record "PL5.output.decoy_credentials_absent" "$(ok_if [ -z "$leaked5" ])" \
  "present: ${leaked5:-none}"

# ---------------------------------------------------------------------------
# PL6 — explicit HTTP/2 retain=1 single-range download emits a verified h2c row
# ---------------------------------------------------------------------------

out6="$tmp_dir/pl6.out"
err6="$tmp_dir/pl6.err"
run_single_range_scenario "$out6" "$err6" \
  BENCHMARK_PROTOCOL=http2 \
  BENCHMARK_RETAIN=1 \
  BENCHMARK_MODES=leanin \
  BENCHMARK_DIRECTIONS=download
status6=$?

reset_rows
record "PL6.run.exit_zero" "$(ok_if [ "$status6" -eq 0 ])" \
  "exit=$status6; stderr tail: $(tail -n 5 "$err6" | tr '\n' ' ')"

mapfile -t raw_rows < <(grep -E '^BENCHMARK' "$out6" || true)
row_total6=${#raw_rows[@]}
record "PL6.rows.count_one" "$(ok_if [ "$row_total6" -eq 1 ])" \
  "observed $row_total6 BENCHMARK rows"

if [ "$row_total6" -eq 1 ]; then
  parse_row 0
fi
check_row "PL6" "leanin/download" "$(if [ "$row_total6" -eq 1 ]; then printf '0'; fi)" "http2" "true"

leaked6=""
for decoy in decoy-aws-access-key decoy-aws-secret-key; do
  if grep -Fq -- "$decoy" "$out6" "$err6"; then
    leaked6+="$decoy "
  fi
done
record "PL6.output.decoy_credentials_absent" "$(ok_if [ -z "$leaked6" ])" \
  "present: ${leaked6:-none}"

if [ "$failures" -ne 0 ]; then
  exit 1
fi
exit 0
