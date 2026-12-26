# Pooled LeanIn transport loopback contracts

These contracts state what a downstream LeanIn caller observes at the public boundary of the
pooled HTTP/1.1 transport. The caller imports `BlobTransportLeanin` (and the public
`TransportLeanin.Client` types for a shared `OriginPool`), builds one `Pooled` per scenario with
`Blob.Transport.Leanin.Pooled.create executor config controls`, and drives
`Blob.Transport.streaming` and `Blob.Transport.buffered` in
`Blob.Transport.Leanin.PooledM` through `Blob.Transport.Leanin.runPooled` on the unpinned caller.

`Pooled.create` takes a `Pooled.Config` (protocol preference defaulting to HTTP/1.1, wire and TLS
settings, `maxBodyBytes`, `maxConnections`, `pendingLimit`, `drainDeadlineMs`, and an optional
caller-owned shared `OriginPool`) and returns `Except TransportLeanin.Client.Error Pooled`. The
caller owns an executor and starts carriers for every worker
(`LeanIn.Runtime.startCarriersFrom executor 0 (LeanIn.Sched.Executor.workerCount executor)`); the
pooled transport opens no carrier loop, timer, or background task. Every scenario creates a fresh
executor and a fresh scripted loopback peer, closes its pool with `Pooled.close` while the carriers
still run, and then stops and joins the carriers. `PooledM` operations and `Pooled.close` are
issued from the unpinned test thread.

Each scenario runs against a fresh scripted loopback peer (`peer.c`) bound only to `127.0.0.1` on
an ephemeral port. The peer serves keep-alive HTTP/1.1 connections and reports structured event
records on standard output — `ACCEPT <acceptId>`, `REQUEST <acceptId> <ordinal> <path>`, and
`CLOSED <acceptId>` — and releases the remainder of `/streamed` only after a `NEXT` line on its
standard input. `/large` serves a deterministic 65536-byte chunked body in 64 chunks of 1024
bytes, with byte `i` equal to `i mod 251`; the connection stays reusable after a completed read,
and an early client teardown closes only that connection while the peer keeps serving. The
consumer binds accept ids, request ordinals, paths, response values, and piece ordering by parsing
these records rather than matching tokens in concatenated text. The peer's records are the mock;
no model, clock, or public network is involved, and no assertion depends on elapsed time.

The check (`PooledContract.lean`, built and executed by `run.sh`) prints one `PASS` or `FAIL` line
per assertion and exits nonzero on any mismatch; a case that silently skips is a defect.

## Base revision observation

Observed at base revision `130e5a08497b0a663b7fd21a51483fa2cdf81403`.

The base tree has an **old pooled route**, not an absent one: `packages/transport-leanin/BlobTransportLeanin/Pooled.lean`
carries the old `Pooled.create (poolConfig : Http.Session.Pool.Config) (config : TransportLeanin.Config)
(executor) (lp : CarrierLoop) (controls) : IO Pooled` over `TransportLeanin.pooledPool` at lines
76–83, `Pooled.createShared` over `sharedPooledPool` at lines 89–96, and `Pooled.sweep`
forwarding `Http.Session.Pool.sweep` at lines 98–100. Base
`tests/transport-leanin-pooled/PooledContract.lean` carried old-API POOL1–POOL3 at lines 337, 369,
and 443, and the old-API suite passed at this base revision: `35 checks passed`, exit status 0.

The public surface this contract calls is absent at the base revision under any name:
`Pooled.Config` (including the `pool` option), `Pooled.close`, `Pooled.workerCount`, and
`Pooled.maxConnections`. The old `Pooled` exposes only `sweep` (whole-pool idle-expiry pass) and
the pinned `Http.Session.Pool` public surface has no close operation. The current scenario code
calls these names, so compiling it against base fails on the unknown constants:

```
error: PooledContract.lean:300:14: Unknown constant `Blob.Transport.Leanin.Pooled.Config`
error: PooledContract.lean:301:24: Application type mismatch: The argument
error: PooledContract.lean:302:4: Invalid dotted identifier notation: The expected type of `.error` could not be determined
error: PooledContract.lean:308:10: Unknown constant `Blob.Transport.Leanin.Pooled.close`
error: PooledContract.lean:315:14: Unknown constant `Blob.Transport.Leanin.Pooled.Config`
error: PooledContract.lean:564:53: Unknown constant `Blob.Transport.Leanin.Pooled.workerCount`
error: PooledContract.lean:565:56: Unknown constant `Blob.Transport.Leanin.Pooled.maxConnections`
error: PooledContract.lean:707:18: Unknown constant `Blob.Transport.Leanin.Pooled.close`
error: PooledContract.lean:712:18: Unknown constant `Blob.Transport.Leanin.Pooled.close`
error: PooledContract.lean:746:32: Unknown constant `Blob.Transport.Leanin.Pooled.close`
```

That compile failure confirms the new API names are absent at base; it is a compile failure,
not a runtime assertion failure.

The new `Pooled.close` boundary was searched at base revision
`130e5a08497b0a663b7fd21a51483fa2cdf81403` with three `git grep` commands.

Search for the new names on `packages/transport-leanin/BlobTransportLeanin/Pooled.lean` (exit
status 1, no output):

```
$ git grep -n -E 'Pooled\.close|def close|def workerCount|def maxConnections|structure Config' 130e5a08497b0a663b7fd21a51483fa2cdf81403 -- packages/transport-leanin/BlobTransportLeanin/Pooled.lean
exit 1
```

The same search on the same path for existing definitions (exit status 0):

```
$ git grep -n -E 'Pooled\.sweep|def sweep|def create' 130e5a08497b0a663b7fd21a51483fa2cdf81403 -- packages/transport-leanin/BlobTransportLeanin/Pooled.lean
130e5a08497b0a663b7fd21a51483fa2cdf81403:packages/transport-leanin/BlobTransportLeanin/Pooled.lean:12:  and the loop), and runs the effect with `runPooled`. `Pooled.sweep` forwards the pool's
130e5a08497b0a663b7fd21a51483fa2cdf81403:packages/transport-leanin/BlobTransportLeanin/Pooled.lean:76:def create {cap : Nat}
130e5a08497b0a663b7fd21a51483fa2cdf81403:packages/transport-leanin/BlobTransportLeanin/Pooled.lean:89:def createShared {cap : Nat}
130e5a08497b0a663b7fd21a51483fa2cdf81403:packages/transport-leanin/BlobTransportLeanin/Pooled.lean:99:def sweep (pooled : Pooled) : IO Unit :=
exit 0
```

Search across the base Lean sources for any close, shutdown, or dispose exposure under another
name (exit status 0):

