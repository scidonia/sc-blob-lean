/-
  The configured `Blob.Transport` effect over LeanIn's `Task.EAsync`.

  The adapter is `TransportLeanin`: `openExchange` resolves and connects the request's authority
  and writes the request head before a source-backed body is first pulled;
  `Exchange.nextEventWhileSending` advances that source beside the response read and delivers the
  final head followed by body pieces and trailers, and `Exchange.close` releases the carrier.
  This module maps that shape onto the runtime-free `Blob.Transport` capability without
  inventing a second HTTP model.

  For a source-backed upload sent through `buffered`, a final response that arrives before the
  request body source is exhausted ends the source: no later source pull or transport write starts,
  though a step already admitted may finish with its result discarded. The buffered drain stops at
  the response terminal event without making the later pull that would report the abandoned
  source's typed `sendFailed`, so it returns the response. `streaming` exposes the live response
  body: `response` is the final head, and `next` yields body pieces and trailers in engine order
  before returning `none` at the terminal event. This describes response-body observation only; it
  makes no claim about early-response handling of a source-backed upload through `streaming`.

  A LeanIn exchange is configured by both its `Config` (bounds, connect timeout, client kind,
  resolver, protocol preference, TLS trust and ALPN, read geometry) and the caller's `Controls`
  (hooks, clock, stop token, relative per-read bound), so the effect is
  `ReaderT (Config × Controls) EA`, where `EA` is the adapter's own `Task.EAsync Error`. The
  class does not change: an adapter failure is caught at the class boundary and returned as
  `Except TransportError` with the seam's error value. The stream's `close` keeps the effect's
  error channel, because releasing the carrier is an adapter operation rather than a response
  mapping.

  Carrier-loop ownership belongs to the caller. With the default `Config.clientKind := .pinned`
  the adapter's TCP client is owner-affine: the carrier must be opened and every operation on it
  run on one caller-owned loop, so a caller opens `LeanIn.Runtime.withCarrierLoop` once per
  stream or connection lifecycle and dispatches each action through `LeanIn.Runtime.runOn` on
  the same executor. A fresh `LeanIn.Runtime.run` loop shuts down when that call returns and
  cannot span an exchange's open, pull, and close. `Config.protocol` is consulted only by
  `TransportLeanin.Negotiation`; the exchange routes used here ignore it and carry HTTP/1.1.

  The deadline and stop outcomes stay distinct: the adapter's `.protocolFailed .deadlineExpired`
  and `.protocolFailed .cancelled` become `TransportError.protocol` with those same engine
  failures. The read bound is relative to one carrier read, not an exchange-wide budget; the
  module does not claim otherwise. A buffered exchange assembles the body under the configured
  `limits.maxBodyBytes` bound (1 MiB by default) and refuses a piece that would exceed it with the
  wire's typed `WireError.bodyTooLarge limit` before it is retained, so an over-limit exchange
  returns no partial response. A streaming exchange passes each `StreamPiece` through unchanged and
  applies no assembled-body bound.

  This root also exports the pooled route in `BlobTransportLeanin.Pooled`: `Pooled`,
  `Pooled.Config`, `Pooled.create`, `Pooled.close`, `Pooled.workerCount`,
  `Pooled.maxConnections`, `PooledM`, `runPooled`, and its `Blob.Transport PooledM` instance over
  the multi-worker `TransportLeanin.Client`. The caller owns and runs the executor's carriers; the
  pooled transport selects a worker lane round-robin per operation and refuses a call made from a
  lane of its own executor rather than blocking on it. Buffered responses use `Client.run` under
  `Pooled.Config.maxBodyBytes` with no automatic retry or redirect following; streaming uses
  `Client.openStream` with a `.streaming` request and `StreamOptions.retainBody :=
  Pooled.Config.retainBody`. `Pooled.Config.protocol` is configurable and defaults to HTTP/1.1;
  `retainBody` defaults to `false` (non-retaining), and `true` retains the response body; both
  retaining and non-retaining streaming are served over HTTP/2. `Pooled.close` drains and
  closes the client from an unpinned caller and returns its typed close failure; there is no
  idle-eviction sweep. `errorOf`, `clientErrorOf`, `sessionFailureOf`, and `streamPolicyErrorOf`
  map adapter and client failures onto `Blob.TransportError`; `errorOf` lives there so the LeanIn
  routes share one failure classification.

  This root also exports the async client-backed route in `BlobTransportLeanin.Async`: `Async`,
  `Async.Config`, `Async.create`, `Async.close`, `Async.workerCount`, `Async.maxConnections`,
  `Async.retainBody`, `Async.coalesceChunkSize`, `AsyncM`, `runAsync`, and its
  `Blob.Transport AsyncM` instance over the multi-worker `TransportLeanin.Client` on a
  caller-owned executor. The caller owns the executor and starts its carriers; no runtime, carrier
  loop, executor, background task, timer, or blocking bridge is started here, and each operation
  runs on the caller's current owner lane. Buffered responses use `Client.run` under
  `Async.Config.maxBodyBytes`; streaming uses `Client.openStream` with a `.streaming` request,
  pulls the response head before returning the stream, and calls the owner-checked
  `StreamHandle.next?` and `cancel` on the opening lane for `next` and `close`.
  `Async.Config.retainBody` and `Async.Config.coalesceChunkSize` are passed
  through to the stream options; `Async.Config.protocol` is passed unchanged to the client and
  defaults to HTTP/1.1. `Async.close` delegates to `Client.close` from an unpinned task and leaves
  the caller's carriers running; the route adds no stop-task racing, so cancellation is caller task
  cancellation, and there is no idle-eviction sweep. It shares `sessionFailureOf` and
  `streamPolicyErrorOf` with the pooled route for `Blob.TransportError` mapping.
