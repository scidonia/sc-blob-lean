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
