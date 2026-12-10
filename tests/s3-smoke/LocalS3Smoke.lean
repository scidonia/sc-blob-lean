/-
  A manual end-to-end smoke for the `Blob` client against a real local S3-compatible server.

  `run.sh` starts the service on `127.0.0.1`, creates a temporary volume, and supplies explicit
  non-production credentials and the instant the run observes. This program names no server of its
  own: it is given the loopback port and the epoch second, builds one signing client over the
  `Std.Async` adapter, and drives the operations the smoke covers:

  * create the bucket when it is absent, and list the buckets the credential can see;
  * put, get, head, list, and delete one object, comparing the returned bytes and metadata;
  * create a multipart upload of two parts, complete it, and read the concatenated object;
  * issue a presigned GET and a presigned PUT and verify the served bytes and content type;
  * present a presigned GET whose lifetime has elapsed and require an expiry refusal;
  * run one conditional-write sequence on a fresh key through the test-only AWS descriptor
    retargeted to loopback, and report whether the service enforced the sequence or refused a
    conditional call as unimplemented.

  The conditional-write record is evidence about this loopback service only. The descriptor is
  the AWS S3 profile addressed path-style, with its endpoint moved and nothing else: it is not
  an AWS live result and not a compatibility claim about another provider.

  Every exchange goes through `Blob.Transport.Std`, the `Blob.Transport` instance over
  `Std.Async`; the request builders and the presigner stay the published pure functions. The
  credentials come only from the caller's `S3_SMOKE_ACCESS_KEY` and `S3_SMOKE_SECRET_KEY`, so no
  ambient AWS configuration is read.

  The program prints one terminal status record per S3 operation it drives: `PASS` with the values
  that operation observed, `FAIL` with the refusal, or `SKIP` naming the failed operation it
  depended on. The process exits nonzero when any record is not `PASS`. A record never carries a
  credential, a signature, or a link.
-/
import Blob.S3
import Blob.S3.Object
import Blob.S3.List
import Blob.S3.Presign
import Blob.S3.Xml
import Blob.Xml
import Blob.Condition
import Blob.Provider
import BlobTransportStd

open Blob
open Http

namespace BlobS3Smoke

/-- The transport effect: `Std.Async`-backed `IO` with one exchange's configuration. -/
abbrev StdM : Type → Type := Blob.Transport.Std.StdM

/-! ## Failure text

A failure detail names the stage and the refusal; it never renders a credential, a signature, or
a link. -/

/-- A transport failure, without the exchange's URL. -/
def transportText : Blob.TransportError → String
  | .unsupported detail => "unsupported: " ++ detail
  | .failed detail => "failed: " ++ detail
  | .protocol _ => "the HTTP engine refused the exchange"

/-- An object operation's refusal. A service response keeps the provider's code and message. -/
def objectFailureText : Blob.S3.Object.Failure → String
  | .unsupported reason => s!"unsupported {repr reason}"
  | .transport cause => "transport " ++ transportText cause
  | .build detail => "request: " ++ detail
  | .sign detail => "signature: " ++ detail
  | .decode _ => "the service response was not an S3 error document"
  | .service response => s!"service {response.code}: {response.message}"

/-- A listing operation's refusal. -/
def listFailureText : Blob.S3.List.Error → String
  | .request detail => "request: " ++ detail
  | .sign detail => "signature: " ++ detail
  | .transport cause => "transport " ++ transportText cause
  | .response status error => s!"HTTP {status.code} service {error.code}: {error.message}"
  | .responseDecode status _ => s!"HTTP {status.code} without an S3 error document"
  | .xml _ => "the listing response was not a valid ListBucketResult"

/-- A list-buckets response's decode refusal. -/
def xmlFailureText : Blob.S3.Xml.Error → String
  | .xml _ => "the response body was not an acceptable XML document"
  | .unexpectedRoot expected found => s!"expected {expected} but found {found}"
  | .missingField name => s!"the response carried no {name}"
  | .invalidField name value detail => s!"the {name} field value {value} was invalid: {detail}"

/-- A presign request's refusal. No constructor carries credential or link material. -/
def presignFailureText : Blob.S3.Presign.Error → String
  | .expiryOutOfRange seconds => s!"the lifetime {seconds} is outside 1..604800"
  | .timestampOutOfRange epoch => s!"the instant {epoch} is outside the four-digit-year range"
  | .invalidHeader => "a selected header could not be written"
  | .duplicateHeader => "two selected headers named the same field"
  | .hostHeaderNotSelectable => "the host header cannot be selected"

/-- Whether a refusal is the provider's elapsed-lifetime answer to a presigned link. Pinned
RustFS answers an elapsed presign with 403, S3 code `AccessDenied`, and the exact text
`Request has expired`; a generic 403, any other code, or an expiry-like message that is not that
phrase is not evidence of expiry. -/
def expiryEvidence (error : Blob.S3.Error.Response) : Bool :=
  error.code == "AccessDenied" &&
    error.message.trimAscii.toString.toLower == "request has expired"

