/-
  The pooled HTTP/1.1 `Blob.Transport` over LeanIn's `Task.EAsync`, backed by the public
  sc-http-lean v0.28.0 pool route (`TransportLeanin.pooledPool` / `sharedPooledPool` and
  `Http.Session.Pool.sendBounded` / `sendStream`).

  A `Pooled` value is opaque: it carries the upstream pool and the configured whole-response body
  bound (`TransportLeanin.Config.limits.maxBodyBytes`), and exposes no eliminator over the pool
  carrier. A caller builds it with `Pooled.create` (the owner-local `pooledPool` route: the
  carrier loop and executor are caller-owned, every operation and resumed step runs on the
  calling thread's loop, and the loop must outlive the pool) or `Pooled.createShared` (the
  additive shared route, which pins pool work to worker 0 while the application drives worker 0
  and the loop), and runs the effect with `runPooled`. `Pooled.sweep` forwards the pool's
  explicit whole-pool idle-expiry pass; the pool runs no timer or background task.

  `buffered` uses `sendBounded` under the stored `maxBodyBytes` bound, so an over-limit body is
  refused with the wire's typed `bodyTooLarge limit` rather than assembled. `streaming` uses
  `sendStream` and forwards each `Http.StreamPiece` unchanged: the response head is delivered
  before any body piece, `next` returns body data and trailer sections in arrival order and
  `none` after completion, and `close` forwards to the pool stream's close. The adapter adds no
  buffering, no piece retention, and no second HTTP model. The pool returns a carrier to its idle
  bucket only after a completed read and closes it on an early close.
-/
import Blob.Transport
import Http.Session.Pool
import TransportLeanin
import TransportLeanin.Config
import TransportLeanin.Pool
import LeanIn.Runtime.Io
import LeanIn.Sched.Executor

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

private structure PooledImpl where
  pool : Http.Session.Pool TransportLeanin.Connection TransportLeanin.Error
  maxBodyBytes : Nat

/-- An opaque pooled LeanIn transport. Construct it with `Pooled.create` or
`Pooled.createShared`; no public constructor or eliminator exposes the upstream pool carrier. -/
structure Pooled where
  private mk ::
  private impl : PooledImpl

/-- The pooled transport effect: `IO` with the opaque pool supplied by `runPooled`. -/
abbrev PooledM : Type → Type := ReaderT Pooled IO

/-- Run one `PooledM` action with the supplied pooled transport. -/
def runPooled (pooled : Pooled) (action : PooledM α) : IO α :=
  action pooled

namespace Pooled

/-- Build the owner-local pooled transport over `TransportLeanin.pooledPool`. The caller owns the
carrier loop and executor; every pool operation and resumed step runs on the calling thread's
loop, the loop must outlive the pool, and the controls factory supplies each exchange's runtime
seams. The stored `limits.maxBodyBytes` bounds every `buffered` response. -/
def create {cap : Nat}
    (poolConfig : Http.Session.Pool.Config TransportLeanin.Error)
    (config : TransportLeanin.Config)
    (executor : LeanIn.Runtime.Executor cap)
    (lp : LeanIn.Runtime.Io.CarrierLoop)
    (controls : IO TransportLeanin.Controls) : IO Pooled := do
  let pool ← TransportLeanin.pooledPool poolConfig config executor lp controls
  pure { impl := { pool := pool, maxBodyBytes := config.limits.maxBodyBytes } }

/-- Build the additive shared pooled transport over `TransportLeanin.sharedPooledPool`. On the
supplied loop's owner thread it behaves like `create`; a caller that owns no carrier loop blocks
on worker 0 while the application keeps driving worker 0 and the loop. The pool runs no timer or
background task. -/
def createShared {cap : Nat}
    (poolConfig : Http.Session.Pool.Config TransportLeanin.Error)
    (config : TransportLeanin.Config)
    (executor : LeanIn.Runtime.Executor cap)
    (lp : LeanIn.Runtime.Io.CarrierLoop)
    (controls : IO TransportLeanin.Controls) : IO Pooled := do
  let pool ← TransportLeanin.sharedPooledPool poolConfig config executor lp controls
  pure { impl := { pool := pool, maxBodyBytes := config.limits.maxBodyBytes } }

/-- Run one explicit whole-pool idle-expiry pass, forwarding `Http.Session.Pool.sweep`. -/
def sweep (pooled : Pooled) : IO Unit :=
  Http.Session.Pool.sweep pooled.impl.pool

end Pooled

private def poolOf (pooled : Pooled) :
    Http.Session.Pool TransportLeanin.Connection TransportLeanin.Error :=
  pooled.impl.pool

private def maxBodyBytesOf (pooled : Pooled) : Nat :=
  pooled.impl.maxBodyBytes

/-- The pooled capability. `buffered` assembles under the configured `maxBodyBytes` bound via
`sendBounded`; `streaming` forwards the pool stream's head, pieces, and close unchanged. -/
instance : Blob.Transport PooledM where
  buffered request := fun pooled => do
    match ← Http.Session.Pool.sendBounded (poolOf pooled) request (maxBodyBytesOf pooled) with
    | .ok response => pure (.ok response)
    | .error (.error error) => pure (.error (errorOf error))
    | .error .cannotEnforceBodyBound =>
        pure (.error (.unsupported
          "the pooled LeanIn carrier cannot enforce a response-body bound"))
  streaming request := fun pooled => do
    match ← Http.Session.Pool.sendStream (poolOf pooled) request with
    | .error error => pure (.error (errorOf error))
    | .ok stream =>
        pure (.ok
          { response := stream.head
            next := fun _ => do
              match ← stream.read? with
              | .ok outcome => pure (.ok outcome)
              | .error error => pure (.error (errorOf error))
            close := fun _ => stream.close })

end Blob.Transport.Leanin
