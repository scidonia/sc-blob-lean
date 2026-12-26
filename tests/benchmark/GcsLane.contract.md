# Transfer benchmark GCS opt-in lane contracts (GCS1–GCS6)

These scenarios state what a repository operator observes at the public boundary of
`tests/benchmark/run.sh`, invoked from the repository root in the dev shell to select or configure
the optional GCS lane. The lane is reachable only through `BENCHMARK_GCS=1`; the refusal paths run
before any compile/build, RustFS resolution or start, client creation, or network contact. No
scenario contacts a real GCS endpoint, public network, or external service. Test invocation
identifiers are decoy strings and the endpoint in the malformed-endpoint scenario is a non-routable
`ftp://` value.

Every invocation in these scenarios includes the small bounded benchmark overrides
`BENCHMARK_BYTES=262144 BENCHMARK_ITERATIONS=1 BENCHMARK_CHUNK_SIZE=131072
BENCHMARK_CONCURRENCY=1 BENCHMARK_PART_SIZE=131072 BENCHMARK_MULTIPART_THRESHOLD=1048576`
so that an implementation without the GCS refusal that falls through to the default loopback path
remains bounded. The scenario runner `tests/benchmark/gcs-contract.sh` invokes
`tests/benchmark/run.sh` from the repository root for each scenario, captures exit status, stdout,
and stderr in a temporary directory removed on exit, prints one `PASS` or `FAIL` line per
assertion, and exits nonzero on any mismatch.

## Base revision observation

The scenario invocation boundary `tests/benchmark/run.sh` exists at the pre-slice base revision
`4078a900be69747c37c8984693e58117f4accc0b`, so this is changed behavior at an existing boundary
and the reachability is `red`. The base script has no GCS opt-in branch: it ignores the GCS
variables and follows the default loopback configuration, build, and RustFS path.

Absence of the GCS lane in the base script:

```
$ git show 4078a900be69747c37c8984693e58117f4accc0b:tests/benchmark/run.sh \
    | grep -n -E 'BENCHMARK_GCS|gcs_lane|parse_gcs_endpoint'
exit 1 (no matches)
```

Detector-validity control on the same `git show | grep` detector and the same base script:

```
$ git show 4078a900be69747c37c8984693e58117f4accc0b:tests/benchmark/run.sh \
    | grep -n 'BENCHMARK_MODES'
22:#   BENCHMARK_MODES=std,leanin          comma-separated modes
81:modes=${BENCHMARK_MODES:-std,leanin}
exit 0
$ git cat-file -e 4078a900be69747c37c8984693e58117f4accc0b:tests/benchmark/run.sh
exit 0
```

Base behavior anchors: base `run.sh` line 81 defines `modes=${BENCHMARK_MODES:-std,leanin}`, line
84 validates numeric configuration, line 118 runs `lake build blob-transfer-benchmark`, and line
128 resolves the locked RustFS package. With `BENCHMARK_GCS=1`, the base ignores the GCS variables
and follows the default loopback path (configuration validation, build, RustFS, rows) instead of
the required GCS refusal; if the host lacks RustFS it instead fails at `server.binary`, still not
the required `config.BENCHMARK_GCS_*` refusal. In either case each scenario's own assertions on the
nonzero refusal and exact refusal line fail against the base.

