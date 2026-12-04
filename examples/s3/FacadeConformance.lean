/-
  The downstream conformance check for the S3 client facade.

  This module imports the public `Blob` barrel and nothing else. Each facade operation is bound
  to its landed operation by definitional equality, so the facade cannot change an argument
  order, a result type, or a typed error without failing to compile here. The presign delegates
  are checked against the landed presign call with the same explicit instant and the same
  credential conversion.

  The check is compile-time only: it sends no request, reads no clock, and opens no socket.
-/
import Blob

/-! ## Object operations -/

example : @Blob.S3.Client.getObject = @Blob.S3.Object.getObject := rfl

example : @Blob.S3.Client.headObject = @Blob.S3.Object.headObject := rfl

example : @Blob.S3.Client.putObject = @Blob.S3.Object.putObject := rfl

example : @Blob.S3.Client.deleteObject = @Blob.S3.Object.deleteObject := rfl

/-! ## Listing operations and cursor -/

example : @Blob.S3.Client.listObjectsV2 = @Blob.S3.List.listObjectsV2 := rfl

example : @Blob.S3.Client.startCursor = @Blob.S3.List.Cursor.start := rfl

example : @Blob.S3.Client.nextPage = @Blob.S3.List.Cursor.next := rfl

/-! ## Multipart operations -/

example : @Blob.S3.Client.planMultipart = @Blob.S3.Multipart.plan := rfl

example : @Blob.S3.Client.createMultipartUpload =
    @Blob.S3.Multipart.createMultipartUpload := rfl

example : @Blob.S3.Client.uploadPart = @Blob.S3.Multipart.uploadPart := rfl

example : @Blob.S3.Client.completeMultipartUpload =
    @Blob.S3.Multipart.completeMultipartUpload := rfl

example : @Blob.S3.Client.abortMultipartUpload =
    @Blob.S3.Multipart.abortMultipartUpload := rfl

example : @Blob.S3.Client.listParts = @Blob.S3.Multipart.listParts := rfl

/-! ## Exact result and error types -/

example {m : Type → Type} [Monad m] [Blob.Transport m] (client : Blob.Client m)
    (object : Blob.S3.ObjectRef) (options : Blob.S3.Client.GetOptions) :
    (Blob.S3.Client.getObject client object options :
      m (Except Blob.S3.Client.ObjectFailure (Blob.S3.Client.GetResult m))) =
    Blob.S3.Object.getObject client object options := rfl

example {m : Type → Type} [Monad m] [Blob.Transport m] (client : Blob.Client m)
    (object : Blob.S3.ObjectRef) :
    (Blob.S3.Client.headObject client object :
      m (Except Blob.S3.Client.ObjectFailure Blob.S3.Client.Metadata)) =
    Blob.S3.Object.headObject client object := rfl

example {m : Type → Type} [Monad m] [Blob.Transport m] (client : Blob.Client m)
    (object : Blob.S3.ObjectRef) (body : Blob.S3.Client.PutBody)
    (options : Blob.S3.Client.PutOptions) :
    (Blob.S3.Client.putObject client object body options :
      m (Except Blob.S3.Client.ObjectFailure Unit)) =
    Blob.S3.Object.putObject client object body options := rfl

example {m : Type → Type} [Monad m] [Blob.Transport m] (client : Blob.Client m)
    (object : Blob.S3.ObjectRef) :
    (Blob.S3.Client.deleteObject client object :
      m (Except Blob.S3.Client.ObjectFailure Unit)) =
    Blob.S3.Object.deleteObject client object := rfl

example {m : Type → Type} [Monad m] [Blob.Transport m] (client : Blob.Client m)
    (bucket : String) (options : Blob.S3.Client.ListOptions) :
    (Blob.S3.Client.listObjectsV2 client bucket options :
      m (Except Blob.S3.Client.ListError Blob.S3.Client.ListPage)) =
    Blob.S3.List.listObjectsV2 client bucket options := rfl