```
$ git grep -n -E '(Pooled|pooled)[^ ]*[.]?(close|shutdown|dispose)|def (close|shutdown|dispose)' 130e5a08497b0a663b7fd21a51483fa2cdf81403 -- 'packages/transport-leanin/**/*.lean' 'packages/transport-leanin/*.lean' 'tests/transport-leanin-pooled/*.lean'
130e5a08497b0a663b7fd21a51483fa2cdf81403:packages/transport-leanin/BlobTransportLeanin.lean:100:private def closeExchange (exchange : TransportLeanin.Exchange) : EA Unit := do
exit 0
```

The only match is the private `closeExchange` helper for one-shot `LeaninM` exchanges, not a
pooled close/shutdown/dispose operation; the old pooled lifecycle operation is the idle-expiry
sweep above. No pooled close boundary exists at base under any name.

Base observations per scenario:

- POOL1–POOL3 are streaming, close-on-abandon, and carrier-reuse outcomes already supplied by
  the old route and old POOL1–POOL3; the old-API suite passed at base (35 checks, exit 0). The
  current scenario code calls `Pooled.Config`, `Pooled.workerCount`, `Pooled.maxConnections`,
  and `Pooled.close`, absent at base, and calls `Pooled.create` with the new configuration type,
  so compiling it against base fails on unknown constants and a type mismatch; no runtime
  assertion is reached. Each is `prerequisite-blocked`.
- POOL4, POOL5, and POOL7 are changed behaviour at the existing pooled boundary. An isolated
  base-revision check over the old public API observed the old behaviour failing its own
  assertion in each case, described under each scenario below.
- POOL6 and POOL10 are bound-decoupled streaming and typed over-bound refusal outcomes supplied
  by the old route; an isolated base-revision check over the old API observed the old route
  passing (`7 checks passed` and `4 checks passed`, exit 0), while the current scenario code
  fails to compile at base because the new API is absent. Each is `prerequisite-blocked`.
- POOL8 and POOL9 are `new surface`: at base `Pooled.close` is absent under any name as shown
  above, and the own-lane busy refusal belongs to that absent close lifecycle; the close
  lifecycle is a new public surface rather than a change to an existing boundary.

## Scenarios

### POOL1 — pooled streaming exchange delivers head, incremental non-retaining data, trailers, end

- **Actor:** a downstream LeanIn caller importing `BlobTransportLeanin`, building one `Pooled`
  over a one-worker started-carrier executor with default `Pooled.Config`, and calling
  `Blob.Transport.streaming` in `PooledM`.
- **Boundary:** public `Pooled.create`/`Pooled.Config`, `Blob.Transport.streaming`,
  `Blob.Stream.next`, on the loopback HTTP/1.1 peer.
- **Given:** one fresh scripted peer and a GET request for `/streamed`, whose response is a `200`
  chunked body with first chunk `hello`, gated remainder, trailer `X-Trailer: yes`, and end.
- **When:** the caller opens the stream, pulls the first `next`, writes `NEXT` to the peer's
  standard input only after that first piece is observed, then pulls until `next` returns `none`.
- **Then:** the returned head status is `200` before any body piece is pulled; the first `next`
  yields a `.data` piece whose bytes are exactly `hello` while the peer is still gated on `NEXT`;
  after `NEXT`, the remaining `.data` pieces concatenate to exactly ` world` (the full body
  concatenation is exactly `hello world`), a `.trailers` piece carries the exact field list
  `[X-Trailer=yes]` after the remaining data, and the next `next` returns `none`. The peer records
  one `ACCEPT` and one `REQUEST` bound to it with ordinal `1` and path `/streamed`.
- **Why:** a downstream reader observes a response head first and each body and trailer increment
  in wire order without a whole-body buffer.
- **Reachability:** `prerequisite-blocked`. Base observation: the old route exists at
  `Pooled.lean:76-83` and base POOL1 at `PooledContract.lean:337` exercises the same outcome; the
  old-API suite passed at base (35 checks, exit 0). The current scenario code calls `Pooled.Config`
  and `Pooled.close`, absent at base, and calls `Pooled.create` with the new configuration type,
  so compiling it against base fails on unknown constants and a type mismatch; no runtime
  assertion is reached. The current check preserves the outcome the old route supplies at base.
- **Mock shape:** the scripted loopback `peer.c`; `NEXT` on its stdin gates the second chunk, and
  it emits structured `ACCEPT`/`REQUEST` records; no model, clock, or public network.
- **Paths:** `tests/transport-leanin-pooled/PooledContract.lean`,
  `tests/transport-leanin-pooled/PooledContract.contract.md`.
- **Focused command:**
```bash
nix develop path:$PWD -c tests/transport-leanin-pooled/run.sh
```

### POOL2 — close-on-abandon closes the carrier and never reuses it

- **Actor:** the same downstream LeanIn caller and pool.
- **Boundary:** public `Blob.Stream.close` on a partially read pooled stream and a later public
  `Blob.Transport.buffered` exchange through the same pool.
- **Given:** one fresh scripted peer serving `/abandon` (chunked `200`, first chunk `hello`,
  then waits for client teardown) and `/fixed` (`200`, `Content-Length: 5`, body `hello`,
  keep-alive).
- **When:** the caller opens a stream for `/abandon`, reads the first data piece, calls
  `stream.close`, waits for the peer to report `CLOSED` for that accept, and then performs one
  buffered exchange for `/fixed` through the same pool.
- **Then:** the peer reports `CLOSED <acceptId>` for the abandoned connection before the later
  exchange; the later buffered `/fixed` exchange succeeds with status `200` and body `hello` and
  is recorded on an accept id distinct from the abandoned accept; no `REQUEST` record for a second
  request is bound to the abandoned accept id. The assertion binds the parsed accept/request/closed
  records (accept ids and paths bound to their request records), not token presence.
- **Why:** abandoning a partially read stream releases its carrier instead of returning it for
  reuse.
- **Reachability:** `prerequisite-blocked`. Base observation: the old `Pooled.create` route
  exists and base POOL2 at `PooledContract.lean:369` exercises close-on-abandon; the old-API suite
  passed at base (35 checks, exit 0). The current scenario code calls `Pooled.Config` and
  `Pooled.close`, absent at base, and calls `Pooled.create` with the new configuration type, so
  compiling it against base fails on unknown constants and a type mismatch; no runtime assertion
  is reached. The current check preserves the outcome the old route supplies at base.
- **Mock shape:** the same scripted loopback peer; `/abandon` emits the first chunk and reports
  `CLOSED` when it observes client teardown; `/fixed` serves keep-alive; no model, clock, or
  public network.
- **Paths:** same suite files.
- **Focused command:** same as POOL1.

