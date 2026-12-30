/-
  The multi-worker `Blob.Transport` over `TransportLeanin.Client`.

  A `Pooled` value is opaque: it carries an upstream `TransportLeanin.Client.Client`, the caller's
  controls factory, the caller's executor, the worker count and configured per-worker connection
  limit, a round-robin worker counter, a closed marker, and an optional explicit per-call trace
  parent, and exposes no eliminator over the client, executor, or controls factory. A caller
  builds it with `Pooled.create` over an executor whose carriers the caller owns and runs, and
  closes it with `Pooled.close`. The caller starts and stops the executor's carriers; the pooled
  transport opens no carrier loop, no timer, and no background task. `Pooled.Config.pool` is an
  optional shared `TransportLeanin.Client.OriginPool`; `Pooled.close` releases the client's
  references, and the caller closes the shared pool after all `Pooled` values close.

  Each `buffered` or `streaming` call chooses a worker lane by a mutex-protected round-robin
  counter (`nextWorker % workerCount`) and runs the client operation on that worker's pinned lane
  through a private blocking bridge; a `PooledM` action must therefore run on an unpinned thread,
  never on a lane of the pooled executor, which is refused typed rather than blocked. `buffered`
  dispatches through `Client.run`, so the configured `Pooled.Config.maxBodyBytes` bounds the
  assembled response and the client sends one request with no automatic retry or redirect
  following. `streaming` dispatches through `Client.openStream` with a `.streaming` request,
  `StreamOptions.retainBody := Pooled.Config.retainBody`, and
  `StreamOptions.coalesceChunkSize := Pooled.Config.coalesceChunkSize`. With the default
  `retainBody := false` the stream is non-retaining: the response head arrives before any body
  piece, `next` yields non-empty data pieces and trailer sections in wire order and `none` at
  completion; a `none` completion finalizes the drained stream once with `StreamHandle.await` on
  the opening worker lane (emitting `onAttempt` and the terminal response on `onClientComplete`
  when telemetry is configured), while `close` before drain cancels the handle on the opening
  worker lane, which closes an abandoned carrier and lets a normally drained stream return its
  carrier to its pool for reuse. With `retainBody := true` the engine retains the response body,
  and the configured stream bound bounds the retained body.

  `Pooled.Config.telemetry` is forwarded unchanged to `TransportLeanin.Client.Config.telemetry`;
  its default `{}` is inert, and telemetry is excluded from pool keys and connection sharing.
  `Pooled.Config.destinationRole` is configured once for the pooled transport and passed as
  `TransportLeanin.Client.CallOptions.destinationRole` on every `Client.run` and
  `Client.openStream` call; the role is record-only on telemetry records and is excluded from
  pool keys and connection sharing, and `Pooled.destinationRole` reads it back. Ambient
  `Task.Local` parenting is not propagated across the pooled bridge: each worker-lane operation
  runs under a fresh pinned owner context rather than the caller's `Task.Local`. An explicit
  parent set through `Pooled.withParent` is carried as `TransportLeanin.Client.CallOptions.parent`
  on every `Client.run` and `Client.openStream` call; `Pooled.withParent` returns an immutable
  copy that shares the client, controls, executor, counters, and configuration, and its default
  `none` leaves the explicit parent unset.

  The pooled transport honors the caller's `Controls.stop` task returned by the controls factory.
  An already-signalled stop (token set or join cell resolved) is refused typed as `.protocol
  .cancelled` before a buffered request or streaming open sends any request byte. A streaming open's
  head pull and every `next` pull race the exchange's stop task; when stop wins, the stream handle is
  cancelled on its opening worker lane and the pull returns `.protocol .cancelled`. A buffered
  exchange checks stop before dispatch, but an in-flight buffered `Client.run` carries no public
  per-call cancel handle to preempt it mid-exchange.

  Upstream's non-retaining policy counts delivered body octets against the stream's
  `maxBodyBytes` even when it retains none, and a retaining stream bounds its retained body by the
  same option, so streaming uses a documented practical counting cap (`streamingBodyBound`,
  `2^63 - 1`) rather than `Pooled.Config.maxBodyBytes`; a streamed body larger than that cap is
  refused typed as `.protocol (.wire (.bodyTooLarge limit))`. The buffered configuration still
  bounds `Client.run` responses. HTTP/1.1 is the default protocol preference; explicit HTTP/2
  serves buffered responses and both retaining and non-retaining streaming. Header, URL, path,
  and credential material is never interpolated into a mapped failure detail.

  There is no idle-eviction sweep: `TransportLeanin.Client` and its HTTP/1.1 pool expose no
  whole-pool idle-expiry pass, so no `sweep` operation exists and none is faked.
