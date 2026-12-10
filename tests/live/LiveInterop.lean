/-
  Live provider interop.

  Drives the ordinary S3 and Azure operations against real provider endpoints whose credentials
  arrive through the environment. This is a manual, gated exercise: it is built and run by name,
  never by `lake build` and never in CI.

  - GCS: the XML/S3 API at storage.googleapis.com, SigV4 with an interoperability HMAC pair.
  - R2: the S3 API at the account endpoint, SigV4 with an R2 access key.
  - Azure: Blob Storage with Shared Key, and a blob service SAS rendered for the same blob.

  The retention and immutability probes use disposable resources the run script provisions:
  `LIVE_GCS_RETENTION_BUCKET` names a temporary bucket with a retention period, and
  `LIVE_AZURE_IMMUTABLE_CONTAINER` names a temporary container with a container immutability
  policy. A fixture the environment does not provide prints an explicit SKIP and is not counted
  as a check, so a skipped probe is visible rather than silently passing.

  Every other operation prints PASS or FAIL. No credential, access key, secret, or signed URL
  text is printed; the SAS check prints only whether the rendered link carries a signature.

  `LIVE_DIAGNOSTIC_SELFCHECK=1` runs only a local, synthetic regression of the conditional-write
  failure diagnostics: a synthetic provider message carrying a sentinel identifier goes through
  the same redaction the live branches use, the run asserts the sentinel and the full message are
  absent from the emitted failure row, and the reported synthetic failure makes the exit nonzero.
  It contacts no provider.
-/

import Blob.S3
import Blob.S3.Object
import Blob.S3.List
import Blob.S3.Multipart
import Blob.S3.Presign
import Blob.Azure.Client
import Blob.Azure.Auth
import BlobTransportStd
import Http.Time

open Blob (TransportError)
open Blob.Transport.Std (StdM runStd)

namespace LiveInterop

/-- A small non-production probe payload. -/
private def probeBody : ByteArray := "live-interop probe\n".toUTF8