### POOL3 — completed streamed exchange returns its carrier for reuse on the same worker lane

- **Actor:** the same downstream LeanIn caller and pool with a one-worker executor.
- **Boundary:** public `Blob.Transport.streaming` drained to `none`, then public
  `Blob.Transport.buffered` through the same pool.
- **Given:** one fresh scripted peer serving `/streamed` (chunked `200`, released by `NEXT`) and
  `/fixed` (keep-alive) on one connection, over a one-worker executor.
- **When:** the caller drives `/streamed` to `none` (writing `NEXT` after the first piece), then
  performs one buffered `/fixed` exchange through the same pool.
- **Then:** the streamed exchange drains to `none`; the buffered exchange returns status `200` and
  body `hello`; the peer records exactly one `ACCEPT` and two `REQUEST` records both bound to that
  same accept id, with ordinals `1` and `2` and paths `/streamed` then `/fixed`; a second accept
  record fails the case. The one-worker executor is required because the pooled route
  round-robins across workers and carrier reuse is per worker lane.
- **Why:** a completed stream returns its carrier to its pool rather than opening a new connection
  for the next exchange.
- **Reachability:** `prerequisite-blocked`. Base observation: the old route
  `Pooled.sweep`/`sendStream` and base POOL3 at `PooledContract.lean:443` exercise reuse; the
  old-API suite passed at base (35 checks, exit 0). The current scenario code calls
  `Pooled.Config` and `Pooled.close`, absent at base, and calls `Pooled.create` with the new
  configuration type, so compiling it against base fails on unknown constants and a type
  mismatch; no runtime assertion is reached. The current check preserves the outcome the old
  route supplies at base.
- **Mock shape:** the same scripted loopback peer; `/fixed` keeps the connection alive and serves
  the second request on the same TCP connection; no model, clock, or public network.
- **Paths:** same suite files.
- **Focused command:** same as POOL1.

### POOL4 — multi-worker lane routing spreads operations across executor workers

- **Actor:** a downstream LeanIn caller with a two-worker executor (`Executor.new 256 2`),
  carriers started for both workers, and one `Pooled` built with default `Pooled.Config`
  (`protocol := .http1`, `maxConnections := 1`) over that executor.
- **Boundary:** public `Pooled.create`/`Pooled.Config`, `Pooled.workerCount`,
  `Pooled.maxConnections`, and public `Blob.Transport.buffered` in `PooledM`; parsed peer records.
- **Given:** one fresh scripted peer serving keep-alive `/fixed`, and a two-worker pool.
- **When:** the caller issues two sequential buffered GET `/fixed` requests through the same
  `Pooled` from the unpinned thread.
- **Then:** `Pooled.workerCount == 2` and `Pooled.maxConnections == 1`; both responses are `200`
  with body `hello`; the peer records two observed `ACCEPT` records, each with a `REQUEST` bound
  to it at ordinal `1` and path `/fixed`, and the second accept id is distinct from the first.
  Two distinct accepts with one request each show the operations spread across both worker lanes
  instead of worker-0 pinning.
- **Why:** pooled operations spread over the executor's worker lanes rather than pinning every
  exchange to worker 0.
- **Reachability:** `red`. Base observation: an isolated base-revision check over the old API used
  a two-worker executor, `withCarrierLoop`, old `Pooled.create` with
  `{ maxIdlePerOrigin := 1, now := pure 0 }`, and two sequential buffered GET `/fixed`. The old
  route pinned worker 0 and reused one idle carrier, observing one accept with two requests
  (ordinal 1 and ordinal 2, both `/fixed`). The isolated check exited 1 with its own assertion:
  `FAIL POOL4 second accept: expected ACCEPT, got REQUEST 1 2 /fixed`. The observed one accept
  with two requests fails the expectation of two distinct accepts with one request each.
- **Mock shape:** the scripted loopback `peer.c` `/fixed` keep-alive; no model, clock, or public
  network.
- **Paths:** `tests/transport-leanin-pooled/PooledContract.lean`,
  `tests/transport-leanin-pooled/PooledContract.contract.md`.
- **Focused command:** same as POOL1.

### POOL5 — shared OriginPool reuses one connection across pooled clients on the same worker lane

- **Actor:** a downstream LeanIn caller with a two-worker executor and started carriers, one
  caller-owned `OriginPool.new executor controls`, and two `Pooled` values created with
  `Pooled.Config{ pool := some originPool }` over the same executor and controls.
- **Boundary:** public `Pooled.Config.pool`, `OriginPool.new`/`OriginPool.close`,
  `Pooled.create`/`Pooled.close`, and public `Blob.Transport.buffered` in `PooledM`; parsed peer
  accept and request records.
- **Given:** one fresh scripted peer serving keep-alive `/fixed`, one shared `OriginPool`, and two
  pools configured with it over a two-worker executor.
- **When:** each `Pooled` issues one buffered GET `/fixed` from the unpinned thread; both pools
  close, then `OriginPool.close`, then carriers stop and join.
- **Then:** both responses are `200` with body `hello`; the peer records exactly one `ACCEPT` with
  two `REQUEST` records bound to that accept, ordinals `1` and `2`, both path `/fixed`; no second
  accept. Both round-robin counters start at worker 0, so the shared connection is the worker-0
  origin-pool entry.
- **Why:** two pooled clients configured with one caller-owned origin pool share a connection on
  the same worker lane.
- **Reachability:** `red`. Base observation: an isolated base-revision check over the old API
  used a two-worker executor, `withCarrierLoop`, and two old `Pooled.createShared` pools (each
  constructs its own `Http.Session.Pool`, with no cross-`Pooled` `OriginPool`), issuing one
  buffered `/fixed` through each. The old behaviour opened two separate accepts, each with one
  request (ordinal 1, `/fixed`). The isolated check exited 1 with its own assertion:
  `FAIL POOL5 second request: expected REQUEST, got ACCEPT 2 0`. The old `createShared` exists by
  name but does not provide cross-`Pooled` connection sharing; the explicit `OriginPool` option
  and shared reuse change behaviour at the existing pooled boundary.
- **Mock shape:** the scripted loopback `peer.c` `/fixed` keep-alive; no model, clock, or public
  network.
- **Paths:** `tests/transport-leanin-pooled/PooledContract.lean`,
  `tests/transport-leanin-pooled/PooledContract.contract.md`.
- **Focused command:** same as POOL1.

### POOL6 — non-retaining large-body stream delivered under a small buffered body bound

- **Actor:** a downstream LeanIn caller with a one-worker started-carrier executor and
  `Pooled.Config{ maxBodyBytes := 1024 }` (default `.http1`).