-/
import Blob.Transport
import Http.Client.Config
import Http.Protocol
import Http.Session
import Http.Session.Transport
import Http.Telemetry
import Http.Wire.Types
import LeanIn.Runtime.Basic
import LeanIn.Sched.Executor
import LeanIn.Sched.LaneProvenance
import LeanIn.Task.Basic
import LeanIn.Task.Error
import LeanIn.Task.Send
import Std.Sync.Mutex
import TransportLeanin
import TransportLeanin.Config
import TransportLeanin.Client
import TransportLeanin.Client.Config
import TransportLeanin.Client.Error

namespace Blob.Transport.Leanin

open Blob (TransportError)

/-- Map one adapter failure onto the runtime-free transport seam. The cancellation and deadline
failures keep the engine's own values, so they stay distinguishable from each other and from a
wire refusal. No detail is built from a request, a header value, or a credential. -/
def errorOf : TransportLeanin.Error → TransportError
  | .unsupportedScheme scheme =>
      .unsupported s!"unsupported scheme: {scheme} (this adapter carries http and https)"
  | .invalidUrl detail => .unsupported s!"invalid URL: {detail}"
  | .unsupportedAlpn protocol => .unsupported s!"unsupported ALPN selection: {protocol}"
  | .invalidRecvChunkSize =>
      .unsupported "invalid TLS configuration: recvChunkSize must be greater than zero"
  | .resolveFailed detail => .failed s!"name resolution failed: {detail}"
  | .connectFailed detail => .failed s!"connection failed: {detail}"
  | .sendFailed detail => .failed s!"carrier write failed: {detail}"
  | .receiveFailed detail => .failed s!"carrier read failed: {detail}"
  | .tlsFailed error => .failed s!"TLS failure: {reprStr error}"
  | .cleanupFailed detail => .failed s!"cleanup failed: {detail}"
  | .protocolFailed failure => .protocol failure

/-- Map one multi-worker client failure onto the runtime-free transport seam. Client classes stay
distinct from the adapter's `TransportLeanin.Error`, and every detail is a bounded class message
that interpolates no URL, header value, request path, body, or credential. -/
def clientErrorOf : TransportLeanin.Client.Error → TransportError
  | .transport error => errorOf error
  | .protocolRefused refusal =>
      match refusal with
      | .unsupportedScheme scheme =>
          .unsupported s!"unsupported scheme: {scheme} (this adapter carries http and https)"
      | .unsupported preference security =>
          .unsupported
            s!"protocol preference {reprStr preference} is unsupported over {reprStr security}"
      | .reserved preference =>
          .unsupported s!"protocol preference {reprStr preference} is reserved"
  | .invalidH2ReceiveWindow detail =>
      .unsupported s!"invalid HTTP/2 receive window settings: {detail}"
  | .unresolvedDestination _ =>
      .unsupported "the request URL has no canonical http or https origin"
  | .wrongDestination _ _ =>
      .failed "the request or redirect hop differs from the configured destination origin"
  | .unboundContext =>
      .failed "no owner-lane context is available for the client operation"
  | .wrongWorker _ _ =>
      .failed "the client operation ran on a different worker lane than its owner"
  | .wrongExecutor =>
      .failed "the client owner lane belongs to a different executor"
  | .busy _ => .failed "the client is busy with another operation"
  | .closing => .failed "the client is closing"
  | .closed => .failed "the client is closed"
  | .drainDeadline => .failed "the client drain deadline expired"
  | .connectionLost _ => .failed "the connection was lost while carrying the request"
  | .goAwayUnprocessed _ =>
      .failed "the peer reported GOAWAY leaving the stream unprocessed"
  | .h2ResponseFrameBudgetExceeded limit =>
      .failed s!"HTTP/2 response frame budget exceeded: {limit} frames"
  | .streamProtocol _ =>
      .failed "the peer sent an invalid HTTP/2 protocol response"
  | .signer _ =>
      .failed "the request signer refused before any request byte was written"

/-- Map one whole-response session failure onto the runtime-free transport seam. A raw
`Location` value or a signer diagnostic is never copied into the detail. -/
def sessionFailureOf :
    Http.Session.Failure TransportLeanin.Client.Error → TransportError
  | .transport error => clientErrorOf error
  | .unsupportedLocation _ =>
      .failed "a response redirect Location value is not representable"
  | .invalidRetryBudget =>
      .failed "the client retry policy permits no first attempt"
  | .signer _ =>
      .failed "the request signer refused before any request byte was written"