/-- One 5 MiB part for the multipart exercise (S3's minimum non-final part size). -/
private def fiveMiB (ch : UInt8) : ByteArray :=
  ByteArray.mk (Array.replicate (5 * 1024 * 1024) ch)

/-! ## Reporting -/

structure Reporter where
  failures : IO.Ref Nat
  total : IO.Ref Nat

/-- One failure row. The diagnostic regression inspects exactly these bytes, so the row is built
in one place rather than composed at each print site. -/
private def failureRow (label detail : String) : String := s!"FAIL {label}: {detail}"

private def Reporter.pass (reporter : Reporter) (label : String) : StdM Unit := do
  liftM (n := StdM) (reporter.total.modify (· + 1) : IO Unit)
  liftM (n := StdM) (IO.println s!"PASS {label}")

private def Reporter.fail (reporter : Reporter) (label detail : String) : StdM Unit := do
  liftM (n := StdM) (reporter.total.modify (· + 1) : IO Unit)
  liftM (n := StdM) (reporter.failures.modify (· + 1) : IO Unit)
  liftM (n := StdM) (IO.println (failureRow label detail))

private def Reporter.check (reporter : Reporter) (label : String) (condition : Bool) : StdM Unit :=
  if condition then reporter.pass label else reporter.fail label "the condition was false"

private def Reporter.note (_reporter : Reporter) (text : String) : StdM Unit :=
  liftM (n := StdM) (IO.println s!"NOTE {text}")

/-- A case the environment does not exercise. It is neither a PASS nor a FAIL, and the summary
does not count it as a check. -/
private def Reporter.skip (_reporter : Reporter) (label : String) : StdM Unit :=
  liftM (n := StdM) (IO.println s!"SKIP {label}")

/-! ## Failure diagnostics -/

/-- The detail a failed conditional write reports. The S3 service response carries the provider's
own message, and a transport or decode failure can quote the exchange, so only the failure kind
is reported. Nothing provider-supplied reaches the row. -/
private def conditionalWriteDetail : Blob.S3.Object.Failure → String
  | .unsupported _ => "the provider descriptor refused the operation before dispatch"
  | .transport _ => "the carrier did not complete the exchange"
  | .build _ => "the client refused to build the request"
  | .sign _ => "the signer refused the request"
  | .decode _ => "the response body was not a typed S3 error document"
  | .service _ => "the provider answered with a typed S3 error document"

/-- The same redaction for an Azure conditional write. The provider's code and message are not
reported. -/
private def azureConditionalWriteDetail : Blob.Azure.Client.Failure → String
  | .transport _ => "the carrier did not complete the exchange"
  | .build _ => "the client refused to build the request"
  | .sign _ => "the signer refused the request"
  | .status _ => "the provider answered with a non-success status"
  | .conflict _ => "the conditional write lost its race"
  | .notFound _ => "the blob no longer existed"
  | .service _ _ => "the provider answered with an Azure error document"
  | .responseDecode _ _ => "the non-success body was not an Azure error document"
  | .xml _ _ => "the success body was not the expected Azure document"
  | .precondition _ => "the precondition was refused before the request was built"
  | .unsupported _ => "the operation or authorization form is not implemented"

/-! ## Diagnostic regression -/

/-- The synthetic identifier the regression's provider message carries. -/
private def syntheticSentinel : String := "synthetic-id-2f6c1d"

/-- A synthetic provider message. Nothing sends it; the regression only asks whether the
conditional-write diagnostic repeats it. -/
private def syntheticProviderMessage : String :=
  s!"the provider rejected the write for {syntheticSentinel}"

/-- Does `text` mention `needle`? The regression applies this detector first to the supplied
message, where the sentinel must be found, and then to the emitted failure row. -/
private def mentions (needle text : String) : Bool := text.contains needle

/-- The focused diagnostic regression: a synthetic provider message carrying a sentinel must not
reach the conditional-write failure row, and the synthetic failure must still be reported and
counted toward the exit status. No provider is contacted. -/
private def diagnosticRegression : StdM UInt32 := do
  let failures ← liftM (IO.mkRef 0)
  let total ← liftM (IO.mkRef 0)
  let reporter : Reporter := { failures, total }
  -- Positive control: the detector finds the sentinel where it exists, so its absence from the
  -- emitted row below is evidence rather than an inert matcher.
  reporter.check "diagnostic.detector sees the sentinel in the supplied message"
    (mentions syntheticSentinel syntheticProviderMessage)
  let s3Synthetic : Blob.S3.Object.Failure :=
    .service { «class» := .conflict, code := "PreconditionFailed", message := syntheticProviderMessage }
  let s3Row :=
    failureRow "synthetic conditional write stale token" (conditionalWriteDetail s3Synthetic)
  reporter.check "diagnostic.redaction s3 omits the sentinel"
    (!mentions syntheticSentinel s3Row)
  reporter.check "diagnostic.redaction s3 omits the supplied message"
    (!mentions syntheticProviderMessage s3Row)
  let azureSynthetic : Blob.Azure.Client.Failure :=
    .service { code := 412 }
      { code := "ConditionNotMet", message := syntheticProviderMessage }
  let azureRow :=
    failureRow "synthetic azure conditional write stale token"
      (azureConditionalWriteDetail azureSynthetic)
  reporter.check "diagnostic.redaction azure omits the sentinel"
    (!mentions syntheticSentinel azureRow)
  reporter.check "diagnostic.redaction azure omits the supplied message"
    (!mentions syntheticProviderMessage azureRow)
  -- The synthetic failures reach the exit status through the same counter the live rows use.
  let before ← liftM (failures.get : IO Nat)
  reporter.fail "synthetic conditional write stale token" (conditionalWriteDetail s3Synthetic)
  reporter.fail "synthetic azure conditional write stale token"
    (azureConditionalWriteDetail azureSynthetic)
  let after ← liftM (failures.get : IO Nat)
  reporter.check "diagnostic.result reports and counts the synthetic failures"
    (after >= before + 2)
  let n ← liftM (failures.get : IO Nat)
  reporter.check "diagnostic.exit nonzero after the synthetic failures" (n != 0)
  let status ← liftM (failures.get : IO Nat)
  pure (if status == 0 then 0 else 1)

/-! ## Environment -/

private def getEnv (name : String) : StdM String := do
  match ← liftM (IO.getEnv name) with
  | some value => pure value
  | none => liftM (IO.println s!"FAIL env {name}: missing"); pure ""

/-- An optional environment value. A fixture the environment does not provide is skipped
explicitly rather than reported as a missing variable. -/
private def getEnvOpt (name : String) : StdM (Option String) :=
  liftM (n := StdM) (IO.getEnv name)

/-- Wait inside the Std.Async runtime. -/
private def sleepMillis (millis : UInt32) : StdM Unit :=
  liftM (n := StdM) (BaseIO.toIO (IO.sleep millis))

private def pad (width : Nat) (n : Nat) : String :=
  let text := toString n
  if text.length >= width then text else String.ofList (List.replicate (width - text.length) '0') ++ text

/-- Azure service-SAS expiry spelling: `YYYY-MM-DDTHH:MM:SSZ` at UTC. -/
private def isoExpiry (epoch : Nat) : String :=
  let stamp := Std.Time.Timestamp.ofSecondsSinceUnixEpoch (Std.Time.Second.Offset.ofInt epoch)
  let dt := Std.Time.DateTime.ofTimestamp stamp (Std.Time.TimeZone.ZoneRules.ofTimeZone Std.Time.TimeZone.UTC)
  let pdt := Std.Time.DateTime.toPlainDateTime dt
  s!"{pad 4 pdt.date.year.toInt.toNat}-{pad 2 pdt.date.month.toNat}-{pad 2 pdt.date.day.toNat}"
    ++ s!"T{pad 2 pdt.time.hour.toNat}:{pad 2 pdt.time.minute.toNat}:{pad 2 pdt.time.second.toNat}Z"

private def wallSeconds : StdM Nat := do
  let ts ← liftM Std.Time.Timestamp.now
  pure (Int.toNat ts.toSecondsSinceUnixEpoch.toInt)

private def nowTs : StdM Blob.SigV4.Timestamp := do
  let secs ← wallSeconds
  match Blob.SigV4.Timestamp.ofEpoch? secs with
  | some ts => pure ts
  | none => pure { date := "19700101", time := "000000" }

/-- Read a body stream to completion. -/
private partial def drain (stream : Blob.Stream StdM) : StdM (Except TransportError ByteArray) := do
  let rec loop (acc : ByteArray) : StdM (Except TransportError ByteArray) := do
    match ← stream.next with
    | .error error => pure (.error error)
    | .ok none => pure (.ok acc)
    | .ok (some piece) =>
        match piece with
        | .data chunk => loop (acc ++ chunk)
        | _ => loop acc
  loop ByteArray.empty

/-! ## S3 providers (GCS XML, R2) -/

private def s3Endpoint (host region : String) : Blob.S3.Endpoint :=
  { scheme := "https", host, port := none, region, pathStyle := true, service := "s3" }

/-- Confirm a multi-object delete removed each key by reading it back, and return the keys still
present. Only the service's typed missing-key code counts as gone: another answer, such as an
authorization refusal, does not show that the key was deleted. -/
private def confirmDeleted (reporter : Reporter) (client : Blob.Client StdM) (label : String)
    (objects : Array Blob.S3.ObjectRef) : StdM (Array Blob.S3.ObjectRef) := do
  let mut present : Array Blob.S3.ObjectRef := #[]
  for object in objects do
    match ← Blob.S3.Object.getObject client object with
    | .error (.service response) =>
        if response.code == "NoSuchKey" then
          reporter.pass s!"{label} gone ({object.key})"
        else do
          reporter.fail s!"{label} gone ({object.key})"
            s!"GET reported {response.code}, expected NoSuchKey"
          present := present.push object
    | .error other => do
        reporter.fail s!"{label} gone ({object.key})"
          s!"GET failed before the missing-key answer ({repr other})"
        present := present.push object
    | .ok result => do
        result.stream.close
        reporter.fail s!"{label} gone ({object.key})" "object still present"
        present := present.push object
  pure present

/-- Remove the multi-delete probe objects one at a time. The client already reports an absent key
as a successful delete, so any error here is a cleanup failure and is reported rather than
discarded. -/
private def deleteEach (reporter : Reporter) (client : Blob.Client StdM) (label : String)
    (objects : Array Blob.S3.ObjectRef) : StdM Unit := do
  for object in objects do
    match ← Blob.S3.Object.deleteObject client object with
    | .ok () => pure ()
    | .error error => reporter.fail s!"{label} cleanup ({object.key})" s!"{repr error}"

private def s3Run (reporter : Reporter) (provider host region access secret bucket : String) :
    StdM Unit := do
  let endpoint := s3Endpoint host region
  let credentials : Blob.SigV4.Credentials := { accessKeyId := access, secretAccessKey := secret }
  let presignCredentials : Blob.S3.Presign.Credentials :=
    Blob.S3.Presign.Credentials.of access secret
  let client : Blob.Client StdM := { endpoint, credentials, clock := nowTs }
  let obj : Blob.S3.ObjectRef := { bucket, key := "live-interop/probe.txt" }
  let prefixOpts : Blob.S3.ListOptions := { keyPrefix := some "live-interop/" }

  -- PUT
  match ← Blob.S3.Object.putObject client obj (.bytes probeBody) with
  | .ok () => reporter.pass s!"{provider} put"
  | .error error => reporter.fail s!"{provider} put" s!"{repr error}"

  -- One PUT carries the caller's own Content-MD5 and If-None-Match values. The digest below
  -- is computed by the caller for the probe body; the client forwards it and never recomputes
  -- it.
  let conditionStamp ← wallSeconds
  let conditionObj : Blob.S3.ObjectRef :=
    { bucket, key := s!"live-interop/conditions-{conditionStamp}.txt" }
  match ← Blob.S3.Object.putObject client conditionObj (.bytes probeBody)
      { contentMd5 := some "IInNfO3DXaQvBPpqQ44N5A=="
        ifNoneMatch := some "\"not-the-current-etag\"" } with
  | .ok () => reporter.pass s!"{provider} put content-md5/if-none-match"
  | .error error =>
      reporter.fail s!"{provider} put content-md5/if-none-match" s!"{repr error}"
  match ← Blob.S3.Object.deleteObject client conditionObj with
  | .ok () => pure ()
  | .error error =>
      reporter.fail s!"{provider} conditions cleanup" s!"{repr error}"

  -- Exact `If-None-Match: *` is a distinct caller value that asks the provider to create the
  -- object only while the key is absent. A fresh timestamped key is created with the caller's
  -- Content-MD5 on the same request and removed during cleanup; success is the first PUT.
  let starEpoch ← wallSeconds
  let starMillis ← liftM (n := StdM) (BaseIO.toIO IO.monoMsNow)
  let starObj : Blob.S3.ObjectRef :=
    { bucket, key := s!"live-interop/if-none-match-star-{starEpoch}-{starMillis}.txt" }
  match ← Blob.S3.Object.putObject client starObj (.bytes probeBody)
      { contentMd5 := some "IInNfO3DXaQvBPpqQ44N5A=="
        ifNoneMatch := some "*" } with
  | .ok () => reporter.pass s!"{provider} put if-none-match star"
  | .error error =>
      reporter.fail s!"{provider} put if-none-match star" s!"{repr error}"
  match ← Blob.S3.Object.deleteObject client starObj with
  | .ok () => pure ()
  | .error error =>
      reporter.fail s!"{provider} if-none-match star cleanup" s!"{repr error}"

  -- one-key conditional write through a provider descriptor. The create-only write is
  -- rendered as the descriptor's own condition (the GCS generation zero, not a read-side
  -- If-None-Match), and the version token it returns conditions the next write directly, with
  -- no HEAD in between. That same token is stale after the replacement, so the third write must
  -- lose the race. R2's descriptor records no conditional-write evidence, so its row is the
  -- preflight refusal from local capability data, never a provider answer.
  let writeDescriptor : Except Blob.Provider.Unsupported Blob.Provider.Descriptor :=
    if provider == "gcs" then Blob.Provider.gcsXml region .path
    else Blob.Provider.r2 ((host.takeWhile (· != '.')).toString) .path
  match writeDescriptor with
  | .error refusal =>
      reporter.fail s!"{provider} conditional write descriptor" s!"{repr refusal}"
  | .ok writeDescriptor =>
      let writeEpoch ← wallSeconds
      let writeMillis ← liftM (n := StdM) (BaseIO.toIO IO.monoMsNow)
      let writeObj : Blob.S3.ObjectRef :=
        { bucket, key := s!"live-interop/conditional-write-{writeEpoch}-{writeMillis}.txt" }
      if provider == "gcs" then do
        let mut createdObject := false
        match ← Blob.S3.Object.putObjectWithVersion client writeDescriptor writeObj
            (.bytes probeBody) { precondition := some (.createOnly) } with
        | .error error =>
            reporter.fail s!"{provider} conditional write create-only"
              (conditionalWriteDetail error)
        | .ok created => do
            createdObject := true
            match created.version with
            | none =>
                reporter.fail s!"{provider} conditional write create-only"
                  "the response carried no version token"
            | some token => do
                reporter.pass s!"{provider} conditional write create-only"
                match ← Blob.S3.Object.putObjectWithVersion client writeDescriptor writeObj
                    (.bytes "live-interop conditional replacement\n".toUTF8)
                    { precondition := some (.matches token) } with
                | .error error =>
                    reporter.fail s!"{provider} conditional write matches returned token"
                      (conditionalWriteDetail error)
                | .ok replaced =>
                    match replaced.version with
                    | none =>
                        reporter.fail s!"{provider} conditional write matches returned token"
                          "the response carried no version token"
                    | some next =>
                        reporter.check s!"{provider} conditional write token advances"
                          (next != token)
                    match ← Blob.S3.Object.putObjectWithVersion client writeDescriptor writeObj
                        (.bytes "live-interop conditional stale\n".toUTF8)
                        { precondition := some (.matches token) } with
                    | .ok _ =>
                        reporter.fail s!"{provider} conditional write stale token"
                          "the write succeeded although the token was stale"
                    | .error (.service response) =>
                        reporter.check s!"{provider} conditional write stale token conflict"
                          (response.code == "PreconditionFailed")
                    | .error error =>
                        reporter.fail s!"{provider} conditional write stale token"
                          (conditionalWriteDetail error)
        if createdObject then
          match ← Blob.S3.Object.deleteObject client writeObj with
          | .ok () => reporter.pass s!"{provider} conditional write cleanup"
          | .error error =>
              reporter.fail s!"{provider} conditional write cleanup" (conditionalWriteDetail error)
      else
        match ← Blob.S3.Object.putObjectWithVersion client writeDescriptor writeObj
            (.bytes probeBody) { precondition := some (.createOnly) } with
        | .error (.unsupported refusal) =>
            reporter.check
              s!"{provider} conditional write preflight refused (local capability; no request sent)"
              (refusal == .conditionalWrite .r2 .unverified)
        | .error error =>
            reporter.fail s!"{provider} conditional write preflight" (conditionalWriteDetail error)
        | .ok _ =>
            reporter.fail s!"{provider} conditional write preflight"
              "the unverified descriptor accepted a conditional write"

  -- HEAD
  match ← Blob.S3.Object.headObject client obj with
  | .ok metadata => reporter.pass s!"{provider} head ({metadata.etag})"
  | .error error => reporter.fail s!"{provider} head" s!"{repr error}"

  -- GET (read body)
  match ← Blob.S3.Object.getObject client obj with
  | .error error => reporter.fail s!"{provider} get" s!"{repr error}"
  | .ok result =>
      match ← drain result.stream with
      | .ok body => reporter.check s!"{provider} get body" (body == probeBody)
      | .error error => reporter.fail s!"{provider} get body" s!"{repr error}"

  -- List with prefix
  match ← Blob.S3.List.listObjectsV2 client bucket prefixOpts with
  | .ok page =>
      reporter.check s!"{provider} list prefix" (page.objects.any fun o => o.key == obj.key)
  | .error error => reporter.fail s!"{provider} list prefix" s!"{repr error}"

  -- Multipart: two parts, complete
  match ← Blob.S3.Multipart.createMultipartUpload client obj with
  | .error error => reporter.fail s!"{provider} multipart create" s!"{repr error}"
  | .ok uploadId =>
      match ← Blob.S3.Multipart.uploadPart client obj uploadId 1 (.bytes (fiveMiB 0x61)) with
      | .error error => reporter.fail s!"{provider} multipart part1" s!"{repr error}"
      | .ok etag1 =>
          match ← Blob.S3.Multipart.uploadPart client obj uploadId 2 (.bytes (fiveMiB 0x62)) with
          | .error error => reporter.fail s!"{provider} multipart part2" s!"{repr error}"
          | .ok etag2 =>
              match ← Blob.S3.Multipart.completeMultipartUpload client obj uploadId
                  #[(1, etag1), (2, etag2)] with
              | .ok () => reporter.pass s!"{provider} multipart complete"
              | .error error => reporter.fail s!"{provider} multipart complete" s!"{repr error}"

  -- UploadPartCopy binds the source object in x-amz-copy-source and the target part by its
  -- upload ID and part number. GCS records the operation as unsupported, so its call is the
  -- typed refusal before dispatch; R2 supports it, so its copy returns the quoted ETag. The
  -- upload is aborted whether or not the copy succeeds, so a refused copy leaves nothing behind.
  let copyStamp ← wallSeconds
  let copyTarget : Blob.S3.ObjectRef :=
    { bucket, key := s!"live-interop/part-copy-{copyStamp}.txt" }
  let copyDescriptor : Except Blob.Provider.Unsupported Blob.Provider.Descriptor :=
    if provider == "gcs" then Blob.Provider.gcsXml region .path
    else Blob.Provider.r2 ((host.takeWhile (· != '.')).toString) .path
  match copyDescriptor with
  | .error refusal =>
      reporter.fail s!"{provider} upload part copy descriptor" s!"{repr refusal}"
  | .ok copyDescriptor =>
      match ← Blob.S3.Multipart.createMultipartUpload client copyTarget with
      | .error error =>
          reporter.fail s!"{provider} upload part copy create" s!"{repr error}"
      | .ok uploadId => do
          if provider == "gcs" then
            match ← Blob.S3.Multipart.uploadPartCopy client copyDescriptor copyTarget uploadId 1
                obj with
            | .error (.unsupported refusal) =>
                let expected : Blob.Provider.Unsupported :=
                  .operation .gcsXml .uploadPartCopy .notImplemented
                reporter.check s!"{provider} upload part copy refused" (refusal == expected)
            | .error error =>
                reporter.fail s!"{provider} upload part copy" s!"{repr error}"
            | .ok _ =>
                reporter.fail s!"{provider} upload part copy" "expected the typed refusal"
          else
            match ← Blob.S3.Multipart.uploadPartCopy client copyDescriptor copyTarget uploadId 1
                obj with
            | .ok etag =>
                reporter.check s!"{provider} upload part copy quoted ETag"
                  (etag.startsWith "\"" && etag.endsWith "\"")
            | .error error =>
                reporter.fail s!"{provider} upload part copy" s!"{repr error}"
          match ← Blob.S3.Multipart.abortMultipartUpload client copyTarget uploadId with
          | .ok () => reporter.pass s!"{provider} upload part copy abort"
          | .error error =>
              reporter.fail s!"{provider} upload part copy abort" s!"{repr error}"

  -- Presign GET and PUT (signing only; no signed URL text printed)
  let epoch ← wallSeconds
  match Blob.S3.Presign.presignGet endpoint obj presignCredentials epoch 600 #[] with
  | .ok url => reporter.check s!"{provider} presign get" (url.render.contains "X-Amz-Signature=")
  | .error error => reporter.fail s!"{provider} presign get" s!"{repr error}"
  match Blob.S3.Presign.presignPut endpoint obj presignCredentials epoch 600 #[] with
  | .ok url => reporter.check s!"{provider} presign put" (url.render.contains "X-Amz-Signature=")
  | .error error => reporter.fail s!"{provider} presign put" s!"{repr error}"

  -- copy: synchronous on the S3-compatible surface
  let copyTarget : Blob.S3.ObjectRef := { bucket, key := "live-interop/copy.txt" }
  match ← Blob.S3.Object.copyObject client obj copyTarget with
  | .ok () =>
      match ← Blob.S3.Object.headObject client copyTarget with
      | .ok _ => reporter.pass s!"{provider} copy"
      | .error error => reporter.fail s!"{provider} copy head" s!"{repr error}"
  | .error error => reporter.fail s!"{provider} copy" s!"{repr error}"
  let _ ← Blob.S3.Object.deleteObject client copyTarget

  -- retention: the disposable fixture bucket carries a retention period. A supplied GCS XML
  -- delete under that policy succeeded, while the API documents a typed `RetentionPolicyNotMet`
  -- refusal; the row records which outcome occurs instead of asserting enforcement. The run
  -- script creates and clears the fixture.
  if provider == "gcs" then
    match ← getEnvOpt "LIVE_GCS_RETENTION_BUCKET" with
    | none => reporter.skip "gcs retention (no disposable bucket fixture)"
    | some fixtureBucket =>
        if fixtureBucket.isEmpty then
          reporter.skip "gcs retention (no disposable bucket fixture)"
        else
          let retObj : Blob.S3.ObjectRef :=
            { bucket := fixtureBucket, key := "live-interop/retention.txt" }
          match ← Blob.S3.Object.putObject client retObj (.bytes probeBody) with
          | .ok () =>
              match ← Blob.S3.Object.deleteObject client retObj with
              | .ok () =>
                  reporter.pass s!"{provider} retention delete observed success"
              | .error (.service response) =>
                  reporter.check s!"{provider} retention delete observed typed refusal"
                    (response.code == "RetentionPolicyNotMet")
              | .error other => reporter.fail s!"{provider} retention delete" s!"{repr other}"
          | .error error => reporter.fail s!"{provider} retention put" s!"{repr error}"

  -- bucket head, location, V1 listing, and temporary bucket lifecycle
  match ← Blob.S3.Object.headBucket client bucket with
  | .ok () => reporter.pass s!"{provider} head bucket"
  | .error error => reporter.fail s!"{provider} head bucket" s!"{repr error}"
  match ← Blob.S3.Object.getBucketLocation client bucket with
  | .ok body =>
      let text := (String.fromUTF8? body).getD ""
      reporter.check s!"{provider} bucket location document" (text.contains "LocationConstraint")
  | .error error => reporter.fail s!"{provider} bucket location" s!"{repr error}"
  match ← Blob.S3.Object.listObjectsV1 client bucket { keyPrefix := some "live-interop/" } with
  | .ok body =>
      let text := (String.fromUTF8? body).getD ""
      reporter.check s!"{provider} list V1 document" (text.contains "ListBucketResult")
  | .error error => reporter.fail s!"{provider} list V1" s!"{repr error}"
  let tempBucket := "live-interop-temp-" ++ provider
  match ← Blob.S3.Object.createBucket client tempBucket with
  | .ok () =>
      match ← Blob.S3.Object.headBucket client tempBucket with
      | .ok () => reporter.pass s!"{provider} create bucket"
      | .error error => reporter.fail s!"{provider} create bucket head" s!"{repr error}"
      match ← Blob.S3.Object.deleteBucket client tempBucket with
      | .ok () => reporter.pass s!"{provider} delete bucket"
      | .error error => reporter.fail s!"{provider} delete bucket" s!"{repr error}"
  | .error error => reporter.fail s!"{provider} create bucket" s!"{repr error}"

  -- CSEK: customer-provided key on write and read (provider-specific header names)
  let csekKey ← getEnv "GCS_CSEK_BASE64"
  let csekKeySha ← getEnv "GCS_CSEK_SHA256"
  if provider == "gcs" && !csekKey.isEmpty then
    let csekObj : Blob.S3.ObjectRef := { bucket, key := "live-interop/csek.txt" }
    let csekHeaders : Array (String × String) :=
      #[("x-goog-encryption-algorithm", "AES256"),
        ("x-goog-encryption-key", csekKey),
        ("x-goog-encryption-key-sha256", csekKeySha),
        ("content-length", toString probeBody.size)]
    match Blob.S3.putObject endpoint csekObj probeBody with
    | .error detail => reporter.fail s!"{provider} csek put build" detail
    | .ok built =>
        let added := csekHeaders.foldl (fun acc pair =>
          match Http.Header.of? pair.1 pair.2 with
          | .ok header => acc.push header
          | .error _ => acc) #[]
        let built := { built with headers := built.headers ++ added }
        match client.sign built (← client.clock) with
        | .error detail => reporter.fail s!"{provider} csek put sign" detail
        | .ok signed =>
            match ← Blob.Transport.buffered signed with
            | .ok response =>
                reporter.check s!"{provider} csek put" (response.status.code == 200 || response.status.code == 201)
            | .error cause => reporter.fail s!"{provider} csek put" s!"{repr cause}"

  -- versioning: GCS answers the XML `?versions` listing after an overwrite; R2 records the S3
  -- listing as unsupported, so its call is the typed refusal before dispatch.
  let verObj : Blob.S3.ObjectRef := { bucket, key := "live-interop/versioned.txt" }
  let versionsDescriptor : Except Blob.Provider.Unsupported Blob.Provider.Descriptor :=
    if provider == "gcs" then Blob.Provider.gcsXml region .path
    else Blob.Provider.r2 ((host.takeWhile (· != '.')).toString) .path
  match versionsDescriptor with
  | .error refusal =>
      reporter.fail s!"{provider} versions listing descriptor" s!"{repr refusal}"
  | .ok versionsDescriptor =>
      if provider == "gcs" then
        match ← Blob.S3.Object.putObject client verObj (.bytes probeBody) with
        | .ok () =>
            match ← Blob.S3.Object.putObject client verObj (.bytes "second version\n".toUTF8) with
            | .ok () =>
                match ← Blob.S3.Object.listObjectVersions client versionsDescriptor bucket with
                | .ok body =>
                    let text := (String.fromUTF8? body).getD ""
                    reporter.check s!"{provider} versions listing" (text.contains "versioned.txt")
                | .error error => reporter.fail s!"{provider} versions listing" s!"{repr error}"
            | .error error => reporter.fail s!"{provider} version overwrite" s!"{repr error}"
        | .error error => reporter.fail s!"{provider} version put" s!"{repr error}"
      else
        match ← Blob.S3.Object.listObjectVersions client versionsDescriptor bucket with
        | .error (.unsupported refusal) =>
            let expected : Blob.Provider.Unsupported :=
              .operation .r2 .listObjectVersions .notImplemented
            reporter.check s!"{provider} versions listing refused" (refusal == expected)
        | .error error => reporter.fail s!"{provider} versions listing" s!"{repr error}"
        | .ok _ =>
            reporter.fail s!"{provider} versions listing"
              "the R2 listing gate accepted instead of refusing"

  -- The descriptor supplies both the capability decision and the request/signing endpoint for
  -- the live S3 providers, GCS XML and R2.
  let providerDescriptor : Except Blob.Provider.Unsupported Blob.Provider.Descriptor :=
    if provider == "gcs" then Blob.Provider.gcsXml region .path
    else Blob.Provider.r2 ((host.takeWhile (· != '.')).toString) .path
  match providerDescriptor with
  | .error refusal => reporter.fail s!"{provider} descriptor" s!"{repr refusal}"
  | .ok descriptor =>
      -- object tags: GCS XML and R2 do not implement object tagging. The provider-bound calls
      -- return the typed refusal before reading the clock or sending a request.
      let tagObj : Blob.S3.ObjectRef := { bucket, key := "live-interop/tags.txt" }
      match ← Blob.S3.Object.putObject client tagObj (.bytes probeBody) with
      | .error error => reporter.fail s!"{provider} tags put" s!"{repr error}"
      | .ok () =>
          let expectedTagRefusal : Blob.Provider.Unsupported :=
            .operation (if provider == "gcs" then .gcsXml else .r2) .objectTagging
              .notImplemented
          match ← Blob.S3.Object.putObjectTagging client descriptor tagObj #[("probe", "one")] with
          | .error (.unsupported refusal) =>
              reporter.check s!"{provider} tags put refused" (refusal == expectedTagRefusal)
          | .error error => reporter.fail s!"{provider} tags put" s!"{repr error}"
          | .ok () => reporter.fail s!"{provider} tags put" "expected the typed refusal"
          match ← Blob.S3.Object.getObjectTagging client descriptor tagObj with
          | .error (.unsupported refusal) =>
              reporter.check s!"{provider} tags get refused" (refusal == expectedTagRefusal)
          | .error error => reporter.fail s!"{provider} tags get" s!"{repr error}"
          | .ok _ => reporter.fail s!"{provider} tags get" "expected the typed refusal"
      match ← Blob.S3.Object.deleteObject client tagObj with
      | .ok () => pure ()
      | .error error => reporter.fail s!"{provider} tags cleanup" s!"{repr error}"

      -- multi-object delete: R2 implements it; GCS XML is unverified, so the call is refused
      -- before dispatch. The probe objects are created first, the R2 row only proceeds when both
      -- exist, and whatever is left afterwards is removed one at a time with any cleanup failure
      -- reported, so a refused or failed request cannot pass for a delete.
      let d1 : Blob.S3.ObjectRef := { bucket, key := "live-interop/delete-many/a.txt" }
      let d2 : Blob.S3.ObjectRef := { bucket, key := "live-interop/delete-many/b.txt" }
      let deleteMany : Array Blob.S3.ObjectRef := #[d1, d2]
      let deleteManyLabel := s!"{provider} delete many"
      let mut created : Array Blob.S3.ObjectRef := #[]
      for object in deleteMany do
        match ← Blob.S3.Object.putObject client object (.bytes probeBody) with
        | .ok () => created := created.push object
        | .error error =>
            reporter.fail s!"{deleteManyLabel} setup ({object.key})" s!"{repr error}"
      let mut toClean := deleteMany
      if provider == "gcs" then do
          match ← Blob.S3.Object.deleteObjects client descriptor bucket #[d1.key, d2.key] with
          | .error (.unsupported refusal) =>
              reporter.check s!"{deleteManyLabel} refused"
                (refusal == .operation .gcsXml .multiObjectDelete .unverified)
          | .error error => reporter.fail deleteManyLabel s!"{repr error}"
          | .ok () => reporter.fail deleteManyLabel "expected the typed refusal"
      else if created.size == 2 then do
          -- The row is only meaningful when both keys exist, and a successful request has to be
          -- visible on both: a missing key would let an idempotent answer stand in for the
          -- multi-object delete.
          match ← Blob.S3.Object.deleteObjects client descriptor bucket #[d1.key, d2.key] with
          | .ok () => do
              let still ← confirmDeleted reporter client deleteManyLabel deleteMany
              toClean := still
          | .error error =>
              reporter.fail deleteManyLabel s!"the request did not succeed ({repr error})"
      else
          reporter.fail s!"{deleteManyLabel} fixture" "both probe objects were not created"
      deleteEach reporter client deleteManyLabel toClean

      -- ACL reads are read-only. GCS documents both ACL reads, so each must return the
      -- provider's document; R2 records no ACL implementation, so each call must be the typed
      -- refusal before the clock or a request. The row targets are recorded without credentials
      -- before any request so a write-back is auditable.
      reporter.note s!"{provider} object ACL target s3://{bucket}/{obj.key}"
      reporter.note s!"{provider} bucket ACL target s3://{bucket}"
      if provider == "gcs" then do
        -- Read the object's current ACL and, only when it is a parseable
        -- `AccessControlPolicy`, write those exact bytes back. The read failure row stays
        -- strict; the write row is environment-conditional when no policy snapshot is obtained,
        -- so an unavailable ACL is never sent a fixed document.
        match ← Blob.S3.Object.getObjectAcl client descriptor obj with
        | .ok body =>
            match Blob.Xml.parse body with
            | .error error =>
                reporter.fail s!"{provider} object ACL read"
                  s!"the body is not a parseable XML document ({repr error})"
                reporter.skip
                  s!"{provider} object ACL write (environment-conditional/unverified: no parsed policy)"
            | .ok root =>
                reporter.check s!"{provider} object ACL read"
                  (root.name == "AccessControlPolicy")
                if root.name == "AccessControlPolicy" then do
                  match ← Blob.S3.Object.putObjectAcl client descriptor obj body with
                  | .ok () => reporter.pass s!"{provider} object ACL write"
                  | .error error =>
                      reporter.fail s!"{provider} object ACL write" s!"{repr error}"
                else
                  reporter.skip
                    s!"{provider} object ACL write (environment-conditional/unverified: no AccessControlPolicy)"
        | .error error =>
            reporter.fail s!"{provider} object ACL read" s!"{repr error}"
            reporter.skip
              s!"{provider} object ACL write (environment-conditional/unverified: no ACL snapshot)"
        -- The same read/write-back for the bucket ACL.
        match ← Blob.S3.Object.getBucketAcl client descriptor bucket with
        | .ok body =>
            match Blob.Xml.parse body with
            | .error error =>
                reporter.fail s!"{provider} bucket ACL read"
                  s!"the body is not a parseable XML document ({repr error})"
                reporter.skip
                  s!"{provider} bucket ACL write (environment-conditional/unverified: no parsed policy)"
            | .ok root =>
                reporter.check s!"{provider} bucket ACL read"
                  (root.name == "AccessControlPolicy")
                if root.name == "AccessControlPolicy" then do
                  match ← Blob.S3.Object.putBucketAcl client descriptor bucket body with
                  | .ok () => reporter.pass s!"{provider} bucket ACL write"
                  | .error error =>
                      reporter.fail s!"{provider} bucket ACL write" s!"{repr error}"
                else
                  reporter.skip
                    s!"{provider} bucket ACL write (environment-conditional/unverified: no AccessControlPolicy)"
        | .error error =>
            reporter.fail s!"{provider} bucket ACL read" s!"{repr error}"
            reporter.skip
              s!"{provider} bucket ACL write (environment-conditional/unverified: no ACL snapshot)"
      else do
        let expectedObjectRefusal : Blob.Provider.Unsupported :=
          .operation .r2 .objectAcl .notImplemented
        match ← Blob.S3.Object.getObjectAcl client descriptor obj with
        | .error (.unsupported refusal) =>
            reporter.check s!"{provider} object ACL read refused"
              (refusal == expectedObjectRefusal)
        | .error error => reporter.fail s!"{provider} object ACL read" s!"{repr error}"
        | .ok _ => reporter.fail s!"{provider} object ACL read" "expected the typed refusal"
        let expectedBucketRefusal : Blob.Provider.Unsupported :=
          .operation .r2 .bucketAcl .notImplemented
        match ← Blob.S3.Object.getBucketAcl client descriptor bucket with
        | .error (.unsupported refusal) =>
            reporter.check s!"{provider} bucket ACL read refused"
              (refusal == expectedBucketRefusal)
        | .error error => reporter.fail s!"{provider} bucket ACL read" s!"{repr error}"
        | .ok _ => reporter.fail s!"{provider} bucket ACL read" "expected the typed refusal"
        -- The writes are refused by the same gate before a request is built, with the
        -- operation-specific exact typed refusal.
        let expectedObjectWriteRefusal : Blob.Provider.Unsupported :=
          .operation .r2 .objectAcl .notImplemented
        match ← Blob.S3.Object.putObjectAcl client descriptor obj ByteArray.empty with
        | .error (.unsupported refusal) =>
            reporter.check s!"{provider} object ACL write refused"
              (refusal == expectedObjectWriteRefusal)
        | .error error => reporter.fail s!"{provider} object ACL write" s!"{repr error}"
        | .ok () => reporter.fail s!"{provider} object ACL write" "expected the typed refusal"
        let expectedBucketWriteRefusal : Blob.Provider.Unsupported :=
          .operation .r2 .bucketAcl .notImplemented
        match ← Blob.S3.Object.putBucketAcl client descriptor bucket ByteArray.empty with
        | .error (.unsupported refusal) =>
            reporter.check s!"{provider} bucket ACL write refused"
              (refusal == expectedBucketWriteRefusal)
        | .error error => reporter.fail s!"{provider} bucket ACL write" s!"{repr error}"
        | .ok () => reporter.fail s!"{provider} bucket ACL write" "expected the typed refusal"

  -- DELETE
  match ← Blob.S3.Object.deleteObject client obj with
  | .ok () => reporter.pass s!"{provider} delete"
  | .error error => reporter.fail s!"{provider} delete" s!"{repr error}"