- **Boundary:** public `Blob.Transport.streaming`/`Blob.Stream.next` on `PooledM` and parsed peer
  request record.
- **Given:** one fresh scripted peer whose `/large` route returns chunked `200` with a
  deterministic 65536-byte body in 64 chunks of 1024 bytes (byte `i` equal to `i mod 251`), and a
  pool whose buffered body bound is 1024 bytes.
- **When:** the caller opens streaming `/large` and drains `next` until `none`.
- **Then:** the head status is `200`; the drain yields multiple non-empty `.data` pieces whose
  concatenation is byte-equal to the expected 65536 bytes and no `.bodyTooLarge` refusal occurs
  (streaming is not capped by the buffered `maxBodyBytes`); the peer records a `REQUEST` ordinal
  `1` path `/large` bound to the accept. No memory retention is asserted here; the non-retaining
  substrate guarantee is adopted from the pinned `TransportLeanin.Client` stream contracts.
- **Why:** streaming a body larger than the buffered bound delivers the whole body incrementally
  instead of being refused as over-limit.
- **Reachability:** `prerequisite-blocked`. Base observation: the old `sendStream` route at base
  `Pooled.lean:121-131` is unbounded. An isolated base-revision check over the old API using old
  `Pooled.create` with `limits.maxBodyBytes := 1024` streamed `/large` to completion:
  `7 checks passed`, exit 0 (multiple non-empty pieces, concatenation 65536 bytes byte-equal to
  the expected body; the old route additionally surfaced an empty trailer section for the
  no-trailer response, which carries no data and is ignored by both the old-route check and the
  current check). The current scenario code calls `Pooled.Config` and `Pooled.close`, absent at
  base, and calls `Pooled.create` with the new configuration type, so compiling it against base
  fails on unknown constants and a type mismatch; no runtime assertion is reached. The current
  check preserves the outcome the old route supplies at base.
- **Mock shape:** `peer.c` `/large` deterministic chunked body (65536 bytes, multiple chunks,
  keep-alive after completed read, safe early client teardown) preserving `/streamed`, `/fixed`,
  `/abandon`, `NEXT` gating, and the structured record format; no model, clock, or public network.
- **Paths:** `tests/transport-leanin-pooled/PooledContract.lean`,
  `tests/transport-leanin-pooled/PooledContract.contract.md`,
  `tests/transport-leanin-pooled/peer.c`.
- **Focused command:** same as POOL1.

### POOL7 — explicit HTTP/2 non-retaining streaming attempts h2c, with HTTP/1.1 control

- **Actor:** a downstream LeanIn caller with a one-worker started-carrier executor, a `Pooled`
  configured `Pooled.Config{ protocol := .http2 }` (default `retainBody := false`), and an HTTP/1.1
  control `Pooled` with default `.http1`, against the same fresh scripted loopback peer.
- **Boundary:** public `Pooled.Config.protocol`, `Blob.Transport.streaming` in `PooledM`, parsed
  peer `ACCEPT`/`REQUEST`/`CLOSED` records (bound by accept id, ordinal, and path), and the
  `.http1` control buffered exchange.
- **Given:** one fresh scripted peer serving `/fixed` keep-alive and `/streamed`, the `.http2`
  pool and the `.http1` control pool over the same executor and controls.
- **When:** the caller issues a streaming GET `/streamed` through the `.http2` pool, then a
  buffered GET `/fixed` through the `.http1` control pool.
- **Then:** the `.http2` streaming call returns a typed failure in the `.failed` class — on the
  HTTP/1.1-only loopback peer, the observed value is
  `TransportError.failed "the connection was lost while carrying the request"` — and does **not**
  return the retired pre-request `.unsupported` refusal with detail `non-retaining streaming is
  not supported by the selected protocol`; the peer's first observed event sequence for the h2
  attempt is `ACCEPT` with accept id `1`, then `REQUEST` with the same accept id `1`, ordinal `1`,
  and parsed path `*` (the peer's HTTP/1 head reader parses the h2c prior-knowledge preface
  `PRI * HTTP/2.0`); the h2 attempt closes that accept (`CLOSED` for accept id `1`) before the
  control exchange; the `.http1` control buffered GET `/fixed` returns status `200` with body
  `hello` and the peer records `ACCEPT` for accept id `2` then `REQUEST` with that same accept id
  `2`, ordinal `1`, and path `/fixed`; no accept ever records path `/streamed`; both pools close
  before carriers stop and join. The assertion binds the result class (`.error` with `.failed`)
  and each peer access id/ordinal/path to its typed record rather than matching tokens in
  concatenated output.
- **Why:** with the non-retaining HTTP/2 streaming refusal removed, an explicit `.http2`
  preference carries a non-retaining stream to the h2c transport attempt instead of being refused
  before any connection, while the default HTTP/1.1 control keeps working on the same peer.
- **Reachability:** `red` at `253f60b263b577b33ca3b541f73bec3eed98014f`.
- **Base observation:** at the base revision v0.28.0 returns the old pre-request
  `.unsupported "non-retaining streaming is not supported by the selected protocol"` without
  opening a connection; the base peer's first accept/request is the `.http1` control's `ACCEPT 1`
  then `REQUEST 1 1 /fixed`, with no `*` path and accept id `1` not `2` for the control. The
  revised scenario's own result-class assertion and peer-record assertions therefore fail; this is
  changed behavior at an existing boundary, not `new surface`, not `boundary-hang`, and not
  vacuous.
- **Expected failure at base:** the revised check reports the `.http2` streaming result assertion
  as failing (expected `.failed`, got `.unsupported` with the old detail), and its peer-event
  assertions fail because the first request path is `/fixed` rather than `*` and the control is
  accept id `1` rather than `2`; the remaining POOL1–POOL6 and POOL8–POOL10 rows stay unchanged.
- **Mock shape:** the existing scripted loopback `peer.c` `/streamed` and `/fixed` fixture; no H2
  peer is added and no model, clock, or public network is involved. The h2c *served* behavior is
  covered by the PL5/PL6 benchmark h2c lane; this pooled loopback scenario covers the removal of
  the pre-request refusal and the observable h2c connection attempt on an HTTP/1.1-only peer.
- **Paths:** `tests/transport-leanin-pooled/PooledContract.lean`,
  `tests/transport-leanin-pooled/PooledContract.contract.md`; fixture
  `tests/transport-leanin-pooled/peer.c` unchanged.
- **Focused command:** same as POOL1.

### POOL8 — Pooled.close is idempotent, closes the carrier, and refuses later operations

- **Actor:** a downstream LeanIn caller with a one-worker started-carrier executor and default
  `Pooled`.
