# Async LeanIn transport loopback contracts

These contracts state what a downstream LeanIn program observes at the public boundary of the
asynchronous HTTP transport over a caller-supplied `LeanIn.Runtime.Executor`. The program imports
the published module root `BlobTransportLeanin`, creates an opaque transport with
`Blob.Transport.Leanin.Async.create executor config controls`, and drives
`Blob.Transport.buffered` and `Blob.Transport.streaming` in
`Blob.Transport.Leanin.AsyncM` through `Blob.Transport.Leanin.runAsync` inside tasks placed on
one of that executor's worker lanes with `LeanIn.Runtime.Spawn.spawnOn`. It reads public returns,
typed errors, stream pieces, parsed peer event records, and caller carrier thread identities. No
private field, client state, queue, lane, mutex, or sc-blob-owned bridge is named.

`Async.Config` exposes the protocol preference (defaulting to HTTP/1.1), connection/TLS/wire
settings, `recvChunkSize`, `connectTimeout`, `resolver`, `maxBodyBytes`, `retainBody` (default
`false`), `coalesceChunkSize` (default `none`), `maxConnections`, `pendingLimit`,
`drainDeadlineMs`, and an optional caller-owned shared `OriginPool`. `Async.create` returns
`Except TransportLeanin.Client.Error Async`; the read-only accessors are
`Async.workerCount`, `Async.maxConnections`, `Async.retainBody`, and `Async.coalesceChunkSize`.
`AsyncM` is `ReaderT Async (LeanIn.Task.EAsync TransportError)`, and `runAsync` applies the
transport to an `AsyncM` action so the task running on a caller lane can await its result.
`Async.close` is an `IO` entry callable from an unpinned task.

The caller owns the executor and starts its carriers
(`LeanIn.Runtime.startCarriersFrom executor 0 (LeanIn.Sched.Executor.workerCount executor)`); the
async transport opens no runtime, carrier loop, executor, thread, background task, or timer. Every
scenario creates fresh scripted loopback peers (`peer.c` for HTTP/1.1 and `h2c_peer.c` for
plaintext HTTP/2 prior knowledge), bound only to `127.0.0.1` on an ephemeral port, and closes its
transports while the caller's carriers still run before stopping and joining the carriers.

Each scenario prints one `PASS` or `FAIL` line per assertion through `AsyncContract.lean`, and
`run.sh` exits nonzero on any mismatch; a case that silently skips is a defect.

## Base revision observation

Observed at base revision `97ebbb2f5b8ce168a3804d681e7afeed14f3b9f3`.

All scenarios have Reachability `new surface`: the intended external boundary — the
`BlobTransportLeanin.Async` module with `Async`, `Async.Config`, `AsyncM`, `runAsync`,
`Async.create`, `Async.close`, and the accessors over a caller-supplied executor — is absent at
the base revision under any name.

### Absence evidence

The same `git show` path detector reports both the absent module and the absent contract file:

```
$ git show 97ebbb2f5b8ce168a3804d681e7afeed14f3b9f3:packages/transport-leanin/BlobTransportLeanin/Async.lean
fatal: path 'packages/transport-leanin/BlobTransportLeanin/Async.lean' exists on disk, but not in '97ebbb2f5b8ce168a3804d681e7afeed14f3b9f3'
exit 128

$ git show 97ebbb2f5b8ce168a3804d681e7afeed14f3b9f3:tests/transport-leanin-async/AsyncContract.lean
fatal: path 'tests/transport-leanin-async/AsyncContract.lean' does not exist in '97ebbb2f5b8ce168a3804d681e7afeed14f3b9f3'
exit 128
```

### Detector-validity control

The same `git show` path detector succeeds (exit 0) on byte-pinned existing files at the base
revision:

```
$ git show 97ebbb2f5b8ce168a3804d681e7afeed14f3b9f3:packages/transport-leanin/BlobTransportLeanin/Pooled.lean | head -n 1
/-
exit 0

$ git show 97ebbb2f5b8ce168a3804d681e7afeed14f3b9f3:packages/transport-leanin/BlobTransportLeanin.lean | head -n 1
/-
exit 0

$ git show 97ebbb2f5b8ce168a3804d681e7afeed14f3b9f3:tests/transport-leanin-pooled/PooledContract.lean | head -n 1
/-
exit 0
```

### Equivalent-exposure check

A search across every base Lean source for the boundary names produces no output and exits 1:

```
$ git grep -n -E 'BlobTransportLeanin\.Async|\bAsyncM\b|\brunAsync\b|Async\.create|Async\.close' 97ebbb2f5b8ce168a3804d681e7afeed14f3b9f3 -- '*.lean'
exit 1
```

The base tree's `packages/transport-leanin` file list contains no async module:

```
$ git ls-tree -r --name-only 97ebbb2f5b8ce168a3804d681e7afeed14f3b9f3 -- packages/transport-leanin
packages/transport-leanin/BlobTransportLeanin.lean
packages/transport-leanin/BlobTransportLeanin/Pooled.lean
packages/transport-leanin/README.md
packages/transport-leanin/check/Main.lean
packages/transport-leanin/check/bounded-peer.c
packages/transport-leanin/check/early-response-peer.c
packages/transport-leanin/lake-manifest.json
packages/transport-leanin/lakefile.lean
packages/transport-leanin/lean-toolchain
exit 0
```

The base revision has two earlier public LeanIn surfaces, neither of which is the intended
boundary under another name:

- `LeaninM` is `ReaderT (Config × Controls) EA` at
  `packages/transport-leanin/BlobTransportLeanin.lean:79`; it carries one low-level
  `TransportLeanin.openExchange` HTTP/1.1 exchange at line 100 on a caller carrier loop, with no
  `TransportLeanin.Client`, no per-worker connection state, no `maxConnections` pool, and no
  `Task.EAsync`-based effect over a caller executor.
- `PooledM` is `ReaderT Pooled IO` at
  `packages/transport-leanin/BlobTransportLeanin/Pooled.lean:242`; it selects a worker lane
  round-robin from the unpinned caller through a `Std.Mutex`/`Std.Condvar` blocking bridge,
  `runLaneIO` at line 350, and refuses a call made from its own executor lane
  (`laneRefusalDetail` at line 323). It has no caller-lane `Task.EAsync` effect, no `runAsync`
  over a caller-supplied executor, and no caller-lane stream handle ownership check.

The `Async.create`/`Async.close`/`AsyncM`/`runAsync` boundary and its caller-lane task effect are
therefore new public surface at the base revision. No assertion-level red and no cut are used for
these scenarios; the contracts are accepted on their pinned green execution on the worktree.

## Scenarios

### ASYNC1 — same-Executor task awaits buffered and streaming operations on its lane

- **Actor:** a task placed on worker 0 of a caller-owned two-worker `LeanIn.Runtime.Executor`
  through `LeanIn.Runtime.Spawn.spawnOn`, importing `BlobTransportLeanin`; the unpinned caller
  owns that executor's carriers.
- **Boundary:** public `Async.create`, `Async.Config`, `Async.workerCount`,
  `Async.maxConnections`, `Async.retainBody`, `Async.coalesceChunkSize`, `runAsync`,
  `Blob.Transport.buffered`, `Blob.Transport.streaming`; HTTP/1.1 peer `peer.c` routes `/fixed`
  and `/streamed`.
- **Given:** executor with two workers and carriers started; `Async.create` with
  `protocol := .http1`, `maxConnections := 1`, `retainBody := false`,
  `coalesceChunkSize := none`, live `TransportLeanin.Controls`; one task placed on worker 0.
- **When:** the task reads `LeanIn.Task.Async.currentOwnerLane?` and observes worker 0; awaits
  `runAsync transport (Blob.Transport.buffered (GET /fixed))`; then awaits
  `runAsync transport (Blob.Transport.streaming (GET /streamed))`, reads the head, reads the
  first `next` piece `hello`, the caller writes `NEXT` to the peer's stdin, and the task drains
  the remaining pieces to `none`; the caller reads the peer's records.
- **Then:** `Async.create` returns `.ok`; the accessors report worker count `2`,
  `maxConnections = 1`, `retainBody = false`, and `coalesceChunkSize = none`; the buffered result
  is `.ok` with status `200` and body `hello`; the streaming head has status `200` before any body
  pull, the first piece is `.data hello` before `NEXT`, the remaining data concatenates to
  ` world`, the trailer section carries the exact field `X-Trailer=yes` after the remaining data,
  and the stream terminates with `none`; the peer records two `REQUEST` rows bound to `ACCEPT`
  rows for paths `/fixed` then `/streamed`; the `/fixed` request has ordinal `1`, and the
  `/streamed` request has ordinal `2` when it reuses the `/fixed` accept id and ordinal `1`
  otherwise; the task observes worker 0 at start and finish without the unpinned caller calling
  any transport function.
- **Why:** a task already running on a caller executor lane awaits both buffered and streaming
  transport operations directly through `Task.EAsync`, with the response head delivered before
  the body and the peer's stdin gate controlling the second chunk.
- **Reachability:** `new surface` (see Base revision observation).
- **Mock shape:** scripted loopback `peer.c` `/fixed` and `/streamed`, with `NEXT` on stdin and
  structured `ACCEPT`/`REQUEST`/`CLOSED` records; event-driven, no clock assertion.
- **Paths:** `tests/transport-leanin-async/AsyncContract.lean`,
  `tests/transport-leanin-async/AsyncContract.contract.md`,
  `tests/transport-leanin-async/peer.c`.
- **Focused command:**
```bash
flock /tmp/maren-heavy-build.lock nix develop path:$PWD -c tests/transport-leanin-async/run.sh
```

### ASYNC2 — concurrent HTTP/1.1 pool operations on one lane use two connections

- **Actor:** two tasks placed on worker 0 (the same lane) of a caller-owned one-worker executor,
  each awaiting one buffered operation through `runAsync`; HTTP/1.1-only peer.
- **Boundary:** public `Async.create` with `protocol := .http1`, `maxConnections := 2`,
  `pendingLimit := 64`; `Blob.Transport.buffered`; peer routes `/hold-a` and `/hold-b` with stdin
  `RELEASE`.
- **Given:** executor with one worker and carriers started; one `Async` over `peer.c` (no h2c
  peer is started); two tasks on worker 0 issue buffered GET `/hold-a` and `/hold-b`, each parked
  awaiting its response; the peer withholds both responses until `RELEASE`.
- **When:** before writing `RELEASE`, the caller reads peer event rows until both accepts and
  both requests are recorded; then writes `RELEASE` and awaits both task results; the peer then
  emits both `RELEASED` rows.
