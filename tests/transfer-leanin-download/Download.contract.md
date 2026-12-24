# LeanIn download loopback contracts

These contracts state what a downstream caller observes at the public boundary of
`Blob.Transfer.Leanin.download`. The caller imports `BlobTransferLeanin.Download` and
`BlobTransportLeanin`, constructs a pool with `Blob.Transport.Leanin.Pooled.create`, and invokes
`download` in `IO` on the carrier loop's owner thread inside `LeanIn.Runtime.withCarrierLoop`,
with a caller-owned `FileEnv` (`BlockingPool` and `Hooks`) and a fixed-clock `Blob.Client PooledM`.

Each case runs against a fresh scripted loopback peer (`peer.c`) bound only to `127.0.0.1` on an
ephemeral port, with a fresh temporary destination directory and a fresh carrier loop. The peer
reports structured records on standard output — `PORT <port>`,
`REQUEST <acceptId> <ordinal> <method> <path> <range>` (the range field is `-` when absent,
otherwise the exact `Range` header value), and `CLOSED <acceptId>` — and ends on a `QUIT` line on
its standard input. The consumer binds parsed method, path, and Range pairs and file bytes by
parsing these records rather than matching tokens in concatenated text. The peer's records are
the mock; no model, clock, or public network is involved, and no assertion depends on elapsed
time. The package pins `sc-http-lean` at `v0.27.0` (manifest revision
`fba6003f499a8cd7fc6deeeb9bb158f2c369b27b`), LeanIn at `v0.34.0` (manifest revision
`49e73fd50da0d53ab2f9dbf07b659b24ef84397d`), and `sc_tls` at `v0.8.0` (manifest revision
`766d720d0cc55416b634772b192f807265c2e6c2`).

The check (`DownloadContract.lean`, built and run by `run.sh`) prints one `PASS` or `FAIL` line per
assertion and exits nonzero on any mismatch; a case that silently skips is a defect.

## Base revision observation

The `Blob.Transfer.Leanin.Download` module and its `download` entry point are a new surface at
base revision `de2436a7f1e803a368e043440a45bb6e92445234`.

Absence evidence, on the `git cat-file -e` path detector:

```
$ git cat-file -e de2436a7f1e803a368e043440a45bb6e92445234:packages/transfer-leanin/BlobTransferLeanin/Download.lean
fatal: path 'packages/transfer-leanin/BlobTransferLeanin/Download.lean' exists on disk, but not in 'de2436a7f1e803a368e043440a45bb6e92445234'
exit 128
```

Detector-validity control, the same path detector on an existing sibling module:

```
$ git cat-file -e de2436a7f1e803a368e043440a45bb6e92445234:packages/transfer-leanin/BlobTransferLeanin/Common.lean
exit 0
```

Equivalent-exposure check across the base tree's Lean sources — no download implementation exists
under any name; the only match is a prose comment in the package root:

```
$ git grep -n -E 'BlobTransferLeanin\.Download|def download' de2436a7f1e803a368e043440a45bb6e92445234 -- 'packages/**/*.lean'
de2436a7f1e803a368e043440a45bb6e92445234:packages/transfer-leanin/BlobTransferLeanin.lean:9:  Download and Upload arrive as later submodules (`BlobTransferLeanin.Download`,
exit 0
```

Alternative-name equivalent-exposure check across the base tree's `packages/` sources — the only
matches are the shared file helpers, their documentation, and the helper check; no download
orchestration exists under any of these names:

```
$ git grep -n -E 'downloadObjectToFile|downloadToFile|openDownloadTemp|writeAllAt' de2436a7f1e803a368e043440a45bb6e92445234 -- packages/
exit 0 (only Common helpers in packages/transfer-leanin/BlobTransferLeanin/Common.lean, their prose in packages/transfer-leanin/BlobTransferLeanin.lean and packages/transfer-leanin/README.md, and helper usage in packages/transfer-leanin/check/Main.lean; no download orchestration)
```

The consumer test tree is absent at the base revision:

```
$ git ls-tree de2436a7f1e803a368e043440a45bb6e92445234 -- tests/transfer-leanin-download
exit 0 (empty)
```

At the base revision the module `BlobTransferLeanin.Download` is absent, so importing it fails
and there is no pre-change observation.

## Scenarios

### DL1 — a declared-length download writes every planned range at its offset and commits by rename