-/
import Blob.Transport
import BlobTransportLeanin.Async
import BlobTransportLeanin.Pooled
import Http.Wire.BodyAccumulator
import TransportLeanin
import LeanIn.Runtime.Clock
import LeanIn.Runtime.Leaf

namespace Blob.Transport.Leanin

open Blob (TransportError)

/-- The adapter's error-carrying effect. -/
abbrev EA : Type → Type := TransportLeanin.EA

/-- The configured transport effect: LeanIn's async with the adapter configuration and the
caller's runtime seams supplied by `runLeanin`. It is a `Task.EAsync` computation, so the caller
dispatches it through `LeanIn.Runtime.runOn` on its own carrier loop and executor. -/
abbrev LeaninM : Type → Type :=
  ReaderT (TransportLeanin.Config × TransportLeanin.Controls) EA

/-- Run one `LeaninM` action with its adapter configuration and caller controls. The action is
dispatched on the caller's carrier loop through `LeanIn.Runtime.runOn`; a stream's `next` and
`close` run on the loop that opened it. -/
def runLeanin (config : TransportLeanin.Config) (controls : TransportLeanin.Controls)
    (action : LeaninM α) : EA α :=
  action (config, controls)

/-- Move an adapter failure into the returned `Except`, which is the shape the class asks for.
The effect channel still belongs to the adapter. -/
private def captured {α : Type} (action : EA α) : EA (Except TransportError α) := do
  try
    pure (.ok (← action))
  catch error =>
    pure (.error (errorOf error))

private def openConfigured (config : TransportLeanin.Config)
    (controls : TransportLeanin.Controls) (request : Http.Request) :
    EA (Except TransportError TransportLeanin.Exchange) :=
  captured (TransportLeanin.openExchange config request controls)

/-- One increment of an early exchange, with its deferred request body advanced beside the
response read. -/
private def pullEvent (exchange : TransportLeanin.Exchange) :
    EA (Except TransportError (Option TransportLeanin.ExchangeEvent)) :=
  captured (TransportLeanin.Exchange.nextEventWhileSending exchange)

/-- Release an early exchange's claim on its carrier. Idempotent: a completed or already-closed
exchange reports success. A release failure stays in the adapter's error channel so a caller
still sees it. -/
private def closeExchange (exchange : TransportLeanin.Exchange) : EA Unit := do
  match ← TransportLeanin.Exchange.close exchange with
  | .ok () => pure ()
  | .error (.exchange error) => throw error
  | .error other => throw (.cleanupFailed (toString other))

private def responseOf (head : Http.StreamResponse) (body : ByteArray) : Http.Response :=
  { version := head.version
    status := head.status
    headers := head.headers
    body }

