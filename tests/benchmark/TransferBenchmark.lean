/-
  The transfer benchmark program.

  One process measures exactly one transfer mode (`std` or `leanin`) and one direction
  (`download` or `upload`) against an explicit S3-compatible endpoint, so the child's CPU time
  and peak RSS belong to a single structured row. All endpoint, credential, and size settings
  arrive through `BENCHMARK_*` environment variables supplied by `run.sh`; the program reads no
  ambient AWS or GCS setting and opens no cloud endpoint unless the caller points it there.

  Before timing, the program creates its bucket when absent (tolerating an already-owned bucket),
  or, when `BENCHMARK_PREEXISTING_BUCKET=1` is set, checks that the configured bucket already exists
  without creating it; it then writes a deterministic source file into the working directory, and —
  for a download — uploads that source as the object to read. The timed window wraps only the
  transfer iteration through the public `Blob.Transfer.Std` or `Blob.Transfer.Leanin` route.
  Result fields and the transferred
  bytes are verified outside the timed window: a download's destination is compared byte-for-byte
  with the source, and an upload's object is read back and compared with the source pattern.

  Timing uses `IO.monoNanosNow` per iteration. The row reports configured bytes and iterations,
  total bytes, wall time in ns and ms, throughput in MiB/s, latency min/median/max in ms, CPU user
  and system milliseconds, peak RSS KiB, verification, and status. The CPU and RSS fields are the
  literal tokens `@CPU_USER_MS@`, `@CPU_SYS_MS@`, and `@PEAK_RSS_KIB@`; the `rusage.c` wrapper
  replaces them from `wait4` for the child process before the row reaches stdout.
-/
import Blob.S3
import Blob.S3.Object
import Blob.Transfer
import Blob.Transfer.Plan
import BlobTransportStd
import BlobTransferStd
import BlobTransportLeanin
import BlobTransferLeanin
import BlobTransferLeanin.Download
import BlobTransferLeanin.Upload
import Http.Time
import TransportLeanin
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Blocking
import LeanIn.Runtime.Clock
import LeanIn.Sched.Executor
import LeanIn.Task.Error

open Blob
open Http

namespace TransferBenchmark

/-! ## Configuration -/

/-- Every explicit input for one mode and direction invocation. Credentials are bearer material:
the structure derives no `Repr` and never reaches a row or an error. -/
structure BenchmarkConfig where
  scheme : String
  host : String
  port : Option Nat
  region : String
  bucket : String
  accessKey : String
  secretKey : String
  mode : String
  direction : String
  protocol : String
  retain : Bool
  preexistingBucket : Bool
  probePieces : Bool
  coalesceChunkSize : Option Nat
  bytes : Nat
  iterations : Nat
  chunkSize : Nat
  concurrency : Nat
  partSize : Nat
  maxAttempts : Nat
  multipartThreshold : Nat
  workDir : System.FilePath

private def missingEnv (name : String) : IO α :=
  throw (IO.userError s!"missing required environment variable {name}")

private def requiredEnv (name : String) : IO String := do
  match ← IO.getEnv name with
  | some value =>
      if value.trimAscii.toString.isEmpty then missingEnv name else pure value
  | none => missingEnv name

private def optionalEnv (name : String) (default : String) : IO String := do
  match ← IO.getEnv name with
  | some value =>
      if value.trimAscii.toString.isEmpty then pure default else pure value
  | none => pure default

private def parseNat (name value : String) : IO Nat :=
  match value.trimAscii.toString.toNat? with
  | some parsed => pure parsed
  | none =>
      throw (IO.userError s!"{name} must be a nonnegative integer, got {reprStr value}")

private def natEnv (name : String) (default : Nat) : IO Nat := do
  match ← IO.getEnv name with
  | some value =>
      if value.trimAscii.toString.isEmpty then pure default else parseNat name value
  | none => pure default

private def optionalPort (name : String) : IO (Option Nat) := do
  match ← IO.getEnv name with
  | some value =>
      if value.trimAscii.toString.isEmpty then pure none
      else some <$> parseNat name value
  | none => pure none

private def optionalNatEnv (name : String) : IO (Option Nat) := do
  match ← IO.getEnv name with
  | some value =>
      if value.trimAscii.toString.isEmpty then pure none
      else some <$> parseNat name value
  | none => pure none

