/-
  The configured `Blob.Transport` effect over LeanIn's `Task.EAsync`.

  The adapter is `TransportLeanin`: `openStream` resolves and connects the request's authority,
  writes the request head and any body source, and returns after the final response head;
  `Stream.read?` delivers body pieces and trailers, and `Stream.close` releases the carrier.
  This module maps that shape onto the runtime-free `Blob.Transport` capability without
  inventing a second HTTP model.

  A LeanIn exchange is configured by both its `Config` (bounds, connect timeout, TLS trust and
  ALPN, read geometry) and the caller's `Controls` (hooks, clock, stop token, relative per-read
  bound), so the effect is `ReaderT (Config × Controls) EA`, where `EA` is the adapter's own
  `Task.EAsync Error`. The class does not change: an adapter failure is caught at the class
  boundary and returned as `Except TransportError` with the seam's error value. `Stream.close`
  keeps the effect's error channel, because releasing the carrier is an adapter operation rather
  than a response mapping.

  The deadline and stop outcomes stay distinct: the adapter's `.protocolFailed .deadlineExpired`
  and `.protocolFailed .cancelled` become `TransportError.protocol` with those same engine
  failures. The read bound is relative to one carrier read, not an exchange-wide budget; the
  module does not claim otherwise. A buffered exchange assembles the body; a streaming exchange
  passes each `StreamPiece` through unchanged.
-/
import Blob.Transport
import TransportLeanin
import LeanIn.Runtime.Clock
import LeanIn.Runtime.Leaf

namespace Blob.Transport.Leanin

open Blob (TransportError)

/-- The adapter's error-carrying effect. -/
abbrev EA : Type → Type := TransportLeanin.EA

/-- The configured transport effect: LeanIn's async with the adapter configuration and the
caller's runtime seams supplied by `runLeanin`. -/
abbrev LeaninM : Type → Type :=
  ReaderT (TransportLeanin.Config × TransportLeanin.Controls) EA

/-- Run one `LeaninM` action with its adapter configuration and caller controls. -/
def runLeanin (config : TransportLeanin.Config) (controls : TransportLeanin.Controls)
    (action : LeaninM α) : EA α :=
  action (config, controls)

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

/-- Move an adapter failure into the returned `Except`, which is the shape the class asks for.
The effect channel still belongs to the adapter. -/
private def captured {α : Type} (action : EA α) : EA (Except TransportError α) := do
  try
    pure (.ok (← action))
  catch error =>
    pure (.error (errorOf error))

private def openConfigured (config : TransportLeanin.Config)
    (controls : TransportLeanin.Controls) (request : Http.Request) :
    EA (Except TransportError TransportLeanin.Stream) :=
  captured (TransportLeanin.openStream config request controls)

private def readPiece (stream : TransportLeanin.Stream) :
    EA (Except TransportError (Option Http.StreamPiece)) :=
  captured (TransportLeanin.Stream.read? stream)

private def responseOf (stream : TransportLeanin.Stream) (body : ByteArray) : Http.Response :=
  { version := stream.response.version
    status := stream.response.status
    headers := stream.response.headers
    body }

/-- Accumulate one buffered exchange. Only this path joins pieces; the streaming path does not.
Completion has already closed the carrier of a one-shot `openStream` exchange, so no second
release is issued here. -/
private partial def drainBuffered (stream : TransportLeanin.Stream) (body : ByteArray) :
    EA (Except TransportError Http.Response) := do
  match ← readPiece stream with
  | .error error => pure (.error error)
  | .ok none => pure (.ok (responseOf stream body))
  | .ok (some (.data bytes)) => drainBuffered stream (body ++ bytes)
  | .ok (some (.trailers _)) => drainBuffered stream body

private def bufferedConfigured (config : TransportLeanin.Config)
    (controls : TransportLeanin.Controls) (request : Http.Request) :
    EA (Except TransportError Http.Response) := do
  match ← openConfigured config controls request with
  | .error error => pure (.error error)
  | .ok stream => drainBuffered stream .empty

/-- A streaming exchange under the configuration supplied by `runLeanin`. `response` is the final
head, delivered before any body piece. `next` returns body data and the trailer section in engine
order, then `none`; `close` awaits the carrier release in the effect's own error channel and is
idempotent. -/
private def streamingConfigured (config : TransportLeanin.Config)
    (controls : TransportLeanin.Controls) (request : Http.Request) :
    EA (Except TransportError (Blob.Stream LeaninM)) := do
  match ← openConfigured config controls request with
  | .error error => pure (.error error)
  | .ok stream =>
      pure (.ok
        { response := stream.response
          next := fun _ => readPiece stream
          close := fun _ => TransportLeanin.Stream.close stream })

/-- The configured capability. The class is unchanged; the reader supplies the adapter
configuration and the caller's hooks, clock, stop token, and per-read bound. -/
instance : Blob.Transport LeaninM where
  buffered request := fun pair => bufferedConfigured pair.1 pair.2 request
  streaming request := fun pair => streamingConfigured pair.1 pair.2 request

end Blob.Transport.Leanin