/-- Stop the run, naming the operation stage that refused. -/
def abort {α : Type} (stage detail : String) : IO α :=
  throw (IO.userError s!"{stage}: {detail}")

/-! ## Reporting

Every record is one line. A check depends on the operations whose values it reads; when one of
them failed, the record is a `SKIP` that names it instead of disappearing. -/

/-- Whether `needle` occurs inside `haystack`. -/
def containsText (haystack needle : String) : Bool :=
  (haystack.splitOn needle).length > 1

/-- A word that would carry a request signature, a signed parameter, or an absolute URL is
replaced whole, so no status record can show one. -/
def scrubWord (word : String) : String :=
  if containsText word "X-Amz-" || containsText word "Signature=" ||
      containsText word "http://" || containsText word "https://" then
    "[redacted]"
  else
    word

/-- Make one record safe to print: no absolute URL, no signature parameter, and neither test
credential. Whitespace runs collapse to one space, keeping a provider message on one line. -/
def scrub (secrets : Array String) (text : String) : String :=
  let words :=
    (text.splitOn "\n").flatMap fun line =>
      (line.splitOn " ").filter fun word => !word.isEmpty
  let cleaned := String.intercalate " " (words.map scrubWord)
  secrets.foldl
    (fun acc secret => if secret.isEmpty then acc else acc.replace secret "[redacted]")
    cleaned

/-- The running report: which checks failed, whether any record is not `PASS`, and how to make a
reason safe to print. -/
structure Reporter where
  failed : IO.Ref (Array String)
  nonPass : IO.Ref Bool
  secrets : Array String

namespace Reporter