- **Boundary:** public `Pooled.close`, `Blob.Transport.buffered` in `PooledM`, and parsed peer
  `ACCEPT`/`REQUEST`/`CLOSED` records.
- **Given:** one fresh scripted peer serving keep-alive `/fixed`, and an open pool whose first
  buffered `/fixed` exchange succeeded `200` with body `hello`.
- **When:** the caller calls `Pooled.close` twice on the unpinned thread, then issues a subsequent
  buffered GET `/fixed` through the same closed `Pooled`.
- **Then:** one buffered `/fixed` completes `200` `hello` and leaves an idle keep-alive carrier on
  peer accept id A (record ordinal `1`, path `/fixed`); both `Pooled.close` calls return `none`
  (idempotent); the peer reports `CLOSED <A>` for that accept; the subsequent buffered GET
  `/fixed` returns the typed `.failed` closed refusal with the bounded detail
  `the pooled transport is closed`; and the peer emits no new `ACCEPT`/`REQUEST` (checked by
  stopping the peer and draining its output to confirm no further records; the initial
  `ACCEPT`/`REQUEST` records show this peer emits records for the connection).
- **Why:** closing a pool releases its idle carrier, is idempotent, and refuses later operations
  without touching the network.
- **Reachability:** `new surface`. Base observation: `Pooled.close` is absent at base under any
  name. At base revision `130e5a08497b0a663b7fd21a51483fa2cdf81403`, the `git grep` of
  `packages/transport-leanin/BlobTransportLeanin/Pooled.lean` for
  `Pooled\.close|def close|def workerCount|def maxConnections|structure Config` exited 1 with no
  output. The same `git grep` on the same path for `Pooled\.sweep|def sweep|def create` exited 0
  with matches at base lines 12 (docstring), 76 (`def create`), 89 (`def createShared`), and 99
  (`def sweep`), showing the search reports existing definitions on that path. A search across
  base Lean sources for `(Pooled|pooled)[^ ]*[.]?(close|shutdown|dispose)|def (close|shutdown|dispose)`
  exited 0 matching only the private `closeExchange` helper at
  `packages/transport-leanin/BlobTransportLeanin.lean:100`, which closes one exchange on the
  one-shot `LeaninM` route and is not a pooled close operation; the only pooled lifecycle
  operation at base is `Pooled.sweep` (idle expiry), and the pinned `Http.Session.Pool` public
  surface has no close operation. The current scenario code also calls `Pooled.close` and other
  new API constants, absent at base, so compiling it against base fails on unknown constants
  (shown in the base revision observation above); that compile failure confirms the absent
  name. The close lifecycle is a new public surface at base rather than a change to an existing
  boundary.
- **Mock shape:** the existing `peer.c` `/fixed` and `CLOSED` reporting; no model, clock, or
  public network.
- **Paths:** `tests/transport-leanin-pooled/PooledContract.lean`,
  `tests/transport-leanin-pooled/PooledContract.contract.md`.
- **Focused command:** same as POOL1.

### POOL9 — Pooled.close from its own executor lane is refused typed busy and leaves the client open

- **Actor:** a downstream LeanIn caller with a one-worker started-carrier executor and default
  `Pooled`; the closing task executes on a worker lane of that same executor, reached through the
  public LeanIn runtime scheduling path (`LeanIn.Runtime.Spawn.spawnOn executor 0` with an
  `Async.ofIO` action, awaited on the task's public join cell).
- **Boundary:** public `Pooled.close` called from a pooled executor worker lane, then public
  `Blob.Transport.buffered` in `PooledM` from the unpinned caller; parsed peer records.
- **Given:** one fresh scripted peer serving keep-alive `/fixed`, and an open default `Pooled`
  over a one-worker executor whose carrier is running.
- **When:** the caller spawns a task on worker 0 that calls `Pooled.close`, awaits its cell, then
  issues a buffered GET `/fixed` through the same `Pooled` from the unpinned caller.
- **Then:** `Pooled.close` on the executor's own lane returns `some (.busy ...)` (the upstream
  `Client.Error.busy`) and does not close the client; the subsequent buffered GET `/fixed` from
  the unpinned caller returns `200` with body `hello`, and the peer records `ACCEPT` then
  `REQUEST` ordinal `1` path `/fixed` bound to that accept.
- **Why:** closing from a worker lane that the client may need to drain cannot block on itself; it
  is refused typed and leaves the client usable.
- **Reachability:** `new surface`. Base observation: the boundary is the same `Pooled.close`
  lifecycle as POOL8, with no close operation or own-lane busy refusal at base under any name.
  The `git grep` of the base `packages/transport-leanin/BlobTransportLeanin/Pooled.lean` for
  `Pooled\.close|def close|def workerCount|def maxConnections|structure Config` exited 1 with no
  output; the same search for `Pooled\.sweep|def sweep|def create` exited 0 with matches at base
  lines 12, 76, 89, and 99; the search across base Lean sources exited 0 matching only the
  private `closeExchange` one-shot exchange helper at `BlobTransportLeanin.lean:100`, not a
  pooled close or own-lane refusal. Base `Pooled.sweep` is an idle-expiry pass, not an own-lane
  close refusal. The current scenario code fails to compile at base on unknown `Pooled.close`,
  confirming the absent name. The close lifecycle is a new public surface at base rather than a
  change to an existing boundary.
- **Mock shape:** the existing `peer.c` `/fixed`; no model, clock, or public network.
- **Paths:** `tests/transport-leanin-pooled/PooledContract.lean`,
  `tests/transport-leanin-pooled/PooledContract.contract.md`.
- **Focused command:** same as POOL1.

### POOL10 — buffered response over the configured maxBodyBytes is refused typed

- **Actor:** a downstream LeanIn caller with a one-worker started-carrier executor and
  `Pooled.Config{ maxBodyBytes := 1024 }`.
- **Boundary:** public `Blob.Transport.buffered` in `PooledM` and the parsed peer `REQUEST`
  record.
- **Given:** one fresh scripted peer whose `/large` route returns chunked `200` with 65536 bytes,
  and a pool whose buffered body bound is 1024 bytes.
- **When:** the caller issues a buffered GET `/large` through the pool.
- **Then:** the exchange returns typed `.error (.protocol (.wire (.bodyTooLarge 1024)))` with no
  assembled response; the peer records the `REQUEST` path `/large` ordinal `1` bound to the
  accept; the peer remains alive for cleanup even if the client tears the connection down after
  the refusal.
- **Why:** a buffered response over the configured body bound is refused with the typed wire
  limit instead of being assembled.