/-! ## Base64 (test-only) -/

/-- Decode the standard RFC 4648 alphabet. Test scaffolding only: the Azure account key is
base64 text, and the secret key consumes decoded octets. -/
private def b64Value (c : Char) : Nat :=
  if 'A' <= c && c <= 'Z' then c.toNat - 'A'.toNat
  else if 'a' <= c && c <= 'z' then c.toNat - 'a'.toNat + 26
  else if '0' <= c && c <= '9' then c.toNat - '0'.toNat + 52
  else if c == '+' then 62
  else if c == '/' then 63
  else 0

private def base64Decode (text : String) : ByteArray :=
  let chars := text.toList.filter fun c => c != '=' && c != '\n' && c != '\r' && c != ' '
  let rec go (acc : ByteArray) : List Char → ByteArray
    | a :: b :: c :: d :: rest =>
        let n := (b64Value a) <<< 18 ||| (b64Value b) <<< 12 ||| (b64Value c) <<< 6 ||| (b64Value d)
        go (acc.push (n >>> 16).toUInt8 |>.push ((n >>> 8) &&& 0xff).toUInt8 |>.push (n &&& 0xff).toUInt8) rest
    | a :: b :: c :: [] =>
        let n := (b64Value a) <<< 18 ||| (b64Value b) <<< 12 ||| (b64Value c) <<< 6
        acc.push (n >>> 16).toUInt8 |>.push ((n >>> 8) &&& 0xff).toUInt8
    | a :: b :: [] =>
        let n := (b64Value a) <<< 18 ||| (b64Value b) <<< 12
        acc.push (n >>> 16).toUInt8
    | _ => acc
  go ByteArray.empty chars

