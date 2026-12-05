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
adapter failure and return it as `Except Blob.TransportError`; `Stream.close` keeps the effect
channel because releasing the carrier is an adapter operation.

## Configuration, deadline, and cancellation

`TransportLeanin.Config` carries the response bounds, TLS read geometry, connect timeout, trust
anchor, and ALPN offer. `TransportLeanin.Controls` carries the caller's hooks and clock, the stop
handle, and `readDeadline`.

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

## Limits

- HTTP/1.1 over `http` and verified `https`; HTTP/2, proxies, and compression negotiation are out
  of scope.
- A raw TCP end is not an HTTP end for TLS: only the session's clean `close_notify` reaches the
  engine as an end of input, and a truncated stream is a typed TLS failure.
- `Stream.close` awaits the carrier release and is idempotent. A second close is a no-op; a close
  failure is raised through the effect's own error channel.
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
stream with a trailer, a source-backed `PUT` with a declared length, a per-read deadline, a stop
on a parked read, idempotent close, and failure-detail handling. The peer binds only `127.0.0.1`;
no case resolves a name or contacts the public network.