- **Reachability:** `prerequisite-blocked`. Base observation: the base old `Pooled.create` uses
  `sendBounded` with `config.limits.maxBodyBytes` at `Pooled.lean:115-120`. An isolated
  base-revision check over the old API with `limits.maxBodyBytes := 1024` and `/large` returned
  the same typed `.protocol (.wire (.bodyTooLarge 1024))` refusal: `4 checks passed`, exit 0. The
  current scenario code calls `Pooled.Config` and `Pooled.close`, absent at base, and calls
  `Pooled.create` with the new configuration type, so compiling it against base fails on unknown
  constants and a type mismatch; no runtime assertion is reached. The current check preserves the
  outcome the old route supplies at base.
- **Mock shape:** the extended `peer.c` `/large` deterministic chunked body, tolerating early
  client teardown without deadlocking and preserving existing routes; no model, clock, or public
  network.
- **Paths:** `tests/transport-leanin-pooled/PooledContract.lean`,
  `tests/transport-leanin-pooled/PooledContract.contract.md`,
  `tests/transport-leanin-pooled/peer.c`.
- **Focused command:** same as POOL1.

## Slice 1 pooled coalescing base revision observation (POOL11–POOL16)

Observed at the nominated base revision `08510d76746e532b13625c4868c6be724410ea70`.

The intended public boundary — configuring HTTP/2 DATA coalescing on the pooled transport through
`Blob.Transport.Leanin.Pooled.Config` — is absent at this base revision under any name. Base
`Pooled.Config` has no coalescing field, no pooled function or parameter exposes one, and the
pooled adapter does not thread `Http.Session.StreamOptions.coalesceChunkSize` (which exists at the
pinned upstream) into its open-stream call. All six scenarios construct a `Pooled.Config` with
`coalesceChunkSize` or read that public field, so compiling the drafted scenario code against the
base fails on the unknown field; no runtime assertion is reached.

### Absence evidence

Search for any coalescing or chunk-batching exposure across the base pooled sources and pooled
contract files (exit status 1, no output):

```
$ git grep -n -E 'coalesceChunkSize|coalesce|chunkSize|batch' 08510d76746e532b13625c4868c6be724410ea70 -- 'packages/transport-leanin/**/*.lean' 'tests/transport-leanin-pooled/*.lean'
exit 1
```

Base `packages/transport-leanin/BlobTransportLeanin/Pooled.lean` declares `Pooled.Config` at lines
186–212 with exactly `protocol`, `tls`, `limits`, `recvChunkSize`, `connectTimeout`, `resolver`,
`maxBodyBytes`, `retainBody`, `maxConnections`, `pendingLimit`, `drainDeadlineMs`, and `pool`; it
has no coalescing field. Base `openStreaming` at lines 493–505 builds
`Http.Session.StreamOptions` with only `followRedirects := false`,
`maxBodyBytes := some streamingBodyBound`, and `retainBody := retainBody`; base `streamingPooled`
at lines 630–632 passes only `impl.config.retainBody` to `openStreaming`. No equivalent exposure
under another name exists on the pooled boundary.

An isolated base copy taken with `git archive 08510d76746e532b13625c4868c6be724410ea70 | tar -x -C
<fresh temp dir outside the repository>` was run with the drafted `PooledContract.lean` copied
into `tests/transport-leanin-pooled/`:

```
$ nix develop path:$PWD -c tests/transport-leanin-pooled/run.sh
error: PooledContract.lean:890:27: Invalid field `coalesceChunkSize`: The environment does not contain `Blob.Transport.Leanin.Pooled.Config.coalesceChunkSize`, so it is not possible to project the field `coalesceChunkSize` from an expression
  { }
of type `Pooled.Config`
error: PooledContract.lean:892:19: `coalesceChunkSize` is not a field of structure `Pooled.Config`
error: PooledContract.lean:893:21: `coalesceChunkSize` is not a field of structure `Pooled.Config`
error: PooledContract.lean:894:25: `coalesceChunkSize` is not a field of structure `Pooled.Config`
error: PooledContract.lean:912:42: `coalesceChunkSize` is not a field of structure `Pooled.Config`
error: PooledContract.lean:943:30: `coalesceChunkSize` is not a field of structure `Pooled.Config`
error: PooledContract.lean:973:42: `coalesceChunkSize` is not a field of structure `Pooled.Config`
error: PooledContract.lean:1035:37: `coalesceChunkSize` is not a field of structure `Pooled.Config`
error: PooledContract.lean:1054:10: `coalesceChunkSize` is not a field of structure `Pooled.Config`
error: PooledContract.lean:1086:30: `coalesceChunkSize` is not a field of structure `Pooled.Config`
error: build failed
exit status 1
```

That compile failure on the absent field is the base observation; it is not a runtime assertion
failure and no cut was staged.

### Detector-validity control

Two separate controls on the detectors used above show they report present pooled fields and run
the existing suite:

- The same search detector on the same base path for the adjacent existing `Pooled.Config` field
  exits 0 with matches (base lines 21, 25, 181, 204, 488, 495, 505, and 632):

```
$ git grep -n -E 'retainBody' 08510d76746e532b13625c4868c6be724410ea70 -- packages/transport-leanin/BlobTransportLeanin/Pooled.lean
08510d76746e532b13625c4868c6be724410ea70:packages/transport-leanin/BlobTransportLeanin/Pooled.lean:21:  `StreamOptions.retainBody := Pooled.Config.retainBody`. With the default `retainBody := false`
...
08510d76746e532b13625c4868c6be724410ea70:packages/transport-leanin/BlobTransportLeanin/Pooled.lean:632:                    impl.config.retainBody) with
exit 0
```

- The unchanged existing base suite on the isolated base copy builds and runs green without the
  new field (`100 checks passed`, exit status 0):

```
$ nix develop path:$PWD -c tests/transport-leanin-pooled/run.sh
...
PASS POOL10 request accept id
PASS POOL10 request ordinal
PASS POOL10 request path
100 checks passed
exit status 0
```

The new scenario compile failure is therefore attributable to the absent coalescing field, not
to a broken harness. Because the classification is `new surface`, no pre-fix assertion red is
required and no cut is staged.

### Worktree observation

On the worktree at `wi/g2-h2-coalesce` (base revision `08510d76746e532b13625c4868c6be724410ea70`
with the pooled `coalesceChunkSize` field and this scenario drafted), the focused command passes
all existing POOL1–POOL10 and new POOL11–POOL16 checks:

```
$ nix develop path:$PWD -c tests/transport-leanin-pooled/run.sh
...
PASS POOL16 fifth event is REQUEST
PASS POOL16 fifth event accept id
PASS POOL16 fifth event ordinal
PASS POOL16 fifth event path
PASS POOL16 no REQUEST path /streamed
167 checks passed
exit status 0
```

