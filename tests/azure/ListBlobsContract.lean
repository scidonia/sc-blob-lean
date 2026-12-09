/-
  The Azure List Blobs public-route contract for `Blob.Azure.Facade`.

  A downstream caller imports the facade and asks for one page of a container's blobs. The
  facade forwards to `Blob.Azure.Client.listBlobs`, which sends `GET /<container>` with
  `restype=container`, `comp=list`, and the caller's `prefix`, `delimiter`, and `marker` query
  fields; `include=versions` is sent when the options request versions. The call crosses actual
  TCP loopback to the scripted peer in `peer.c`, which binds only 127.0.0.1 on an ephemeral port.

  `AZBL1` binds the request's prefix and delimiter to those fields and requires the decoded page
  to keep the `<Blob>` row apart from the `<BlobPrefix>` name, with the server's `NextMarker`.
  `AZBL2` feeds page one's `NextMarker` back as page two's `marker` and requires the second
  response to be a distinct typed page, with no automatic pagination. `AZBL3` requests versions,
  binds `include=versions`, and requires the typed rows to keep
  each opaque `VersionId` with the same blob name, the current flag only on the marked row.

  The direct-transport probe runs against a peer that answers 204 before the scenario peer runs,
  so a later request record is affirmative evidence that this peer was reached, not a listener
  that never came up. The capture holds no Authorization value: the peer compares the expected
  value in memory and records only `AUTH exact|mismatch|absent`.
-/
import Blob.Azure.Facade
import Blob.Azure.Auth
import Http.Time
import BlobTransportStd

namespace BlobAzureListBlobsContract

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

def fail (reporter : Reporter) (label detail : String) : IO Unit := do
  reporter.total.modify (· + 1)
  reporter.failures.modify (· + 1)
  IO.println s!"FAIL {label}: {detail}"

def check (reporter : Reporter) (label : String) (condition : Bool) : IO Unit :=
  if condition then reporter.pass label
  else reporter.fail label "the condition was false"

def checkEq {α : Type} [BEq α] [Repr α] (reporter : Reporter) (label : String)
    (expected actual : α) : IO Unit :=
  if expected == actual then reporter.pass label
  else reporter.fail label s!"expected {repr expected}, got {repr actual}"

end Reporter

/-! ## Fixed test inputs -/

/-- The signer instant. `Http.Time.rfc1123` derives the `x-ms-date` the peer must observe. -/
private def fixedEpoch : Nat := 1435361952

private def expectedHttpDate : String := (Http.Time.rfc1123 fixedEpoch).getD ""

private def accountName : String := "contractaccount"

private def credentials : Blob.Azure.Auth.Credentials :=
  { accountName, accountKey := Blob.Azure.Auth.SecretKey.ofBytes "contract-shared-key".toUTF8 }

private def apiVersion : String := "2019-12-12"

/-- The container every scenario lists, and the filter the first page is requested with. The
expected wire spelling of each supplied value is derived with `Http.percentEncode`, so the
assertion follows the request rule rather than a retyped escape. -/
private def listContainer : String := "photos"
private def listPrefix : String := "albums/"
private def listDelimiter : String := "/"

/-! ## Small value helpers -/

private def splitFirst (text : String) : String × String :=
  match text.splitOn " " with
  | [] => ("", "")
  | [one] => (one, "")
  | one :: rest => (one, String.intercalate " " rest)

private def appears (haystack needle : String) : Bool :=
  (haystack.splitOn needle).length > 1

private def targetPath (target : String) : String :=
  match target.splitOn "?" with
  | path :: _ => path
  | [] => target

private def queryValue? (target name : String) : Option String :=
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

/-! ## The loopback peer -/

/-- The peer's `AUTH` observation as an explicit state: `absent` is affirmative, while a
missing or unrecognized record is `unknown`. -/
inductive AuthState where
  | exact
  | mismatch
  | absent
  | unknown
  deriving Repr, BEq

structure Capture where
  method : String := ""
  target : String := ""
  headers : Array (String × String) := #[]
  length : Nat := 0
  auth : AuthState := .unknown

private def header? (capture : Capture) (name : String) : Option String :=
  capture.headers.findSome? fun field =>
    if field.1 == name then some field.2 else none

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
    | some error => reporter.fail s!"peer {mode}" (toString error)
  catch error => reporter.fail s!"peer {mode} starts" (toString error)

