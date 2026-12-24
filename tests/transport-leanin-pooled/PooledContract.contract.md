# Pooled LeanIn transport loopback contracts

These contracts state what a downstream LeanIn caller observes at the public boundary of the
pooled HTTP/1.1 transport. The caller imports the published module root `BlobTransportLeanin`,
constructs a pool with `Blob.Transport.Leanin.Pooled.create`, and drives
`Blob.Transport.streaming` and `Blob.Transport.buffered` in `Blob.Transport.Leanin.PooledM`
through `Blob.Transport.Leanin.runPooled` on a caller-owned carrier loop and executor.

Each scenario runs against a fresh scripted loopback peer (`peer.c`) bound only to `127.0.0.1` on
an ephemeral port. The peer serves keep-alive HTTP/1.1 connections and reports structured event
records on standard output — `ACCEPT <acceptId>`, `REQUEST <acceptId> <ordinal> <path>`, and
`CLOSED <acceptId>` — and releases the remainder of `/streamed` only after a `NEXT` line on its
standard input. The consumer binds accept ids, request ordinals, paths, response values, and piece
ordering by parsing these records rather than matching tokens in concatenated text. The peer's
records are the mock; no model, clock, or public network is involved, and no assertion depends on
elapsed time.

The check (`PooledContract.lean`, built and run by `run.sh`) prints one `PASS` or `FAIL` line per
assertion and exits nonzero on any mismatch; a case that silently skips is a defect.

## Base revision observation

The pooled route is a new surface at base revision
`645753c04f24af27e09ac8d4365e1c12ec389fa4`.

Absence evidence, on the same `git show` path detector used throughout:

```
$ git show 645753c04f24af27e09ac8d4365e1c12ec389fa4:packages/transport-leanin/BlobTransportLeanin/Pooled.lean
fatal: path 'packages/transport-leanin/BlobTransportLeanin/Pooled.lean' does not exist in '645753c04f24af27e09ac8d4365e1c12ec389fa4'
exit 128
```

Detector-validity control, the same path detector on an existing sibling module:

```
$ git show 645753c04f24af27e09ac8d4365e1c12ec389fa4:packages/transport-leanin/BlobTransportLeanin.lean >/dev/null
exit 0
```

The existing root at the base revision carries only the one-shot `LeaninM` instance over
`TransportLeanin.openExchange`:

```
$ git grep -n 'instance : Blob.Transport' 645753c04f24af27e09ac8d4365e1c12ec389fa4 -- 'packages/**/*.lean'
645753c04f24af27e09ac8d4365e1c12ec389fa4:packages/transport-leanin/BlobTransportLeanin.lean:205:instance : Blob.Transport LeaninM where
645753c04f24af27e09ac8d4365e1c12ec389fa4:packages/transport-std/BlobTransportStd.lean:195:instance : Blob.Transport StdM where
exit 0
```

Equivalent-exposure check across the base tree's Lean sources — no pooled route exists under any
name; the only match is the unrelated `sendStreaming` helper in Azure:

```
$ git grep -n -E 'pooledPool|sendStream|PooledM' 645753c04f24af27e09ac8d4365e1c12ec389fa4 -- '*.lean'
645753c04f24af27e09ac8d4365e1c12ec389fa4:Blob/Azure/Client.lean:1007:private def sendStreaming {m : Type → Type} [Monad m] [Blob.Transport m]
645753c04f24af27e09ac8d4365e1c12ec389fa4:Blob/Azure/Client.lean:1178:              match ← sendStreaming client plan.mode request with
exit 0
```

Expected failure of the consumer against the base revision: compiling `PooledContract.lean` fails
because `Blob.Transport.Leanin.Pooled`, `PooledM`, and the pooled route are absent at the base.

## Scenarios

### POOL1 — pooled streaming exchange delivers head, incremental non-retaining data, trailers, end

- **Actor:** a downstream LeanIn caller importing `BlobTransportLeanin` and calling
  `Blob.Transport.streaming` in `Blob.Transport.Leanin.PooledM`.
- **Boundary:** public `Blob.Transport.streaming` on `PooledM` created by
  `Blob.Transport.Leanin.Pooled.create` over `TransportLeanin.pooledPool`; loopback TCP peer on
  `127.0.0.1`; stream open, next, and close on the caller-owned carrier loop.