private def loadConfig : IO BenchmarkConfig := do
  let scheme ← optionalEnv "BENCHMARK_SCHEME" "http"
  let host ← requiredEnv "BENCHMARK_HOST"
  let port ← optionalPort "BENCHMARK_PORT"
  let region ← optionalEnv "BENCHMARK_REGION" "us-east-1"
  let bucket ← requiredEnv "BENCHMARK_BUCKET"
  let accessKey ← requiredEnv "BENCHMARK_ACCESS_KEY"
  let secretKey ← requiredEnv "BENCHMARK_SECRET_KEY"
  let mode ← requiredEnv "BENCHMARK_MODE"
  let direction ← requiredEnv "BENCHMARK_DIRECTION"
  let protocol ← optionalEnv "BENCHMARK_PROTOCOL" "http1"
  let retainRaw ← optionalEnv "BENCHMARK_RETAIN" "0"
  let probeRaw ← optionalEnv "BENCHMARK_PROBE_PIECES" "0"
  if probeRaw != "0" && probeRaw != "1" then
    throw (IO.userError s!"BENCHMARK_PROBE_PIECES must be 0 or 1, got {reprStr probeRaw}")
  let probePieces := probeRaw == "1"
  let preexistingRaw ← optionalEnv "BENCHMARK_PREEXISTING_BUCKET" "0"
  if preexistingRaw != "0" && preexistingRaw != "1" then
    throw (IO.userError
      s!"BENCHMARK_PREEXISTING_BUCKET must be 0 or 1, got {reprStr preexistingRaw}")
  let preexistingBucket := preexistingRaw == "1"
  let coalesceRaw ← optionalNatEnv "BENCHMARK_COALESCE_CHUNK_SIZE"
  let coalesceChunkSize ←
    match coalesceRaw with
    | some value =>
        if value == 0 then pure none else pure (some value)
    | none => pure none
  let bytes ← natEnv "BENCHMARK_BYTES" 16777216
  let iterations ← natEnv "BENCHMARK_ITERATIONS" 3
  let chunkSize ← natEnv "BENCHMARK_CHUNK_SIZE" 8388608
  let concurrency ← natEnv "BENCHMARK_CONCURRENCY" 4
  let partSize ← natEnv "BENCHMARK_PART_SIZE" 8388608
  let maxAttempts ← natEnv "BENCHMARK_MAX_ATTEMPTS" 3
  let multipartThreshold ← natEnv "BENCHMARK_MULTIPART_THRESHOLD" 4194304
  let workDir ← requiredEnv "BENCHMARK_WORK_DIR"
  if mode != "std" && mode != "leanin" then
    throw (IO.userError s!"BENCHMARK_MODE must be std or leanin, got {reprStr mode}")
  if direction != "download" && direction != "upload" then
    throw (IO.userError s!"BENCHMARK_DIRECTION must be download or upload, got {reprStr direction}")
  if protocol != "http1" && protocol != "http2" && protocol != "negotiate" then
    throw (IO.userError
      s!"BENCHMARK_PROTOCOL must be http1, http2, or negotiate, got {reprStr protocol}")
  if retainRaw != "0" && retainRaw != "1" then
    throw (IO.userError s!"BENCHMARK_RETAIN must be 0 or 1, got {reprStr retainRaw}")
  let retain := retainRaw == "1"
  if probePieces && (mode != "leanin" || direction != "download") then
    throw (IO.userError
      "BENCHMARK_PROBE_PIECES=1 requires BENCHMARK_MODE=leanin and BENCHMARK_DIRECTION=download")
  if bytes == 0 then
    throw (IO.userError "BENCHMARK_BYTES must be positive")
  if iterations == 0 then
    throw (IO.userError "BENCHMARK_ITERATIONS must be positive")
  if chunkSize == 0 then
    throw (IO.userError "BENCHMARK_CHUNK_SIZE must be positive")
  if concurrency == 0 then
    throw (IO.userError "BENCHMARK_CONCURRENCY must be positive")
  if partSize == 0 then
    throw (IO.userError "BENCHMARK_PART_SIZE must be positive")
  if maxAttempts == 0 then
    throw (IO.userError "BENCHMARK_MAX_ATTEMPTS must be positive")
  pure
    { scheme, host, port, region, bucket, accessKey, secretKey, mode, direction, protocol,
      retain, preexistingBucket, probePieces, coalesceChunkSize, bytes, iterations, chunkSize,
      concurrency, partSize, maxAttempts, multipartThreshold, workDir := System.FilePath.mk workDir }

private def BenchmarkConfig.endpoint (config : BenchmarkConfig) : Blob.S3.Endpoint :=
  { scheme := config.scheme
    host := config.host
    port := config.port
    region := config.region }

private def BenchmarkConfig.objectRef (config : BenchmarkConfig) : Blob.S3.ObjectRef :=
  { bucket := config.bucket, key := "benchmark-object.bin" }

private def downloadOptions (config : BenchmarkConfig) : Blob.Transfer.DownloadOptions :=
  { chunkSize := config.chunkSize
    concurrency := config.concurrency
    temporarySuffix := ".part" }

private def uploadOptions (config : BenchmarkConfig) : Blob.Transfer.UploadOptions :=
  { partSize := config.partSize
    concurrency := config.concurrency
    maxAttempts := config.maxAttempts
    multipartThreshold := config.multipartThreshold }

/-! ## Reporting helpers -/