/-- Map one stream refusal onto the runtime-free transport seam. A body bound keeps the engine's
typed wire refusal; an unsupported stream kind is an `unsupported` capability refusal. -/
private def streamRefusalOf : Http.Session.StreamRefusal → TransportError
  | .wrongWorker =>
      .failed "the stream operation ran on a different worker lane than its owner"
  | .unboundContext =>
      .failed "no owner-lane context is available for the stream operation"
  | .bodyTooLarge limit => .protocol (.wire (.bodyTooLarge limit))
  | .unsupportedLocation _ =>
      .failed "a response redirect Location value is not representable"
  | .unsupportedKind kind =>
      match kind with
      | .streaming =>
          .unsupported "non-retaining streaming is not supported by the selected protocol"
      | .duplex => .unsupported "duplex streaming is not supported by this adapter"
      | .subscription => .unsupported "subscription streams are not supported by this adapter"
      | .awaitOnly => .unsupported "the requested response-stream kind is not supported"

/-- Map one adapter stream failure onto the runtime-free transport seam. Cancellation and the
deadline keep the engine's own values; a thrown adapter diagnostic is bounded. -/
private def streamFailureOf :
    Http.Session.StreamFailure TransportLeanin.Client.Error → TransportError
  | .transport error => clientErrorOf error
  | .unsupported => .unsupported "the transport cannot carry this response stream"
  | .invalidRetryBudget =>
      .failed "the client retry policy permits no first attempt"
  | .cancelled => .protocol .cancelled
  | .deadline => .protocol .deadlineExpired
  | .adapterFailure _ =>
      .failed "the adapter failed while carrying the response stream"

/-- Map one stream-policy failure onto the runtime-free transport seam. -/
def streamPolicyErrorOf :
    Http.Session.StreamPolicyFailure TransportLeanin.Client.Error → TransportError
  | .stream failure => streamFailureOf failure
  | .refusal refusal => streamRefusalOf refusal
  | .deliveryFailed _ =>
      .failed "the response-stream delivery worker failed"

namespace Pooled

/-- Connection, bounds, and client configuration for a pooled multi-worker LeanIn transport. The
protocol preference defaults to HTTP/1.1. `maxBodyBytes` bounds buffered `Client.run` responses;
streaming uses a separate practical counting cap because the non-retaining policy counts delivered
  octets. `retainBody` defaults to `false`, so streaming is non-retaining; `true` makes the engine
  retain the response body, bounded by the configured stream bound. `coalesceChunkSize` opts into
  HTTP/2 DATA coalescing and is passed unchanged to
  `Http.Session.StreamOptions.coalesceChunkSize`; the default `none` is disabled, and upstream
  treats `none` and `some 0` as disabled and a positive value as enabled. `maxConnections` is the
  per-worker HTTP/1.1 connection limit, `pendingLimit` bounds each worker and destination's pending
  queue, and `drainDeadlineMs` bounds `Pooled.close`'s drain. `pool` is an optional caller-owned shared
`OriginPool`; its executor and lifetime must match. `telemetry` is the observer-agnostic telemetry
seam forwarded unchanged to `TransportLeanin.Client.Config.telemetry` (default `{}` is inert;
excluded from pool keys and sharing), and `destinationRole` is the optional bounded logical
destination role passed as `TransportLeanin.Client.CallOptions.destinationRole` on every
`Client.run` and `Client.openStream` call (default `none`; carried on telemetry records only;
excluded from pool keys and sharing). -/
structure Config where
  /-- Protocol preference consulted by the client. Defaults to HTTP/1.1. -/
  protocol : Http.Protocol.Preference := .http1
  /-- Connection-level TLS/mTLS/verification settings. -/
  tls : Http.Client.TlsConfig := {}
  /-- Wire head and trailer limits. -/
  limits : Http.Wire.Limits := {}
  /-- The most plaintext bytes one TLS read asks for. -/
  recvChunkSize : UInt64 := 65536
  /-- The total connect budget. -/
  connectTimeout : Std.Time.Millisecond.Offset :=
    Std.Time.Millisecond.Offset.ofNat 10000
  /-- The host resolver. -/
  resolver : LeanIn.Net.Resolver := LeanIn.Net.Resolver.default
  /-- Whole-response body bound for buffered `Client.run` responses. -/
  maxBodyBytes : Nat := Http.Wire.defaultMaxBodyBytes
  /-- Whether the engine retains a streamed response body. `false` (the default) streams without
  retaining; `true` retains the body, bounded by the configured stream bound. -/
  retainBody : Bool := false
  /-- Optional HTTP/2 DATA coalescing target in payload octets, passed unchanged to
  `Http.Session.StreamOptions.coalesceChunkSize`. The default `none` is disabled; upstream treats
  `none` and `some 0` as disabled and a positive value as enabled. -/
  coalesceChunkSize : Option Nat := none
  /-- The most HTTP/1.1 connections one worker opens per destination. -/
  maxConnections : Nat := 1
  /-- The bounded pending queue length per worker and destination. -/
  pendingLimit : Nat := 64
  /-- The finite drain deadline in milliseconds. -/
  drainDeadlineMs : Nat := 5000
  /-- Optional shared origin pool owned by the caller. -/
  pool : Option TransportLeanin.Client.OriginPool := none
  /-- Observer-agnostic telemetry seam forwarded unchanged to `TransportLeanin.Client.Config
  .telemetry`. The default `{}` is inert: no callback has an effect, no telemetry headers are
  prepared or injected, and request bytes, responses, and connection identity are unchanged.
  Telemetry is excluded from pool keys and connection sharing. -/
  telemetry : Http.Telemetry.Observer := {}
  /-- Optional bounded logical destination role, configured once for the pooled transport and
  passed on every `Client.run` and `Client.openStream` call as
  `TransportLeanin.Client.CallOptions.destinationRole`. The default `none` carries no role. The
  role is carried on telemetry records only and is excluded from pool keys and connection
  sharing. -/
  destinationRole : Option Http.Telemetry.DestinationRole := none

