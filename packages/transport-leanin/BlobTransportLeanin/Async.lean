/-
  The async `Blob.Transport` over `TransportLeanin.Client` on a caller-supplied `Executor`.

  An `Async` value is opaque: it carries an upstream `TransportLeanin.Client.Client`, the
  configured worker count, and the resolved configuration, and exposes no eliminator over the
  client or its configuration. A caller builds it with `Async.create` over an executor whose
  carriers the caller owns and runs, and closes it with `Async.close`. No carrier loop, timer,
  background task, thread, or blocking bridge is started or owned here: the client operation runs
  on the current owner lane of the caller's executor, so `buffered`, `streaming`, and the stream
  operations are `Task.EAsync TransportError` computations that the caller awaits inside a task
  running on one of its executor's lanes.

  `buffered` dispatches through `Client.run`, so `Async.Config.maxBodyBytes` bounds the assembled
  response and the client sends one request with no automatic retry or redirect following.
  `streaming` dispatches through `Client.openStream` with a `.streaming` request,
  `StreamOptions.retainBody := Async.Config.retainBody`, and
  `StreamOptions.coalesceChunkSize := Async.Config.coalesceChunkSize`; it pulls the response head
  before returning. With the default `retainBody := false` the stream is non-retaining: `next`
  yields non-empty data pieces and trailer sections in wire order and `none` at completion; a
  `none` completion finalizes the drained stream once with `StreamHandle.await` on the opening
  owner lane (emitting `onAttempt` and the terminal response on `onClientComplete` when telemetry
  is configured), while `close` before drain cancels the handle on the opening owner lane.
  Because upstream's non-retaining policy
  counts delivered body octets against the stream's `maxBodyBytes` even when it retains none, and
  a retaining stream bounds its retained body by the same option, streaming uses the documented
  practical counting cap `streamingBodyBound` (`2^63 - 1`) rather than
  `Async.Config.maxBodyBytes`; the buffered configuration still bounds `Client.run` responses.

  `Async.close` delegates to `Client.close` and must be called from an unpinned task: the client
  marks itself closing, drains and closes every per-worker backend up to the configured drain
  deadline, and returns its first typed close failure or `none` idempotently. A call from one of
  the executor's own worker lanes is refused typed as `.busy` and leaves the client open. No
  carrier is stopped and there is no idle-eviction sweep. Header, URL, path, body, and credential
  material is never interpolated into a mapped failure detail.

  `Async.Config.telemetry` is forwarded unchanged to `TransportLeanin.Client.Config.telemetry`;
  its default `{}` is inert, and telemetry is excluded from pool keys and connection sharing.
  `Async.Config.destinationRole` is configured once for the async transport and passed as
  `TransportLeanin.Client.CallOptions.destinationRole` on every `Client.run` and
  `Client.openStream` call; the role is record-only on telemetry records and is excluded from
  pool keys and connection sharing. Because `buffered` and `streaming` run on the caller's owner
  lane, ambient `Task.Local` parenting is captured upstream on these caller-lane calls.
-/
import Blob.Transport
import BlobTransportLeanin.Pooled
import Http.Client.Config
import Http.Protocol
import Http.Session
import Http.Session.Transport
import Http.Telemetry
import Http.Wire.Types
import LeanIn.Runtime.Basic
import LeanIn.Sched.Executor
import LeanIn.Task.Basic
import LeanIn.Task.Error
import TransportLeanin
import TransportLeanin.Config
import TransportLeanin.Client
import TransportLeanin.Client.Config
import TransportLeanin.Client.Error

namespace Blob.Transport.Leanin

open Blob (TransportError)

namespace Async

/-- Connection, bounds, and client configuration for an async LeanIn transport. The protocol
preference defaults to HTTP/1.1. `maxBodyBytes` bounds buffered `Client.run` responses; streaming
uses a separate practical counting cap because the non-retaining policy counts delivered
octets. `retainBody` defaults to `false`, so streaming is non-retaining; `true` makes the engine
retain the response body, bounded by the configured stream bound. `coalesceChunkSize` opts into
HTTP/2 DATA coalescing and is passed unchanged to
`Http.Session.StreamOptions.coalesceChunkSize`; the default `none` is disabled, and upstream
treats `none` and `some 0` as disabled and a positive value as enabled. `maxConnections` is the
  per-worker HTTP/1.1 connection limit, `pendingLimit` bounds each worker and destination's pending
  queue, and `drainDeadlineMs` bounds `Async.close`'s drain. `pool` is an optional caller-owned
  shared `OriginPool`; its executor and lifetime must match. `telemetry` is the observer-agnostic
  telemetry seam forwarded unchanged to `TransportLeanin.Client.Config.telemetry` (default `{}`
  is inert; excluded from pool keys and sharing), and `destinationRole` is the optional bounded
  logical destination role passed as `TransportLeanin.Client.CallOptions.destinationRole` on
  every `Client.run` and `Client.openStream` call (default `none`; carried on telemetry records
  only; excluded from pool keys and sharing). -/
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
  /-- Optional bounded logical destination role, configured once for the async transport and
  passed on every `Client.run` and `Client.openStream` call as
  `TransportLeanin.Client.CallOptions.destinationRole`. The default `none` carries no role. The
  role is carried on telemetry records only and is excluded from pool keys and connection
  sharing. -/
  destinationRole : Option Http.Telemetry.DestinationRole := none

