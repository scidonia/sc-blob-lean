# blob-transport-leanin

The `Blob.Transport` instance over LeanIn's `Task.EAsync`, backed by the pinned
`TransportLeanin` adapter from `sc-http-lean`.

## Import and API

```lean
import BlobTransportLeanin

open Blob.Transport.Leanin
```

The module import root is `BlobTransportLeanin`, not `Blob.Transport.Leanin`: the root `Blob`
package's `submodules Blob` glob claims every `Blob.*` name in a dependent Lake workspace. The
namespace stays `Blob.Transport.Leanin`.

The package exposes a configured effect, because an exchange needs both the adapter configuration
and the caller's runtime seams:

| Entry point | Purpose |
| --- | --- |
| `EA : Type → Type` | `LeanIn.Task.EAsync TransportLeanin.Error`, the adapter's error-carrying effect. |
| `LeaninM : Type → Type` | `ReaderT (TransportLeanin.Config × TransportLeanin.Controls) EA`. |
| `runLeanin : TransportLeanin.Config → TransportLeanin.Controls → LeaninM α → EA α` | Run a class action with both. |
| `instance : Blob.Transport LeaninM` | `buffered` assembles a whole `Http.Response`; `streaming` returns the seam's live `Blob.Stream`. |
| `errorOf : TransportLeanin.Error → Blob.TransportError` | The adapter-to-seam error classification used at the class boundary. |

The effect's error channel stays the adapter's `EA`. `buffered` and `streaming` catch an expected
adapter failure and return it as `Except Blob.TransportError`; the stream's `close` keeps the
effect channel because releasing the carrier is an adapter operation.

A source-backed upload through `buffered` opens the exchange with `TransportLeanin.openExchange`,
which writes the request head before a source-backed body is first pulled, then advances that
source beside the response read with `Exchange.nextEventWhileSending`. A final response that
arrives before the body source is exhausted ends the source: no later pull or transport write
starts, a step already admitted may finish with its result discarded, and the response is returned
as it is. The rest of the source is not consumed, and a write already issued to the carrier cannot
be retracted. The abandoned source is owed one typed `sendFailed` on a pull after the response
completed; `buffered` stops at the terminal event and never issues that pull, so the valid response
is not masked. `Blob.Transport.streaming` is the live response-body route, and no early-response
upload guarantee is stated for it.

## Configuration, loop ownership, deadline, and cancellation

`TransportLeanin.Config` carries the response bounds, TLS read geometry, connect timeout, client
kind, resolver, protocol preference, trust anchor, and ALPN offer. `clientKind` defaults to
`.pinned`, the owner-affine TCP client; `.ordinary` selects the ordinary client whose release is
not owner-lane. `Config.protocol` defaults to `.negotiate` and is consulted only by
`TransportLeanin.Negotiation`; the exchange routes used here ignore it and carry HTTP/1.1.
`TransportLeanin.Controls` carries the caller's hooks and clock, the stop handle, and
`readDeadline`.

The carrier loop belongs to the caller. A LeanIn `Task.EAsync` action reaches the pinned TCP
client only on the loop that owns the carrier, so a caller opens one
`LeanIn.Runtime.withCarrierLoop` per stream or connection lifecycle and runs every action on
that loop and one executor through `LeanIn.Runtime.runOn`: the open, each body pull, and the
close of a stream all use the same loop. A fresh `LeanIn.Runtime.run` creates a loop for that
call and shuts it down on return, so it cannot span an open/pull/close lifecycle. The adapter
keeps its public entry points (`EA`, `LeaninM`, `runLeanin`, `errorOf`, and the `Transport`
instance) unchanged.

`TransportLeanin.Config.limits.maxBodyBytes` bounds the body a `buffered` exchange assembles; its
default is 1 MiB (1,048,576 octets). A piece that would take the assembled body past that bound is
refused with the wire's typed `Http.Wire.WireError.bodyTooLarge limit`, surfaced as
`Blob.TransportError.protocol (.wire (.bodyTooLarge limit))`, before the piece is retained. The
call returns that failure rather than a partial `Http.Response`, and the bound covers every
buffered response, including a listing and an error body. The streaming route does not assemble a
body and applies no body bound.

- `readDeadline` is a **relative bound on one carrier read**, not an exchange-wide budget. Time
  spent outside a carrier read does not count against the next read.
- A stop and an expired read bound are separate engine inputs, so they surface as distinct seam
  failures: `Blob.TransportError.protocol .cancelled` and `.protocol .deadlineExpired`.
- `connectTimeout` bounds connection establishment. The TCP connect is not raced against the stop
  handle or the read bound, and neither is a plain request write or the transport write of TLS
  ciphertext.
- A TLS request write may need further protocol input; that carrier read uses the caller's
  `Controls`, so a stop or an expired bound can end it while the write is in progress.
- This package makes no exchange-wide deadline claim for LeanIn: a caller that needs a total
  budget supplies its own outer bound.