end Pooled

private structure PooledImpl where
  client : TransportLeanin.Client.Client
  controls : IO TransportLeanin.Controls
  executor : Sigma (fun cap : Nat => LeanIn.Runtime.Executor cap)
  workerCount : Nat
  maxConnections : Nat
  config : Pooled.Config
  nextWorker : Std.Mutex Nat
  closed : Std.Mutex Bool
  parent : Option Http.Telemetry.TraceContext := none

/-- An opaque multi-worker pooled LeanIn transport. Construct it with `Pooled.create`; no public
constructor or eliminator exposes the upstream client, executor, or configuration. -/
structure Pooled where
  private mk ::
  private impl : PooledImpl

/-- The pooled transport effect: `IO` with the opaque pooled transport supplied by `runPooled`. -/
abbrev PooledM : Type → Type := ReaderT Pooled IO

/-- Run one `PooledM` action with the supplied pooled transport. -/
def runPooled (pooled : Pooled) (action : PooledM α) : IO α :=
  action pooled

/-- Whether the calling thread is currently registered as a lane of `e`'s executor. -/
private def onOwnExecutorLane {cap : Nat} (e : LeanIn.Runtime.Executor cap) : IO Bool := do
  match ← LeanIn.Sched.LaneProvenance.currentLane? with
  | some (instanceId, _) =>
      pure (instanceId == LeanIn.Sched.Executor.ownerInstanceId e)
  | none => pure false

namespace Pooled

/-- Build a pooled multi-worker transport over `executor`. The client configuration sends one
request (no retry and no redirect following), carries no profile or signer, and passes the
configured protocol preference, connection/TLS/wire settings, body bound, pool limit, pending
limit, drain deadline, optional shared origin pool, telemetry observer, and destination role
(the latter passed as the trailing `CallOptions.destinationRole` on every `Client.run` and
`Client.openStream` call). No carrier is started; the caller runs its executor's carriers and
keeps them running until after `Pooled.close`. -/
def create {cap : Nat} (executor : LeanIn.Runtime.Executor cap)
    (config : Pooled.Config) (controls : IO TransportLeanin.Controls) :
    IO (Except TransportLeanin.Client.Error Pooled) := do
  let clientConfig : TransportLeanin.Client.Config := {
    connection := {
      protocol := config.protocol
      tls := config.tls
      limits := config.limits
      recvChunkSize := config.recvChunkSize
      connectTimeout := config.connectTimeout
      resolver := config.resolver }
    retry := { maxAttempts := 1 }
    redirectLimits := { maxRedirects := 0 }
    maxBodyBytes := config.maxBodyBytes
    maxConnections := config.maxConnections
    pendingLimit := config.pendingLimit
    drainDeadlineMs := config.drainDeadlineMs
    profile := none
    signer := none
    now := pure 0
    pool := config.pool
    telemetry := config.telemetry }
  match ← TransportLeanin.Client.Client.new executor clientConfig controls with
  | .error error => pure (.error error)
  | .ok client =>
      let nextWorker ← Std.Mutex.new (0 : Nat)
      let closed ← Std.Mutex.new false
      pure (.ok {
        impl := {
          client := client
          controls := controls
          executor := ⟨cap, executor⟩
          workerCount := LeanIn.Sched.Executor.workerCount executor
          maxConnections := config.maxConnections
          config := config
          nextWorker := nextWorker
          closed := closed
          parent := none } })

/-- Close the pooled transport. Calls `Client.close` on the calling thread, which must be an
unpinned task: the client marks itself closing, drains and closes every per-worker backend up to
the configured drain deadline, releases shared origin-pool references, and returns its first
typed close failure or `none` idempotently. A call from one of this executor's worker lanes is
refused typed as `.busy` by `Client.close` and leaves the client open. No carrier thread is
stopped. -/
def close (pooled : Pooled) : IO (Option TransportLeanin.Client.Error) := do
  let onLane ←
    match pooled.impl.executor with
    | ⟨_, e⟩ => onOwnExecutorLane e
  let outcome ← TransportLeanin.Client.Client.close pooled.impl.client
  unless onLane do
    pooled.impl.closed.atomically do
      set true
  pure outcome