/-- Bounded typed class text for one wire refusal. Payload strings such as a request target,
field value, or framing detail are never copied; only the constructor class and numeric limits. -/
private def wireErrorText : Http.Wire.WireError → String
  | .invalidHeader _ => "wire.invalidHeader"
  | .invalidRequestTarget _ => "wire.invalidRequestTarget"
  | .emptyHost => "wire.emptyHost"
  | .duplicateHost => "wire.duplicateHost"
  | .conflictingHost _ _ => "wire.conflictingHost"
  | .requestTransferEncoding => "wire.requestTransferEncoding"
  | .missingUpgrade => "wire.missingUpgrade"
  | .headIncomplete => "wire.headIncomplete"
  | .headTooLarge limit => s!"wire.headTooLarge limit={limit}"
  | .lineTooLarge limit => s!"wire.lineTooLarge limit={limit}"
  | .bareLf => "wire.bareLf"
  | .malformedHead _ => "wire.malformedHead"
  | .malformedStatusLine _ => "wire.malformedStatusLine"
  | .invalidVersion _ => "wire.invalidVersion"
  | .invalidStatusCode _ => "wire.invalidStatusCode"
  | .statusOutOfRange code => s!"wire.statusOutOfRange code={code}"
  | .malformedFieldLine _ => "wire.malformedFieldLine"
  | .obsFold => "wire.obsFold"
  | .tooManyHeaderFields limit => s!"wire.tooManyHeaderFields limit={limit}"
  | .duplicateContentLength => "wire.duplicateContentLength"
  | .invalidContentLength _ => "wire.invalidContentLength"
  | .mismatchedContentLength declared actual =>
      s!"wire.mismatchedContentLength declared={declared} actual={actual}"
  | .conflictingFraming => "wire.conflictingFraming"
  | .unsupportedTransferCoding _ => "wire.unsupportedTransferCoding"
  | .invalidChunkSize _ => "wire.invalidChunkSize"
  | .chunkDataNotCrlf => "wire.chunkDataNotCrlf"
  | .bodyTooShort remaining => s!"wire.bodyTooShort remaining={remaining}"
  | .bodyTooLarge limit => s!"wire.bodyTooLarge limit={limit}"
  | .chunkIncomplete => "wire.chunkIncomplete"
  | .trailingBytes count => s!"wire.trailingBytes count={count}"
  | .malformedFraming _ => "wire.malformedFraming"
  | .unsupportedProtocolSwitch => "wire.unsupportedProtocolSwitch"

private def engineFailureText : Http.Engine.Failure → String
  | .wire error => wireErrorText error
  | .invalidRequestBody _ => "engine.invalidRequestBody"
  | .deadlineExpired => "engine.deadlineExpired"
  | .cancelled => "engine.cancelled"

/-- Bounded typed text for one transport failure. The detail strings already produced by the
transport adapters are static class messages; a protocol failure reports only its bounded class
and numeric limits, never a URL, header value, request path, or credential. -/
private def transportErrorText : TransportError → String
  | .unsupported detail => s!"unsupported: {detail}"
  | .failed detail => s!"failed: {detail}"
  | .protocol failure => s!"protocol: {engineFailureText failure}"

private def transferFailureText : Blob.Transfer.Failure → String
  | .plan _ => "plan failure"
  | .uploadPlan _ => "upload plan failure"
  | .options detail => s!"options failure: {detail}"
  | .io detail => s!"io failure: {detail}"
  | .transport cause => s!"transport failure: {transportErrorText cause}"
  | .object (.transport cause) => s!"object transport failure: {transportErrorText cause}"
  | .object _ => "object failure"
  | .part _ => "part failure"
  | .cancelled => "cancelled"

private def downloadFailureText : Blob.Transfer.Leanin.DownloadFailure → String
  | .failure cause => transferFailureText cause
  | .range cause => s!"range {cause.index} failure: {transferFailureText cause.failure}"

private def objectFailureText : Blob.S3.Object.Failure → String
  | .unsupported _ => "object unsupported"
  | .transport cause => s!"object transport failure: {transportErrorText cause}"
  | .build detail => s!"object request failure: {detail}"
  | .sign detail => s!"object sign failure: {detail}"
  | .decode _ => "object response decode failure"
  | .service response => s!"service {response.code}: {response.message}"

private def padLeft (width : Nat) (text : String) : String :=
  if text.length >= width then text
  else String.ofList (List.replicate (width - text.length) '0') ++ text

private def fixed3 (scaled : Nat) : String :=
  s!"{scaled / 1000}.{padLeft 3 (toString (scaled % 1000))}"

private def msOfNs (nanos : Nat) : String :=
  fixed3 (nanos / 1000)

/-! ## Deterministic source file and verification -/

private def patternByte (index : Nat) : UInt8 :=
  UInt8.ofNat (index % 251)

private def patternBlockSize : Nat := 251 * 256

private def patternBlock : ByteArray :=
  ByteArray.mk ((List.range patternBlockSize).toArray.map fun index => patternByte index)

private partial def matchesPatternFrom (bytes : ByteArray) (offset index : Nat) : Bool :=
  if index >= bytes.size then true
  else if bytes.get! index == patternByte (offset + index) then
    matchesPatternFrom bytes offset (index + 1)
  else false