- **Actor:** a downstream caller importing `BlobTransferLeanin.Download` and `BlobTransportLeanin`
  and invoking `Blob.Transfer.Leanin.download` on the carrier-loop owner thread inside
  `LeanIn.Runtime.withCarrierLoop` with `Pooled.create` on the same executor and loop, a
  caller-owned `FileEnv`, and a fixed-clock `Blob.Client PooledM`.
- **Boundary:** public `Blob.Transfer.Leanin.download` in `IO`; loopback TCP peer on `127.0.0.1`;
  a temporary directory destination.
- **Given:** one fresh peer serving the 11-byte object `hello world`; bucket `bucket`, key `key`;
  destination `<tmp>/object.bin`; options `{ chunkSize := 4, concurrency := 1, temporarySuffix :=
  ".part" }`; `declaredLength := some 11`; no cancel token. The peer answers any ranged `GET`
  with `206`, exact `Content-Range: bytes <start>-<end>/11`, `Content-Length`, and exactly the
  requested object slice.
- **When:** the caller invokes `download pooled env executor lp request` once.
- **Then:** the result is `.ok result` with `result.bytesWritten = 11`, `result.rangeCount = 3`,
  and `result.etag = none`; the destination file exists and its bytes equal `hello world`; the
  temporary path `<tmp>/object.bin.part` does not exist; the peer's parsed `REQUEST` records
  contain exactly three `GET` requests for path `/bucket/key`, each with a parsed `Range` header
  binding a numeric `(start,end)` pair, and the set of pairs is exactly `{(0,3), (4,7), (8,10)}`
  (the set is compared as parsed Range pairs; no order among the three ranges is asserted);
  no `HEAD` request was recorded.
- **Why:** the download splits the declared length by the shared plan, writes each range at its
  offset, and commits the completed temporary file into place without a `HEAD`.
- **Reachability:** `new surface`; absent boundary recorded above.
- **Mock shape:** scripted loopback `peer.c` in `good11` mode; parsed `PORT`/`REQUEST`/`CLOSED`
  records; no model, clock, or public network.
- **Paths:** `tests/transfer-leanin-download/Download.contract.md`,
  `tests/transfer-leanin-download/DownloadContract.lean`,
  `tests/transfer-leanin-download/peer.c`, `tests/transfer-leanin-download/run.sh`,
  `tests/transfer-leanin-download/lakefile.lean`, `tests/transfer-leanin-download/lean-toolchain`.
- **Focused command:**
```bash
flock /tmp/maren-heavy-build.lock nix develop path:$PWD -c tests/transfer-leanin-download/run.sh
```

### DL2 — omitted length uses one signed HEAD; supplied length issues no HEAD; missing Content-Length is refused before any file

- **Actor:** the same downstream caller and runtime setup as DL1.
- **Boundary:** public `Blob.Transfer.Leanin.download` in `IO`; loopback peer `HEAD` and `GET`
  records; destination and temporary paths in a fresh temporary directory.
- **Given / When / Then:** three independent fresh setups (each its own peer and temporary
  directory), one download action per setup:
  1. **Omitted length.** Peer `HEAD /bucket/key` answers `200` with `Content-Length: 11` and
     `ETag: "etag-a"` and no body; ranged `GET`s serve the `hello world` object as in DL1.
     Request `declaredLength := none`, `chunkSize := 4`, `concurrency := 1`, destination
     `<tmp>/object.bin`. After one `download` call: the result is `.ok` with `bytesWritten = 11`,
     `rangeCount = 3`, `etag = some "\"etag-a\""`; destination bytes equal `hello world`; the
     temporary path is absent; the peer recorded exactly one `HEAD` request for `/bucket/key`
     with no Range header and three `GET` requests whose parsed Range pairs are exactly
     `{(0,3), (4,7), (8,10)}`.
  2. **Supplied length.** The same peer and object; request `declaredLength := some 11`,
     `chunkSize := 4`, `concurrency := 1`, destination `<tmp>/object.bin`. After one `download`
     call: the result is `.ok` with `bytesWritten = 11`, `rangeCount = 3`, `etag = none`;
     destination bytes equal `hello world`; the temporary path is absent; the peer recorded zero
     `HEAD` requests and three `GET` requests with the same range-pair set.
  3. **Missing Content-Length.** Fresh peer answers `HEAD /bucket/key` with `200`, `ETag`, and no
     `Content-Length` header (and no body); its `GET` handler answers `500` and is recorded if
     reached. Request `declaredLength := none`, `chunkSize := 4`, `concurrency := 1`,
     destination `<tmp>/object.bin`. After one `download` call: the result matches `.error
     (.failure (.object (.build _)))` (constructor matched, not detail prose); the destination
     path and the temporary path `<tmp>/object.bin.part` both do not exist; the peer recorded
     exactly one `HEAD` request and zero `GET` requests.