Equivalent exposure: no other GCS opt-in or refusal path exists in the base script (the grep above
and the base tree's `tests/benchmark/run.sh`); this is not a vacuous pass and not a new surface.

## Mock/fixture shape

No separate fixture file is used and no external service or real network is contacted. The
scenario runner invokes `tests/benchmark/run.sh` with an explicit environment that clears any
inherited `BENCHMARK_GCS*` variables and sets only the scenario's decoy values plus the small
bounded overrides. During the pre-fix red reconstruction only, the base script may fall through to
its loopback RustFS fixture (temporary volume, non-production credentials, loopback only), bounded
by those overrides; it never reaches GCS. Refusal paths exit before any build, server, client, or
network action.

GCS5 and GCS6 additionally use the scripted loopback HTTP peer `tests/benchmark/gcs-peer.c`,
compiled by the runner into its temporary directory and started per scenario on `127.0.0.1` on an
ephemeral port. It logs only `REQUEST <METHOD> <TARGET>` lines, never headers or credentials, and
is stopped after each scenario. No scenario reaches a real GCS endpoint.

## Paths and focused command

- Scenario text: `tests/benchmark/GcsLane.contract.md`
- Scenario runner: `tests/benchmark/gcs-contract.sh`
- Loopback peer fixture for GCS5/GCS6: `tests/benchmark/gcs-peer.c`
- Focused command, from the repository root:
  `nix develop path:$PWD -c tests/benchmark/gcs-contract.sh`

## Scenarios

### GCS1 — Missing bucket is refused at opt-in

- **Actor:** a repository operator running the transfer benchmark script from the repository root
  in the dev shell to select or configure the optional GCS lane.
- **Boundary:** invocation of `tests/benchmark/run.sh` with explicit `BENCHMARK_GCS*` environment
  variables, and its exit status, stdout rows, and failure output.
- **Given:** `BENCHMARK_GCS=1`, none of `BENCHMARK_GCS_BUCKET`, `BENCHMARK_GCS_ACCESS_KEY`, or
  `BENCHMARK_GCS_SECRET_KEY` set, and the small bounded benchmark overrides.
- **When:** the operator invokes `tests/benchmark/run.sh` once from the repository root.
- **Then:**
  1. The process exits nonzero.
  2. Stdout contains no `BENCHMARK` row.
  3. The failure output (stdout or stderr) contains the exact line
     `FAIL benchmark config.BENCHMARK_GCS_BUCKET reason=missing required environment variable BENCHMARK_GCS_BUCKET`.
- **Why:** selecting the GCS lane without a bucket must be refused naming the missing variable
  before any build, server start, client creation, or network contact.
- **Reachability:** `red` at pre-slice base `4078a900be69747c37c8984693e58117f4accc0b`; base
  observation under "Base revision observation".

### GCS2 — Missing access key is refused after the bucket

- **Actor:** a repository operator running the transfer benchmark script from the repository root
  in the dev shell to select or configure the optional GCS lane.
- **Boundary:** invocation of `tests/benchmark/run.sh` with explicit `BENCHMARK_GCS*` environment
  variables, and its exit status, stdout rows, and failure output.
- **Given:** `BENCHMARK_GCS=1`, `BENCHMARK_GCS_BUCKET=decoy-bucket`, neither
  `BENCHMARK_GCS_ACCESS_KEY` nor `BENCHMARK_GCS_SECRET_KEY` set, and the small bounded benchmark
  overrides.
- **When:** the operator invokes `tests/benchmark/run.sh` once from the repository root.
- **Then:**
  1. The process exits nonzero.
  2. Stdout contains no `BENCHMARK` row.
  3. The failure output (stdout or stderr) contains the exact line
     `FAIL benchmark config.BENCHMARK_GCS_ACCESS_KEY reason=missing required environment variable BENCHMARK_GCS_ACCESS_KEY`.
- **Why:** selecting the GCS lane with a bucket but no access key must be refused naming the
  missing access key before any build, server start, client creation, or network contact.
- **Reachability:** `red` at pre-slice base `4078a900be69747c37c8984693e58117f4accc0b`; base
  observation under "Base revision observation".

### GCS3 — Missing secret key is refused after bucket and access key

- **Actor:** a repository operator running the transfer benchmark script from the repository root
  in the dev shell to select or configure the optional GCS lane.
- **Boundary:** invocation of `tests/benchmark/run.sh` with explicit `BENCHMARK_GCS*` environment
  variables, and its exit status, stdout rows, and failure output.
- **Given:** `BENCHMARK_GCS=1`, `BENCHMARK_GCS_BUCKET=decoy-bucket`,
  `BENCHMARK_GCS_ACCESS_KEY=decoy-access-key`, `BENCHMARK_GCS_SECRET_KEY` unset, and the small
  bounded benchmark overrides.
- **When:** the operator invokes `tests/benchmark/run.sh` once from the repository root.
- **Then:**
  1. The process exits nonzero.
  2. Stdout contains no `BENCHMARK` row.
  3. The failure output (stdout or stderr) contains the exact line
     `FAIL benchmark config.BENCHMARK_GCS_SECRET_KEY reason=missing required environment variable BENCHMARK_GCS_SECRET_KEY`.
- **Why:** selecting the GCS lane with a bucket and access key but no secret key must be refused
  naming the missing secret key before any build, server start, client creation, or network
  contact.
- **Reachability:** `red` at pre-slice base `4078a900be69747c37c8984693e58117f4accc0b`; base
  observation under "Base revision observation".

### GCS4 — Malformed endpoint is refused without contacting a GCS endpoint

- **Actor:** a repository operator running the transfer benchmark script from the repository root
  in the dev shell to select or configure the optional GCS lane.
- **Boundary:** invocation of `tests/benchmark/run.sh` with explicit `BENCHMARK_GCS*` environment
  variables, and its exit status, stdout rows, and failure output.
- **Given:** `BENCHMARK_GCS=1`, `BENCHMARK_GCS_BUCKET=decoy-bucket`,
  `BENCHMARK_GCS_ACCESS_KEY=decoy-access-key`,
  `BENCHMARK_GCS_SECRET_KEY=decoy-secret-key`, `BENCHMARK_GCS_ENDPOINT=ftp://example.invalid`, and
  the small bounded benchmark overrides.
- **When:** the operator invokes `tests/benchmark/run.sh` once from the repository root.
- **Then:**
  1. The process exits nonzero.
  2. Stdout contains no `BENCHMARK` row.
  3. The failure output (stdout or stderr) contains the exact line
     `FAIL benchmark config.BENCHMARK_GCS_ENDPOINT reason=endpoint must be http(s)://host[:port]`.
  4. Neither `decoy-access-key` nor `decoy-secret-key` appears in stdout or stderr.
- **Why:** a malformed GCS endpoint must be refused before any network contact, and the refusal
  must not disclose the supplied credential material.
- **Reachability:** `red` at pre-slice base `4078a900be69747c37c8984693e58117f4accc0b`; base
  observation under "Base revision observation".

## GCS5 — GCS lane does not create the bucket and succeeds against a pre-created bucket

- **Actor:** a repository operator running the transfer benchmark script from the repository root
  in the dev shell with the GCS lane selected.
- **Boundary:** `tests/benchmark/run.sh` invocation with `BENCHMARK_GCS=1`,
  `BENCHMARK_GCS_BUCKET=decoy-bucket`, decoy credentials, and
  `BENCHMARK_GCS_ENDPOINT=http://127.0.0.1:<port>` pointing at the scripted loopback peer; the
  peer's request log; the process exit status, stdout rows, and stderr.
- **Given:** loopback peer in `created` mode serves a pre-existing bucket: `HEAD /decoy-bucket`
  → `200`, `PUT /decoy-bucket` (create bucket) → `400` with XML
  `<Error><Code>InvalidArgument</Code><Message>Bucket creation requires a project id</Message></Error>`,
  `PUT /decoy-bucket/benchmark-object.bin` stores the request body and returns `200`,
  `GET /decoy-bucket/benchmark-object.bin` returns the stored body with exact `Content-Length`.
  Bounded overrides
  `BENCHMARK_BYTES=262144 BENCHMARK_ITERATIONS=1 BENCHMARK_CHUNK_SIZE=131072
  BENCHMARK_CONCURRENCY=1 BENCHMARK_PART_SIZE=131072 BENCHMARK_MULTIPART_THRESHOLD=1048576`,
  `BENCHMARK_MODES=std BENCHMARK_DIRECTIONS=upload`. `BENCHMARK_PREEXISTING_BUCKET` is unset in
  the runner's environment (run.sh must supply it for the GCS lane itself).
- **When:** the operator invokes `tests/benchmark/run.sh` once.
- **Then:**
  1. exit status is 0;
  2. stdout contains exactly one `BENCHMARK ` row, with `mode=std`, `direction=upload`,
     `verified=PASS`, `status=PASS`;
  3. the peer request log contains `REQUEST HEAD /decoy-bucket` and
     `REQUEST PUT /decoy-bucket/benchmark-object.bin` (affirmative controls on the same log
     detector);
  4. the peer request log contains no line `REQUEST PUT /decoy-bucket` (no create-bucket request);
  5. neither decoy credential string appears in stdout or stderr.
- **Why:** the GCS lane must use the operator's pre-created bucket without attempting bucket
  creation, and must still complete a verified transfer by observing the bucket with `HEAD`.
- **Reachability:** `red` at pre-slice base `4b5c863ab0dc8e831193395866ea64a3e74cff46`.
  **Base observation:** base `run.sh` has the GCS opt-in lane (GCS1–GCS4 exist at base) but the
  base `TransferBenchmark.lean` calls `ensureBucket`/`createBucket` for both lanes and receives no
  pre-existing-bucket input. Expected pre-fix failure: base sends `PUT /decoy-bucket`, the peer
  refuses it with `400 InvalidArgument`, the benchmark exits nonzero with
  `FAIL benchmark: bucket creation failed: service InvalidArgument: Bucket creation requires a project id`,
  emits no `BENCHMARK` row, and its log contains `REQUEST PUT /decoy-bucket` — assertions 1, 2, 3,
  and 4 fail at base.

## GCS6 — GCS lane fails loudly with a typed message when the bucket is missing

- **Actor:** a repository operator running the transfer benchmark script from the repository root
  in the dev shell with the GCS lane selected.
- **Boundary:** the same `tests/benchmark/run.sh` invocation plus loopback peer request log, exit
  status, stdout, and stderr.
- **Given:** loopback peer in `missing` mode: `HEAD /decoy-bucket` → bodyless `404` Not Found
  (`Content-Length: 0`, no body bytes after the head; a `HEAD` response carries no body);
  every other request (`PUT /decoy-bucket`, object `PUT`/`GET`) → `200` with an empty body (so a
  base implementation that creates the bucket proceeds past creation). Same bounded overrides,
  `BENCHMARK_MODES=std BENCHMARK_DIRECTIONS=upload`, `BENCHMARK_GCS_ENDPOINT=http://127.0.0.1:<port>`.
- **When:** the operator invokes `tests/benchmark/run.sh` once.
- **Then:**
  1. exit status is nonzero;
  2. stdout contains no `BENCHMARK` row;
  3. stderr contains the exact line
     `FAIL benchmark: bucket preflight failed: bucket 'decoy-bucket' must pre-exist: object response decode failure`
     — the typed pre-existence message derived from the bodyless 404 decode;
  4. the peer request log contains `REQUEST HEAD /decoy-bucket` and contains no line
     `REQUEST PUT /decoy-bucket`;
  5. neither decoy credential string appears in stdout or stderr.
- **Why:** a missing pre-created bucket must fail loudly with a typed message naming the
  pre-existence requirement and must not fall back to creating the bucket.
- **Reachability:** `red` at pre-slice base `4b5c863ab0dc8e831193395866ea64a3e74cff46`.
  **Base observation:** the boundary exists at base; base sends `PUT /decoy-bucket` (accepted by
  the peer as `200`), proceeds to object traffic, and never produces the typed pre-existence line.
  Expected pre-fix failure: assertion 3 fails (typed line absent), and assertion 4 fails (base log
  contains `REQUEST PUT /decoy-bucket`); base also exits nonzero with no row from object
  verification failure (`uploaded object carries 0 bytes, expected 262144`), which does not carry
  the typed line.