private def matchesPattern (bytes : ByteArray) (offset : Nat) : Bool :=
  matchesPatternFrom bytes offset 0

private def writePatternFile (path : System.FilePath) (size : Nat) : IO Unit := do
  let handle ← IO.FS.Handle.mk path .write
  let mut offset := 0
  while offset < size do
    let take := min patternBlockSize (size - offset)
    let piece :=
      if take == patternBlockSize then patternBlock
      else
        ByteArray.mk
          ((List.range take).toArray.map fun index => patternByte (offset + index))
    handle.write piece
    offset := offset + take
  handle.flush

private def removeIfExists (path : System.FilePath) : IO Unit := do
  try
    IO.FS.removeFile path
  catch _ =>
    pure ()

/-- Largest chunk read while verifying a file; fixed so verification retains no whole-file buffer. -/
private def verifyChunkSize : Nat := 65536

/-- Read `path` in fixed-size chunks and require every byte to match the deterministic pattern at
its offset, and the total byte count to equal `size`. -/
private def verifyPatternFile (label : String) (path : System.FilePath) (size : Nat) :
    IO Unit := do
  let handle ← IO.FS.Handle.mk path .read
  let mut offset := 0
  let mut finished := false
  while !finished do
    let chunk ← handle.read (USize.ofNat verifyChunkSize)
    if chunk.size == 0 then
      finished := true
    else
      if !matchesPattern chunk offset then
        throw (IO.userError s!"{label} bytes do not match the deterministic source pattern")
      offset := offset + chunk.size
  if offset != size then
    throw (IO.userError s!"{label} file carries {offset} bytes, expected {size}")

private def prepareSource (config : BenchmarkConfig) (source : System.FilePath) : IO Unit := do
  writePatternFile source config.bytes
  let metadata ← System.FilePath.metadata source
  if metadata.byteSize.toNat != config.bytes then
    throw (IO.userError "the prepared source file size does not match the configuration")
  verifyPatternFile "source" source config.bytes

/-- Verify both files in fixed-size chunks against the deterministic pattern rather than retaining
either whole file. -/
private def verifyFilesEqual (label : String) (source destination : System.FilePath)
    (size : Nat) : IO Unit := do
  let sourceMetadata ← System.FilePath.metadata source
  let destinationMetadata ← System.FilePath.metadata destination
  if sourceMetadata.byteSize.toNat != size then
    throw (IO.userError
      s!"{label} source file carries {sourceMetadata.byteSize.toNat} bytes, expected {size}")
  if destinationMetadata.byteSize.toNat != size then
    throw (IO.userError
      s!"{label} destination file carries {destinationMetadata.byteSize.toNat} bytes, expected {size}")
  verifyPatternFile s!"{label} source" source size
  verifyPatternFile s!"{label} destination" destination size

private def verifyUploadedObject (config : BenchmarkConfig)
    (client : Blob.Client Blob.Transport.Std.StdM) : IO Unit := do
  match ← Blob.Transport.Std.runStd {} (Blob.S3.Object.getObject client config.objectRef) with
  | .error failure =>
      throw (IO.userError s!"upload verification failed: {objectFailureText failure}")
  | .ok result =>
      if result.status.code != 200 then
        throw (IO.userError s!"upload verification returned status {result.status.code}")
      let mut offset := 0
      let mut stream := result.stream
      let mut finished := false
      while !finished do
        match ← Blob.Transport.Std.runStd {} stream.next with
        | .error _ =>
            let _ ← Blob.Transport.Std.runStd {} stream.close
            throw (IO.userError "upload verification response stream failed")
        | .ok none =>
            finished := true
        | .ok (some (.trailers _)) =>
            pure ()
        | .ok (some (.data bytes)) =>
            if !matchesPattern bytes offset then
              let _ ← Blob.Transport.Std.runStd {} stream.close
              throw (IO.userError "uploaded object bytes do not match the source pattern")
            offset := offset + bytes.size
      let _ ← Blob.Transport.Std.runStd {} stream.close
      if offset != config.bytes then
        throw (IO.userError s!"uploaded object carries {offset} bytes, expected {config.bytes}")

/-! ## Runtime setup -/

private abbrev Executor := LeanIn.Runtime.Executor 256

private def nowTimestamp : IO Blob.SigV4.Timestamp := do
  let stamp ← Std.Time.Timestamp.now
  let seconds := Int.toNat stamp.toSecondsSinceUnixEpoch.toInt
  match Blob.SigV4.Timestamp.ofEpoch? seconds with
  | some timestamp => pure timestamp
  | none => throw (IO.userError "the host clock is outside the supported timestamp range")

private def stdClient (config : BenchmarkConfig) : Blob.Client Blob.Transport.Std.StdM :=
  { endpoint := config.endpoint
    credentials :=
      { accessKeyId := config.accessKey
        secretAccessKey := config.secretKey }
    clock := fun _ => nowTimestamp }

