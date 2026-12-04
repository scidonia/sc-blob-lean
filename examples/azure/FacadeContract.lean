/-
  The Azure facade route contract.

  A downstream application imports `Blob.Azure.Facade` and calls only its operations. Each case
  below names one facade operation, or an explicitly ordered flow of them, drives it against the
  scripted loopback peer in `peer.c` (or, for the service-SAS builder, against no external system
  at all), and asserts the observable outcome in the same terms the facade promises: the requests
  the peer received, the response bytes, the decoded container page, the parsed SAS fields, the
  response metadata, the staged and committed block operands, or the typed failure.

  The only network is the peer bound to `127.0.0.1` on an ephemeral port. The peer records the
  parsed method, the request target with every `sig` value redacted, and the received body; it
  records no Authorization field and never prints a target. The fixed clock and credentials are
  synthetic. Assertion labels are generic: a failure does not echo a provider marker, response
  body, failure representation, SAS URL, signature, or raw target.

  `run-contract.sh AZF<n>` builds this executable only and runs the selected case, so the
  compile-only conformance module cannot mask an assertion failure.
-/
import Blob.Azure.Facade
import BlobTransportStd

namespace AzureFacadeContract

open Blob (TransportError)

/-! ## Reporting -/

structure Reporter where
  failures : IO.Ref Nat
  total : IO.Ref Nat

namespace Reporter

def new : IO Reporter := do
  pure { failures := ← IO.mkRef 0, total := ← IO.mkRef 0 }

def pass (reporter : Reporter) (label : String) : IO Unit := do
  reporter.total.modify (· + 1)
  IO.println s!"PASS {label}"

def fail (reporter : Reporter) (label : String) : IO Unit := do
  reporter.total.modify (· + 1)
  reporter.failures.modify (· + 1)
  IO.println s!"FAIL {label}: the condition was false"

def check (reporter : Reporter) (label : String) (condition : Bool) : IO Unit :=
  if condition then reporter.pass label else reporter.fail label

end Reporter

/-! ## The loopback peer -/

structure Peer where
  port : Nat
  child : IO.Process.Child { stdin := .piped, stdout := .piped, stderr := .inherit }

private def readLineFrom (handle : IO.FS.Handle) (limit : Nat) : IO String := do
  let mut bytes : Array UInt8 := #[]
  let mut go := true
  while go && bytes.size < limit do
    let chunk ← handle.read 1
    if chunk.size == 0 then
      go := false
    else if chunk.get! 0 == 10 then
      go := false
    else
      bytes := bytes.push (chunk.get! 0)
  pure (String.fromUTF8? (ByteArray.mk bytes) |>.getD "")

private def stopPeer (peer : Peer) : IO Unit := do
  try peer.child.kill catch _ => pure ()
  try let _ ← peer.child.wait catch _ => pure ()

private def startPeer (executable mode capturePath fixturesDir : String) : IO Peer := do
  let child : IO.Process.Child { stdin := .piped, stdout := .piped, stderr := .inherit } ←
    IO.Process.spawn {
      cmd := executable
      args := #[mode, capturePath, fixturesDir]
      stdin := .piped
      stdout := .piped
      stderr := .inherit }
  let line ← readLineFrom child.stdout 128
  let text := line.trimAscii.toString
  let port? : Option Nat :=
    if text.startsWith "PORT " then (text.drop 5).toString.toNat? else none
  match port? with
  | some port => pure { port, child }
  | none => do
      try child.kill catch _ => pure ()
      throw (IO.userError s!"the peer printed {reprStr text} instead of a port line")

private def withPeer (reporter : Reporter) (executable mode capturePath fixturesDir : String)
    (body : Peer → IO Unit) : IO Unit := do
  try
    let peer ← startPeer executable mode capturePath fixturesDir
    let outcome ←
      try
        body peer
        pure none
      catch error => pure (some error)
    stopPeer peer
    match outcome with
    | none => pure ()
    | some _ => reporter.fail s!"peer {mode}"
  catch _ => reporter.fail s!"peer {mode} starts"

