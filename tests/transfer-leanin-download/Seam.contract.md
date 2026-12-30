# Transfer telemetry seam and pooled parent/role contracts

These contracts state what a downstream caller observes at the public boundary of
`Blob.Telemetry`, `Blob.Transport.Leanin.Pooled.withParent`, and
`Blob.Transport.Leanin.Pooled.destinationRole`. The consumer (`SeamContract.lean`) imports the
root `Blob` barrel, `Blob.S3.Object`, and `BlobTransportLeanin`; it builds each `Pooled` with
`Pooled.create` over a fresh one-worker executor whose carriers the caller starts
(`LeanIn.Runtime.startCarriersFrom executor 0 (LeanIn.Sched.Executor.workerCount executor)`) and
drives `Blob.S3.Object.headObject` and `Blob.S3.Object.getObject` in `Blob.Transport.Leanin.PooledM`
from the unpinned caller. Each pooled scenario closes its pool with `Pooled.close` while the
carriers still run, then stops and joins the carriers, shuts down the blocking pool and the peer,
and removes its temporary directory.

Each pooled scenario runs against a fresh scripted loopback peer (`peer.c`) bound only to
`127.0.0.1` on an ephemeral port, started with mode `good11`, with a fresh temporary directory
and a fixed-clock `Blob.Client PooledM` fixture (endpoint `http://127.0.0.1:<port>` with region
`test`, synthetic credentials `AKIDEXAMPLE` / `contract-secret-value`, clock
`20200101 000000`, object `bucket` / `key`). The peer reports structured records on standard
output — `PORT <port>`, `REQUEST <acceptId> <ordinal> <method> <path> <range>` (the range field is
`-` when absent), and `CLOSED <acceptId>` — and ends on a `QUIT` line on its standard input. The
consumer parses these records into typed values and binds accept id, ordinal, method, path, and
range; no assertion matches tokens in concatenated text, and timeouts are watchdogs only.

The HTTP telemetry observer is an in-process `Http.Telemetry.Observer` fake whose
`onClientStart`, `prepareHop`, `prepareAttempt`, `onAttempt`, and `onClientComplete` callbacks
append typed records into an `IO.Ref` log owned by the scenario. `prepareHop` and
`prepareAttempt` return `#[]` and the log records the returned headers. Each client lifecycle is
partitioned by distinct nonzero `requestId` and must contain exactly one of each callback kind in
the order `onClientStart`, `prepareHop`, `prepareAttempt`, `onAttempt`, `onClientComplete`.

The check (`SeamContract.lean`, built as `blob-transfer-leanin-seam-check` and executed by
`run.sh` with the compiled peer and the paths `Blob/Telemetry.lean` and `Blob.lean`) prints one
`PASS` or `FAIL` line per assertion and exits nonzero on any mismatch; a case that silently skips
is a defect. `run.sh` keeps the existing download check and its `write-count.sh` last.

## Base revision observation

Observed at base revision `2c2502a7e28e5b0ee69d7bed1f8df373c5c24779`, in an isolated archive copy
outside the worktree:

```
$ base=$(mktemp -d /tmp/b1-s1-base.XXXXXX)
$ (git -C /home/maren/scidonia/sc-blob-lean archive 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779) | tar -x -C "$base"
exit 0
$ sha256sum "$base/Blob.lean" "$base/packages/transport-leanin/BlobTransportLeanin/Pooled.lean" "$base/Blob/S3.lean"
caa221247d376bf9b472c9cfa9fefd3337727950debda0f1f45df4812744c2ad  /tmp/b1-s1-base.UyUV8e/Blob.lean
58d42cdf92076e92bdd2d440c1201dd29cffba229dce304efa37deae6f3b6f30  /tmp/b1-s1-base.UyUV8e/packages/transport-leanin/BlobTransportLeanin/Pooled.lean
ba69a87fdb9294ca42b45f5f640608a1fe5b9f0f5981bb41f7ae558e67b10000  /tmp/b1-s1-base.UyUV8e/Blob/S3.lean
```

The intended seam and pooled parent/role readback boundaries are absent at this base under any
name. No pre-fix assertion red is reached and no reconstructed cut is staged; the contract is
pinned by a green run on the implemented tree. Reachability for all four scenarios is
`new surface`.

### Absence evidence (search detector)

TS1 — the `Blob.Telemetry` module and barrel import are absent, and no tracked Lean source defines
the transfer seam:

```
$ git -C /home/maren/scidonia/sc-blob-lean show 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779:Blob/Telemetry.lean
fatal: path 'Blob/Telemetry.lean' does not exist in '2c2502a7e28e5b0ee69d7bed1f8df373c5c24779'
exit 128
$ git -C /home/maren/scidonia/sc-blob-lean show 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779:Blob.lean | grep -c '^import Blob\.Telemetry$'
0
exit 1
$ git -C /home/maren/scidonia/sc-blob-lean grep -n -E 'namespace Blob\.Telemetry|TransferStart|AttemptObservation|TransferComplete|onTransferStart|onTransferComplete' 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779 -- '*.lean'
(no output)
exit 1
```

The same observations hold on the extracted archive copy (`test ! -e "$base/Blob/Telemetry.lean"`
exits 0; `grep -c '^import Blob\.Telemetry$' "$base/Blob.lean"` prints `0` and exits 1).

TS2, TS3, TS4 — no `Pooled.withParent`, no `CallOptions.parent` plumbing, no `parent` field on
`PooledImpl`, and no exported `Pooled.destinationRole` reader:

```
$ git -C /home/maren/scidonia/sc-blob-lean grep -n -E 'withParent|CallOptions\.parent|def destinationRole|parent := impl\.' 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779 -- 'packages/transport-leanin/BlobTransportLeanin/Pooled.lean'
(no output)
exit 1
$ grep -n -E 'withParent|CallOptions\.parent|def destinationRole|parent := impl\.' "$base/packages/transport-leanin/BlobTransportLeanin/Pooled.lean"
(no output)
exit 1
$ git -C /home/maren/scidonia/sc-blob-lean grep -n -E '\bwithParent\b' 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779 -- '*.lean'
(no output)
exit 1
$ git -C /home/maren/scidonia/sc-blob-lean grep -n -E 'def destinationRole|def telemetry|impl\.config' 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779 -- 'packages/transport-leanin/BlobTransportLeanin/Pooled.lean'
2c2502a7e28e5b0ee69d7bed1f8df373c5c24779:packages/transport-leanin/BlobTransportLeanin/Pooled.lean:599:                      { destinationRole := impl.config.destinationRole } with
2c2502a7e28e5b0ee69d7bed1f8df373c5c24779:packages/transport-leanin/BlobTransportLeanin/Pooled.lean:699:                    impl.config.retainBody impl.config.coalesceChunkSize
2c2502a7e28e5b0ee69d7bed1f8df373c5c24779:packages/transport-leanin/BlobTransportLeanin/Pooled.lean:700:                    impl.config.destinationRole) with
exit 0
$ git -C /home/maren/scidonia/sc-blob-lean show 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779:packages/transport-leanin/BlobTransportLeanin/Pooled.lean | grep -n -A6 '^structure Pooled'
269:structure Pooled where
270-  private mk ::
271-  private impl : PooledImpl
...
exit 0
$ git -C /home/maren/scidonia/sc-blob-lean show 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779:packages/transport-leanin/BlobTransportLeanin/Pooled.lean | sed -n '/^private structure PooledImpl/,/^$/p'
private structure PooledImpl where
  client : TransportLeanin.Client.Client
  controls : IO TransportLeanin.Controls
  executor : Sigma (fun cap : Nat => LeanIn.Runtime.Executor cap)
  workerCount : Nat
  maxConnections : Nat
  config : Pooled.Config
  nextWorker : Std.Mutex Nat
  closed : Std.Mutex Bool
```

The TS4 reader probe matches only uses inside private functions (the `bufferedPooled` and
`openStreaming` forwarding sites), not an exported accessor; `Pooled` has private `mk` and
`impl`, and `PooledImpl` has no `parent` field.

### Detector-validity control (separate role, same detector)

The same `git show` / `git grep` detector finds existing base files and operations, byte-pinned to
the archive hashes above:

```
$ git -C /home/maren/scidonia/sc-blob-lean show 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779:Blob/S3.lean >/dev/null
exit 0
$ git -C /home/maren/scidonia/sc-blob-lean show 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779:Blob.lean | grep -c '^import Blob\.S3$'
1
exit 0
$ git -C /home/maren/scidonia/sc-blob-lean grep -n -E 'def workerCount|def maxConnections|destinationRole := impl\.config\.destinationRole|structure Config' 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779 -- packages/transport-leanin/BlobTransportLeanin/Pooled.lean
2c2502a7e28e5b0ee69d7bed1f8df373c5c24779:packages/transport-leanin/BlobTransportLeanin/Pooled.lean:212:structure Config where
2c2502a7e28e5b0ee69d7bed1f8df373c5c24779:packages/transport-leanin/BlobTransportLeanin/Pooled.lean:351:def workerCount (pooled : Pooled) : Nat := pooled.impl.workerCount
2c2502a7e28e5b0ee69d7bed1f8df373c5c24779:packages/transport-leanin/BlobTransportLeanin/Pooled.lean:354:def maxConnections (pooled : Pooled) : Nat := pooled.impl.maxConnections
2c2502a7e28e5b0ee69d7bed1f8df373c5c24779:packages/transport-leanin/BlobTransportLeanin/Pooled.lean:599:                      { destinationRole := impl.config.destinationRole } with
exit 0
```

