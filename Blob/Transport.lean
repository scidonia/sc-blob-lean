/-
  The runtime seam.

  The library names no runtime. An operation produces an `Http.Request`; a `Transport`
  instance carries it over one runtime and returns either a buffered response or a live body
  stream. `Std.Async` and LeanIn differ in their effects, their error types, and how a read is
  scheduled, but neither difference reaches an operation: both adapters translate their own
  outcomes into this class.

  The clock is an effect too. SigV4 needs the request time, so a signing client carries
  `clock : m SigV4.Timestamp` rather than reading `IO.monoMsNow` inside the pure signer. A check
  supplies a fixed clock; a production instance supplies UTC now.
-/
import Http.Value
import Http.Engine
import Blob.S3
import Blob.SigV4

namespace Blob

/-- Why a transport did not carry an exchange. The classes are the transport's own; an HTTP
protocol refusal stays `Http.Engine.Failure` inside `protocol`, and a wire refusal is separate
from a connection or TLS failure. -/
inductive TransportError where
  /-- The runtime cannot carry this request (an unsupported scheme, a missing capability). -/
  | unsupported (detail : String)
  /-- The exchange failed below HTTP: resolution, connect, write, read, TLS. -/
  | failed (detail : String)
  /-- The HTTP exchange started and the engine refused the response or a signal stopped it. -/
  | protocol (failure : Http.Engine.Failure)
deriving Repr

/-- A live response body. The head is already available; `next` yields body chunks and the
trailer section in engine order, then `none` after completion. `close` asks the runtime to
release the carrier and is idempotent; it is best effort, so a runtime that cannot eagerly close
a live carrier may leave release to completion or finalization. Both adapters map their pull handles to this shape:
`TransportStd.Exchange` for Std and `TransportLeanin.Exchange` for LeanIn. -/
structure Stream (m : Type → Type) where
  response : Http.StreamResponse
  next : m (Except TransportError (Option Http.StreamPiece))
  /-- Best-effort carrier release; idempotent, and not guaranteed to close a live carrier eagerly. -/
  close : m Unit

/-- One runtime's ability to carry an HTTP exchange. `buffered` is for operations whose body is
small enough to assemble (listings, errors, completion responses) and enforces the runtime's
configured assembled-body bound; `streaming` is for object reads and writes whose body must not
be. -/
class Transport (m : Type → Type) [Monad m] where
  /-- Send the request and assemble the whole response. The runtime's configuration bounds the
  assembled body at `Http.Wire.Limits.maxBodyBytes`, 1 MiB (1,048,576 octets) by default; a piece
  that would take the body past the bound is refused as `TransportError.protocol (.wire
  (.bodyTooLarge limit))` before it is retained, so no partial response is returned. The bound
  covers every buffered response, including a listing and an error body. -/
  buffered : Http.Request → m (Except TransportError Http.Response)
  /-- Send the request and return the response head with its body unassembled. No assembled-body
  bound applies; the caller reads body pieces through `Stream.next`. -/
  streaming : Http.Request → m (Except TransportError (Stream m))

/-- One signing client. It carries the endpoint, the credential, and the clock effect; an
operation's request builder and the signer stay pure. -/
structure Client (m : Type → Type) where
  endpoint : S3.Endpoint
  credentials : SigV4.Credentials
  /-- The request time, supplied by the runtime's clock. -/
  clock : m SigV4.Timestamp

/-- Sign one request with this client's credential and the clock's current time. -/
def Client.sign (client : Client m) (request : Http.Request) (timestamp : SigV4.Timestamp) :
    Except String Http.Request :=
  SigV4.signRequest {
    request
    credentials := client.credentials
    timestamp
    region := client.endpoint.region
    service := client.endpoint.service }

/-- Send one signed request, returning the buffered response. -/
def Client.send (_client : Client m) [Monad m] [Transport m] (request : Http.Request) :
    m (Except TransportError Http.Response) :=
  Transport.buffered request

end Blob
