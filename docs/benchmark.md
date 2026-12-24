# Transfer benchmark

`tests/benchmark` measures download and upload transfers for the standalone Std transfer mode
and the LeanIn transfer mode, reporting wall time, throughput, per-iteration latency, process CPU
time, and peak resident memory in one structured row per mode and direction. The default run is a
loopback-only exercise against the locked nixpkgs RustFS package with temporary data and explicit
non-production credentials. A GCS comparison lane exists only behind an explicit environment
opt-in and is a manual exercise, never a default or repository-gate step.

The comparison controls for other transfer programs are documented in
[Comparison matrix](#comparison-matrix); those external tools are optional and are not provided
or required by this repository.

## Modes and directions

The benchmark drives the existing public transfer APIs from a downstream Lake package; it adds
no production code or provider path.

| Mode | Direction | Public route | Behavior measured |
| --- | --- | --- | --- |
| `std` | `download` | `Blob.Transfer.Std.downloadObjectToFile` | One `HEAD` to read `Content-Length`, range planning with `DownloadOptions.chunkSize`, sequential ranged `GET` requests in ascending order, streaming to `<destination><temporarySuffix>`, then rename on commit. `DownloadOptions.concurrency` is validated but the Std mode stays sequential. |
| `std` | `upload` | `Blob.Transfer.Std.uploadFileToObject` | One streaming `PUT` with the file's exact `Content-Length`, file-backed `Http.BodySource` reading 64 KiB pieces, and `UNSIGNED-PAYLOAD` signing. `UploadOptions` is validated but part size, concurrency, attempts, and multipart threshold do not change the single `PUT`. |
| `leanin` | `download` | `Blob.Transfer.Leanin.download` | Parallel ranged `GET` requests over the pooled LeanIn HTTP/1.1 transport, writing each piece at its range offset through `LeanIn.FS.File`, closing, and renaming the temporary destination on commit. `DownloadOptions.concurrency` bounds ranges in flight. |
| `leanin` | `upload` | `Blob.Transfer.Leanin.uploadFile` | `planUpload` chooses a single streaming `PUT` when the file length is at or below `UploadOptions.multipartThreshold`, otherwise a concurrent multipart upload with parts bounded by `partSize`, `concurrency`, and `maxAttempts` (retries for retryable part failures, `CompleteMultipartUpload` in part order, abort on failure). The multipart route uses `Pooled.createShared` with the owner thread driving worker 0 and the carrier loop. |

Each benchmark invocation runs exactly one `mode × direction` combination in one process, so the
process CPU and peak RSS values belong to that row. The default selection runs all four
combinations (`std` and `leanin` × `download` and `upload`).

Before timing, the program:

- creates the bucket when it is absent, accepting the already-owned/already-exists answers as
  satisfying the postcondition;
- writes a deterministic source file (byte at index `i` is `i mod 251`) into the working
  directory and verifies it in fixed 64 KiB chunks;
- for a `download` row, uploads that source as `benchmark-object.bin` before the timed window so
  the download target already exists.

Outside the timed window, each row verifies the result fields and the actually transferred bytes:
a download's destination is verified in fixed 64 KiB chunks against the deterministic pattern and
its size, and an upload's object is read back through a streaming `GET` and verified against the
same pattern and size. Result fields checked are `bytesWritten`/`rangeCount` for downloads and
`bytesRead`/`partCount` for uploads; the expected LeanIn part count comes from `planUpload`.
Only a row whose transfer and verification succeeded prints `PASS` fields and exits zero; a
failed transfer or verification prints a `FAIL benchmark ...` diagnostic to stderr and exits
nonzero without printing a `BENCHMARK` row.

## Row schema

Each successful row is one stdout line of space-separated `key=value` fields beginning with the
literal marker `BENCHMARK`:

```text
BENCHMARK route=<route> mode=<std|leanin> direction=<download|upload> bytes=<n> iterations=<n> bytes_total=<n> wall_ns=<n> wall_ms=<decimal> throughput_mib_s=<decimal> latency_min_ms=<decimal> latency_median_ms=<decimal> latency_max_ms=<decimal> cpu_user_ms=<decimal> cpu_sys_ms=<decimal> peak_rss_kib=<n> verified=PASS status=PASS
```

| Field | Meaning |
| --- | --- |
| `route` | The public transfer route driven for this row: `Blob.Transfer.Std.downloadObjectToFile`, `Blob.Transfer.Std.uploadFileToObject`, `Blob.Transfer.Leanin.download`, or `Blob.Transfer.Leanin.uploadFile`. |
| `mode` | `std` or `leanin`, bound to the invoked mode. |
| `direction` | `download` or `upload`, bound to the invoked direction. |
| `bytes` | Configured bytes per iteration (`BENCHMARK_BYTES`). |
| `iterations` | Configured timed iterations (`BENCHMARK_ITERATIONS`). |
| `bytes_total` | `bytes × iterations`. |
| `wall_ns` | Total timed wall time in nanoseconds; the sum of the per-iteration monotonic durations. |
| `wall_ms` | `wall_ns` rendered in milliseconds with three decimal places. |
| `throughput_mib_s` | `bytes_total / 1 MiB ÷ wall_ns / 1 s`, rendered with three decimal places of MiB/s. |
| `latency_min_ms`, `latency_median_ms`, `latency_max_ms` | Minimum, median, and maximum per-iteration transfer duration in milliseconds, three decimal places. The median is the middle value for odd iteration counts and the average of the two middle values for even counts. |
| `cpu_user_ms`, `cpu_sys_ms` | Child-process user and system CPU time in milliseconds, three decimal places, from `wait4` `rusage` (`ru_utime`, `ru_stime`). |
| `peak_rss_kib` | Child-process peak resident set size in KiB from `wait4` `rusage.ru_maxrss` (Linux reports KiB). |
| `verified` | `PASS` when the result fields and transferred bytes verified; only verified rows are printed. |
| `status` | `PASS` for a completed row. |

## Measurement method

- **Wall time and latency:** `TransferBenchmark.lean` wraps only the transfer call of each
  iteration in `IO.monoNanosNow`. Bucket creation, source preparation, the pre-upload for a
  download row, result-field checks, byte verification, and runtime setup stay outside the timed
  window. `wall_ns` is the sum of the per-iteration durations; latency statistics are computed
  from those per-iteration durations.
- **Throughput:** derived from `bytes_total` (configured `bytes × iterations`) over `wall_ns`, in
  MiB/s. It is not measured with an external timer.
- **CPU and memory:** `tests/benchmark/rusage.c`, compiled by `run.sh` with `cc`, forks and
  execs the single benchmark process, waits with `wait4`, reads the child's row from a temporary
  file, replaces the `@CPU_USER_MS@`, `@CPU_SYS_MS@`, and `@PEAK_RSS_KIB@` tokens with the
  measured values, prints the completed row, and propagates the child exit status (or
  `128 + signal`).
- **Process attribution:** the resource values cover the whole child process lifetime, not only
  the timed transfer window; they include Lean runtime initialization, setup, verification, and
  any worker threads. Only the timing fields are restricted to the transfer call.

## Configuration

`tests/benchmark/run.sh` accepts these environment overrides; all are optional and the defaults
are listed below.

| Variable | Default | Meaning |
| --- | --- | --- |
| `BENCHMARK_BYTES` | `16777216` | Bytes transferred per iteration (16 MiB by default). Must be positive. |
| `BENCHMARK_ITERATIONS` | `3` | Timed iterations per row. Must be positive. |
| `BENCHMARK_CHUNK_SIZE` | `8388608` | Download range chunk size (8 MiB). Must be positive. |
| `BENCHMARK_CONCURRENCY` | `4` | Download concurrency and upload part concurrency. Must be positive. |
| `BENCHMARK_PART_SIZE` | `8388608` | Multipart upload part size (8 MiB). Must be positive. |
| `BENCHMARK_MAX_ATTEMPTS` | `3` | Upload part attempts including the first. Must be positive. |
| `BENCHMARK_MULTIPART_THRESHOLD` | `4194304` | Upload length at or below which a single streaming `PUT` is used (4 MiB). Nonnegative; `0` selects multipart for every positive length. At the default 16 MiB file size, LeanIn upload uses multipart while Std upload stays a single `PUT`. |
| `BENCHMARK_MODES` | `std,leanin` | Comma-separated modes to run (`std`, `leanin`). |
| `BENCHMARK_DIRECTIONS` | `download,upload` | Comma-separated directions to run (`download`, `upload`). |
| `BENCHMARK_GCS` | unset | Set exactly to `1` to select the GCS lane; any other value keeps the loopback lane and ignores GCS-related variables. |
| `BENCHMARK_GCS_BUCKET` | required with GCS lane | Bucket name for the GCS lane. |
| `BENCHMARK_GCS_ACCESS_KEY` | required with GCS lane | Access key for the GCS lane; never printed. |
| `BENCHMARK_GCS_SECRET_KEY` | required with GCS lane | Secret key for the GCS lane; never printed. |
| `BENCHMARK_GCS_ENDPOINT` | `https://storage.googleapis.com` | Optional GCS endpoint, expected as `http(s)://host[:port]`. |

`run.sh` passes the resolved endpoint, bucket, credentials, mode, direction, working directory,
and size settings to `blob-transfer-benchmark` through explicit `BENCHMARK_*` environment
variables (`BENCHMARK_SCHEME`, `BENCHMARK_HOST`, `BENCHMARK_PORT`, `BENCHMARK_REGION`,
`BENCHMARK_BUCKET`, `BENCHMARK_ACCESS_KEY`, `BENCHMARK_SECRET_KEY`, `BENCHMARK_MODE`,
`BENCHMARK_DIRECTION`, `BENCHMARK_WORK_DIR`, and the size variables above). The process reads no
ambient AWS or GCS endpoint, credential, profile, or project setting; a direct executable
invocation must supply those explicit inputs itself.

## Loopback default

The default lane resolves the locked nixpkgs RustFS package
(`nix shell --inputs-from path:$PWD nixpkgs#rustfs`), compiles `rusage.c`, builds the benchmark
package, starts RustFS on a free loopback port (`127.0.0.1`) in a temporary volume under
`.lake/build` with explicit non-production credentials and region, waits for
`/minio/health/ready`, runs the requested rows through the `rusage` wrapper, and removes the
server and temporary artifacts on exit. Server and client environments are built from scratch
with `env -i`; no ambient cloud setting reaches either process.

Run the default loopback measurement from the repository root in the dev shell:

```bash
nix develop path:$PWD -c tests/benchmark/run.sh
```

The repository gate runs a smaller loopback smoke with bounded settings:

```text
BENCHMARK_BYTES=262144 BENCHMARK_ITERATIONS=1 BENCHMARK_CHUNK_SIZE=131072
BENCHMARK_CONCURRENCY=1 BENCHMARK_PART_SIZE=131072 BENCHMARK_MULTIPART_THRESHOLD=1048576
tests/benchmark/run.sh
```

`run.sh` asserts structural and positive invariants on every row: exactly one row per requested
`mode × direction`, all fields present and nonduplicated, route/mode/direction binding,
`verified=PASS`, `status=PASS`, `bytes`/`iterations`/`bytes_total` matching the configuration,
`wall_ns` a positive integer, `wall_ms` and `throughput_mib_s` positive decimals,
`latency_min_ms ≤ latency_median_ms ≤ latency_max_ms` finite nonnegative decimals, nonnegative
finite CPU decimals, and `peak_rss_kib` a positive integer. It asserts **no** minimum throughput,
maximum latency, or other timing threshold, so host speed does not make the structural run fail.
A missing row, malformed row, nonzero process exit, or server failure fails the script.

## GCS opt-in lane

The GCS lane is a manual comparison exercise for a real Google Cloud Storage bucket through its
S3-compatible XML endpoint; it is never run by the default invocation or the repository gate, and
this document claims no GCS result unless an operator runs it and records the observed rows.

Select it only with `BENCHMARK_GCS=1` and supply all three required inputs:

- `BENCHMARK_GCS_BUCKET` — target bucket;
- `BENCHMARK_GCS_ACCESS_KEY` — interoperability access key;
- `BENCHMARK_GCS_SECRET_KEY` — matching secret key.

Optional `BENCHMARK_GCS_ENDPOINT` defaults to `https://storage.googleapis.com`; it must have the
form `http(s)://host[:port]`, and its scheme, host, and port become the client endpoint. The lane
sets the SigV4 region to `auto`, skips RustFS resolution/startup and any loopback server contact,
and runs the same modes, directions, and row assertions as the loopback lane, using only the
supplied GCS credentials in a clean client environment. TLS trust settings (`SSL_CERT_FILE`,
`SSL_CERT_DIR`, `NIX_SSL_CERT_FILE`) are forwarded when set so an HTTPS endpoint verifies; no
ambient AWS or GCS credential, endpoint, profile, or project variable is passed, and credential
values are never printed.

If any required GCS variable is absent, `run.sh` prints a `FAIL benchmark config.<VARIABLE> ...`
line naming the missing variable and exits nonzero before compiling, building, resolving RustFS,
starting a server, or making any network contact. A malformed endpoint is refused the same way
before any build or server step. Values of `BENCHMARK_GCS` other than exactly `1` leave the
default loopback lane in effect and ignore the GCS variables.

Example invocation shape with explicit operator-provided values (not committed; set values in
your own environment):

```text
BENCHMARK_GCS=1 BENCHMARK_GCS_BUCKET=<bucket> \
  BENCHMARK_GCS_ACCESS_KEY=<access-key> BENCHMARK_GCS_SECRET_KEY=<secret-key> \
  tests/benchmark/run.sh
```

Run it from the repository root in the dev shell
(`nix develop path:$PWD -c bash -c '...'` or with the variables exported inside the shell).
The GCS lane is a manual exercise; it is not a repository-gate step and an unrun lane provides no
provider evidence.

## Comparison matrix

The following commands are **optional external controls**, shown as templates for comparing the
published transfer rows against other programs on equivalent servers. `rclone`, `s5cmd`, the AWS
CLI, and `gcloud storage` are not installed, shipped, or required by this repository; none is a
default or repository-gate step. Configure each tool's credentials and configuration through its
own environment or configuration file, never by committing secrets or real bucket names, and
replace every `<placeholder>`. Keep the same server, object, size, host, and cache state when
comparing rows; results from different hosts or setups are not comparable.

| Tool | Upload template | Download template | Notes |
| --- | --- | --- | --- |
| rclone | `rclone copyto <source-file> <remote>:<bucket>/<key>` | `rclone copyto <remote>:<bucket>/<key> <destination-file>` | Configure `<remote>` (endpoint, credentials, addressing style) outside this command. |
| s5cmd | `s5cmd --endpoint-url <endpoint> cp <source-file> s3://<bucket>/<key>` | `s5cmd --endpoint-url <endpoint> cp s3://<bucket>/<key> <destination-file>` | Credentials come from the tool's environment/profile. |
| AWS CLI | `aws --endpoint-url <endpoint> s3 cp <source-file> s3://<bucket>/<key>` | `aws --endpoint-url <endpoint> s3 cp s3://<bucket>/<key> <destination-file>` | Credentials come from the tool's environment/profile. |
| gcloud storage | `gcloud storage cp <source-file> gs://<bucket>/<key>` | `gcloud storage cp gs://<bucket>/<key> <destination-file>` | GCS-native; applies to the GCS opt-in lane, not the loopback RustFS server. |

The tools measure their own operations with their own instrumentation; match `BENCHMARK_BYTES`
and any tool-side concurrency or part-size settings when comparing, and report the exact tool
version and arguments used. The repository asserts no result for these external controls.

## Measurement limitations

- Timings depend on host load, CPU scheduling, filesystem state, loopback or network latency, and
  page cache; rows are report-only and are not regression thresholds. A meaningful comparison is
  repeated on the same host with the same setup, not across hosts.
- `wall_ns`, `wall_ms`, `throughput_mib_s`, and latency rows measure only the timed transfer call
  of each iteration; they exclude setup, verification, and resource-wrapper work.
- `cpu_user_ms`, `cpu_sys_ms`, and `peak_rss_kib` are process-scoped values for the whole
  benchmark child process (including setup, verification, runtime, and worker threads), not
  isolated per transfer call. Peak RSS is the process maximum, so it reflects the largest
  resident set at any point in that process's lifetime.
- Verification reads files and the uploaded object in fixed 64 KiB chunks to avoid whole-file
  buffers, but the Lean runtime and transfer buffers still contribute to peak RSS.
- A row reports one process's observed numbers for the configured operation; it makes no
  provider compatibility, durability, or cross-implementation performance guarantee.

## Checks

The loopback row schema and refusal behavior are checked by `tests/benchmark/contract.sh`, the
GCS opt-in refusal path by `tests/benchmark/gcs-contract.sh` (neither contacts a real cloud
service), and the repository gate runs a small loopback benchmark smoke together with the
transfer package check and suites. See `tests/benchmark/Benchmark.contract.md`,
`tests/benchmark/GcsLane.contract.md`, and `tests/benchmark/GateIntegration.contract.md` for the
scenario descriptions.
