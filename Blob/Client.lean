/-
  The high-level S3 client surface.

  This module names the operations and values a caller reaches through one `Blob.Client`:
  the object exchange, the one-page listing and its cursor, the multipart lifecycle, and the
  presigned link. Every operation here is the landed operation under a shorter name, so the
  result type, the typed error, and the behavior are exactly the ones the operation module
  defines. Nothing is retried, redirected, timed, retyped, or decoded a second time.

  The caller still supplies the endpoint (including the region), the credential, the clock
  effect, and the `Blob.Transport` instance. The pure presign delegates read the endpoint and
  credential from that client and take the epoch second explicitly; they read no clock and open
  no socket.

  The existing low-level `Blob.Client` value is unchanged: this module adds a namespace beside
  it, not a second client state.
-/
import Blob.Transport
import Blob.S3.Object
import Blob.S3.List
import Blob.S3.Multipart
import Blob.S3.Presign

namespace Blob.S3

/-! The S3 operation surface over one caller-supplied `Blob.Client`. The aliases preserve each
landed function's signature and typed error, and the presign delegates preserve the landed
presign result and error types. -/
namespace Client

/-! ## Object values and operations -/

/-- The metadata a GET or HEAD response carries. -/
abbrev Metadata := Blob.S3.Object.Metadata

/-- One object read, once its head has been received. -/
abbrev GetResult := Blob.S3.Object.GetResult

/-- Why an object operation did not return a result. -/
abbrev ObjectFailure := Blob.S3.Object.Failure

/-- The optional headers a GET carries. -/
abbrev GetOptions := Blob.S3.Object.GetOptions

/-- The body of a PUT: whole bytes, or a replayable source the client never opens. -/
abbrev PutBody := Blob.S3.Object.PutBody

/-- The optional headers a PUT carries. -/
abbrev PutOptions := Blob.S3.Object.PutOptions

export Blob.S3.Object (getObject headObject putObject deleteObject)

/-! ## Listing values and operations -/

/-- The `ListObjectsV2` request options. -/
abbrev ListOptions := Blob.S3.ListOptions

/-- One page of a V2 listing. -/
abbrev ListPage := Blob.S3.ListPage

/-- Why a listing operation did not produce a page. -/
abbrev ListError := Blob.S3.List.Error

/-- A value cursor over a listing. -/
abbrev Cursor := Blob.S3.List.Cursor

export Blob.S3.List (listObjectsV2)

/-- Start a listing cursor at the supplied options. -/
abbrev startCursor : {m : Type → Type} → (client : Blob.Client m) → (bucket : String) →
    (options : Blob.S3.ListOptions := {}) → Blob.S3.List.Cursor m :=
  @Blob.S3.List.Cursor.start

/-- Fetch the next page and its successor; a terminal cursor sends nothing. -/
abbrev nextPage : {m : Type → Type} → (cursor : Blob.S3.List.Cursor m) → [Monad m] →
    [Blob.Transport m] →
    m (Except Blob.S3.List.Error (Option (Blob.S3.ListPage × Blob.S3.List.Cursor m))) :=
  @Blob.S3.List.Cursor.next

/-! ## Multipart values and operations -/

/-- One part of a multipart plan. -/
abbrev PlannedPart := Blob.S3.Multipart.PlannedPart

/-- A complete split of a declared input. -/
abbrev Plan := Blob.S3.Multipart.Plan

/-- Why a declared input length and selected part size cannot be planned. -/
abbrev PlanError := Blob.S3.Multipart.PlanError

/-- One part as a ListParts page reports it. -/
abbrev PartSummary := Blob.S3.Multipart.PartSummary

/-- One ListParts response page. -/
abbrev PartsPage := Blob.S3.Multipart.PartsPage

/-- The optional range a ListParts request asks for. -/
abbrev ListPartsOptions := Blob.S3.Multipart.ListPartsOptions

/-- The body of an UploadPart request. -/
abbrev PartBody := Blob.S3.Multipart.PartBody

/-- Why a multipart operation did not return a result. -/
abbrev MultipartFailure := Blob.S3.Multipart.Failure

/-- Split a declared input into contiguous parts, or refuse the request. -/
abbrev planMultipart : Nat → Nat → Except Blob.S3.Multipart.PlanError Blob.S3.Multipart.Plan :=
  @Blob.S3.Multipart.plan

export Blob.S3.Multipart
  (createMultipartUpload uploadPart completeMultipartUpload abortMultipartUpload listParts)

/-! ## Presigned links -/

/-- Presign a `GET` for one object from the client's endpoint and credential. `epochSeconds` is
the explicit instant the signature covers; nothing here reads a clock, sends a request, or logs
the returned bearer value. -/
def presignGet {m : Type → Type} (client : Blob.Client m) (object : Blob.S3.ObjectRef)
    (epochSeconds : Nat) (expiresSeconds : Nat := 3600)
    (headers : Array (String × String) := #[]) :
    Except Blob.S3.Presign.Error Blob.S3.Presign.PresignedUrl :=
  Blob.S3.Presign.presignGet client.endpoint object
    (Blob.S3.Presign.Credentials.of client.credentials.accessKeyId
      client.credentials.secretAccessKey client.credentials.sessionToken)
    epochSeconds expiresSeconds headers

/-- Presign a `PUT` for one object from the client's endpoint and credential. The method is part
of the canonical request, so this link differs from the `GET` link for the same inputs. -/
def presignPut {m : Type → Type} (client : Blob.Client m) (object : Blob.S3.ObjectRef)
    (epochSeconds : Nat) (expiresSeconds : Nat := 3600)
    (headers : Array (String × String) := #[]) :
    Except Blob.S3.Presign.Error Blob.S3.Presign.PresignedUrl :=
  Blob.S3.Presign.presignPut client.endpoint object
    (Blob.S3.Presign.Credentials.of client.credentials.accessKeyId
      client.credentials.secretAccessKey client.credentials.sessionToken)
    epochSeconds expiresSeconds headers

end Client

end Blob.S3