/-- One response increment after the head, translated to the seam's piece type. -/
private def pullPiece (exchange : TransportLeanin.Exchange) :
    EA (Except TransportError (Option Http.StreamPiece)) := do
  match ← pullEvent exchange with
  | .error error => pure (.error error)
  | .ok none => pure (.ok none)
  | .ok (some (.head _)) =>
      pure (.error (.failed "the exchange delivered a second response head"))
  | .ok (some (.piece piece)) => pure (.ok (some piece))

/-- Accumulate one buffered exchange under the configured whole-response body bound. Only this
path joins pieces; the streaming path does not. Each pull advances a deferred source-backed request
body beside the response read, so a final response that arrives mid-upload is returned without
consuming the rest of the source. The drain ends at that response's terminal event and does not
issue the later pull that would report the abandoned source's `sendFailed`.

A piece that would take the assembled body past `limits.maxBodyBytes` is refused with the wire's
typed `bodyTooLarge limit` before it is retained, so an over-limit exchange returns no partial
response. Reading to the end completes the exchange by itself, so that path issues no extra
release. A refusal ends the exchange early, leaving the carrier open; it is released best-effort
there, and a cleanup failure is discarded so it cannot replace the typed over-limit refusal. -/
private partial def drainBuffered (exchange : TransportLeanin.Exchange)
    (head? : Option Http.StreamResponse) (accumulator : Http.Wire.BodyAccumulator) :
    EA (Except TransportError Http.Response) := do
  match ← pullEvent exchange with
  | .error error => pure (.error error)
  | .ok none =>
      match head? with
      | some head => pure (.ok (responseOf head accumulator.body))
      | none => pure (.error (.failed "the exchange completed without a response head"))
  | .ok (some (.head head)) =>
      match head? with
      | none => drainBuffered exchange (some head) accumulator
      | some _ => pure (.error (.failed "the exchange delivered a second response head"))
  | .ok (some (.piece (.data bytes))) =>
      match accumulator.add bytes with
      | .ok next => drainBuffered exchange head? next
      | .error error => do
          -- The refusal ends the exchange before the carrier's own completion, so release it
          -- best-effort and keep the typed over-limit refusal even when the release fails.
          let _ ← captured (closeExchange exchange)
          pure (.error (.protocol (.wire error)))
  | .ok (some (.piece (.trailers _))) => drainBuffered exchange head? accumulator

/-- A buffered exchange under the configuration supplied by `runLeanin`. Its whole-response body is
assembled under `config.limits.maxBodyBytes`, so a listing, an error body, and every other buffered
response share the same configured bound. -/
private def bufferedConfigured (config : TransportLeanin.Config)
    (controls : TransportLeanin.Controls) (request : Http.Request) :
    EA (Except TransportError Http.Response) := do
  match ← openConfigured config controls request with
  | .error error => pure (.error error)
  | .ok exchange =>
      drainBuffered exchange none
        (Http.Wire.BodyAccumulator.bounded config.limits.maxBodyBytes)

/-- A streaming exchange under the configuration supplied by `runLeanin`. `response` is the
response head, delivered before any body piece. `next` yields body pieces and the trailer section
in engine order and returns `none` at the terminal event. This describes response-body observation
only; it makes no claim about early-response handling of a source-backed upload through
`streaming`. `close` awaits the carrier release in the effect's own error channel and is
idempotent. -/
private def streamingConfigured (config : TransportLeanin.Config)
    (controls : TransportLeanin.Controls) (request : Http.Request) :
    EA (Except TransportError (Blob.Stream LeaninM)) := do
  match ← openConfigured config controls request with
  | .error error => pure (.error error)
  | .ok exchange =>
      match ← pullEvent exchange with
      | .error error => pure (.error error)
      | .ok (some (.head head)) =>
          pure (.ok
            { response := head
              next := fun _ => pullPiece exchange
              close := fun _ => closeExchange exchange })
      | .ok (some (.piece _)) =>
          pure (.error (.failed "the exchange delivered a body before its response head"))
      | .ok none => pure (.error (.failed "the exchange ended without a response head"))

/-- The configured capability. The class is unchanged; the reader supplies the adapter
configuration and the caller's hooks, clock, stop token, and per-read bound. -/
instance : Blob.Transport LeaninM where
  buffered request := fun pair => bufferedConfigured pair.1 pair.2 request
  streaming request := fun pair => streamingConfigured pair.1 pair.2 request

end Blob.Transport.Leanin
