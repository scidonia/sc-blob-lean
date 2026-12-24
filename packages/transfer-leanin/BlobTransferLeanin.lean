/-
  The shared file-transfer foundation over LeanIn's filesystem API.

  This root exports `BlobTransferLeanin.Common`: the `Blob.Transfer.Leanin` helpers over
  `LeanIn.FS.File` and `LeanIn.FS.Namespace` (`FileEnv`, `FileM`, `openDownloadTemp`,
  `openUploadSource`, `writeAllAt`, `readExactAt`, `commitRename`, and `failureOfFs`) that the
  transfer modes build on.

  Download arrives as the `BlobTransferLeanin.Download` submodule (import it directly; this root
  does not re-export it). Upload arrives as a later submodule.
-/
import BlobTransferLeanin.Common