### Honest HTTP/1.1 limit

On HTTP/1.1 upstream ignores `Http.Session.StreamOptions.coalesceChunkSize`. These scenarios
observe the pooled configuration surface and preserve streaming delivery, close-on-abandon,
cancellation, stop, and explicit HTTP/2 error semantics when coalescing is configured; they do
not claim to observe HTTP/2 DATA coalescing. Actual HTTP/2 coalescing mechanics are observed at
the benchmark h2c lane contracts, and the
`Pooled.Config.coalesceChunkSize` → `streamingPooled` → `openStreaming` →
`Http.Session.StreamOptions.coalesceChunkSize` threading is covered by source review of
`packages/transport-leanin/BlobTransportLeanin/Pooled.lean` (the `openStreaming` options literal
and the `streamingPooled` call site).

### POOL11 — pooled config exposes coalescing, defaults disabled, and create accepts values

- **Actor:** a downstream LeanIn caller importing `BlobTransportLeanin`, with a one-worker
  started-carrier executor and live controls.
- **Boundary:** public `Pooled.Config.coalesceChunkSize`, public `Pooled.create`, and public
  `Pooled.close`.
- **Given:** one fresh scripted loopback peer, one fresh executor with its carriers started, and
  live controls.
- **When:** the caller reads `({} : Pooled.Config).coalesceChunkSize`, creates a pool with each of
  `{ coalesceChunkSize := none }`, `{ coalesceChunkSize := some 0 }`, and
  `{ coalesceChunkSize := some 65536 }`, and closes each pool.
- **Then:** the default field is `none`; each `Pooled.create` returns `.ok` (not `.error`); each
  `Pooled.close` returns `none`.
- **Why:** a caller sees the opt-in coalescing setting default disabled and can configure
  disabled, zero, and positive values without changing default behavior.
- **Reachability:** `new surface`. Base observation: `Pooled.Config.coalesceChunkSize` is absent
  at `08510d76746e532b13625c4868c6be724410ea70` under any name, as shown by the absence search
  (exit 1, no output) and base `Pooled.Config` lines 186–212; compiling the scenario against base
  fails on the invalid field `coalesceChunkSize` (no runtime assertion reached). The same search
  for `retainBody` exits 0 with matches and the unchanged base suite passes `100 checks`, showing
  the detectors report existing fields and the harness runs.
- **Mock shape:** the existing scripted loopback `peer.c` (freshly started, no request issued); no
  model, clock, or public network.
- **Paths:** `tests/transport-leanin-pooled/PooledContract.lean`,
  `tests/transport-leanin-pooled/PooledContract.contract.md`.
- **Focused command:**
```bash
nix develop path:$PWD -c tests/transport-leanin-pooled/run.sh
```

### POOL12 — configured coalescing preserves non-retaining streaming delivery

- **Actor:** a downstream LeanIn caller with a one-worker started-carrier executor and
  `Pooled.Config{ coalesceChunkSize := some 65536 }` (default `retainBody := false`).
- **Boundary:** public `Blob.Transport.streaming` / `Blob.Stream.next` in `PooledM` over the
  scripted loopback peer, plus parsed peer `ACCEPT`/`REQUEST` records.
- **Given:** one fresh peer serving `/streamed` (`200` chunked, first chunk `hello`, gated
  remainder released by `NEXT`, trailer `X-Trailer: yes`).
- **When:** the caller opens streaming GET `/streamed`, pulls the first `next`, writes `NEXT` to
  the peer only after that first piece is observed, and drains `next` until `none`.
- **Then:** the head status is `200` before any body pull; the first piece is exactly `.data`
  `hello` before `NEXT`; the remaining `.data` pieces concatenate to exactly ` world`; the full
  concatenation is exactly `hello world` (11 octets); exactly one `.trailers` section carries
  fields `[X-Trailer=yes]` after the remaining data; the next `next` is `none`; the peer records
  one `ACCEPT` and one `REQUEST` bound to it at ordinal `1` with path `/streamed`.
- **Why:** with coalescing configured, a non-retaining HTTP/1.1 stream still delivers the same
  bytes, piece ordering, trailer ordering, and completion.
- **Reachability:** `new surface`. Base observation: the `coalesceChunkSize` config field is
  absent at `08510d76746e532b13625c4868c6be724410ea70` under any name as shown above, and compiling
  the scenario against base fails on the invalid field `coalesceChunkSize` with no runtime
  assertion reached. The same search detects the existing `retainBody` field (exit 0), and the
  unchanged base suite passes `100 checks` (exit 0).
- **Mock shape:** the existing `peer.c` `/streamed` route with stdin `NEXT` gating and structured
  `ACCEPT`/`REQUEST` records; no new peer, route, or fixture edit; no model, clock, or public
  network.
- **Paths:** `tests/transport-leanin-pooled/PooledContract.lean`,
  `tests/transport-leanin-pooled/PooledContract.contract.md`; fixture
  `tests/transport-leanin-pooled/peer.c` unchanged.
- **Focused command:** same as POOL11.

### POOL13 — configured coalescing preserves retaining streaming delivery

- **Actor:** a downstream LeanIn caller with a one-worker started-carrier executor and
  `Pooled.Config{ retainBody := true, coalesceChunkSize := some 65536 }`.
- **Boundary:** public `Blob.Transport.streaming` / `Blob.Stream.next` in `PooledM` over the
  scripted loopback peer, plus parsed peer records.
- **Given:** one fresh peer serving `/streamed` as above.
- **When:** the caller opens streaming GET `/streamed`, reads the first piece, writes `NEXT` after
  that first piece, and drains `next` until `none`.
- **Then:** head status `200` before body pull; first piece `hello` before `NEXT`; remaining data
  concatenates to ` world`; full concatenation is `hello world` (11 octets); exactly one trailer
  section carries `[X-Trailer=yes]` after the remaining data; completion is `none`; the peer
  records `ACCEPT` and one bound `REQUEST` at ordinal `1` path `/streamed`.
- **Why:** both `retainBody` modes thread the configured coalescing value and preserve delivered
  pieces and trailers. Retained-body storage is an adopted upstream guarantee at the pinned
  `StreamOptions.retainBody` boundary, not re-tested through adapter internals.
- **Reachability:** `new surface`. Base observation: `coalesceChunkSize` is absent at
  `08510d76746e532b13625c4868c6be724410ea70` under any name as shown in the absence evidence,
  and compiling the scenario against base fails on the invalid field `coalesceChunkSize` with no
  runtime assertion reached; the `retainBody` control search exits 0 and the unchanged base suite
  passes `100 checks`.
