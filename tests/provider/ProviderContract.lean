/-
  Provider descriptors resolve documented endpoint, signing, style, and
  capability data, and existing `Blob.S3` builders consume the descriptor's endpoint as data.

  Actor: a downstream Lean application imports `Blob.Provider` and `Blob.S3`, constructs the
  five provider descriptors with caller-supplied account, region, and location values, reads
  their documented fields and capability decisions, and passes each descriptor's `endpoint` to
  the existing request builders.

  Boundary: the application acts only through the exported constructors (`aws`, `gcsXml`, `r2`,
  `b2`, `hetzner`), the descriptor fields, `HostTemplate.render`, `Descriptor.support`,
  `Descriptor.checkOperation`, `Descriptor.checkStyle`, and the public `Blob.S3` URL and request
  builders. Supported requests are rendered and sent to the scripted peer bound to
  `127.0.0.1`; each renderer's `Host` field keeps the descriptor's provider host, and only the
  socket destination changes. No provider, resolver, public network, live clock, or external
  filesystem is contacted.

  Then: each descriptor binds its constructor inputs to the documented host template, signing
  region, SigV4 scope, address-style policy, capability values, and material quirks. Supported
  bucket and object URLs parse to the documented scheme, host, port, and percent-encoded path.
  A capability or style this release does not advertise returns the exact typed `Unsupported`
  refusal naming the provider and operation or style. The object-tagging, multi-object delete,
  `ListMultipartUploads`, `ListObjectVersions`, and retention values, including their typed
  refusals, are checked for every descriptor. Hetzner
  `ListBuckets` and multipart are supported; a downstream `.path` style attempt for the
  supported multipart operation returns the exact `.addressStyle .hetzner .path .unverified`
  refusal without building or sending a request, which the peer's request count confirms. The
  R2 bucket-ACL refusal is asserted separately as a typed gate result.
-/
import Blob.S3
import Blob.Provider
import Http.Wire
import Std.Async

open Blob

namespace ProviderContract

/-! ## Reporting -/

structure Reporter where
  failures : IO.Ref Nat
  total : IO.Ref Nat

namespace Reporter

def new : IO Reporter := do
  pure { failures := ← IO.mkRef 0, total := ← IO.mkRef 0 }

def pass (reporter : Reporter) (label : String) : IO Unit := do
  reporter.total.modify (· + 1)
  IO.println s!"PASS {label}"

def fail (reporter : Reporter) (label detail : String) : IO Unit := do
  reporter.total.modify (· + 1)
  reporter.failures.modify (· + 1)
  IO.println s!"FAIL {label}: {detail}"

def check (reporter : Reporter) (label : String) (condition : Bool)
    (detail : String) : IO Unit :=
  if condition then reporter.pass label
  else reporter.fail label detail

def checkEq {α : Type} [BEq α] [Repr α] (reporter : Reporter) (label : String)
    (expected actual : α) : IO Unit :=
  if expected == actual then reporter.pass label
  else reporter.fail label s!"expected {repr expected}, got {repr actual}"

end Reporter

/-! ## The documented provider values -/

open Blob.Provider

/-- One provider's documented values. These are the expectations the descriptor must report; a
host input, region, style support, capability, or quirk that differs is the failure under test. -/
structure ProviderSpec where
  label : String
  provider : Provider
  host : String
  hostInput : Option String
  region : String
  regionPolicy : RegionPolicy
  stylePath : Support
  styleVirtual : Support
  defaultStyle : Option AddressStyle
  capabilities : Capabilities
  quirks : Quirks

private def awsSpec : ProviderSpec :=
  { label := "aws"
    provider := .aws
    host := "s3.us-west-2.amazonaws.com"
    hostInput := some "us-west-2"
    region := "us-west-2"
    regionPolicy := .callerSupplied
    stylePath := .supported
    styleVirtual := .supported
    defaultStyle := none
    capabilities :=
      { listBuckets := .supported
        createBucket := .supported
        multipartUpload := .supported
        uploadPartCopy := .supported
        listMultipartUploads := .supported
        listObjectVersions := .supported
        presignGet := .supported
        presignPut := .supported
        bucketAcl := .supported
        objectAcl := .supported
        objectTagging := .supported
        multiObjectDelete := .unverified
        retention := .supported }
    quirks :=
      { presignMaxLifetimeSeconds := some 604800
        dottedBucketVirtualHostTlsRisk := true
        aclDependsOnBucketOwnership := true } }

private def gcsSpec : ProviderSpec :=
  { label := "gcsXml"
    provider := .gcsXml
    host := "storage.googleapis.com"
    hostInput := none
    region := "europe-west1"
    regionPolicy := .callerSupplied
    stylePath := .supported
    styleVirtual := .supported
    defaultStyle := none
    capabilities :=
      { listBuckets := .limited
        createBucket := .supported
        multipartUpload := .supported
        uploadPartCopy := .unsupported
        listMultipartUploads := .supported
        listObjectVersions := .supported
        presignGet := .supported
        presignPut := .supported
        bucketAcl := .supported
        objectAcl := .supported
        objectTagging := .unsupported
        multiObjectDelete := .unverified
        retention := .unverified }
    quirks :=
      { listBucketsMaxResults := some 1000
        domainNamedBucketVirtualHostUnsupported := true
        nativeJsonApiSeparateEndpointProtocolAuth := true } }