private def sendControl (peer : Peer) (text : String) : IO Unit := do
  peer.child.stdin.putStr (text ++ "\n")
  peer.child.stdin.flush

private def readControl (peer : Peer) (expected : String) : IO Unit := do
  let line ← readLineFrom peer.child.stdout 128
  let text := line.trimAscii.toString
  if text != expected then
    throw (IO.userError "the peer answered an unexpected control line")

private def finishPeer (peer : Peer) : IO Unit := do
  sendControl peer "FINISH"
  readControl peer "DONE"
  let code ← peer.child.wait
  if code != 0 then
    throw (IO.userError "the peer exited nonzero")

/-! ## Capture parsing -/

structure Capture where
  method : String := ""
  target : String := ""
  length : Nat := 0
  bodyHex : String := ""

private def splitFirst (text : String) : String × String :=
  match text.splitOn " " with
  | [] => ("", "")
  | [one] => (one, "")
  | one :: rest => (one, String.intercalate " " rest)

private def parseCaptures (text : String) : Array Capture :=
  Id.run do
    let mut records : Array Capture := #[]
    let mut current : Capture := {}
    let mut started := false
    for raw in text.splitOn "\n" do
      let line := raw.trimAscii.toString
      if !line.isEmpty then
        let (tag, rest) := splitFirst line
        match tag with
        | "REQUEST" => do
            if started then records := records.push current
            current := {}
            started := true
        | "METHOD" => current := { current with method := rest }
        | "TARGET" => current := { current with target := rest }
        | "LENGTH" => current := { current with length := rest.toNat?.getD 0 }
        | "BODY" => current := { current with bodyHex := rest }
        | _ => pure ()
    if started then records := records.push current
    records

private def readCaptures (path : String) : IO (Array Capture) := do
  pure (parseCaptures (← IO.FS.readFile path))

/-! ## Value helpers -/

private def hasSubstring (text needle : String) : Bool :=
  (text.splitOn needle).length > 1

private def targetPath (target : String) : String :=
  match target.splitOn "?" with
  | path :: _ => path
  | [] => target

private def captureQueryValue? (target name : String) : Option String :=
  match target.splitOn "?" with
  | [_] => none
  | _path :: rest =>
      let query := String.intercalate "?" rest
      (query.splitOn "&").findSome? fun part =>
        match part.splitOn "=" with
        | [key, value] => if key == name then some value else none
        | [key] => if key == name then some "" else none
        | key :: more => if key == name then some (String.intercalate "=" more) else none
        | [] => none
  | [] => none

private def urlQueryValue? (url : Http.Url) (name : String) : Option String :=
  match url.query with
  | .empty => none
  | .params pairs => (pairs.find? (fun pair => pair.1 == name)).map (fun pair => pair.2)
  | .raw text =>
      if text.isEmpty then none
      else
        (text.splitOn "&").findSome? fun part =>
          match part.splitOn "=" with
          | [key, value] => if key == name then some value else none
          | [key] => if key == name then some "" else none
          | key :: more => if key == name then some (String.intercalate "=" more) else none
          | [] => none

private def hexValue? (c : Char) : Option UInt8 :=
  let n := c.toNat
  if 48 ≤ n && n ≤ 57 then some (UInt8.ofNat (n - 48))
  else if 65 ≤ n && n ≤ 70 then some (UInt8.ofNat (n - 55))
  else if 97 ≤ n && n ≤ 102 then some (UInt8.ofNat (n - 87))
  else none