example {m : Type → Type} [Monad m] [Blob.Transport m]
    (cursor : Blob.S3.Client.Cursor m) :
    (Blob.S3.Client.nextPage cursor :
      m (Except Blob.S3.Client.ListError
        (Option (Blob.S3.Client.ListPage × Blob.S3.Client.Cursor m)))) =
    Blob.S3.List.Cursor.next cursor := rfl

example (inputLength partSize : Nat) :
    (Blob.S3.Client.planMultipart inputLength partSize :
      Except Blob.S3.Client.PlanError Blob.S3.Client.Plan) =
    Blob.S3.Multipart.plan inputLength partSize := rfl

example {m : Type → Type} [Monad m] [Blob.Transport m] (client : Blob.Client m)
    (object : Blob.S3.ObjectRef) (contentType : Option String) :
    (Blob.S3.Client.createMultipartUpload client object contentType :
      m (Except Blob.S3.Client.MultipartFailure String)) =
    Blob.S3.Multipart.createMultipartUpload client object contentType := rfl

example {m : Type → Type} [Monad m] [Blob.Transport m] (client : Blob.Client m)
    (object : Blob.S3.ObjectRef) (uploadId : String) (partNumber : Nat)
    (body : Blob.S3.Client.PartBody) :
    (Blob.S3.Client.uploadPart client object uploadId partNumber body :
      m (Except Blob.S3.Client.MultipartFailure String)) =
    Blob.S3.Multipart.uploadPart client object uploadId partNumber body := rfl

example {m : Type → Type} [Monad m] [Blob.Transport m] (client : Blob.Client m)
    (object : Blob.S3.ObjectRef) (uploadId : String) (parts : Array (Nat × String)) :
    (Blob.S3.Client.completeMultipartUpload client object uploadId parts :
      m (Except Blob.S3.Client.MultipartFailure Unit)) =
    Blob.S3.Multipart.completeMultipartUpload client object uploadId parts := rfl

example {m : Type → Type} [Monad m] [Blob.Transport m] (client : Blob.Client m)
    (object : Blob.S3.ObjectRef) (uploadId : String) :
    (Blob.S3.Client.abortMultipartUpload client object uploadId :
      m (Except Blob.S3.Client.MultipartFailure Unit)) =
    Blob.S3.Multipart.abortMultipartUpload client object uploadId := rfl

example {m : Type → Type} [Monad m] [Blob.Transport m] (client : Blob.Client m)
    (object : Blob.S3.ObjectRef) (uploadId : String)
    (options : Blob.S3.Client.ListPartsOptions) :
    (Blob.S3.Client.listParts client object uploadId options :
      m (Except Blob.S3.Client.MultipartFailure Blob.S3.Client.PartsPage)) =
    Blob.S3.Multipart.listParts client object uploadId options := rfl

/-! ## Presign delegates -/

example {m : Type → Type} (client : Blob.Client m) (object : Blob.S3.ObjectRef)
    (epochSeconds expiresSeconds : Nat) (headers : Array (String × String)) :
    (Blob.S3.Client.presignGet client object epochSeconds expiresSeconds headers :
      Except Blob.S3.Presign.Error Blob.S3.Presign.PresignedUrl) =
    Blob.S3.Presign.presignGet client.endpoint object
      (Blob.S3.Presign.Credentials.of client.credentials.accessKeyId
        client.credentials.secretAccessKey client.credentials.sessionToken)
      epochSeconds expiresSeconds headers := rfl

example {m : Type → Type} (client : Blob.Client m) (object : Blob.S3.ObjectRef)
    (epochSeconds expiresSeconds : Nat) (headers : Array (String × String)) :
    (Blob.S3.Client.presignPut client object epochSeconds expiresSeconds headers :
      Except Blob.S3.Presign.Error Blob.S3.Presign.PresignedUrl) =
    Blob.S3.Presign.presignPut client.endpoint object
      (Blob.S3.Presign.Credentials.of client.credentials.accessKeyId
        client.credentials.secretAccessKey client.credentials.sessionToken)
      epochSeconds expiresSeconds headers := rfl