The existing download suite was not run from the isolated archive copy: `test -d "$base/.lake"`
exits 1, and materializing the pinned dependencies there would require network resolution; this
control role is carried by the byte-pinned existing files and operations above, not by the
absence probes.

### Equivalent-exposure-under-another-name check

- TS1: `git -C <repository-root> grep -n -E 'Blob\.Telemetry|namespace Blob\.Telemetry' 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779 -- '*.lean'` produces no output and exits 1. No tracked Lean source defines a transfer-observation namespace or observer; `Http.Telemetry` is the upstream HTTP seam, not a tracked transfer seam.
- TS2/TS3: no `Pooled.withParent`, no parent field or parameter on `PooledImpl`/`Pooled.Config` (`grep -n -E 'parent|Task\.Local|ambient'` over the base `Pooled.lean` matches only prose at lines 37 and 39 stating that ambient `Task.Local` parenting is not propagated across the pooled bridge), and no pooled parent-carrying API under any other name. `CallOptions.parent` exists upstream but is never passed by the base `Pooled.lean`.
- TS4: `git -C <repository-root> grep -n -E 'Option Http\.Telemetry\.DestinationRole' 2c2502a7e28e5b0ee69d7bed1f8df373c5c24779 -- packages/transport-leanin/BlobTransportLeanin/Pooled.lean` finds only the `Pooled.Config.destinationRole` field (line 253) and the private `openStreaming` argument (line 540); the only public `Pooled` accessors at base are `workerCount` and `maxConnections`, so no public function returns the configured role from a `Pooled`. `Pooled.Config.destinationRole` as an input field and the existing `destinationRole := impl.config.destinationRole` forwarding are positive controls on the role path, not a readback boundary.

## TS1 — `Blob.Telemetry` seam surface is runtime-agnostic, bounded, and inert by default

- **Actor:** a downstream Lean consumer importing the root `Blob` barrel and using the
  `Blob.Telemetry` types through it; the executable reads the repository paths
  `Blob/Telemetry.lean` and `Blob.lean` for the import-boundary check.
- **Boundary:** the public `Blob.Telemetry` module exported by `Blob.lean`: `Direction`,
  `FailureKind`, `Outcome`, `AttemptKind`, `TransferStart`, `AttemptObservation`,
  `RetryObservation`, `PayloadObservation`, `TransferComplete`, `Observer`, `Observer.inert`,
  and `Observer.isInert`; plus the direct `import` header of `Blob/Telemetry.lean` and the
  `Blob.lean` barrel import.
- **Given:** `Observer.inert`, `({} : Observer)`, and a single-callback observer
  `{ Observer.inert with onAttempt := some (fun _ => log.modify (· + 1)) }`; a valid
  `TraceContext` from `TraceContext.ofParts? "0123456789abcdef0123456789abcdef"
  "0123456789abcdef"` (asserted `some`); a valid `DestinationRole` from
  `DestinationRole.of? "storage.read"` (asserted `some`); fully populated sample values of every
  record structure using only numbers, enums, that context, and that role; all nine
  `FailureKind` constructors; `Outcome.success` and `Outcome.failure (.service)`; `AttemptKind`
  `.whole`, `.range 0`, and `.part 2`.
- **When:** read `Observer.isInert` for the inert, empty, and single-callback observers and
  inspect each of the five `Option` callback fields; construct and project every record field;
  pattern-match `Outcome.failure .service` to confirm `.service` is nullary; read the `import`
  lines of both source files; render `repr` of every populated record, enum, outcome, and
  attempt-kind sample; run the marker detector over those `repr` strings and over a synthetic
  affirmative-control string containing all markers.
