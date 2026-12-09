/-
  Live provider interop over the LeanIn transport.

  The core object matrix the Std.Async harness drives, run through
  `Blob.Transport.Leanin.LeaninM` and `LeanIn.Runtime.run`. Manual and gated; no credential or
  signed URL text is printed.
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

private def runS3 (executor : Executor) (controls : TransportLeanin.Controls)
    (action : LeaninM (Except Blob.S3.Object.Failure α)) :
    IO (Except Blob.S3.Object.Failure α) := do
  match ← LeanIn.Runtime.run executor (runLeanin config controls action) with
  | .error error => pure (.error (.transport (Blob.Transport.Leanin.errorOf error)))
  | .ok value => pure value

private def runAzure (executor : Executor) (controls : TransportLeanin.Controls)
    (action : LeaninM (Except Blob.Azure.Client.Failure α)) :
    IO (Except Blob.Azure.Client.Failure α) := do
  match ← LeanIn.Runtime.run executor (runLeanin config controls action) with
  | .error error => pure (.error (.transport (Blob.Transport.Leanin.errorOf error)))
  | .ok value => pure value

private def runTransport (executor : Executor) (controls : TransportLeanin.Controls)
    (action : LeaninM (Except TransportError α)) : IO (Except TransportError α) := do
  match ← LeanIn.Runtime.run executor (runLeanin config controls action) with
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

private def runS3List (executor : Executor) (controls : TransportLeanin.Controls)
    (action : LeaninM (Except Blob.S3.List.Error α)) :
    IO (Except Blob.S3.List.Error α) := do
  match ← LeanIn.Runtime.run executor (runLeanin config controls action) with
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