private def leaninClient (config : BenchmarkConfig) :
    Blob.Client Blob.Transport.Leanin.PooledM :=
  { endpoint := config.endpoint
    credentials :=
      { accessKeyId := config.accessKey
        secretAccessKey := config.secretKey }
    clock := fun _ => nowTimestamp }

private def protocolPreference (protocol : String) : Http.Protocol.Preference :=
  match protocol with
  | "http2" => .http2
  | "negotiate" => .negotiate
  | _ => .http1

/-- The pooled LeanIn transport configuration for the benchmark: the selected protocol
preference, the configured body-retention and HTTP/2 DATA coalescing settings, and the benchmark's
configured concurrency as the per-worker HTTP/1.1 connection limit, so download range capacity and
multipart part concurrency keep their configured breadth under the per-worker connection cap. -/
private def leaninPoolConfig (config : BenchmarkConfig) :
    Blob.Transport.Leanin.Pooled.Config :=
  { protocol := protocolPreference config.protocol
    retainBody := config.retain
    coalesceChunkSize := config.coalesceChunkSize
    connectTimeout := Std.Time.Millisecond.Offset.ofNat 5000
    maxConnections := config.concurrency }

private def newStop : IO (LeanIn.Task.Task Unit) := do
  let cell ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let token ← LeanIn.Task.Cancel.new
  pure { cell := cell, token := token }

private def liveControls : IO TransportLeanin.Controls := do
  let hooks ← LeanIn.Runtime.Hooks.new
  pure
    { hooks := hooks
      clock := LeanIn.Runtime.Clock.live hooks
      stop := ← newStop }

/-- Close a pooled transport, capturing both its typed close failure and any thrown error so a
cleanup failure can be reported without replacing a transfer failure. -/
private def closeLeaninPooled (pooled : Blob.Transport.Leanin.Pooled) :
    IO (Except IO.Error (Option TransportLeanin.Client.Error)) := do
  try
    pure (.ok (← Blob.Transport.Leanin.Pooled.close pooled))
  catch error => pure (.error error)

/-- Report a pooled close failure that occurred while another failure is propagating. -/
private def reportCloseFailure
    (outcome : Except IO.Error (Option TransportLeanin.Client.Error)) : IO Unit := do
  match outcome with
  | .ok none => pure ()
  | .ok (some error) =>
      IO.eprintln s!"benchmark cleanup: leanin pool close failed: {reprStr error}"
  | .error error =>
      IO.eprintln s!"benchmark cleanup: leanin pool close threw: {toString error}"

/-- Run `body` with a fresh blocking pool and an executor whose carriers run for every worker. The
body runs on the unpinned caller; the carriers are stopped and joined before the blocking pool is
shut down, whether the body returns or throws. -/
private def withLeaninRuntime {α : Type}
    (body : Blob.Transfer.Leanin.FileEnv → Executor → IO α) :
    IO α := do
  let blockPool ← LeanIn.Runtime.BlockingPool.new 1
  try
    let fileHooks ← LeanIn.Runtime.Hooks.new
    let env : Blob.Transfer.Leanin.FileEnv := { pool := blockPool, hooks := fileHooks }
    let executor ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
    let carriers ← LeanIn.Runtime.startCarriersFrom executor 0
      (LeanIn.Sched.Executor.workerCount executor)
    let outcome : Except IO.Error α ←
      try
        pure (.ok (← body env executor))
      catch error => pure (.error error)
    try LeanIn.Runtime.Carriers.stop carriers catch _ => pure ()
    try LeanIn.Runtime.Carriers.join carriers catch _ => pure ()
    match outcome with
    | .ok value => pure value
    | .error error => throw error
  finally
    try LeanIn.Runtime.BlockingPool.shutdownAndWait blockPool catch _ => pure ()

/-! ## Bucket and pre-upload -/

private def bucketExistsCode (code : String) : Bool :=
  code == "BucketAlreadyOwnedByYou" || code == "BucketAlreadyExists"

private def ensureBucket (config : BenchmarkConfig)
    (client : Blob.Client Blob.Transport.Std.StdM) : IO Unit := do
  match ← Blob.Transport.Std.runStd {}
      (Blob.S3.Object.createBucket client config.bucket) with
  | .ok () => pure ()
  | .error (.service response) =>
      if bucketExistsCode response.code then pure ()
      else
        throw (IO.userError s!"bucket creation failed: {objectFailureText (.service response)}")
  | .error failure =>
      throw (IO.userError s!"bucket creation failed: {objectFailureText failure}")

/-- Prepare the bucket before any transfer: when the bucket is not pre-existing, create it if
absent; when it is pre-existing, verify it with a HEAD request and never create it. -/
private def prepareBucket (config : BenchmarkConfig)
    (client : Blob.Client Blob.Transport.Std.StdM) : IO Unit := do
  if config.preexistingBucket then
    match ← Blob.Transport.Std.runStd {}
        (Blob.S3.Object.headBucket client config.bucket) with
    | .ok () => pure ()
    | .error failure =>
        throw (IO.userError
          s!"bucket preflight failed: bucket '{config.bucket}' must pre-exist: {objectFailureText failure}")
  else
    ensureBucket config client