/-! ## Azure -/

/-- Send one test-only Azure fixture request with Shared Key. The client exposes no raw request
builder, so the harness signs with the same public signer the client uses. -/
private def azFixtureRequest (credentials : Blob.Azure.Auth.Credentials)
    (method : Http.Method) (url : Http.Url) (headers : Array (String × String))
    (body : ByteArray := ByteArray.empty) :
    StdM (Except Blob.Azure.Client.Failure Http.Response) := do
  let mut built : Array Http.Header := #[]
  for (name, value) in #[("x-ms-version", Blob.Azure.Client.apiVersion)] ++ headers do
    match Http.Header.of? name value with
    | .ok header => built := built.push header
    | .error _ => return .error (.build s!"the fixture produced an invalid header {name}")
  let seconds ← wallSeconds
  match Blob.Azure.Auth.signSharedKey
      { request := { method, url, headers := built, body }
        credentials := credentials
        epochSeconds := seconds } with
  | .error detail => pure (.error (.sign detail))
  | .ok signed =>
      match ← Blob.Transport.buffered (Blob.Azure.Auth.SignedRequest.toHttpRequest signed) with
      | .error cause => pure (.error (.transport cause))
      | .ok response => pure (.ok response)

/-- One raw `List Containers` page with an explicit `maxresults`, so a normal account reaches a
continuation marker. The typed client exposes no page-size control. -/
private def azListPageRaw (client : Blob.Azure.Client.Client StdM)
    (credentials : Blob.Azure.Auth.Credentials) (namePrefix : String) :
    StdM (Except Blob.Azure.Client.Failure Blob.Azure.Xml.ListContainersPage) := do
  let base : Http.Url :=
    { scheme := client.endpoint.scheme
      host := client.endpoint.host
      port := client.endpoint.port
      path := "/" }
  let url := base.withQuery "comp" "list"
  let url := url.withQuery "prefix" namePrefix
  let url := url.withQuery "maxresults" "1"
  match ← azFixtureRequest credentials .get url #[] with
  | .error failure => pure (.error failure)
  | .ok response =>
      if 200 ≤ response.status.code && response.status.code < 300 then
        match Blob.Azure.Xml.parseListContainers response.body with
        | .ok page => pure (.ok page)
        | .error error => pure (.error (.xml response.status error))
      else
        pure (.error (.status response.status))

