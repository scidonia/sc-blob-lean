/-
  The configured `Blob.Transport` effect over `Std.Async`.

  The adapter is `TransportStd`: `TransportStd.openExchange` resolves and connects the request's
  authority and writes the request head before a source-backed body is first pulled, and
  `TransportStd.nextEventWhileSending` delivers response increments while advancing that
  source beside the response read. This module maps that shape onto the runtime-free
  `Blob.Transport` capability. An exchange has an exchange-wide deadline, a cancellation handle,
  read geometry, bounds, and TLS trust, so the effect is `ReaderT TransportStd.Config IO` rather
  than a bare `IO` instance that would have to drop them. `runStd` supplies the configuration;
  the class itself is unchanged.

  For a source-backed upload sent through `buffered`, a final response that arrives before the
  request body source is exhausted ends the source: no later source pull or transport write starts,
  though a pull already running may finish with its result discarded. The buffered drain stops at
  the response terminal event without making the later pull that would report the abandoned
  source's typed `sendFailed`, so it returns the response. `streaming` exposes the live response
  body: `response` is the final head, and `next` yields body pieces and trailers in engine order
  before returning `none` at the terminal event. This describes response-body observation only; it
  makes no claim about early-response handling of a source-backed upload through `streaming`.

  A buffered exchange assembles the body because the caller asked for a whole `Http.Response`, and
  it does so under the configured `limits.maxBodyBytes` bound (1 MiB by default). A piece that
  would take the assembled body past that bound is refused with the wire's typed
  `WireError.bodyTooLarge limit` before it is retained, so an over-limit exchange returns no
  partial response. A streaming exchange hands every `Event.body` through as one
  `Http.StreamPiece.data` and never joins pieces, so it applies no assembled-body bound. Failure
  classes are preserved: an adapter protocol failure, a deadline, and a cancellation all arrive as
  `TransportError.protocol` with the distinct engine failure value, while resolution, connection,
  write, read, TLS, URL and scheme refusals are `failed` or `unsupported`. A one-stream HTTP/2
  refusal is `failed` with its H2 class named, or `unsupported` when it refused the request,
  because the seam's `protocol` class carries an HTTP/1.1 engine failure.

  Release is best effort. A buffered exchange that is refused for crossing its body bound ends
  before the carrier's own completion, so `drainBuffered` closes that live exchange with
  `TransportStd.Exchange.close`, which releases the exchange claim and closes the carrier through
  `Connection.close`; a close failure is discarded so it cannot replace the typed `WireError`
  refusal. Pulling a stream or a buffered exchange to completion still releases the carrier: a
  TLS session is released at a terminal event and a plain socket is finalized rather than eagerly
  closed. `Blob.Stream.close` is the identity for this adapter: it is idempotent, and it makes no
  promise that an abandoned streaming exchange's socket or TLS session is released eagerly.
-/
import Blob.Transport
import Http.Wire.BodyAccumulator
import TransportStd

namespace Blob.Transport.Std

open Blob (TransportError)

/-- The configured transport effect: `Std.Async`-backed `IO` with one exchange's configuration
supplied by `runStd`. Configuration is not a silent default because deadline, cancellation, and
TLS trust all change what an exchange does. -/
abbrev StdM : Type → Type := ReaderT TransportStd.Config IO

/-- Run one `StdM` action with its exchange configuration. -/
def runStd (config : TransportStd.Config) (action : StdM α) : IO α :=
  action config

/-- Map the one-stream HTTP/2 exchange's refusal onto the seam. The seam's `protocol` class
carries an HTTP/1.1 engine failure, so an H2 peer refusal is reported as `failed` with its H2
class named instead of being coerced into that type. A request refusal is the caller's, so it is
`unsupported`. Payload bytes from a malformed frame are not retained in the message. -/
private def h2ErrorOf : Http.H2.ExchangeError → TransportError
  | .unsupportedRequest detail => .unsupported s!"HTTP/2 request refused: {detail}"
  | .transport _ => .failed "HTTP/2 carrier failure"
  | .protocol _ => .failed "HTTP/2 peer protocol failure"
  | .hpack _ => .failed "HTTP/2 header compression failure"

/-- Map one adapter failure onto the runtime-free transport seam. The deadline and cancellation
failures keep the engine's own values, so a caller distinguishes them from each other and from a
wire refusal. A TLS or socket detail never carries a request, a header value, or a credential. -/
def errorOf : TransportStd.Error → TransportError
  | .unsupportedScheme scheme =>
      .unsupported s!"unsupported scheme: {scheme} (this adapter carries http and https)"
  | .invalidUrl detail => .unsupported s!"invalid URL: {detail}"
  | .alpnMismatch protocol =>
      .unsupported s!"the peer selected ALPN protocol {protocol}, but this adapter carries http/1.1"
  | .resolveFailed detail => .failed s!"name resolution failed: {detail}"
  | .connectFailed detail => .failed s!"connection failed: {detail}"
  | .sendFailed detail => .failed s!"request write failed: {detail}"
  | .receiveFailed detail => .failed s!"response read failed: {detail}"
  | .tls error => .failed s!"TLS failure: {reprStr error}"
  | .deadlineExpired => .protocol .deadlineExpired
  | .cancelled => .protocol .cancelled
  | .protocolFailed failure => .protocol failure
  | .h2 error => h2ErrorOf error