- `connectTimeout` is passed to the adapter's connect path. The loopback check does not force a
  connect timeout to expire, because the local peer completes the connection first; an expired
  connect bound maps through the same adapter failure class as any other connect refusal.

## Pooled multi-worker transport

The same import root `BlobTransportLeanin` also exports a pooled route over the multi-worker
`TransportLeanin.Client`. Its names live in `Blob.Transport.Leanin`: `Pooled`, `Pooled.Config`,
`PooledM`, `runPooled`, `Pooled.create`, `Pooled.close`, `Pooled.workerCount`,
`Pooled.maxConnections`, `Pooled.withParent`, `Pooled.destinationRole`, and
`instance : Blob.Transport PooledM`, plus the error-mapping entries
`errorOf`, `clientErrorOf`, `sessionFailureOf`, and `streamPolicyErrorOf`. `errorOf` is defined in
`BlobTransportLeanin/Pooled.lean` and re-exported by the root module, so the LeanIn routes
share one failure classification.

| Entry point | Purpose |
| --- | --- |
| `Pooled` | Opaque pooled transport; carries the upstream client, the caller's controls factory, executor, worker count, configured connection limit, round-robin counter, closed marker, and optional explicit per-call trace parent. No public constructor or eliminator exposes the client, executor, or configuration. |
| `Pooled.Config` | Connection, bounds, and client configuration (fields below). |
| `PooledM : Type → Type` | `ReaderT Pooled IO`, the pooled transport effect. |
| `runPooled : Pooled → PooledM α → IO α` | Run one class action with the pooled transport. |
| `Pooled.create {cap : Nat} (executor : LeanIn.Runtime.Executor cap) (config : Pooled.Config) (controls : IO TransportLeanin.Controls) : IO (Except TransportLeanin.Client.Error Pooled)` | Builds the client over the caller's executor and controls, or returns the client's typed create error. |
| `Pooled.close : Pooled → IO (Option TransportLeanin.Client.Error)` | Drains and closes the client from an unpinned caller, releasing shared origin-pool references; returns its first typed close failure or `none` idempotently. |
| `Pooled.workerCount : Pooled → Nat` | Number of worker lanes in the pool's executor. |
| `Pooled.maxConnections : Pooled → Nat` | Configured per-worker HTTP/1.1 connection limit. |
| `Pooled.withParent : Pooled → Option Http.Telemetry.TraceContext → Pooled` | Returns an immutable copy sharing the client, controls, executor, counters, and configuration, whose subsequent `Client.run` and `Client.openStream` calls pass `parent` as `CallOptions.parent`; `none` clears the explicit parent and the original keeps its own. |
| `Pooled.destinationRole : Pooled → Option Http.Telemetry.DestinationRole` | Reads back the configured bounded logical destination role (default `none`). |
| `instance : Blob.Transport PooledM` | `buffered` runs `Client.run`; `streaming` opens a stream through `Client.openStream` with the configured protocol preference, body-retention, and coalescing settings. |

`Pooled.Config` carries the client's connection, bounds, and lifecycle settings:

| Field | Default | Meaning |
| --- | --- | --- |
| `protocol : Http.Protocol.Preference` | `.http1` | Protocol preference passed to the client; HTTP/1.1 by default. |
| `tls : Http.Client.TlsConfig` | `{}` | Connection-level TLS/mTLS/verification settings. |
| `limits : Http.Wire.Limits` | `{}` | Wire head and trailer limits. |
| `recvChunkSize : UInt64` | `65536` | Most plaintext bytes one TLS read asks for. |
| `connectTimeout : Std.Time.Millisecond.Offset` | `10000 ms` | Total connect budget. |
| `resolver : LeanIn.Net.Resolver` | `LeanIn.Net.Resolver.default` | Host resolver. |
| `maxBodyBytes : Nat` | `Http.Wire.defaultMaxBodyBytes` | Whole-response body bound for buffered `Client.run` responses. |
| `retainBody : Bool` | `false` | Whether a streamed response body is retained. `false` streams non-retaining; `true` retains the body, bounded by the configured stream bound. |
| `coalesceChunkSize : Option Nat` | `none` | Optional HTTP/2 DATA coalescing target in payload octets, passed unchanged to `StreamOptions.coalesceChunkSize`. `none` (the default) and `some 0` are disabled; a positive value enables upstream coalescing of already-queued consecutive same-stream H2 DATA events. HTTP/1.1 streaming and buffered responses ignore it. |
| `maxConnections : Nat` | `1` | Most HTTP/1.1 connections one worker opens per destination. |
| `pendingLimit : Nat` | `64` | Bounded pending queue length per worker and destination. |
| `drainDeadlineMs : Nat` | `5000` | Finite drain deadline for `Pooled.close`. |
| `pool : Option TransportLeanin.Client.OriginPool` | `none` | Optional caller-owned shared origin pool; its executor and lifetime must match. |
| `telemetry : Http.Telemetry.Observer` | `{}` | Observer forwarded unchanged to `TransportLeanin.Client.Config.telemetry`. The default `{}` is inert: no callback has an effect, no telemetry headers are injected, and request bytes, responses, and connection identity are unchanged. Telemetry is excluded from pool keys and connection sharing. |
| `destinationRole : Option Http.Telemetry.DestinationRole` | `none` | Optional bounded logical destination role, passed on every pooled `Client.run` and `Client.openStream` call as the trailing `CallOptions.destinationRole`. The default `none` carries no role. The role appears on telemetry records only and is excluded from pool keys and connection sharing. |

