#!/usr/bin/env bash
# Behavior contract runner for the GCS opt-in lane of tests/benchmark/run.sh (GCS1-GCS6).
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
    -u BENCHMARK_PREEXISTING_BUCKET \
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

# ---------------------------------------------------------------------------
# GCS5/GCS6 — scripted loopback peer for the GCS pre-created-bucket behavior
# ---------------------------------------------------------------------------

if ! cc -O2 -std=c11 -Wall -Wextra \
    -o "$tmp_dir/gcs-peer" tests/benchmark/gcs-peer.c; then
  record "GCS5.peer.build" 0 "cc could not compile gcs-peer.c"
  record "GCS6.peer.build" 0 "cc could not compile gcs-peer.c"
  exit 1
fi

peer_pid=""
peer_port=""

start_peer() {
  local mode=$1 log=$2 portfile=$3
  : > "$log"
  : > "$portfile"
  "$tmp_dir/gcs-peer" "$mode" "$log" "decoy-bucket" >"$portfile" \
    2>"$tmp_dir/peer-$mode.err" &
  peer_pid=$!
  peer_port=""
  local attempt
  for attempt in $(seq 1 200); do
    peer_port=$(awk '/^PORT /{print $2; exit}' "$portfile" 2>/dev/null)
    if [ -n "$peer_port" ]; then
      return 0
    fi
    if ! kill -0 "$peer_pid" 2>/dev/null; then
      break
    fi
    sleep 0.05
  done
  return 1
}

stop_peer() {
  if [ -n "$peer_pid" ]; then
    kill "$peer_pid" 2>/dev/null || true
    wait "$peer_pid" 2>/dev/null || true
    peer_pid=""
  fi
}

check_row() {
  local out=$1
  awk '
    /^BENCHMARK / { n++; line=$0 }
    END {
      if (n != 1) exit 1
      for (i = 2; i <= NF; i++) {
        pos = index($i, "=")
        if (pos == 0) exit 3
        fields[substr($i, 1, pos - 1)] = substr($i, pos + 1)
      }
      if (fields["mode"] != "std") exit 4
      if (fields["direction"] != "upload") exit 5
      if (fields["verified"] != "PASS") exit 6
      if (fields["status"] != "PASS") exit 7
      exit 0
    }
  ' "$out"
}

# ---------------------------------------------------------------------------
# GCS5 — GCS lane does not create the bucket and succeeds against a pre-created bucket
# ---------------------------------------------------------------------------

log5="$tmp_dir/gcs5.log"
if ! start_peer created "$log5" "$tmp_dir/gcs5.port"; then
  record "GCS5.peer.start" 0 \
    "peer did not report a port: $(tr '\n' ' ' <"$tmp_dir/peer-created.err")"
else
  out5="$tmp_dir/gcs5.out"
  err5="$tmp_dir/gcs5.err"
  run_scenario "$out5" "$err5" \
    BENCHMARK_GCS=1 \
    BENCHMARK_GCS_BUCKET=decoy-bucket \
    BENCHMARK_GCS_ACCESS_KEY=decoy-access-key \
    BENCHMARK_GCS_SECRET_KEY=decoy-secret-key \
    BENCHMARK_GCS_ENDPOINT="http://127.0.0.1:$peer_port" \
    BENCHMARK_MODES=std \
    BENCHMARK_DIRECTIONS=upload
  status5=$?
  stop_peer
  record "GCS5.run.exit_zero" "$(ok_if [ "$status5" -eq 0 ])" \
    "exit=$status5; stderr: $(tr '\n' ' ' <"$err5")"

  row5=0
  if check_row "$out5"; then
    row5=1
  fi
  record "GCS5.stdout.one_verified_upload_row" "$row5" \
    "stdout: $(tr '\n' ' ' <"$out5")"

  head5=0
  if grep -Fxq -- 'REQUEST HEAD /decoy-bucket' "$log5"; then
    head5=1
  fi
  record "GCS5.log.head_bucket_request" "$head5" \
    "log: $(tr '\n' ' ' <"$log5")"

  putobj5=0
  if grep -Fxq -- 'REQUEST PUT /decoy-bucket/benchmark-object.bin' "$log5"; then
    putobj5=1
  fi
  record "GCS5.log.upload_object_request" "$putobj5" \
    "log: $(tr '\n' ' ' <"$log5")"

  putbucket5=0
  if grep -Fxq -- 'REQUEST PUT /decoy-bucket' "$log5"; then
    putbucket5=1
  fi
  record "GCS5.log.no_create_bucket_request" "$(ok_if [ "$putbucket5" -eq 0 ])" \
    "log: $(tr '\n' ' ' <"$log5")"

  leaked5=""
  for decoy in decoy-access-key decoy-secret-key; do
    if grep -Fq -- "$decoy" "$out5" "$err5"; then
      leaked5+="$decoy "
    fi
  done
  record "GCS5.output.decoy_credentials_absent" "$(ok_if [ -z "$leaked5" ])" \
    "present: ${leaked5:-none}"