private def startExchange (config : TransportStd.Config) (request : Http.Request) :
    IO (Except TransportError TransportStd.Exchange) := do
  match ← TransportStd.openExchange config request with
  | .error error => pure (.error (errorOf error))
  | .ok exchange => pure (.ok exchange)

private def responseOf (head : Http.StreamResponse) (body : ByteArray) : Http.Response :=
  { version := head.version, status := head.status, headers := head.headers, body }

private def streamResponseOf (head : Http.Wire.ResponseHead) : Http.StreamResponse :=
  { version := head.version, status := head.status, headers := head.headers }

/-- Accumulate a buffered exchange under the configured whole-response body bound. Only this path
joins body chunks; the streaming path does not call it. Each pull advances a deferred
source-backed request body beside the response read, so a final response that arrives mid-upload
is returned without consuming the rest of the source. The drain ends at that response's terminal
event and does not issue the later pull that would report the abandoned source's `sendFailed`.

A piece that would take the assembled body past `limits.maxBodyBytes` is refused with the wire's
typed `bodyTooLarge limit` before it is retained, so an over-limit exchange returns no partial
response. The refusal ends the exchange before the carrier's own completion, so that path also
closes the live exchange best-effort; a close failure is discarded and cannot replace the typed
refusal. A second head is an engine invariant violation and is reported as a failed exchange
rather than dropped. -/
private partial def drainBuffered (exchange : TransportStd.Exchange)
    (head? : Option Http.StreamResponse) (accumulator : Http.Wire.BodyAccumulator) :
    IO (Except TransportError Http.Response) := do
  match ← TransportStd.nextEventWhileSending exchange with
  | .error error => pure (.error (errorOf error))
  | .ok none =>
      match head? with
      | some head => pure (.ok (responseOf head accumulator.body))
      | none => pure (.error (.failed "the exchange completed without a response head"))
  | .ok (some (.head head)) =>
      match head? with
      | none => drainBuffered exchange (some (streamResponseOf head)) accumulator
      | some _ => pure (.error (.failed "the exchange delivered a second response head"))
  | .ok (some (.body bytes)) =>
      match accumulator.add bytes with
      | .ok next => drainBuffered exchange head? next
      | .error error => do
          -- The refusal ends the exchange before the carrier's own completion, so release it
          -- best-effort and keep the typed over-limit refusal even when the release fails.
          let _ ←
            try
              TransportStd.Exchange.close exchange
            catch _ => pure (.ok none)
          pure (.error (.protocol (.wire error)))
  | .ok (some (.trailers _)) => drainBuffered exchange head? accumulator
  | .ok (some .complete) =>
      match head? with
      | some head => pure (.ok (responseOf head accumulator.body))
      | none => pure (.error (.failed "the exchange completed without a response head"))

/-- One response increment after the head, translated to the seam's piece type. -/
private partial def nextPiece (exchange : TransportStd.Exchange) :
    IO (Except TransportError (Option Http.StreamPiece)) := do
  match ← TransportStd.nextEventWhileSending exchange with
  | .error error => pure (.error (errorOf error))
  | .ok none => pure (.ok none)
  | .ok (some (.head _)) =>
      pure (.error (.failed "the exchange delivered a second response head"))
  | .ok (some (.body bytes)) => pure (.ok (some (.data bytes)))
  | .ok (some (.trailers fields)) => pure (.ok (some (.trailers fields)))
  | .ok (some .complete) => pure (.ok none)

/-- A buffered exchange under the configuration supplied by `runStd`. Its whole-response body is
assembled under `config.limits.maxBodyBytes`, so a listing, an error body, and every other buffered
response share the same configured bound. -/
private def bufferedConfigured (config : TransportStd.Config) (request : Http.Request) :
    IO (Except TransportError Http.Response) := do
  match ← startExchange config request with
  | .error error => pure (.error error)
  | .ok exchange =>
      drainBuffered exchange none
        (Http.Wire.BodyAccumulator.bounded config.limits.maxBodyBytes)

/-- A streaming exchange under the configuration supplied by `runStd`. The returned stream's
`response` is the response head, delivered before any body piece; `next` yields body pieces and
the trailer section in engine order and returns `none` at the terminal event. This describes
response-body observation only; it makes no claim about early-response handling of a source-backed
upload through `streaming`.

`close` is the identity here: draining the stream to its terminal event releases the carrier, so
`Blob.Stream.close` makes no promise that an abandoned streaming exchange's socket or TLS session
is released eagerly. -/
private def streamingConfigured (config : TransportStd.Config) (request : Http.Request) :
    IO (Except TransportError (Blob.Stream StdM)) := do
  match ← startExchange config request with
  | .error error => pure (.error error)
  | .ok exchange =>
      match ← TransportStd.nextEventWhileSending exchange with
      | .error error => pure (.error (errorOf error))
      | .ok (some (.head head)) =>
          pure (.ok
            { response := streamResponseOf head
              next := fun _ => nextPiece exchange
              close := fun _ => pure () })
      | .ok (some .complete) =>
          pure (.error (.failed "the exchange completed without a response head"))
      | .ok (some (.body _)) | .ok (some (.trailers _)) =>
          pure (.error (.failed "the exchange delivered a body before its response head"))
      | .ok none => pure (.error (.failed "the exchange ended without a response head"))

/-- The configured capability. The class is unchanged; the reader supplies one exchange's
deadline, cancellation handle, read geometry, limits, and TLS trust. -/
instance : Blob.Transport StdM where
  buffered request config := bufferedConfigured config request
  streaming request config := streamingConfigured config request

end Blob.Transport.Std