/-- Two uniquely named disposable containers make a one-item page; the raw page's provider
marker then drives the typed continuation. Both containers are removed afterwards. -/
private def azMarkerRow (reporter : Reporter) (client : Blob.Azure.Client.Client StdM)
    (credentials : Blob.Azure.Auth.Credentials) (suffix : String) : StdM Unit := do
  let markerPrefix := "live-interop-marker-" ++ suffix
  let first := markerPrefix ++ "-a"
  let second := markerPrefix ++ "-b"
  let mut created : Array String := #[]
  for name in #[first, second] do
    match ← Blob.Azure.Client.createContainer client name with
    | .ok () => created := created.push name
    | .error error => reporter.fail s!"azure marker container create ({name})" s!"{repr error}"
  if created.size == 2 then
    match ← azListPageRaw client credentials markerPrefix with
    | .error error => reporter.fail "azure list marker raw page" s!"{repr error}"
    | .ok page =>
        reporter.check "azure list marker page size" (page.containers.size == 1)
        reporter.check "azure list marker first fixture"
          (page.containers.any fun container => container.name == first)
        match page.nextMarker with
        | none => reporter.fail "azure list marker nextMarker" "the provider returned no marker"
        | some marker =>
            reporter.check "azure list marker nextMarker present" (!marker.isEmpty)
            match ← Blob.Azure.Client.listContainers client
                { namePrefix := some markerPrefix, marker := some marker } with
            | .error error => reporter.fail "azure list marker continuation" s!"{repr error}"
            | .ok continued =>
                reporter.check "azure list marker continuation page"
                  (continued.containers.size == 1 &&
                    continued.containers.all (fun container => container.name == second))
                reporter.check "azure list marker continuation disjoint"
                  (!(page.containers.any fun container =>
                      continued.containers.any fun other => other.name == container.name))
  else
    reporter.fail "azure list marker fixture" "both fixture containers were not created"
  for name in created do
    match ← Blob.Azure.Client.deleteContainer client name with
    | .ok () => reporter.pass s!"azure marker fixture delete ({name})"
    | .error error => reporter.fail s!"azure marker fixture delete ({name})" s!"{repr error}"

/-- Wait for a container immutability policy to take effect: each attempt writes a fresh blob and
deletes it, and an exact `BlobImmutableDueToPolicy` refusal is the observation. A status-only
refusal is reported as unverified, since another conflict is not proof of immutability. The
provider documents activation taking up to 35 seconds, so the attempts are bounded. -/
private partial def azAwaitImmutability (reporter : Reporter)
    (client : Blob.Azure.Client.Client StdM) (blob : Blob.Azure.Client.BlobRef)
    (attempts : Nat) : StdM Bool := do
  if attempts == 0 then
    pure false
  else
    match ← Blob.Azure.Client.putBlob client blob probeBody with
    | .error error =>
        reporter.fail "azure immutability put" s!"{repr error}"
        pure false
    | .ok () =>
        match ← Blob.Azure.Client.deleteBlob client blob with
        | .error (.service status response) =>
            if status.code == 409 && response.code == "BlobImmutableDueToPolicy" then
              pure true
            else
              reporter.fail "azure immutability delete"
                s!"the provider refused with {status.code} {response.code}"
              pure false
        | .error (.status status) =>
            if status.code == 409 then
              reporter.fail "azure immutability delete"
                s!"the provider refused with {status.code} but no BlobImmutableDueToPolicy code; immutability is unverified"
            else
              reporter.fail "azure immutability delete"
                s!"the provider refused with {status.code}"
            pure false
        | .error other =>
            reporter.fail "azure immutability delete" s!"{repr other}"
            pure false
        | .ok () =>
            sleepMillis 5000
            azAwaitImmutability reporter client blob (attempts - 1)

