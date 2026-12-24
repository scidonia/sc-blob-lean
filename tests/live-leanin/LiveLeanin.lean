/-
  Live provider interop over the LeanIn transport.

  The core object matrix the Std.Async harness drives, run through
  `Blob.Transport.Leanin.LeaninM` on one caller-owned carrier loop via
  `LeanIn.Runtime.withCarrierLoop` and `LeanIn.Runtime.runOn`. Manual and gated; no credential
  or signed URL text is printed.

  Any row the harness emits as `FAIL` makes the process exit nonzero; an absent provider gate is
  skipped rather than failed. `LIVE_DIAGNOSTIC_SELFCHECK=1` runs only a local, synthetic
  regression of the conditional-write failure diagnostics: a synthetic provider message carrying
  a sentinel identifier goes through the same redaction the live branches use, the run asserts the
  sentinel and the full message are absent from the emitted failure row, and the reported
  synthetic failure makes the exit nonzero. It contacts no provider.
-/
import Blob.S3
import Blob.S3.Object
import Blob.S3.List
import Blob.S3.Multipart
import Blob.Azure.Client
import BlobTransportLeanin
import LeanIn.Sched.Executor
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Clock
import LeanIn.Runtime.Io
import LeanIn.Task.Error

open Blob (TransportError)
open Blob.Transport.Leanin (LeaninM runLeanin)

namespace LiveLeanin

private def probeBody : ByteArray := "live-leanin probe\n".toUTF8

private abbrev Executor := LeanIn.Runtime.Executor 256

private def config : TransportLeanin.Config :=
  { connectTimeout := Std.Time.Millisecond.Offset.ofNat 5000 }

private def newStop : IO (LeanIn.Task.Task Unit) := do
  let cell ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let token ← LeanIn.Task.Cancel.new
  pure { cell, token }

private def liveControls (stop : LeanIn.Task.Task Unit) : IO TransportLeanin.Controls := do
  let hooks ← LeanIn.Runtime.Hooks.new
  pure { hooks := hooks
         clock := LeanIn.Runtime.Clock.live hooks
         stop := stop
         readDeadline := none }

private def runS3 (lp : LeanIn.Runtime.Io.CarrierLoop) (executor : Executor)
    (controls : TransportLeanin.Controls)
    (action : LeaninM (Except Blob.S3.Object.Failure α)) :
    IO (Except Blob.S3.Object.Failure α) := do
  match ← LeanIn.Runtime.runOn lp executor (runLeanin config controls action) with
  | .error error => pure (.error (.transport (Blob.Transport.Leanin.errorOf error)))
  | .ok value => pure value

private def runAzure (lp : LeanIn.Runtime.Io.CarrierLoop) (executor : Executor)
    (controls : TransportLeanin.Controls)
    (action : LeaninM (Except Blob.Azure.Client.Failure α)) :
    IO (Except Blob.Azure.Client.Failure α) := do
  match ← LeanIn.Runtime.runOn lp executor (runLeanin config controls action) with
  | .error error => pure (.error (.transport (Blob.Transport.Leanin.errorOf error)))
  | .ok value => pure value

private def runTransport (lp : LeanIn.Runtime.Io.CarrierLoop) (executor : Executor)
    (controls : TransportLeanin.Controls)
    (action : LeaninM (Except TransportError α)) : IO (Except TransportError α) := do
  match ← LeanIn.Runtime.runOn lp executor (runLeanin config controls action) with
  | .error error => pure (.error (Blob.Transport.Leanin.errorOf error))
  | .ok value => pure value

private def wallSeconds : IO Nat := do
  let ts ← Std.Time.Timestamp.now
  pure (Int.toNat ts.toSecondsSinceUnixEpoch.toInt)

private def wallTs : IO Blob.SigV4.Timestamp := do
  let secs ← wallSeconds
  match Blob.SigV4.Timestamp.ofEpoch? secs with
  | some value => pure value
  | none => pure { date := "19700101", time := "000000" }

private def runS3List (lp : LeanIn.Runtime.Io.CarrierLoop) (executor : Executor)
    (controls : TransportLeanin.Controls)
    (action : LeaninM (Except Blob.S3.List.Error α)) :
    IO (Except Blob.S3.List.Error α) := do
  match ← LeanIn.Runtime.runOn lp executor (runLeanin config controls action) with
  | .error error => pure (.error (.transport (Blob.Transport.Leanin.errorOf error)))
  | .ok value => pure value