private def sendControl (peer : Peer) (text : String) : IO Unit := do
  peer.child.stdin.putStr (text ++ "\n")
  peer.child.stdin.flush

private def readControl (peer : Peer) (expected : String) : IO Unit := do
  let line ← readLineFrom peer.child.stdout 128
  let text := line.trimAscii.toString
  if text != expected then
    throw (IO.userError s!"the peer answered {reprStr text} instead of {expected}")

private def countRequests (peer : Peer) : IO Nat := do
  sendControl peer "COUNT"
  let line ← readLineFrom peer.child.stdout 128
  match (line.trimAscii.toString).splitOn " " with
  | ["COUNT", count] => pure (count.toNat?.getD 0)
  | _ => throw (IO.userError "the peer did not answer a request count")

private def resetCount (peer : Peer) : IO Unit := do
  sendControl peer "RESET"
  readControl peer "RESET"

private def finishPeer (peer : Peer) : IO Unit := do
  sendControl peer "FINISH"
  readControl peer "DONE"
  let code ← peer.child.wait
  if code != 0 then
    throw (IO.userError "the peer exited nonzero")

/-! ## Capture reading -/

/-- The capture never carries an Authorization value; a body that does would mean the peer's
redaction failed, so it is refused rather than asserted around. -/
private def readCaptures (path : String) : IO (Array Capture) := do
  let text ← IO.FS.readFile path
  if appears text "SharedKey " then
    throw (IO.userError "the peer capture exposed an Authorization field")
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
      | "HEADER" =>
          let (name, value) := splitFirst rest
          current := { current with headers := current.headers.push (name.toLower, value) }
      | "LENGTH" => current := { current with length := rest.toNat?.getD 0 }
      | "AUTH" =>
          current := { current with
            auth := match rest with
              | "exact" => .exact
              | "mismatch" => .mismatch
              | "absent" => .absent
              | _ => .unknown }
      | _ => pure ()
  if started then records := records.push current
  pure records

/-! ## Capture secret detector control -/

/-- The capture reader rejects a body that contains `SharedKey `. Exercise that exact detector
on harmless synthetic text before any capture is read: a marker must be found, and text without
the marker must not be reported, so a detector that always answers one way cannot pass. Neither
sample carries a credential. -/
private def checkCaptureSecretDetector (reporter : Reporter) : IO Unit := do
  let marked := "HEADER Authorization SharedKey synthetic-contract-value"
  let plain := "HEADER Authorization redacted"
  reporter.check "capture detector finds a synthetic SharedKey marker"
    (appears marked "SharedKey ")
  reporter.check "capture detector does not fire without the marker"
    (!appears plain "SharedKey ")

/-! ## Clients and expected requests -/

private def stdConfig : TransportStd.Config :=
  { deadline := some (Std.Time.Millisecond.Offset.ofNat 10000) }

private def runStd (action : Blob.Transport.Std.StdM α) : IO α :=
  Blob.Transport.Std.runStd stdConfig action

private def clientFor (port : Nat) (auth : Blob.Azure.Client.Auth) :
    Blob.Azure.Client.Client Blob.Transport.Std.StdM :=
  { endpoint := { scheme := "http", host := "127.0.0.1", port := some port }
    auth := auth
    clock := pure fixedEpoch }

private def httpUrl (port : Nat) (path : String) : Http.Url :=
  { scheme := "http", host := "127.0.0.1", port := some port, path }

private def requestOf (method : Http.Method) (url : Http.Url)
    (headers : Array (String × String)) (body : ByteArray := .empty) :
    Except String Http.Request := do
  let mut built : Array Http.Header := #[]
  for (name, value) in headers do
    match Http.Header.of? name value with
    | .ok header => built := built.push header
    | .error _ => throw s!"the contract produced an invalid test header {name}"
  pure { method, url, headers := built, body }

private def expectedAuth? (request : Http.Request) : Except String String := do
  match Blob.Azure.Auth.signSharedKey
      { request, credentials, epochSeconds := fixedEpoch } with
  | .error detail => throw s!"the expected signer refused the request: {detail}"
  | .ok signed =>
      match (Blob.Azure.Auth.SignedRequest.toHttpRequest signed).header? "Authorization" with
      | some value => pure value
      | none => throw "the expected signer produced no Authorization field"