- **Then:**
  - `Observer.isInert Observer.inert == true` and `Observer.isInert ({} : Observer) == true`;
    all five fields of `Observer.inert` are `none`; the single-callback observer has
    `isInert == false`, `onAttempt.isSome == true`, and the other four fields `none`.
  - Every record round-trips exactly the bounded values given (`TransferStart`
    `direction`/`totalBytes`/`rangeCount`/`partCount`/`trace`/`destinationRole`;
    `AttemptObservation`
    `kind`/`attempt`/`offset`/`length`/`outcome`/`bytes`/`trace`/`destinationRole`;
    `RetryObservation` `kind`/`attempt`/`nextAttempt`/`outcome`/`trace`/`destinationRole`;
    `PayloadObservation` `kind`/`attempt`/`direction`/`bytes`/`trace`/`destinationRole`;
    `TransferComplete`
    `direction`/`outcome`/`bytes`/`rangeCount`/`partCount`/`retries`/`trace`/`destinationRole`),
    and declared defaults are inert (`trace = none`, `destinationRole = none`, zero
    `PayloadBytes`, `TransferStart` optional counts `none`, `TransferComplete`
    counts/`retries` zero).
  - All nine `FailureKind` values are distinct; `Outcome.failure .service` matches the nullary
    `.service` constructor and `Outcome.failure .transport` is distinct from `Outcome.success`;
    `AttemptKind.whole`, `.range 0`, and `.part 2` are distinct.
  - Import boundary: the `import` lines of `Blob/Telemetry.lean` are exactly
    `["import Http.Telemetry"]` (no `LeanIn`, `Std.Async`, transport/transfer package, clock,
    socket, randomness, or Otel module); `Blob.lean` contains the exact line
    `import Blob.Telemetry`; the `Blob.Telemetry` types used by the executable compile through
    the `Blob` barrel.
  - Redaction/boundedness with affirmative detector control: the marker set
    `["http://", "https://", "AKIDEXAMPLE", "contract-secret-value", "X-Amz-", "/bucket/key",
    "hello world"]` is used by the same detector function; the detector finds each marker in the
    synthetic affirmative control string, while none of the marker strings occurs in the `repr`
    of any populated `Blob.Telemetry` record or enum sample. Positive instrument control: the
    same `repr`/search path finds `storage.read` (the `DestinationRole` value) and the trace hex
    identifiers in the populated sample `repr`s, so the detector observes field content rather
    than an empty rendering.
- **Why:** the seam types are pure bounded values with an inert default observer and no
  runtime, credential, or free-form payload surface before any transfer wiring lands.
- **Reachability:** `new surface` (absent `Blob/Telemetry.lean`, barrel import, and tracked
  transfer seam at the base revision; no pre-fix assertion is reached).
- **Mock shape:** pure Lean values plus the `IO.Ref` callback log; the only filesystem reads are
  the two source paths passed on the command line; no peer, network, model, or clock.

## TS2 — Default pooled config is inert and unchanged; `withParent none` and `destinationRole` defaults are inert

- **Actor:** a downstream LeanIn caller importing `Blob`, `Blob.S3.Object`, and
  `BlobTransportLeanin`, with a fresh one-worker started-carrier executor, live controls, fresh
  `good11` loopback peer, and a fixed-clock `Blob.Client PooledM` fixture.
- **Boundary:** public `Pooled.create` with default `({} : Pooled.Config)` and explicit inert
  `{ telemetry := {}, destinationRole := none }`; public `Pooled.destinationRole`; public
  `Pooled.withParent` with `none`; `Blob.S3.Object.headObject` (buffered) and
  `Blob.S3.Object.getObject` (streaming) over `PooledM` through `runPooled`; parsed peer records.
- **Given:** two independent runs, each with its own fresh peer and fresh pool: run A with
  default `Pooled.Config {}`, run B with explicit-inert
  `{ telemetry := ({} : Http.Telemetry.Observer), destinationRole := none }`. Object
  `{ bucket := "bucket", key := "key" }`.
- **When:** in each run, assert `Pooled.destinationRole pool == none` and
  `Pooled.destinationRole (Pooled.withParent pool none) == none`; issue one `headObject` through
  the pool; issue one `getObject`, drain its stream pieces to `none`, and close the stream; close
  the pool while carriers run; stop the peer and parse its `REQUEST` records.