private partial def drain (stream : Blob.Stream LeaninM) :
    LeaninM (Except TransportError ByteArray) := do
  let rec loop (acc : ByteArray) : LeaninM (Except TransportError ByteArray) := do
    match ← stream.next with
    | .error error => pure (.error error)
    | .ok none => pure (.ok acc)
    | .ok (some (.data chunk)) => loop (acc ++ chunk)
    | .ok (some (.trailers _)) => loop acc
  loop ByteArray.empty

private def b64Value (c : Char) : Nat :=
  if c >= 'A' && c <= 'Z' then c.toNat - 'A'.toNat
  else if c >= 'a' && c <= 'z' then c.toNat - 'a'.toNat + 26
  else if c >= '0' && c <= '9' then c.toNat - '0'.toNat + 52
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

/-! ## Reporting -/

/-- One failure row. The diagnostic regression inspects exactly these bytes, so the row is built
in one place. -/
private def failureRow (label detail : String) : String := s!"FAIL {label}: {detail}"

/-- Print one harness row and count a `FAIL ` row toward the exit status. Counting the emitted
row keeps the status tied to what the harness actually reported, including a row chosen inside an
expression. -/
private def emitRow (failures : IO.Ref Nat) (row : String) : IO Unit := do
  if row.startsWith "FAIL " then failures.modify (· + 1)
  IO.println row

/-- The process exit status for the rows emitted so far. -/
private def exitStatus (failures : IO.Ref Nat) : IO UInt32 := do
  pure (if (← failures.get) == 0 then 0 else 1)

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
private def diagnosticRegression : IO UInt32 := do
  let failures ← (IO.mkRef 0 : IO (IO.Ref Nat))
  -- Positive control: the detector finds the sentinel where it exists, so its absence from the
  -- emitted row below is evidence rather than an inert matcher.
  emitRow failures (if mentions syntheticSentinel syntheticProviderMessage then
      "PASS diagnostic.detector sees the sentinel in the supplied message"
    else
      "FAIL diagnostic.detector does not see the sentinel in the supplied message")
  let s3Synthetic : Blob.S3.Object.Failure :=
    .service { «class» := .conflict, code := "PreconditionFailed", message := syntheticProviderMessage }
  let s3Row :=
    failureRow "synthetic conditional write stale token" (conditionalWriteDetail s3Synthetic)
  emitRow failures (if mentions syntheticSentinel s3Row then
      "FAIL diagnostic.leak s3 repeats the sentinel"
    else
      "PASS diagnostic.redaction s3 omits the sentinel")
  emitRow failures (if mentions syntheticProviderMessage s3Row then
      "FAIL diagnostic.leak s3 repeats the supplied message"
    else
      "PASS diagnostic.redaction s3 omits the supplied message")
  let azureSynthetic : Blob.Azure.Client.Failure :=
    .service { code := 412 }
      { code := "ConditionNotMet", message := syntheticProviderMessage }
  let azureRow :=
    failureRow "synthetic azure conditional write stale token"
      (azureConditionalWriteDetail azureSynthetic)
  emitRow failures (if mentions syntheticSentinel azureRow then
      "FAIL diagnostic.leak azure repeats the sentinel"
    else
      "PASS diagnostic.redaction azure omits the sentinel")
  emitRow failures (if mentions syntheticProviderMessage azureRow then
      "FAIL diagnostic.leak azure repeats the supplied message"
    else
      "PASS diagnostic.redaction azure omits the supplied message")
  -- The synthetic failures reach the exit status through the same emitted-row count the live
  -- checks use.
  let before ← failures.get
  emitRow failures s3Row
  emitRow failures azureRow
  let after ← failures.get
  emitRow failures (if after >= before + 2 then
      "PASS diagnostic.result reports and counts the synthetic failures"
    else
      "FAIL diagnostic.result the synthetic failures were not counted")
  let status ← exitStatus failures
  emitRow failures (if status != 0 then
      "PASS diagnostic.exit nonzero after the synthetic failures"
    else
      "FAIL diagnostic.exit the synthetic failures left the exit status zero")
  pure status