private def expectAuth (peer : Peer) (request : Http.Request) : IO Unit := do
  match expectedAuth? request with
  | .error detail => throw (IO.userError detail)
  | .ok value => sendControl peer ("AUTH " ++ value)

private def expectAuthResult (peer : Peer) (request : Except String Http.Request) : IO Unit := do
  match request with
  | .error detail => throw (IO.userError detail)
  | .ok value => expectAuth peer value

/-- A direct-transport probe: the peer records it and answers 204. Why: a later request record
is affirmative evidence that the peer binary was reached, not a listener that never came up. -/
private def runProbe (reporter : Reporter) (peer : Peer) (label : String) : IO Unit := do
  let request : Http.Request :=
    { method := .get, url := httpUrl peer.port "/__contract_probe" }
  match ← runStd (Blob.Transport.buffered request :
      Blob.Transport.Std.StdM (Except Blob.TransportError Http.Response)) with
  | .error _ => reporter.fail s!"{label}: direct transport probe" "the probe exchange failed"
  | .ok response => reporter.checkEq s!"{label}: probe status" 204 response.status.code
  let before ← countRequests peer
  reporter.checkEq s!"{label}: peer recorded the probe" 1 before
  resetCount peer
  let after ← countRequests peer
  reporter.checkEq s!"{label}: peer count resets to zero" 0 after

/-! ## AZBL1 — prefix and delimiter page -/

/-- The page the fixture describes: the `<Blob>` row, the `<BlobPrefix>` name, and the server's
marker, kept as separate arrays. -/
private def expectedPageBlobs : Array Blob.Azure.Facade.BlobSummary :=
  #[{ name := "albums/2026/photo.jpg" }]

private def expectedPagePrefixes : Array String := #["albums/2026/"]