- **Given:** one fresh scripted peer, and a GET request for path `/streamed`, whose response is a
  `200` chunked body with first chunk `hello`, gated remainder, trailer `X-Trailer: yes`, and end.
- **When:** the caller opens the stream, pulls the first `next`, writes `NEXT` to the peer's
  standard input only after that first piece is observed, then pulls until `next` returns `none`.
- **Then:** the returned head status is `200` before any body piece is pulled; the first `next`
  yields a `.data` piece whose bytes are exactly `hello` while the peer is still gated on `NEXT`;
  after `NEXT`, the remaining `.data` pieces concatenate to exactly ` world` (or the full body
  concatenation is exactly `hello world`), a `.trailers` piece carries the exact field list
  `[X-Trailer=yes]`, and the next `next` returns `none`. Each piece is forwarded one at a time;
  the head arrives before any body pull and no whole-body assembly is implied.
- **Reachability:** `new surface`; absent boundary recorded above.
- **Mock shape:** the scripted loopback `peer.c`; `NEXT` on its stdin gates the second chunk, and
  it emits structured `ACCEPT`/`REQUEST` records; no model, clock, or public network.
- **Paths:** `tests/transport-leanin-pooled/PooledContract.contract.md`,
  `tests/transport-leanin-pooled/PooledContract.lean`, `tests/transport-leanin-pooled/peer.c`.
- **Focused command:**
```bash
flock /tmp/maren-heavy-build.lock nix develop path:$PWD -c tests/transport-leanin-pooled/run.sh
```

### POOL2 — close-on-abandon closes the carrier and never reuses it

- **Actor:** the same downstream LeanIn caller and pool.
- **Boundary:** public `Blob.Stream.close` on a partially read pooled stream and a later public
  `Blob.Transport.buffered` exchange through the same pool.
- **Given:** one fresh scripted peer serving `/abandon` (chunked `200`, first chunk `hello`,
  then waits for client teardown) and `/fixed` (`200`, `Content-Length: 5`, body `hello`,
  keep-alive).
- **When:** the caller opens a stream for `/abandon`, reads the first data piece, calls
  `stream.close`, waits for the peer to report `CLOSED` for that accept, and then performs one
  buffered exchange for `/fixed` through the same pool.
- **Then:** the peer reports `CLOSED <acceptId>` for the abandoned connection before the later
  exchange; the later buffered `/fixed` exchange succeeds with status `200` and body `hello` and
  is recorded on an accept id distinct from the abandoned accept; no `REQUEST` record for a second
  request is bound to the abandoned accept id. The assertion binds the parsed accept/request/closed
  records (accept ids and paths bound to their request records), not token presence.
- **Reachability:** `new surface`; absent boundary recorded above.
- **Mock shape:** the same scripted loopback peer; `/abandon` emits the first chunk and reports
  `CLOSED` when it observes client teardown; `/fixed` serves keep-alive; no model, clock, or
  public network.
- **Paths:** same suite files.
- **Focused command:** same as POOL1.

### POOL3 — completed streamed exchange returns its carrier for reuse

- **Actor:** the same downstream LeanIn caller and pool.
- **Boundary:** public `Blob.Transport.streaming` read to `none`, then public
  `Blob.Transport.buffered` through the same pool; loopback peer accept and request records.
- **Given:** one fresh scripted peer serving `/streamed` (chunked `200`, released by `NEXT`) and
  `/fixed` (keep-alive) on one connection.
- **When:** the caller drives `/streamed` to `none` (writing `NEXT` if needed), then performs one
  buffered `/fixed` exchange through the same pool.
- **Then:** the streamed exchange drains to `none`; the buffered exchange returns status `200` and
  body `hello`; the peer records exactly one `ACCEPT` and two `REQUEST` records both bound to that
  same accept id, with ordinals `1` and `2` and paths `/streamed` then `/fixed`; a second accept
  record fails the case.
- **Reachability:** `new surface`; absent boundary recorded above.
- **Mock shape:** the same scripted loopback peer; `/fixed` keeps the connection alive and serves
  the second request on the same TCP connection; no model, clock, or public network.
- **Paths:** same suite files.
- **Focused command:** same as POOL1.