private def s3Run (lp : LeanIn.Runtime.Io.CarrierLoop) (executor : Executor)
    (controls : TransportLeanin.Controls)
    (failures : IO.Ref Nat) (provider host region access secret bucket : String) : IO Unit := do
  let endpoint : Blob.S3.Endpoint := { scheme := "https", host, region }
  let credentials : Blob.SigV4.Credentials := { accessKeyId := access, secretAccessKey := secret }
  let timestamp ← wallTs
  let client : Blob.Client LeaninM := { endpoint, credentials, clock := pure timestamp }
  let obj : Blob.S3.ObjectRef := { bucket, key := "live-leanin/probe.txt" }
  match ← runS3 lp executor controls (Blob.S3.Object.putObject client obj (.bytes probeBody)) with
  | .error error => emitRow failures s!"FAIL {provider} put: {repr error}"
  | .ok () => emitRow failures s!"PASS {provider} put"
  match ← runS3 lp executor controls (Blob.S3.Object.headObject client obj) with
  | .error error => emitRow failures s!"FAIL {provider} head: {repr error}"
  | .ok metadata => emitRow failures s!"PASS {provider} head ({metadata.etag})"
  match ← runS3 lp executor controls (Blob.S3.Object.getObject client obj) with
  | .error error => emitRow failures s!"FAIL {provider} get: {repr error}"
  | .ok result =>
      match ← runTransport lp executor controls (drain result.stream) with
      | .error error => emitRow failures s!"FAIL {provider} get body: {repr error}"
      | .ok body => emitRow failures s!"PASS {provider} get ({body.size} bytes)"
  match ← runS3List lp executor controls (Blob.S3.List.listObjectsV2 client bucket
      { keyPrefix := some "live-leanin/" }) with
  | .error error => emitRow failures s!"FAIL {provider} list: {repr error}"
  | .ok page => emitRow failures s!"PASS {provider} list ({page.objects.size} objects)"

  -- One PUT carries the caller's own Content-MD5 and If-None-Match values. The digest below
  -- is computed by the caller for the probe body; the client forwards it and never recomputes
  -- it.
  let conditionStamp ← wallSeconds
  let conditionObj : Blob.S3.ObjectRef :=
    { bucket, key := s!"live-leanin/conditions-{conditionStamp}.txt" }
  match ← runS3 lp executor controls
      (Blob.S3.Object.putObject client conditionObj (.bytes probeBody)
        { contentMd5 := some "K9hb2mDlb5OptCX3L+kIKg=="
          ifNoneMatch := some "\"not-the-current-etag\"" }) with
  | .ok () => emitRow failures s!"PASS {provider} put content-md5/if-none-match"
  | .error error => emitRow failures s!"FAIL {provider} put content-md5/if-none-match: {repr error}"
  match ← runS3 lp executor controls (Blob.S3.Object.deleteObject client conditionObj) with
  | .ok () => pure ()
  | .error error => emitRow failures s!"FAIL {provider} conditions cleanup: {repr error}"

  -- Exact `If-None-Match: *` is a distinct caller value that asks the provider to create the
  -- object only while the key is absent. A fresh timestamped key is created with the caller's
  -- Content-MD5 on the same request and removed during cleanup; success is the first PUT.
  let starEpoch ← wallSeconds
  let starMillis ← IO.monoMsNow
  let starObj : Blob.S3.ObjectRef :=
    { bucket, key := s!"live-leanin/if-none-match-star-{starEpoch}-{starMillis}.txt" }
  match ← runS3 lp executor controls
      (Blob.S3.Object.putObject client starObj (.bytes probeBody)
        { contentMd5 := some "K9hb2mDlb5OptCX3L+kIKg=="
          ifNoneMatch := some "*" }) with
  | .ok () => emitRow failures s!"PASS {provider} put if-none-match star"
  | .error error => emitRow failures s!"FAIL {provider} put if-none-match star: {repr error}"
  match ← runS3 lp executor controls (Blob.S3.Object.deleteObject client starObj) with
  | .ok () => pure ()
  | .error error => emitRow failures s!"FAIL {provider} if-none-match star cleanup: {repr error}"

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
      emitRow failures s!"FAIL {provider} conditional write descriptor: {repr refusal}"
  | .ok writeDescriptor =>
      let writeEpoch ← wallSeconds
      let writeMillis ← IO.monoMsNow
      let writeObj : Blob.S3.ObjectRef :=
        { bucket, key := s!"live-leanin/conditional-write-{writeEpoch}-{writeMillis}.txt" }
      if provider == "gcs" then do
        let mut createdObject := false
        match ← runS3 lp executor controls
            (Blob.S3.Object.putObjectWithVersion client writeDescriptor writeObj
              (.bytes probeBody) { precondition := some (.createOnly) }) with
        | .error error =>
            emitRow failures (failureRow s!"{provider} conditional write create-only"
              (conditionalWriteDetail error))
        | .ok created => do
            createdObject := true
            match created.version with
            | none =>
                emitRow failures s!"FAIL {provider} conditional write create-only: the response carried no version token"
            | some token => do
                emitRow failures s!"PASS {provider} conditional write create-only"
                match ← runS3 lp executor controls
                    (Blob.S3.Object.putObjectWithVersion client writeDescriptor writeObj
                      (.bytes "live-leanin conditional replacement\n".toUTF8)
                      { precondition := some (.matches token) }) with
                | .error error =>
                    emitRow failures (failureRow s!"{provider} conditional write matches returned token"
                      (conditionalWriteDetail error))
                | .ok replaced =>
                    match replaced.version with
                    | none =>
                        emitRow failures s!"FAIL {provider} conditional write matches returned token: the response carried no version token"
                    | some next =>
                        emitRow failures (if next != token
                          then s!"PASS {provider} conditional write token advances"
                          else s!"FAIL {provider} conditional write token advances: the token did not change")
                    match ← runS3 lp executor controls
                        (Blob.S3.Object.putObjectWithVersion client writeDescriptor writeObj
                          (.bytes "live-leanin conditional stale\n".toUTF8)
                          { precondition := some (.matches token) }) with
                    | .ok _ =>
                        emitRow failures s!"FAIL {provider} conditional write stale token: the write succeeded although the token was stale"
                    | .error (.service response) =>
                        emitRow failures (if response.code == "PreconditionFailed"
                          then s!"PASS {provider} conditional write stale token conflict"
                          else failureRow s!"{provider} conditional write stale token"
                            "the provider answered with a code other than PreconditionFailed")
                    | .error error =>
                        emitRow failures (failureRow s!"{provider} conditional write stale token"
                          (conditionalWriteDetail error))
        if createdObject then
          match ← runS3 lp executor controls (Blob.S3.Object.deleteObject client writeObj) with
          | .ok () => emitRow failures s!"PASS {provider} conditional write cleanup"
          | .error error =>
              emitRow failures (failureRow s!"{provider} conditional write cleanup"
                (conditionalWriteDetail error))
      else
        match ← runS3 lp executor controls
            (Blob.S3.Object.putObjectWithVersion client writeDescriptor writeObj
              (.bytes probeBody) { precondition := some (.createOnly) }) with
        | .error (.unsupported refusal) =>
            emitRow failures (if refusal == .conditionalWrite .r2 .unverified
              then s!"PASS {provider} conditional write preflight refused (local capability; no request sent)"
              else s!"FAIL {provider} conditional write preflight: unexpected refusal {repr refusal}")
        | .error error =>
            emitRow failures (failureRow s!"{provider} conditional write preflight"
              (conditionalWriteDetail error))
        | .ok _ =>
            emitRow failures s!"FAIL {provider} conditional write preflight: the unverified descriptor accepted a conditional write"

  -- UploadPartCopy binds the source in x-amz-copy-source and the target part by its upload
  -- ID and part number. GCS records the operation as unsupported, so its call is the typed
  -- refusal before dispatch; R2 supports it, so its copy returns the quoted ETag. The upload is
  -- aborted whether or not the copy succeeds.
  let copyStamp ← wallSeconds
  let copyTarget : Blob.S3.ObjectRef :=
    { bucket, key := s!"live-leanin/part-copy-{copyStamp}.txt" }
  let copyDescriptor : Except Blob.Provider.Unsupported Blob.Provider.Descriptor :=
    if provider == "gcs" then Blob.Provider.gcsXml region .path
    else Blob.Provider.r2 ((host.takeWhile (· != '.')).toString) .path
  match copyDescriptor with
  | .error refusal =>
      emitRow failures s!"FAIL {provider} upload part copy descriptor: {repr refusal}"
  | .ok copyDescriptor =>
      let copyCreate ←
        match ← LeanIn.Runtime.runOn lp executor (runLeanin config controls
            (Blob.S3.Multipart.createMultipartUpload client copyTarget)) with
        | .error error => pure (.error (.transport (Blob.Transport.Leanin.errorOf error)))
        | .ok value => pure value
      match copyCreate with
      | .error error => emitRow failures s!"FAIL {provider} upload part copy create: {repr error}"
      | .ok uploadId => do
          let copyUpload ←
            match ← LeanIn.Runtime.runOn lp executor (runLeanin config controls
                (Blob.S3.Multipart.uploadPartCopy client copyDescriptor copyTarget uploadId 1
                  obj)) with
            | .error error => pure (.error (.transport (Blob.Transport.Leanin.errorOf error)))
            | .ok value => pure value
          if provider == "gcs" then
            match copyUpload with
            | .error (.unsupported refusal) =>
                emitRow failures (if refusal == .operation .gcsXml .uploadPartCopy .notImplemented
                  then s!"PASS {provider} upload part copy refused"
                  else s!"FAIL {provider} upload part copy: unexpected refusal {repr refusal}")
            | .error error => emitRow failures s!"FAIL {provider} upload part copy: {repr error}"
            | .ok _ =>
                emitRow failures s!"FAIL {provider} upload part copy: expected the typed refusal"
          else
            match copyUpload with
            | .ok (etag : String) =>
                emitRow failures (if etag.startsWith "\"" && etag.endsWith "\""
                  then s!"PASS {provider} upload part copy quoted ETag"
                  else s!"FAIL {provider} upload part copy ETag: {repr etag}")
            | .error error => emitRow failures s!"FAIL {provider} upload part copy: {repr error}"
          let copyAbort ←
            match ← LeanIn.Runtime.runOn lp executor (runLeanin config controls
                (Blob.S3.Multipart.abortMultipartUpload client copyTarget uploadId)) with
            | .error error => pure (.error (.transport (Blob.Transport.Leanin.errorOf error)))
            | .ok value => pure value
          match copyAbort with
          | .ok () => emitRow failures s!"PASS {provider} upload part copy abort"
          | .error error => emitRow failures s!"FAIL {provider} upload part copy abort: {repr error}"

  -- ListMultipartUploads is provider-gated. GCS and R2 both record it as supported, so the
  -- listing carries the upload just created; the upload is aborted whether or not it succeeds.
  let uploadsStamp ← wallSeconds
  let uploadsObj : Blob.S3.ObjectRef :=
    { bucket, key := s!"live-leanin/uploads-{uploadsStamp}.txt" }
  let uploadsDescriptor : Except Blob.Provider.Unsupported Blob.Provider.Descriptor :=
    if provider == "gcs" then Blob.Provider.gcsXml region .path
    else Blob.Provider.r2 ((host.takeWhile (· != '.')).toString) .path
  match uploadsDescriptor with
  | .error refusal =>
      emitRow failures s!"FAIL {provider} list multipart uploads descriptor: {repr refusal}"
  | .ok uploadsDescriptor =>
      let uploadsCreate ←
        match ← LeanIn.Runtime.runOn lp executor (runLeanin config controls
            (Blob.S3.Multipart.createMultipartUpload client uploadsObj)) with
        | .error error => pure (.error (.transport (Blob.Transport.Leanin.errorOf error)))
        | .ok value => pure value
      match uploadsCreate with
      | .error error =>
          emitRow failures s!"FAIL {provider} list multipart uploads create: {repr error}"
      | .ok uploadId => do
          let uploadsListing ←
            match ← LeanIn.Runtime.runOn lp executor (runLeanin config controls
                (Blob.S3.Multipart.listMultipartUploads client uploadsDescriptor bucket)) with
            | .error error => pure (.error (.transport (Blob.Transport.Leanin.errorOf error)))
            | .ok value => pure value
          match uploadsListing with
          | .ok page =>
              emitRow failures (if page.uploads.any fun upload =>
                    upload.key == uploadsObj.key && upload.uploadId == uploadId
                then s!"PASS {provider} list multipart uploads"
                else s!"FAIL {provider} list multipart uploads: the upload is not listed")
          | .error error =>
              emitRow failures s!"FAIL {provider} list multipart uploads: {repr error}"
          let uploadsAbort ←
            match ← LeanIn.Runtime.runOn lp executor (runLeanin config controls
                (Blob.S3.Multipart.abortMultipartUpload client uploadsObj uploadId)) with
            | .error error => pure (.error (.transport (Blob.Transport.Leanin.errorOf error)))
            | .ok value => pure value
          match uploadsAbort with
          | .ok () => emitRow failures s!"PASS {provider} list multipart uploads abort"
          | .error error =>
              emitRow failures s!"FAIL {provider} list multipart uploads abort: {repr error}"

  -- ACL reads are read-only. GCS documents both ACL reads, so each must return the
  -- provider's document; R2 records no ACL implementation, so each call must be the typed
  -- refusal before the clock or a request.
  let aclDescriptor : Except Blob.Provider.Unsupported Blob.Provider.Descriptor :=
    if provider == "gcs" then Blob.Provider.gcsXml region .path
    else Blob.Provider.r2 ((host.takeWhile (· != '.')).toString) .path
  match aclDescriptor with
  | .error refusal => emitRow failures s!"FAIL {provider} ACL descriptor: {repr refusal}"
  | .ok descriptor =>
      -- The row targets are recorded without credentials before any request so a write-back is
      -- auditable.
      emitRow failures s!"NOTE {provider} object ACL target s3://{bucket}/{obj.key}"
      emitRow failures s!"NOTE {provider} bucket ACL target s3://{bucket}"
      if provider == "gcs" then do
        -- Read the object's current ACL and, only when it is a parseable
        -- `AccessControlPolicy`, write those exact bytes back. The read failure row stays
        -- strict; the write row is environment-conditional when no policy snapshot is obtained,
        -- so an unavailable ACL is never sent a fixed document.
        match ← runS3 lp executor controls
            (Blob.S3.Object.getObjectAcl client descriptor obj) with
        | .ok body =>
            match Blob.Xml.parse body with
            | .error error =>
                emitRow failures s!"FAIL {provider} object ACL read: the body is not a parseable XML document ({repr error})"
                emitRow failures s!"SKIP {provider} object ACL write (environment-conditional/unverified: no parsed policy)"
            | .ok root =>
                emitRow failures (if root.name == "AccessControlPolicy"
                  then s!"PASS {provider} object ACL read"
                  else s!"FAIL {provider} object ACL read: unexpected document")
                if root.name == "AccessControlPolicy" then do
                  match ← runS3 lp executor controls
                      (Blob.S3.Object.putObjectAcl client descriptor obj body) with
                  | .ok () => emitRow failures s!"PASS {provider} object ACL write"
                  | .error error => emitRow failures s!"FAIL {provider} object ACL write: {repr error}"
                else
                  emitRow failures s!"SKIP {provider} object ACL write (environment-conditional/unverified: no AccessControlPolicy)"
        | .error error =>
            emitRow failures s!"FAIL {provider} object ACL read: {repr error}"
            emitRow failures s!"SKIP {provider} object ACL write (environment-conditional/unverified: no ACL snapshot)"
        -- The same read/write-back for the bucket ACL.
        match ← runS3 lp executor controls
            (Blob.S3.Object.getBucketAcl client descriptor bucket) with
        | .ok body =>
            match Blob.Xml.parse body with
            | .error error =>
                emitRow failures s!"FAIL {provider} bucket ACL read: the body is not a parseable XML document ({repr error})"
                emitRow failures s!"SKIP {provider} bucket ACL write (environment-conditional/unverified: no parsed policy)"
            | .ok root =>
                emitRow failures (if root.name == "AccessControlPolicy"
                  then s!"PASS {provider} bucket ACL read"
                  else s!"FAIL {provider} bucket ACL read: unexpected document")
                if root.name == "AccessControlPolicy" then do
                  match ← runS3 lp executor controls
                      (Blob.S3.Object.putBucketAcl client descriptor bucket body) with
                  | .ok () => emitRow failures s!"PASS {provider} bucket ACL write"
                  | .error error => emitRow failures s!"FAIL {provider} bucket ACL write: {repr error}"
                else
                  emitRow failures s!"SKIP {provider} bucket ACL write (environment-conditional/unverified: no AccessControlPolicy)"
        | .error error =>
            emitRow failures s!"FAIL {provider} bucket ACL read: {repr error}"
            emitRow failures s!"SKIP {provider} bucket ACL write (environment-conditional/unverified: no ACL snapshot)"
      else do
        match ← runS3 lp executor controls
            (Blob.S3.Object.getObjectAcl client descriptor obj) with
        | .error (.unsupported refusal) =>
            emitRow failures (if refusal == .operation .r2 .objectAcl .notImplemented
              then s!"PASS {provider} object ACL read refused"
              else s!"FAIL {provider} object ACL read: unexpected refusal {repr refusal}")
        | .error error => emitRow failures s!"FAIL {provider} object ACL read: {repr error}"
        | .ok _ => emitRow failures s!"FAIL {provider} object ACL read: expected the typed refusal"
        match ← runS3 lp executor controls
            (Blob.S3.Object.getBucketAcl client descriptor bucket) with
        | .error (.unsupported refusal) =>
            emitRow failures (if refusal == .operation .r2 .bucketAcl .notImplemented
              then s!"PASS {provider} bucket ACL read refused"
              else s!"FAIL {provider} bucket ACL read: unexpected refusal {repr refusal}")
        | .error error => emitRow failures s!"FAIL {provider} bucket ACL read: {repr error}"
        | .ok _ => emitRow failures s!"FAIL {provider} bucket ACL read: expected the typed refusal"
        -- The writes are refused by the same gate before a request is built, with the
        -- operation-specific exact typed refusal.
        match ← runS3 lp executor controls
            (Blob.S3.Object.putObjectAcl client descriptor obj ByteArray.empty) with
        | .error (.unsupported refusal) =>
            emitRow failures (if refusal == .operation .r2 .objectAcl .notImplemented
              then s!"PASS {provider} object ACL write refused"
              else s!"FAIL {provider} object ACL write: unexpected refusal {repr refusal}")
        | .error error => emitRow failures s!"FAIL {provider} object ACL write: {repr error}"
        | .ok () => emitRow failures s!"FAIL {provider} object ACL write: expected the typed refusal"
        match ← runS3 lp executor controls
            (Blob.S3.Object.putBucketAcl client descriptor bucket ByteArray.empty) with
        | .error (.unsupported refusal) =>
            emitRow failures (if refusal == .operation .r2 .bucketAcl .notImplemented
              then s!"PASS {provider} bucket ACL write refused"
              else s!"FAIL {provider} bucket ACL write: unexpected refusal {repr refusal}")
        | .error error => emitRow failures s!"FAIL {provider} bucket ACL write: {repr error}"
        | .ok () => emitRow failures s!"FAIL {provider} bucket ACL write: expected the typed refusal"

  match ← runS3 lp executor controls (Blob.S3.Object.deleteObject client obj) with
  | .error error => emitRow failures s!"FAIL {provider} delete: {repr error}"
  | .ok () => emitRow failures s!"PASS {provider} delete"

  -- wrong-region scope: a SigV4 request signed for us-east-1 is either accepted, a counted
  -- provider outcome, or answered by the provider with a typed refusal or redirect. Only a typed
  -- service response counts as the provider's refusal or redirect; a local failure before one
  -- arrives is reported as a non-provider failure and is never counted as a refusal.
  let wrongEndpoint : Blob.S3.Endpoint := { scheme := "https", host, region := "us-east-1" }
  let wrongClient : Blob.Client LeaninM :=
    { endpoint := wrongEndpoint, credentials, clock := pure timestamp }
  let wrongObj : Blob.S3.ObjectRef := { bucket, key := "live-leanin/wrong-region.txt" }
  match ← runS3 lp executor controls (Blob.S3.Object.putObject wrongClient wrongObj (.bytes probeBody)) with
  | .ok () =>
      emitRow failures s!"PASS {provider} wrong region accepted"
      match ← runS3 lp executor controls (Blob.S3.Object.deleteObject client wrongObj) with
      | .ok () => pure ()
      | .error (.service response) =>
          emitRow failures s!"FAIL {provider} wrong region cleanup: the provider refused with {response.code}"
      | .error _ =>
          emitRow failures s!"FAIL {provider} wrong region cleanup: the delete did not complete"
  | .error (.service response) =>
      emitRow failures s!"PASS {provider} wrong region refused/redirected ({response.code})"
  | .error error =>
      let stage :=
        match error with
        | .unsupported _ => "the provider descriptor refused the operation before dispatch"
        | .transport _ => "the carrier did not complete the exchange"
        | .build _ => "the request was not built"
        | .sign _ => "the request was not signed"
        | .decode _ => "the answer was not a typed S3 error document"
        | .service _ => "the provider answer was not classified"
      emitRow failures s!"FAIL {provider} wrong region: non-provider failure ({stage}); no provider refusal or redirect was observed"