private def checkListBlobsPrefixDelimiter (reporter : Reporter) (executable captureDir
    fixtures : String) : IO Unit :=
  withPeer reporter executable "list-blobs-prefix-delimiter"
      (captureDir ++ "/list-blobs-prefix-delimiter.txt") fixtures fun peer => do
    let url := (httpUrl peer.port ("/" ++ listContainer))
      |>.withQuery "restype" "container"
      |>.withQuery "comp" "list"
      |>.withQuery "prefix" listPrefix
      |>.withQuery "delimiter" listDelimiter
    expectAuthResult peer (requestOf .get url #[("x-ms-version", apiVersion)])
    let result ← runStd (Blob.Azure.Facade.listBlobs
      (clientFor peer.port (.sharedKey credentials)) listContainer
      { namePrefix := some listPrefix, delimiter := some listDelimiter })
    finishPeer peer
    let captures ← readCaptures (captureDir ++ "/list-blobs-prefix-delimiter.txt")
    match result with
    | .error _ => reporter.fail "AZBL1: List Blobs returns .ok page" "the operation returned a failure"
    | .ok page => do
        reporter.checkEq "AZBL1: page keeps the blob row" expectedPageBlobs page.blobs
        reporter.checkEq "AZBL1: page keeps the common prefix separate"
          expectedPagePrefixes page.commonPrefixes
        reporter.checkEq "AZBL1: page returns the server NextMarker"
          (some "page-after-albums") page.nextMarker
    reporter.checkEq "AZBL1: one request" 1 captures.size
    match captures[0]? with
    | none => reporter.fail "AZBL1: request record" "the peer recorded no request"
    | some capture => do
        reporter.checkEq "AZBL1: method" "GET" capture.method
        reporter.checkEq "AZBL1: request path" ("/" ++ listContainer) (targetPath capture.target)
        reporter.checkEq "AZBL1: restype field" (some "container")
          (queryValue? capture.target "restype")
        reporter.checkEq "AZBL1: comp field" (some "list") (queryValue? capture.target "comp")
        reporter.checkEq "AZBL1: prefix field" (some (Http.percentEncode listPrefix))
          (queryValue? capture.target "prefix")
        reporter.checkEq "AZBL1: delimiter field" (some (Http.percentEncode listDelimiter))
          (queryValue? capture.target "delimiter")
        reporter.checkEq "AZBL1: marker absent" none (queryValue? capture.target "marker")
        reporter.checkEq "AZBL1: include absent" none (queryValue? capture.target "include")
        reporter.checkEq "AZBL1: x-ms-version" (some apiVersion)
          (header? capture "x-ms-version")
        reporter.checkEq "AZBL1: x-ms-date" (some expectedHttpDate)
          (header? capture "x-ms-date")
        reporter.checkEq "AZBL1: Authorization matches the independent signer"
          .exact capture.auth

/-! ## AZBL2 — opaque continuation -/

/-- The distinct row page two returns. Page one's row is scripted too, but this scenario's
subject is the relation between page one's typed marker and page two's typed page. -/
private def expectedSecondPage : Array Blob.Azure.Facade.BlobSummary :=
  #[{ name := "photos/second-page.txt" }]

private def checkListBlobsContinuation (reporter : Reporter) (executable captureDir
    fixtures : String) : IO Unit :=
  withPeer reporter executable "list-blobs-continuation"
      (captureDir ++ "/list-blobs-continuation.txt") fixtures fun peer => do
    let firstUrl := (httpUrl peer.port ("/" ++ listContainer))
      |>.withQuery "restype" "container"
      |>.withQuery "comp" "list"
    expectAuthResult peer (requestOf .get firstUrl #[("x-ms-version", apiVersion)])
    let firstResult ← runStd (Blob.Azure.Facade.listBlobs
      (clientFor peer.port (.sharedKey credentials)) listContainer)
    match firstResult with
    | .error _ => do
        reporter.fail "AZBL2: first page returns .ok page" "the first call returned a failure"
        finishPeer peer
        let captures ← readCaptures (captureDir ++ "/list-blobs-continuation.txt")
        reporter.checkEq "AZBL2: one request" 1 captures.size
    | .ok firstPage => do
        reporter.checkEq "AZBL2: first page returns the server NextMarker"
          (some "opaque-cursor-2") firstPage.nextMarker
        match firstPage.nextMarker with
        | none =>
            reporter.fail "AZBL2: first page carries a continuation marker"
              "the first page carried no marker"
        | some marker => do
            let secondUrl := (httpUrl peer.port ("/" ++ listContainer))
              |>.withQuery "restype" "container"
              |>.withQuery "comp" "list"
              |>.withQuery "marker" marker
            expectAuthResult peer (requestOf .get secondUrl #[("x-ms-version", apiVersion)])
            let secondResult ← runStd (Blob.Azure.Facade.listBlobs
              (clientFor peer.port (.sharedKey credentials)) listContainer
              { marker := some marker })
            match secondResult with
            | .error _ =>
                reporter.fail "AZBL2: second page returns .ok page"
                  "the second call returned a failure"
            | .ok secondPage => do
                reporter.checkEq "AZBL2: second page is a distinct typed row"
                  expectedSecondPage secondPage.blobs
                reporter.checkEq "AZBL2: second page has no continuation marker"
                  none secondPage.nextMarker
        finishPeer peer
        let captures ← readCaptures (captureDir ++ "/list-blobs-continuation.txt")
        reporter.checkEq "AZBL2: two requests" 2 captures.size
        match captures[0]?, captures[1]? with
        | some first, some second => do
            reporter.checkEq "AZBL2: first request method" "GET" first.method
            reporter.checkEq "AZBL2: first request path"
              ("/" ++ listContainer) (targetPath first.target)
            reporter.checkEq "AZBL2: first request restype field" (some "container")
              (queryValue? first.target "restype")
            reporter.checkEq "AZBL2: first request comp field" (some "list")
              (queryValue? first.target "comp")
            reporter.checkEq "AZBL2: first request has no marker" none
              (queryValue? first.target "marker")
            reporter.checkEq "AZBL2: first request has no include" none
              (queryValue? first.target "include")
            reporter.checkEq "AZBL2: first request Authorization" .exact first.auth
            reporter.checkEq "AZBL2: second request method" "GET" second.method
            reporter.checkEq "AZBL2: second request path"
              ("/" ++ listContainer) (targetPath second.target)
            reporter.checkEq "AZBL2: second request restype field" (some "container")
              (queryValue? second.target "restype")
            reporter.checkEq "AZBL2: second request comp field" (some "list")
              (queryValue? second.target "comp")
            reporter.checkEq "AZBL2: second request marker is the first page marker"
              firstPage.nextMarker (queryValue? second.target "marker")
            reporter.checkEq "AZBL2: second request has no include" none
              (queryValue? second.target "include")
            reporter.checkEq "AZBL2: second request Authorization" .exact second.auth
        | _, _ =>
            reporter.fail "AZBL2: two request records"
              "the peer recorded fewer than two requests"

/-! ## AZBL3 — version rows -/

/-- The parsed row with the given blob name and opaque version identifier. The service does not
promise an order between version rows, so membership is checked on the parsed rows rather than
on an expected array, and both fields must belong to the same returned row. -/
private def findVersionRow (rows : Array Blob.Azure.Facade.BlobSummary)
    (name versionId : String) : Option Blob.Azure.Facade.BlobSummary :=
  rows.findSome? fun row =>
    if row.name == name && row.versionId == some versionId then some row else none

private def checkListBlobsVersions (reporter : Reporter) (executable captureDir fixtures : String) :
    IO Unit :=
  withPeer reporter executable "list-blobs-versions"
      (captureDir ++ "/list-blobs-versions.txt") fixtures fun peer => do
    let url := (httpUrl peer.port ("/" ++ listContainer))
      |>.withQuery "restype" "container"
      |>.withQuery "comp" "list"
      |>.withQuery "include" "versions"
    expectAuthResult peer (requestOf .get url #[("x-ms-version", apiVersion)])
    let result ← runStd (Blob.Azure.Facade.listBlobs
      (clientFor peer.port (.sharedKey credentials)) listContainer
      { includeVersions := true })
    finishPeer peer
    let captures ← readCaptures (captureDir ++ "/list-blobs-versions.txt")
    match result with
    | .error _ => reporter.fail "AZBL3: List Blobs returns .ok page" "the operation returned a failure"
    | .ok page => do
        reporter.checkEq "AZBL3: page has exactly two version rows" 2 page.blobs.size
        match findVersionRow page.blobs "photos/probe.txt" "v:older/opaque" with
        | none => do
            reporter.fail "AZBL3: older version row is present"
              "no parsed row carried the older name and VersionId"
        | some historical => do
            reporter.check "AZBL3: older version row is not marked current"
              (historical.isCurrentVersion != some true)
        match findVersionRow page.blobs "photos/probe.txt" "v:current/opaque" with
        | none => do
            reporter.fail "AZBL3: current version row is present"
              "no parsed row carried the current name and VersionId"
        | some current => do
            reporter.checkEq "AZBL3: current version row is marked current"
              (some true) current.isCurrentVersion
    reporter.checkEq "AZBL3: one request" 1 captures.size
    match captures[0]? with
    | none => reporter.fail "AZBL3: request record" "the peer recorded no request"
    | some capture => do
        reporter.checkEq "AZBL3: method" "GET" capture.method
        reporter.checkEq "AZBL3: request path" ("/" ++ listContainer) (targetPath capture.target)
        reporter.checkEq "AZBL3: restype field" (some "container")
          (queryValue? capture.target "restype")
        reporter.checkEq "AZBL3: comp field" (some "list") (queryValue? capture.target "comp")
        reporter.checkEq "AZBL3: include field is exactly versions" (some "versions")
          (queryValue? capture.target "include")
        reporter.checkEq "AZBL3: marker absent" none (queryValue? capture.target "marker")
        reporter.checkEq "AZBL3: Authorization matches the independent signer"
          .exact capture.auth

/-! ## Entry point -/

def run (args : List String) : IO UInt32 := do
  let argument (index : Nat) : IO String :=
    match args.drop index |>.head? with
    | some path => pure path
    | none => throw (IO.userError
      "usage: blob-azure-listblobs-contract <compiled peer> <capture-directory> <fixture-directory>")
  let executable ← argument 0
  let captureDir ← argument 1
  let fixtures ← argument 2
  let reporter ← Reporter.new
  checkCaptureSecretDetector reporter
  -- The control proves the compiled peer answers a request before the scenarios assume it.
  withPeer reporter executable "unsupported"
      (captureDir ++ "/list-blobs-probe.txt") fixtures fun peer => do
    runProbe reporter peer "AZBL0"
    finishPeer peer
  checkListBlobsPrefixDelimiter reporter executable captureDir fixtures
  checkListBlobsContinuation reporter executable captureDir fixtures
  checkListBlobsVersions reporter executable captureDir fixtures
  let failures ← reporter.failures.get
  let total ← reporter.total.get
  if failures == 0 then
    IO.println s!"{total} checks passed"
    pure 0
  else do
    IO.println s!"{failures} of {total} checks failed"
    pure 1

end BlobAzureListBlobsContract

def main (args : List String) : IO UInt32 :=
  BlobAzureListBlobsContract.run args
