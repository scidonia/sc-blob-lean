/-
  The shared file-transfer foundation over LeanIn's filesystem API.

  This root exports `BlobTransferLeanin.Common`: the `Blob.Transfer.Leanin` helpers over
  `LeanIn.FS.File` and `LeanIn.FS.Namespace` (`FileEnv`, `FileM`, `openDownloadTemp`,
  `openUploadSource`, `writeAllAt`, `readExactAt`, `commitRename`, and `failureOfFs`) that later
  transfer modes build on.

  Download and Upload arrive as later submodules (`BlobTransferLeanin.Download`,
  `BlobTransferLeanin.Upload`); this root does not re-export those future modules. Consumers import
  them directly once they exist.
-/
import BlobTransferLeanin.Common
