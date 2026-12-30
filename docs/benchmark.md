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
| `leanin` | `download` | `Blob.Transfer.Leanin.download` | Parallel ranged `GET` requests over the pooled multi-worker LeanIn transport (HTTP/1.1 by default; `BENCHMARK_PROTOCOL` selects the `Pooled.Config.protocol` preference, `BENCHMARK_RETAIN` selects `Pooled.Config.retainBody`, `BENCHMARK_COALESCE_CHUNK_SIZE` selects `Pooled.Config.coalesceChunkSize`, and `BENCHMARK_LANE` selects a named lane that resolves the protocol, retention, and coalescing settings), buffering each active range's received pieces up to an internal 256 KiB (`262144`-byte) threshold and writing bounded batches at their range offsets through `LeanIn.FS.File` (`Common.writeAllAt`), flushing pending bytes at the threshold and when each range completes, then closing and renaming the temporary destination on commit; see `docs/transfer-leanin-download.md` for the binding behavior. `DownloadOptions.concurrency` bounds ranges in flight. |
| `leanin` | `upload` | `Blob.Transfer.Leanin.uploadFile` | `planUpload` chooses a single streaming `PUT` when the file length is at or below `UploadOptions.multipartThreshold`, otherwise a concurrent multipart upload with parts bounded by `partSize`, `concurrency`, and `maxAttempts` (retries for retryable part failures, `CompleteMultipartUpload` in part order, abort on failure). The multipart route runs over the pooled multi-worker LeanIn transport: operations choose a worker lane round-robin and upload part workers are unpinned tasks that call `runPooled`, so no owner-thread driver or particular worker is required. Uploads are buffered, so `Pooled.Config.retainBody` and `Pooled.Config.coalesceChunkSize` affect download streaming only. |

Each benchmark invocation runs exactly one `mode × direction` combination in one process, so the
process CPU and peak RSS values belong to that row. The default selection runs all four
combinations (`std` and `leanin` × `download` and `upload`). For LeanIn rows the harness selects
`Pooled.Config.protocol` from `BENCHMARK_PROTOCOL` (HTTP/1.1 by default),
`Pooled.Config.retainBody` from `BENCHMARK_RETAIN` (non-retaining by default), and
`Pooled.Config.coalesceChunkSize` from `BENCHMARK_COALESCE_CHUNK_SIZE` (disabled by default;
unset or `0` maps to `none`, a positive integer maps to `some n`), or resolves those settings from
a named `BENCHMARK_LANE` (`h2-nonretaining`, `h2-nonretaining-coalesce`, `h2-retaining`, or
`negotiate`; `default` preserves the manual `BENCHMARK_PROTOCOL`/`BENCHMARK_RETAIN`/
`BENCHMARK_COALESCE_CHUNK_SIZE` behavior). HTTP/1.1 is the default protocol and the harness does
not change the Std routes. Coalescing is an opt-in HTTP/2 DATA merging option passed unchanged to
`Http.Session.StreamOptions.coalesceChunkSize`; upstream treats `none` and `some 0` as disabled
and a positive value as enabled, and HTTP/1.1 ignores it.

Before timing, the program:

- creates the bucket when it is absent, accepting the already-owned/already-exists answers as
  satisfying the postcondition, in the default loopback lane and any named loopback lane; the
  GCS lane instead requires `BENCHMARK_GCS_BUCKET` to name a pre-existing bucket, checks it with a
  `HEAD` request, and never creates it;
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
BENCHMARK route=<route> mode=<std|leanin> direction=<download|upload> bytes=<n> iterations=<n> bytes_total=<n> wall_ns=<n> wall_ms=<decimal> throughput_mib_s=<decimal> latency_min_ms=<decimal> latency_median_ms=<decimal> latency_max_ms=<decimal> cpu_user_ms=<decimal> cpu_sys_ms=<decimal> peak_rss_kib=<n> verified=PASS status=PASS protocol=<http1|http2|negotiate|std> retain=<true|false|std> coalesce=<none|<n>|std>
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
| `protocol` | Bound to the invocation: LeanIn rows carry the configured `BENCHMARK_PROTOCOL` (`http1`, `http2`, or `negotiate`); std rows carry `std`. |
| `retain` | Bound to the invocation: LeanIn rows carry `true` when `BENCHMARK_RETAIN=1` and `false` when `BENCHMARK_RETAIN=0`; std rows carry `std`. |
| `coalesce` | Bound to the invocation: LeanIn rows carry `none` when coalescing is disabled (unset or `0`) or the positive configured `BENCHMARK_COALESCE_CHUNK_SIZE` (including the `h2-nonretaining-coalesce` lane default `65536`); std rows carry `std`. |

## Measurement method

- **Wall time and latency:** `TransferBenchmark.lean` wraps only the transfer call of each
  iteration in `IO.monoNanosNow`. Bucket creation or the pre-existing-bucket `HEAD` check, source
  preparation, the pre-upload for a download row, result-field checks, byte verification, and
  runtime setup stay outside the timed window. `wall_ns` is the sum of the per-iteration
  durations; latency statistics are computed from those per-iteration durations.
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
| `BENCHMARK_PROTOCOL` | `http1` | LeanIn protocol preference passed to `Pooled.Config.protocol`. Accepts exactly `http1`, `http2`, or `negotiate`; any other value is refused before build, server start, or network contact. |
| `BENCHMARK_RETAIN` | `0` | LeanIn body-retention setting passed to `Pooled.Config.retainBody`. Accepts exactly `0` (row `retain=false`) or `1` (row `retain=true`); any other value is refused before build, server start, or network contact. |
| `BENCHMARK_COALESCE_CHUNK_SIZE` | unset (`none`) | LeanIn HTTP/2 DATA coalescing target passed to `Pooled.Config.coalesceChunkSize`. Unset, empty, or `0` disables coalescing (row `coalesce=none`); a positive integer maps to `some n` (row `coalesce=<n>`); any malformed or negative value is refused before build, server start, or network contact. Ignored by HTTP/1.1 streaming and buffered responses. |
| `BENCHMARK_LANE` | `default` | Named lane selector. Accepts exactly `default`, `h2-nonretaining`, `h2-nonretaining-coalesce`, `h2-retaining`, or `negotiate`; any other value is refused before build, server start, or network contact. `default` preserves the manual `BENCHMARK_PROTOCOL`/`BENCHMARK_RETAIN`/`BENCHMARK_COALESCE_CHUNK_SIZE` behavior. Non-default lanes require both `BENCHMARK_PROTOCOL` and `BENCHMARK_RETAIN` to be unset and map to `protocol`/`retain`/coalescing: `h2-nonretaining` → `http2`/`0`/none, `h2-nonretaining-coalesce` → `http2`/`0`/positive (`BENCHMARK_COALESCE_CHUNK_SIZE` when positive, else the `65536`-octet default), `h2-retaining` → `http2`/`1`/none, `negotiate` → `negotiate`/`0`/none. The non-coalescing named lanes (`h2-nonretaining`, `h2-retaining`, `negotiate`) refuse a positive `BENCHMARK_COALESCE_CHUNK_SIZE` (unset or `0` is allowed). Both `h2-nonretaining` and `h2-nonretaining-coalesce` require `BENCHMARK_BYTES > BENCHMARK_CHUNK_SIZE > 65535` and `BENCHMARK_CONCURRENCY > 1`. |
| `BENCHMARK_GCS` | unset | Set exactly to `1` to select the GCS lane; any other value keeps the loopback lane and ignores GCS-related variables. |
| `BENCHMARK_GCS_BUCKET` | required with GCS lane | Name of a pre-existing bucket for the GCS lane; the lane never creates it. |
| `BENCHMARK_GCS_ACCESS_KEY` | required with GCS lane | Access key for the GCS lane; never printed. |
| `BENCHMARK_GCS_SECRET_KEY` | required with GCS lane | Secret key for the GCS lane; never printed. |
| `BENCHMARK_GCS_ENDPOINT` | `https://storage.googleapis.com` | Optional GCS endpoint, expected as `http(s)://host[:port]`. |