private def s3Run (executor : Executor) (controls : TransportLeanin.Controls)
    (provider host region access secret bucket : String) : IO Unit := do
  let endpoint : Blob.S3.Endpoint := { scheme := "https", host, region }
  let credentials : Blob.SigV4.Credentials := { accessKeyId := access, secretAccessKey := secret }
  let timestamp ← wallTs
  let client : Blob.Client LeaninM := { endpoint, credentials, clock := pure timestamp }
  let obj : Blob.S3.ObjectRef := { bucket, key := "live-leanin/probe.txt" }
  match ← runS3 executor controls (Blob.S3.Object.putObject client obj (.bytes probeBody)) with
  | .error error => IO.println s!"FAIL {provider} put: {repr error}"
  | .ok () => IO.println s!"PASS {provider} put"
  match ← runS3 executor controls (Blob.S3.Object.headObject client obj) with
  | .error error => IO.println s!"FAIL {provider} head: {repr error}"
  | .ok metadata => IO.println s!"PASS {provider} head ({metadata.etag})"
  match ← runS3 executor controls (Blob.S3.Object.getObject client obj) with
  | .error error => IO.println s!"FAIL {provider} get: {repr error}"
  | .ok result =>
      match ← runTransport executor controls (drain result.stream) with
      | .error error => IO.println s!"FAIL {provider} get body: {repr error}"
      | .ok body => IO.println s!"PASS {provider} get ({body.size} bytes)"
  match ← runS3List executor controls (Blob.S3.List.listObjectsV2 client bucket
      { keyPrefix := some "live-leanin/" }) with
  | .error error => IO.println s!"FAIL {provider} list: {repr error}"
  | .ok page => IO.println s!"PASS {provider} list ({page.objects.size} objects)"

  -- C1: one PUT carries the caller's own Content-MD5 and If-None-Match values. The digest below
  -- is computed by the caller for the probe body; the client forwards it and never recomputes
  -- it.
  let conditionStamp ← wallSeconds
  let conditionObj : Blob.S3.ObjectRef :=
    { bucket, key := s!"live-leanin/conditions-{conditionStamp}.txt" }
  match ← runS3 executor controls
      (Blob.S3.Object.putObject client conditionObj (.bytes probeBody)
        { contentMd5 := some "K9hb2mDlb5OptCX3L+kIKg=="
          ifNoneMatch := some "\"not-the-current-etag\"" }) with
  | .ok () => IO.println s!"PASS {provider} put content-md5/if-none-match"
  | .error error => IO.println s!"FAIL {provider} put content-md5/if-none-match: {repr error}"
  match ← runS3 executor controls (Blob.S3.Object.deleteObject client conditionObj) with
  | .ok () => pure ()
  | .error error => IO.println s!"FAIL {provider} conditions cleanup: {repr error}"

  -- C1: exact `If-None-Match: *` is a distinct caller value that asks the provider to create the
  -- object only while the key is absent. A fresh timestamped key is created with the caller's
  -- Content-MD5 on the same request and removed during cleanup; success is the first PUT.
  let starEpoch ← wallSeconds
  let starMillis ← IO.monoMsNow
  let starObj : Blob.S3.ObjectRef :=
    { bucket, key := s!"live-leanin/if-none-match-star-{starEpoch}-{starMillis}.txt" }
  match ← runS3 executor controls
      (Blob.S3.Object.putObject client starObj (.bytes probeBody)
        { contentMd5 := some "K9hb2mDlb5OptCX3L+kIKg=="
          ifNoneMatch := some "*" }) with
  | .ok () => IO.println s!"PASS {provider} put if-none-match star"
  | .error error => IO.println s!"FAIL {provider} put if-none-match star: {repr error}"
  match ← runS3 executor controls (Blob.S3.Object.deleteObject client starObj) with
  | .ok () => pure ()
  | .error error => IO.println s!"FAIL {provider} if-none-match star cleanup: {repr error}"

  -- C4: UploadPartCopy binds the source in x-amz-copy-source and the target part by its upload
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
      IO.println s!"FAIL {provider} upload part copy descriptor: {repr refusal}"
  | .ok copyDescriptor =>
      let copyCreate ←
        match ← LeanIn.Runtime.run executor (runLeanin config controls
            (Blob.S3.Multipart.createMultipartUpload client copyTarget)) with
        | .error error => pure (.error (.transport (Blob.Transport.Leanin.errorOf error)))
        | .ok value => pure value
      match copyCreate with
      | .error error => IO.println s!"FAIL {provider} upload part copy create: {repr error}"
      | .ok uploadId => do
          let copyUpload ←
            match ← LeanIn.Runtime.run executor (runLeanin config controls
                (Blob.S3.Multipart.uploadPartCopy client copyDescriptor copyTarget uploadId 1
                  obj)) with
            | .error error => pure (.error (.transport (Blob.Transport.Leanin.errorOf error)))
            | .ok value => pure value
          if provider == "gcs" then
            match copyUpload with
            | .error (.unsupported refusal) =>
                IO.println (if refusal == .operation .gcsXml .uploadPartCopy .notImplemented
                  then s!"PASS {provider} upload part copy refused"
                  else s!"FAIL {provider} upload part copy: unexpected refusal {repr refusal}")
            | .error error => IO.println s!"FAIL {provider} upload part copy: {repr error}"
            | .ok _ =>
                IO.println s!"FAIL {provider} upload part copy: expected the typed refusal"
          else
            match copyUpload with
            | .ok (etag : String) =>
                IO.println (if etag.startsWith "\"" && etag.endsWith "\""
                  then s!"PASS {provider} upload part copy quoted ETag"
                  else s!"FAIL {provider} upload part copy ETag: {repr etag}")
            | .error error => IO.println s!"FAIL {provider} upload part copy: {repr error}"
          let copyAbort ←
            match ← LeanIn.Runtime.run executor (runLeanin config controls
                (Blob.S3.Multipart.abortMultipartUpload client copyTarget uploadId)) with
            | .error error => pure (.error (.transport (Blob.Transport.Leanin.errorOf error)))
            | .ok value => pure value
          match copyAbort with
          | .ok () => IO.println s!"PASS {provider} upload part copy abort"
          | .error error => IO.println s!"FAIL {provider} upload part copy abort: {repr error}"

  -- C5: ListMultipartUploads is provider-gated. GCS and R2 both record it as supported, so the
  -- listing carries the upload just created; the upload is aborted whether or not it succeeds.
  let uploadsStamp ← wallSeconds
  let uploadsObj : Blob.S3.ObjectRef :=
    { bucket, key := s!"live-leanin/uploads-{uploadsStamp}.txt" }
  let uploadsDescriptor : Except Blob.Provider.Unsupported Blob.Provider.Descriptor :=
    if provider == "gcs" then Blob.Provider.gcsXml region .path
    else Blob.Provider.r2 ((host.takeWhile (· != '.')).toString) .path
  match uploadsDescriptor with
  | .error refusal =>
      IO.println s!"FAIL {provider} list multipart uploads descriptor: {repr refusal}"
  | .ok uploadsDescriptor =>
      let uploadsCreate ←
        match ← LeanIn.Runtime.run executor (runLeanin config controls
            (Blob.S3.Multipart.createMultipartUpload client uploadsObj)) with
        | .error error => pure (.error (.transport (Blob.Transport.Leanin.errorOf error)))
        | .ok value => pure value
      match uploadsCreate with
      | .error error =>
          IO.println s!"FAIL {provider} list multipart uploads create: {repr error}"
      | .ok uploadId => do
          let uploadsListing ←
            match ← LeanIn.Runtime.run executor (runLeanin config controls
                (Blob.S3.Multipart.listMultipartUploads client uploadsDescriptor bucket)) with
            | .error error => pure (.error (.transport (Blob.Transport.Leanin.errorOf error)))
            | .ok value => pure value
          match uploadsListing with
          | .ok page =>
              IO.println (if page.uploads.any fun upload =>
                    upload.key == uploadsObj.key && upload.uploadId == uploadId
                then s!"PASS {provider} list multipart uploads"
                else s!"FAIL {provider} list multipart uploads: the upload is not listed")
          | .error error =>
              IO.println s!"FAIL {provider} list multipart uploads: {repr error}"
          let uploadsAbort ←
            match ← LeanIn.Runtime.run executor (runLeanin config controls
                (Blob.S3.Multipart.abortMultipartUpload client uploadsObj uploadId)) with
            | .error error => pure (.error (.transport (Blob.Transport.Leanin.errorOf error)))
            | .ok value => pure value
          match uploadsAbort with
          | .ok () => IO.println s!"PASS {provider} list multipart uploads abort"
          | .error error =>
              IO.println s!"FAIL {provider} list multipart uploads abort: {repr error}"

  -- C2/C3: ACL reads are read-only. GCS documents both ACL reads, so each must return the
  -- provider's document; R2 records no ACL implementation, so each call must be the typed
  -- refusal before the clock or a request.
  let aclDescriptor : Except Blob.Provider.Unsupported Blob.Provider.Descriptor :=
    if provider == "gcs" then Blob.Provider.gcsXml region .path
    else Blob.Provider.r2 ((host.takeWhile (· != '.')).toString) .path
  match aclDescriptor with
  | .error refusal => IO.println s!"FAIL {provider} ACL descriptor: {repr refusal}"
  | .ok descriptor =>
      -- The row targets are recorded without credentials before any request so a write-back is
      -- auditable.
      IO.println s!"NOTE {provider} object ACL target s3://{bucket}/{obj.key}"
      IO.println s!"NOTE {provider} bucket ACL target s3://{bucket}"
      if provider == "gcs" then do
        -- C2: read the object's current ACL and, only when it is a parseable
        -- `AccessControlPolicy`, write those exact bytes back. The read failure row stays
        -- strict; the write row is environment-conditional when no policy snapshot is obtained,
        -- so an unavailable ACL is never sent a fixed document.
        match ← runS3 executor controls
            (Blob.S3.Object.getObjectAcl client descriptor obj) with
        | .ok body =>
            match Blob.Xml.parse body with
            | .error error =>
                IO.println s!"FAIL {provider} object ACL read: the body is not a parseable XML document ({repr error})"
                IO.println s!"SKIP {provider} object ACL write (environment-conditional/unverified: no parsed policy)"
            | .ok root =>
                IO.println (if root.name == "AccessControlPolicy"
                  then s!"PASS {provider} object ACL read"
                  else s!"FAIL {provider} object ACL read: unexpected document")
                if root.name == "AccessControlPolicy" then do
                  match ← runS3 executor controls
                      (Blob.S3.Object.putObjectAcl client descriptor obj body) with
                  | .ok () => IO.println s!"PASS {provider} object ACL write"
                  | .error error => IO.println s!"FAIL {provider} object ACL write: {repr error}"
                else
                  IO.println s!"SKIP {provider} object ACL write (environment-conditional/unverified: no AccessControlPolicy)"
        | .error error =>
            IO.println s!"FAIL {provider} object ACL read: {repr error}"
            IO.println s!"SKIP {provider} object ACL write (environment-conditional/unverified: no ACL snapshot)"
        -- C3: the same read/write-back for the bucket ACL.
        match ← runS3 executor controls
            (Blob.S3.Object.getBucketAcl client descriptor bucket) with
        | .ok body =>
            match Blob.Xml.parse body with
            | .error error =>
                IO.println s!"FAIL {provider} bucket ACL read: the body is not a parseable XML document ({repr error})"
                IO.println s!"SKIP {provider} bucket ACL write (environment-conditional/unverified: no parsed policy)"
            | .ok root =>
                IO.println (if root.name == "AccessControlPolicy"
                  then s!"PASS {provider} bucket ACL read"
                  else s!"FAIL {provider} bucket ACL read: unexpected document")
                if root.name == "AccessControlPolicy" then do
                  match ← runS3 executor controls
                      (Blob.S3.Object.putBucketAcl client descriptor bucket body) with
                  | .ok () => IO.println s!"PASS {provider} bucket ACL write"
                  | .error error => IO.println s!"FAIL {provider} bucket ACL write: {repr error}"
                else
                  IO.println s!"SKIP {provider} bucket ACL write (environment-conditional/unverified: no AccessControlPolicy)"
        | .error error =>
            IO.println s!"FAIL {provider} bucket ACL read: {repr error}"
            IO.println s!"SKIP {provider} bucket ACL write (environment-conditional/unverified: no ACL snapshot)"
      else do
        match ← runS3 executor controls
            (Blob.S3.Object.getObjectAcl client descriptor obj) with
        | .error (.unsupported refusal) =>
            IO.println (if refusal == .operation .r2 .objectAcl .notImplemented
              then s!"PASS {provider} object ACL read refused"
              else s!"FAIL {provider} object ACL read: unexpected refusal {repr refusal}")
        | .error error => IO.println s!"FAIL {provider} object ACL read: {repr error}"
        | .ok _ => IO.println s!"FAIL {provider} object ACL read: expected the typed refusal"
        match ← runS3 executor controls
            (Blob.S3.Object.getBucketAcl client descriptor bucket) with
        | .error (.unsupported refusal) =>
            IO.println (if refusal == .operation .r2 .bucketAcl .notImplemented
              then s!"PASS {provider} bucket ACL read refused"
              else s!"FAIL {provider} bucket ACL read: unexpected refusal {repr refusal}")
        | .error error => IO.println s!"FAIL {provider} bucket ACL read: {repr error}"
        | .ok _ => IO.println s!"FAIL {provider} bucket ACL read: expected the typed refusal"
        -- C2/C3: the writes are refused by the same gate before a request is built, with the
        -- operation-specific exact typed refusal.
        match ← runS3 executor controls
            (Blob.S3.Object.putObjectAcl client descriptor obj ByteArray.empty) with
        | .error (.unsupported refusal) =>
            IO.println (if refusal == .operation .r2 .objectAcl .notImplemented
              then s!"PASS {provider} object ACL write refused"
              else s!"FAIL {provider} object ACL write: unexpected refusal {repr refusal}")
        | .error error => IO.println s!"FAIL {provider} object ACL write: {repr error}"
        | .ok () => IO.println s!"FAIL {provider} object ACL write: expected the typed refusal"
        match ← runS3 executor controls
            (Blob.S3.Object.putBucketAcl client descriptor bucket ByteArray.empty) with
        | .error (.unsupported refusal) =>
            IO.println (if refusal == .operation .r2 .bucketAcl .notImplemented
              then s!"PASS {provider} bucket ACL write refused"
              else s!"FAIL {provider} bucket ACL write: unexpected refusal {repr refusal}")
        | .error error => IO.println s!"FAIL {provider} bucket ACL write: {repr error}"
        | .ok () => IO.println s!"FAIL {provider} bucket ACL write: expected the typed refusal"

  match ← runS3 executor controls (Blob.S3.Object.deleteObject client obj) with
  | .error error => IO.println s!"FAIL {provider} delete: {repr error}"
  | .ok () => IO.println s!"PASS {provider} delete"

  -- wrong-region scope: a SigV4 request signed for us-east-1 is either accepted, a counted
  -- provider outcome, or answered by the provider with a typed refusal or redirect. Only a typed
  -- service response counts as the provider's refusal or redirect; a local failure before one
  -- arrives is reported as a non-provider failure and is never counted as a refusal.
  let wrongEndpoint : Blob.S3.Endpoint := { scheme := "https", host, region := "us-east-1" }
  let wrongClient : Blob.Client LeaninM :=
    { endpoint := wrongEndpoint, credentials, clock := pure timestamp }
  let wrongObj : Blob.S3.ObjectRef := { bucket, key := "live-leanin/wrong-region.txt" }
  match ← runS3 executor controls (Blob.S3.Object.putObject wrongClient wrongObj (.bytes probeBody)) with
  | .ok () =>
      IO.println s!"PASS {provider} wrong region accepted"
      match ← runS3 executor controls (Blob.S3.Object.deleteObject client wrongObj) with
      | .ok () => pure ()
      | .error (.service response) =>
          IO.println s!"FAIL {provider} wrong region cleanup: the provider refused with {response.code}"
      | .error _ =>
          IO.println s!"FAIL {provider} wrong region cleanup: the delete did not complete"
  | .error (.service response) =>
      IO.println s!"PASS {provider} wrong region refused/redirected ({response.code})"
  | .error error =>
      let stage :=
        match error with
        | .unsupported _ => "the provider descriptor refused the operation before dispatch"
        | .transport _ => "the carrier did not complete the exchange"
        | .build _ => "the request was not built"
        | .sign _ => "the request was not signed"
        | .decode _ => "the answer was not a typed S3 error document"
        | .service _ => "the provider answer was not classified"
      IO.println s!"FAIL {provider} wrong region: non-provider failure ({stage}); no provider refusal or redirect was observed"