private def azRun (lp : LeanIn.Runtime.Io.CarrierLoop) (executor : Executor)
    (controls : TransportLeanin.Controls)
    (failures : IO.Ref Nat) (account key : String) : IO Unit := do
  let endpoint : Blob.Azure.Client.Endpoint :=
    { scheme := "https", host := account ++ ".blob.core.windows.net", port := none }
  let credentials : Blob.Azure.Auth.Credentials :=
    { accountName := account
      accountKey := Blob.Azure.Auth.SecretKey.ofBytes (base64Decode key) }
  let seconds ← wallSeconds
  let client : Blob.Azure.Client.Client LeaninM :=
    { endpoint, auth := .sharedKey credentials, clock := pure seconds }
  let blob : Blob.Azure.Client.BlobRef := { container := "interop", blob := "live-leanin/probe.txt" }
  match ← runAzure lp executor controls (Blob.Azure.Client.putBlob client blob probeBody) with
  | .error error => emitRow failures s!"FAIL azure put: {repr error}"
  | .ok () => emitRow failures "PASS azure put"
  match ← runAzure lp executor controls (Blob.Azure.Client.headBlob client blob) with
  | .error error => emitRow failures s!"FAIL azure head: {repr error}"
  | .ok metadata => emitRow failures s!"PASS azure head ({metadata.etag})"
  match ← runAzure lp executor controls (Blob.Azure.Client.getBlob client blob) with
  | .error error => emitRow failures s!"FAIL azure get: {repr error}"
  | .ok result =>
      match ← runTransport lp executor controls (drain result.stream) with
      | .error error => emitRow failures s!"FAIL azure get body: {repr error}"
      | .ok body => emitRow failures s!"PASS azure get ({body.size} bytes)"

  -- one-key compare-and-set through the metadata-returning client route. The create-only
  -- write returns the ETag token the next `.matches` write compares directly, with no HEAD in
  -- between; that same token is stale after the replacement, so the third write must report the
  -- typed lost race.
  let conditionalEpoch ← wallSeconds
  let conditionalMillis ← IO.monoMsNow
  let conditionalBlob : Blob.Azure.Client.BlobRef :=
    { container := "interop"
      blob := s!"live-leanin/conditional-write-{conditionalEpoch}-{conditionalMillis}.txt" }
  let mut conditionalCreated := false
  match ← runAzure lp executor controls
      (Blob.Azure.Client.putBlobWithVersion client conditionalBlob
        ("live-leanin conditional create\n".toUTF8)
        { precondition := some (.createOnly) }) with
  | .error error =>
      emitRow failures (failureRow "azure conditional write create-only"
        (azureConditionalWriteDetail error))
  | .ok created => do
      conditionalCreated := true
      match created.version with
      | none =>
          emitRow failures "FAIL azure conditional write create-only: the response carried no version token"
      | some token => do
          emitRow failures "PASS azure conditional write create-only"
          match ← runAzure lp executor controls
              (Blob.Azure.Client.putBlobWithVersion client conditionalBlob
                ("live-leanin conditional replacement\n".toUTF8)
                { precondition := some (.matches token) }) with
          | .error error =>
              emitRow failures (failureRow "azure conditional write matches returned token"
                (azureConditionalWriteDetail error))
          | .ok replaced => do
              match replaced.version with
              | none =>
                  emitRow failures "FAIL azure conditional write matches returned token: the response carried no version token"
              | some next =>
                  emitRow failures (if next != token
                    then "PASS azure conditional write token advances"
                    else "FAIL azure conditional write token advances: the token did not change")
              match ← runAzure lp executor controls
                  (Blob.Azure.Client.putBlobWithVersion client conditionalBlob
                    ("live-leanin conditional stale\n".toUTF8)
                    { precondition := some (.matches token) }) with
              | .ok _ =>
                  emitRow failures "FAIL azure conditional write stale token: the write succeeded although the token was stale"
              | .error (.conflict status) =>
                  emitRow failures (if status.code == 409 || status.code == 412
                    then "PASS azure conditional write stale token conflict"
                    else failureRow "azure conditional write stale token"
                      "the provider answered with a status other than 409 or 412")
              | .error error =>
                  emitRow failures (failureRow "azure conditional write stale token"
                    (azureConditionalWriteDetail error))
  if conditionalCreated then
    match ← runAzure lp executor controls (Blob.Azure.Client.deleteBlob client conditionalBlob) with
    | .ok () => emitRow failures "PASS azure conditional write cleanup"
    | .error error =>
        emitRow failures (failureRow "azure conditional write cleanup"
          (azureConditionalWriteDetail error))

  match ← runAzure lp executor controls (Blob.Azure.Client.deleteBlob client blob) with
  | .error error => emitRow failures s!"FAIL azure delete: {repr error}"
  | .ok () => emitRow failures "PASS azure delete"