private def percentDecode? (text : String) : Option String :=
  let rec go (chars : List Char) (out : Array UInt8) : Option (Array UInt8) :=
    match chars with
    | [] => some out
    | '%' :: high :: low :: rest =>
        match hexValue? high, hexValue? low with
        | some h, some l => go rest (out.push (h * 16 + l))
        | _, _ => none
    | '%' :: _ => none
    | c :: rest =>
        if c.toNat < 256 then go rest (out.push (UInt8.ofNat c.toNat)) else none
  match go text.toList #[] with
  | some bytes => String.fromUTF8? (ByteArray.mk bytes)
  | none => none

private def bytesToHex (bytes : ByteArray) : String :=
  Id.run do
    let hex := "0123456789abcdef".toList.toArray
    let mut out : Array Char := #[]
    for byte in bytes.toList do
      out := out.push (hex.getD (byte.toNat / 16) '0')
      out := out.push (hex.getD (byte.toNat % 16) '0')
    String.ofList out.toList

private def hexToBytes? (text : String) : Option ByteArray :=
  let rec go (chars : List Char) (out : Array UInt8) : Option (Array UInt8) :=
    match chars with
    | [] => some out
    | high :: low :: rest =>
        match hexValue? high, hexValue? low with
        | some h, some l => go rest (out.push (h * 16 + l))
        | _, _ => none
    | [_] => none
  match go text.toList #[] with
  | some bytes => some (ByteArray.mk bytes)
  | none => none

/-- The ordered identifiers of a `Put Block List` document carried by a captured request body. -/
private def parseBlockIds (body : ByteArray) : Option (Array String) :=
  match Blob.Xml.parse body with
  | .error _ => none
  | .ok root =>
      if root.name != "BlockList" then
        none
      else
        some ((Blob.Xml.Element.childrenNamed root "Latest").map Blob.Xml.Element.text)

/-! ## Fixed inputs and client construction -/

private def fixedEpoch : Nat := 1435361952

private def credentials : Blob.Azure.Facade.Credentials :=
  { accountName := "contractaccount"
    accountKey := Blob.Azure.Auth.SecretKey.ofBytes "contract-shared-key".toUTF8 }

private def stdConfig : TransportStd.Config :=
  { deadline := some (Std.Time.Millisecond.Offset.ofNat 10000) }

private def runStd (action : Blob.Transport.Std.StdM α) : IO α :=
  Blob.Transport.Std.runStd stdConfig action

private def clientFor (port : Nat) (auth : Blob.Azure.Facade.Auth) :
    Blob.Azure.Facade.Client Blob.Transport.Std.StdM :=
  { endpoint := { scheme := "http", host := "127.0.0.1", port := some port }
    auth := auth
    clock := pure fixedEpoch }

private partial def drainBytes (stream : Blob.Stream Blob.Transport.Std.StdM)
    (body : ByteArray) : IO (Except TransportError ByteArray) := do
  match ← runStd stream.next with
  | .error error => pure (.error error)
  | .ok none => pure (.ok body)
  | .ok (some (.data bytes)) => drainBytes stream (body.append bytes)
  | .ok (some (.trailers _)) => drainBytes stream body

/-! ## AZF1 — PUT sends the input blob and body -/

private def checkAZF1 (reporter : Reporter) (executable captureDir fixtures : String) : IO Unit :=
  withPeer reporter executable "put" (captureDir ++ "/azf1.txt") fixtures fun peer => do
    let body : ByteArray := "b15-payload".toUTF8
    let blob : Blob.Azure.Facade.BlobRef := { container := "media", blob := "hero.png" }
    let client := clientFor peer.port (.sharedKey credentials)
    let result ← runStd (Blob.Azure.Facade.putBlob client blob body)
    finishPeer peer
    let captures ← readCaptures (captureDir ++ "/azf1.txt")
    let expectedTarget := "/" ++ blob.container ++ "/" ++ blob.blob
    let bound :=
      match result with
      | .ok () =>
          captures.size == 1 &&
            (match captures[0]? with
             | some capture =>
                 capture.method == "PUT" &&
                   capture.target == expectedTarget &&
                   capture.length == body.size &&
                   capture.bodyHex == bytesToHex body
             | none => false)
      | .error _ => false
    reporter.check
      "AZF1 Then: peer received PUT for the input BlobRef and exact input body" bound