private def preuploadForDownload (config : BenchmarkConfig)
    (client : Blob.Client Blob.Transport.Std.StdM) (source : System.FilePath) : IO Unit := do
  match ← Blob.Transport.Std.runStd {}
      (Blob.Transfer.Std.uploadFileToObject client config.objectRef source (uploadOptions config)) with
  | .error failure =>
      throw (IO.userError s!"preparing download object failed: {transferFailureText failure}")
  | .ok result =>
      if result.bytesRead != config.bytes then
        throw (IO.userError
          s!"preparing download object read {result.bytesRead} bytes, expected {config.bytes}")

/-! ## Timed routes -/

private def expectedDownloadRanges (config : BenchmarkConfig) : IO Nat := do
  match Blob.Transfer.Plan.planRanges config.bytes config.chunkSize with
  | .ok plan => pure plan.ranges.size
  | .error error =>
      throw (IO.userError s!"download range plan refused: {reprStr error}")

private def expectedLeaninParts (config : BenchmarkConfig) : IO Nat := do
  match Blob.Transfer.Leanin.planUpload config.bytes (uploadOptions config) with
  | .error failure =>
      throw (IO.userError s!"upload plan refused: {transferFailureText failure}")
  | .ok (.single _) => pure 1
  | .ok (.multipart plan) => pure plan.parts.size

private def runStdDownload (config : BenchmarkConfig)
    (client : Blob.Client Blob.Transport.Std.StdM)
    (source destination : System.FilePath) (expectedRanges : Nat) : IO (Array Nat) := do
  removeIfExists destination
  removeIfExists (System.FilePath.mk (destination.toString ++ ".part"))
  let mut times : Array Nat := #[]
  for _ in List.range config.iterations do
    let start ← IO.monoNanosNow
    let outcome ← Blob.Transport.Std.runStd {}
      (Blob.Transfer.Std.downloadObjectToFile client config.objectRef destination
        (downloadOptions config))
    let stop ← IO.monoNanosNow
    match outcome with
    | .error failure =>
        throw (IO.userError s!"download failed: {transferFailureText failure}")
    | .ok result =>
        if result.bytesWritten != config.bytes then
          throw (IO.userError
            s!"download reported {result.bytesWritten} bytes, expected {config.bytes}")
        if result.rangeCount != expectedRanges then
          throw (IO.userError
            s!"download reported {result.rangeCount} ranges, expected {expectedRanges}")
    times := times.push (stop - start)
  verifyFilesEqual "download" source destination config.bytes
  pure times

private def runStdUpload (config : BenchmarkConfig)
    (client : Blob.Client Blob.Transport.Std.StdM)
    (source : System.FilePath) : IO (Array Nat) := do
  let mut times : Array Nat := #[]
  for _ in List.range config.iterations do
    let start ← IO.monoNanosNow
    let outcome ← Blob.Transport.Std.runStd {}
      (Blob.Transfer.Std.uploadFileToObject client config.objectRef source
        (uploadOptions config))
    let stop ← IO.monoNanosNow
    match outcome with
    | .error failure =>
        throw (IO.userError s!"upload failed: {transferFailureText failure}")
    | .ok result =>
        if result.bytesRead != config.bytes then
          throw (IO.userError
            s!"upload reported {result.bytesRead} bytes, expected {config.bytes}")
        if result.partCount != 1 then
          throw (IO.userError s!"std upload reported {result.partCount} parts, expected 1")
    times := times.push (stop - start)
  verifyUploadedObject config client
  pure times

private def runLeaninDownload (config : BenchmarkConfig)
    (source destination : System.FilePath) (expectedRanges : Nat) : IO (Array Nat) := do
  removeIfExists destination
  removeIfExists (System.FilePath.mk (destination.toString ++ ".part"))
  withLeaninRuntime fun env executor => do
    let pooled ←
      match ← Blob.Transport.Leanin.Pooled.create executor (leaninPoolConfig config)
          liveControls with
      | .error error =>
          throw (IO.userError s!"leanin pool create failed: {reprStr error}")
      | .ok pooled => pure pooled
    let client := leaninClient config
    let request : Blob.Transfer.Leanin.DownloadRequest :=
      { client := client
        object := config.objectRef
        destination := destination.toString
        options := downloadOptions config }
    let outcome : Except IO.Error (Array Nat) ←
      try
        let mut times : Array Nat := #[]
        for _ in List.range config.iterations do
          let start ← IO.monoNanosNow
          let outcome ← Blob.Transfer.Leanin.download pooled env request
          let stop ← IO.monoNanosNow
          match outcome with
          | .error failure =>
              throw (IO.userError s!"download failed: {downloadFailureText failure}")
          | .ok result =>
              if result.bytesWritten != config.bytes then
                throw (IO.userError
                  s!"download reported {result.bytesWritten} bytes, expected {config.bytes}")
              if result.rangeCount != expectedRanges then
                throw (IO.userError
                  s!"download reported {result.rangeCount} ranges, expected {expectedRanges}")
          times := times.push (stop - start)
        pure (.ok times)
      catch error => pure (.error error)
    let closeOutcome ← closeLeaninPooled pooled
    match outcome with
    | .error error =>
        reportCloseFailure closeOutcome
        throw error
    | .ok times =>
        match closeOutcome with
        | .error error => throw error
        | .ok (some error) =>
            throw (IO.userError s!"leanin pool close failed: {reprStr error}")
        | .ok none => pure ()
        verifyFilesEqual "download" source destination config.bytes
        pure times

