# blob-transport-std

The `Blob.Transport` instance over `Std.Async`, backed by the pinned `TransportStd` adapter from
`sc-http-lean`.

## Import and API

```lean
import BlobTransportStd

open Blob.Transport.Std
```

The module import root is `BlobTransportStd`, not `Blob.Transport.Std`: the root `Blob`
package's `submodules Blob` glob claims every `Blob.*` name in a dependent Lake workspace. The
namespace stays `Blob.Transport.Std`.

The package exposes a configured effect, because an exchange's deadline, cancellation handle,
read geometry, bounds, and TLS trust cannot be dropped silently:

| Entry point | Purpose |
| --- | --- |
| `StdM : Type → Type` | `ReaderT TransportStd.Config IO`. |
| `runStd : TransportStd.Config → StdM α → IO α` | Run a class action with its exchange configuration. |
| `instance : Blob.Transport StdM` | `buffered` assembles a whole `Http.Response`; `streaming` returns the seam's live `Blob.Stream`. |
| `errorOf : TransportStd.Error → Blob.TransportError` | The adapter-to-seam error classification. |

`Blob.Transport.buffered` accumulates the response body; `Blob.Transport.streaming` never joins
body pieces. A stream's `response` is the final head, delivered before any body piece.

A source-backed upload through `buffered` opens the exchange with `TransportStd.openExchange`,
which writes the request head before a source-backed body is first pulled, then advances that
source beside the response read with `TransportStd.nextEventWhileSending`. A final response that
arrives before the body source is exhausted ends the source: no later pull or transport write
starts, a pull already running may finish with its result discarded, and the response is returned
as it is. The rest of the source is not consumed, and a write already issued to the carrier cannot
be retracted. The abandoned source is owed one typed `sendFailed` on a pull after the response
completed; `buffered` stops at the terminal event and never issues that pull, so the valid response
is not masked. `Blob.Transport.streaming` is the live response-body route, and no early-response
upload guarantee is stated for it.

## Configuration

`TransportStd.Config.deadline` is an exchange-wide budget measured from the moment the exchange
starts. The adapter converts it to an absolute monotonic instant; a parked read waits only for
the remaining time, so the deadline is not restarted per read. `TransportStd.Config.cancel` is a
one-shot `Cancel` handle that a caller may signal from another thread or task. Both are passed
through unchanged.

`TransportStd.Config.protocol` defaults to `.negotiate` and is read only by
`TransportStd.Negotiation.configure`; the exchange routes used here ignore it and carry
HTTP/1.1. No caller-owned runtime loop is needed for this adapter.

`TransportStd.Config.limits.maxBodyBytes` bounds the body a `buffered` exchange assembles; its
default is 1 MiB (1,048,576 octets). A piece that would take the assembled body past that bound is
refused with the wire's typed `Http.Wire.WireError.bodyTooLarge limit`, surfaced as
`Blob.TransportError.protocol (.wire (.bodyTooLarge limit))`, before the piece is retained. The
call returns that failure rather than a partial `Http.Response`, and the bound covers every
buffered response, including a listing and an error body. The streaming route does not assemble a
body and applies no body bound.

A deadline and a cancellation remain distinct at the seam: they map to
`Blob.TransportError.protocol .deadlineExpired` and `.protocol .cancelled`. Protocol failures
keep the engine's typed value. Resolution, connection, write, read, TLS, URL, and scheme refusals
map to `.failed` or `.unsupported`; no detail is built from a request, a header value, or a
credential.

## Limits

- A parked socket read is the operation a deadline or cancellation can preempt. Name resolution,
  TCP connect, and socket writes use APIs with no selector for those signals, so an operation
  already in flight can outlast either signal and the signal is observed at the next phase
  boundary.
- A buffered body that exceeds `maxBodyBytes` closes the live `TransportStd.Exchange`
  best-effort before returning the typed `bodyTooLarge` failure; a close failure does not replace
  that failure. Normal buffered and streaming completion release their carrier at the terminal
  event. The streaming `Blob.Stream.close` remains best-effort; it does not promise to release an
  abandoned live exchange.
- A final response that wins against an in-flight source callback leaves that callback running;
  its result is discarded and never written. An opener or source callback already running and a
  native write already issued cannot be preempted, so a peer may observe at most the octets of a
  write that was already on its way when the response arrived.
- A close failure after a completed buffered response is the upstream exchange's own note
  (`Exchange.closeError?`); this seam returns the completed `Http.Response` and has no field for
  that note.
- One exchange has one consumer. Pull events sequentially; two concurrent pulls would race the
  engine state and the socket.
- HTTP/2, proxies, and compression negotiation are out of scope; the adapter carries HTTP/1.1
  over `http` and verified `https`.

## Build and check

The root dev shell provides the pinned toolchain, OpenSSL, libuv, and pkg-config. From the
repository root, build the library or the package check:

```bash
nix develop path:$PWD -c bash -c 'cd packages/transport-std && lake build'
nix develop path:$PWD -c bash -c 'cd packages/transport-std && lake build blob-transport-std-check'
```

The check needs the shared loopback peer compiled. The repository runner builds both package
checks and the shared peer, then runs them:

```bash
nix develop path:$PWD -c tests/transport/run.sh
```

Run that command from the repository root.

The check prints one `PASS` or `FAIL` line per case and exits nonzero on a mismatch. It exercises
a buffered response, a buffered response over the configured body bound, a chunked stream with a
trailer, a source-backed `PUT` with a declared length, a final response that arrives while a
source-backed upload is being written, a parked-read deadline, a parked-read cancellation,
idempotent close, and failure-detail handling. The peer binds only `127.0.0.1`; no case resolves a
name or contacts the public network.