- **Then:** before `RELEASE` the peer records two distinct `ACCEPT` rows, each carrying exactly
  one `REQUEST` row with ordinal `1` (one for `/hold-a`, one for `/hold-b`), both request accept
  ids binding to those accepts; after `RELEASE` the peer emits two `RELEASED` rows whose ids bind
  the two accepts; both buffered results are `.ok` `200` with bodies `hold-a` and `hold-b`
  respectively; both tasks start and finish on worker lane `0`; no request path is `*`.
- **Why:** two concurrent operations on one caller lane occupy two HTTP/1.1 connections when
  `maxConnections > 1`, without a blocking bridge.
- **Reachability:** `new surface` (see Base revision observation).
- **Mock shape:** scripted loopback `peer.c` `/hold-a`, `/hold-b`, stdin `RELEASE`, structured
  `ACCEPT`/`REQUEST`/`RELEASED`/`CLOSED` records; the release gate is peer-observed and no
  assertion depends on elapsed time.
- **Paths:** `tests/transport-leanin-async/AsyncContract.lean`,
  `tests/transport-leanin-async/AsyncContract.contract.md`,
  `tests/transport-leanin-async/peer.c`.
- **Focused command:** same as ASYNC1.

### ASYNC3 — h2c multiplexes concurrent streams per lane and across lanes

- **Actor:** four tasks on a caller-owned two-worker executor: two placed on worker 0 and two on
  worker 1, each opening a streaming operation through `runAsync`.
- **Boundary:** public `Async.create` with `protocol := .http2` (cleartext h2c prior knowledge)
  and `retainBody := false`; `Blob.Transport.streaming`; `h2c_peer.c` mode `hold-two`.