/-! ## AZF2 — PUT then GET returns the exact bytes written -/

private def checkAZF2 (reporter : Reporter) (mode executable captureDir fixtures : String) :
    IO Unit :=
  withPeer reporter executable mode (captureDir ++ "/azf2.txt") fixtures fun peer => do
    let body : ByteArray := "b15-payload".toUTF8
    let blob : Blob.Azure.Facade.BlobRef := { container := "media", blob := "hero.png" }
    let client := clientFor peer.port (.sharedKey credentials)
    let putResult ← runStd (Blob.Azure.Facade.putBlob client blob body)
    let getResult ← runStd (Blob.Azure.Facade.getBlob client blob)
    let mut drained : Option ByteArray := none
    match getResult with
    | .ok value =>
        match ← drainBytes value.stream .empty with
        | .ok bytes => drained := some bytes
        | .error _ => pure ()
        runStd value.stream.close
    | .error _ => pure ()
    finishPeer peer
    let captures ← readCaptures (captureDir ++ "/azf2.txt")
    let expectedTarget := "/" ++ blob.container ++ "/" ++ blob.blob
    let putOk :=
      match putResult with
      | .ok () => true
      | .error _ => false
    let requestsBound :=
      captures.size == 2 &&
        (match captures[0]?, captures[1]? with
         | some put, some get =>
             put.method == "PUT" &&
               put.target == expectedTarget &&
               put.length == body.size &&
               put.bodyHex == bytesToHex body &&
               get.method == "GET" &&
               get.target == expectedTarget
         | _, _ => false)
    let roundTrip :=
      match drained with
      | some bytes => bytes == body
      | none => false
    reporter.check
      "AZF2 Then: GET bytes equal the body PUT to the same BlobRef"
      (putOk && requestsBound && roundTrip)

/-! ## AZF3 — List Containers uses the exact service-root route -/

private def checkAZF3 (reporter : Reporter) (executable captureDir fixtures : String) : IO Unit :=
  withPeer reporter executable "list" (captureDir ++ "/azf3.txt") fixtures fun peer => do
    let namePrefix : String := "contract-"
    let options : Blob.Azure.Facade.ListContainersOptions := { namePrefix := some namePrefix }
    let client := clientFor peer.port (.sharedKey credentials)
    let result ← runStd (Blob.Azure.Facade.listContainers client options)
    finishPeer peer
    let captures ← readCaptures (captureDir ++ "/azf3.txt")
    let bound :=
      match result with
      | .ok page =>
          let names := page.containers.map (fun container => container.name)
          names == #["contract-media"] &&
            names.all (fun name => name.startsWith namePrefix) &&
            page.nextMarker == some "cursor-A" &&
            captures.size == 1 &&
            (match captures[0]? with
             | some capture =>
                 capture.method == "GET" &&
                   targetPath capture.target == "/" &&
                   captureQueryValue? capture.target "comp" == some "list" &&
                   captureQueryValue? capture.target "prefix" == options.namePrefix
             | none => false)
      | .error _ => false
    reporter.check
      "AZF3 Then: parsed container page and exact route bind to the prefix input" bound

/-! ## AZF4 — Service-SAS URL binds supported inputs -/