private def r2Spec : ProviderSpec :=
  { label := "r2"
    provider := .r2
    host := "acct-123.r2.cloudflarestorage.com"
    hostInput := some "acct-123"
    region := "auto"
    regionPolicy := .default "auto" #["", "us-east-1"]
    stylePath := .supported
    styleVirtual := .supported
    defaultStyle := some .virtualHosted
    capabilities :=
      { listBuckets := .supported
        createBucket := .supported
        multipartUpload := .supported
        uploadPartCopy := .supported
        listMultipartUploads := .supported
        listObjectVersions := .unsupported
        presignGet := .supported
        presignPut := .supported
        bucketAcl := .unsupported
        objectAcl := .unsupported
        objectTagging := .unsupported
        multiObjectDelete := .supported
        retention := .unsupported }
    quirks :=
      { listBucketsDiffersFromRestBearerRoute := true
        reusedMultipartPartReplaces := true
        formPostUploadUnsupported := true } }

private def b2Spec : ProviderSpec :=
  { label := "b2"
    provider := .b2
    host := "s3.us-west-004.backblazeb2.com"
    hostInput := some "us-west-004"
    region := "us-west-004"
    regionPolicy := .callerSupplied
    stylePath := .supported
    styleVirtual := .supported
    defaultStyle := none
    capabilities :=
      { listBuckets := .supported
        createBucket := .supported
        multipartUpload := .supported
        uploadPartCopy := .supported
        listMultipartUploads := .supported
        listObjectVersions := .supported
        presignGet := .supported
        presignPut := .supported
        bucketAcl := .limited
        objectAcl := .unsupported
        objectTagging := .unsupported
        multiObjectDelete := .supported
        retention := .limited }
    quirks :=
      { listBucketsRestrictedKeyPermission := some "listAllBucketNames"
        formPostUploadUnsupported := true
        bucketAclValues := #["private", "public-read"]
        objectAclNotIndependent := true
        scopeRegionMatchesEndpointInferred := true } }