/-- The number of worker lanes in the pooled transport's executor. -/
def workerCount (pooled : Pooled) : Nat := pooled.impl.workerCount

/-- The configured per-worker HTTP/1.1 connection limit. -/
def maxConnections (pooled : Pooled) : Nat := pooled.impl.maxConnections

/-- Return an immutable copy of `pooled` that carries `parent` as the explicit trace parent for
every subsequent buffered `Client.run` and streaming `Client.openStream` call. The copy shares
the upstream client, controls, executor, counters, and configuration; the original value keeps
its own parent. Passing `none` clears the explicit parent. -/
def withParent (pooled : Pooled) (parent : Option Http.Telemetry.TraceContext) : Pooled :=
  { pooled with impl := { pooled.impl with parent := parent } }

/-- The configured bounded logical destination role, or `none` when unset. -/
def destinationRole (pooled : Pooled) : Option Http.Telemetry.DestinationRole :=
  pooled.impl.config.destinationRole

end Pooled

private def laneRefusalDetail : String :=
  "a pooled transport operation must be called from an unpinned task, not one of the pooled executor's worker lanes"

/-- The next worker lane in round-robin order; the counter is mutex-protected so concurrent
callers spread across workers and worker 0 is not the sole lane. -/
private def chooseWorker (impl : PooledImpl) : IO Nat := do
  let count := impl.workerCount
  if count == 0 then
    pure 0
  else
    impl.nextWorker.atomically do
      let current ← get
      set (current + 1)
      pure (current % count)

/-- A bounded refusal when the pooled transport has been closed. -/
private def closedRefusal? (impl : PooledImpl) : IO (Option TransportError) := do
  let closed ← impl.closed.atomically do pure (← get)
  if closed then
    pure (some (.failed "the pooled transport is closed"))
  else
    pure none

/-- Run one owner-affine `Task.Async` action on `worker`'s pinned lane of `e` and block the
unpinned calling IO thread on a condition variable until the action settles. Only public LeanIn
runtime primitives build the pinned owner context. Callers refuse a call made from a lane of `e`
before entering here, so the waiting thread never occupies the lane it waits on. -/
private def runLaneIO {cap : Nat} {α : Type} (e : LeanIn.Runtime.Executor cap) (worker : Nat)
    (action : LeanIn.Task.Async α) : IO (Except IO.Error α) := do
  let state ← Std.Mutex.new (none : Option (Except IO.Error α))
  let cv ← Std.Condvar.new
  let token ← LeanIn.Task.Cancel.new
  let publish (outcome : Except IO.Error α) : IO Unit := do
    state.atomically do
      let current ← get
      if current.isNone then
        set (some outcome)
    cv.notifyAll
  let complete (outcome : Except IO.Error α) : IO Unit := publish outcome
  let guardItem (item : LeanIn.Task.Item) : LeanIn.Task.Item :=
    { item with act := fun firing => do
        try item.act firing
        catch error => complete (.error error) }
  let pushItem (item : LeanIn.Task.Item) : BaseIO Unit := do
    LeanIn.Sched.Executor.pushPinnedRaw e worker
      (LeanIn.Task.Item.sendable (guardItem item)).val
  let pushWake (item : LeanIn.Task.Item) :
      BaseIO LeanIn.Sched.Executor.PinnedAdmission := do
    LeanIn.Sched.Executor.tryPushPinnedRaw e worker
      (LeanIn.Task.Item.sendable (guardItem item)).val
  let bodyCtx : LeanIn.Task.Ctx :=
    LeanIn.Task.Ctx.at token
      (fun _ item => pushItem item)
      (fun item => pushItem item)
      (fun _ item => pushWake item)
      (LeanIn.Sched.Executor.ownerToken e) {} worker
      (some fun item => pushWake item)
      (some (LeanIn.Sched.Executor.ownerStop e
        (LeanIn.Sched.Executor.workerId e worker)))
      (LeanIn.Runtime.ownerIdentities e)
  let root : LeanIn.Task.Item :=
    LeanIn.Task.Item.ofIndexed (some token) (fun _ => do
      try
        action.step (fun value _ => complete (.ok value)) bodyCtx
      catch error => complete (.error error))
  match ← LeanIn.Sched.Executor.tryPushPinnedRaw e worker
      (LeanIn.Task.Item.sendable root).val with
  | .refused =>
      pure (.error (IO.userError "the pinned owner lane refused the operation"))
  | .accepted =>
      state.atomicallyOnce cv (pred := do return (← get).isSome) (k := pure ())
      match ← state.atomically do pure (← get) with
      | some outcome => pure outcome
      | none => pure (.error (IO.userError "the pinned owner lane did not settle"))