- **Then:**
  - Both `Pooled.destinationRole` reads are `none` (base and `withParent ... none` copy).
  - Run A HEAD result is `.ok` metadata with `contentLength = some 11` and
    `etag = some "\"etag-a\""`; run A GET result is `.ok` status `200` and its concatenated
    `.data` bytes equal the bytes of `hello world`.
  - Run B's HEAD metadata, GET status, and GET body bytes are field-equal to run A's.
  - Peer records: each run records exactly two requests; parsed `(method, path, range)` sequences
    are `[("HEAD", "/bucket/key", "-"), ("GET", "/bucket/key", "-")]` for both runs and are equal
    between A and B; each request binds to a nonzero accept id and one-based ordinal with no
    duplicate binding. Explicit-inert run B is the affirmative control showing default config and
    explicit inert config produce identical requests and results.
- **Why:** adding the telemetry seam and parent plumbing leaves default pooled request/response
  behavior unchanged and exposes inert defaults for the new accessors.
- **Reachability:** `new surface` (`Pooled.withParent` and `Pooled.destinationRole` are absent at
  base; base `Pooled.create` and the S3 object route are the positive control).
- **Base observation:** no `Pooled.withParent` or `Pooled.destinationRole` accessor exists at
  base; base `PooledImpl` has no parent field; base `Pooled.Config` already carries `telemetry`
  and `destinationRole` fields and base `Pooled.create`/`workerCount`/`maxConnections` are found
  by the same search detector; no readback or parent API exists under another name.
- **Mock shape:** `peer.c` `good11` loopback plus the fixed-clock synthetic `Blob.Client`
  fixture; no observer recording, network, model, or clock assertion.

## TS3 — `Pooled.withParent` parents every HTTP client record on buffered HEAD and streaming GET; base stays parentless and `withParent none` clears

- **Actor:** a downstream LeanIn caller with a fresh one-worker started-carrier executor, fresh
  `good11` peer, a recording `Http.Telemetry.Observer`, and one pool configured with
  `{ telemetry := recordingObserver log, destinationRole := some role }`, where
  `role = (DestinationRole.of? "storage.read").get!` (asserted `some`); caller-supplied
  `trace = (TraceContext.ofParts? "0123456789abcdef0123456789abcdef" "0123456789abcdef").get!`
  (asserted `some`); fixed-clock `Blob.Client PooledM` fixture.
- **Boundary:** public `Pooled.withParent` and `Pooled.destinationRole` alongside
  `Pooled.create`, `Blob.S3.Object.headObject` (buffered), and `Blob.S3.Object.getObject`
  (streaming) in `PooledM`; recording HTTP observer log; parsed peer records.
- **Given:** `base := pool`, `parented := Pooled.withParent base (some trace)`, and
  `cleared := Pooled.withParent parented none`; all three share the same client, executor, and
  config. Three exchanges run in this order: (1) parented pool HEAD then GET; (2) base pool HEAD;
  (3) cleared pool HEAD — four HTTP client lifecycles in order.
- **When:** read `Pooled.destinationRole` for base, parented, and cleared; issue the three
  exchanges through `runPooled` (GET drained to `none` and closed); close the pool while
  carriers run; stop the peer; snapshot the observer log; parse peer `REQUEST` records.
- **Then:**
  - `Pooled.destinationRole base == some role`, and the same `some role` for `parented` and
    `cleared` (the copy shares configuration).
  - The observer log partitions into four lifecycles by distinct nonzero `requestId`; each
    lifecycle has exactly one `onClientStart`, one `prepareHop`, one `prepareAttempt`, one
    `onAttempt`, and one `onClientComplete`, in that order; within a lifecycle all five records
    share one identical `requestId`; `prepareHop`/`prepareAttempt` returned no headers; every
    `onClientComplete.outcome` is `.response { code := 200 }`.
  - The two parented lifecycles (lifecycle 1 HEAD, lifecycle 2 GET) carry `parent == some trace`
    (exact `TraceContext` equality) and `destinationRole == some role` on all five records;
    `onClientStart.method` is HEAD for the first and GET for the second; the GET stream body is
    exactly `hello world`.
  - The base HEAD lifecycle (run after the parented exchanges) carries `parent == none` and
    `destinationRole == some role` on all five records, proving `withParent` returned an
    immutable copy and did not mutate `base`.
  - The cleared HEAD lifecycle carries `parent == none` and `destinationRole == some role` on
    all five records, proving `withParent ... none` clears an explicit parent.
  - Peer records: four requests total with parsed `(method, path, range)` sequence
    `[("HEAD", "/bucket/key", "-"), ("GET", "/bucket/key", "-"), ("HEAD", "/bucket/key", "-"),
    ("HEAD", "/bucket/key", "-")]`, each bound to a nonzero accept id and one-based ordinal with
    no duplicate binding; no request is missing or extra. Parent and role bindings are parsed
    `Option` equality to the exact fixtures, not string tokens.