- **Given:** executor with two workers and carriers started; h2c peer mode `hold-two` (defers
  each connection's responses until two request HEADERS have arrived); four tasks each stream a
  distinct request path on the h2c origin (the peer does not route paths; stream ids identify
  streams).
- **When:** all four tasks open `streaming` concurrently (two per worker lane, each opening
  before waiting for a response head), drain each stream to `none`, and report their observed
  owner worker and body bytes; the caller reads the h2c peer records.
- **Then:** the peer records exactly two `ACCEPT` connections with distinct connection ids, one
  per active worker lane's client state; each connection has exactly two `HEADERS` rows with
  distinct stream ids `1` and `3` in some order per connection, all bound to that connection's
  accept id; the four task bodies are exactly two copies of `stream-1-body` and two copies of
  `stream-3-body`; every task status is `200`, no task body is empty or cross-bound, and each
  task starts and finishes on its placed worker lane; the set of observed task owner workers is
  `{0, 1}`; the peer emits no protocol-failure `CLOSED` while the streams complete.
- **Why:** concurrent streams on a lane multiplex over that lane's connection, and two lanes each
  carry their own connection.
- **Reachability:** `new surface` (see Base revision observation).
- **Mock shape:** scripted loopback `h2c_peer.c` mode `hold-two`, no TLS and no stdin gate;
  stream-id and connection event rows are gated by the two-HEADERS count and no assertion depends
  on elapsed time.
- **Paths:** `tests/transport-leanin-async/AsyncContract.lean`,
  `tests/transport-leanin-async/AsyncContract.contract.md`,
  `tests/transport-leanin-async/h2c_peer.c`.
- **Focused command:** same as ASYNC1.

### ASYNC4 — non-retaining large stream exceeds the buffered body bound

- **Actor:** one task on a caller-owned executor lane awaiting `Blob.Transport.streaming` and then
  `Blob.Transport.buffered` through `runAsync`.
- **Boundary:** public `Async.create` with `maxBodyBytes := 1024`, `retainBody := false`, default
  `protocol := .http1`; `Blob.Stream AsyncM`; `peer.c` route `/large` and `/fixed`; parsed peer
  records.
- **Given:** executor with one worker and carriers started; peer route `/large` emits the
  deterministic 65536-byte chunked body (byte `i` equal to `i mod 251`) and the connection stays
  keep-alive after a completed read.
- **When:** the task awaits `streaming` for `/large`, reads all pieces until `none`,
  concatenates the data pieces and counts them, then issues a buffered GET `/fixed` on the same
  lane and client; the caller reads peer records.
- **Then:** the stream head is `200`; the drain succeeds with no `.error` and no
  `.protocol (.wire (.bodyTooLarge _))`; at least two non-empty data pieces are delivered; the
  concatenated data is byte-equal to the exact 65536-byte pattern; `Async.retainBody transport =
  false`; the task starts and finishes on worker 0; the later buffered `/fixed` succeeds with
  status `200` and body `hello`; the peer records one keep-alive `ACCEPT` carrying two `REQUEST`
  rows with the same accept id, ordinals `1` (`/large`) and `2` (`/fixed`).
- **Why:** non-retaining streaming is not bounded by the buffered `maxBodyBytes`, and a completed
  streamed exchange returns its keep-alive carrier to the same lane's pool for reuse.
- **Reachability:** `new surface` (see Base revision observation).
- **Mock shape:** scripted loopback `peer.c` `/large` deterministic chunked body and keep-alive
  `/fixed`; no clock assertion.
- **Paths:** `tests/transport-leanin-async/AsyncContract.lean`,
  `tests/transport-leanin-async/AsyncContract.contract.md`,
  `tests/transport-leanin-async/peer.c`.
- **Focused command:** same as ASYNC1.

### ASYNC5 — coalesceChunkSize is stored, passed through, and observable on h2c delivery

- **Actor:** a caller reading accessors and a task on an executor lane driving
  `Blob.Transport.streaming` over h2c.
- **Boundary:** `Async.coalesceChunkSize` accessor; `Async.Config.coalesceChunkSize`;
  `TransportLeanin.Client` `StreamOptions.coalesceChunkSize` effect observed through h2c DATA
  piece boundaries; `h2c_peer.c` mode `coalesce`.
- **Given:** executor with one worker and carriers started; two fresh h2c peers in mode
  `coalesce` (one for the coalescing-enabled run with `coalesceChunkSize := some 65536`, one
  control run with default `coalesceChunkSize := none`); each peer sends `200` HEADERS, DATA
  `alpha`, DATA `omega` (END_STREAM), then PING, and emits `PING_ACK <conn>` when the client
  acknowledges.
- **When:** assert the default config accessor is `none` and the configured transport accessor is
  `some 65536`; run the enabled stream: open `/x`, wait for that peer's `PING_ACK` event before
  calling `next`, then pull pieces to `none`; repeat with the default control peer, waiting for
  its `PING_ACK` before pulling.
- **Then:** the default accessor returns `none`, the configured accessor returns `some 65536`,
  and the control accessor returns `none`; with coalescing enabled, the first `next` yields one
  `.data` piece whose bytes equal `alphaomega` (length 10), followed by `none`; with the default,
  the first two data pieces equal `alpha` then `omega` separately, followed by `none`; both
  bodies total the same 10 bytes in order; each peer records one `ACCEPT`, one stream `HEADERS`
  bound to that connection id with stream id `1`, and one `PING_ACK` bound to that connection id,
  proving both DATA frames were queued before the consumer pop.
- **Why:** the configured coalescing target is stored and passed to the client's stream options,
  changing already-queued h2c DATA delivery from per-frame pieces to one coalesced piece.
- **Reachability:** `new surface` (see Base revision observation).
- **Mock shape:** scripted loopback `h2c_peer.c` mode `coalesce`; two peer processes because the
  mode is per process; `PING_ACK` is the queued-before-pop barrier; no sleep or elapsed-time
  assertion.
- **Paths:** `tests/transport-leanin-async/AsyncContract.lean`,
  `tests/transport-leanin-async/AsyncContract.contract.md`,
  `tests/transport-leanin-async/h2c_peer.c`.
- **Focused command:** same as ASYNC1.

### ASYNC6 — unpinned close is idempotent and refuses later operations; on-lane close is busy

- **Actor:** the unpinned caller thread closing a transport and reading peer events; a task on a
  caller executor lane attempting close; tasks on lanes after close.
- **Boundary:** `Async.close`; `peer.c` `/fixed` and `CLOSED` records;
  `LeanIn.Runtime.startCarriersFrom`/`Carriers.stop`/`Carriers.join` caller-owned carriers;
  `Spawn.spawnOn`.
- **Given:** executor with two workers and carriers started; transport A over one peer with a
  completed buffered `/fixed` request (one idle keep-alive connection); transport B over a second
  peer/client for the on-lane close check.
- **When:** (a) the unpinned caller calls `Async.close transportA` twice and reads peer events;
  then spawns a task on lane 0 that awaits a buffered `/fixed` (expected closed refusal) and a
  second task on lane 0 that runs a trivial `Async` computation (no transport); carriers are
  stopped and joined only after the scenario. (b) on transport B, a task on worker 0 calls
  `Async.close transportB` through `Async.ofIO` and reports the result; then a task on lane 0
  issues a buffered `/fixed` through `runAsync` on transport B; finally the unpinned caller calls
  `Async.close transportB`.
- **Then:** transport A's close returns `none` both times; the peer records `CLOSED` for the idle
  connection; the buffered call after close returns a typed `.failed` refusal with the bounded
  closing/closed detail (`the client is closed` or `the client is closing`) that does not
  interpolate `/fixed`, and the peer records no new `ACCEPT`/`REQUEST`; the trivial task on lane 0
  completes, proving the carrier was not stopped by close; transport B's on-lane close returns
  `some (.busy detail)` with non-empty detail; transport B's subsequent buffered `/fixed`
  succeeds with status `200` and body `hello`; transport B's final unpinned close returns `none`
  and the peer observes `CLOSED` for that accept.
- **Why:** closing is an unpinned operation that drains and releases idle connections, is
  idempotent, refuses later work without touching the network, and never stops the caller's
  carriers; closing from a lane that would have to make progress returns typed busy and leaves
  the client open.
- **Reachability:** `new surface` (see Base revision observation).
- **Mock shape:** two fresh scripted loopback `peer.c` processes serving `/fixed`, `CLOSED`, and
  structured `ACCEPT`/`REQUEST` records; carriers started and stopped by the scenario; no clock
  assertion.
- **Paths:** `tests/transport-leanin-async/AsyncContract.lean`,
  `tests/transport-leanin-async/AsyncContract.contract.md`,
  `tests/transport-leanin-async/peer.c`.
- **Focused command:** same as ASYNC1.

### ASYNC7 — stream handles are driven and closed only on their opening owner lane

- **Actor:** a task on worker 0 opening a stream and driving it, and a task on worker 1
  attempting `next` and `close` on the same handle.
- **Boundary:** `Blob.Transport.streaming`; `Blob.Stream AsyncM` `next`/`close`; owner-checked
  `StreamHandle.next?`/`cancel`; `peer.c` `/streamed` with stdin `NEXT`.
- **Given:** executor with two workers and carriers started; `Async` with HTTP/1.1 configuration;
  stream `/streamed` opened on lane 0 with status `200` head and first data `hello` already
  delivered.
- **When:** a task on lane 1 awaits `runAsync transport stream.next` and then
  `runAsync transport stream.close` on the handle opened on lane 0; the caller writes `NEXT`; the
  opening task on lane 0 then pulls the remaining pieces and closes the stream on lane 0.
- **Then:** the lane-1 `next` yields `.error (.failed detail)` whose detail is
  `the stream operation ran on a different worker lane than its owner`; the lane-1 `close` yields
  an effect-channel `.error (.failed detail)` with the same detail observed through
  `runAsync ... close` and does not close the handle; after `NEXT`, lane 0 delivers remaining data
  ` world`, the trailer field `X-Trailer=yes` after the data, and `none`; lane 0's `close`
  returns `.ok ()`; the peer records one `ACCEPT` with one `/streamed` `REQUEST` at ordinal `1`;
  the bytes and order are unchanged from the opening-lane drive.
- **Why:** a stream handle is bound to the worker lane that opened it, and operations from
  another lane are refused typed without disturbing the handle or its connection.
- **Reachability:** `new surface` (see Base revision observation).
- **Mock shape:** scripted loopback `peer.c` `/streamed`, stdin `NEXT`, structured
  `ACCEPT`/`REQUEST` records; no elapsed-time assertion.
- **Paths:** `tests/transport-leanin-async/AsyncContract.lean`,
  `tests/transport-leanin-async/AsyncContract.contract.md`,
  `tests/transport-leanin-async/peer.c`.
- **Focused command:** same as ASYNC1.

### ASYNC8 — Transport operations execute only on caller carrier threads; no sc-blob-owned runtime, carrier loop, background task/timer, or blocking bridge is started

- **Actor:** tasks placed on workers 0 and 1 of a caller-owned two-worker
  `LeanIn.Runtime.Executor`, and the unpinned caller that owns that executor's carriers, its peer,
  and a foreign-thread control.
- **Boundary:** public `Async.create`, `runAsync`, `Blob.Transport.buffered`/`streaming`,
  `Blob.Stream.next`/`close`, and `Async.close`; public `LeanIn.Runtime.startCarriersFrom`,
  `Carriers.tids`, `Carriers.anyFinished`, `Spawn.spawnOn`, `IO.getTID`, and
  `IO.asTask ... Task.Priority.dedicated` (foreign-thread control only); `peer.c` `/fixed` and
  `/streamed` routes. The observable is thread identity — caller carrier TIDs captured from
  `Carriers.tids` and the TID each transport step runs on — not a process thread count.
- **Given:** a caller-owned executor with two workers and carriers started by the caller with
  `LeanIn.Runtime.startCarriersFrom executor 0 2`; a fresh `peer.c` with `/fixed` and
  `/streamed`.
- **When:**
  1. **Caller-carrier control:** two trivial tasks placed with `Spawn.spawnOn` on worker 0 and
     worker 1 each report `IO.getTID`; after both tasks complete (so both carriers have started
     and recorded their ids), the caller captures `carrierTids ← Carriers.tids carriers` and
     reads `Carriers.anyFinished carriers`.
  2. **Foreign-thread control:** the unpinned caller runs one dedicated stock task
     `IO.asTask (IO.getTID) Task.Priority.dedicated`, joins it, obtains `controlTid`, and checks
     it against `carrierTids`.
  3. **Transport path:** `Async.create` on the executor with `protocol := .http1`; one task
     placed on worker 0 records `tidBefore = IO.getTID`, awaits buffered `/fixed` via `runAsync`
     and records `tidAfterBuffered`; it opens streaming `/streamed` and records `tidAfterOpen`;
     it reads the first data piece `hello` and records `tidAfterFirstNext`; the caller writes
     `NEXT` and releases the task's gate; the task drains the remainder to `none` and records
     `tidAfterDrain`, closes the stream on lane 0 via `runAsync transport stream.close` and
     records `tidAfterStreamClose`, and records its final owner lane; the caller then calls
     `Async.close` and reads the peer records.
- **Then:**
  - **Detector control:** `carrierTids` contains two distinct ids; the two trivial lane tasks
    observe two distinct TIDs, both in `carrierTids`; `Carriers.anyFinished carriers` is false;
    the dedicated foreign-thread `controlTid` is **not** in `carrierTids`, so the detector
    recognizes caller carrier threads and rejects a foreign thread.
  - **Transport path:** `tidBefore` is in `carrierTids`; `tidAfterBuffered`, `tidAfterOpen`,
    `tidAfterFirstNext`, `tidAfterDrain`, and `tidAfterStreamClose` all equal `tidBefore` and are
    in `carrierTids` (every buffered, streaming-open, next, drain, and stream-close step executed
    on the opening worker's caller carrier thread); the task starts and finishes on worker 0;
    buffered `/fixed` returns status `200` body `hello`; the streamed `/streamed` response has
    head status `200`, first piece `hello`, after `NEXT` remaining data ` world`, trailer field
    `X-Trailer: yes` after the data, and terminal `none`; the stream close returns `ok`; the peer
    records two `REQUEST` rows bound to `ACCEPT` rows for paths `/fixed` then `/streamed`; the
    `/fixed` request has ordinal `1`, and the `/streamed` request has ordinal `2` when it reuses
    the `/fixed` accept id and ordinal `1` otherwise; the task starts and finishes on worker 0.
  - **Runtime ownership:** after `Async.create`, operations, and `Async.close`,
    `Carriers.anyFinished carriers` is still false and `Carriers.tids carriers` is still
    `carrierTids`; a trivial task placed on worker 0 after `Async.close` completes and reports a
    TID in `carrierTids`; `Carriers.anyFinished carriers` is still false after that task.
  - **Structural inspection (focused non-BDD evidence):** in
    `packages/transport-leanin/BlobTransportLeanin/Async.lean`, public `Async` is backed by
    `private opaque asyncSpec` with no public eliminator, and a search finds no call or definition
    using `LeanIn.Runtime.run`/`runOn`/`startCarriers*`/`withCarrierLoop`/`Spawn.spawn*`/
    `Task.Async.spawn`/`IO.asTask`/`IO.sleep`/`Std.Sync.Condvar`/`runLaneIO`. This proves no
    background task/timer or sc-blob-owned carrier loop is created; the TID membership assertions
    prove no transport operation runs on a foreign thread.
- **Why:** the adapter must not start its own runtime, carrier loop, executor, background task,
  timer, or blocking bridge; a caller-lane task drives the transport over the caller's existing
  carriers, and every transport step stays on the caller's carrier thread.
- **Reachability:** `new surface` (see Base revision observation).
- **Mock shape:** scripted loopback `peer.c` `/fixed` and `/streamed` with stdin `NEXT`;
  `IO.asTask ... Task.Priority.dedicated` is used only by the caller as the foreign-thread
  control and never by the adapter; no elapsed-time assertion and no `/proc/self/status` count.
- **Paths:** `tests/transport-leanin-async/AsyncContract.lean`,
  `tests/transport-leanin-async/AsyncContract.contract.md`,
  `tests/transport-leanin-async/peer.c`.
- **Focused command:** same as ASYNC1.

### ASYNC9 — buffered bound and unsupported destination produce typed seam errors

- **Actor:** a task on a caller executor lane awaiting `runAsync` for buffered error paths.
- **Boundary:** `Blob.Transport.buffered` error mapping through `sessionFailureOf`/`clientErrorOf`;
  `Async.Config.maxBodyBytes`; `peer.c` `/large`; a request URL with non-http(s) scheme `ftp`.
- **Given:** executor with one worker and carriers started; `Async` with `maxBodyBytes := 1024`
  and `protocol := .http1`; peer `/large` (65536 bytes); one request with the `ftp` URL
  `{ scheme := "ftp", host := "127.0.0.1", port := some peer.port, path := "/fixed" }`.
- **When:** one task awaits buffered `/large` and then buffered GET to the `ftp` URL; the caller
  reads peer records.
- **Then:** buffered `/large` yields `.error (.protocol (.wire (.bodyTooLarge 1024)))` and no
  partial response; the `ftp` request yields `.error (.unsupported detail)` where detail is the
  bounded `the request URL has no canonical http or https origin` and contains neither
  `127.0.0.1`, `/fixed`, nor `ftp`; the peer records exactly one `REQUEST`, path `/large` at
  ordinal `1`, and no request for the `ftp` URL or `/fixed`.
- **Why:** the buffered body bound keeps the typed wire refusal and an unsupported destination
  maps to a bounded unsupported class without leaking request host or path, before any connection
  is opened for it.
- **Reachability:** `new surface` (see Base revision observation).
- **Mock shape:** scripted loopback `peer.c` `/large`, structured `ACCEPT`/`REQUEST` records; no
  clock assertion.
- **Paths:** `tests/transport-leanin-async/AsyncContract.lean`,
  `tests/transport-leanin-async/AsyncContract.contract.md`,
  `tests/transport-leanin-async/peer.c`.
- **Focused command:** same as ASYNC1.

### ASYNC10 — Blob and REST-style requests share one caller Executor across two lanes with no extra runtime

- **Actor:** a LeanIn program that owns one caller `LeanIn.Runtime.Executor` with two worker
  lanes and its carriers started once with `LeanIn.Runtime.startCarriersFrom executor 0 2`,
  imports `BlobTransportLeanin` and `TransportLeanin.Client`, runs tasks placed on the executor
  lanes with `LeanIn.Runtime.Spawn.spawnOn`, and whose unpinned driver thread owns the loopback
  peer, the gates, and a dedicated foreign-thread control.
- **Boundary:** public `Blob.Transport.Leanin.Async` surface (`Async.create`, `Async.Config`,
  `Async.workerCount`, `Async.maxConnections`, `Async.retainBody`, `Async.coalesceChunkSize`,
  `runAsync`, `Blob.Transport.buffered`, `Blob.Transport.streaming`, `Blob.Stream.next`,
  `Blob.Stream.close`, `Async.close`), public `TransportLeanin.Client.Client.new`/`Client.run`/
  `Client.close`, public caller-runtime seam (`Spawn.spawnOn`, `Carriers.tids`,
  `Carriers.anyFinished`, `Carriers.stop`/`join` at scenario end, `IO.getTID`, and one stock
  `IO.asTask ... Task.Priority.dedicated` foreign-thread control), and the scripted loopback
  HTTP/1.1 peer `peer.c` with its structured stdout records. No private field, client state,
  per-worker queue, lane queue, or bridge is named or observed.
- **Given:** a fresh caller executor with two workers and carriers started once with
  `startCarriersFrom executor 0 2`; a fresh `peer.c` HTTP/1.1 peer serving `/fixed`, `/streamed`,
  and `/rest`; one `Async` transport created over that executor with `Async.Config`
  `{ protocol := .http1, maxConnections := 1, retainBody := false, coalesceChunkSize := none }`
  and live `TransportLeanin.Controls`; one `TransportLeanin.Client.Client` created over the
  **same** executor with `TransportLeanin.Client.Config`
  `{ connection := { protocol := .http1 }, retry := { maxAttempts := 1 }, redirectLimits :=
  { maxRedirects := 0 } }` and live controls; two trivial lane control tasks on workers 0 and 1
  report `IO.getTID`, `carrierTids ← Carriers.tids carriers` holds two distinct ids that contain
  both reported TIDs and are distinct from each other, and `Carriers.anyFinished carriers = false`;
  the unpinned driver runs one dedicated stock task `IO.asTask (IO.getTID) Task.Priority.dedicated`
  whose `controlTid` is not in `carrierTids`; the driver creates both handles while the carriers
  run.
- **When:**
  1. **Lane 0 Blob task:** a task placed on worker 0 records its start lane and `tidBefore`, awaits
     `runAsync transport (Blob.Transport.buffered (GET /fixed))` and records
     `tidAfterBuffered`, status, and body; awaits
     `runAsync transport (Blob.Transport.streaming (GET /streamed))` and records `tidAfterOpen`
     and the stream head status; pulls the first `next` piece and records `tidAfterFirstNext`;
     reports the partial result through the first-ready join and waits on the driver's gate join;
     after the gate resolves, drains the remaining pieces to `none` and records `tidAfterDrain`
     and the piece/trailer sequence; closes the stream on lane 0 with
     `runAsync transport stream.close` and records `tidAfterStreamClose` and the close outcome;
     records its end lane.
  2. **Driver waits** for the lane 0 first-ready join, so `/fixed` and the `/streamed` head plus
     the first piece `hello` have been observed and lane 0 is parked at the gate while the peer
     still withholds the rest of `/streamed` until `NEXT`.
  3. **Lane 1 REST task:** a task placed on worker 1 after first-ready records its start lane and
     `tidBeforeRest`, builds a `POST http://127.0.0.1:<peer.port>/rest` request with header
     `Content-Type: application/json` (via public `Request.withHeader?`/`Header.of?`) and body
     `{"id":1}`, awaits `TransportLeanin.Client.Client.run restClient request` directly on lane 1,
     and records `tidAfterRest`, the outcome, response status, parsed `Content-Type` header,
     response body, and end lane.
  4. **Driver awaits** the lane 1 REST task result, so the peer has emitted the `/rest` `REQUEST`
     and `REST` rows and replied `201`; then writes `NEXT` to the peer's stdin, resolves the
     lane 0 gate on worker 0, and awaits the lane 0 task result.
  5. **Driver closes both handles unpinned** while the carriers still run: `Async.close transport`
     and then `TransportLeanin.Client.Client.close restClient`.
  6. **Post-close lane 0 task:** the driver places one trivial `IO.getTID` task on worker 0 and
     awaits it, stops and joins the carriers only at scenario end, and drains the peer events.
- **Then:**
  - **Creation/sharing:** `Async.create` returns `.ok`; `Async.workerCount transport = 2`,
    `Async.maxConnections transport = 1`, `Async.retainBody transport = false`, and
    `Async.coalesceChunkSize transport = none`; `Client.new` returns `.ok`; both are created over
    the one caller executor variable with no second executor or `startCarriersFrom` call.
  - **Detector control:** `carrierTids` holds two distinct ids; the worker 0 and worker 1 control
    task TIDs are distinct and each is in `carrierTids`; the dedicated foreign `controlTid` is
    not in `carrierTids`; `Carriers.anyFinished carriers = false` at the control point.
  - **Blob lane 0 results:** buffered `/fixed` returns `.ok` with status `200` and body byte-equal
    to `hello`; the `/streamed` stream opens with head status `200` before any body pull; the
    first `next` is `.data` whose bytes equal `hello`; after `NEXT` the remaining data pieces
    concatenate to ` world`, exactly one trailer section follows the data and carries the field
    `X-Trailer=yes`, the stream terminates with `none`, and stream close returns `.ok ()`.
  - **REST lane 1 results:** `Client.run` returns `.ok` with status `201`; the parsed response
    header `Content-Type` (via `Response.header? "Content-Type"`) equals `application/json`; the
    parsed response body is valid JSON (via `Json.parse`) binding object field `id` to the number
    `1` and field `ok` to the boolean `true`.
  - **Peer record relations:** exactly one `REQUEST` row exists for each of `/fixed`, `/streamed`,
    and `/rest`, and every `REQUEST` row's accept id binds an existing `ACCEPT` row. The lane 0
    `/fixed` and `/streamed` requests bind by accept id: if they share an accept id, `/fixed` has
    ordinal `1` and `/streamed` has ordinal `2`; if they have distinct accept ids, each has
    ordinal `1`. The `/rest` `REQUEST` row binds to exactly one `REST` row with equal accept id
    and equal ordinal; that `REST` row's method is `POST` and its body equals the exact request
    body `{"id":1}` sent by lane 1. The `/rest` accept id is distinct from the accept ids of both
    lane 0 async-client requests, and the `/rest` request has ordinal `1` on its distinct new
    connection. No extra `REQUEST` or `REST` row exists.
  - **Carrier thread identity:** lane 0's `tidBefore`, `tidAfterBuffered`, `tidAfterOpen`,
    `tidAfterFirstNext`, `tidAfterDrain`, and `tidAfterStreamClose` all equal the worker 0 control
    TID and are each in `carrierTids`; lane 1's `tidBeforeRest` and `tidAfterRest` equal the
    worker 1 control TID and are in `carrierTids`; the lane 0 task starts and finishes on worker 0
    and the lane 1 task starts and finishes on worker 1, so every Blob buffered, streaming,
    next, drain, and close step and the REST `Client.run` step execute on the caller's carrier
    thread for that lane.
  - **No extra runtime / carrier state:** `Carriers.tids carriers` equals `carrierTids` and
    `Carriers.anyFinished carriers = false` after creating both handles, after both lane
    operations complete, after each unpinned close (`Async.close` and `Client.close`), and after
    the post-close trivial lane task. `Async.close` returns `none` and `Client.close` returns
    `none`, both called from the unpinned driver; neither stops a carrier. The post-close trivial
    task on worker 0 completes and its TID is in `carrierTids`.
- **Why:** prove that one caller Executor with N lanes and carriers runs both the async
  client-backed `Blob.Transport` operations (buffered and streaming on lane 0) and a REST-style
  request through `TransportLeanin.Client` (on lane 1) together on the same runtime, with every
  transport step on a caller carrier thread, carrier identity and running state unchanged, a
  foreign-thread control rejected, and both handles closed unpinned without stopping carriers —
  so no sc-blob-owned runtime, carrier loop, executor, background task/timer, or blocking bridge
  is started.
- **Mock shape:** the existing scripted loopback `peer.c` (HTTP/1.1 only, bound only to
  `127.0.0.1` on an ephemeral port, poll-driven, no sleeps, no clock assertion), extended with one
  route `POST /rest` that parses the method and path from the request head, performs a
  case-insensitive `Content-Length` lookup, preserves body bytes arriving after the head, reads the
  declared body bounded by `HEAD_CAP` (closing that connection on a malformed or oversized body),
  emits one `REST <acceptId> <ordinal> <method> <body>` row once the body is complete while still
  emitting the head `REQUEST` row with the same accept id and ordinal, replies `201 Created`,
  `Content-Type: application/json`, `Content-Length: 18`, `Connection: keep-alive` with body
  `{"id":1,"ok":true}`, and keeps the connection alive; existing routes `/fixed`, `/large`,
  `/streamed`, `/abandon`, `/hold-a`, `/hold-b`, control lines `NEXT`/`RELEASE`, and event
  formats `ACCEPT`/`REQUEST`/`RELEASED`/`CLOSED` are unchanged. `PeerEvent`/`parseEvent` parse the
  new `REST` row structurally; no h2c peer is started or used.
- **Paths:** `tests/transport-leanin-async/AsyncContract.lean`,
  `tests/transport-leanin-async/AsyncContract.contract.md`,
  `tests/transport-leanin-async/peer.c`.
- **Focused command:**
```bash
flock /tmp/maren-heavy-build.lock nix develop path:$PWD -c tests/transport-leanin-async/run.sh
```

## Structural inspection (focused non-BDD evidence)

At `packages/transport-leanin/BlobTransportLeanin/Async.lean`, the public `Async` type is the
projection of `private opaque asyncSpec`:

- `packages/transport-leanin/BlobTransportLeanin/Async.lean:116` — `private opaque asyncSpec : AsyncSpec := asyncSpecImpl`
- `packages/transport-leanin/BlobTransportLeanin/Async.lean:120` — `def Async : Type := asyncSpec.ty`
- `packages/transport-leanin/BlobTransportLeanin/Async.lean:122` — `private def mkAsync`
- `packages/transport-leanin/BlobTransportLeanin/Async.lean:125` — `private def asyncImpl`

A search across the file finds no call to a runtime, carrier loop, spawn, task creation, sleep,
condition variable, or blocking bridge:

```
$ grep -n -E 'LeanIn\.Runtime\.run|LeanIn\.Runtime\.runOn|startCarriers|withCarrierLoop|Spawn\.spawn|Task\.Async\.spawn|IO\.asTask|IO\.sleep|Std\.Sync\.Condvar|runLaneIO' packages/transport-leanin/BlobTransportLeanin/Async.lean
exit 1
```

This structural inspection is supported by ASYNC8's carrier-TID control and transport-path rows.

## Worktree observation

On the worktree at base revision `97ebbb2f5b8ce168a3804d681e7afeed14f3b9f3` with the async
transport implementation and this contract present, the focused command passes every check:

```
$ /run/current-system/sw/bin/flock /tmp/maren-heavy-build.lock nix develop path:$PWD -c tests/transport-leanin-async/run.sh
...
PASS ASYNC9 no request path is /fixed
215 checks passed
exit 0
```

No `FAIL` line and no Lean error were emitted. The `PASS` rows cover ASYNC1 (`24`),
ASYNC2 (`18`), ASYNC3 (`28`), ASYNC4 (`19`), ASYNC5 (`37`), ASYNC6 (`23`), ASYNC7 (`17`),
ASYNC8 (`42`), and ASYNC9 (`7`) assertions, `215` checks in total.