Invalid protocol, retain, coalescing, or lane values and conflicting lane settings are refused
with these exact lines before any compile, build, server start, or network contact:

```text
FAIL benchmark config.BENCHMARK_PROTOCOL reason=BENCHMARK_PROTOCOL must be http1, http2, or negotiate, got '<value>'
FAIL benchmark config.BENCHMARK_RETAIN reason=BENCHMARK_RETAIN must be 0 or 1, got '<value>'
FAIL benchmark config.BENCHMARK_COALESCE_CHUNK_SIZE reason=BENCHMARK_COALESCE_CHUNK_SIZE must be a nonnegative integer, got '<value>'
FAIL benchmark config.BENCHMARK_LANE reason=BENCHMARK_LANE must be default, h2-nonretaining, h2-nonretaining-coalesce, h2-retaining, or negotiate, got '<value>'
FAIL benchmark config.BENCHMARK_LANE reason=BENCHMARK_PROTOCOL and BENCHMARK_RETAIN must be unset when BENCHMARK_LANE is <lane>
FAIL benchmark config.BENCHMARK_LANE reason=BENCHMARK_COALESCE_CHUNK_SIZE must be unset or 0 when BENCHMARK_LANE is <lane>
FAIL benchmark config.BENCHMARK_LANE reason=BENCHMARK_LANE=h2-nonretaining requires BENCHMARK_BYTES > BENCHMARK_CHUNK_SIZE > 65535 and BENCHMARK_CONCURRENCY > 1, got bytes=<bytes> chunk=<chunk> concurrency=<concurrency>
FAIL benchmark config.BENCHMARK_LANE reason=BENCHMARK_LANE=h2-nonretaining-coalesce requires BENCHMARK_BYTES > BENCHMARK_CHUNK_SIZE > 65535 and BENCHMARK_CONCURRENCY > 1, got bytes=<bytes> chunk=<chunk> concurrency=<concurrency>
```

A non-default lane selects its own protocol, body retention, and coalescing setting, so setting
`BENCHMARK_PROTOCOL` or `BENCHMARK_RETAIN` alongside a non-default lane is refused rather than
silently ignored, and a positive `BENCHMARK_COALESCE_CHUNK_SIZE` is refused on the non-coalescing
named lanes. `h2-nonretaining-coalesce` enables coalescing with `BENCHMARK_COALESCE_CHUNK_SIZE`
when positive and otherwise defaults to `65536` octets. The `h2-nonretaining` and
`h2-nonretaining-coalesce` geometry ensures each full range exceeds the default 65535-octet
per-stream receive window and at least two ranges are in flight.

`run.sh` passes the resolved endpoint, bucket, credentials, mode, direction, working directory,
protocol, retain, and coalescing settings, and size settings to `blob-transfer-benchmark` through
explicit `BENCHMARK_*` environment variables (`BENCHMARK_SCHEME`, `BENCHMARK_HOST`,
`BENCHMARK_PORT`, `BENCHMARK_REGION`, `BENCHMARK_BUCKET`, `BENCHMARK_ACCESS_KEY`,
`BENCHMARK_SECRET_KEY`, `BENCHMARK_MODE`, `BENCHMARK_DIRECTION`, `BENCHMARK_PROTOCOL`,
`BENCHMARK_RETAIN`, `BENCHMARK_COALESCE_CHUNK_SIZE` (normalized to `0` or the positive value),
`BENCHMARK_WORK_DIR`, and the size variables above). The GCS lane additionally passes
`BENCHMARK_PREEXISTING_BUCKET=1`; other lanes and direct invocations omit it and default to `0`.
The process reads no ambient AWS or GCS endpoint, credential, profile, or project setting; a
direct executable invocation must supply those explicit inputs itself.

## Loopback default

The default lane (and any named lane, which resolves a protocol, retention, and coalescing
setting before the same setup) resolves the locked nixpkgs RustFS package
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

The default lane (or `BENCHMARK_LANE=default`) is unchanged and uses the manual
`BENCHMARK_PROTOCOL`/`BENCHMARK_RETAIN`/`BENCHMARK_COALESCE_CHUNK_SIZE` settings. Selecting
`BENCHMARK_LANE=h2-nonretaining`, `h2-nonretaining-coalesce`, `h2-retaining`, or `negotiate`
requires `BENCHMARK_PROTOCOL` and `BENCHMARK_RETAIN` to be unset; the lane then sets them itself
(and resolves coalescing to none, `BENCHMARK_COALESCE_CHUNK_SIZE` or `65536`, none, none
respectively) and the same loopback setup and row assertions apply.

`run.sh` asserts structural and positive invariants on every row: exactly one row per requested
`mode × direction`, all fields present and nonduplicated, route/mode/direction binding,
`verified=PASS`, `status=PASS`, `bytes`/`iterations`/`bytes_total` matching the configuration,
`protocol`/`retain`/`coalesce` bound to the mode and invocation (`std`/`std`/`std` for std rows;
the configured `BENCHMARK_PROTOCOL`, `true`/`false`, and `none` or positive coalescing value for
leanin rows), `wall_ns` a positive integer, `wall_ms`
and `throughput_mib_s` positive decimals, `latency_min_ms ≤ latency_median_ms ≤ latency_max_ms`
finite nonnegative decimals, nonnegative finite CPU decimals, and `peak_rss_kib` a positive
integer. It asserts **no** minimum throughput, maximum latency, or other timing threshold, so host
speed does not make the structural run fail. A missing row, malformed row, nonzero process exit,
or server failure fails the script.

## Paired comparison

`tests/benchmark/paired.sh` compares the H1 baseline and the H2 non-retaining lanes with and
without coalescing on the current tree, and optionally pairs those rows with a supplied base
revision's H1 and H2 non-retaining rows, all in one loopback RustFS session:

```bash
nix develop path:$PWD -c tests/benchmark/paired.sh
nix develop path:$PWD -c tests/benchmark/paired.sh --base <revision>
```

Without `--base` the script runs three current-tree lanes: `h1-baseline` (`protocol=http1`,
`retain=false`, `coalesce=none`), `h2-nonretaining` (`protocol=http2`, `retain=false`,
`coalesce=none`), and `h2-nonretaining-coalesce` (`protocol=http2`, `retain=false`,
`coalesce=<target>` where the target is `BENCHMARK_COALESCE_CHUNK_SIZE` when positive and `65536`
otherwise). With `--base <revision>` it also extracts that commit with `git archive` into an
isolated temporary tree, reuses local pinned dependency checkouts from
`tests/benchmark/.lake/packages` (or a package-local cache; warns when absent), builds that
tree's `blob-transfer-benchmark`, and runs its `h1-baseline` and `h2-nonretaining` lanes against
the same server. Base harnesses predate the coalescing setting and the piece probe, so base rows
cover only those two lanes and carry `pieces=unavailable`. The script validates its own rows and
exits nonzero on any mismatch or refusal; child `BENCHMARK` and `PIECES` output is captured and
only validated `PAIRED` rows reach stdout.

