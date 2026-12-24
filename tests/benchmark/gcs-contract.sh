#!/usr/bin/env bash
# Behavior contract runner for the GCS opt-in lane of tests/benchmark/run.sh (GCS1-GCS4).
#
# Invokes tests/benchmark/run.sh from the repository root for each scenario with explicit
# BENCHMARK_GCS* environment values and bounded benchmark overrides, prints one PASS/FAIL line per
# assertion, and exits nonzero on any mismatch. No scenario contacts a real GCS endpoint, public
# network, or external service.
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

# Run tests/benchmark/run.sh with inherited BENCHMARK_GCS* variables cleared, then the scenario's
# explicit variables and the bounded overrides.
run_scenario() {
  local out=$1 err=$2
  shift 2
  env \
    -u BENCHMARK_GCS \
    -u BENCHMARK_GCS_BUCKET \
    -u BENCHMARK_GCS_ACCESS_KEY \
    -u BENCHMARK_GCS_SECRET_KEY \
    -u BENCHMARK_GCS_ENDPOINT \
    "$@" \
    "${base_overrides[@]}" \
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
# GCS1 — missing bucket is refused at opt-in
# ---------------------------------------------------------------------------

out1="$tmp_dir/gcs1.out"
err1="$tmp_dir/gcs1.err"
run_scenario "$out1" "$err1" BENCHMARK_GCS=1
status1=$?
check_refusal "GCS1" "$status1" "$out1" "$err1" \
  "FAIL benchmark config.BENCHMARK_GCS_BUCKET reason=missing required environment variable BENCHMARK_GCS_BUCKET"

# ---------------------------------------------------------------------------
# GCS2 — missing access key is refused after the bucket
# ---------------------------------------------------------------------------

out2="$tmp_dir/gcs2.out"
err2="$tmp_dir/gcs2.err"
run_scenario "$out2" "$err2" \
  BENCHMARK_GCS=1 \
  BENCHMARK_GCS_BUCKET=decoy-bucket
status2=$?
check_refusal "GCS2" "$status2" "$out2" "$err2" \
  "FAIL benchmark config.BENCHMARK_GCS_ACCESS_KEY reason=missing required environment variable BENCHMARK_GCS_ACCESS_KEY"

# ---------------------------------------------------------------------------
# GCS3 — missing secret key is refused after bucket and access key
# ---------------------------------------------------------------------------

out3="$tmp_dir/gcs3.out"
err3="$tmp_dir/gcs3.err"
run_scenario "$out3" "$err3" \
  BENCHMARK_GCS=1 \
  BENCHMARK_GCS_BUCKET=decoy-bucket \
  BENCHMARK_GCS_ACCESS_KEY=decoy-access-key
status3=$?
check_refusal "GCS3" "$status3" "$out3" "$err3" \
  "FAIL benchmark config.BENCHMARK_GCS_SECRET_KEY reason=missing required environment variable BENCHMARK_GCS_SECRET_KEY"

# ---------------------------------------------------------------------------
# GCS4 — malformed endpoint is refused without contacting a GCS endpoint
# ---------------------------------------------------------------------------

out4="$tmp_dir/gcs4.out"
err4="$tmp_dir/gcs4.err"
run_scenario "$out4" "$err4" \
  BENCHMARK_GCS=1 \
  BENCHMARK_GCS_BUCKET=decoy-bucket \
  BENCHMARK_GCS_ACCESS_KEY=decoy-access-key \
  BENCHMARK_GCS_SECRET_KEY=decoy-secret-key \
  BENCHMARK_GCS_ENDPOINT=ftp://example.invalid
status4=$?
check_refusal "GCS4" "$status4" "$out4" "$err4" \
  "FAIL benchmark config.BENCHMARK_GCS_ENDPOINT reason=endpoint must be http(s)://host[:port]"

leaked=""
for decoy in decoy-access-key decoy-secret-key; do
  if grep -Fq -- "$decoy" "$out4" "$err4"; then
    leaked+="$decoy "
  fi
done
record "GCS4.output.decoy_credentials_absent" "$(ok_if [ -z "$leaked" ])" \
  "present: ${leaked:-none}"

if [ "$failures" -ne 0 ]; then
  exit 1
fi
exit 0