/-- Close a probe stream best-effort; a close failure cannot replace a probe result or failure. -/
private def closeProbeStream (pooled : Blob.Transport.Leanin.Pooled)
    (stream : Blob.Stream Blob.Transport.Leanin.PooledM) : IO Unit := do
  try
    Blob.Transport.Leanin.runPooled pooled stream.close
  catch _ => pure ()

/-- Drive one whole-object streaming GET through the public pooled LeanIn route, count non-empty
`.data` pieces, ignore trailers, verify every piece against the deterministic pattern at its
offset, and require the total to equal the configured byte count. -/
private def runPieceProbe (config : BenchmarkConfig) : IO Nat := do
  IO.FS.createDirAll config.workDir
  let source := config.workDir / "source.bin"
  prepareSource config source
  let client := stdClient config
  prepareBucket config client
  preuploadForDownload config client source
  withLeaninRuntime fun _env executor => do
    let pooled ←
      match ← Blob.Transport.Leanin.Pooled.create executor (leaninPoolConfig config)
          liveControls with
      | .error error =>
          throw (IO.userError s!"leanin pool create failed: {reprStr error}")
      | .ok pooled => pure pooled
    let probeClient := leaninClient config
    let outcome : Except IO.Error Nat ←
      try
        match ← Blob.Transport.Leanin.runPooled pooled
            (Blob.S3.Object.getObject probeClient config.objectRef {}) with
        | .error failure =>
            pure (.error (IO.userError
              s!"piece probe GET failed: {objectFailureText failure}"))
        | .ok result =>
            if result.status.code != 200 then
              closeProbeStream pooled result.stream
              pure (.error (IO.userError
                s!"piece probe returned status {result.status.code}"))
            else
              let mut offset := 0
              let mut pieces := 0
              let mut failure : Option String := none
              let mut finished := false
              while !finished do
                match ← Blob.Transport.Leanin.runPooled pooled result.stream.next with
                | .error cause =>
                    failure := some s!"piece probe stream failed: {transportErrorText cause}"
                    finished := true
                | .ok none =>
                    finished := true
                | .ok (some (.trailers _)) =>
                    pure ()
                | .ok (some (.data bytes)) =>
                    if bytes.size > 0 then
                      pieces := pieces + 1
                      if !matchesPattern bytes offset then
                        failure := some "piece probe bytes do not match the deterministic source pattern"
                        finished := true
                      else
                        offset := offset + bytes.size
              closeProbeStream pooled result.stream
              match failure with
              | some message => pure (.error (IO.userError message))
              | none =>
                  if offset != config.bytes then
                    pure (.error (IO.userError
                      s!"piece probe received {offset} bytes, expected {config.bytes}"))
                  else
                    pure (.ok pieces)
      catch error => pure (.error error)
    let closeOutcome ← closeLeaninPooled pooled
    match outcome with
    | .error error =>
        reportCloseFailure closeOutcome
        throw error
    | .ok pieces =>
        match closeOutcome with
        | .error error => throw error
        | .ok (some error) =>
            throw (IO.userError s!"leanin pool close failed: {reprStr error}")
        | .ok none => pure pieces

/-- The single structured row printed by the opt-in piece-count probe. -/
private def pieceProbeRow (config : BenchmarkConfig) (pieces : Nat) : String :=
  let rowRetain := if config.retain then "true" else "false"
  let rowCoalesce :=
    match config.coalesceChunkSize with
    | some size => toString size
    | none => "none"
  s!"PIECES protocol={config.protocol} retain={rowRetain} coalesce={rowCoalesce} bytes={config.bytes} pieces={pieces} verified=PASS"

