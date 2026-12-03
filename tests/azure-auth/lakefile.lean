import Lake
open Lake DSL

/-!
The public-route contract for `Blob.Azure.Auth`.

A downstream Lake package imports the module root and invokes only its exported functions and
explicit wire accessors. The root `blob` package is required as a path dependency, exactly as a
consumer outside this repository would depend on it.
-/

package «blob-azure-auth-test» where
  version := v!"0.1.0"
  description := "The public-route contract for Blob.Azure.Auth."
  keywords := #["blob", "azure", "auth", "contract"]
  license := "Apache-2.0"
  fixedToolchain := false

require blob from "../.."

@[default_target]
lean_exe «blob-azure-auth-contract» where
  root := `AuthContract
