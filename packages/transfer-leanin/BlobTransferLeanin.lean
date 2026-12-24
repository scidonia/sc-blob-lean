/-
  The shared file-transfer foundation over LeanIn's filesystem API.

  This root exports `BlobTransferLeanin.Common`: the `Blob.Transfer.Leanin` helpers over
  `LeanIn.FS.File` and `LeanIn.FS.Namespace` (`FileEnv`, `FileM`, `openDownloadTemp`,
  `openUploadSource`, `writeAllAt`, `readExactAt`, `commitRename`, and `failureOfFs`) that the
  transfer modes build on.

  Download is implemented in the submodule `BlobTransferLeanin.Download` (`DownloadRequest`,
  `DownloadFailure`, and `download`), and Upload in the submodule `BlobTransferLeanin.Upload`
  (`UploadPlan`, `planUpload`, and `uploadFile`); this root does not re-export the submodules.
  Consumers import `BlobTransferLeanin.Download` or `BlobTransferLeanin.Upload` directly.
-/
import BlobTransferLeanin.Common