- **Mock shape:** the existing `peer.c` `/streamed` route; no model, clock, or public network.
- **Paths:** `tests/transport-leanin-pooled/PooledContract.lean`,
  `tests/transport-leanin-pooled/PooledContract.contract.md`.
- **Focused command:** same as POOL11.

### POOL14 — configured coalescing preserves close-on-abandon and distinct reconnect

- **Actor:** a downstream LeanIn caller with a one-worker started-carrier executor and
  `Pooled.Config{ coalesceChunkSize := some 65536 }`.
- **Boundary:** public `Blob.Stream.close` on a partially read pooled stream and a later public
  `Blob.Transport.buffered` exchange through the same pool; parsed peer records.
- **Given:** one fresh peer serving `/abandon` (chunked `200`, first chunk `hello`, closed when
  the client tears down) and keep-alive `/fixed` (`200` body `hello`).
- **When:** the caller opens streaming `/abandon`, reads the first piece `hello`, calls
  `stream.close`, and then issues one buffered GET `/fixed` through the same pool.
- **Then:** the peer records `REQUEST` ordinal `1` path `/abandon` bound to accept id A; reports
  `CLOSED <A>` before the later exchange; the later buffered exchange returns `200` with body
  `hello`; the peer records `REQUEST` ordinal `1` path `/fixed` bound to a distinct accept id B;
  no second request is bound to accept id A.
- **Why:** abandoning a partially read stream with coalescing configured still releases its
  carrier rather than reusing it.
- **Reachability:** `new surface`. Base observation: the `coalesceChunkSize` config field is
  absent at `08510d76746e532b13625c4868c6be724410ea70` under any name, and compiling the scenario
  against base fails on the invalid field `coalesceChunkSize` with no runtime assertion reached;
  the same-detector `retainBody` control exits 0 and the unchanged base suite passes `100 checks`.
- **Mock shape:** the existing `peer.c` `/abandon` teardown reporting and `/fixed` keep-alive; no
  model, clock, or public network.
- **Paths:** `tests/transport-leanin-pooled/PooledContract.lean`,
  `tests/transport-leanin-pooled/PooledContract.contract.md`.
- **Focused command:** same as POOL11.

### POOL15 — configured coalescing preserves pre-signalled stop refusal before any request byte

- **Actor:** a downstream LeanIn caller with a one-worker started-carrier executor,
  `Pooled.Config{ coalesceChunkSize := some 65536 }`, and a controls factory whose `stop` task is
  already signalled (public `LeanIn.Task.Cancel.set` on the stop token before the call).
- **Boundary:** public `Controls.stop` on a pooled streaming open, a live-control buffered
  exchange on the same peer, and parsed peer records.
- **Given:** one fresh peer serving keep-alive `/fixed`, a pool with already-signalled stop, and
  a live-control pool over the same executor and peer.
- **When:** the caller issues streaming GET `/streamed` through the stopped pool, then buffered
  GET `/fixed` through the live-control pool, then stops and drains the peer records.
- **Then:** the stopped streaming open returns typed `.error (.protocol .cancelled)`; the live
  control buffered exchange returns `200` with body `hello`; the peer emits exactly one `ACCEPT`
  and exactly one `REQUEST` bound to it at ordinal `1` path `/fixed`; no `REQUEST` has path
  `/streamed`. The live control exchange is the affirmative control for the same peer-record
  detector in the same run, so a silent peer cannot satisfy the assertion.
- **Why:** a pre-signalled stop still refuses before sending request bytes when coalescing is
  configured.
- **Reachability:** `new surface`. Base observation: the `coalesceChunkSize` config field is
  absent at `08510d76746e532b13625c4868c6be724410ea70` under any name, and compiling the scenario
  against base fails on the invalid field `coalesceChunkSize` with no runtime assertion reached;
  the same-detector `retainBody` control exits 0 and the unchanged base suite passes `100 checks`.
- **Mock shape:** the existing `peer.c` `/fixed` route and structured `ACCEPT`/`REQUEST` records;
  no model, clock, or public network.
- **Paths:** `tests/transport-leanin-pooled/PooledContract.lean`,
  `tests/transport-leanin-pooled/PooledContract.contract.md`.
- **Focused command:** same as POOL11.

### POOL16 — configured coalescing preserves explicit HTTP/2 streaming error semantics

- **Actor:** a downstream LeanIn caller with a one-worker started-carrier executor, a
  `Pooled.Config{ protocol := .http2, coalesceChunkSize := some 65536 }` pool, and an `.http1`
  default-config control pool, against the same fresh peer.
- **Boundary:** public `Blob.Transport.streaming` on explicit HTTP/2 over the HTTP/1.1-only
  loopback peer, `.http1` control buffered `/fixed`, and parsed peer records.
- **Given:** one fresh peer serving keep-alive `/fixed`, the coalescing-enabled `.http2` pool,
  and the `.http1` control pool over the same executor.
- **When:** the caller issues streaming GET `/streamed` through the `.http2` pool, then buffered
  GET `/fixed` through the `.http1` control pool, then stops and drains the peer records before
  closing the pools over the still-running carriers.
- **Then:** the `.http2` streaming call returns typed `.failed` with detail `the connection was
  lost while carrying the request` and not `.unsupported`; the peer's parsed event sequence is
  exactly five records — `ACCEPT 1`, `REQUEST 1 ordinal 1 path *`, `CLOSED 1`, `ACCEPT 2`,
  `REQUEST 2 ordinal 1 path /fixed` — and no `REQUEST` has path `/streamed`. Each event's fields
  are bound from the parsed `PeerEvent`, not matched as tokens in concatenated text.
- **Why:** an explicit HTTP/2 streaming attempt under configured coalescing still reaches the
  h2c transport attempt and reports the same typed connection failure as the default
  coalescing-off path, while the HTTP/1.1 control exchange works on the same peer.
- **Reachability:** `new surface`. Base observation: the `coalesceChunkSize` config field is
  absent at `08510d76746e532b13625c4868c6be724410ea70` under any name, and compiling the scenario
  against base fails on the invalid field `coalesceChunkSize` (line 1086 diagnostic) with no
  runtime assertion reached; the same-detector `retainBody` control exits 0 and the unchanged base
  suite passes `100 checks`.
- **Mock shape:** the existing `peer.c` `/streamed`, `/fixed`, and `CLOSED`/`ACCEPT`/`REQUEST`
  records; no H2 scripted peer is added; no model, clock, or public network.
- **Paths:** `tests/transport-leanin-pooled/PooledContract.lean`,
  `tests/transport-leanin-pooled/PooledContract.contract.md`; fixture
  `tests/transport-leanin-pooled/peer.c` unchanged.
- **Focused command:** same as POOL11.