/-- The practical counting cap for streaming. Upstream's non-retaining policy counts every
delivered octet against `maxBodyBytes` even without retaining it, and a retaining stream bounds its
retained body by the same option; `StreamOptions` has no unbounded choice, so `2^63 - 1` keeps the
buffered `Pooled.Config.maxBodyBytes` bound from rejecting a large streamed body. A body larger
than this finite cap is refused typed. -/
private def streamingBodyBound : Nat := 9223372036854775807

/-- Whether the caller-supplied stop task has fired, reading its token flag and its completion cell
without blocking. -/
private def stopTaskFired (stop : LeanIn.Task.Task Unit) : IO Bool := do
  if ← LeanIn.Task.Cancel.isSet stop.token then
    pure true
  else
    pure ((← LeanIn.Task.Join.value? stop.cell).isSome)

/-- Cancel a stream handle on its opening worker lane through a placed task, then wait for that
cancellation before returning. The placement targets the exact owner worker so the handle's owner
check accepts it. If the lane refuses the placement because the executor is stopping, the current
step may still be the owner lane during stop drain, so the owner-checked cancel is attempted
directly and the cancellation outcome is preserved either way. -/
private def cancelHandleOnOwner {cap : Nat} (e : LeanIn.Runtime.Executor cap) (worker : Nat)
    (handle : TransportLeanin.Client.StreamHandle) : LeanIn.Task.Async Unit := do
  let cancelAction : LeanIn.Task.Async Unit := do
    let _ ← TransportLeanin.Client.StreamHandle.cancel handle
    pure ()
  let placed ← LeanIn.Task.Async.ofIO (LeanIn.Runtime.Spawn.spawnOn e worker cancelAction)
  match placed with
  | .ok task =>
      let _ ← LeanIn.Task.Async.await task
      pure ()
  | .error _ =>
      let _ ← TransportLeanin.Client.StreamHandle.cancel handle
      pure ()

/-- Which arm of one stream-pull race settled: the owner-bound `next?` call or the exchange's
caller stop task. -/
private inductive StreamStepRace where
  | resumed
    (outcome : Except (Http.Session.StreamPolicyFailure TransportLeanin.Client.Error)
      (Option Http.Session.StreamEvent))
  | stopped

/-- Pull one stream event while racing the caller's stop task. A normal outcome cancels the stop
waiter so a completed pull leaves no waiter registered on the caller's stop cell. When stop wins,
the abandoned `next?` child is cancelled, the handle is cancelled on its opening worker lane, and
the pull returns `.protocol .cancelled`. -/
private def nextWithStop {cap : Nat} (e : LeanIn.Runtime.Executor cap) (worker : Nat)
    (stop : LeanIn.Task.Task Unit) (handle : TransportLeanin.Client.StreamHandle) :
    LeanIn.Task.Async
      (Except TransportError (Option Http.Session.StreamEvent)) := do
  let nextChild ← LeanIn.Task.Async.spawn (do
    let outcome ← TransportLeanin.Client.StreamHandle.next? handle
    pure (StreamStepRace.resumed outcome))
  let stopChild ← LeanIn.Task.Async.spawn (do
    let _ ← LeanIn.Task.Async.await stop
    pure StreamStepRace.stopped)
  let (winner, result) ← LeanIn.Task.select nextChild [stopChild]
  let push ← LeanIn.Task.Async.resumeShared
  match winner with
  | 0 =>
      let _ ← LeanIn.Task.Async.ofIO
        (LeanIn.Task.Task.cancel stopChild push StreamStepRace.stopped)
      match result with
      | .resumed outcome =>
          match outcome with
          | .error failure => pure (.error (streamPolicyErrorOf failure))
          | .ok event => pure (.ok event)
      | .stopped => pure (.error (.protocol .cancelled))
  | _ =>
      let _ ← LeanIn.Task.Async.ofIO
        (LeanIn.Task.Task.cancel nextChild push StreamStepRace.stopped)
      cancelHandleOnOwner e worker handle
      pure (.error (.protocol .cancelled))

/-- Map one stream event after the head onto the seam's stream piece vocabulary. `.end` and `none`
both complete the stream; a repeated head or an unexpected message payload is a bounded failed
exchange. -/
private def streamEventPiece (event : Http.Session.StreamEvent) :
    Except TransportError (Option Http.StreamPiece) :=
  match event with
  | .data bytes => .ok (some (.data bytes))
  | .piece (.data bytes) => .ok (some (.data bytes))
  | .trailers fields => .ok (some (.trailers fields))
  | .piece (.trailers fields) => .ok (some (.trailers fields))
  | .end => .ok none
  | .head _ =>
      .error (.failed "the response stream delivered a response head after its first head")
  | .message _ =>
      .error (.failed "the response stream delivered an unexpected message payload")