private def checkAZF4 (reporter : Reporter) : IO Unit := do
  let endpoint : Blob.Azure.Facade.Endpoint :=
    { scheme := "https", host := "contractaccount.blob.core.windows.net" }
  let blob : Blob.Azure.Facade.BlobRef := { container := "archive", blob := "2026/report.csv" }
  let options : Blob.Azure.Facade.ServiceSasOptions :=
    { signedPermissions := "r"
      signedExpiry := "2030-01-02T00:00:00Z"
      signedVersion := Blob.Azure.Facade.serviceSasVersion }
  let bound :=
    match Blob.Azure.Facade.blobServiceSasUrl endpoint blob credentials options with
    | .error _ => false
    | .ok sas =>
        let rendered := Blob.Azure.Facade.SasUrl.render sas
        match Http.Url.parse? rendered with
        | none => false
        | some url =>
            let expectedPath := "/" ++ blob.container ++ "/" ++ blob.blob
            let signaturePresent :=
              match urlQueryValue? url "sig" with
              | some signature => !signature.isEmpty
              | none => false
            url.scheme == endpoint.scheme &&
              url.host == endpoint.host &&
              url.path == expectedPath &&
              urlQueryValue? url "sp" == some options.signedPermissions &&
              (urlQueryValue? url "se").bind percentDecode? == some options.signedExpiry &&
              urlQueryValue? url "sr" == some "b" &&
              urlQueryValue? url "sv" == some options.signedVersion &&
              signaturePresent
  reporter.check "AZF4 Then: parsed SAS fields bind to endpoint, BlobRef, and options" bound

/-! ## AZF5 — Service-SAS GET failure exposes status only -/

private def checkAZF5 (reporter : Reporter) (executable captureDir fixtures : String) : IO Unit := do
  let marker : String := "AZF5-provider-marker"
  let fixtureText ← IO.FS.readFile (fixtures ++ "/service-sas-error.xml")
  reporter.check
    "AZF5 control: the detector finds the provider marker in the response fixture"
    (hasSubstring fixtureText marker)
  let rawSignature : String := "contract-/sas+signature=="
  let encodedSignature : String := Http.percentEncode rawSignature
  withPeer reporter executable "sas-error" (captureDir ++ "/azf5.txt") fixtures fun peer => do
    let blob : Blob.Azure.Facade.BlobRef := { container := "media", blob := "hero.png" }
    let url : Http.Url :=
      { scheme := "http"
        host := "127.0.0.1"
        port := some peer.port
        path := "/" ++ blob.container ++ "/" ++ blob.blob
        query := .params #[("sv", Blob.Azure.Facade.serviceSasVersion), ("sr", "b"),
          ("sp", "r"), ("se", "2030-01-02T00:00:00Z"), ("sig", encodedSignature)] }
    let client := clientFor peer.port (.serviceSas url)
    let result ← runStd (Blob.Azure.Facade.getBlob client blob)
    finishPeer peer
    let capturePath := captureDir ++ "/azf5.txt"
    let captures ← readCaptures capturePath
    let captureText ← IO.FS.readFile capturePath
    let statusOnly :=
      match result with
      | .error (.status status) => status.code == 403
      | _ => false
    reporter.check "AZF5 Then: service-SAS GET returns status-only 403" statusOnly
    let representationOmits :=
      match result with
      | .error failure => !hasSubstring (reprStr failure) marker
      | .ok _ => false
    reporter.check "AZF5: the failure representation omits the provider marker"
      representationOmits
    let expectedTarget := "/" ++ blob.container ++ "/" ++ blob.blob
    let targetBound :=
      captures.size == 1 &&
        (match captures[0]? with
         | some capture =>
             capture.method == "GET" &&
               targetPath capture.target == expectedTarget &&
               captureQueryValue? capture.target "sig" == some "<redacted>"
         | none => false)
    reporter.check
      "AZF5: captured GET target names the requested blob with the signature redacted"
      targetBound
    reporter.check "AZF5: the peer capture holds no signature text"
      (!hasSubstring captureText rawSignature && !hasSubstring captureText encodedSignature)

/-! ## AZF6 — HEAD metadata binds to the requested blob -/

