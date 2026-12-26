#!/usr/bin/env bash
# Behavior contract runner for tests/benchmark/paired.sh (PR1 and PR2).
#
# Invokes the loopback paired comparison from the repository root for each scenario, parses
# PAIRED rows as structured key=value fields, prints one PASS/FAIL line per assertion, and exits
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
is_positive_uint() { is_uint "$1" && dec_gt "$1" 0; }
is_positive_decimal() { is_decimal "$1" && dec_gt "$1" 0; }

tmp_dir=$(mktemp -d)
trap 'rm -rf "$tmp_dir"' EXIT

base_expected=08510d76746e532b13625c4868c6be724410ea70

current_rev=$(git rev-parse HEAD)
if [ -n "$(git status --porcelain)" ]; then
  current_label="${current_rev}-dirty"
else
  current_label=$current_rev
fi

# Clear every ambient BENCHMARK_* variable so only explicit scenario values reach paired.sh.
benchmark_unset=()
while IFS= read -r var; do
  case "$var" in
    BENCHMARK_*) benchmark_unset+=(-u "$var") ;;
  esac
done < <(env | sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p')

decoy_env=(
  AWS_ACCESS_KEY_ID=decoy-aws-access-key
  AWS_SECRET_ACCESS_KEY=decoy-aws-secret-key
  AWS_ENDPOINT_URL=http://127.0.0.1:1
  GCS_BUCKET=decoy-gcs-bucket
  GOOGLE_CLOUD_PROJECT=decoy-google-project
)

paired_overrides=(
  BENCHMARK_BYTES=262144
  BENCHMARK_ITERATIONS=1
  BENCHMARK_CHUNK_SIZE=131072
  BENCHMARK_CONCURRENCY=2
  BENCHMARK_PART_SIZE=131072
  BENCHMARK_MULTIPART_THRESHOLD=1048576
)

# ---------------------------------------------------------------------------
# PR1 — paired comparison emits current and base rows with bound fields
# ---------------------------------------------------------------------------

out1="$tmp_dir/pr1.out"
err1="$tmp_dir/pr1.err"

env ${benchmark_unset[@]+"${benchmark_unset[@]}"} \
  "${decoy_env[@]}" \
  "${paired_overrides[@]}" \
  tests/benchmark/paired.sh --base "$base_expected" >"$out1" 2>"$err1"
status1=$?

record "PR1.run.exit_zero" "$(ok_if [ "$status1" -eq 0 ])" \
  "exit=$status1; stderr tail: $(tail -n 20 "$err1" | tr '\n' ' ')"

mapfile -t raw_rows < <(grep -E '^PAIRED([[:space:]]|$)' "$out1" || true)
row_total=${#raw_rows[@]}

record "PR1.rows.count_five" "$(ok_if [ "$row_total" -eq 5 ])" \
  "observed $row_total PAIRED rows"

has_benchmark=0
if grep -Eq '^BENCHMARK([[:space:]]|$)' "$out1"; then
  has_benchmark=1
fi
record "PR1.stdout.no_benchmark_row" "$(ok_if [ "$has_benchmark" -eq 0 ])" \
  "stdout: $(tr '\n' ' ' <"$out1")"

declare -A R_FIELD R_DETAIL R_PARSE_OK COMBO_COUNT COMBO_SLOT

has_field() {
  local fk="$1/$2"
  [ -n "${R_FIELD[$fk]+x}" ]
}

field() {
  local fk="$1/$2"
  printf '%s' "${R_FIELD[$fk]-}"
}

parse_row() {
  local idx=$1 row=${raw_rows[$1]}
  local -a tokens
  read -r -a tokens <<<"$row"
  R_PARSE_OK[$idx]=1
  R_DETAIL[$idx]=""
  local position=0 token key value fk
  for token in "${tokens[@]}"; do
    position=$((position + 1))
    if [ "$position" -eq 1 ]; then
      if [ "$token" != "PAIRED" ]; then
        R_PARSE_OK[$idx]=0
        R_DETAIL[$idx]="first token '$token' is not PAIRED"
      fi
      continue
    fi
    if [[ "$token" != *=* ]]; then
      R_PARSE_OK[$idx]=0
      R_DETAIL[$idx]="malformed field '$token'"
      continue
    fi
    key=${token%%=*}
    value=${token#*=}
    if [ -z "$key" ]; then
      R_PARSE_OK[$idx]=0
      R_DETAIL[$idx]="empty field key"
      continue
    fi
    fk="${idx}/${key}"
    if [ -n "${R_FIELD[$fk]+x}" ]; then
      R_PARSE_OK[$idx]=0
      R_DETAIL[$idx]="duplicate field '$key'"
      continue
    fi
    R_FIELD[$fk]="$value"
  done
}

for ((idx = 0; idx < row_total; idx++)); do
  parse_row "$idx"
done

for ((idx = 0; idx < row_total; idx++)); do
  rev=$(field "$idx" revision)
  lane=$(field "$idx" lane)
  combo="${rev}|${lane}"
  COMBO_COUNT[$combo]=$(( ${COMBO_COUNT[$combo]:-0} + 1 ))
  if [ -z "${COMBO_SLOT[$combo]+x}" ]; then
    COMBO_SLOT[$combo]="$idx"
  fi
done

expected_combos=(
  "${current_label}|h1-baseline"
  "${current_label}|h2-nonretaining"
  "${current_label}|h2-nonretaining-coalesce"
  "${base_expected}|h1-baseline"
  "${base_expected}|h2-nonretaining"
)

for combo in "${expected_combos[@]}"; do
  role=${combo%%|*}
  lane=${combo#*|}
  if [ "$role" = "$current_label" ]; then
    role_name=current
  else
    role_name=base
  fi
  count=${COMBO_COUNT[$combo]:-0}
  record "PR1.rows.${role_name}.${lane}.present_once" \
    "$(ok_if [ "$count" -eq 1 ])" "observed $count rows for $combo"
done

extra_combos=""
for combo in "${!COMBO_COUNT[@]}"; do
  found=0
  for expected_combo in "${expected_combos[@]}"; do
    if [ "$combo" = "$expected_combo" ]; then
      found=1
      break
    fi
  done
  if [ "$found" -eq 0 ]; then
    extra_combos+="$combo "
  fi
done
record "PR1.rows.no_other_revision_lane" "$(ok_if [ -z "$extra_combos" ])" \
  "unexpected revision|lane: ${extra_combos:-none}"

required_fields=(revision lane protocol retain coalesce bytes iterations bytes_total wall_ms \
  throughput_mib_s peak_rss_kib writes pieces verified status)

check_row() {
  local role=$1 lane=$2 expected_revision=$3 expected_protocol=$4 expected_coalesce=$5 \
    pieces_mode=$6
  local prefix="PR1.$role.$lane"
  local combo="${expected_revision}|${lane}"
  local idx=${COMBO_SLOT[$combo]-}
  local slot=${idx:-missing}
  local parse_ok=0 parse_detail="row missing"
  if [ -n "$idx" ]; then
    parse_ok=${R_PARSE_OK[$idx]:-0}
    parse_detail=${R_DETAIL[$idx]:-}
  fi
  record "$prefix.row_parse" "$(ok_if [ "$parse_ok" = "1" ])" "${parse_detail:-}"

  local field_name missing=""
  for field_name in "${required_fields[@]}"; do
    if [ -z "$idx" ] || ! has_field "$slot" "$field_name" || \
        [ -z "$(field "$slot" "$field_name")" ]; then
      missing+="$field_name "
    fi
  done
  record "$prefix.fields_present" "$(ok_if [ -z "$missing" ])" \
    "missing: ${missing:-none}"

  local revision lane_value protocol retain coalesce bytes iterations bytes_total
  local wall_ms throughput peak_rss writes pieces verified status
  revision=$(field "$slot" revision)
  lane_value=$(field "$slot" lane)
  protocol=$(field "$slot" protocol)
  retain=$(field "$slot" retain)
  coalesce=$(field "$slot" coalesce)
  bytes=$(field "$slot" bytes)
  iterations=$(field "$slot" iterations)
  bytes_total=$(field "$slot" bytes_total)
  wall_ms=$(field "$slot" wall_ms)
  throughput=$(field "$slot" throughput_mib_s)
  peak_rss=$(field "$slot" peak_rss_kib)
  writes=$(field "$slot" writes)
  pieces=$(field "$slot" pieces)
  verified=$(field "$slot" verified)
  status=$(field "$slot" status)

  record "$prefix.revision_bind" "$(ok_if [ "$revision" = "$expected_revision" ])" \
    "revision='$revision' expected='$expected_revision'"
  record "$prefix.lane_bind" "$(ok_if [ "$lane_value" = "$lane" ])" \
    "lane='$lane_value' expected='$lane'"
  record "$prefix.protocol_bind" "$(ok_if [ "$protocol" = "$expected_protocol" ])" \
    "protocol='$protocol' expected='$expected_protocol'"
  record "$prefix.retain_false" "$(ok_if [ "$retain" = "false" ])" \
    "retain='$retain' expected='false'"
  record "$prefix.coalesce_bind" "$(ok_if [ "$coalesce" = "$expected_coalesce" ])" \
    "coalesce='$coalesce' expected='$expected_coalesce'"
  record "$prefix.bytes_eq" "$(ok_if [ "$bytes" = "262144" ])" \
    "bytes='$bytes' expected='262144'"
  record "$prefix.iterations_eq" "$(ok_if [ "$iterations" = "1" ])" \
    "iterations='$iterations' expected='1'"
  record "$prefix.bytes_total_eq" "$(ok_if [ "$bytes_total" = "262144" ])" \
    "bytes_total='$bytes_total' expected='262144'"
  record "$prefix.verified_pass" "$(ok_if [ "$verified" = "PASS" ])" \
    "verified='$verified'"
  record "$prefix.status_pass" "$(ok_if [ "$status" = "PASS" ])" \
    "status='$status'"

  record "$prefix.writes_positive_integer" "$(ok_if is_positive_uint "$writes")" \
    "writes='$writes'"
  if [ "$pieces_mode" = "positive" ]; then
    record "$prefix.pieces_positive_integer" "$(ok_if is_positive_uint "$pieces")" \
      "pieces='$pieces'"
  else
    record "$prefix.pieces_unavailable" "$(ok_if [ "$pieces" = "unavailable" ])" \
      "pieces='$pieces' expected='unavailable'"
  fi
  record "$prefix.wall_ms_positive_decimal" "$(ok_if is_positive_decimal "$wall_ms")" \
    "wall_ms='$wall_ms'"
  record "$prefix.throughput_positive_decimal" \
    "$(ok_if is_positive_decimal "$throughput")" "throughput_mib_s='$throughput'"
  record "$prefix.peak_rss_positive_integer" "$(ok_if is_positive_uint "$peak_rss")" \
    "peak_rss_kib='$peak_rss'"
}

check_row current h1-baseline "$current_label" http1 none positive
check_row current h2-nonretaining "$current_label" http2 none positive
check_row current h2-nonretaining-coalesce "$current_label" http2 65536 positive
check_row base h1-baseline "$base_expected" http1 none unavailable
check_row base h2-nonretaining "$base_expected" http2 none unavailable

leaked=""
for decoy in decoy-aws-access-key decoy-aws-secret-key; do
  if grep -Fq -- "$decoy" "$out1" "$err1"; then
    leaked+="$decoy "
  fi
done
record "PR1.output.decoy_credentials_absent" "$(ok_if [ -z "$leaked" ])" \
  "present: ${leaked:-none}"

# ---------------------------------------------------------------------------
# PR2 — invalid arguments and geometry are refused before any paired row
# ---------------------------------------------------------------------------

check_refusal() {
  local name=$1 status=$2 out=$3 err=$4 expected=$5
  record "$name.run.exit_nonzero" "$(ok_if [ "$status" -ne 0 ])" "exit=$status"

  local has_paired=0 has_benchmark_row=0
  if grep -Eq '^PAIRED([[:space:]]|$)' "$out"; then
    has_paired=1
  fi
  if grep -Eq '^BENCHMARK([[:space:]]|$)' "$out"; then
    has_benchmark_row=1
  fi
  record "$name.stdout.no_paired_row" "$(ok_if [ "$has_paired" -eq 0 ])" \
    "stdout: $(tr '\n' ' ' <"$out")"
  record "$name.stdout.no_benchmark_row" "$(ok_if [ "$has_benchmark_row" -eq 0 ])" \
    "stdout: $(tr '\n' ' ' <"$out")"

  local named=0
  if grep -Fxq -- "$expected" "$out" "$err"; then
    named=1
  fi
  record "$name.failure.names_refused_config" "$named" \
    "expected line '$expected'; stderr: $(tr '\n' ' ' <"$err")"
}

out2a="$tmp_dir/pr2a.out"
err2a="$tmp_dir/pr2a.err"
env ${benchmark_unset[@]+"${benchmark_unset[@]}"} \
  "${decoy_env[@]}" \
  tests/benchmark/paired.sh --base not-a-revision >"$out2a" 2>"$err2a"
status2a=$?
check_refusal "PR2.unknown_base" "$status2a" "$out2a" "$err2a" \
  "FAIL paired config --base reason=revision 'not-a-revision' does not resolve to a commit"

out2b="$tmp_dir/pr2b.out"
err2b="$tmp_dir/pr2b.err"
env ${benchmark_unset[@]+"${benchmark_unset[@]}"} \
  "${decoy_env[@]}" \
  tests/benchmark/paired.sh --bogus >"$out2b" 2>"$err2b"
status2b=$?
check_refusal "PR2.unknown_argument" "$status2b" "$out2b" "$err2b" \
  "FAIL paired config argument reason=unknown argument '--bogus'"

out2c="$tmp_dir/pr2c.out"
err2c="$tmp_dir/pr2c.err"
env ${benchmark_unset[@]+"${benchmark_unset[@]}"} \
  "${decoy_env[@]}" \
  BENCHMARK_BYTES=131072 \
  BENCHMARK_CHUNK_SIZE=131072 \
  BENCHMARK_CONCURRENCY=2 \
  tests/benchmark/paired.sh >"$out2c" 2>"$err2c"
status2c=$?
check_refusal "PR2.degenerate_geometry" "$status2c" "$out2c" "$err2c" \
  "FAIL paired config.geometry reason=BENCHMARK_BYTES > BENCHMARK_CHUNK_SIZE > 65535 and BENCHMARK_CONCURRENCY > 1 are required, got bytes=131072 chunk=131072 concurrency=2"

if [ "$failures" -ne 0 ]; then
  exit 1
fi
exit 0