`Pooled.create` maps the configuration onto `TransportLeanin.Client.Config` with one request
attempt (`retry.maxAttempts := 1`), no redirect following (`redirectLimits.maxRedirects := 0`), no
profile or signer, `now := pure 0`, and `telemetry := config.telemetry`; the blob layer sends one
request and the caller applies retry or redirect decisions from `Blob.Driver`. Every pooled
`Client.run` and `Client.openStream` call passes `{ parent := impl.parent, destinationRole :=
config.destinationRole }` as its `CallOptions`, leaving `requestId?` unset. `impl.parent` is
`none` by default and is set only through `Pooled.withParent`, which returns an immutable copy
sharing the upstream client, controls, executor, counters, and configuration; the original keeps
its own parent, `none` clears the explicit parent, and with `parent := none` every pooled call
behaves as before. `Pooled.destinationRole` reads `config.destinationRole` back. `Client.new`
validates same-executor and closed-pool refusals.

### Caller-owned carriers and worker lanes

The caller owns the executor and starts its carriers (for example
`LeanIn.Runtime.startCarriersFrom executor 0 (LeanIn.Sched.Executor.workerCount executor)`); the
pooled transport opens no carrier loop, timer, or background task. Keep the carriers running until
after `Pooled.close`, then stop them. `Pooled.Config.pool` is optional and caller-owned: multiple
`Pooled` values on the same executor can share one `OriginPool`, `Pooled.close` releases each
client's references, and the caller closes the shared pool after all `Pooled` values close.

Each `buffered` or `streaming` call chooses a worker lane with a mutex-protected round-robin
counter (`nextWorker % workerCount`) and runs the client operation on that worker's pinned lane
through a private blocking bridge; worker 0 is not pinned. `PooledM` operations and `Pooled.close`
must run on an unpinned task, never on a lane of the pooled executor, which is refused with a
typed failure rather than blocked.

### Buffered and streaming behavior

`buffered` dispatches through `Client.run`, so `Pooled.Config.maxBodyBytes` bounds the assembled
response; an over-limit response is refused with the wire's typed `bodyTooLarge limit` rather than
assembled. `streaming` dispatches through `Client.openStream` with `.streaming` and
`StreamOptions := { followRedirects := false, maxBodyBytes := some streamingBodyBound,
retainBody := Pooled.Config.retainBody,
coalesceChunkSize := Pooled.Config.coalesceChunkSize }`. With the default `retainBody := false`
the stream is non-retaining;
with `retainBody := true` the engine retains the response body, bounded by the same configured
stream bound. The configured `coalesceChunkSize` is threaded unchanged into both `retainBody`
modes; its default `none` is disabled, and upstream treats `none` and `some 0` as disabled and a
positive value as enabled. Coalescing applies only to HTTP/2 streaming; HTTP/1.1 streaming and
buffered `Client.run` responses ignore it. The
response head arrives before any body piece, `next` yields non-empty data pieces and trailer
sections in wire order and `none` at completion, and `close` cancels the open `StreamHandle` on
its opening worker lane idempotently. A stream that reaches terminal end is finalized once with
`StreamHandle.await` on its opening worker lane before `next` returns `none`, so an observer
receives `onAttempt` and the terminal `.response status` `onClientComplete`; a repeated `next`
after that returns `none` without awaiting again. `close` before the stream drains cancels the
handle with `.failure .cancelled`. Abandoning a partially read stream closes its carrier; a
normally drained stream returns its carrier to its pool for reuse.

Upstream's non-retaining policy counts delivered body octets against the stream's `maxBodyBytes`
even when it retains none, and a retaining stream bounds its retained body by the same option;
`StreamOptions` has no unbounded choice, so streaming uses a practical counting cap
`streamingBodyBound := 2^63 - 1` rather than the buffered `Pooled.Config.maxBodyBytes`; a streamed
body larger than that finite cap is refused typed as `.protocol (.wire (.bodyTooLarge limit))`.

### Protocol preference and HTTP/2