private def checkAZF6 (reporter : Reporter) (executable captureDir fixtures : String) : IO Unit :=
  withPeer reporter executable "head" (captureDir ++ "/azf6.txt") fixtures fun peer => do
    let blob : Blob.Azure.Facade.BlobRef := { container := "media", blob := "hero.png" }
    let client := clientFor peer.port (.sharedKey credentials)
    let result ← runStd (Blob.Azure.Facade.headBlob client blob)
    finishPeer peer
    let captures ← readCaptures (captureDir ++ "/azf6.txt")
    let expectedTarget := "/" ++ blob.container ++ "/" ++ blob.blob
    let bound :=
      match result with
      | .ok metadata =>
          metadata.etag == some "\"head-etag-1\"" &&
            metadata.contentLength == some 11 &&
            metadata.contentType == some "application/octet-stream" &&
            captures.size == 1 &&
            (match captures[0]? with
             | some capture =>
                 capture.method == "HEAD" && capture.target == expectedTarget
             | none => false)
      | .error _ => false
    reporter.check "AZF6 Then: HEAD metadata and request bind to the input BlobRef" bound

/-! ## AZF7 — Delete Blob binds to the requested blob -/

private def checkAZF7 (reporter : Reporter) (executable captureDir fixtures : String) : IO Unit :=
  withPeer reporter executable "delete-blob" (captureDir ++ "/azf7.txt") fixtures fun peer => do
    let blob : Blob.Azure.Facade.BlobRef := { container := "media", blob := "hero.png" }
    let client := clientFor peer.port (.sharedKey credentials)
    let result ← runStd (Blob.Azure.Facade.deleteBlob client blob)
    finishPeer peer
    let captures ← readCaptures (captureDir ++ "/azf7.txt")
    let expectedTarget := "/" ++ blob.container ++ "/" ++ blob.blob
    let bound :=
      match result with
      | .ok () =>
          captures.size == 1 &&
            (match captures[0]? with
             | some capture =>
                 capture.method == "DELETE" && capture.target == expectedTarget
             | none => false)
      | .error _ => false
    reporter.check "AZF7 Then: DELETE result and request bind to the input BlobRef" bound

/-! ## AZF8 — Block stages and commit bind to the input blocks -/

private def checkAZF8 (reporter : Reporter) (executable captureDir fixtures : String) : IO Unit :=
  withPeer reporter executable "upload" (captureDir ++ "/azf8.txt") fixtures fun peer => do
    let firstId : String := "YmxvY2stMDAx"
    let secondId : String := "YmxvY2stMDAy"
    let alpha : ByteArray := "alpha".toUTF8
    let beta : ByteArray := "beta".toUTF8
    let blob : Blob.Azure.Facade.BlobRef := { container := "archive", blob := "report.bin" }
    let blocks : Array Blob.Azure.Facade.Block :=
      #[{ id := firstId, data := alpha }, { id := secondId, data := beta }]
    let client := clientFor peer.port (.sharedKey credentials)
    let result ← runStd (Blob.Azure.Facade.uploadBlocks client blob blocks)
    finishPeer peer
    let captures ← readCaptures (captureDir ++ "/azf8.txt")
    let expectedTarget := "/" ++ blob.container ++ "/" ++ blob.blob
    let stageBound (capture : Capture) (id : String) (data : ByteArray) : Bool :=
      capture.method == "PUT" &&
        targetPath capture.target == expectedTarget &&
        captureQueryValue? capture.target "comp" == some "block" &&
        captureQueryValue? capture.target "blockid" == some id &&
        capture.bodyHex == bytesToHex data
    let commitBound (capture : Capture) : Bool :=
      capture.method == "PUT" &&
        targetPath capture.target == expectedTarget &&
        captureQueryValue? capture.target "comp" == some "blocklist" &&
        (match hexToBytes? capture.bodyHex with
         | some body =>
             match parseBlockIds body with
             | some ids => ids == #[firstId, secondId]
             | none => false
         | none => false)
    let bound :=
      match result with
      | .ok () =>
          captures.size == 3 &&
            (match captures[0]?, captures[1]?, captures[2]? with
             | some first, some second, some commit =>
                 stageBound first firstId alpha &&
                   stageBound second secondId beta &&
                   commitBound commit
             | _, _, _ => false)
      | .error _ => false
    reporter.check
      "AZF8 Then: staged blocks and committed IDs preserve the input order and bytes" bound

