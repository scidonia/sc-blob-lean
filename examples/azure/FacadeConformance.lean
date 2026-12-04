/-
  The downstream conformance check for the Azure client facade.

  This module imports `Blob.Azure.Facade` and nothing else. Every facade operation is bound to
  its landed `Blob.Azure.Client` operation by definitional equality, so the facade cannot change
  an argument order, a result type, or a typed failure without failing to compile here. The
  aliases the facade publishes are checked against the client's own types, and the service-SAS
  renderer is checked against the client's renderer.

  The facade names no runtime adapter, and this module imports none: the transport stays
  caller-supplied, and the root library stays pure. The check is compile-time only; it sends no
  request, reads no clock, and opens no socket.
-/
import Blob.Azure.Facade

namespace AzureFacadeConformance

/-! ## Blob operations -/

example : @Blob.Azure.Facade.getBlob = @Blob.Azure.Client.getBlob := rfl

example : @Blob.Azure.Facade.headBlob = @Blob.Azure.Client.headBlob := rfl

example : @Blob.Azure.Facade.putBlob = @Blob.Azure.Client.putBlob := rfl

example : @Blob.Azure.Facade.deleteBlob = @Blob.Azure.Client.deleteBlob := rfl

example : @Blob.Azure.Facade.uploadBlocks = @Blob.Azure.Client.uploadBlocks := rfl

/-! ## Container operations -/

example : @Blob.Azure.Facade.createContainer = @Blob.Azure.Client.createContainer := rfl

example : @Blob.Azure.Facade.deleteContainer = @Blob.Azure.Client.deleteContainer := rfl

example : @Blob.Azure.Facade.listContainers = @Blob.Azure.Client.listContainers := rfl

/-! ## Service-SAS construction -/

example : @Blob.Azure.Facade.blobServiceSasUrl = @Blob.Azure.Client.blobServiceSasUrl := rfl

example : @Blob.Azure.Facade.SasUrl.render = @Blob.Azure.Client.SasUrl.render := rfl

/-! ## Exact result and error types -/

example {m : Type → Type} [Monad m] [Blob.Transport m]
    (client : Blob.Azure.Facade.Client m) (blob : Blob.Azure.Facade.BlobRef) :
    (Blob.Azure.Facade.getBlob client blob :
      m (Except Blob.Azure.Facade.Failure (Blob.Azure.Facade.GetResult m))) =
    Blob.Azure.Client.getBlob client blob := rfl

example {m : Type → Type} [Monad m] [Blob.Transport m]
    (client : Blob.Azure.Facade.Client m) (blob : Blob.Azure.Facade.BlobRef) :
    (Blob.Azure.Facade.headBlob client blob :
      m (Except Blob.Azure.Facade.Failure Blob.Azure.Facade.Metadata)) =
    Blob.Azure.Client.headBlob client blob := rfl

example {m : Type → Type} [Monad m] [Blob.Transport m]
    (client : Blob.Azure.Facade.Client m) (blob : Blob.Azure.Facade.BlobRef)
    (body : ByteArray) :
    (Blob.Azure.Facade.putBlob client blob body :
      m (Except Blob.Azure.Facade.Failure Unit)) =
    Blob.Azure.Client.putBlob client blob body := rfl

example {m : Type → Type} [Monad m] [Blob.Transport m]
    (client : Blob.Azure.Facade.Client m) (blob : Blob.Azure.Facade.BlobRef) :
    (Blob.Azure.Facade.deleteBlob client blob :
      m (Except Blob.Azure.Facade.Failure Unit)) =
    Blob.Azure.Client.deleteBlob client blob := rfl

example {m : Type → Type} [Monad m] [Blob.Transport m]
    (client : Blob.Azure.Facade.Client m) (blob : Blob.Azure.Facade.BlobRef)
    (blocks : Array Blob.Azure.Facade.Block) :
    (Blob.Azure.Facade.uploadBlocks client blob blocks :
      m (Except Blob.Azure.Facade.Failure Unit)) =
    Blob.Azure.Client.uploadBlocks client blob blocks := rfl

example {m : Type → Type} [Monad m] [Blob.Transport m]
    (client : Blob.Azure.Facade.Client m) (container : String) :
    (Blob.Azure.Facade.createContainer client container :
      m (Except Blob.Azure.Facade.Failure Unit)) =
    Blob.Azure.Client.createContainer client container := rfl

example {m : Type → Type} [Monad m] [Blob.Transport m]
    (client : Blob.Azure.Facade.Client m) (container : String) :
    (Blob.Azure.Facade.deleteContainer client container :
      m (Except Blob.Azure.Facade.Failure Unit)) =
    Blob.Azure.Client.deleteContainer client container := rfl

example {m : Type → Type} [Monad m] [Blob.Transport m]
    (client : Blob.Azure.Facade.Client m)
    (options : Blob.Azure.Facade.ListContainersOptions) :
    (Blob.Azure.Facade.listContainers client options :
      m (Except Blob.Azure.Facade.Failure Blob.Azure.Facade.ListContainersPage)) =
    Blob.Azure.Client.listContainers client options := rfl

example (endpoint : Blob.Azure.Facade.Endpoint) (blob : Blob.Azure.Facade.BlobRef)
    (credentials : Blob.Azure.Facade.Credentials)
    (options : Blob.Azure.Facade.ServiceSasOptions) :
    (Blob.Azure.Facade.blobServiceSasUrl endpoint blob credentials options :
      Except Blob.Azure.Facade.Failure Blob.Azure.Facade.SasUrl) =
    Blob.Azure.Client.blobServiceSasUrl endpoint blob credentials options := rfl

/-! ## Published aliases -/

example : Blob.Azure.Facade.Failure = Blob.Azure.Client.Failure := rfl

example : Blob.Azure.Facade.Unsupported = Blob.Azure.Client.Unsupported := rfl

example : Blob.Azure.Facade.Endpoint = Blob.Azure.Client.Endpoint := rfl

example : Blob.Azure.Facade.BlobRef = Blob.Azure.Client.BlobRef := rfl

example : Blob.Azure.Facade.Credentials = Blob.Azure.Client.Credentials := rfl

example : Blob.Azure.Facade.Auth = Blob.Azure.Client.Auth := rfl

example : Blob.Azure.Facade.Metadata = Blob.Azure.Client.Metadata := rfl

example : Blob.Azure.Facade.ListContainersOptions = Blob.Azure.Client.ListContainersOptions := rfl

example : Blob.Azure.Facade.ListContainersPage = Blob.Azure.Xml.ListContainersPage := rfl

example : Blob.Azure.Facade.ContainerSummary = Blob.Azure.Xml.ContainerSummary := rfl

example : Blob.Azure.Facade.ServiceSasOptions = Blob.Azure.Client.ServiceSasOptions := rfl

example : Blob.Azure.Facade.Capabilities = Blob.Azure.Client.Capabilities := rfl

example : Blob.Azure.Facade.SasUrl = Blob.Azure.Client.SasUrl := rfl

example : Blob.Azure.Facade.apiVersion = Blob.Azure.Client.apiVersion := rfl

example : Blob.Azure.Facade.serviceSasVersion = Blob.Azure.Client.serviceSasVersion := rfl

example : Blob.Azure.Facade.capabilities = Blob.Azure.Client.capabilities := rfl

end AzureFacadeConformance