/-- Description of an unexpected first stream event before the response head. -/
private def firstEventFailure : Http.Session.StreamEvent → String
  | .head _ => "the response stream delivered a second response head"
  | .data _ => "the response stream delivered body data before its response head"
  | .trailers _ => "the response stream delivered trailers before its response head"
  | .piece _ => "the response stream delivered a body piece before its response head"
  | .message _ => "the response stream delivered a message payload before its response head"
  | .end => "the response stream ended without a response head"

/-- Open one `.streaming` response according to `retainBody` and consume its first event,
requiring the response head. An already-signalled caller stop refuses before any request byte, and
a stop that fires after the handle exists cancels it on its owner lane and reports
`.protocol .cancelled`. A stop that wins the head pull is handled by `nextWithStop`; on any failure
or non-head event the handle is cancelled best-effort. -/
private def openStreaming {cap : Nat} (e : LeanIn.Runtime.Executor cap) (worker : Nat)
    (client : TransportLeanin.Client.Client) (request : Http.Request)
    (stop : LeanIn.Task.Task Unit) (retainBody : Bool) (coalesceChunkSize : Option Nat)
    (parent : Option Http.Telemetry.TraceContext)
    (destinationRole : Option Http.Telemetry.DestinationRole) :
    LeanIn.Task.Async
      (Except TransportError
        (TransportLeanin.Client.StreamHandle × Http.StreamResponse)) := do
  if ← LeanIn.Task.Async.ofIO (stopTaskFired stop) then
    pure (.error (.protocol .cancelled))
  else do
    let options : Http.Session.StreamOptions :=
      { followRedirects := false
        maxBodyBytes := some streamingBodyBound
        retainBody := retainBody
        coalesceChunkSize := coalesceChunkSize }
    match ← TransportLeanin.Client.Client.openStream client request .streaming options
        { parent := parent, destinationRole := destinationRole } with
    | .error failure => pure (.error (streamPolicyErrorOf failure))
    | .ok handle =>
        if ← LeanIn.Task.Async.ofIO (stopTaskFired stop) then do
          cancelHandleOnOwner e worker handle
          pure (.error (.protocol .cancelled))
        else
          match ← nextWithStop e worker stop handle with
          | .error error => do
              let _ ← TransportLeanin.Client.StreamHandle.cancel handle
              pure (.error error)
          | .ok none => do
              let _ ← TransportLeanin.Client.StreamHandle.cancel handle
              pure (.error (.failed "the response stream ended without a response head"))
          | .ok (some (.head response)) =>
              if ← LeanIn.Task.Async.ofIO (stopTaskFired stop) then do
                cancelHandleOnOwner e worker handle
                pure (.error (.protocol .cancelled))
              else
                pure (.ok (handle, response))
          | .ok (some event) => do
              let _ ← TransportLeanin.Client.StreamHandle.cancel handle
              pure (.error (.failed (firstEventFailure event)))

/-- One buffered request through `Client.run` on a round-robin worker lane. -/
private def bufferedPooled (pooled : Pooled) (request : Http.Request) :
    IO (Except TransportError Http.Response) := do
  let impl := pooled.impl
  match ← closedRefusal? impl with
  | some error => pure (.error error)
  | none =>
      match impl.executor with
      | ⟨_, e⟩ =>
          if ← onOwnExecutorLane e then
            pure (.error (.failed laneRefusalDetail))
          else do
            let controls ← impl.controls
            if ← stopTaskFired controls.stop then
              pure (.error (.protocol .cancelled))
            else do
              let worker ← chooseWorker impl
              let action : LeanIn.Task.Async (Except TransportError Http.Response) := do
                if ← LeanIn.Task.Async.ofIO (stopTaskFired controls.stop) then
                  pure (.error (.protocol .cancelled))
                else
                  match ← TransportLeanin.Client.Client.run impl.client request
                      { parent := impl.parent,
                        destinationRole := impl.config.destinationRole } with
                  | .error failure => pure (.error (sessionFailureOf failure))
                  | .ok response => pure (.ok response)
              match ← runLaneIO e worker action with
              | .error _ =>
                  pure (.error
                    (.failed "the pooled transport worker lane refused or failed the operation"))
              | .ok outcome => pure outcome