/-! ## AZF9 — Create Container binds to the input name -/

private def checkAZF9 (reporter : Reporter) (executable captureDir fixtures : String) : IO Unit :=
  withPeer reporter executable "create-container" (captureDir ++ "/azf9.txt") fixtures
      fun peer => do
    let container : String := "media"
    let client := clientFor peer.port (.sharedKey credentials)
    let result ← runStd (Blob.Azure.Facade.createContainer client container)
    finishPeer peer
    let captures ← readCaptures (captureDir ++ "/azf9.txt")
    let expectedTarget := "/" ++ container ++ "?restype=container"
    let bound :=
      match result with
      | .ok () =>
          captures.size == 1 &&
            (match captures[0]? with
             | some capture =>
                 capture.method == "PUT" && capture.target == expectedTarget
             | none => false)
      | .error _ => false
    reporter.check "AZF9 Then: Create Container result and route bind to the input name" bound

/-! ## AZF10 — Delete Container binds to the input name -/

private def checkAZF10 (reporter : Reporter) (executable captureDir fixtures : String) : IO Unit :=
  withPeer reporter executable "delete-container" (captureDir ++ "/azf10.txt") fixtures
      fun peer => do
    let container : String := "media"
    let client := clientFor peer.port (.sharedKey credentials)
    let result ← runStd (Blob.Azure.Facade.deleteContainer client container)
    finishPeer peer
    let captures ← readCaptures (captureDir ++ "/azf10.txt")
    let expectedTarget := "/" ++ container ++ "?restype=container"
    let bound :=
      match result with
      | .ok () =>
          captures.size == 1 &&
            (match captures[0]? with
             | some capture =>
                 capture.method == "DELETE" && capture.target == expectedTarget
             | none => false)
      | .error _ => false
    reporter.check "AZF10 Then: Delete Container result and route bind to the input name" bound

/-! ## AZF11 — Service-SAS body-read failure stays the fixed transport failure -/

private def checkAZF11 (reporter : Reporter) (executable captureDir fixtures : String) : IO Unit := do
  let marker : String := "AZF11-provider-marker"
  let fixtureText ← IO.FS.readFile (fixtures ++ "/service-sas-read-error.xml")
  reporter.check
    "AZF11 control: the detector finds the provider marker in the response fixture"
    (hasSubstring fixtureText marker)
  let rawSignature : String := "contract-/sas+signature=="
  let encodedSignature : String := Http.percentEncode rawSignature
  withPeer reporter executable "sas-read-error" (captureDir ++ "/azf11.txt") fixtures
      fun peer => do
    let blob : Blob.Azure.Facade.BlobRef :=
      { container := "sas-failure", blob := "body-read.bin" }
    let url : Http.Url :=
      { scheme := "http"
        host := "127.0.0.1"
        port := some peer.port
        path := "/" ++ blob.container ++ "/" ++ blob.blob
        query := .params #[("sv", Blob.Azure.Facade.serviceSasVersion), ("sr", "b"),
          ("sp", "r"), ("se", "2030-01-02T00:00:00Z"), ("sig", rawSignature)] }
    reporter.check
      "AZF11 control: the raw-signature detector finds the signature in the input URL value"
      (hasSubstring ((urlQueryValue? url "sig").getD "") rawSignature)
    reporter.check
      "AZF11 control: the encoded-signature detector finds the signature in the rendered input URL"
      (hasSubstring url.render encodedSignature)
    let client := clientFor peer.port (.serviceSas url)
    let result ← runStd (Blob.Azure.Facade.getBlob client blob)
    finishPeer peer
    let capturePath := captureDir ++ "/azf11.txt"
    let captures ← readCaptures capturePath
    let captureText ← IO.FS.readFile capturePath
    let transportOnly :=
      match result with
      | .error (.transport (.failed detail)) => detail == "service SAS transport failed"
      | _ => false
    reporter.check
      "AZF11 Then: service-SAS body-read failure is the fixed redacted transport failure"
      transportOnly
    let representationOmits (needle : String) : Bool :=
      match result with
      | .error failure => !hasSubstring (reprStr failure) needle
      | .ok _ => false
    reporter.check "AZF11: the failure representation omits the provider marker"
      (representationOmits marker)
    reporter.check "AZF11: the failure representation omits the raw signature"
      (representationOmits rawSignature)
    reporter.check "AZF11: the failure representation omits the encoded signature"
      (representationOmits encodedSignature)
    let expectedTarget := "/" ++ blob.container ++ "/" ++ blob.blob
    let targetBound :=
      captures.size == 1 &&
        (match captures[0]? with
         | some capture =>
             capture.method == "GET" &&
               targetPath capture.target == expectedTarget &&
               captureQueryValue? capture.target "sig" == some "<redacted>"
         | none => false)
    reporter.check
      "AZF11: captured GET target names the requested blob with the signature redacted"
      targetBound
    reporter.check "AZF11: the peer capture holds no signature text"
      (!hasSubstring captureText rawSignature && !hasSubstring captureText encodedSignature)