private def hetznerSpec : ProviderSpec :=
  { label := "hetzner"
    provider := .hetzner
    host := "fsn1.your-objectstorage.com"
    hostInput := some "fsn1"
    region := "fsn1"
    regionPolicy := .callerSupplied
    stylePath := .unverified
    styleVirtual := .supported
    defaultStyle := some .virtualHosted
    capabilities :=
      { listBuckets := .supported
        createBucket := .supported
        multipartUpload := .supported
        uploadPartCopy := .unverified
        listMultipartUploads := .unverified
        listObjectVersions := .supported
        presignGet := .unverified
        presignPut := .unverified
        bucketAcl := .unverified
        objectAcl := .unverified
        objectTagging := .unverified
        multiObjectDelete := .unverified
        retention := .limited }
    quirks :=
      { multipartLimitsApply := true
        bucketCreationAclValues := #["private", "public-read"] } }

private def allSpecs : Array ProviderSpec :=
  #[awsSpec, gcsSpec, r2Spec, b2Spec, hetznerSpec]

private def allStyles : Array AddressStyle := #[.path, .virtualHosted]

private def allOperations : Array Operation :=
  #[.listBuckets, .createBucket, .multipartUpload, .uploadPartCopy, .listMultipartUploads,
    .listObjectVersions, .presignGet, .presignPut, .bucketAcl, .objectAcl, .objectTagging,
    .multiObjectDelete]

private def styleLabel : AddressStyle → String
  | .path => "path"
  | .virtualHosted => "virtualHosted"

private def expectedPathStyle : AddressStyle → Bool
  | .path => true
  | .virtualHosted => false

private def capabilityOf (capabilities : Capabilities) (operation : Operation) : Support :=
  match operation with
  | .listBuckets => capabilities.listBuckets
  | .createBucket => capabilities.createBucket
  | .multipartUpload => capabilities.multipartUpload
  | .uploadPartCopy => capabilities.uploadPartCopy
  | .listMultipartUploads => capabilities.listMultipartUploads
  | .listObjectVersions => capabilities.listObjectVersions
  | .presignGet => capabilities.presignGet
  | .presignPut => capabilities.presignPut
  | .bucketAcl => capabilities.bucketAcl
  | .objectAcl => capabilities.objectAcl
  | .objectTagging => capabilities.objectTagging
  | .multiObjectDelete => capabilities.multiObjectDelete

private def styleSupport (spec : ProviderSpec) (style : AddressStyle) : Support :=
  if style == .path then spec.stylePath else spec.styleVirtual

private def stylesOf (spec : ProviderSpec) : StylePolicy :=
  { path := spec.stylePath
    virtualHosted := spec.styleVirtual
    default := spec.defaultStyle }

/-- The value `checkOperation` must return for one expected capability. Derived from the
documented support value, not from the descriptor under test. -/
private def operationExpectation (provider : Provider) (operation : Operation)
    (support : Support) : Except Unsupported Unit :=
  match support with
  | .supported => .ok ()
  | .limited => .ok ()
  | .unsupported => .error (.operation provider operation .notImplemented)
  | .unverified => .error (.operation provider operation .unverified)

/-- The value `checkStyle` must return for one expected style support. -/
private def styleExpectation (provider : Provider) (style : AddressStyle)
    (support : Support) : Except Unsupported Unit :=
  match support with
  | .supported => .ok ()
  | .limited => .ok ()
  | .unsupported => .error (.addressStyle provider style .notImplemented)
  | .unverified => .error (.addressStyle provider style .unverified)

/-- Compare one acceptance result with its expected result, keeping the typed refusal visible. -/
private def checkAcceptance (reporter : Reporter) (label : String)
    (expected actual : Except Unsupported Unit) : IO Unit :=
  match expected, actual with
  | .ok (), .ok () => reporter.pass label
  | .error expectedRefusal, .error actualRefusal =>
      reporter.checkEq label expectedRefusal actualRefusal
  | .ok (), .error actualRefusal =>
      reporter.fail label s!"expected success, got refusal {repr actualRefusal}"
  | .error expectedRefusal, .ok () =>
      reporter.fail label s!"expected refusal {repr expectedRefusal}, got success"

/-! ## Descriptor fields -/

private def checkDescriptor (reporter : Reporter) (spec : ProviderSpec)
    (style : AddressStyle) (descriptor : Descriptor) : IO Unit := do
  let label := s!"provider {spec.label} {styleLabel style}"
  reporter.checkEq s!"{label}: provider" spec.provider descriptor.provider
  reporter.checkEq s!"{label}: hostInput" spec.hostInput descriptor.hostInput
  reporter.checkEq s!"{label}: host template renders the host input"
    spec.host (descriptor.hostTemplate.render (descriptor.hostInput.getD ""))
  reporter.checkEq s!"{label}: endpoint.host" spec.host descriptor.endpoint.host
  reporter.checkEq s!"{label}: endpoint.region" spec.region descriptor.endpoint.region
  reporter.checkEq s!"{label}: regionPolicy" spec.regionPolicy descriptor.regionPolicy
  reporter.checkEq s!"{label}: endpoint.scheme" "https" descriptor.endpoint.scheme
  reporter.checkEq s!"{label}: endpoint.port" none descriptor.endpoint.port
  reporter.checkEq s!"{label}: endpoint.service" "s3" descriptor.endpoint.service
  reporter.checkEq s!"{label}: endpoint style binding"
    (expectedPathStyle style) descriptor.endpoint.pathStyle
  reporter.checkEq s!"{label}: auth" (Auth.sigV4 "AWS4-HMAC-SHA256" "s3") descriptor.auth
  reporter.checkEq s!"{label}: style policy" (stylesOf spec) descriptor.styles
  reporter.checkEq s!"{label}: capabilities" spec.capabilities descriptor.capabilities

private def checkCapabilityFields (reporter : Reporter) (label : String)
    (expected actual : Capabilities) : IO Unit := do
  reporter.checkEq s!"{label}: listBuckets capability"
    expected.listBuckets actual.listBuckets
  reporter.checkEq s!"{label}: createBucket capability"
    expected.createBucket actual.createBucket
  reporter.checkEq s!"{label}: multipartUpload capability"
    expected.multipartUpload actual.multipartUpload
  reporter.checkEq s!"{label}: listMultipartUploads capability"
    expected.listMultipartUploads actual.listMultipartUploads
  reporter.checkEq s!"{label}: listObjectVersions capability"
    expected.listObjectVersions actual.listObjectVersions
  reporter.checkEq s!"{label}: presignGet capability"
    expected.presignGet actual.presignGet
  reporter.checkEq s!"{label}: presignPut capability"
    expected.presignPut actual.presignPut
  reporter.checkEq s!"{label}: bucketAcl capability"
    expected.bucketAcl actual.bucketAcl
  reporter.checkEq s!"{label}: objectAcl capability"
    expected.objectAcl actual.objectAcl
  reporter.checkEq s!"{label}: objectTagging capability"
    expected.objectTagging actual.objectTagging
  reporter.checkEq s!"{label}: multiObjectDelete capability"
    expected.multiObjectDelete actual.multiObjectDelete
  reporter.checkEq s!"{label}: retention feature"
    expected.retention actual.retention

private def checkQuirkFields (reporter : Reporter) (label : String)
    (expected actual : Quirks) : IO Unit := do
  reporter.checkEq s!"{label}: listBucketsMaxResults"
    expected.listBucketsMaxResults actual.listBucketsMaxResults
  reporter.checkEq s!"{label}: listBucketsRestrictedKeyPermission"
    expected.listBucketsRestrictedKeyPermission actual.listBucketsRestrictedKeyPermission
  reporter.checkEq s!"{label}: listBucketsDiffersFromRestBearerRoute"
    expected.listBucketsDiffersFromRestBearerRoute actual.listBucketsDiffersFromRestBearerRoute
  reporter.checkEq s!"{label}: presignMaxLifetimeSeconds"
    expected.presignMaxLifetimeSeconds actual.presignMaxLifetimeSeconds
  reporter.checkEq s!"{label}: reusedMultipartPartReplaces"
    expected.reusedMultipartPartReplaces actual.reusedMultipartPartReplaces
  reporter.checkEq s!"{label}: multipartLimitsApply"
    expected.multipartLimitsApply actual.multipartLimitsApply
  reporter.checkEq s!"{label}: formPostUploadUnsupported"
    expected.formPostUploadUnsupported actual.formPostUploadUnsupported
  reporter.checkEq s!"{label}: bucketAclValues"
    expected.bucketAclValues actual.bucketAclValues
  reporter.checkEq s!"{label}: objectAclNotIndependent"
    expected.objectAclNotIndependent actual.objectAclNotIndependent
  reporter.checkEq s!"{label}: bucketCreationAclValues"
    expected.bucketCreationAclValues actual.bucketCreationAclValues
  reporter.checkEq s!"{label}: dottedBucketVirtualHostTlsRisk"
    expected.dottedBucketVirtualHostTlsRisk actual.dottedBucketVirtualHostTlsRisk
  reporter.checkEq s!"{label}: domainNamedBucketVirtualHostUnsupported"
    expected.domainNamedBucketVirtualHostUnsupported
    actual.domainNamedBucketVirtualHostUnsupported
  reporter.checkEq s!"{label}: nativeJsonApiSeparateEndpointProtocolAuth"
    expected.nativeJsonApiSeparateEndpointProtocolAuth
    actual.nativeJsonApiSeparateEndpointProtocolAuth
  reporter.checkEq s!"{label}: aclDependsOnBucketOwnership"
    expected.aclDependsOnBucketOwnership actual.aclDependsOnBucketOwnership
  reporter.checkEq s!"{label}: scopeRegionMatchesEndpointInferred"
    expected.scopeRegionMatchesEndpointInferred actual.scopeRegionMatchesEndpointInferred

private def checkQuirks (reporter : Reporter) (spec : ProviderSpec)
    (descriptor : Descriptor) : IO Unit := do
  let label := s!"provider {spec.label}"
  checkQuirkFields reporter label spec.quirks descriptor.quirks
  reporter.checkEq s!"{label}: quirk record" spec.quirks descriptor.quirks

/-! ## Styles and operations -/

private def checkStyles (reporter : Reporter) (spec : ProviderSpec)
    (descriptor : Descriptor) : IO Unit := do
  for style in allStyles do
    let label := s!"provider {spec.label} {styleLabel style} style"
    let support := styleSupport spec style
    reporter.checkEq s!"{label}: support" support (descriptor.styles.support style)
    checkAcceptance reporter s!"{label}: checkStyle result"
      (styleExpectation spec.provider style support) (descriptor.checkStyle style)

private def checkOperations (reporter : Reporter) (spec : ProviderSpec)
    (descriptor : Descriptor) : IO Unit := do
  for operation in allOperations do
    let label := s!"provider {spec.label} operation {repr operation}"
    let support := capabilityOf spec.capabilities operation
    reporter.checkEq s!"{label}: support" support (descriptor.support operation)
    checkAcceptance reporter s!"{label}: checkOperation result"
      (operationExpectation spec.provider operation support)
      (descriptor.checkOperation operation)

/-! ## URL construction -/

private def bucketName : String := "sample-bucket"

private def objectKey : String := "photos/one file.txt"

private def encodedObjectKey : String := "photos/one%20file.txt"

private def checkBucketUrl (reporter : Reporter) (label : String)
    (endpoint : S3.Endpoint) (style : AddressStyle) : IO Unit := do
  let url := S3.bucketUrl endpoint bucketName
  let expectedHost :=
    if style == .path then endpoint.host else bucketName ++ "." ++ endpoint.host
  let expectedPath := if style == .path then "/" ++ bucketName else "/"
  reporter.checkEq s!"{label}: bucketUrl scheme" "https" url.scheme
  reporter.checkEq s!"{label}: bucketUrl host" expectedHost url.host
  reporter.checkEq s!"{label}: bucketUrl port" none url.port
  reporter.checkEq s!"{label}: bucketUrl path" expectedPath url.path

private def checkObjectUrl (reporter : Reporter) (label : String)
    (endpoint : S3.Endpoint) (style : AddressStyle) : IO Unit := do
  let url := S3.objectUrl endpoint { bucket := bucketName, key := objectKey }
  let expectedHost :=
    if style == .path then endpoint.host else bucketName ++ "." ++ endpoint.host
  let expectedPath :=
    if style == .path then "/" ++ bucketName ++ "/" ++ encodedObjectKey
    else "/" ++ encodedObjectKey
  reporter.checkEq s!"{label}: objectUrl scheme" "https" url.scheme
  reporter.checkEq s!"{label}: objectUrl host" expectedHost url.host
  reporter.checkEq s!"{label}: objectUrl port" none url.port
  reporter.checkEq s!"{label}: objectUrl path" expectedPath url.path

private def checkBuiltRequest (reporter : Reporter) (label : String)
    (result : Except String Http.Request) (expectedMethod : Http.Method)
    (expectedHost : String) (expectedPort : Option Nat) (expectedPath : String)
    (expectedQuery : Http.Query) : IO Unit :=
  match result with
  | .error detail => reporter.fail label detail
  | .ok request => do
      reporter.checkEq s!"{label}: method" expectedMethod request.method
      reporter.checkEq s!"{label}: scheme" "https" request.url.scheme
      reporter.checkEq s!"{label}: host" expectedHost request.url.host
      reporter.checkEq s!"{label}: port" expectedPort request.url.port
      reporter.checkEq s!"{label}: path" expectedPath request.url.path
      reporter.checkEq s!"{label}: query" expectedQuery request.url.query

private def checkRequests (reporter : Reporter) (spec : ProviderSpec)
    (style : AddressStyle) (descriptor : Descriptor) : IO Unit := do
  let label := s!"provider {spec.label} {styleLabel style}"
  let endpoint := descriptor.endpoint
  let expectedHost :=
    if style == .path then endpoint.host else bucketName ++ "." ++ endpoint.host
  let bucketPath := if style == .path then "/" ++ bucketName else "/"
  let objectPath :=
    if style == .path then "/" ++ bucketName ++ "/" ++ encodedObjectKey
    else "/" ++ encodedObjectKey
  checkBucketUrl reporter label endpoint style
  checkObjectUrl reporter label endpoint style
  match S3.listBuckets endpoint with
  | .error detail => reporter.fail s!"{label}: listBuckets request" detail
  | .ok request => do
      reporter.checkEq s!"{label}: listBuckets method" .get request.method
      reporter.checkEq s!"{label}: listBuckets scheme" "https" request.url.scheme
      reporter.checkEq s!"{label}: listBuckets host" endpoint.host request.url.host
      reporter.checkEq s!"{label}: listBuckets port" none request.url.port
      reporter.checkEq s!"{label}: listBuckets path" "/" request.url.path
      reporter.checkEq s!"{label}: listBuckets query" .empty request.url.query
  checkBuiltRequest reporter s!"{label}: getObject"
    (S3.getObject endpoint { bucket := bucketName, key := objectKey })
    .get expectedHost endpoint.port objectPath .empty
  checkBuiltRequest reporter s!"{label}: listObjectsV2"
    (S3.listObjectsV2 endpoint bucketName { keyPrefix := some "photos/" })
    .get expectedHost endpoint.port bucketPath
    (.params #[("list-type", "2"), ("prefix", "photos/")])
  checkBuiltRequest reporter s!"{label}: createMultipartUpload"
    (S3.createMultipartUpload endpoint { bucket := bucketName, key := objectKey })
    .post expectedHost endpoint.port objectPath (.params #[("uploads", "")])

/-! ## Construction -/

private def constructFor (spec : ProviderSpec) (style : AddressStyle) :
    Except Unsupported Descriptor :=
  match spec.provider with
  | .aws => Provider.aws "us-west-2" style
  | .gcsXml => Provider.gcsXml "europe-west1" style
  | .r2 => Provider.r2 "acct-123" style
  | .b2 => Provider.b2 "us-west-004" style
  | .hetzner => Provider.hetzner "fsn1" style

private def expectDescriptor (reporter : Reporter) (label : String)
    (result : Except Unsupported Descriptor) : IO (Option Descriptor) :=
  match result with
  | .ok descriptor => pure (some descriptor)
  | .error refusal => do
      reporter.fail label s!"the constructor refused: {repr refusal}"
      pure none

/-! ## The scripted loopback peer -/

structure Peer where
  port : Nat
  child : IO.Process.Child { stdin := .null, stdout := .piped, stderr := .inherit }

private def readLineFrom (handle : IO.FS.Handle) (limit : Nat) : IO String := do
  let mut bytes : Array UInt8 := #[]
  let mut go := true
  while go && bytes.size < limit do
    let chunk ← handle.read 1
    if chunk.size == 0 then
      go := false
    else if chunk.get! 0 == 10 then
      go := false
    else
      bytes := bytes.push (chunk.get! 0)
  pure (String.fromUTF8? (ByteArray.mk bytes) |>.getD "")

private def stopPeer (peer : Peer) : IO Unit := do
  match ← peer.child.tryWait with
  | some status =>
      if status != 0 then
        throw (IO.userError s!"the peer had already exited with status {status}")
  | none => do
      let killed ←
        try
          peer.child.kill
          pure none
        catch error => pure (some error)
      match killed with
      | none => do
          let status ← peer.child.wait
          if status != 0 && status != 137 then
            throw (IO.userError s!"the peer exited with status {status} during cleanup")
      | some killError => do
          match ← peer.child.tryWait with
          | some status =>
              if status != 0 then
                throw (IO.userError s!"the peer kill failed: {killError}")
          | none => throw killError

private def startPeer (executable : String) : IO Peer := do
  let child : IO.Process.Child { stdin := .null, stdout := .piped, stderr := .inherit } ←
    IO.Process.spawn {
      cmd := executable
      args := #[]
      stdin := .null
      stdout := .piped
      stderr := .inherit }
  let line ← readLineFrom child.stdout 128
  let text := line.trimAscii.toString
  let port? : Option Nat :=
    if text.startsWith "PORT " then (text.drop 5).toString.toNat? else none
  match port? with
  | some port => pure { port, child }
  | none => do
      let startError := s!"the peer printed {reprStr text} instead of a port line"
      let killed ←
        try
          child.kill
          pure none
        catch error => pure (some error)
      match killed with
      | none => do
          let _ ← child.wait
          throw (IO.userError startError)
      | some killError => do
          match ← child.tryWait with
          | some _ =>
              throw (IO.userError s!"{startError}; its cleanup failed: {killError}")
          | none =>
              throw (IO.userError
                s!"{startError}; it is still running and could not be killed: {killError}")

private def withPeer (reporter : Reporter) (executable : String)
    (body : Peer → IO Unit) : IO Unit := do
  try
    let peer ← startPeer executable
    let outcome ←
      try
        body peer
        pure none
      catch error => pure (some error)
    let stopped ←
      try
        stopPeer peer
        pure none
      catch error => pure (some error)
    match stopped with
    | none => pure ()
    | some error => reporter.fail "peer stops" (toString error)
    match outcome with
    | none => pure ()
    | some error => reporter.fail "peer exchange" (toString error)
  catch error => reporter.fail "peer starts" (toString error)

/-! ## A raw loopback exchange -/

private partial def recvAll (socket : Std.Async.TCP.Socket.Client)
    (received : ByteArray) : IO ByteArray := do
  match ← Std.Async.Async.block (Std.Async.TCP.Socket.Client.recv? socket 65536) with
  | some bytes => recvAll socket (received ++ bytes)
  | none => pure received

/-- Send one already-rendered request head to the peer's loopback address and read the fixed
response. The head keeps the descriptor-derived `Host` and request target; only the socket
destination is the loopback address. -/
private def dial (port : Nat) (bytes : ByteArray) : IO String := do
  let socket ← Std.Async.TCP.Socket.Client.mk
  let address : Std.Net.SocketAddress :=
    .v4 { addr := Std.Net.IPv4Addr.ofParts 127 0 0 1, port := UInt16.ofNat port }
  Std.Async.Async.block (Std.Async.TCP.Socket.Client.connect socket address)
  Std.Async.Async.block (Std.Async.TCP.Socket.Client.sendAll socket #[bytes])
  let response ← recvAll socket .empty
  pure (String.fromUTF8? response |>.getD "")

private def statusLineOk (response : String) : Bool :=
  match response.splitOn "\r\n" with
  | line :: _ => line.startsWith "HTTP/1.1 200"
  | [] => false

private def responseBody (response : String) : String :=
  match response.splitOn "\r\n\r\n" with
  | _ :: rest => String.intercalate "\r\n\r\n" rest
  | [] => ""

private def bodyValue (body : String) (key : String) : Option String :=
  body.splitOn "\n" |>.findSome? fun line =>
    if line.startsWith (key ++ " ") then some (line.drop (key.length + 1)).toString
    else none

private structure Capture where
  method : String
  target : String
  host : String
  count : Nat
  deriving Repr

private def parseCapture (body : String) : Option Capture := do
  let method ← bodyValue body "METHOD"
  let target ← bodyValue body "TARGET"
  let host ← bodyValue body "HOST"
  let countText ← bodyValue body "COUNT"
  let count ← countText.trimAscii.toString.toNat?
  pure { method, target, host, count }

/-- Send one request and compare the peer's captured method, target, and Host with explicitly
given values. The provider cases pass the documented literals; the loopback control passes the
request's own fields. -/
private def sendRequestAs (reporter : Reporter) (label : String) (port : Nat)
    (request : Http.Request) (expectedMethod : Http.Method)
    (expectedHost expectedTarget : String) : IO (Option Nat) := do
  match Http.Wire.renderRequestHead request .closing with
  | .error error => do
      reporter.fail label s!"the request head did not render: {repr error}"
      pure none
  | .ok head => do
      let response ← dial port head
      if !statusLineOk response then
        reporter.fail label s!"the peer answered {reprStr response}"
        pure none
      else
        match parseCapture (responseBody response) with
        | none =>
            reporter.fail label s!"the peer's capture did not parse: {reprStr (responseBody response)}"
            pure none
        | some capture => do
            reporter.checkEq s!"{label}: method" expectedMethod.toString capture.method
            reporter.checkEq s!"{label}: target" expectedTarget capture.target
            reporter.checkEq s!"{label}: host" expectedHost capture.host
            pure (some capture.count)

private def sendRequest (reporter : Reporter) (label : String) (port : Nat)
    (request : Http.Request) : IO (Option Nat) :=
  sendRequestAs reporter label port request request.method request.url.host
    (request.url.path ++ request.url.query.render)

/-- The control exchange's own request: a loopback `GET` whose response carries the peer's data
request count. It is not a provider request and is asserted only for its count. -/
private def controlRequest (port : Nat) (path : String) : Http.Request :=
  { method := .get
    url := { scheme := "http", host := "127.0.0.1", port := some port, path } }

private def queryCount (reporter : Reporter) (label : String) (port : Nat) :
    IO (Option Nat) := do
  match Http.Wire.renderRequestHead (controlRequest port "/__status") .closing with
  | .error error => do
      reporter.fail label s!"the control head did not render: {repr error}"
      pure none
  | .ok head => do
      let response ← dial port head
      if !statusLineOk response then
        reporter.fail label s!"the peer answered {reprStr response}"
        pure none
      else do
        let count? := bodyValue (responseBody response) "COUNT"
        pure (count?.bind fun text => text.trimAscii.toString.toNat?)

private def quitPeer (port : Nat) : IO Unit := do
  match Http.Wire.renderRequestHead (controlRequest port "/__quit") .closing with
  | .error _ => pure ()
  | .ok head => do
      let _ ← dial port head
      pure ()

private def checkRefusal (reporter : Reporter) (label : String)
    (descriptor : Descriptor) (operation : Operation)
    (expected : Unsupported) : IO Unit :=
  match descriptor.checkOperation operation with
  | .error actual => reporter.checkEq label expected actual
  | .ok () => reporter.fail label s!"expected refusal {repr expected}, got success"

/-- The downstream consumer branch: ask the descriptor whether this operation may be issued and
dispatch a built request only when the gate returns success. The positive control and the refused
case run through this same branch, so the peer count distinguishes a gate that refuses from a
branch that never dispatches. -/
private def dispatchIfSupported (reporter : Reporter) (label : String) (port : Nat)
    (descriptor : Descriptor) (operation : Operation)
    (requestOf : S3.Endpoint → Except String Http.Request)
    (expected : Option (Http.Method × String × String) := none) :
    IO (Except Unsupported Unit) :=
  match descriptor.checkOperation operation with
  | .error refusal => pure (.error refusal)
  | .ok () =>
      match requestOf descriptor.endpoint with
      | .error detail => do
          reporter.fail label detail
          pure (.ok ())
      | .ok request => do
          let (method, host, target) :=
            match expected with
            | some values => values
            | none =>
                (request.method, request.url.host,
                 request.url.path ++ request.url.query.render)
          let _ ← sendRequestAs reporter label port request method host target
          pure (.ok ())

/-- The optional-style constructors must resolve to virtual-hosted addressing when a caller
relies on the documented default. R2 and Hetzner document virtual-hosted as their default, so
this calls both constructors without a style argument and binds the resulting endpoint. -/
private def checkOptionalStyleDefaults (reporter : Reporter) : IO Unit := do
  match Provider.r2 "acct-123" with
  | .error refusal =>
      reporter.fail "provider r2 default style constructs" (reprStr refusal)
  | .ok descriptor => do
      reporter.checkEq "provider r2 default style: provider"
        r2Spec.provider descriptor.provider
      reporter.checkEq "provider r2 default style: host"
        "acct-123.r2.cloudflarestorage.com" descriptor.endpoint.host
      reporter.checkEq "provider r2 default style: region"
        "auto" descriptor.endpoint.region
      reporter.checkEq "provider r2 default style: pathStyle"
        false descriptor.endpoint.pathStyle
      reporter.checkEq "provider r2 default style: styles.default"
        (some .virtualHosted) descriptor.styles.default
  match Provider.hetzner "fsn1" with
  | .error refusal =>
      reporter.fail "provider hetzner default style constructs" (reprStr refusal)
  | .ok descriptor => do
      reporter.checkEq "provider hetzner default style: provider"
        hetznerSpec.provider descriptor.provider
      reporter.checkEq "provider hetzner default style: host"
        "fsn1.your-objectstorage.com" descriptor.endpoint.host
      reporter.checkEq "provider hetzner default style: region"
        "fsn1" descriptor.endpoint.region
      reporter.checkEq "provider hetzner default style: pathStyle"
        false descriptor.endpoint.pathStyle
      reporter.checkEq "provider hetzner default style: styles.default"
        (some .virtualHosted) descriptor.styles.default

/-- One provider's gated multipart exchange through the loopback peer. `host` and `target` are
the documented values for the selected addressing style, so the peer's capture is compared with
those literals directly. -/
private structure NetworkMultipartCase where
  spec : ProviderSpec
  style : AddressStyle
  host : String
  target : String

private def multipartNetworkCases : Array NetworkMultipartCase :=
  #[ { spec := awsSpec
       style := .path
       host := "s3.us-west-2.amazonaws.com"
       target := "/sample-bucket/photos/one%20file.txt?uploads=" },
     { spec := gcsSpec
       style := .path
       host := "storage.googleapis.com"
       target := "/sample-bucket/photos/one%20file.txt?uploads=" },
     { spec := r2Spec
       style := .virtualHosted
       host := "sample-bucket.acct-123.r2.cloudflarestorage.com"
       target := "/photos/one%20file.txt?uploads=" },
     { spec := b2Spec
       style := .path
       host := "s3.us-west-004.backblazeb2.com"
       target := "/sample-bucket/photos/one%20file.txt?uploads=" },
     { spec := hetznerSpec
       style := .virtualHosted
       host := "sample-bucket.fsn1.your-objectstorage.com"
       target := "/photos/one%20file.txt?uploads=" } ]

private def checkNetwork (reporter : Reporter) (executable : String) : IO Unit :=
  withPeer reporter executable fun peer => do
    let aws ←
      match constructFor awsSpec .path with
      | .error refusal => do
          reporter.fail "network: aws path descriptor" (reprStr refusal)
          pure none
      | .ok descriptor => pure (some descriptor)
    match aws with
    | none => pure ()
    | some descriptor => do
        let positive ←
          dispatchIfSupported reporter "network positive control" peer.port
            descriptor .listBuckets S3.listBuckets
        match positive with
        | .error refusal =>
            reporter.fail "network: AWS ListBuckets gate refused" (reprStr refusal)
        | .ok () => pure ()
        let before ← queryCount reporter "network count before refusals" peer.port
        reporter.checkEq "network: the positive control reaches the peer"
          (some 1) before
        let r2 ←
          match constructFor r2Spec .virtualHosted with
          | .error refusal => do
              reporter.fail "network: r2 descriptor" (reprStr refusal)
              pure none
          | .ok value => pure (some value)
        match r2 with
        | none => pure ()
        | some r2Descriptor =>
            checkRefusal reporter "network: R2 bucket ACL is not implemented"
              r2Descriptor .bucketAcl
              (.operation .r2 .bucketAcl .notImplemented)
            checkRefusal reporter "network: R2 version listing is not implemented"
              r2Descriptor .listObjectVersions
              (.operation .r2 .listObjectVersions .notImplemented)
        let hetzner ←
          match constructFor hetznerSpec .virtualHosted with
          | .error refusal => do
              reporter.fail "network: hetzner descriptor" (reprStr refusal)
              pure none
          | .ok value => pure (some value)
        match hetzner with
        | none => pure ()
        | some hetznerDescriptor => do
            reporter.checkEq "network: Hetzner descriptor is virtual-hosted"
              false hetznerDescriptor.endpoint.pathStyle
            reporter.checkEq "network: Hetzner ListBuckets capability"
              .supported (hetznerDescriptor.support .listBuckets)
            reporter.checkEq "network: Hetzner multipart capability"
              .supported (hetznerDescriptor.support .multipartUpload)
            checkAcceptance reporter "network: Hetzner ListBuckets gate"
              (.ok ()) (hetznerDescriptor.checkOperation .listBuckets)
            checkAcceptance reporter "network: Hetzner multipart gate"
              (.ok ()) (hetznerDescriptor.checkOperation .multipartUpload)
            match hetznerDescriptor.checkStyle .path with
            | .error actual =>
                reporter.checkEq "network: Hetzner path style is unverified"
                  (.addressStyle .hetzner .path .unverified) actual
            | .ok () => do
                let pathEndpoint := { hetznerDescriptor.endpoint with pathStyle := true }
                match S3.createMultipartUpload pathEndpoint
                    { bucket := bucketName, key := objectKey } with
                | .error detail =>
                    reporter.fail "network: Hetzner path style" detail
                | .ok request => do
                    let _ ← sendRequestAs reporter "network: Hetzner path style accepted"
                      peer.port request .post pathEndpoint.host
                      ("/" ++ bucketName ++ "/" ++ encodedObjectKey ++ "?uploads=")
                    reporter.fail "network: Hetzner path style was accepted"
                      "checkStyle returned success instead of the typed unverified refusal"
        let after ← queryCount reporter "network count after refusals" peer.port
        reporter.checkEq "network: the refused Hetzner path style dispatches no request"
          (some 1) after
        for c in multipartNetworkCases do
          let label := s!"provider {c.spec.label} network multipart"
          match constructFor c.spec c.style with
          | .error refusal =>
              reporter.fail s!"{label} descriptor" (reprStr refusal)
          | .ok descriptor => do
              reporter.checkEq s!"{label}: selected style"
                (expectedPathStyle c.style) descriptor.endpoint.pathStyle
              let outcome ←
                dispatchIfSupported reporter label peer.port descriptor .multipartUpload
                  (fun endpoint =>
                    S3.createMultipartUpload endpoint
                      { bucket := bucketName, key := objectKey })
                  (some (.post, c.host, c.target))
              match outcome with
              | .error refusal =>
                  reporter.fail s!"{label} gate refused" (reprStr refusal)
              | .ok () => pure ()
        let multipartCount ← queryCount reporter "network count after multipart" peer.port
        reporter.checkEq "network: every provider multipart request reaches the peer"
          (some 6) multipartCount
        quitPeer peer.port

/-! ## Entry point -/

def run (args : List String) : IO UInt32 := do
  let executable ←
    match args.head? with
    | some path => pure path
    | none => throw (IO.userError
        "usage: blob-provider-check <path to the compiled tests/provider peer>")
  let reporter ← Reporter.new
  for spec in allSpecs do
    let mut canonical : Option Descriptor := none
    let constructible := allStyles.filter fun style =>
      let support := styleSupport spec style
      support == .supported || support == .limited
    for style in constructible do
      let constructed ←
        expectDescriptor reporter
          s!"provider {spec.label} {styleLabel style} constructs"
          (constructFor spec style)
      match constructed with
      | none => pure ()
      | some descriptor => do
          checkDescriptor reporter spec style descriptor
          checkCapabilityFields reporter
            s!"provider {spec.label} {styleLabel style}"
            spec.capabilities descriptor.capabilities
          checkStyles reporter spec descriptor
          checkOperations reporter spec descriptor
          checkRequests reporter spec style descriptor
          if style == .virtualHosted then canonical := some descriptor
    match canonical with
    | none => reporter.fail s!"provider {spec.label} quirks" "no descriptor was constructed"
    | some descriptor => checkQuirks reporter spec descriptor
  checkOptionalStyleDefaults reporter
  checkNetwork reporter executable
  let failures ← reporter.failures.get
  let total ← reporter.total.get
  if failures == 0 then
    IO.println s!"{total} checks passed"
    pure 0
  else do
    IO.println s!"{failures} of {total} checks failed"
    pure 1

end ProviderContract

def main (args : List String) : IO UInt32 :=
  ProviderContract.run args