### Configuration and refusals

The configuration overrides and defaults are:

| Variable | Default | Meaning |
| --- | --- | --- |
| `BENCHMARK_BYTES` | `16777216` | Bytes transferred per iteration. Must be a positive integer. |
| `BENCHMARK_ITERATIONS` | `3` | Timed iterations for the untraced plain row. Must be a positive integer. |
| `BENCHMARK_CHUNK_SIZE` | `8388608` | Download range chunk size. Must be a positive integer. |
| `BENCHMARK_CONCURRENCY` | `4` | Download range concurrency and pooled transport connection cap. Must be a positive integer. |
| `BENCHMARK_PART_SIZE` | `8388608` | Pre-upload multipart part size. Must be a positive integer. |
| `BENCHMARK_MAX_ATTEMPTS` | `3` | Pre-upload multipart attempts. Must be a positive integer. |
| `BENCHMARK_MULTIPART_THRESHOLD` | `4194304` | Pre-upload single-`PUT` threshold. Must be a positive integer. |
| `BENCHMARK_COALESCE_CHUNK_SIZE` | unset (`65536` target) | Coalescing target for `h2-nonretaining-coalesce`. Unset, empty, or `0` uses `65536`; a positive integer selects that target; malformed or negative values are refused. |

Arguments and geometry are validated before any `strace` resolution, RustFS resolution, build,
server start, or row. `--base` must resolve to a commit. Invalid inputs are refused with these
exact lines and a nonzero exit, with no `PAIRED` or `BENCHMARK` row:

```text
FAIL paired config argument reason=unknown argument '<arg>'
FAIL paired config --base reason=--base requires a revision
FAIL paired config --base reason=revision '<value>' does not resolve to a commit
FAIL paired config.<NAME> reason=<NAME> must be a positive integer, got '<value>'
FAIL paired config.geometry reason=BENCHMARK_BYTES > BENCHMARK_CHUNK_SIZE > 65535 and BENCHMARK_CONCURRENCY > 1 are required, got bytes=<bytes> chunk=<chunk> concurrency=<concurrency>
FAIL paired tool.strace reason=strace could not be resolved from PATH or /run/current-system/sw/bin/strace
```

`strace` is resolved from `PATH` or `/run/current-system/sw/bin/strace`; its absence fails loudly
before any build or server start rather than skipping write counts. The loopback server lifecycle,
clean `env -i` server and client environments, explicit non-production credentials and region,
readiness probe, and cleanup trap follow the default benchmark harness, and no ambient AWS or GCS
setting is read.

### Measurement method

- **Plain row:** each revision × lane executable runs once through the compiled `rusage.c`
  wrapper with a fresh work directory, `BENCHMARK_MODE=leanin`, `BENCHMARK_DIRECTION=download`,
  the lane's protocol/retain/coalescing settings, and the configured size/iteration/chunk/
  concurrency values. The script requires exit 0, exactly one `BENCHMARK` row, `verified=PASS`,
  and `status=PASS`, and uses its `wall_ms`, `throughput_mib_s`, and `peak_rss_kib`.
- **Write count:** the same executable runs directly under
  `strace -f -e trace=pwrite64 -y -o <trace>` with `BENCHMARK_ITERATIONS=1` and a fresh work
  directory; the script requires exit 0 and one verified `BENCHMARK` row, and counts trace lines
  containing the exact temporary path `<work_dir>/download.bin.part`. This observes the actual
  download route's positional file writes without a production hook.
- **Piece count (current tree only):** the current executable runs directly with
  `BENCHMARK_PROBE_PIECES=1` and the same clean explicit environment. That opt-in branch opens
  one pooled LeanIn transport with the lane's endpoint/credentials/protocol/retain/coalescing
  configuration, issues one whole-object streaming `Blob.S3.Object.getObject` GET through
  `Blob.Transport.Leanin.runPooled`, drains `Blob.Stream.next`, counts non-empty `.data` pieces
  while ignoring `.trailers`, verifies every piece's bytes against the deterministic pattern at
  its offset, requires the total to equal `BENCHMARK_BYTES`, closes the stream and pool, and
  prints:
  ```text
  PIECES protocol=<http1|http2|negotiate> retain=<true|false> coalesce=<none|<n>> bytes=<n> pieces=<n> verified=PASS
  ```
  The default benchmark path is unchanged when `BENCHMARK_PROBE_PIECES` is unset or `0`; any
  value other than `0` or `1` is refused, and `1` requires `mode=leanin` and
  `direction=download`. This probe observes transport piece framing for one whole-object
  non-retaining streaming GET under the lane's settings, not internals of the multi-range
  download loop, and framing is scheduling-dependent.

### `PAIRED` row schema and validation

Each revision × lane emits one stdout line of space-separated `key=value` fields beginning with
the literal marker `PAIRED`:

```text
PAIRED revision=<label> lane=<h1-baseline|h2-nonretaining|h2-nonretaining-coalesce> protocol=<http1|http2> retain=false coalesce=<none|<n>> bytes=<n> iterations=<n> bytes_total=<n> wall_ms=<decimal> throughput_mib_s=<decimal> peak_rss_kib=<n> writes=<n> pieces=<n|unavailable> verified=PASS status=PASS
```

The revision label is `git rev-parse HEAD`, suffixed `-dirty` when `git status --porcelain` is
non-empty; base rows carry the resolved base commit. `h1-baseline` rows bind `protocol=http1` and
the H2 lanes bind `protocol=http2`; every row binds `retain=false`; the coalescing lane binds the
configured positive target and the other lanes bind `coalesce=none`; `bytes_total` is `bytes ×
iterations`. `writes`, `peak_rss_kib`, `bytes`, `iterations`, and current-tree `pieces` are
positive integers; base rows carry `pieces=unavailable`; `wall_ms` and `throughput_mib_s` are
positive finite decimals; every row carries `verified=PASS` and `status=PASS`. The script checks
its own rows for malformed or duplicate fields, the expected revision × lane set, those bindings
and relations, and credential non-leak, then exits nonzero on any mismatch. No timing, throughput,
memory, write-count, or piece-count threshold is asserted.

## Recorded results

The rows below are report-only observations, not regression thresholds; no timing assertion uses
them. They were recorded in one session on the same host, setup, and revision for the paired
HTTP/1.1 runs. Historical rows recorded before the `coalesce` field was added omit it and are not
rewritten. The sections below record loopback observations on earlier pins; the current-pin
recorded rows are the live GCS HTTPS observations below.

- **Host:** Linux `guanyin` 6.18.68 `x86_64`, 32 vCPU AMD Ryzen 9 7950X3D.
- **Revision:** base commit `0ef6e2e67f9b781c39cfaf623c8a79c2808f3140` with the protocol/retain
  harness changes.
- **Settings:** default settings — `bytes=16777216 iterations=3 chunk=8388608 concurrency=4
  part=8388608 max_attempts=3 multipart_threshold=4194304`; `modes=leanin`,
  `directions=download,upload`.

HTTP/1.1 (`BENCHMARK_PROTOCOL=http1`) with `BENCHMARK_RETAIN=0` observed rows:

```text
BENCHMARK route=Blob.Transfer.Leanin.download mode=leanin direction=download bytes=16777216 iterations=3 bytes_total=50331648 wall_ns=4082095672 wall_ms=4082.095 throughput_mib_s=11.758 latency_min_ms=1357.926 latency_median_ms=1360.873 latency_max_ms=1363.295 cpu_user_ms=228.816 cpu_sys_ms=149.707 peak_rss_kib=91676 verified=PASS status=PASS protocol=http1 retain=false
BENCHMARK route=Blob.Transfer.Leanin.uploadFile mode=leanin direction=upload bytes=16777216 iterations=3 bytes_total=50331648 wall_ns=343251087 wall_ms=343.251 throughput_mib_s=139.839 latency_min_ms=109.722 latency_median_ms=111.778 latency_max_ms=121.750 cpu_user_ms=152.498 cpu_sys_ms=55.703 peak_rss_kib=100516 verified=PASS status=PASS protocol=http1 retain=false
```

HTTP/1.1 with `BENCHMARK_RETAIN=1` observed rows:

```text
BENCHMARK route=Blob.Transfer.Leanin.download mode=leanin direction=download bytes=16777216 iterations=3 bytes_total=50331648 wall_ns=4195801592 wall_ms=4195.801 throughput_mib_s=11.440 latency_min_ms=1397.716 latency_median_ms=1398.702 latency_max_ms=1399.382 cpu_user_ms=320.983 cpu_sys_ms=176.865 peak_rss_kib=156524 verified=PASS status=PASS protocol=http1 retain=true
BENCHMARK route=Blob.Transfer.Leanin.uploadFile mode=leanin direction=upload bytes=16777216 iterations=3 bytes_total=50331648 wall_ns=340981453 wall_ms=340.981 throughput_mib_s=140.770 latency_min_ms=109.221 latency_median_ms=109.488 latency_max_ms=122.271 cpu_user_ms=155.998 cpu_sys_ms=50.915 peak_rss_kib=100340 verified=PASS status=PASS protocol=http1 retain=true
```

The retained download row reports a larger `peak_rss_kib` (156524 KiB) than the non-retaining
download row (91676 KiB) with comparable throughput and latency, consistent with the retained
response bodies. The upload rows are buffered controls and show comparable peak RSS under both
settings because `retainBody` affects download streaming only.

### HTTP/2 loopback observations on v0.28 (historical, superseded)

The observations in this subsection were recorded on `sc-http-lean` v0.28 against the cleartext
loopback RustFS fixture, make no TLS HTTP/2 claim, and are superseded by the v0.29.0 rows below.

- On v0.28, non-retaining HTTP/2 streaming was refused: with `BENCHMARK_PROTOCOL=http2` and a
  single-range fixture (`bytes=262144 iterations=1 chunk=262144 concurrency=1 part=262144
  threshold=1048576`, `modes=leanin`, `directions=download`), `BENCHMARK_RETAIN=0` exited nonzero
  with no `BENCHMARK` row and printed the unsupported-protocol refusal. Non-retaining HTTP/2
  single-range and multi-range downloads now succeed on v0.29.0; see the section below.
- Under the same single-range fixture with `BENCHMARK_RETAIN=1`, the v0.28 download succeeded and
  printed one verified row bound `protocol=http2 retain=true`:

```text
BENCHMARK route=Blob.Transfer.Leanin.download mode=leanin direction=download bytes=262144 iterations=1 bytes_total=262144 wall_ns=145607948 wall_ms=145.607 throughput_mib_s=1.716 latency_min_ms=145.607 latency_median_ms=145.607 latency_max_ms=145.607 cpu_user_ms=43.216 cpu_sys_ms=9.760 peak_rss_kib=91464 verified=PASS status=PASS protocol=http2 retain=true
```

  A second run of the same single-range retaining download also succeeded
  (`wall_ns=150898798 wall_ms=150.898 throughput_mib_s=1.656 latency 150.898 ms
  cpu_user_ms=37.687 cpu_sys_ms=15.664 peak_rss_kib=88884`).
- On v0.28, the default multi-range download with `BENCHMARK_PROTOCOL=http2 BENCHMARK_RETAIN=1`
  failed twice at range 1 with exit nonzero and no row. That observation is superseded: on v0.29.0
  retaining H2 works within the 1024-frame per-stream response budget and fails beyond it, as the
  v0.29.0 section below records. A v0.28 single-range retaining upload with `protocol=http2
  retain=true` succeeded once with a verified row (`wall_ns=12554963 wall_ms=12.554
  throughput_mib_s=19.912 peak_rss_kib=88684`); this is an observation only.

### HTTP/2 non-retaining, negotiate, and retaining-budget observations (sc-http-lean v0.29.0, historical)

The rows below are report-only observations and no timing or memory threshold uses them. They were
recorded in one session on the same host and setup as the HTTP/1.1 rows above, with
`sc-http-lean` `v0.29.0` (commit `b3e08795ea06af0ec02ef3d3d0487270b57b829f`), on the worktree at
base revision `b621add1890946a88ce5932404a923c1b5ad2404` with the named lane selector changes.
They are historical observations on that earlier pin; the v0.30.0 loopback sections below are
historical on that earlier pin as well, and the latest recorded live rows are the v0.33.0 live
GCS HTTPS observations below.

- **Host:** Linux `guanyin` 6.18.68 `x86_64`, 32 vCPU AMD Ryzen 9 7950X3D.
- **Paired settings:** `BENCHMARK_BYTES=16777216 BENCHMARK_CHUNK_SIZE=8388608
  BENCHMARK_CONCURRENCY=4 BENCHMARK_PART_SIZE=8388608 BENCHMARK_MULTIPART_THRESHOLD=4194304
  BENCHMARK_ITERATIONS=1 BENCHMARK_MODES=leanin BENCHMARK_DIRECTIONS=download` (one iteration to
  bound measurement time).
- **Paired invocations:** `BENCHMARK_LANE=h2-nonretaining`, `BENCHMARK_LANE=negotiate` (both with
  `BENCHMARK_PROTOCOL` and `BENCHMARK_RETAIN` unset), and `BENCHMARK_LANE=default` with
  `BENCHMARK_PROTOCOL=http1 BENCHMARK_RETAIN=0`; each exited 0 with one verified row:

```text
BENCHMARK route=Blob.Transfer.Leanin.download mode=leanin direction=download bytes=16777216 iterations=1 bytes_total=16777216 wall_ns=11292733849 wall_ms=11292.733 throughput_mib_s=1.416 latency_min_ms=11292.733 latency_median_ms=11292.733 latency_max_ms=11292.733 cpu_user_ms=525.090 cpu_sys_ms=164.161 peak_rss_kib=89000 verified=PASS status=PASS protocol=http2 retain=false
BENCHMARK route=Blob.Transfer.Leanin.download mode=leanin direction=download bytes=16777216 iterations=1 bytes_total=16777216 wall_ns=11314974665 wall_ms=11314.974 throughput_mib_s=1.414 latency_min_ms=11314.974 latency_median_ms=11314.974 latency_max_ms=11314.974 cpu_user_ms=535.931 cpu_sys_ms=197.337 peak_rss_kib=92152 verified=PASS status=PASS protocol=negotiate retain=false
BENCHMARK route=Blob.Transfer.Leanin.download mode=leanin direction=download bytes=16777216 iterations=1 bytes_total=16777216 wall_ns=1366725880 wall_ms=1366.725 throughput_mib_s=11.706 latency_min_ms=1366.725 latency_median_ms=1366.725 latency_max_ms=1366.725 cpu_user_ms=180.048 cpu_sys_ms=76.821 peak_rss_kib=89768 verified=PASS status=PASS protocol=http1 retain=false
```