end Async

private structure AsyncImpl where
  client : TransportLeanin.Client.Client
  workerCount : Nat
  config : Async.Config

private structure AsyncSpec where
  ty : Type
  ofImpl : AsyncImpl → ty
  toImpl : ty → AsyncImpl

private def asyncSpecImpl : AsyncSpec where
  ty := AsyncImpl
  ofImpl := id
  toImpl := id

private opaque asyncSpec : AsyncSpec := asyncSpecImpl

/-- An opaque async LeanIn transport. Construct it with `Async.create`; no public constructor or
eliminator exposes the upstream client or configuration. -/
def Async : Type := asyncSpec.ty

private def mkAsync (impl : AsyncImpl) : Async :=
  asyncSpec.ofImpl impl

private def asyncImpl (transport : Async) : AsyncImpl :=
  asyncSpec.toImpl transport

/-- The async transport effect: `Task.EAsync TransportError` with the opaque transport supplied
by `runAsync`. It runs on the current owner lane of the caller's executor and starts nothing. -/
abbrev AsyncM : Type → Type := ReaderT Async (LeanIn.Task.EAsync TransportError)

/-- Run one `AsyncM` action with the supplied async transport. The action is a
`Task.EAsync TransportError` computation; the caller awaits it inside a task running on a lane
of the transport's executor. -/
def runAsync (transport : Async) (action : AsyncM α) :
    LeanIn.Task.EAsync TransportError α :=
  action transport

/-- The practical counting cap for streaming. Upstream's non-retaining policy counts every
delivered octet against `maxBodyBytes` even without retaining it, and a retaining stream bounds
its retained body by the same option; `StreamOptions` has no unbounded choice, so `2^63 - 1`
keeps the buffered `Async.Config.maxBodyBytes` bound from rejecting a large streamed body. A
body larger than this finite cap is refused typed. -/
private def streamingBodyBound : Nat := 9223372036854775807

/-- Map one stream event after the head onto the seam's stream piece vocabulary. `.end` and
`none` both complete the stream; a repeated head or an unexpected message payload is a bounded
failed exchange. -/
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

/-- Cancel a stream handle on the current (opening) lane, discarding its outcome so a best-effort
cleanup cannot replace the typed failure that caused it. -/
private def cancelBestEffort (handle : TransportLeanin.Client.StreamHandle) :
    LeanIn.Task.EAsync TransportError Unit :=
  LeanIn.Task.EAsync.ofAsync do
    let _ ← TransportLeanin.Client.StreamHandle.cancel handle
    pure ()

/-- One buffered request through `Client.run` on the current owner lane. -/
private def bufferedOp (request : Http.Request) :
    AsyncM (Except TransportError Http.Response) :=
  fun transport => do
    let outcome ← LeanIn.Task.EAsync.ofAsync
      (TransportLeanin.Client.Client.run (asyncImpl transport).client request
        { destinationRole := (asyncImpl transport).config.destinationRole })
    match outcome with
    | .error failure => pure (.error (sessionFailureOf failure))
    | .ok response => pure (.ok response)

/-- Lift one `IO` action into the typed async effect. -/
private def eio {α : Type} (act : IO α) :
    LeanIn.Task.EAsync TransportError α :=
  LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO act)

/-- Pull the next stream event through the owner-checked `StreamHandle.next?` and map it onto the
seam's stream piece vocabulary. `.end` and `none` both complete the stream; a repeated head or an
unexpected message payload is a bounded failed exchange. A terminal end finalizes the stream once
with `StreamHandle.await` on the same owner lane before returning `none`; an await failure is
mapped through `streamPolicyErrorOf`. Once finalized, a repeated pull returns `none` without
consulting the handle again. -/
private def streamNextOp (handle : TransportLeanin.Client.StreamHandle)
    (finalized : IO.Ref Bool) :
    AsyncM (Except TransportError (Option Http.StreamPiece)) :=
  fun _ => do
    let already ← eio finalized.get
    if already then
      pure (.ok none)
    else
      let finish : LeanIn.Task.EAsync TransportError
          (Except TransportError (Option Http.StreamPiece)) := do
        let awaited ← LeanIn.Task.EAsync.ofAsync
          (TransportLeanin.Client.StreamHandle.await handle)
        match awaited with
        | .error failure =>
            let _ ← eio (finalized.set true)
            pure (.error (streamPolicyErrorOf failure))
        | .ok _ =>
            let _ ← eio (finalized.set true)
            pure (.ok none)
      let outcome ← LeanIn.Task.EAsync.ofAsync
        (TransportLeanin.Client.StreamHandle.next? handle)
      match outcome with
      | .error failure => pure (.error (streamPolicyErrorOf failure))
      | .ok none => finish
      | .ok (some event) =>
          match streamEventPiece event with
          | .error error => pure (.error error)
          | .ok none => finish
          | .ok (some piece) => pure (.ok (some piece))