/-- Pull the next stream event on the handle's opening worker lane and map it onto the seam's
stream piece vocabulary, racing the call against the exchange's caller stop task. `.end` and
`none` both complete the stream; a repeated head or an unexpected message payload is a bounded
failed exchange. A terminal end finalizes the stream once with `StreamHandle.await` on the same
owner lane before returning `none`; an await failure is mapped through
`streamPolicyErrorOf`. Once finalized, a repeated pull returns `none` without consulting the
handle again. -/
private def streamNext (impl : PooledImpl) (worker : Nat)
    (handle : TransportLeanin.Client.StreamHandle) (stop : LeanIn.Task.Task Unit)
    (finalized : IO.Ref Bool) :
    IO (Except TransportError (Option Http.StreamPiece)) := do
  match ← closedRefusal? impl with
  | some error => pure (.error error)
  | none =>
      match impl.executor with
      | ⟨_, e⟩ =>
          if ← onOwnExecutorLane e then
            pure (.error (.failed laneRefusalDetail))
          else do
            let action :
                LeanIn.Task.Async (Except TransportError (Option Http.StreamPiece)) := do
              if ← LeanIn.Task.Async.ofIO (finalized.get) then
                pure (.ok none)
              else if ← LeanIn.Task.Async.ofIO (stopTaskFired stop) then do
                cancelHandleOnOwner e worker handle
                pure (.error (.protocol .cancelled))
              else
                let finish :
                    LeanIn.Task.Async (Except TransportError (Option Http.StreamPiece)) := do
                  match ← TransportLeanin.Client.StreamHandle.await handle with
                  | .error failure =>
                      let _ ← LeanIn.Task.Async.ofIO (finalized.set true)
                      pure (.error (streamPolicyErrorOf failure))
                  | .ok _ =>
                      let _ ← LeanIn.Task.Async.ofIO (finalized.set true)
                      pure (.ok none)
                match ← nextWithStop e worker stop handle with
                | .error error => pure (.error error)
                | .ok none => finish
                | .ok (some event) =>
                    match streamEventPiece event with
                    | .error error => pure (.error error)
                    | .ok none => finish
                    | .ok (some piece) => pure (.ok (some piece))
            match ← runLaneIO e worker action with
            | .error _ =>
                pure (.error
                  (.failed "the pooled transport worker lane refused or failed the stream read"))
            | .ok outcome => pure outcome

/-- Cancel the stream handle on its opening worker lane. Cancellation is idempotent upstream: an
abandoned stream closes its carrier, while a normally drained stream returns its carrier for
reuse. Close is best effort and has no error channel; a call from the pooled executor's own lane
returns without blocking. -/
private def streamClose (impl : PooledImpl) (worker : Nat)
    (handle : TransportLeanin.Client.StreamHandle) : IO Unit := do
  let closed ← impl.closed.atomically do pure (← get)
  if closed then
    pure ()
  else
    match impl.executor with
    | ⟨_, e⟩ =>
        if ← onOwnExecutorLane e then
          pure ()
        else do
          let action : LeanIn.Task.Async Unit := do
            let _ ← TransportLeanin.Client.StreamHandle.cancel handle
            pure ()
          let _ ← runLaneIO e worker action
          pure ()

/-- Open one streaming response on a round-robin worker lane using the pooled configuration's
retention setting and bind its handle to that opening worker for every later operation. -/
private def streamingPooled (pooled : Pooled) (request : Http.Request) :
    IO (Except TransportError (Blob.Stream PooledM)) := do
  let impl := pooled.impl
  match ← closedRefusal? impl with
  | some error => pure (.error error)
  | none =>
      match impl.executor with
      | ⟨_, e⟩ =>
          if ← onOwnExecutorLane e then
            pure (.error (.failed laneRefusalDetail))
          else do
            let controls ← impl.controls
            if ← stopTaskFired controls.stop then
              pure (.error (.protocol .cancelled))
            else do
              let worker ← chooseWorker impl
              match ← runLaneIO e worker
                  (openStreaming e worker impl.client request controls.stop
                    impl.config.retainBody impl.config.coalesceChunkSize impl.parent
                    impl.config.destinationRole) with
              | .error _ =>
                  pure (.error
                    (.failed "the pooled transport worker lane refused or failed the stream open"))
              | .ok (.error error) => pure (.error error)
              | .ok (.ok (handle, response)) =>
                  let finalized ← IO.mkRef false
                  pure (.ok
                    { response := response
                      next := fun _ => streamNext impl worker handle controls.stop finalized
                      close := fun _ => streamClose impl worker handle })

/-- The pooled capability. `buffered` runs one request through `Client.run` under the configured
body bound; `streaming` opens one stream with the configured retention setting and maps its head,
pieces, and completion. -/
instance : Blob.Transport PooledM where
  buffered request := fun pooled => bufferedPooled pooled request
  streaming request := fun pooled => streamingPooled pooled request

end Blob.Transport.Leanin