- **Why:** length discovery is explicit and bounded: a caller-supplied length avoids `HEAD`, an
  omitted length gets it from one signed `HEAD` including the ETag, and an unusable `HEAD` is
  refused before any temporary file or range request.
- **Reachability:** `new surface`; absent boundary recorded above.
- **Mock shape:** scripted loopback `peer.c` in `good11` and `head-no-length11` modes; peer `HEAD`
  responses configure `Content-Length` and `ETag` per case and log `REQUEST ... HEAD ...`
  separately from `GET`; no model, clock, or public network.
- **Paths:** same suite files.
- **Focused command:** same as DL1.

### DL3 — range responses that do not match the planned range fail typed with RangeFailure and leave no destination or temporary file

- **Actor:** the same downstream caller and runtime setup as DL1.
- **Boundary:** public `Blob.Transfer.Leanin.download` in `IO`; loopback peer range responses;
  destination and temporary paths in a fresh temporary directory.
- **Given / When / Then:** independent fresh setups (each own peer and temporary directory), one
  `download` call per setup, object `abcdefgh` (8 bytes), `declaredLength := some 8`, `chunkSize :=
  4`, `concurrency := 1` (ranges `{0,4}` and `{4,4}`), destination `<tmp>/object.bin`, temporary
  suffix `".part"`. The peer serves range 0 correctly (`206`, `Content-Range: bytes 0-3/8`) and
  misbehaves on range 1 unless noted:
  1. **Positive control — `200` for a single whole-object range.** Request `declaredLength := some
     4`, `chunkSize := 4` (one range `{0,4}`); peer answers `200`, `Content-Length: 4`, body
     `abcd`, no `Content-Range`. The result is `.ok` with `bytesWritten = 4`, `rangeCount = 1`,
     `etag = none`; destination bytes equal `abcd`; the temporary path is absent; one `GET`
     request carries `Range: bytes=0-3` and no `HEAD` is recorded.
  2. **`200` for a partial range.** Range 1 is answered `200` with body `efgh` (no
     `Content-Range`). The result matches `.error (.range rf)` with `rf.index = 1`, `rf.range =
     {offset := 4, length := 4}`, and `rf.failure` matching `.object (.build _)`; destination and
     temporary path are absent.
  3. **`206` with a wrong `Content-Range`.** Range 1 is answered `206` with `Content-Range: bytes
     0-3/8`, `Content-Length: 4`, body `efgh`. The same `.range` shape (`index = 1`, `range =
     {4,4}`, `.object (.build _)`); destination and temporary path are absent.
  4. **`206` with no `Content-Range`.** Range 1 is answered `206` with `Content-Length: 4`, body
     `efgh`, no `Content-Range`. The same `.range` shape; destination and temporary path are
     absent.
  5. **`206` with a mismatched `Content-Length`.** Range 1 is answered `206` with `Content-Range:
     bytes 4-7/8`, `Content-Length: 3`, body `efg`. The same `.range` shape; destination and
     temporary path are absent.
  6. **`206` with a short chunked body.** Range 1 is answered `206` with `Content-Range: bytes
     4-7/8` and `Transfer-Encoding: chunked`, body only `ef` (2 of 4 bytes) then end. The same
     `.range` shape; destination and temporary path are absent.
  7. **`206` with a long chunked body.** Range 1 is answered `206` with `Content-Range: bytes
     4-7/8` and `Transfer-Encoding: chunked`, body `efghij` (6 bytes for a 4-byte range). The same
     `.range` shape; destination and temporary path are absent.
  In every refused case the peer recorded no `HEAD` request, the parsed Range headers bind both
  requested ranges `{(0,3), (4,7)}`, the destination path is not created or replaced, and the
  temporary path is removed; assertions match constructors and structural fields, not prose.
- **Why:** a range download must not accept bytes from a response that does not exactly match its
  planned range, and the refusing path is typed per range and leaves no destination artifact.
- **Reachability:** `new surface`; absent boundary recorded above.
- **Mock shape:** scripted loopback `peer.c` in `dl3-1` through `dl3-7` modes, scripting
  `200`/`206`, `Content-Range`, `Content-Length` or chunked framing, and body length per case, and
  logging parsed `REQUEST` records; no model, clock, or public network.
- **Paths:** same suite files.
- **Focused command:** same as DL1.
