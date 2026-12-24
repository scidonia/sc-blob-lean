/-
  The shared file-transfer foundation over LeanIn's filesystem API.

  This root exports `BlobTransferLeanin.Common`: the `Blob.Transfer.Leanin` helpers over
  `LeanIn.FS.File` and `LeanIn.FS.Namespace` (`FileEnv`, `FileM`, `openDownloadTemp`,
  `openUploadSource`, `writeAllAt`, `readExactAt`, `commitRename`, and `failureOfFs`) that later
  transfer modes build on.

  Upload is implemented in the submodule `BlobTransferLeanin.Upload` (`UploadPlan`, `planUpload`,
  and `uploadFile`), and Download will arrive in a later submodule
  (`BlobTransferLeanin.Download`); this root does not re-export the submodules. Consumers import
  `BlobTransferLeanin.Upload` directly.
-/
import BlobTransferLeanin.Common