`Pooled.Config.protocol` is passed to the client and defaults to `.http1`, so HTTP/1.1 is the
default on cleartext and TLS. Explicit `.http2` serves buffered responses and both retaining and
non-retaining streaming (`retainBody := false` and `true`). Explicit `.negotiate` selects
cleartext h2c prior knowledge on `http`, and on `https` performs one verified TLS handshake
offering `h2` and `http/1.1`, selecting an HTTP/2 connection for `h2` or the bounded HTTP/1.1 TLS
pool for `http/1.1` or no ALPN; `.http3` is refused typed before any carrier work. `.http1` is
the default and supports both non-retaining and retaining streaming. `Pooled.Config.coalesceChunkSize`
opts into upstream HTTP/2 DATA coalescing on streaming responses; it defaults to `none`
(disabled), `none` and `some 0` remain disabled, and a positive value enables merging of
already-queued consecutive same-stream H2 DATA events. The transport package's own loopback
checks have no TLS or cleartext HTTP/2 peer, so the adoption boundary here is the pinned
upstream `TransportLeanin.Client` contracts; the benchmark harness separately observes cleartext
`h2c` multi-range non-retaining, coalescing-on (`h2-nonretaining-coalesce`), and `.negotiate`
comparison rows plus single-range retaining controls against the loopback RustFS fixture
(`tests/benchmark/ProtocolLanes.contract.md`), and `docs/benchmark.md` records the paired
coalescing-off, coalescing-on, and HTTP/1.1 baseline loopback rows (report-only). TLS HTTP/2 is
exercised only by an external HTTPS endpoint such as the opt-in GCS lane.

### Typed error mapping

`clientErrorOf`, `sessionFailureOf`, and `streamPolicyErrorOf` map the client's failure types onto
`Blob.TransportError` and keep the seam's classes distinguishable: `transport` delegates to
`errorOf`; an unsupported scheme, preference, or stream kind maps to `.unsupported`, and an
invalid HTTP/2 receive-window configuration (`.invalidH2ReceiveWindow detail`) maps to
`.unsupported` with the bounded config detail
`invalid HTTP/2 receive window settings: {detail}`; cancellation
maps to `.protocol .cancelled`, a deadline to `.protocol .deadlineExpired`, and a body over-bound
to `.protocol (.wire (.bodyTooLarge limit))`; connection loss, busy/closing/closed, drain deadline,
wrong destination/worker/executor, unbound context, lane/context refusals, signer refusal, GOAWAY,
the H2 response frame-budget refusal (`.h2ResponseFrameBudgetExceeded limit`, mapped to
`HTTP/2 response frame budget exceeded: {limit} frames`), the peer's HTTP/2 protocol refusal
(`.streamProtocol _`, mapped to `the peer sent an invalid HTTP/2 protocol response`), and adapter
delivery failure map to bounded `.failed` details. No mapped detail interpolates a
URL, query, header value, request path, body, or credential.

### Lifecycle and caller stop limits

`Pooled.close` calls `Client.close` on the calling thread, which must be unpinned: it marks the
client closing, drains and closes every per-worker backend up to `Pooled.Config.drainDeadlineMs`,
releases shared `OriginPool` references, and returns its first typed close failure or `none`
idempotently. A call from one of this executor's worker lanes is refused typed as `.busy` and
leaves the client open. `Pooled.close` stops no carrier thread; after a close from an unpinned
caller, later operations fail with the closed refusal. There is no idle-eviction sweep:
`TransportLeanin.Client` and its HTTP/1.1 pool
expose no whole-pool idle-expiry pass, so no `sweep` operation exists and none is faked; no timer
or background task is created.

The pooled transport honors the caller's `Controls.stop` task returned by the controls factory. An
already-signalled stop (token set or join cell resolved) is refused typed as `.protocol .cancelled`
before a buffered request or streaming open sends any request byte. A streaming open's head pull
and every `next` pull race the exchange's stop task; when stop wins, the stream handle is cancelled
on its opening worker lane and the pull returns `.protocol .cancelled`. Two public-API limits
remain: an in-flight buffered `Client.run` exchange carries no public per-call cancel handle and is
not preempted mid-exchange by caller stop, and a stop that fires after `Client.openStream` is
entered but before a `StreamHandle` exists cannot interrupt the open itself.

### Pooled checks

The package-local check carries pooled buffered (`normal`) and pooled streaming (`chunked`) smoke
cases and runs through the existing runner:

```bash
nix develop path:$PWD -c tests/transport/run.sh
```

The loopback pooled suite exercises the public pooled route through its own runner:

```bash
nix develop path:$PWD -c tests/transport-leanin-pooled/run.sh
```