- **Why:** a caller can scope a transfer attempt to an exact trace context through the pooled
  route so every HTTP lifecycle callback reports that parent, while unparented and cleared pools
  keep `parent = none`.
- **Reachability:** `new surface` (`Pooled.withParent` and explicit parent plumbing are absent at
  base under any name; base `Pooled.Config.destinationRole` and the existing role forwarding are
  the positive control).
- **Base observation:** base `Pooled.lean` has no `withParent`, no `PooledImpl.parent`, and
  passes no `CallOptions.parent`; no other parent parameter/field exists on the pooled path and
  ambient `Task.Local` parenting is documented as not propagated; the same detector finds
  `Pooled.create`/`workerCount` and the existing `destinationRole` forwarding at base.
- **Mock shape:** `peer.c` `good11` loopback; in-process `IO.Ref` recording HTTP observer;
  fixed-clock synthetic `Blob.Client` fixture; no model, clock assertion, or external network.

## TS4 — `Pooled.destinationRole` reads the configured role and HTTP records carry it without changing wire requests

- **Actor:** a downstream LeanIn caller importing `Blob`, `Blob.S3.Object`,
  `BlobTransportLeanin`, and `Http.Telemetry`, with fresh one-worker started-carrier executors,
  fresh `good11` peers, and two recording HTTP observers.
- **Boundary:** public `Pooled.Config.destinationRole`, public `Pooled.destinationRole` reader on
  an opaque `Pooled` value, public `Pooled.withParent`, `Pooled.create`, and
  `Blob.S3.Object.headObject` in `PooledM`; recording HTTP observer logs; parsed peer records.
- **Given:** two independent runs, each with a fresh peer and pool: run A with
  `destinationRole := some roleA` where `roleA = (DestinationRole.of? "storage.write").get!`
  (asserted `some`) and recording observer A; run B with default destination role (`none`,
  observer B configured on the otherwise default config). `trace` as in TS3.
- **When:** read `Pooled.destinationRole` through a helper taking only `(pooled : Pooled)` for
  pool A, pool B, and a `Pooled.withParent poolA (some trace)` copy; issue one HEAD through each
  pool; close pools while carriers run; stop peers; snapshot both observer logs; parse peer
  requests.
- **Then:**
  - `Pooled.destinationRole poolA == some roleA`, `Pooled.destinationRole poolB == none`, and
    `Pooled.destinationRole (Pooled.withParent poolA (some trace)) == some roleA`; the same
    reader equality holds for pool B's `withParent` copy (`none`).
  - Pool A's lifecycle has the five callbacks in order with one identical nonzero `requestId`,
    `onClientStart.method = HEAD`, `onClientComplete.outcome = .response { code := 200 }`, and
    every one of the five records carries `destinationRole == some roleA`; the preparation hooks
    returned no headers.
  - Pool B's lifecycle has the five callbacks in order with one identical nonzero `requestId`,
    `onClientStart.method = HEAD`, `onClientComplete.outcome = .response { code := 200 }`, and
    every one of the five records carries `destinationRole == none`.
  - Peer request records: pool A and pool B each record exactly one HEAD request with parsed
    `(method, path, range)` `[("HEAD", "/bucket/key", "-")]`, each bound to a nonzero accept id
    and ordinal 1, and the parsed arrays are equal between A and B — the role is record-only and
    changes no wire request.
- **Why:** the opaque pooled value exposes the configured logical destination role readback, the
  role appears on every HTTP telemetry record, and configuring/reading it does not alter the
  wire request.
- **Reachability:** `new surface` (the `Pooled.destinationRole` reader on the opaque `Pooled` is
  absent at base under any name; base `Pooled.Config.destinationRole` and the existing role
  forwarding are positive controls on the role path, not a readback boundary).
- **Base observation:** no `def destinationRole`/`def telemetry` accessor exists at base;
  `Pooled` has private `mk` and private `impl`, and only `workerCount`/`maxConnections` are
  public accessors; no public function returns `Option Http.Telemetry.DestinationRole` from a
  `Pooled`; the same search detector finds existing `Pooled.Config.destinationRole` and
  `destinationRole := impl.config.destinationRole` forwarding.
- **Mock shape:** `peer.c` `good11` loopback; in-process `IO.Ref` recording HTTP observers;
  fixed-clock synthetic `Blob.Client` fixture; no model, clock assertion, or external network.