/-- Cancel the stream handle through the owner-checked `StreamHandle.cancel`. The seam gives
`close` no error slot, so a cancel refusal or failure is raised through the effect error channel
rather than discarded. -/
private def streamCloseOp (handle : TransportLeanin.Client.StreamHandle) : AsyncM Unit :=
  fun _ => do
    let outcome ← LeanIn.Task.EAsync.ofAsync
      (TransportLeanin.Client.StreamHandle.cancel handle)
    match outcome with
    | .error failure => throw (streamPolicyErrorOf failure)
    | .ok () => pure ()

/-- Open one `.streaming` response according to the configuration's `retainBody` and
`coalesceChunkSize`, and pull its response head before returning. On a head-pull failure or a
non-head first event the handle is cancelled best-effort on the same lane without replacing the
typed failure. -/
private def streamingOp (request : Http.Request) :
    AsyncM (Except TransportError (Blob.Stream AsyncM)) :=
  fun transport => do
    let impl := asyncImpl transport
    let options : Http.Session.StreamOptions :=
      { followRedirects := false
        maxBodyBytes := some streamingBodyBound
        retainBody := impl.config.retainBody
        coalesceChunkSize := impl.config.coalesceChunkSize }
    let opened ← LeanIn.Task.EAsync.ofAsync
      (TransportLeanin.Client.Client.openStream impl.client request .streaming options
        { destinationRole := impl.config.destinationRole })
    match opened with
    | .error failure => pure (.error (streamPolicyErrorOf failure))
    | .ok handle =>
        let head ← LeanIn.Task.EAsync.ofAsync
          (TransportLeanin.Client.StreamHandle.next? handle)
        match head with
        | .error failure => do
            let _ ← cancelBestEffort handle
            pure (.error (streamPolicyErrorOf failure))
        | .ok none => do
            let _ ← cancelBestEffort handle
            pure (.error (.failed "the response stream ended without a response head"))
        | .ok (some (.head response)) =>
            let finalized ← eio (IO.mkRef false)
            pure (.ok
              { response := response
                next := streamNextOp handle finalized
                close := streamCloseOp handle })
        | .ok (some event) => do
            let _ ← cancelBestEffort handle
            pure (.error (.failed (firstEventFailure event)))

namespace Async

/-- Build an async transport over `executor`. The client configuration sends one request (no
retry and no redirect following), carries no profile or signer, and passes the configured
protocol preference, connection/TLS/wire settings, body bound, pool limit, pending limit, drain
deadline, optional shared origin pool, telemetry observer, and destination role (the latter
passed as the trailing `CallOptions.destinationRole` on every `Client.run` and
`Client.openStream` call). No carrier is started; the caller runs its executor's carriers and
keeps them running until after `Async.close`. -/
def create {cap : Nat} (executor : LeanIn.Runtime.Executor cap)
    (config : Async.Config) (controls : IO TransportLeanin.Controls) :
    IO (Except TransportLeanin.Client.Error Async) := do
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
      pure (.ok (mkAsync {
        client := client
        workerCount := LeanIn.Sched.Executor.workerCount executor
        config := config }))

/-- Close the async transport. Calls `Client.close` on the calling thread, which must be an
unpinned task: the client marks itself closing, drains and closes every per-worker backend up to
the configured drain deadline, releases shared origin-pool references, and returns its first
typed close failure or `none` idempotently. A call from one of this executor's worker lanes is
refused typed as `.busy` by `Client.close` and leaves the client open. No carrier thread is
stopped. -/
def close (transport : Async) : IO (Option TransportLeanin.Client.Error) :=
  TransportLeanin.Client.Client.close (asyncImpl transport).client

/-- The number of worker lanes in the async transport's executor. -/
def workerCount (transport : Async) : Nat :=
  (asyncImpl transport).workerCount

/-- The configured per-worker HTTP/1.1 connection limit. -/
def maxConnections (transport : Async) : Nat :=
  (asyncImpl transport).config.maxConnections

/-- Whether the engine retains a streamed response body. -/
def retainBody (transport : Async) : Bool :=
  (asyncImpl transport).config.retainBody

/-- The configured HTTP/2 DATA coalescing target, passed unchanged to the stream options. -/
def coalesceChunkSize (transport : Async) : Option Nat :=
  (asyncImpl transport).config.coalesceChunkSize

end Async

/-- The async capability. `buffered` runs one request through `Client.run` under the configured
body bound; `streaming` opens one stream with the configured retention and coalescing settings
and maps its head, pieces, and completion. -/
instance : Blob.Transport AsyncM where
  buffered request := bufferedOp request
  streaming request := streamingOp request

end Blob.Transport.Leanin