That suite runs in the repository gate (`tests/gate/run.sh`). It covers head/data/trailers/end
delivery with the default `retainBody := false`, close-on-abandon and carrier reuse, two-worker
lane spread, shared-`OriginPool` reuse, non-retaining large-body streaming under a small buffered
bound, explicit HTTP/2 non-retaining streaming attempting the h2c connection with an HTTP/1.1
control, `Pooled.close`
idempotence and own-lane `.busy` refusal, buffered over-bound refusal, the coalescing-config
rows (`POOL11`–`POOL16`), and the telemetry rows (`POOL17`–`POOL20`) in the 295-check suite: inert
`{}`/`none` defaults preserve bytes and responses with no callbacks, buffered and streaming
lifecycles report `onClientStart`, `prepareHop`, `prepareAttempt`, `onAttempt`, and
`onClientComplete` with one stable nonzero `requestId` and configured `destinationRole`, a
drained stream emits terminal `onAttempt` and `.response status` completion, and two pooled
clients with differing observers and destination roles share one `OriginPool` connection.
`Pooled.Config.coalesceChunkSize` defaults to `none` and accepts `some 0` and positive values,
and configuring coalescing preserves streaming delivery in both `retainBody` modes,
close-on-abandon, pre-signalled stop refusal, and explicit HTTP/2 error semantics on HTTP/1.1.
Cleartext HTTP/2 single-range downloads for both retention settings and
the actual H2 DATA coalescing on/off observation are covered by the benchmark harness's `h2c`
lanes (`h2-nonretaining`, `h2-nonretaining-coalesce`, `h2-retaining`), not by this loopback
suite. `Pooled.withParent` and `Pooled.destinationRole` are additionally exercised over the
loopback peer by the transfer seam suite `tests/transfer-leanin-download/run.sh`
(`SeamContract.lean`, TS2–TS4), which checks inert defaults, explicit parent forwarding on
buffered `HEAD` and streaming `GET`, clearing with `withParent none`, and role readback with
unchanged wire requests.

## Async client-backed transport

The same import root `BlobTransportLeanin` also exports an async client-backed route over the
multi-worker `TransportLeanin.Client` on a caller-supplied executor. Its names live in
`Blob.Transport.Leanin`: `Async`, `Async.Config`, `AsyncM`, `runAsync`, `Async.create`,
`Async.close`, `Async.workerCount`, `Async.maxConnections`, `Async.retainBody`,
`Async.coalesceChunkSize`, and `instance : Blob.Transport AsyncM`. `buffered` maps client
failures through the shared `sessionFailureOf`, and `streaming`, `next`, and `close` map through
the shared `streamPolicyErrorOf`; both mappers are defined in `BlobTransportLeanin/Pooled.lean`
and reachable from the root module, so the async route keeps the same seam classification as the
other LeanIn routes.

| Entry point | Purpose |
| --- | --- |
| `Async` | Opaque async transport; carries the upstream client, worker count, and resolved configuration. No public constructor or eliminator exposes the client or configuration. |
| `Async.Config` | Connection, bounds, and client configuration (15 fields below). |
| `AsyncM : Type → Type` | `ReaderT Async (LeanIn.Task.EAsync TransportError)`, the async transport effect. |
| `runAsync : Async → AsyncM α → LeanIn.Task.EAsync TransportError α` | Apply the transport to one `AsyncM` action so a task on a caller lane can await it. |
| `Async.create {cap : Nat} (executor : LeanIn.Runtime.Executor cap) (config : Async.Config) (controls : IO TransportLeanin.Controls) : IO (Except TransportLeanin.Client.Error Async)` | Builds the client over the caller's executor and controls, or returns the client's typed create error. No carrier is started. |
| `Async.close : Async → IO (Option TransportLeanin.Client.Error)` | Calls `Client.close` from an unpinned task; drains and closes every per-worker backend up to the configured drain deadline, releases shared origin-pool references, and returns its first typed close failure or `none` idempotently. |
| `Async.workerCount : Async → Nat` | Number of worker lanes in the transport's executor. |
| `Async.maxConnections : Async → Nat` | Configured per-worker HTTP/1.1 connection limit. |
| `Async.retainBody : Async → Bool` | Configured body-retention setting for streaming. |
| `Async.coalesceChunkSize : Async → Option Nat` | Configured HTTP/2 DATA coalescing target. |
| `instance : Blob.Transport AsyncM` | `buffered` runs `Client.run`; `streaming` opens a stream through `Client.openStream` with the configured retention and coalescing settings and pulls the response head before returning. |

`Async.Config` carries the client's connection, bounds, and lifecycle settings, with the same
defaults as `Pooled.Config`:

| Field | Default | Meaning |
| --- | --- | --- |
| `protocol : Http.Protocol.Preference` | `.http1` | Protocol preference passed unchanged to the client; HTTP/1.1 by default. |
| `tls : Http.Client.TlsConfig` | `{}` | Connection-level TLS/mTLS/verification settings. |
| `limits : Http.Wire.Limits` | `{}` | Wire head and trailer limits. |
| `recvChunkSize : UInt64` | `65536` | Most plaintext bytes one TLS read asks for. |
| `connectTimeout : Std.Time.Millisecond.Offset` | `10000 ms` | Total connect budget. |
| `resolver : LeanIn.Net.Resolver` | `LeanIn.Net.Resolver.default` | Host resolver. |
| `maxBodyBytes : Nat` | `Http.Wire.defaultMaxBodyBytes` | Whole-response body bound for buffered `Client.run` responses. |
| `retainBody : Bool` | `false` | Whether a streamed response body is retained. `false` streams non-retaining; `true` retains the body, bounded by the configured stream bound. |
| `coalesceChunkSize : Option Nat` | `none` | Optional HTTP/2 DATA coalescing target in payload octets, passed unchanged to `StreamOptions.coalesceChunkSize`. `none` (the default) and `some 0` are disabled; a positive value enables upstream coalescing of already-queued consecutive same-stream H2 DATA events. HTTP/1.1 streaming and buffered responses ignore it. |
| `maxConnections : Nat` | `1` | Most HTTP/1.1 connections one worker opens per destination. |
| `pendingLimit : Nat` | `64` | Bounded pending queue length per worker and destination. |
| `drainDeadlineMs : Nat` | `5000` | Finite drain deadline for `Async.close`. |
| `pool : Option TransportLeanin.Client.OriginPool` | `none` | Optional caller-owned shared origin pool; its executor and lifetime must match. |
| `telemetry : Http.Telemetry.Observer` | `{}` | Observer forwarded unchanged to `TransportLeanin.Client.Config.telemetry`. The default `{}` is inert: no callback has an effect, no telemetry headers are injected, and request bytes, responses, and connection identity are unchanged. Telemetry is excluded from pool keys and connection sharing. |
| `destinationRole : Option Http.Telemetry.DestinationRole` | `none` | Optional bounded logical destination role, passed on every async `Client.run` and `Client.openStream` call as the trailing `CallOptions.destinationRole`. The default `none` carries no role. The role appears on telemetry records only and is excluded from pool keys and connection sharing. |

`Async.create` maps the configuration onto `TransportLeanin.Client.Config` with one request
attempt (`retry.maxAttempts := 1`), no redirect following (`redirectLimits.maxRedirects := 0`), no
profile or signer, `now := pure 0`, `telemetry := config.telemetry`, the configured
connection/TLS/wire settings, body bound, connection limit, pending limit, drain deadline, and
optional shared origin pool, then builds the client with `TransportLeanin.Client.new` over the
caller's executor and controls. Every async `Client.run` and `Client.openStream` call passes
`{ destinationRole := config.destinationRole }` as its `CallOptions`, leaving `parent` and
`requestId?` unset so the upstream client captures any ambient typed `Task.Local` parent on the
caller lane.

### Caller-owned carriers and owner lanes

The caller owns the executor and starts its carriers (for example
`LeanIn.Runtime.startCarriersFrom executor 0 (LeanIn.Sched.Executor.workerCount executor)`); the
async transport opens no runtime, carrier loop, executor, thread, background task, timer, or
blocking bridge. Keep the carriers running until after `Async.close`, then stop them. `AsyncM`
operations run inside tasks placed on one of the executor's worker lanes, and every buffered,
streaming, `next`, and stream-close step executes as a `Task.EAsync TransportError` computation
on the task's current owner lane; `runAsync` applies the transport so the task can await the
result. `Async.close` must run on an unpinned task, never on a lane of the transport's executor,
which is refused typed as `.busy` and leaves the client open. An unpinned `Async.close` is
idempotent, releases idle connections and shared origin-pool references, and stops no carrier
thread; after it, later operations fail with the closed refusal without touching the network.
There is no idle-eviction sweep (`Client` and its HTTP/1.1 pool expose no whole-pool idle-expiry
pass), so no `sweep` operation exists and no timer or background task is created.

### Shared-Executor Blob and REST usage

One caller `LeanIn.Runtime.Executor` with N worker lanes can carry both the async Blob route and
REST-style requests: start the carriers once with
`LeanIn.Runtime.startCarriersFrom executor 0 (LeanIn.Sched.Executor.workerCount executor)` and keep
them running until after both handles are closed. `Async.create executor config controls` and
`TransportLeanin.Client.Client.new` share that executor; place lane tasks with
`LeanIn.Runtime.Spawn.spawnOn`, run Blob operations through `runAsync transport (...)` on a lane,
and run a REST-style request through `TransportLeanin.Client.Client.run` on a caller lane. Close
the `Async` transport with `Async.close` and the REST `Client` with `Client.close` from an unpinned
task before stopping and joining the carriers. The async route starts no extra runtime, carrier
loop, executor, thread, background task, timer, or blocking bridge; `ASYNC10` in
`tests/transport-leanin-async/AsyncContract.contract.md` covers this combined usage over one
two-worker executor.

`buffered` invokes `TransportLeanin.Client.run`, and `streaming` invokes
`TransportLeanin.Client.openStream` with a `.streaming` request on that owner lane. `streaming`
pulls the response head before returning `Blob.Stream AsyncM`; a head-pull failure or a non-head
first event cancels the handle best-effort on the same lane without replacing the typed failure.
`next` calls the owner-checked `StreamHandle.next?` and yields non-empty data pieces and trailer
sections in wire order and `none` at completion; a repeated head or an unexpected message payload
is a bounded `.failed` exchange. A stream that reaches terminal end is finalized once with
`StreamHandle.await` on its owner lane before `next` returns `none`, so an observer receives
`onAttempt` and the terminal `.response status` `onClientComplete`; a repeated `next` after that
returns `none` without awaiting again. `close` calls the owner-checked `StreamHandle.cancel` on
the opening lane; a close before the stream drains cancels with `.failure .cancelled`. A
wrong-lane `next` returns a typed `.failed` refusal (`the stream operation ran on a different
worker lane than its owner`); a wrong-lane `close` raises the mapped failure through the effect
error channel, which is the seam's only close failure channel, and does not close the handle.