- **Bounded credit-lane row:** `BENCHMARK_BYTES=262144 BENCHMARK_ITERATIONS=1
  BENCHMARK_CHUNK_SIZE=131072 BENCHMARK_CONCURRENCY=2 BENCHMARK_PART_SIZE=131072
  BENCHMARK_MULTIPART_THRESHOLD=1048576 BENCHMARK_MODES=leanin BENCHMARK_DIRECTIONS=download
  BENCHMARK_LANE=h2-nonretaining` exited 0 with one verified row (two 131072-octet ranges, each
  beyond the 65535-octet stream window, with concurrency 2):

```text
BENCHMARK route=Blob.Transfer.Leanin.download mode=leanin direction=download bytes=262144 iterations=1 bytes_total=262144 wall_ns=157055238 wall_ms=157.055 throughput_mib_s=1.591 latency_min_ms=157.055 latency_median_ms=157.055 latency_max_ms=157.055 cpu_user_ms=45.007 cpu_sys_ms=12.568 peak_rss_kib=87488 verified=PASS status=PASS protocol=http2 retain=false
```

- **Bounded retaining control row:** `BENCHMARK_BYTES=262144 BENCHMARK_ITERATIONS=1
  BENCHMARK_CHUNK_SIZE=262144 BENCHMARK_CONCURRENCY=1 BENCHMARK_PART_SIZE=262144
  BENCHMARK_MULTIPART_THRESHOLD=1048576 BENCHMARK_MODES=leanin BENCHMARK_DIRECTIONS=download
  BENCHMARK_LANE=h2-retaining` exited 0 with one verified row:

```text
BENCHMARK route=Blob.Transfer.Leanin.download mode=leanin direction=download bytes=262144 iterations=1 bytes_total=262144 wall_ns=156901826 wall_ms=156.901 throughput_mib_s=1.593 latency_min_ms=156.901 latency_median_ms=156.901 latency_max_ms=156.901 cpu_user_ms=40.557 cpu_sys_ms=12.769 peak_rss_kib=92080 verified=PASS status=PASS protocol=http2 retain=true
```

- **Over-budget retaining single-range row:** `BENCHMARK_BYTES=16777216 BENCHMARK_ITERATIONS=1
  BENCHMARK_CHUNK_SIZE=16777216 BENCHMARK_CONCURRENCY=1 BENCHMARK_PART_SIZE=16777216
  BENCHMARK_MULTIPART_THRESHOLD=1048576 BENCHMARK_MODES=leanin BENCHMARK_DIRECTIONS=download
  BENCHMARK_LANE=h2-retaining` exited 1 with no `BENCHMARK` row and printed:

```text
FAIL benchmark: download failed: range 0 failure: transport failure: failed: the connection was lost while carrying the request
FAIL benchmark run.leanin.download reason=benchmark process failed
```

The loopback RustFS peer is cleartext. On a cleartext endpoint `negotiate` selects `h2c` prior
knowledge without a TLS handshake or ALPN, so the negotiate row above is a cleartext `h2c` result
and claims no TLS or ALPN observation. No local TLS/HTTPS S3 peer exists in `tests/benchmark`;
TLS HTTP/2 is reachable only through the opt-in GCS HTTPS lane when credentials are supplied. At
the time of these v0.29.0 rows that lane was unrun and no TLS HTTP/2 row was claimed; the
latest live GCS HTTPS rows are recorded in the v0.33.0 section below (HTTP/1.1, no HTTPS
HTTP/2 row claimed).

Under `sc-http-lean` v0.29.0 non-retaining response DATA is exempt from the 1024-frame per-stream
response budget (`Http.H2.Multiplexer.maxFramesPerStreamResponse = 1024` counts only header-block
frames for a non-retaining response, while retaining responses charge every received frame —
HEADERS, DATA, and trailing HEADERS). Non-retaining mode withholds per-stream receive credit
against the default 65535-octet initial stream window and returns that credit as each piece is
consumed (`ackResponseData`), restoring connection credit as it goes. The 16 MiB H2 non-retaining
and negotiate rows above are much slower than the HTTP/1.1 baseline (about 11.3 s versus about
1.37 s), consistent with those per-stream credit round trips; this is a report-only observation,
not a gate.

On `sc-http-lean` v0.29.0 retaining H2 works within the 1024-frame response budget, as the bounded
single-range retaining control row shows, but a 16 MiB single-range retaining download exceeds
`maxFramesPerStreamResponse = 1024` and fails nonzero with no `BENCHMARK` row and the generic
connection-lost lines above; the v0.29.0 adapter flattened the upstream refusal
(`Pooled.clientErrorOf .connectionLost`) to that generic failed class, so a typed too-many-frames
line was not observable at that pin. That reporting gap is historical: on `sc-http-lean` v0.33.0
and later (including the current v0.36.0 pin), the typed retaining-budget refusal maps through
`Pooled.clientErrorOf .h2ResponseFrameBudgetExceeded` to the typed `.failed` detail
`HTTP/2 response frame budget exceeded: <limit> frames`. No new over-budget row is recorded here
on the current pin; the over-budget failure lines above are the historical v0.29.0 observation.

Under `sc-http-lean` v0.29.0 non-retaining HTTP/2 single-range and multi-range downloads succeed
(verified `protocol=http2 retain=false` rows above). Earlier observations on v0.28, where
non-retaining HTTP/2 streaming was refused, single-range retaining HTTP/2 succeeded, and
multi-range retaining HTTP/2 failed at range 1, are historical and superseded by these rows.

TLS HTTP/2 is exercised only through the opt-in GCS HTTPS lane when credentials are supplied. At
the time of these v0.29.0 rows that lane was unrun and no GCS row was claimed; the live v0.33.0
GCS HTTPS rows are recorded in the v0.33.0 section below (HTTP/1.1).

### HTTP/2 DATA coalescing loopback observations (sc-http-lean v0.30.0, historical)

The rows below are report-only observations, not regression thresholds; no timing threshold is
asserted. They were recorded in one session on the same host, setup, and revision for the paired
H2 coalescing-on/off and HTTP/1.1 baseline download runs. These rows were recorded on the earlier
`sc-http-lean` v0.30.0 pin and remain historical; they make no current-pin claim.

- **Host:** Linux `guanyin` 6.18.68 `x86_64`, 32 vCPU AMD Ryzen 9 7950X3D.
- **Revision:** base commit `08510d76746e532b13625c4868c6be724410ea70` with the G2 changes at
  `d8e612121e7850b65a8e6011f65903e56b3876c9` (the documentation changes recorded here do not
  alter the benchmark or transport code), pinned to `sc-http-lean` v0.30.0 (commit
  `03b56b41dd8a80ef58566ed564f51e43c2d3ef3d`).
- **Settings:** `BENCHMARK_BYTES=16777216 BENCHMARK_CHUNK_SIZE=8388608 BENCHMARK_CONCURRENCY=4
  BENCHMARK_PART_SIZE=8388608 BENCHMARK_MULTIPART_THRESHOLD=4194304 BENCHMARK_ITERATIONS=1
  BENCHMARK_MODES=leanin BENCHMARK_DIRECTIONS=download`.
- **Paired invocations:** `BENCHMARK_LANE=h2-nonretaining` and
  `BENCHMARK_LANE=h2-nonretaining-coalesce` (both with `BENCHMARK_PROTOCOL`, `BENCHMARK_RETAIN`,
  and `BENCHMARK_COALESCE_CHUNK_SIZE` unset), and `BENCHMARK_LANE=default` with
  `BENCHMARK_PROTOCOL=http1 BENCHMARK_RETAIN=0` and `BENCHMARK_COALESCE_CHUNK_SIZE` unset; each
  exited 0 with one verified row:

```text
BENCHMARK route=Blob.Transfer.Leanin.download mode=leanin direction=download bytes=16777216 iterations=1 bytes_total=16777216 wall_ns=11542475425 wall_ms=11542.475 throughput_mib_s=1.386 latency_min_ms=11542.475 latency_median_ms=11542.475 latency_max_ms=11542.475 cpu_user_ms=559.317 cpu_sys_ms=195.070 peak_rss_kib=69456 verified=PASS status=PASS protocol=http2 retain=false coalesce=none
BENCHMARK route=Blob.Transfer.Leanin.download mode=leanin direction=download bytes=16777216 iterations=1 bytes_total=16777216 wall_ns=1345396774 wall_ms=1345.396 throughput_mib_s=11.892 latency_min_ms=1345.396 latency_median_ms=1345.396 latency_max_ms=1345.396 cpu_user_ms=211.632 cpu_sys_ms=90.005 peak_rss_kib=89916 verified=PASS status=PASS protocol=http2 retain=false coalesce=65536
BENCHMARK route=Blob.Transfer.Leanin.download mode=leanin direction=download bytes=16777216 iterations=1 bytes_total=16777216 wall_ns=1367605035 wall_ms=1367.605 throughput_mib_s=11.699 latency_min_ms=1367.605 latency_median_ms=1367.605 latency_max_ms=1367.605 cpu_user_ms=182.142 cpu_sys_ms=92.866 peak_rss_kib=89168 verified=PASS status=PASS protocol=http1 retain=false coalesce=none
```

The three rows are, in order: H2 coalescing off (`h2-nonretaining`, `coalesce=none`), H2
coalescing on (`h2-nonretaining-coalesce`, default `coalesce=65536`), and the HTTP/1.1 baseline
(`default`, `protocol=http1 retain=false coalesce=none`). On this single-iteration loopback run
the coalescing-on H2 row reached 11.892 MiB/s, close to the 11.699 MiB/s HTTP/1.1 baseline and
above the 1.386 MiB/s coalescing-off H2 row; this is a report-only observation on one host, not a
throughput claim or threshold.

Limits: the loopback RustFS peer is cleartext h2c, so these rows make no TLS or ALPN claim.
Upstream coalescing merges only already-queued consecutive same-stream H2 `.data` events; with the
default SETTINGS of 16,384-byte frames and a 65,535-octet stream window, the coalescing-on row may
show a modest or no throughput change depending on scheduling and host load. Coalescing is opt-in
and default-disabled (`Pooled.Config.coalesceChunkSize := none`), is passed through to
`Http.Session.StreamOptions.coalesceChunkSize`, and is ignored on HTTP/1.1 streaming and buffered
responses.

### Paired H1/H2 coalescing and batched-write observations (sc-http-lean v0.30.0, LeanIn v0.34.1, sc_tls v0.9.0, historical)

The rows below are report-only observations, not regression thresholds; no timing, memory,
write-count, or piece-count threshold uses them. They were recorded in one session on the same
host, setup, and revision with the paired harness. These rows were recorded on the earlier
`sc-http-lean` v0.30.0 pin and remain historical; they make no current-pin claim.

- **Host:** Linux `guanyin` 6.18.68 `x86_64`, 32 vCPU AMD Ryzen 9 7950X3D.
- **Revision:** current tree `c61d2b09da8c78b0e95f4bb914ac5aa1834f4beb` (clean tree; only
  documentation files were edited afterwards, with no benchmark or transport
  code change) pinned to `sc-http-lean` v0.30.0 (commit
  `03b56b41dd8a80ef58566ed564f51e43c2d3ef3d`), `LeanIn` v0.34.1 (commit
  `8fd028ee28d00368e40c2fcfad1c31258f4ef099`), and `sc_tls` v0.9.0 (commit
  `d6496a88f9a08288b9fb418a40144095175deb86`); base revision
  `08510d76746e532b13625c4868c6be724410ea70` (pre-batching, pre-coalescing harness).
- **Settings:** default `BENCHMARK_BYTES=16777216`, `BENCHMARK_CHUNK_SIZE=8388608`,
  `BENCHMARK_CONCURRENCY=4`, `BENCHMARK_PART_SIZE=8388608`,
  `BENCHMARK_MULTIPART_THRESHOLD=4194304`, `BENCHMARK_MAX_ATTEMPTS=3` (default),
  `BENCHMARK_COALESCE_CHUNK_SIZE` unset (coalescing-on target `65536`), with
  `BENCHMARK_ITERATIONS=1` to bound measurement time.
- **Command:**

```bash
BENCHMARK_ITERATIONS=1 \
  nix develop path:$PWD -c tests/benchmark/paired.sh --base 08510d76746e532b13625c4868c6be724410ea70
```

- **Observed rows** (exit 0; five `PAIRED` rows):

```text
PAIRED revision=c61d2b09da8c78b0e95f4bb914ac5aa1834f4beb lane=h1-baseline protocol=http1 retain=false coalesce=none bytes=16777216 iterations=1 bytes_total=16777216 wall_ms=380.009 throughput_mib_s=42.104 peak_rss_kib=100328 writes=66 pieces=257 verified=PASS status=PASS
PAIRED revision=c61d2b09da8c78b0e95f4bb914ac5aa1834f4beb lane=h2-nonretaining protocol=http2 retain=false coalesce=none bytes=16777216 iterations=1 bytes_total=16777216 wall_ms=767.010 throughput_mib_s=20.860 peak_rss_kib=121664 writes=66 pieces=3217 verified=PASS status=PASS
PAIRED revision=c61d2b09da8c78b0e95f4bb914ac5aa1834f4beb lane=h2-nonretaining-coalesce protocol=http2 retain=false coalesce=65536 bytes=16777216 iterations=1 bytes_total=16777216 wall_ms=423.250 throughput_mib_s=37.802 peak_rss_kib=107528 writes=68 pieces=387 verified=PASS status=PASS
PAIRED revision=08510d76746e532b13625c4868c6be724410ea70 lane=h1-baseline protocol=http1 retain=false coalesce=none bytes=16777216 iterations=1 bytes_total=16777216 wall_ms=1361.466 throughput_mib_s=11.752 peak_rss_kib=91096 writes=258 pieces=unavailable verified=PASS status=PASS
PAIRED revision=08510d76746e532b13625c4868c6be724410ea70 lane=h2-nonretaining protocol=http2 retain=false coalesce=none bytes=16777216 iterations=1 bytes_total=16777216 wall_ms=11301.520 throughput_mib_s=1.415 peak_rss_kib=88444 writes=2194 pieces=unavailable verified=PASS status=PASS
```

Observations from this single-iteration loopback run, report-only:

- The batched download writes reduced observed positional writes from `258` to `66` on the H1
  baseline and from `2194` to `66` on H2 non-retaining coalescing off for the same 16 MiB
  download, consistent with the per-range 256 KiB pending buffer; the H2 coalescing-on row
  observed `68` writes.
- On the current tree the H2 coalescing-on row reached `37.802` MiB/s, above the H2
  coalescing-off row (`20.860` MiB/s) and close to the H1 baseline (`42.104` MiB/s); the base
  rows observed `11.752` MiB/s (H1) and `1.415` MiB/s (H2 coalescing off). These are one-host
  report-only observations, not throughput claims or thresholds.
- The whole-object streaming probe counted `257` non-empty pieces for H1, `3217` for H2
  coalescing off, and `387` for H2 coalescing on, so coalescing reduced the probe's observed
  transport piece count; base rows report `pieces=unavailable` because the base executable has
  no probe branch.