def new (secrets : Array String) : IO Reporter := do
  pure { failed := ← IO.mkRef #[], nonPass := ← IO.mkRef false, secrets := secrets }

/-- The first required operation whose check failed. -/
def blocking (reporter : Reporter) (dependencies : Array String) : IO (Option String) := do
  let failed ← reporter.failed.get
  pure (dependencies.findSome? fun dependency =>
    if failed.contains dependency then some dependency else none)

/-- Print one `PASS` record for `name` with the values the action returned. -/
def pass (reporter : Reporter) (name fields : String) : IO Unit := do
  let line := if fields.isEmpty then s!"PASS {name}" else s!"PASS {name} {fields}"
  IO.println (scrub reporter.secrets line)

/-- Record one terminal status line. A check whose required operation failed is a `SKIP` naming
that operation; otherwise the action runs, and the field text it returns is printed on `PASS`.
Any `FAIL` or `SKIP` makes the overall run nonzero. -/
def check (reporter : Reporter) (name : String) (dependencies : Array String)
    (action : IO String) : IO Bool := do
  match ← reporter.blocking dependencies with
  | some dependency =>
      IO.println s!"SKIP {name} reason=blocked by FAIL {dependency}"
      reporter.failed.modify (·.push name)
      reporter.nonPass.set true
      pure false
  | none =>
      try
        let fields ← action
        reporter.pass name fields
        pure true
      catch error =>
        IO.println s!"FAIL {name} {scrub reporter.secrets (toString error)}"
        reporter.failed.modify (·.push name)
        reporter.nonPass.set true
        pure false

/-- Run one check that prints its own `PASS` records, one per call it completed. A skipped or
failed operation still gets exactly one `SKIP` or `FAIL` record under `name`. -/
def checkMany (reporter : Reporter) (name : String) (dependencies : Array String)
    (action : IO Unit) : IO Bool := do
  match ← reporter.blocking dependencies with
  | some dependency =>
      IO.println s!"SKIP {name} reason=blocked by FAIL {dependency}"
      reporter.failed.modify (·.push name)
      reporter.nonPass.set true
      pure false
  | none =>
      try
        action
        pure true
      catch error =>
        IO.println s!"FAIL {name} {scrub reporter.secrets (toString error)}"
        reporter.failed.modify (·.push name)
        reporter.nonPass.set true
        pure false

end Reporter

/-! ## Small helpers -/

/-- A successful S3 status. -/
def succeeded (response : Http.Response) : Bool :=
  200 ≤ response.status.code && response.status.code < 300

/-- The provider's error document, or the status when the body is not one. -/
def errorText (response : Http.Response) : String :=
  match Blob.S3.Error.parse response.body with
  | .ok error => s!"service {error.code}: {error.message}"
  | .error _ => s!"HTTP {response.status.code} without an S3 error document"

/-- Require a 2xx response, or stop with the provider's own error text. -/
def requireSuccess (stage : String) (response : Http.Response) : IO Http.Response :=
  if succeeded response then pure response
  else abort stage (errorText response)

/-- Build a request, or stop when the builder refused it. -/
def expectBuild {α : Type} (stage : String) : Except String α → IO α
  | .ok value => pure value
  | .error detail => abort stage detail

/-- Sign one request with the client's credential and the run's explicit instant, then carry it
buffered. A source-free request is digested by the signer, so no body policy has to be selected. -/
def signedBuffered (client : Blob.Client StdM) (timestamp : Blob.SigV4.Timestamp)
    (request : Http.Request) : IO (Except String Http.Response) := do
  match client.sign request timestamp with
  | .error detail => pure (.error ("signature: " ++ detail))
  | .ok signed => do
      match ← Blob.Transport.Std.runStd {} (Blob.Transport.buffered signed) with
      | .error cause => pure (.error ("transport " ++ transportText cause))
      | .ok response => pure (.ok response)

/-- Sign one request, carry it, and require a 2xx answer. -/
def sendAndCheck (client : Blob.Client StdM) (timestamp : Blob.SigV4.Timestamp)
    (stage : String) (request : Http.Request) : IO Http.Response := do
  match ← signedBuffered client timestamp request with
  | .error detail => abort stage detail
  | .ok response => requireSuccess stage response

/-! ## Client operations -/

/-- `PUT` one object from a whole body. -/
def putObject (client : Blob.Client StdM) (object : Blob.S3.ObjectRef) (body : ByteArray)
    (contentType stage : String) : IO Unit := do
  match ← Blob.Transport.Std.runStd {}
      (Blob.S3.Object.putObject client object (.bytes body) { contentType := some contentType }) with
  | .error failure => abort stage (objectFailureText failure)
  | .ok () => pure ()

/-- Pull a live response body to completion. -/
partial def drainStream (stream : Blob.Stream StdM) (body : ByteArray) :
    IO (Except String ByteArray) := do
  match ← Blob.Transport.Std.runStd {} stream.next with
  | .error cause => pure (.error ("transport " ++ transportText cause))
  | .ok none => pure (.ok body)
  | .ok (some (.data bytes)) => drainStream stream (body.append bytes)
  | .ok (some (.trailers _)) => drainStream stream body

/-- `GET` one object: the 200 status, the assembled bytes, and the reported content type. -/
def getObject (client : Blob.Client StdM) (object : Blob.S3.ObjectRef) (stage : String) :
    IO (ByteArray × Option String) := do
  match ← Blob.Transport.Std.runStd {} (Blob.S3.Object.getObject client object) with
  | .error failure => abort stage (objectFailureText failure)
  | .ok result => do
      if result.status.code != 200 then
        abort stage s!"HTTP {result.status.code} instead of 200"
      else
        match ← drainStream result.stream .empty with
        | .error detail => abort stage detail
        | .ok body => pure (body, result.metadata.contentType)

/-- `HEAD` one object. -/
def headObject (client : Blob.Client StdM) (object : Blob.S3.ObjectRef) (stage : String) :
    IO Blob.S3.Object.Metadata := do
  match ← Blob.Transport.Std.runStd {} (Blob.S3.Object.headObject client object) with
  | .error failure => abort stage (objectFailureText failure)
  | .ok metadata => pure metadata

/-- `DELETE` one object. -/
def deleteObject (client : Blob.Client StdM) (object : Blob.S3.ObjectRef) (stage : String) :
    IO Unit := do
  match ← Blob.Transport.Std.runStd {} (Blob.S3.Object.deleteObject client object) with
  | .error failure => abort stage (objectFailureText failure)
  | .ok () => pure ()

/-- `ListObjectsV2` with a key prefix, one page. -/
def listPrefix (client : Blob.Client StdM) (bucket keyPrefix stage : String) :
    IO Blob.S3.ListPage := do
  match ← Blob.Transport.Std.runStd {}
      (Blob.S3.List.listObjectsV2 client bucket { keyPrefix := some keyPrefix }) with
  | .error failure => abort stage (listFailureText failure)
  | .ok page => pure page

/-- The one listing detector used before and after the delete: the summary for an exact key. -/
def summaryOf (page : Blob.S3.ListPage) (key : String) : Option Blob.S3.ObjectSummary :=
  page.objects.findSome? fun summary => if summary.key == key then some summary else none

/-! ## Buckets -/

/-- The codes a create-bucket race returns when the bucket already exists for this credential.
Both mean the required postcondition — the bucket exists — already holds. -/
def bucketExistsCode (code : String) : Bool :=
  code == "BucketAlreadyOwnedByYou" || code == "BucketAlreadyExists"

/-- Create the bucket, accepting the already-exists answers. This is the one operation without a
high-level wrapper, so it is built with the published bucket URL and signed like the rest. -/
def createBucket (client : Blob.Client StdM) (timestamp : Blob.SigV4.Timestamp)
    (endpoint : Blob.S3.Endpoint) (bucket : String) : IO Unit := do
  let request : Http.Request := { method := .put, url := Blob.S3.bucketUrl endpoint bucket }
  match ← signedBuffered client timestamp request with
  | .error detail => abort "bucket.create" detail
  | .ok response =>
      if succeeded response then
        pure ()
      else
        match Blob.S3.Error.parse response.body with
        | .ok error =>
            if bucketExistsCode error.code then pure ()
            else abort "bucket.create" (errorText response)
        | .error _ => abort "bucket.create" (errorText response)

/-- `ListBuckets`: `GET /` returns every bucket this credential can see. The response is decoded
onto the published values, and the requested bucket must be among them. -/
def listBuckets (client : Blob.Client StdM) (timestamp : Blob.SigV4.Timestamp)
    (endpoint : Blob.S3.Endpoint) (bucket : String) : IO Unit := do
  let request ← expectBuild "bucket.list" (Blob.S3.listBuckets endpoint)
  let response ← sendAndCheck client timestamp "bucket.list" request
  match Blob.S3.Xml.parseListAllMyBucketsResult response.body with
  | .error error => abort "bucket.list" (xmlFailureText error)
  | .ok buckets =>
      if !(buckets.any fun entry => entry.name == bucket) then
        abort "bucket.list" s!"the service did not list the bucket {bucket}"

/-! ## Multipart upload -/

/-- `repeatBlock`: concatenate one block `count` times. -/
def repeatBlock (count : Nat) (block : ByteArray) : ByteArray :=
  (List.replicate count block).foldl (fun acc piece => acc.append piece) ByteArray.empty

/-- The first depth-first element with the given local tag. -/
partial def findElement (element : Blob.Xml.Element) (name : String) :
    Option Blob.Xml.Element :=
  if element.name == name then
    some element
  else
    element.children.findSome? fun content =>
      match content with
      | .element child => findElement child name
      | .text _ => none

/-- The upload id a create-multipart answer carries. -/
def uploadIdOf (stage : String) (response : Http.Response) : IO String := do
  match Blob.Xml.parse response.body with
  | .error _ => abort stage "the create response was not an XML document"
  | .ok root =>
      match findElement root "UploadId" with
      | some element => pure (Blob.Xml.Element.text element)
      | none => abort stage "the create response carried no UploadId"

/-- The ETag header of an upload-part answer, kept exactly as received. -/
def etagOf (stage : String) (response : Http.Response) : IO String :=
  match response.header? "etag" with
  | some etag => pure etag
  | none => abort stage "the upload-part response carried no ETag header"

/-- A value an earlier step stored, or a refusal naming the field this step cannot proceed
without. The dependency guards keep `stage` from being reached when that step failed. -/
def storedOr (stage field : String) : Option String → IO String
  | some value => pure value
  | none => abort stage s!"the earlier step did not supply {field}"

/-! ## Presigned links -/

/-- Turn a presigned value into a request without exposing the link: the rendered URL is parsed
into the request's URL value, and any failure names only the stage. -/
def presignedRequest (stage : String) (method : Http.Method)
    (presigned : Blob.S3.Presign.PresignedUrl) : IO Http.Request :=
  match Http.Url.parse? (Blob.S3.Presign.PresignedUrl.render presigned) with
  | some url => pure { method, url }
  | none => abort stage "the presigner produced a link that is not an absolute URL"

/-! ## Conditional writes

The smoke exercises the shared conditional-write route against the loopback service through a
test-only descriptor: the AWS S3 profile addressed path-style, with its endpoint moved to the
loopback port and nothing else changed. The descriptor's ETag capability and its S3 wire mapping
are what the sequence drives; the record is evidence about this local service, not an AWS live
result. -/

/-- The test-only write profile: `Blob.Provider.aws "us-east-1" .path` with its endpoint
retargeted to the loopback service the smoke started. Only the endpoint moves, so the provider
identity, the endpoint's region, the ETag conditional-write capability, and the S3 wire mapping
stay the descriptor's own. -/
def loopbackWriteDescriptor (port : Nat) : IO Blob.Provider.Descriptor :=
  match Blob.Provider.aws "us-east-1" .path with
  | .error _ =>
      abort "conditional.write" "the AWS descriptor did not accept path-style addressing"
  | .ok descriptor =>
      pure
        { descriptor with
          endpoint :=
            { descriptor.endpoint with
              scheme := "http"
              host := "127.0.0.1"
              port := some port
              pathStyle := true } }

/-- One conditional write's answer: the metadata of an accepted write, which carries the token a
later write compares, or the provider's decoded refusal. A transport, builder, signer, or decode
failure is neither, so it stops the run at the step that produced it. -/
inductive WriteAnswer where
  | written (metadata : Blob.S3.Object.Metadata)
  | refused (response : Blob.S3.Error.Response)

/-- `PUT` one object under the shared precondition on the descriptor's conditional route. The
descriptor supplies the endpoint and the capability the condition is rendered from, so the
condition reaches the wire before signing. -/
def conditionalPut (client : Blob.Client StdM) (descriptor : Blob.Provider.Descriptor)
    (object : Blob.S3.ObjectRef) (body : ByteArray) (contentType : String)
    (precondition : Blob.Condition.Precondition) : IO WriteAnswer := do
  match ← Blob.Transport.Std.runStd {}
      (Blob.S3.Object.putObjectWithVersion client descriptor object (.bytes body)
        { contentType := some contentType, precondition := some precondition }) with
  | .ok metadata => pure (.written metadata)
  | .error (.service response) => pure (.refused response)
  | .error failure => abort "conditional.write" (objectFailureText failure)

/-- The version token an accepted conditional write returned, which the next write compares. -/
def writeToken (stage : String) (metadata : Blob.S3.Object.Metadata) :
    IO Blob.Condition.PreconditionToken :=
  match metadata.version with
  | some token => pure token
  | none => abort stage "the accepted write returned no version token"

/-- Whether a refusal is the provider's explicit statement that it does not implement the
conditional write: the exact `NotImplemented` code under the `other` class the error table gives
a code it does not name. Any other class or code is a client-visible failure, not a provider
limitation. -/
def notImplementedRefusal (response : Blob.S3.Error.Response) : Bool :=
  response.«class» == .other && response.code == "NotImplemented"

/-- Whether a refusal is the lost race the sequence requires: the error table's conflict class,
which covers the conditional-write codes a competing or stale condition is answered with. -/
def conflictRefusal (response : Blob.S3.Error.Response) : Bool :=
  response.«class» == .conflict

/-- The record fields of the enforcement sequence, in the form the smoke's contract parses. -/
def supportedFields : String :=
  "result=supported createOnly=success duplicate=conflict matches=success stale=conflict"

/-- The record fields for a conditional call the provider answered with the exact
`NotImplemented` refusal, or the failure the run reports for any other refusal at that step. -/
def refusalOutcome (stepName : String) (response : Blob.S3.Error.Response) : IO String :=
  if notImplementedRefusal response then
    pure s!"result=provider-refusal step={stepName} class=other code=NotImplemented"
  else
    abort "conditional.write"
      s!"{stepName} was refused with class {repr response.«class»} code {response.code}"

/-- Drive the conditional-write sequence on one fresh key and return the fields of its single
status record. Four distinct bodies are written in order: create-only, a duplicate create-only
on the same key, the matching replacement carrying the token create-only returned, and a write
carrying that same now-stale token after the replacement. Between the last two writes the
returned token must change, so the stale token is demonstrably older than the current one.

A provider that answers the first refused conditional call with the exact `NotImplemented` code
and `other` class has no conditional-write support to exercise, and that step is reported as the
limitation. Every other answer must be the enforcement sequence: a duplicate create, a write
under a matching token, and a write under the stale token are each either accepted or refused,
and an accepted duplicate or stale write is a failure because it shows the condition was
dropped. -/
def conditionalSequence (client : Blob.Client StdM) (descriptor : Blob.Provider.Descriptor)
    (object : Blob.S3.ObjectRef) (contentType : String)
    (createBody duplicateBody replacementBody staleBody : ByteArray) : IO String := do
  match ← conditionalPut client descriptor object createBody contentType .createOnly with
  | .refused response => refusalOutcome "createOnly" response
  | .written created => do
      let firstToken ← writeToken "conditional.write" created
      match ← conditionalPut client descriptor object duplicateBody contentType .createOnly with
      | .written _ =>
          abort "conditional.write"
            "the duplicate create-only write was accepted, so the condition was dropped"
      | .refused duplicate =>
          if !conflictRefusal duplicate then
            refusalOutcome "duplicate" duplicate
          else
            match ← conditionalPut client descriptor object replacementBody contentType
                (.matches firstToken) with
            | .refused response => refusalOutcome "matches" response
            | .written replaced => do
                let nextToken ← writeToken "conditional.write" replaced
                if nextToken == firstToken then
                  abort "conditional.write"
                    "the matching write returned the token it replaced"
                match ← conditionalPut client descriptor object staleBody contentType
                    (.matches firstToken) with
                | .written _ =>
                    abort "conditional.write"
                      "the stale-token write was accepted, so the condition was dropped"
                | .refused stale =>
                    if conflictRefusal stale then
                      pure supportedFields
                    else
                      refusalOutcome "stale" stale

/-! ## Entry point -/

/-- The instant both the server and this client observe, built from the epoch second the caller
supplies. -/
def timestampOf (epochSeconds : Nat) : IO Blob.SigV4.Timestamp :=
  match Blob.SigV4.Timestamp.ofEpoch? epochSeconds with
  | some timestamp => pure timestamp
  | none => abort "clock" "the supplied instant is outside the four-digit-year range"

/-- A required, nonempty environment value. The value is never echoed. -/
def requireEnv (name : String) : IO String := do
  match ← IO.getEnv name with
  | some value => if value.isEmpty then abort "configuration" s!"{name} is empty" else pure value
  | none => abort "configuration" s!"{name} is not set"

/-- Drive every operation the smoke covers and report one terminal record per S3 call, in the
order the operations run. Returns whether any record was not `PASS`. -/
def run (args : List String) : IO Bool := do
  let (port, epochSeconds) ←
    match args with
    | portText :: epochText :: _ =>
        match portText.toNat?, epochText.toNat? with
        | some port, some epoch => pure (port, epoch)
        | _, _ => abort "usage" "the port and epoch arguments must be decimal numbers"
    | _ => abort "usage" "expected <loopback-port> <epoch-seconds>"
  let accessKey ← requireEnv "S3_SMOKE_ACCESS_KEY"
  let secretKey ← requireEnv "S3_SMOKE_SECRET_KEY"
  -- This switch replaces only the client's copy of the secret. The server keeps the value from
  -- `run.sh`, so the first signed request reaches the real service and is refused there.
  let clientSecret ←
    match ← IO.getEnv "S3_SMOKE_TEST_BAD_CREDENTIALS" with
    | some "1" => pure (secretKey ++ "-mismatch")
    | _ => pure secretKey
  let timestamp ← timestampOf epochSeconds

  let endpoint : Blob.S3.Endpoint :=
    { scheme := "http"
      host := "127.0.0.1"
      port := some port
      region := "us-east-1"
      pathStyle := true }
  let credentials : Blob.SigV4.Credentials :=
    { accessKeyId := accessKey, secretAccessKey := clientSecret }
  let client : Blob.Client StdM :=
    { endpoint, credentials, clock := pure timestamp }
  let presignCredentials := Blob.S3.Presign.Credentials.of accessKey clientSecret

  let bucket := "blob-s3-smoke"
  let objectKey := "smoke/object.txt"
  let multipartKey := "smoke/multipart.txt"
  let presignedKey := "smoke/presigned.txt"
  let object : Blob.S3.ObjectRef := { bucket, key := objectKey }
  let multipartObject : Blob.S3.ObjectRef := { bucket, key := multipartKey }
  let presignedObject : Blob.S3.ObjectRef := { bucket, key := presignedKey }
  let contentType := "text/plain"
  let objectBody := "the local smoke object body\n".toUTF8
  let presignedBody := "the presigned upload body\n".toUTF8
  let block : ByteArray := ByteArray.mk ((List.replicate 65536 (65 : UInt8)).toArray)
  let partOne :=
    (repeatBlock 80 block).append (ByteArray.mk #[112, 97, 114, 116, 49, 10, 10])
  let partTwo := "part-two-tail\n".toUTF8
  let multipartBody := partOne.append partTwo
  let pastEpoch := 946684800
  -- The presigned GET reads the whole multipart object (about 5 MiB) into memory for the byte
  -- comparison, so this row raises the assembled-body bound. The ordinary object read uses the
  -- streaming route and keeps the default bound.
  let presignReadConfig : TransportStd.Config :=
    { limits := { maxBodyBytes := 8 * 1024 * 1024 } }

  -- The client secret that a successful run used is not reported, and neither is the server's.
  let reporter ← Reporter.new #[accessKey, clientSecret, secretKey]

  -- The bucket. A create-if-needed answer is the already-exists code, never a silent success.
  let _ ← reporter.check "bucket.create" (#[] : Array String) do
    createBucket client timestamp endpoint bucket
    pure s!"bucket={bucket}"

  -- The bucket listing: the requested name must appear among the service's own answer.
  let _ ← reporter.check "bucket.list" #["bucket.create"] do
    listBuckets client timestamp endpoint bucket
    pure s!"bucket={bucket}"

  -- One ordinary object: put, get, head, find it in a prefix listing, then delete and observe
  -- the listing no longer finds it. `summaryOf` is the same detector in both readings.
  let _ ← reporter.check "object.put" #["bucket.create"] do
    putObject client object objectBody contentType "object.put"
    pure s!"key={objectKey} bytes={objectBody.size} content-type={contentType}"

  let _ ← reporter.check "object.get" #["bucket.create", "object.put"] do
    let (responseBody, responseType) ← getObject client object "object.get"
    if responseBody != objectBody then
      abort "object.get" "the response body differed from the bytes that were put"
    if responseType != some contentType then
      abort "object.get" "the response content type differed from the value that was put"
    pure s!"key={objectKey} bytes={responseBody.size} content-type={contentType}"

  let _ ← reporter.check "object.head" #["bucket.create", "object.put"] do
    let metadata ← headObject client object "object.head"
    let length ←
      match metadata.contentLength with
      | some length => pure length
      | none => abort "object.head" "the response carried no Content-Length"
    if length != objectBody.size then
      abort "object.head" s!"the reported length was {length}"
    if metadata.contentType != some contentType then
      abort "object.head" s!"the reported content type was {metadata.contentType}"
    pure s!"key={objectKey} bytes={length} content-type={contentType}"

  let _ ← reporter.check "list.find" #["bucket.create", "object.put"] do
    let page ← listPrefix client bucket "smoke/" "list.find"
    match summaryOf page objectKey with
    | some summary =>
        if summary.size != objectBody.size then
          abort "list.find" s!"the listing reported size {summary.size}"
        pure s!"prefix=smoke/ key={objectKey} bytes={summary.size}"
    | none => abort "list.find" "the prefix listing did not contain the object"

  let _ ← reporter.check "object.delete" #["bucket.create", "object.put"] do
    deleteObject client object "object.delete"
    pure s!"key={objectKey}"

  let _ ← reporter.check "list.absent" #["bucket.create", "object.delete"] do
    let page ← listPrefix client bucket "smoke/" "list.absent"
    if (summaryOf page objectKey).isSome then
      abort "list.absent" "the prefix listing still contained the deleted object"
    pure s!"prefix=smoke/ key={objectKey}"

  -- The multipart upload is one operation with two part calls: each completed part is its own
  -- record, and a failure of either is the single `multipart.upload` failure.
  let uploadIdRef ← IO.mkRef (none : Option String)
  let etagOneRef ← IO.mkRef (none : Option String)
  let etagTwoRef ← IO.mkRef (none : Option String)

  let _ ← reporter.check "multipart.create" #["bucket.create"] do
    let request ← expectBuild "multipart.create"
      (Blob.S3.createMultipartUpload endpoint multipartObject (some contentType))
    let response ← sendAndCheck client timestamp "multipart.create" request
    let uploadId ← uploadIdOf "multipart.create" response
    uploadIdRef.set (some uploadId)
    pure s!"key={multipartKey}"

  let _ ← reporter.checkMany "multipart.upload" #["bucket.create", "multipart.create"] do
    let uploadId ← storedOr "multipart.upload" "the upload id" (← uploadIdRef.get)
    let partOneRequest ← expectBuild "multipart.upload"
      (Blob.S3.uploadPart endpoint multipartObject uploadId 1 partOne)
    let partOneResponse ← sendAndCheck client timestamp "multipart.upload" partOneRequest
    let etagOne ← etagOf "multipart.upload" partOneResponse
    etagOneRef.set (some etagOne)
    reporter.pass "multipart.upload" s!"key={multipartKey} part=1 bytes={partOne.size}"
    let partTwoRequest ← expectBuild "multipart.upload"
      (Blob.S3.uploadPart endpoint multipartObject uploadId 2 partTwo)
    let partTwoResponse ← sendAndCheck client timestamp "multipart.upload" partTwoRequest
    let etagTwo ← etagOf "multipart.upload" partTwoResponse
    etagTwoRef.set (some etagTwo)
    reporter.pass "multipart.upload" s!"key={multipartKey} part=2 bytes={partTwo.size}"

  let _ ← reporter.check "multipart.complete"
      #["bucket.create", "multipart.create", "multipart.upload"] do
    let uploadId ← storedOr "multipart.complete" "the upload id" (← uploadIdRef.get)
    let etagOne ← storedOr "multipart.complete" "the first part ETag" (← etagOneRef.get)
    let etagTwo ← storedOr "multipart.complete" "the second part ETag" (← etagTwoRef.get)
    let request ← expectBuild "multipart.complete"
      (Blob.S3.completeMultipartUpload endpoint multipartObject uploadId
        #[(1, etagOne), (2, etagTwo)])
    let _ ← sendAndCheck client timestamp "multipart.complete" request
    pure s!"key={multipartKey} bytes={multipartBody.size} content-type={contentType}"

  let _ ← reporter.check "multipart.get" #["bucket.create", "multipart.complete"] do
    let (responseBody, responseType) ← getObject client multipartObject "multipart.get"
    if responseBody != multipartBody then
      abort "multipart.get" "the completed object differed from the concatenated parts"
    if responseType != some contentType then
      abort "multipart.get" s!"the completed object's content type was {responseType}"
    pure s!"key={multipartKey} bytes={responseBody.size} content-type={contentType}"

  -- A presigned GET of the completed multipart object.
  let _ ← reporter.check "presigned.get" #["bucket.create", "multipart.complete"] do
    match Blob.S3.Presign.presignGet endpoint multipartObject presignCredentials epochSeconds 3600 with
    | .error error => abort "presigned.get" (presignFailureText error)
    | .ok presigned => do
        let request ← presignedRequest "presigned.get" .get presigned
        match ← Blob.Transport.Std.runStd presignReadConfig (Blob.Transport.buffered request) with
        | .error cause =>
            abort "presigned.get"
              ("the loopback transport refused the presigned GET: " ++ transportText cause)
        | .ok response => do
            let _ ← requireSuccess "presigned.get" response
            if response.body != multipartBody then
              abort "presigned.get" "the presigned GET returned different bytes"
            if response.header? "content-type" != some contentType then
              abort "presigned.get" "the presigned GET returned a different content type"
            pure s!"key={multipartKey} bytes={response.body.size} content-type={contentType}"

  -- A presigned GET whose signature instant is 2000-01-01T00:00:00Z and whose lifetime has long
  -- elapsed. The successful read above is the affirmative control for the same link shape, so a
  -- refusal here is attributable to the elapsed lifetime rather than to the link not working.
  let _ ← reporter.check "presigned.expired_get"
      #["bucket.create", "multipart.complete", "presigned.get"] do
    match Blob.S3.Presign.presignGet endpoint multipartObject presignCredentials pastEpoch 60 with
    | .error error => abort "presigned.expired_get" (presignFailureText error)
    | .ok presigned => do
        let request ← presignedRequest "presigned.expired_get" .get presigned
        match ← Blob.Transport.Std.runStd presignReadConfig (Blob.Transport.buffered request) with
        | .error cause =>
            abort "presigned.expired_get"
              ("the loopback transport refused the expired GET: " ++ transportText cause)
        | .ok response => do
            if succeeded response then
              abort "presigned.expired_get" "the server served a link whose lifetime had elapsed"
            if response.status.code != 403 then
              abort "presigned.expired_get"
                s!"the server answered {response.status.code} instead of 403 for an expired link"
            if response.body == multipartBody then
              abort "presigned.expired_get" "the server served the object body for an expired link"
            match Blob.S3.Error.parse response.body with
            | .ok error =>
                if !expiryEvidence error then
                  abort "presigned.expired_get"
                    s!"the server refused the link with {error.code}: {error.message}"
                pure s!"status={response.status.code} code={error.code} \
                  message={error.message.trimAscii.toString}"
            | .error _ =>
                abort "presigned.expired_get"
                  "the server rejected the link without an S3 error document"

  -- A presigned PUT, then an ordinary read-back of what the link wrote.
  let _ ← reporter.check "presigned.put" #["bucket.create"] do
    match Blob.S3.Presign.presignPut endpoint presignedObject presignCredentials epochSeconds 3600 with
    | .error error => abort "presigned.put" (presignFailureText error)
    | .ok presigned => do
        let base ← presignedRequest "presigned.put" .put presigned
        match base.withHeader? "Content-Type" contentType with
        | .error _ => abort "presigned.put" "the content type is not a valid header value"
        | .ok request => do
            let request := { request with body := presignedBody }
            match ← Blob.Transport.Std.runStd {} (Blob.Transport.buffered request) with
            | .error _ => abort "presigned.put" "the loopback transport refused the presigned PUT"
            | .ok response => do
                let _ ← requireSuccess "presigned.put" response
                let (uploaded, uploadedType) ← getObject client presignedObject "presigned.put"
                if uploaded != presignedBody then
                  abort "presigned.put" "the read-back body differed from the uploaded bytes"
                if uploadedType != some contentType then
                  abort "presigned.put" "the read-back content type differed from the upload"
                pure s!"key={presignedKey} bytes={uploaded.size} content-type={contentType}"

  -- The conditional-write sequence runs last and on its own fresh key, through the test-only AWS
  -- profile retargeted to this loopback service. A bucket failure skips it instead of reporting
  -- a provider result.
  let _ ← reporter.check "conditional.write" #["bucket.create"] do
    let descriptor ← loopbackWriteDescriptor port
    let conditionalKey := "conditional/object.txt"
    let conditionalObject : Blob.S3.ObjectRef := { bucket, key := conditionalKey }
    conditionalSequence client descriptor conditionalObject contentType
      "the conditional create body\n".toUTF8
      "the conditional duplicate body\n".toUTF8
      "the conditional replacement body\n".toUTF8
      "the conditional stale body\n".toUTF8

  reporter.nonPass.get

end BlobS3Smoke

def main (args : List String) : IO UInt32 := do
  try
    let nonPass ← BlobS3Smoke.run args
    pure (if nonPass then 1 else 0)
  catch error =>
    IO.eprintln s!"FAIL local S3 smoke: {error}"
    pure 1