private def runLeaninUpload (config : BenchmarkConfig) (source : System.FilePath)
    (expectedParts : Nat) : IO (Array Nat) := do
  withLeaninRuntime fun env executor => do
    let pooled ←
      match ← Blob.Transport.Leanin.Pooled.create executor (leaninPoolConfig config)
          liveControls with
      | .error error =>
          throw (IO.userError s!"leanin pool create failed: {reprStr error}")
      | .ok pooled => pure pooled
    let client := leaninClient config
    let options := uploadOptions config
    let outcome : Except IO.Error (Array Nat) ←
      try
        let mut times : Array Nat := #[]
        for _ in List.range config.iterations do
          let start ← IO.monoNanosNow
          let outcome ← Blob.Transport.Leanin.runPooled pooled
            (Blob.Transfer.Leanin.uploadFile client env config.objectRef
              source.toString options)
          let stop ← IO.monoNanosNow
          match outcome with
          | .error failure =>
              throw (IO.userError s!"upload failed: {transferFailureText failure}")
          | .ok result =>
              if result.bytesRead != config.bytes then
                throw (IO.userError
                  s!"upload reported {result.bytesRead} bytes, expected {config.bytes}")
              if result.partCount != expectedParts then
                throw (IO.userError
                  s!"upload reported {result.partCount} parts, expected {expectedParts}")
          times := times.push (stop - start)
        pure (.ok times)
      catch error => pure (.error error)
    let closeOutcome ← closeLeaninPooled pooled
    match outcome with
    | .error error =>
        reportCloseFailure closeOutcome
        throw error
    | .ok times =>
        match closeOutcome with
        | .error error => throw error
        | .ok (some error) =>
            throw (IO.userError s!"leanin pool close failed: {reprStr error}")
        | .ok none => pure ()
        verifyUploadedObject config (stdClient config)
        pure times

/-! ## Row assembly and entry point -/

private def routeName (config : BenchmarkConfig) : String :=
  match config.mode, config.direction with
  | "std", "download" => "Blob.Transfer.Std.downloadObjectToFile"
  | "std", "upload" => "Blob.Transfer.Std.uploadFileToObject"
  | "leanin", "download" => "Blob.Transfer.Leanin.download"
  | "leanin", "upload" => "Blob.Transfer.Leanin.uploadFile"
  | _, _ => "unknown"

private def buildRow (config : BenchmarkConfig) (times : Array Nat) : IO String := do
  if times.size == 0 then
    throw (IO.userError "no timed iterations were recorded")
  let sorted := (times.toList.mergeSort fun left right => left < right).toArray
  let minNs := sorted[0]!
  let maxNs := sorted[sorted.size - 1]!
  let medianNs :=
    if sorted.size % 2 == 1 then
      sorted[sorted.size / 2]!
    else
      (sorted[sorted.size / 2 - 1]! + sorted[sorted.size / 2]!) / 2
  let wallNs := times.foldl (fun total duration => total + duration) 0
  if wallNs == 0 then
    throw (IO.userError "total wall time was zero")
  let bytesTotal := config.bytes * config.iterations
  let throughput :=
    fixed3 ((bytesTotal * 1_000_000_000 * 1000) / (1048576 * wallNs))
  let rowProtocol := if config.mode == "std" then "std" else config.protocol
  let rowRetain :=
    if config.mode == "std" then "std"
    else if config.retain then "true"
    else "false"
  let rowCoalesce :=
    if config.mode == "std" then "std"
    else
      match config.coalesceChunkSize with
      | some size => toString size
      | none => "none"
  pure
    s!"BENCHMARK route={routeName config} mode={config.mode} direction={config.direction} bytes={config.bytes} iterations={config.iterations} bytes_total={bytesTotal} wall_ns={wallNs} wall_ms={msOfNs wallNs} throughput_mib_s={throughput} latency_min_ms={msOfNs minNs} latency_median_ms={msOfNs medianNs} latency_max_ms={msOfNs maxNs} cpu_user_ms=@CPU_USER_MS@ cpu_sys_ms=@CPU_SYS_MS@ peak_rss_kib=@PEAK_RSS_KIB@ verified=PASS status=PASS protocol={rowProtocol} retain={rowRetain} coalesce={rowCoalesce}"

private def runBenchmark (config : BenchmarkConfig) : IO (Array Nat) := do
  IO.FS.createDirAll config.workDir
  let source := config.workDir / "source.bin"
  let destination := config.workDir / "download.bin"
  prepareSource config source
  let expectedRanges ← expectedDownloadRanges config
  let client := stdClient config
  prepareBucket config client
  if config.direction == "download" then
    preuploadForDownload config client source
    if config.mode == "std" then
      runStdDownload config client source destination expectedRanges
    else
      runLeaninDownload config source destination expectedRanges
  else
    if config.mode == "std" then
      runStdUpload config client source
    else
      let expectedParts ← expectedLeaninParts config
      runLeaninUpload config source expectedParts

def runMain : IO UInt32 := do
  try
    let config ← loadConfig
    if config.probePieces then
      let pieces ← runPieceProbe config
      IO.println (pieceProbeRow config pieces)
      pure 0
    else
      let times ← runBenchmark config
      let row ← buildRow config times
      IO.println row
      pure 0
  catch error =>
    IO.eprintln s!"FAIL benchmark: {toString error}"
    pure 1

end TransferBenchmark

def main (_args : List String) : IO UInt32 :=
  TransferBenchmark.runMain