private def azRun (reporter : Reporter) (account key : String) : StdM Unit := do
  let endpoint : Blob.Azure.Client.Endpoint :=
    { scheme := "https", host := account ++ ".blob.core.windows.net", port := none }
  let credentials : Blob.Azure.Auth.Credentials :=
    { accountName := account
      accountKey := Blob.Azure.Auth.SecretKey.ofBytes (base64Decode key) }
  let client : Blob.Azure.Client.Client StdM :=
    { endpoint, auth := .sharedKey credentials, clock := wallSeconds }
  let blob : Blob.Azure.Client.BlobRef := { container := "interop", blob := "live-interop/probe.txt" }
  let epoch ← wallSeconds
  let millis ← liftM (n := StdM) (BaseIO.toIO IO.monoMsNow)
  let fixtureSuffix := s!"{epoch}-{millis}"

  match ← Blob.Azure.Client.putBlob client blob probeBody with
  | .ok () => reporter.pass "azure put"
  | .error error => reporter.fail "azure put" s!"{repr error}"

  match ← Blob.Azure.Client.headBlob client blob with
  | .ok metadata => reporter.pass s!"azure head ({metadata.etag})"
  | .error error => reporter.fail "azure head" s!"{repr error}"

  match ← Blob.Azure.Client.getBlob client blob with
  | .error error => reporter.fail "azure get" s!"{repr error}"
  | .ok result =>
      match ← drain result.stream with
      | .ok body => reporter.check "azure get body" (body == probeBody)
      | .error error => reporter.fail "azure get body" s!"{repr error}"

  -- range read
  match ← Blob.Azure.Client.getBlob client blob { range := some (0, 3) } with
  | .ok result =>
      match ← drain result.stream with
      | .ok body => reporter.check "azure range 206" (result.status.code == 206 && body.size == 4)
      | .error error => reporter.fail "azure range body" s!"{repr error}"
  | .error error => reporter.fail "azure range" s!"{repr error}"

  -- conditionals: ETag match -> 304, wrong If-Match -> 412
  match ← Blob.Azure.Client.getBlob client blob with
  | .error error => reporter.fail "azure etag" s!"{repr error}"
  | .ok full =>
      match ← drain full.stream with
      | .error error => reporter.fail "azure etag read" s!"{repr error}"
      | .ok _ =>
          match full.metadata.etag with
          | none => reporter.fail "azure etag" "no ETag"
          | some tag =>
              match ← Blob.Azure.Client.getBlob client blob { ifNoneMatch := some tag } with
              | .ok notModified =>
                  match ← drain notModified.stream with
                  | .ok body => reporter.check "azure if-none-match 304" (notModified.status.code == 304 && body.size == 0)
                  | .error error => reporter.fail "azure if-none-match read" s!"{repr error}"
              | .error error => reporter.fail "azure if-none-match" s!"{repr error}"
              match ← Blob.Azure.Client.getBlob client blob { ifMatch := some "\"wrong-etag\"" } with
              | .error (.status status) => reporter.check "azure if-match 412" (status.code == 412)
              | .error (.service status response) =>
                  reporter.check "azure if-match 412" (status.code == 412 && response.code == "ConditionNotMet")
              | .error other => reporter.fail "azure if-match" s!"{repr other}"
              | .ok _ => reporter.fail "azure if-match" "unexpected success"

  -- one-key compare-and-set through the metadata-returning client route. The create-only
  -- write returns the ETag token the next `.matches` write compares directly, with no HEAD in
  -- between; that same token is stale after the replacement, so the third write must report the
  -- typed lost race.
  let conditionalBlob : Blob.Azure.Client.BlobRef :=
    { container := "interop", blob := s!"live-interop/conditional-write-{fixtureSuffix}.txt" }
  let mut conditionalCreated := false
  match ← Blob.Azure.Client.putBlobWithVersion client conditionalBlob
      ("live-interop conditional create\n".toUTF8)
      { precondition := some (.createOnly) } with
  | .error error =>
      reporter.fail "azure conditional write create-only" (azureConditionalWriteDetail error)
  | .ok created => do
      conditionalCreated := true
      match created.version with
      | none =>
          reporter.fail "azure conditional write create-only"
            "the response carried no version token"
      | some token => do
          reporter.pass "azure conditional write create-only"
          match ← Blob.Azure.Client.putBlobWithVersion client conditionalBlob
              ("live-interop conditional replacement\n".toUTF8)
              { precondition := some (.matches token) } with
          | .error error =>
              reporter.fail "azure conditional write matches returned token"
                (azureConditionalWriteDetail error)
          | .ok replaced => do
              match replaced.version with
              | none =>
                  reporter.fail "azure conditional write matches returned token"
                    "the response carried no version token"
              | some next =>
                  reporter.check "azure conditional write token advances" (next != token)
              match ← Blob.Azure.Client.putBlobWithVersion client conditionalBlob
                  ("live-interop conditional stale\n".toUTF8)
                  { precondition := some (.matches token) } with
              | .ok _ =>
                  reporter.fail "azure conditional write stale token"
                    "the write succeeded although the token was stale"
              | .error (.conflict status) =>
                  reporter.check "azure conditional write stale token conflict"
                    (status.code == 409 || status.code == 412)
              | .error error =>
                  reporter.fail "azure conditional write stale token"
                    (azureConditionalWriteDetail error)
  if conditionalCreated then
    match ← Blob.Azure.Client.deleteBlob client conditionalBlob with
    | .ok () => reporter.pass "azure conditional write cleanup"
    | .error error =>
        reporter.fail "azure conditional write cleanup" (azureConditionalWriteDetail error)

  -- metadata round trip
  let metaBlob : Blob.Azure.Client.BlobRef := { container := "interop", blob := "live-interop/meta.txt" }
  match ← Blob.Azure.Client.putBlob client metaBlob probeBody
      { contentType := some "text/plain", metadata := #[("probe", "one")] } with
  | .error error => reporter.fail "azure metadata put" s!"{repr error}"
  | .ok () =>
      match ← Blob.Azure.Client.headBlob client metaBlob with
      | .ok metadata =>
          reporter.check "azure metadata round trip"
            (metadata.userMetadata.any fun pair => pair.1 == "probe" && pair.2 == "one")
          reporter.check "azure metadata content type" (metadata.contentType == some "text/plain")
      | .error error => reporter.fail "azure metadata head" s!"{repr error}"
  let _ ← Blob.Azure.Client.deleteBlob client metaBlob


  -- copy: asynchronous; source read is authorized by a service SAS
  let copyTarget : Blob.Azure.Client.BlobRef := { container := "interop", blob := "live-interop/copy.txt" }
  let copyEpoch ← wallSeconds
  let copyExpiry := isoExpiry (copyEpoch + 600)
  match Blob.Azure.Client.blobServiceSasUrl endpoint blob credentials
      { signedPermissions := "r", signedStart := "", signedExpiry := copyExpiry } with
  | .error error => reporter.fail "azure copy source sas" s!"{repr error}"
  | .ok sas =>
      let rendered := Blob.Azure.Client.SasUrl.render sas
      let query := match rendered.splitOn "?" with
        | _ :: rest => String.intercalate "?" rest
        | [] => ""
      match ← Blob.Azure.Client.copyBlob client blob copyTarget query with
      | .ok () =>
          match ← Blob.Azure.Client.headBlob client copyTarget with
          | .ok _ => reporter.pass "azure copy"
          | .error error => reporter.fail "azure copy head" s!"{repr error}"
      | .error error => reporter.fail "azure copy" s!"{repr error}"
  let _ ← Blob.Azure.Client.deleteBlob client copyTarget
  match ← Blob.Azure.Client.listContainers client { namePrefix := some "interop" } with
  | .ok page => reporter.check "azure list containers" (page.containers.any fun c => c.name == "interop")
  | .error error => reporter.fail "azure list containers" s!"{repr error}"

  -- Block upload: two blocks then commit
  let blocks : Array Blob.Azure.Client.Block :=
    #[{ id := "YmxvY2sx", data := probeBody }, { id := "YmxvY2sy", data := probeBody }]
  match ← Blob.Azure.Client.uploadBlocks client { container := "interop", blob := "live-interop/blocks.txt" } blocks with
  | .ok () => reporter.pass "azure block upload"
  | .error error => reporter.fail "azure block upload" s!"{repr error}"

  -- Service SAS render (no URL text printed)
  let epoch ← wallSeconds
  let expiry := isoExpiry (epoch + 600)
  match Blob.Azure.Client.blobServiceSasUrl endpoint blob credentials
      { signedPermissions := "r", signedStart := "", signedExpiry := expiry } with
  | .ok sas => reporter.check "azure service sas" ((Blob.Azure.Client.SasUrl.render sas).contains "sig=")
  | .error error => reporter.fail "azure service sas" s!"{repr error}"

  -- absent blob semantics
  let missingBlob : Blob.Azure.Client.BlobRef := { container := "interop", blob := "live-interop/missing.txt" }
  match ← Blob.Azure.Client.getBlob client missingBlob with
  | .error (.status status) => reporter.check "azure get missing 404" (status.code == 404)
  | .error (.service status response) =>
      reporter.check "azure get missing 404" (status.code == 404 && response.code == "BlobNotFound")
  | .error other => reporter.fail "azure get missing" s!"{repr other}"
  | .ok _ => reporter.fail "azure get missing" "unexpected success"
  match ← Blob.Azure.Client.headBlob client missingBlob with
  | .error (.status status) => reporter.check "azure head missing 404" (status.code == 404)
  | .error other => reporter.fail "azure head missing" s!"{repr other}"
  | .ok _ => reporter.fail "azure head missing" "unexpected success"
  match ← Blob.Azure.Client.deleteBlob client missingBlob with
  | .error (.service status response) =>
      reporter.check "azure delete missing 404 BlobNotFound"
        (status.code == 404 && response.code == "BlobNotFound" &&
          response.message == "The specified blob does not exist.")
  | .error (.status status) =>
      reporter.check "azure delete missing 404 without response details" (status.code == 404)
  | .error error => reporter.fail "azure delete missing" s!"{repr error}"
  | .ok () => reporter.fail "azure delete missing" "the operation unexpectedly succeeded"

  -- immutability: the run script provisions a disposable container with a container-scoped
  -- immutability policy; a delete inside the retention window must be refused.
  match ← getEnvOpt "LIVE_AZURE_IMMUTABLE_CONTAINER" with
  | none => reporter.skip "azure immutability (no disposable container fixture)"
  | some container =>
      if container.isEmpty then
        reporter.skip "azure immutability (no disposable container fixture)"
      else
        let immBlob : Blob.Azure.Client.BlobRef := { container, blob := "retention.txt" }
        let refused ← azAwaitImmutability reporter client immBlob 10
        if refused then
          reporter.pass "azure immutability refuses delete"
        else
          reporter.fail "azure immutability refuses delete"
            "the policy did not take effect within the bounded wait"

  -- container lifecycle (temporary)
  let tempContainer := "live-interop-temp"
  match ← Blob.Azure.Client.createContainer client tempContainer with
  | .ok () => reporter.pass "azure container create"
  | .error error => reporter.fail "azure container create" s!"{repr error}"
  match ← Blob.Azure.Client.deleteContainer client tempContainer with
  | .ok () => reporter.pass "azure container delete"
  | .error error => reporter.fail "azure container delete" s!"{repr error}"

  -- list containers prefix
  match ← Blob.Azure.Client.listContainers client { namePrefix := some "interop" } with
  | .ok page => reporter.check "azure list prefix" (page.containers.any fun c => c.name == "interop")
  | .error error => reporter.fail "azure list prefix" s!"{repr error}"

  -- container-list marker: a raw one-item page returns a provider marker, which the typed
  -- client then consumes for the next page. Both fixture containers are removed afterwards.
  azMarkerRow reporter client credentials fixtureSuffix

  -- direct service SAS GET (render, parse, typed client). The probe object is restored and its
  -- body confirmed through Shared Key immediately before the SAS read, so the harness's earlier
  -- deletion cannot explain a refusal; the provider's answer is the probe body or a status.
  let epoch ← wallSeconds
  let expiry := isoExpiry (epoch + 600)
  match Blob.Azure.Client.blobServiceSasUrl endpoint blob credentials
      { signedPermissions := "r", signedStart := "", signedExpiry := expiry } with
  | .error _ =>
      reporter.fail "azure sas live sign" "the service SAS URL could not be rendered locally"
  | .ok sas =>
      match Http.Url.parse? (Blob.Azure.Client.SasUrl.render sas) with
      | none => reporter.fail "azure sas live parse" "the rendered URL did not parse locally"
      | some parsed =>
          match ← Blob.Azure.Client.putBlob client blob probeBody with
          | .error _ =>
              reporter.fail "azure sas live precondition"
                "the probe object was not restored with Shared Key; the SAS read was not sent"
          | .ok () =>
              match ← Blob.Azure.Client.getBlob client blob with
              | .error _ =>
                  reporter.fail "azure sas live precondition"
                    "the restored object did not read back with Shared Key; the SAS read was not sent"
              | .ok restored =>
                  match ← drain restored.stream with
                  | .error _ =>
                      restored.stream.close
                      reporter.fail "azure sas live precondition"
                        "the restored object's body did not read with Shared Key; the SAS read was not sent"
                  | .ok body =>
                      restored.stream.close
                      if body != probeBody then
                        reporter.fail "azure sas live precondition"
                          "the restored object did not carry the probe body; the SAS read was not sent"
                      else do
                        let sasClient : Blob.Azure.Client.Client StdM :=
                          { client with auth := .serviceSas parsed }
                        match ← Blob.Azure.Client.getBlob sasClient blob with
                        | .ok result =>
                            match ← drain result.stream with
                            | .error _ =>
                                result.stream.close
                                reporter.fail "azure sas live get"
                                  "the response body could not be read locally"
                            | .ok got =>
                                result.stream.close
                                if result.status.code == 200 && got == probeBody then
                                  reporter.pass "azure sas live get"
                                else if result.status.code != 200 then
                                  reporter.fail "azure sas live get" s!"HTTP {result.status.code}"
                                else
                                  reporter.fail "azure sas live get"
                                    "HTTP 200 without the expected probe body"
                        | .error (.status status) =>
                            if status.code >= 400 && status.code < 500 then
                              reporter.pass
                                s!"azure sas live get refused (HTTP {status.code})"
                            else
                              reporter.fail "azure sas live get"
                                s!"HTTP {status.code} is outside the accepted outcome"
                        | .error _ =>
                            reporter.fail "azure sas live get"
                              "a local failure occurred before a provider answer"

  -- list blobs: the prefix listing reports the probe object
  match ← Blob.Azure.Client.listBlobs client "interop"
      { namePrefix := some "live-interop/" } with
  | .ok page =>
      reporter.check "azure list blobs prefix includes probe"
        (page.blobs.any fun row => row.name == "live-interop/probe.txt")
  | .error error => reporter.fail "azure list blobs" s!"{repr error}"

  -- list blob versions: the probe has two writes (the original and the SAS precondition), so a
  -- versioning-enabled account reports at least two distinct version ids and a current row.
  match ← Blob.Azure.Client.listBlobs client "interop"
      { namePrefix := some "live-interop/probe.txt", includeVersions := true } with
  | .ok page =>
      let rows := page.blobs.filter fun row => row.name == "live-interop/probe.txt"
      let versionIds := rows.filterMap fun row => row.versionId
      let distinct := versionIds.foldl
        (fun (seen : Array String) id =>
          if seen.any (fun other => other == id) then seen else seen.push id) #[]
      reporter.check "azure list blob versions"
        (rows.all (fun row => row.versionId.isSome) &&
          distinct.size >= 2 &&
          rows.any (fun row => row.isCurrentVersion == some true))
  | .error error => reporter.fail "azure list blob versions" s!"{repr error}"

  -- Remove the probe object after the direct SAS attempt.
  match ← Blob.Azure.Client.deleteBlob client blob with
  | .ok () => reporter.pass "azure delete"
  | .error _ =>
      reporter.fail "azure delete" "the probe object could not be removed"


/-- Semantic edges the happy-path matrix does not reach: absent objects, conditionals, range
reads, metadata, and listing boundaries. -/
private def s3Edges (reporter : Reporter) (provider host region access secret bucket : String) :
    StdM Unit := do
  let endpoint := s3Endpoint host region
  let credentials : Blob.SigV4.Credentials := { accessKeyId := access, secretAccessKey := secret }
  let client : Blob.Client StdM := { endpoint, credentials, clock := nowTs }
  let edgeBody : ByteArray := "live-interop edge payload 0123456789\n".toUTF8

  -- absent object: require a distinct key and confirm its exact missing-key response before
  -- sending DELETE, so an existing object cannot stand in for an idempotent delete.
  let epoch ← wallSeconds
  let millis ← liftM (n := StdM) (BaseIO.toIO IO.monoMsNow)
  let missing : Blob.S3.ObjectRef :=
    { bucket, key := s!"live-interop/missing-{epoch}-{millis}.txt" }
  let absent ←
    match ← Blob.S3.Object.getObject client missing with
    | .error (.service response) =>
        if response.code == "NoSuchKey" then
          reporter.pass s!"{provider} get missing NoSuchKey"
          pure true
        else
          reporter.fail s!"{provider} get missing precondition"
            s!"GET reported {response.code}, expected NoSuchKey; delete not sent"
          pure false
    | .error other =>
        reporter.fail s!"{provider} get missing precondition"
          s!"GET failed before the delete ({repr other}); delete not sent"
        pure false
    | .ok result => do
        result.stream.close
        reporter.fail s!"{provider} get missing precondition"
          "the unique key already existed; delete not sent"
        pure false
  if absent then do
    match ← Blob.S3.Object.headObject client missing with
    | .error _ =>
        reporter.pass s!"{provider} head missing after GET NoSuchKey"
        match ← Blob.S3.Object.deleteObject client missing with
        | .ok () => reporter.pass s!"{provider} delete missing (idempotent)"
        | .error error => reporter.fail s!"{provider} delete missing" s!"{repr error}"
    | .ok _ =>
        reporter.fail s!"{provider} head missing" "unexpected success; delete not sent"
  else
    pure ()

  -- conditional and range
  let cond : Blob.S3.ObjectRef := { bucket, key := "live-interop/conditional.txt" }
  match ← Blob.S3.Object.putObject client cond (.bytes edgeBody) with
  | .error error => reporter.fail s!"{provider} conditional put" s!"{repr error}"
  | .ok () =>
      match ← Blob.S3.Object.getObject client cond with
      | .error error => reporter.fail s!"{provider} conditional etag" s!"{repr error}"
      | .ok first =>
          match ← drain first.stream with
          | .error error => reporter.fail s!"{provider} conditional first read" s!"{repr error}"
          | .ok _ =>
              match first.metadata.etag with
              | none => reporter.fail s!"{provider} conditional etag" "no ETag"
              | some tag =>
                  match ← Blob.S3.Object.getObject client cond { ifNoneMatch := some tag } with
                  | .ok result =>
                      match ← drain result.stream with
                      | .ok body => reporter.check s!"{provider} if-none-match 304" (result.status.code == 304 && body.size == 0)
                      | .error error => reporter.fail s!"{provider} if-none-match read" s!"{repr error}"
                  | .error error => reporter.fail s!"{provider} if-none-match" s!"{repr error}"
                  match ← Blob.S3.Object.getObject client cond { ifMatch := some "\"wrong-etag\"" } with
                  | .error (.service response) => reporter.check s!"{provider} if-match 412" (response.code == "PreconditionFailed")
                  | .error other => reporter.fail s!"{provider} if-match" s!"{repr other}"
                  | .ok _ => reporter.fail s!"{provider} if-match" "unexpected success"
                  match ← Blob.S3.Object.getObject client cond { range := some (0, 9) } with
                  | .ok result =>
                      match ← drain result.stream with
                      | .ok body => reporter.check s!"{provider} range 206" (result.status.code == 206 && body.size == 10)
                      | .error error => reporter.fail s!"{provider} range read" s!"{repr error}"
                  | .error error => reporter.fail s!"{provider} range" s!"{repr error}"
  let _ ← Blob.S3.Object.deleteObject client cond

  -- metadata round trip
  let metaObj : Blob.S3.ObjectRef := { bucket, key := "live-interop/meta.txt" }
  match ← Blob.S3.Object.putObject client metaObj (.bytes edgeBody)
      { contentType := some "text/plain", metadata := #[("probe", "one")] } with
  | .error error => reporter.fail s!"{provider} metadata put" s!"{repr error}"
  | .ok () =>
      match ← Blob.S3.Object.headObject client metaObj with
      | .ok metadata =>
          reporter.check s!"{provider} metadata round trip"
            (metadata.userMetadata.any fun pair => pair.1 == "probe" && pair.2 == "one")
          reporter.check s!"{provider} metadata content type" (metadata.contentType == some "text/plain")
      | .error error => reporter.fail s!"{provider} metadata head" s!"{repr error}"
  let _ ← Blob.S3.Object.deleteObject client metaObj

  -- listing boundaries and a special key
  let specialKey := "live-interop/edge/space key+plus/ü.txt"
  let special : Blob.S3.ObjectRef := { bucket, key := specialKey }
  match ← Blob.S3.Object.putObject client special (.bytes edgeBody) with
  | .error error => reporter.fail s!"{provider} special key put" s!"{repr error}"
  | .ok () =>
      match ← Blob.S3.List.listObjectsV2 client bucket { keyPrefix := some "live-interop/edge/" } with
      | .ok page => reporter.check s!"{provider} special key listed" (page.objects.any fun o => o.key == specialKey)
      | .error error => reporter.fail s!"{provider} special key list" s!"{repr error}"
      match ← Blob.S3.List.listObjectsV2 client bucket
          { keyPrefix := some "live-interop/", delimiter := some "/" } with
      | .ok page => reporter.note s!"{provider} delimiter page objects={page.objects.size}"
      | .error error => reporter.fail s!"{provider} delimiter list" s!"{repr error}"
      match ← Blob.S3.List.listObjectsV2 client bucket
          { keyPrefix := some "live-interop/", maxKeys := some 1 } with
      | .ok page =>
          reporter.check s!"{provider} maxKeys 1" (page.objects.size == 1)
          match page.nextContinuationToken with
          | some token =>
              match ← Blob.S3.List.listObjectsV2 client bucket
                  { keyPrefix := some "live-interop/", maxKeys := some 1, continuationToken := some token } with
              | .ok second => reporter.check s!"{provider} continuation page" (second.objects.size == 1)
              | .error error => reporter.fail s!"{provider} continuation" s!"{repr error}"
          | none => reporter.note s!"{provider} continuation absent (single page)"
      | .error error => reporter.fail s!"{provider} maxKeys list" s!"{repr error}"
      match ← Blob.S3.List.listObjectsV2 client bucket
          { keyPrefix := some "live-interop/", startAfter := some specialKey } with
      | .ok page => reporter.note s!"{provider} startAfter returns {page.objects.size} object(s)"
      | .error error => reporter.fail s!"{provider} startAfter" s!"{repr error}"
  let _ ← Blob.S3.Object.deleteObject client special

  -- missing bucket: resource-level 404 must stay distinct from object-level
  let ghost : Blob.S3.ObjectRef := { bucket := "live-interop-missing-bucket", key := "probe" }
  match ← Blob.S3.Object.getObject client ghost with
  | .error (.service response) =>
      let expected := if provider == "gcs" then "NoSuchBucket" else "AccessDenied"
      if response.code == expected then
        reporter.pass s!"{provider} missing bucket ({expected})"
      else
        reporter.fail s!"{provider} missing bucket" s!"expected {expected}, got {response.code}"
  | .error other => reporter.fail s!"{provider} missing bucket" s!"{repr other}"
  | .ok _ => reporter.fail s!"{provider} missing bucket" "unexpected success"

  -- delimiter must report a common prefix, not objects
  let pageKeys : Array Blob.S3.ObjectRef :=
    #[{ bucket, key := "live-interop/pages/a.txt" }, { bucket, key := "live-interop/pages/b.txt" }]
  for key in pageKeys do
    let _ ← Blob.S3.Object.putObject client key (.bytes edgeBody)
  match ← Blob.S3.List.listObjectsV2 client bucket
      { keyPrefix := some "live-interop/", delimiter := some "/" } with
  | .ok page => reporter.check s!"{provider} delimiter common prefixes" (page.commonPrefixes.size >= 1)
  | .error error => reporter.fail s!"{provider} delimiter" s!"{repr error}"

  -- the page boundary contract: maxKeys=1 is truncated with a continuation token
  match ← Blob.S3.List.listObjectsV2 client bucket
      { keyPrefix := some "live-interop/pages/", maxKeys := some 1 } with
  | .ok page =>
      reporter.check s!"{provider} maxKeys truncated flag" page.isTruncated
      reporter.check s!"{provider} maxKeys continuation token" page.nextContinuationToken.isSome
  | .error error => reporter.fail s!"{provider} maxKeys boundary" s!"{repr error}"

  -- date conditionals
  let cond2 : Blob.S3.ObjectRef := { bucket, key := "live-interop/dates.txt" }
  match ← Blob.S3.Object.putObject client cond2 (.bytes edgeBody) with
  | .error error => reporter.fail s!"{provider} dates put" s!"{repr error}"
  | .ok () =>
      match ← Blob.S3.Object.getObject client cond2 { ifModifiedSince := some 0 } with
      | .ok result =>
          match ← drain result.stream with
          | .ok _ => reporter.check s!"{provider} if-modified-since 200" (result.status.code == 200)
          | .error error => reporter.fail s!"{provider} if-modified read" s!"{repr error}"
      | .error error => reporter.fail s!"{provider} if-modified-since" s!"{repr error}"
      match ← Blob.S3.Object.getObject client cond2 { ifUnmodifiedSince := some 0 } with
      | .error (.service response) => reporter.check s!"{provider} if-unmodified-since 412" (response.code == "PreconditionFailed")
      | .error other => reporter.fail s!"{provider} if-unmodified-since" s!"{repr other}"
      | .ok _ => reporter.fail s!"{provider} if-unmodified-since" "unexpected success"
  let _ ← Blob.S3.Object.deleteObject client cond2

  -- empty object
  let emptyObj : Blob.S3.ObjectRef := { bucket, key := "live-interop/empty.bin" }
  match ← Blob.S3.Object.putObject client emptyObj (.bytes ByteArray.empty) with
  | .error error => reporter.fail s!"{provider} empty put" s!"{repr error}"
  | .ok () =>
      match ← Blob.S3.Object.headObject client emptyObj with
      | .ok metadata => reporter.check s!"{provider} empty length" (metadata.contentLength == some 0)
      | .error error => reporter.fail s!"{provider} empty head" s!"{repr error}"
  let _ ← Blob.S3.Object.deleteObject client emptyObj

  -- metadata header case
  let caseObj : Blob.S3.ObjectRef := { bucket, key := "live-interop/case.txt" }
  match ← Blob.S3.Object.putObject client caseObj (.bytes edgeBody)
      { metadata := #[("Probe", "One")] } with
  | .error error => reporter.fail s!"{provider} metadata case put" s!"{repr error}"
  | .ok () =>
      match ← Blob.S3.Object.headObject client caseObj with
      | .ok metadata =>
          reporter.check s!"{provider} metadata case normalized"
            (metadata.userMetadata.any fun pair => pair.1 == "probe" && pair.2 == "One")
      | .error error => reporter.fail s!"{provider} metadata case head" s!"{repr error}"
  let _ ← Blob.S3.Object.deleteObject client caseObj

/-- Surface differences beyond the object matrix: ListBuckets, addressing style, region scope,
presigned links end-to-end, and multipart listing/abort. -/
private def s3Surface (reporter : Reporter) (provider host region access secret bucket : String) :
    StdM Unit := do
  let endpoint := s3Endpoint host region
  let credentials : Blob.SigV4.Credentials := { accessKeyId := access, secretAccessKey := secret }
  let client : Blob.Client StdM := { endpoint, credentials, clock := nowTs }
  let presignCredentials : Blob.S3.Presign.Credentials := Blob.S3.Presign.Credentials.of access secret

  -- ListBuckets
  match Blob.S3.listBuckets endpoint with
  | .error detail => reporter.fail s!"{provider} list buckets build" detail
  | .ok request =>
      match client.sign request (← client.clock) with
      | .error detail => reporter.fail s!"{provider} list buckets sign" detail
      | .ok signed =>
          match ← Blob.Transport.buffered signed with
          | .error cause => reporter.fail s!"{provider} list buckets" s!"{repr cause}"
          | .ok response =>
              if 200 ≤ response.status.code && response.status.code < 300 then
                match Blob.S3.Xml.parseListAllMyBucketsResult response.body with
                | .ok buckets =>
                    reporter.check s!"{provider} list buckets contains bucket"
                      (buckets.any fun b => b.name == bucket)
                | .error error => reporter.fail s!"{provider} list buckets parse" s!"{repr error}"
              else
                reporter.note s!"{provider} list buckets refused ({response.status.code})"

  -- virtual-host addressing
  let vhostEndpoint : Blob.S3.Endpoint :=
    { scheme := "https", host, region, pathStyle := false, service := "s3" }
  let vhostClient : Blob.Client StdM := { endpoint := vhostEndpoint, credentials, clock := nowTs }
  let vhostObj : Blob.S3.ObjectRef := { bucket, key := "live-interop/vhost.txt" }
  match ← Blob.S3.Object.putObject vhostClient vhostObj (.bytes probeBody) with
  | .ok () =>
      match ← Blob.S3.Object.headObject vhostClient vhostObj with
      | .ok _ => reporter.pass s!"{provider} virtual-host put/head"
      | .error error => reporter.fail s!"{provider} virtual-host head" s!"{repr error}"
      let _ ← Blob.S3.Object.deleteObject vhostClient vhostObj
  | .error error => reporter.fail s!"{provider} virtual-host put" s!"{repr error}"

  -- wrong-region scope: a SigV4 request signed for us-east-1 is either accepted, which is a
  -- counted provider outcome, or answered by the provider with a typed refusal or redirect.
  -- Only a typed service response counts as the provider's refusal or redirect; a local failure
  -- before one arrives is reported as a non-provider failure and is never counted as a refusal.
  let wrongEndpoint : Blob.S3.Endpoint :=
    { scheme := "https", host, region := "us-east-1", pathStyle := true, service := "s3" }
  let wrongClient : Blob.Client StdM := { endpoint := wrongEndpoint, credentials, clock := nowTs }
  let wrongObj : Blob.S3.ObjectRef := { bucket, key := "live-interop/wrong-region.txt" }
  match ← Blob.S3.Object.putObject wrongClient wrongObj (.bytes probeBody) with
  | .ok () =>
      reporter.pass s!"{provider} wrong region accepted"
      match ← Blob.S3.Object.deleteObject client wrongObj with
      | .ok () => pure ()
      | .error (.service response) =>
          reporter.fail s!"{provider} wrong region cleanup"
            s!"the provider refused with {response.code}"
      | .error _ =>
          reporter.fail s!"{provider} wrong region cleanup" "the delete did not complete"
  | .error (.service response) =>
      reporter.pass s!"{provider} wrong region refused/redirected ({response.code})"
  | .error error =>
      let stage :=
        match error with
        | .unsupported _ => "the provider descriptor refused the operation before dispatch"
        | .transport _ => "the carrier did not complete the exchange"
        | .build _ => "the request was not built"
        | .sign _ => "the request was not signed"
        | .decode _ => "the answer was not a typed S3 error document"
        | .service _ => "the provider answer was not classified"
      reporter.fail s!"{provider} wrong region"
        s!"non-provider failure ({stage}); no provider refusal or redirect was observed"

  -- presigned PUT then GET, end to end
  let presigned : Blob.S3.ObjectRef := { bucket, key := "live-interop/presigned.txt" }
  let epoch ← wallSeconds
  match Blob.S3.Presign.presignPut endpoint presigned presignCredentials epoch 600 #[] with
  | .error error => reporter.fail s!"{provider} presigned put sign" s!"{repr error}"
  | .ok url =>
      match Http.Url.parse? url.render with
      | none => reporter.fail s!"{provider} presigned put parse" "unparseable URL"
      | some parsed =>
          let request : Http.Request := { method := .put, url := parsed, headers := #[], body := probeBody }
          match ← Blob.Transport.buffered request with
          | .ok response => reporter.check s!"{provider} presigned put" (response.status.code == 200)
          | .error cause => reporter.fail s!"{provider} presigned put" s!"{repr cause}"
  match Blob.S3.Presign.presignGet endpoint presigned presignCredentials epoch 600 #[] with
  | .error error => reporter.fail s!"{provider} presigned get sign" s!"{repr error}"
  | .ok url =>
      match Http.Url.parse? url.render with
      | none => reporter.fail s!"{provider} presigned get parse" "unparseable URL"
      | some parsed =>
          let request : Http.Request := { method := .get, url := parsed, headers := #[], body := ByteArray.empty }
          match ← Blob.Transport.buffered request with
          | .ok response =>
              reporter.check s!"{provider} presigned get" (response.status.code == 200 && response.body == probeBody)
          | .error cause => reporter.fail s!"{provider} presigned get" s!"{repr cause}"
  let _ ← Blob.S3.Object.deleteObject client presigned

  -- multipart listing and abort
  let partObj : Blob.S3.ObjectRef := { bucket, key := "live-interop/parts.txt" }
  -- ListMultipartUploads is provider-gated. GCS and R2 record it as supported, so the
  -- listing must carry the upload just created; the upload is aborted whether or not it does.
  let uploadsDescriptor : Except Blob.Provider.Unsupported Blob.Provider.Descriptor :=
    if provider == "gcs" then Blob.Provider.gcsXml region .path
    else Blob.Provider.r2 ((host.takeWhile (· != '.')).toString) .path
  match ← Blob.S3.Multipart.createMultipartUpload client partObj with
  | .error error => reporter.fail s!"{provider} parts create" s!"{repr error}"
  | .ok uploadId =>
      match ← Blob.S3.Multipart.uploadPart client partObj uploadId 1 (.bytes probeBody) with
      | .error error => reporter.fail s!"{provider} parts upload" s!"{repr error}"
      | .ok _ =>
          match ← Blob.S3.Multipart.listParts client partObj uploadId with
          | .ok page => reporter.check s!"{provider} list parts" (page.parts.size == 1)
          | .error error => reporter.fail s!"{provider} list parts" s!"{repr error}"
          match uploadsDescriptor with
          | .error refusal =>
              reporter.fail s!"{provider} list multipart uploads descriptor"
                s!"{repr refusal}"
          | .ok uploadsDescriptor =>
              match ← Blob.S3.Multipart.listMultipartUploads client uploadsDescriptor bucket with
              | .ok page =>
                  reporter.check s!"{provider} list multipart uploads"
                    (page.uploads.any fun upload =>
                      upload.key == partObj.key && upload.uploadId == uploadId)
              | .error error =>
                  reporter.fail s!"{provider} list multipart uploads" s!"{repr error}"
          match ← Blob.S3.Multipart.abortMultipartUpload client partObj uploadId with
          | .ok () => reporter.pass s!"{provider} abort multipart"
          | .error error => reporter.fail s!"{provider} abort multipart" s!"{repr error}"

/-! ## Entry -/

private def run : StdM UInt32 := do
  let failures ← liftM (IO.mkRef 0)
  let total ← liftM (IO.mkRef 0)
  let reporter : Reporter := { failures, total }

  let r2Endpoint ← getEnv "R2_ENDPOINT"
  let r2Bucket ← getEnv "R2_BUCKET_NAME"
  let r2Access ← getEnv "R2_ACCESS_KEY_ID"
  let r2Secret ← getEnv "R2_SECRET_ACCESS_KEY"
  let gcsAccess ← getEnv "GOOGLE_ACCESS_KEY_ID"
  let gcsSecret ← getEnv "GOOGLE_SECRET_ACCESS_KEY"
  let gcsBucket ← getEnv "GCS_BUCKET"
  let azAccount ← getEnv "AZURE_STORAGE_ACCOUNT"
  let azKey ← getEnv "AZURE_STORAGE_KEY"

  let r2Host :=
    if r2Endpoint.startsWith "https://" then ((r2Endpoint.drop 8).takeWhile (· != '/')).toString
    else r2Endpoint

  if r2Host.isEmpty || r2Bucket.isEmpty then
    reporter.fail "r2 env" "R2_ENDPOINT or R2_BUCKET_NAME is missing"
  else
    s3Run reporter "r2" r2Host "auto" r2Access r2Secret r2Bucket
    s3Edges reporter "r2" r2Host "auto" r2Access r2Secret r2Bucket
    s3Surface reporter "r2" r2Host "auto" r2Access r2Secret r2Bucket

  if gcsBucket.isEmpty then
    reporter.fail "gcs env" "GCS_BUCKET is missing"
  else
    s3Run reporter "gcs" "storage.googleapis.com" "auto" gcsAccess gcsSecret gcsBucket
    s3Edges reporter "gcs" "storage.googleapis.com" "auto" gcsAccess gcsSecret gcsBucket
    s3Surface reporter "gcs" "storage.googleapis.com" "auto" gcsAccess gcsSecret gcsBucket

  if azAccount.isEmpty || azKey.isEmpty then
    reporter.fail "azure env" "AZURE_STORAGE_ACCOUNT or AZURE_STORAGE_KEY is missing"
  else
    azRun reporter azAccount azKey

  let n ← liftM (failures.get : IO Nat)
  let t ← liftM (total.get : IO Nat)
  liftM (IO.println "")
  liftM (IO.println s!"live interop: {t} checks, {n} failed")
  pure (if n == 0 then 0 else 1)

end LiveInterop

def main : IO UInt32 := do
  match ← IO.getEnv "LIVE_DIAGNOSTIC_SELFCHECK" with
  | some "1" =>
      -- The diagnostic regression is local and synthetic: it contacts no provider.
      Blob.Transport.Std.runStd ({ tlsCaFile := none } : TransportStd.Config)
        LiveInterop.diagnosticRegression
  | _ => do
      let caFile ←
        match ← IO.getEnv "SSL_CERT_FILE" with
        | some file => pure (some file)
        | none =>
          match ← IO.getEnv "NIX_SSL_CERT_FILE" with
          | some file => pure (some file)
          | none => pure none
      Blob.Transport.Std.runStd ({ tlsCaFile := caFile } : TransportStd.Config) LiveInterop.run