def run : IO UInt32 := do
  let failures ← (IO.mkRef 0 : IO (IO.Ref Nat))
  let getEnv (name : String) : IO String := do
    match ← IO.getEnv name with
    | some value => pure value
    | none => pure ""
  let r2Host := ((← getEnv "R2_ENDPOINT").drop 8 |>.takeWhile (· != '/')).toString
  let r2Bucket ← getEnv "R2_BUCKET_NAME"
  let r2Access ← getEnv "R2_ACCESS_KEY_ID"
  let r2Secret ← getEnv "R2_SECRET_ACCESS_KEY"
  let gcsBucket ← getEnv "GCS_BUCKET"
  let gcsAccess ← getEnv "GOOGLE_ACCESS_KEY_ID"
  let gcsSecret ← getEnv "GOOGLE_SECRET_ACCESS_KEY"
  let azAccount ← getEnv "AZURE_STORAGE_ACCOUNT"
  let azKey ← getEnv "AZURE_STORAGE_KEY"
  let executor ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let stop ← newStop
  let controls ← liveControls stop
  -- One caller-owned carrier loop spans every provider call and stream lifecycle; the default
  -- pinned TCP client is owner-affine, so each operation is dispatched on this same loop.
  LeanIn.Runtime.withCarrierLoop fun lp => do
    if !r2Bucket.isEmpty then
      s3Run lp executor controls failures "r2" r2Host "auto" r2Access r2Secret r2Bucket
    if !gcsBucket.isEmpty then
      s3Run lp executor controls failures "gcs" "storage.googleapis.com" "auto" gcsAccess gcsSecret gcsBucket
    if !azAccount.isEmpty && !azKey.isEmpty then
      azRun lp executor controls failures azAccount azKey
  exitStatus failures

end LiveLeanin

def main : IO UInt32 := do
  match ← IO.getEnv "LIVE_DIAGNOSTIC_SELFCHECK" with
  | some "1" => LiveLeanin.diagnosticRegression
  | _ => LiveLeanin.run