Unlike the pooled route, the async route performs no `Controls.stop` checking or racing of its
own: `controls` is passed once to `Client.new`, and `buffered`, `streaming`, `next`, and `close`
await the client operation directly. Cancellation is the caller task's cancellation. There is no
pre-flight stop refusal and no per-pull stop race, and the transport wrapper does not preempt an
in-flight `Client.run` or `Client.openStream`; a caller that abandons work cancels its task and
closes an opened stream on its opening lane.

### Concurrency and streaming configuration

`Async.Config.maxConnections` bounds the per-worker HTTP/1.1 connection pool, which grows to the
configured limit on the current lane as concurrent operations need connections; two concurrent
buffered operations on one lane with `maxConnections := 2` occupy two connections (ASYNC2). With
HTTP/2, one connection per worker and origin multiplexes concurrent streams on that lane, and each
active worker lane has its own connection; two concurrent streams on each of two lanes use two
connections with stream ids `1` and `3` (ASYNC3).

`Async.Config.protocol` is passed unchanged to the client and defaults to `.http1`, so HTTP/1.1
is the default on cleartext and TLS. Explicit `.http2` selects HTTP/2 (cleartext h2c prior
knowledge on `http`); `.negotiate` selects cleartext h2c prior knowledge on `http` and an
adaptive verified TLS handshake offering `h2` and `http/1.1` on `https`, as on the pooled client
route. The async loopback suite exercises HTTP/1.1 and cleartext `h2c` with
`protocol := .http2`; it has no TLS or HTTP/2-over-TLS peer, so the adoption boundary there is the
pinned upstream `TransportLeanin.Client`.

`buffered` dispatches through `Client.run`, so `Async.Config.maxBodyBytes` bounds the assembled
response and an over-limit response is refused with `.protocol (.wire (.bodyTooLarge limit))`
without returning a partial response (ASYNC9). `streaming` dispatches through `Client.openStream`
with `.streaming` and `StreamOptions := { followRedirects := false, maxBodyBytes := some
streamingBodyBound, retainBody := Async.Config.retainBody,
coalesceChunkSize := Async.Config.coalesceChunkSize }`, where `streamingBodyBound := 2^63 - 1`
(`9223372036854775807`). The practical streaming cap is separate from `Async.Config.maxBodyBytes`
because upstream's non-retaining policy counts every delivered body octet against the stream's
`maxBodyBytes` even when it retains none, and a retaining stream bounds its retained body by the
same option; `StreamOptions` has no unbounded choice. A non-retaining 65536-byte stream under
`maxBodyBytes := 1024` is therefore delivered whole, and the completed stream returns its
keep-alive carrier to the same lane's pool for a later buffered request (ASYNC4); a streamed body
larger than the finite cap is refused typed as `.protocol (.wire (.bodyTooLarge limit))`.

With the default `retainBody := false` the stream is non-retaining; `retainBody := true` makes the
engine retain the response body, bounded by the stream bound above. `coalesceChunkSize` is passed
unchanged to `StreamOptions.coalesceChunkSize`: `none` (the default) and `some 0` are disabled, a
positive value enables upstream coalescing of already-queued consecutive same-stream H2 DATA
events, and HTTP/1.1 streaming and buffered responses ignore it. The loopback suite reads the
default `none` and a configured `some 65536` through `Async.coalesceChunkSize` and observes one
coalesced `alphaomega` piece with coalescing enabled versus separate `alpha` and `omega` pieces
by default (ASYNC5).

Mapped failure details are bounded; no detail interpolates a URL, query, header value, request
path, body, or credential. An unsupported scheme or destination maps to `.unsupported` with a
bounded detail (ASYNC9), and a closed client refuses later work with a bounded `.failed` detail
before opening a connection (ASYNC6).

### Async checks

Build the package from the repository root:

```bash
nix develop path:$PWD -c bash -c 'cd packages/transport-leanin && lake build'
```

The async loopback suite compiles `peer.c` (HTTP/1.1) and `h2c_peer.c` (plaintext HTTP/2 prior
knowledge), builds the check executable, and runs it:

```bash
nix develop path:$PWD -c tests/transport-leanin-async/run.sh
```