fi

# ---------------------------------------------------------------------------
# GCS6 — GCS lane fails loudly with a typed message when the bucket is missing
# ---------------------------------------------------------------------------

log6="$tmp_dir/gcs6.log"
if ! start_peer missing "$log6" "$tmp_dir/gcs6.port"; then
  record "GCS6.peer.start" 0 \
    "peer did not report a port: $(tr '\n' ' ' <"$tmp_dir/peer-missing.err")"
else
  out6="$tmp_dir/gcs6.out"
  err6="$tmp_dir/gcs6.err"
  run_scenario "$out6" "$err6" \
    BENCHMARK_GCS=1 \
    BENCHMARK_GCS_BUCKET=decoy-bucket \
    BENCHMARK_GCS_ACCESS_KEY=decoy-access-key \
    BENCHMARK_GCS_SECRET_KEY=decoy-secret-key \
    BENCHMARK_GCS_ENDPOINT="http://127.0.0.1:$peer_port" \
    BENCHMARK_MODES=std \
    BENCHMARK_DIRECTIONS=upload
  status6=$?
  stop_peer
  record "GCS6.run.exit_nonzero" "$(ok_if [ "$status6" -ne 0 ])" "exit=$status6"

  hasrow6=0
  if grep -Eq '^BENCHMARK' "$out6"; then
    hasrow6=1
  fi
  record "GCS6.stdout.no_benchmark_row" "$(ok_if [ "$hasrow6" -eq 0 ])" \
    "stdout: $(tr '\n' ' ' <"$out6")"

  expected6="FAIL benchmark: bucket preflight failed: bucket 'decoy-bucket' must pre-exist: object response decode failure"
  named6=0
  if grep -Fxq -- "$expected6" "$err6"; then
    named6=1
  fi
  record "GCS6.stderr.typed_preflight_failure" "$named6" \
    "expected line '$expected6'; stderr: $(tr '\n' ' ' <"$err6")"

  head6=0
  if grep -Fxq -- 'REQUEST HEAD /decoy-bucket' "$log6"; then
    head6=1
  fi
  record "GCS6.log.head_bucket_request" "$head6" \
    "log: $(tr '\n' ' ' <"$log6")"

  putbucket6=0
  if grep -Fxq -- 'REQUEST PUT /decoy-bucket' "$log6"; then
    putbucket6=1
  fi
  record "GCS6.log.no_create_bucket_request" "$(ok_if [ "$putbucket6" -eq 0 ])" \
    "log: $(tr '\n' ' ' <"$log6")"

  leaked6=""
  for decoy in decoy-access-key decoy-secret-key; do
    if grep -Fq -- "$decoy" "$out6" "$err6"; then
      leaked6+="$decoy "
    fi
  done
  record "GCS6.output.decoy_credentials_absent" "$(ok_if [ -z "$leaked6" ])" \
    "present: ${leaked6:-none}"
fi

if [ "$failures" -ne 0 ]; then
  exit 1
fi
exit 0