/-! ## Entry point -/

private def summary (reporter : Reporter) : IO UInt32 := do
  let failures ← reporter.failures.get
  let total ← reporter.total.get
  if failures == 0 then
    IO.println s!"PASS all {total} contract assertions"
    pure 0
  else
    IO.println s!"FAIL {failures} of {total} contract assertions"
    pure 1

private def scenarioIds : List String :=
  ["AZF1", "AZF2", "AZF3", "AZF4", "AZF5", "AZF6", "AZF7", "AZF8", "AZF9", "AZF10", "AZF11"]

def run (args : List String) : IO UInt32 := do
  match args with
  | scenario :: peerMode :: peer :: artifacts :: fixtures :: _ =>
      if !scenarioIds.contains scenario then
        IO.eprintln
          "usage: blob-azure-contract <AZF1|AZF2|AZF3|AZF4|AZF5|AZF6|AZF7|AZF8|AZF9|AZF10|AZF11> <peer-mode> <peer> <artifacts> <fixtures>"
        pure 2
      else
        let reporter ← Reporter.new
        match scenario with
        | "AZF1" => checkAZF1 reporter peer artifacts fixtures
        | "AZF2" => checkAZF2 reporter peerMode peer artifacts fixtures
        | "AZF3" => checkAZF3 reporter peer artifacts fixtures
        | "AZF4" => checkAZF4 reporter
        | "AZF5" => checkAZF5 reporter peer artifacts fixtures
        | "AZF6" => checkAZF6 reporter peer artifacts fixtures
        | "AZF7" => checkAZF7 reporter peer artifacts fixtures
        | "AZF8" => checkAZF8 reporter peer artifacts fixtures
        | "AZF9" => checkAZF9 reporter peer artifacts fixtures
        | "AZF10" => checkAZF10 reporter peer artifacts fixtures
        | "AZF11" => checkAZF11 reporter peer artifacts fixtures
        | _ => pure ()
        summary reporter
  | _ => do
      IO.eprintln
        "usage: blob-azure-contract <AZF1|AZF2|AZF3|AZF4|AZF5|AZF6|AZF7|AZF8|AZF9|AZF10|AZF11> <peer-mode> <peer> <artifacts> <fixtures>"
      pure 2

end AzureFacadeContract

def main (args : List String) : IO UInt32 :=
  AzureFacadeContract.run args