Limitations of these paired rows:

- Single-host loopback against cleartext RustFS only; these rows make no TLS, ALPN, network, or
  cloud/provider claim (`h2` runs are cleartext `h2c`).
- Base rows cover only `h1-baseline` and `h2-nonretaining` because the base revision predates the
  coalescing setting and named coalescing lane; no base coalescing-on row is claimed, and base
  rows carry `pieces=unavailable`.
- Write counts come from a separate traced one-iteration process under `strace`, not from the
  plain throughput process, and trace overhead can affect that separate run; throughput and
  `peak_rss_kib` come from the untraced plain run.
- Piece counts come from a separate whole-object streaming probe over the public route, not from
  instrumenting the multi-range download loop, and framing can vary with scheduling and host
  load.
- `peak_rss_kib` is process-scoped for the whole benchmark child process (including setup,
  verification, runtime, and worker threads), not isolated to the timed transfer.
- All rows are report-only observations with no timing, throughput, memory, write-count, or
  piece-count threshold. The measurement was taken on the clean `c61d2b09…` code tree; later
  edits to this document and `README.md` do not change the measured code.

### Live GCS HTTPS observations (sc-http-lean v0.33.0, LeanIn v0.34.1, sc_tls v0.9.0)

The four rows below are report-only live observations against Google Cloud Storage over HTTPS;
no timing, throughput, or memory threshold uses them. They were recorded in one session on the
clean base tree before any later documentation edits.

- **Host:** `guanyin`, Linux `6.18.71` `x86_64`, kernel
  `#1-NixOS SMP PREEMPT_DYNAMIC Wed Dec 23 09:42:46 UTC 2026`, 32 vCPU AMD Ryzen 9 7950X3D
  16-Core Processor.
- **Revision:** base commit `9c96e31c3116726a97197800cb3784101cd90dc6` pinned to
  `sc-http-lean` v0.33.0 (annotated tag object
  `f680641b1b3a249846be1c82561db15001bde656`, commit
  `55ecb905da71ba356c24df17735f8a45f51f22c6`), `LeanIn` v0.34.1 (commit
  `8fd028ee28d00368e40c2fcfad1c31258f4ef099`), and `sc_tls` v0.9.0 (annotated tag object
  `784ccd30a9c99d6d81b90dce89d148e4ee5d7503`, commit
  `d6496a88f9a08288b9fb418a40144095175deb86`).
- **Endpoint and bucket:** `https://storage.googleapis.com` (the default endpoint) with SigV4
  region `auto`, on a pre-created bucket shown here as `<bucket>`; the lane never creates the
  bucket.
- **Settings:** `BENCHMARK_GCS=1`, `BENCHMARK_MODES=std,leanin`,
  `BENCHMARK_DIRECTIONS=download,upload`, `BENCHMARK_BYTES=16777216`,
  `BENCHMARK_ITERATIONS=3`; defaults `BENCHMARK_CHUNK_SIZE=8388608`, `BENCHMARK_CONCURRENCY=4`,
  `BENCHMARK_PART_SIZE=8388608`, `BENCHMARK_MAX_ATTEMPTS=3`,
  `BENCHMARK_MULTIPART_THRESHOLD=4194304`; lane `default`, `BENCHMARK_PROTOCOL` default `http1`,
  `BENCHMARK_RETAIN` default `0` (`retain=false`), and `BENCHMARK_COALESCE_CHUNK_SIZE` unset
  (`coalesce=none`).
- **Command:**

```bash
BENCHMARK_GCS=1 BENCHMARK_GCS_BUCKET=<bucket> \
  BENCHMARK_GCS_ACCESS_KEY=<access-key> BENCHMARK_GCS_SECRET_KEY=<secret-key> \
  BENCHMARK_MODES=std,leanin BENCHMARK_DIRECTIONS=download,upload \
  BENCHMARK_BYTES=16777216 BENCHMARK_ITERATIONS=3 \
  nix develop path:$PWD -c tests/benchmark/run.sh
```

- **Observed rows** (exit 0; four `BENCHMARK` rows in emitted order: std download, std upload,
  leanin download, leanin upload):

```text
BENCHMARK route=Blob.Transfer.Std.downloadObjectToFile mode=std direction=download bytes=16777216 iterations=3 bytes_total=50331648 wall_ns=12613971072 wall_ms=12613.971 throughput_mib_s=3.805 latency_min_ms=2353.422 latency_median_ms=2595.224 latency_max_ms=7665.324 cpu_user_ms=748.421 cpu_sys_ms=720.071 peak_rss_kib=88444 verified=PASS status=PASS protocol=std retain=std coalesce=std
BENCHMARK route=Blob.Transfer.Std.uploadFileToObject mode=std direction=upload bytes=16777216 iterations=3 bytes_total=50331648 wall_ns=4661014192 wall_ms=4661.014 throughput_mib_s=10.298 latency_min_ms=1495.418 latency_median_ms=1575.762 latency_max_ms=1589.833 cpu_user_ms=460.623 cpu_sys_ms=440.848 peak_rss_kib=87600 verified=PASS status=PASS protocol=std retain=std coalesce=std
BENCHMARK route=Blob.Transfer.Leanin.download mode=leanin direction=download bytes=16777216 iterations=3 bytes_total=50331648 wall_ns=4923179857 wall_ms=4923.179 throughput_mib_s=9.749 latency_min_ms=1623.079 latency_median_ms=1630.830 latency_max_ms=1669.270 cpu_user_ms=496.376 cpu_sys_ms=214.869 peak_rss_kib=119396 verified=PASS status=PASS protocol=http1 retain=false coalesce=none
BENCHMARK route=Blob.Transfer.Leanin.uploadFile mode=leanin direction=upload bytes=16777216 iterations=3 bytes_total=50331648 wall_ns=6397467145 wall_ms=6397.467 throughput_mib_s=7.502 latency_min_ms=2028.408 latency_median_ms=2152.130 latency_max_ms=2216.928 cpu_user_ms=354.133 cpu_sys_ms=160.317 peak_rss_kib=116612 verified=PASS status=PASS protocol=http1 retain=false coalesce=none
```

Std rows carry `protocol=std retain=std coalesce=std`; LeanIn rows carry
`protocol=http1 retain=false coalesce=none`; every row carries
`bytes=16777216 iterations=3 bytes_total=50331648 verified=PASS status=PASS`.

The `sc-http-lean` v0.33.0 pin brought upstream #253, which fixed the `TransportStd` deferred
HTTPS `BodySource` upload hang. The live Std upload row confirms Std HTTPS upload now works at 16 MiB
through the single streaming `PUT` of `Blob.Transfer.Std.uploadFileToObject`; the earlier v0.30.0
pin's deferred HTTPS `BodySource` upload path was affected by #253.

Limitations of these live rows:

- Single host and single session; timings include real network and cloud latency and provider
  behavior, and every row is a report-only observation with no timing, throughput, or memory
  threshold.
- Three iterations on one pre-created bucket, one endpoint, and one region (`auto`); no other
  provider, pin, region, endpoint, or bucket is claimed.