That suite runs in the repository gate (`tests/gate/run.sh`) and prints one `PASS` or `FAIL` line
per assertion, exiting nonzero on any mismatch; `tests/transport-leanin-async/AsyncContract.contract.md`
and `tests/transport-leanin-async/AsyncContract.lean` record the `ASYNC1`–`ASYNC14` loopback
coverage (427 checks passed). The peers bind only `127.0.0.1` on an ephemeral port; no case
resolves a name or contacts the public network.
`ASYNC1` covers same-lane buffered and streaming with the response head before body; `ASYNC2` two
concurrent HTTP/1.1 connections on one lane; `ASYNC3` per-lane h2c connection and two-stream
multiplexing; `ASYNC4` a large non-retaining stream under a small buffered bound and keep-alive
reuse; `ASYNC5` `coalesceChunkSize` storage, pass-through, and h2c delivery; `ASYNC6` idempotent
unpinned close, closed refusal, running carriers, and on-lane `.busy`; `ASYNC7` wrong-lane
`next`/`close` refusal and opening-lane completion; `ASYNC8` caller carrier-thread execution with
no runtime, carrier loop, background task, timer, or blocking bridge; `ASYNC9` buffered
over-bound and unsupported-destination error mapping without request detail leakage; `ASYNC10`
one caller Executor with two worker lanes/carriers running Blob buffered and streaming operations
through the async route and a REST `POST /rest` through `TransportLeanin.Client` on the same
executor, with parsed peer `REQUEST`/`REST` records and response JSON, carrier TID membership
with a foreign-thread control, unchanged carrier list and running state, and clean unpinned
closes; `ASYNC11` the inert `{}`/`none` default control; `ASYNC12` buffered lifecycle callbacks
with stable nonzero `requestId` and configured `destinationRole`; `ASYNC13` streaming lifecycle
callbacks including terminal `onAttempt` and `.response 200` `onClientComplete` after drain; and
`ASYNC14` ambient typed `Task.Local` parenting reported on every start/hop/attempt/complete
record.

## Limits

- HTTP/1.1 over `http` and verified `https` (the pooled and async routes default to `.http1`);
  explicit HTTP/2 through `Pooled.Config.protocol` or `Async.Config.protocol` serves buffered
  responses and both retaining and non-retaining streaming, and `.negotiate` selects h2c prior
  knowledge on cleartext or an adaptive `h2`/`http/1.1` handshake on HTTPS.
  `Pooled.Config.coalesceChunkSize` and `Async.Config.coalesceChunkSize` apply only to HTTP/2
  streaming responses and are ignored on HTTP/1.1 and buffered responses. Proxies and
  compression negotiation are out of scope.
- Telemetry on the pooled and async routes is passed to the pinned `TransportLeanin.Client`; the
  default `telemetry := {}` and `destinationRole := none` are inert (no headers, callbacks, or
  header effects), the role is carried on telemetry records only (start/hop/attempt/complete) and
  does not affect pool keys or connection sharing, and differing observers or roles still share
  an `OriginPool` connection. Ambient typed `Task.Local` parents are captured upstream on async
  caller-lane calls; the pooled blocking bridge does not propagate a caller `Task.Local`, so the
  parent stays `none` there unless an explicit parent is set with `Pooled.withParent` (forwarded
  as `CallOptions.parent`, default `none`). `BlobTransportStd` and the legacy direct `LeaninM`
  `openExchange`/`openStream` routes remain untelemetried.
- A raw TCP end is not an HTTP end for TLS: only the session's clean `close_notify` reaches the
  engine as an end of input, and a truncated stream is a typed TLS failure.
- On the one-shot `LeaninM` route, `Blob.Stream.close` closes the early exchange handle and awaits
  the carrier release; it is idempotent. A second close finds the exchange terminal and reports
  success; a close failure is raised through the effect's own error channel. On the pooled route,
  `Blob.Stream.close` cancels the `StreamHandle` on its opening worker lane idempotently and has no
  error channel. On the async route, `Blob.Stream.close` calls the owner-checked
  `StreamHandle.cancel` on the opening lane; a wrong-lane close raises the mapped failure through
  the effect error channel.
- A final response that wins against an in-flight source step leaves that step running; its
  result is discarded and never written. An admitted step and a native write already issued
  cannot be preempted, so a peer may observe at most the octets of a write that was already on
  its way when the response arrived.
- One stream has one consumer. Pull pieces sequentially.

## Build and check

The root dev shell provides the pinned toolchain, OpenSSL, libuv, and pkg-config. From the
repository root, build the library or the package check:

```bash
nix develop path:$PWD -c bash -c 'cd packages/transport-leanin && lake build'
nix develop path:$PWD -c bash -c 'cd packages/transport-leanin && lake build blob-transport-leanin-check'
```

The repository runner compiles the shared loopback peer, builds both package checks, and runs
them:

```bash
nix develop path:$PWD -c tests/transport/run.sh
```

Run that command from the repository root.

The LeanIn check prints one `PASS` or `FAIL` line per case and exits nonzero on a mismatch. It
exercises a buffered response, a buffered response over the configured body bound, a chunked
stream with a trailer, a source-backed `PUT` with a declared length, a final response that
arrives while a source-backed upload is being written, a per-read deadline, a stop on a parked
read, idempotent close, failure-detail handling, and pooled buffered and pooled streaming smoke
cases. The peer binds only `127.0.0.1`; no case resolves a name or contacts the public network.