private def azRun (executor : Executor) (controls : TransportLeanin.Controls)
    (account key : String) : IO Unit := do
  let endpoint : Blob.Azure.Client.Endpoint :=
    { scheme := "https", host := account ++ ".blob.core.windows.net", port := none }
  let credentials : Blob.Azure.Auth.Credentials :=
    { accountName := account
      accountKey := Blob.Azure.Auth.SecretKey.ofBytes (base64Decode key) }
  let seconds ← wallSeconds
  let client : Blob.Azure.Client.Client LeaninM :=
    { endpoint, auth := .sharedKey credentials, clock := pure seconds }
  let blob : Blob.Azure.Client.BlobRef := { container := "interop", blob := "live-leanin/probe.txt" }
  match ← runAzure executor controls (Blob.Azure.Client.putBlob client blob probeBody) with
  | .error error => IO.println s!"FAIL azure put: {repr error}"
  | .ok () => IO.println "PASS azure put"
  match ← runAzure executor controls (Blob.Azure.Client.headBlob client blob) with
  | .error error => IO.println s!"FAIL azure head: {repr error}"
  | .ok metadata => IO.println s!"PASS azure head ({metadata.etag})"
  match ← runAzure executor controls (Blob.Azure.Client.getBlob client blob) with
  | .error error => IO.println s!"FAIL azure get: {repr error}"
  | .ok result =>
      match ← runTransport executor controls (drain result.stream) with
      | .error error => IO.println s!"FAIL azure get body: {repr error}"
      | .ok body => IO.println s!"PASS azure get ({body.size} bytes)"
  match ← runAzure executor controls (Blob.Azure.Client.deleteBlob client blob) with
  | .error error => IO.println s!"FAIL azure delete: {repr error}"
  | .ok () => IO.println "PASS azure delete"

def run : IO UInt32 := do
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
  if !r2Bucket.isEmpty then
    s3Run executor controls "r2" r2Host "auto" r2Access r2Secret r2Bucket
  if !gcsBucket.isEmpty then
    s3Run executor controls "gcs" "storage.googleapis.com" "auto" gcsAccess gcsSecret gcsBucket
  if !azAccount.isEmpty && !azKey.isEmpty then
    azRun executor controls azAccount azKey
  pure 0

end LiveLeanin

def main : IO UInt32 := LiveLeanin.run