- CPU and peak RSS are process-scoped for the whole benchmark child process, as the
  [Measurement limitations](#measurement-limitations) describe.
- HTTPS is carried through `sc_tls`/OpenSSL. Both the Std rows and the default LeanIn rows use
  HTTP/1.1; no HTTPS HTTP/2 or ALPN row is claimed, and the HTTP/2 loopback rows elsewhere in
  this document remain cleartext `h2c`.
- The pre-existing bucket is never created by the lane; the bucket name and access/secret keys
  are not committed to the repository (the command above uses placeholders).
- The default benchmark run and the repository gate never contact GCS; these rows come only
  from the manual opt-in lane.

## GCS opt-in lane

The GCS lane is a manual comparison exercise for a real Google Cloud Storage bucket through its
S3-compatible XML endpoint; it is never run by the default invocation or the repository gate, and
this document claims no GCS result unless an operator runs it and records the observed rows. The
GCS lane does not create the bucket: `BENCHMARK_GCS_BUCKET` must name a bucket that already
exists.

Select it only with `BENCHMARK_GCS=1` and supply all three required inputs:

- `BENCHMARK_GCS_BUCKET` — name of a pre-existing target bucket; the lane never creates it;
- `BENCHMARK_GCS_ACCESS_KEY` — interoperability access key;
- `BENCHMARK_GCS_SECRET_KEY` — matching secret key.

Optional `BENCHMARK_GCS_ENDPOINT` defaults to `https://storage.googleapis.com`; it must have the
form `http(s)://host[:port]`, and its scheme, host, and port become the client endpoint. The lane
sets the SigV4 region to `auto`, skips RustFS resolution/startup and any loopback server contact,
and runs the same modes, directions, and row assertions as the loopback lane, using only the
supplied GCS credentials in a clean client environment. `BENCHMARK_PROTOCOL`, `BENCHMARK_RETAIN`,
and `BENCHMARK_COALESCE_CHUNK_SIZE` (or a named `BENCHMARK_LANE` resolved into protocol, retention,
and coalescing) are forwarded in the clean GCS client environment too, so an HTTPS endpoint can
be exercised with `http2`, retaining, and coalescing download settings. TLS trust settings
(`SSL_CERT_FILE`, `SSL_CERT_DIR`, `NIX_SSL_CERT_FILE`) are forwarded when set so an HTTPS
endpoint verifies; no ambient AWS or GCS credential, endpoint, profile, or project variable is
passed, and credential values are never printed.

If any required GCS variable is absent, `run.sh` prints a `FAIL benchmark config.<VARIABLE> ...`
line naming the missing variable and exits nonzero before compiling, building, resolving RustFS,
starting a server, or making any network contact. A malformed endpoint is refused the same way
before any build or server step. Values of `BENCHMARK_GCS` other than exactly `1` leave the
default loopback lane in effect and ignore the GCS variables.

In the GCS lane, `run.sh` passes `BENCHMARK_PREEXISTING_BUCKET=1` to the benchmark process;
before timing, the process checks the configured bucket with a `HEAD` request and sends no
create-bucket request (`PUT /<bucket>`). When the bucket is absent or the preflight fails, the
process exits nonzero with no `BENCHMARK` row and prints a typed failure line
`FAIL benchmark: bucket preflight failed: bucket '<bucket>' must pre-exist: <reason>` to stderr.
An object-preparation failure for a download row fails the same way with the typed line
`FAIL benchmark: preparing download object failed: <reason>`. The loopback lane keeps its
create-when-absent behavior.

Example invocation shape with explicit operator-provided values (not committed; set values in
your own environment):

```text
BENCHMARK_GCS=1 BENCHMARK_GCS_BUCKET=<bucket> \
  BENCHMARK_GCS_ACCESS_KEY=<access-key> BENCHMARK_GCS_SECRET_KEY=<secret-key> \
  tests/benchmark/run.sh
```

An opt-in HTTPS HTTP/2 retaining download comparison selects those settings too:

```text
BENCHMARK_GCS=1 BENCHMARK_GCS_BUCKET=<bucket> \
  BENCHMARK_GCS_ACCESS_KEY=<access-key> BENCHMARK_GCS_SECRET_KEY=<secret-key> \
  BENCHMARK_PROTOCOL=http2 BENCHMARK_RETAIN=1 \
  tests/benchmark/run.sh
```

Run it from the repository root in the dev shell
(`nix develop path:$PWD -c bash -c '...'` or with the variables exported inside the shell).
The GCS lane is a manual exercise; it is not a repository-gate step, and no GCS result is
claimed unless an operator runs the lane and records the exact rows. The live GCS HTTPS rows for
std and leanin (HTTP/1.1) are recorded in the `sc-http-lean` v0.33.0 section above. On the pinned
`sc-http-lean` v0.36.0 non-retaining HTTP/2 range streaming is supported on the cleartext
loopback peer, and no HTTPS HTTP/2 row is claimed. The `sc-http-lean` v0.33.0 pin brought
upstream #253 (the `TransportStd` deferred HTTPS `BodySource` upload fix), and the recorded live
Std upload row confirms Std HTTPS upload now works at 16 MiB.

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
- Paired-comparison rows add their own limits: write counts come from a separate `strace`
  one-iteration process, piece counts come from a separate whole-object streaming probe whose
  framing is scheduling-dependent, base rows cover only the H1 baseline and H2 non-retaining
  lanes with `pieces=unavailable`, and every paired value is report-only with no threshold.
  The paired loopback rows are cleartext `h2c` and make no TLS, ALPN, or provider claim.

## Checks

The loopback row schema and refusal behavior are checked by `tests/benchmark/contract.sh` (including
the D7B1 row-schema revision that requires the `coalesce` field and binds `std`/`none`), the GCS
opt-in refusal path and pre-created-bucket behavior by `tests/benchmark/gcs-contract.sh` (GCS1–GCS4
refusals, plus GCS5: a pre-created bucket succeeds with a `HEAD /<bucket>` and no create-bucket
`PUT /<bucket>`, and GCS6: a missing bucket exits nonzero with the typed pre-existence line and no
create-bucket request, against a scripted loopback peer), and the protocol/retain/coalescing and
named lane selector contracts (`PL1`–`PL22`: `PL1`–`PL6` pinned red at
`0ef6e2e67f9b781c39cfaf623c8a79c2808f3140`, `PL7`–`PL15` at
`b621add1890946a88ce5932404a923c1b5ad2404`, and `PL16`–`PL22` at
`08510d76746e532b13625c4868c6be724410ea70`; all green on the worktree) by
`tests/benchmark/protocol-contract.sh`; the lane scenarios cover
unknown-lane and conflicting-setting refusals, `h2-nonretaining` geometry refusals and the
verified credit-lane row, the bounded `h2-retaining` control row and the over-budget 16 MiB
single-range retaining failure, the cleartext `negotiate` lane against the HTTP/1.1 baseline, and
the coalescing scenarios (`PL16`–`PL22`): the `h2-nonretaining-coalesce` lane default and explicit
coalescing chunk sizes, the paired `h2-nonretaining` `coalesce=none` control, malformed and
negative `BENCHMARK_COALESCE_CHUNK_SIZE` refusals, positive-coalescing refusals on the
non-coalescing named lanes, and `h2-nonretaining-coalesce` geometry refusals. None of these
contacts a real cloud service. The paired comparison harness and its `--base` pairing, lane bindings, positive
write/piece detectors, and argument/geometry refusals (`PR1`–`PR2`) are checked by
`tests/benchmark/paired-contract.sh`. The repository gate runs a small loopback benchmark smoke
together with the transfer package check and suites. See `tests/benchmark/Benchmark.contract.md`,
`tests/benchmark/GcsLane.contract.md`, `tests/benchmark/ProtocolLanes.contract.md`,
`tests/benchmark/Paired.contract.md`, and `tests/benchmark/GateIntegration.contract.md` for the
scenario descriptions.
