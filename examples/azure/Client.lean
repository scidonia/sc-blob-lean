/-
  The runnable Azure facade example.

  It drives the public `Blob.Azure.Facade` operations through one `Facade.Client` over the
  `Std.Async` adapter: PUT the example body, GET the same `BlobRef` and require the drained
  bytes to equal the PUT input byte for byte, list containers and require the example container
  in the parsed page, then build the supported blob service-SAS URL and check its parsed fields.

  The only network is the scripted peer in `peer.c`, bound to `127.0.0.1` on an ephemeral port.
  The peer stores the PUT body and returns those bytes to the GET of the same target; the
  container page fixture names the example container. The SAS link is rendered but never sent,
  and its bearer text is never printed: a failure names the operation, not the URL or the
  provider's message.
-/
import Blob.Azure.Facade
import BlobTransportStd

namespace AzureExample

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

private def startPeer (executable capturePath fixturesDir : String) : IO Peer := do
  let child : IO.Process.Child { stdin := .piped, stdout := .piped, stderr := .inherit } ←
    IO.Process.spawn {
      cmd := executable
      args := #["example", capturePath, fixturesDir]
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

private def withPeer (reporter : Reporter) (executable capturePath fixturesDir : String)
    (body : Peer → IO Unit) : IO Unit := do
  try
    let peer ← startPeer executable capturePath fixturesDir
    let outcome ←
      try
        body peer
        pure none
      catch error => pure (some error)
    stopPeer peer
    match outcome with
    | none => pure ()
    | some _ => reporter.fail "peer"
  catch _ => reporter.fail "peer starts"

private def finishPeer (peer : Peer) : IO Unit := do
  peer.child.stdin.putStr "FINISH\n"
  peer.child.stdin.flush
  let line ← readLineFrom peer.child.stdout 128
  if line.trimAscii.toString != "DONE" then
    throw (IO.userError "the peer answered an unexpected control line")
  let code ← peer.child.wait
  if code != 0 then
    throw (IO.userError "the peer exited nonzero")

/-! ## Fixed inputs -/

private def fixedEpoch : Nat := 1435361952

private def credentials : Blob.Azure.Facade.Credentials :=
  { accountName := "contractaccount"
    accountKey := Blob.Azure.Auth.SecretKey.ofBytes "contract-shared-key".toUTF8 }

private def exampleBody : ByteArray := "azure facade round-trip body".toUTF8

private def exampleBlob : Blob.Azure.Facade.BlobRef :=
  { container := "media", blob := "hero.png" }

private def stdConfig : TransportStd.Config :=
  { deadline := some (Std.Time.Millisecond.Offset.ofNat 10000) }

private def runStd (action : Blob.Transport.Std.StdM α) : IO α :=
  Blob.Transport.Std.runStd stdConfig action

private def clientFor (port : Nat) : Blob.Azure.Facade.Client Blob.Transport.Std.StdM :=
  { endpoint := { scheme := "http", host := "127.0.0.1", port := some port }
    auth := .sharedKey credentials
    clock := pure fixedEpoch }

private partial def drainBytes (stream : Blob.Stream Blob.Transport.Std.StdM)
    (body : ByteArray) : IO (Except TransportError ByteArray) := do
  match ← runStd stream.next with
  | .error error => pure (.error error)
  | .ok none => pure (.ok body)
  | .ok (some (.data bytes)) => drainBytes stream (body.append bytes)
  | .ok (some (.trailers _)) => drainBytes stream body

/-! ## The facade example -/

private def checkPut (reporter : Reporter)
    (client : Blob.Azure.Facade.Client Blob.Transport.Std.StdM) : IO Unit := do
  let result ← runStd (Blob.Azure.Facade.putBlob client exampleBlob exampleBody)
  reporter.check "put: the example blob was accepted"
    (match result with | .ok () => true | .error _ => false)

private def checkGet (reporter : Reporter)
    (client : Blob.Azure.Facade.Client Blob.Transport.Std.StdM) : IO Unit := do
  let result ← runStd (Blob.Azure.Facade.getBlob client exampleBlob)
  match result with
  | .error _ =>
      reporter.check "get: drained bytes equal the exact bytes the example put" false
  | .ok value => do
      let drained ← drainBytes value.stream .empty
      runStd value.stream.close
      let bytesOk :=
        match drained with
        | .ok bytes => bytes == exampleBody
        | .error _ => false
      reporter.check "get: drained bytes equal the exact bytes the example put" bytesOk

private def checkList (reporter : Reporter)
    (client : Blob.Azure.Facade.Client Blob.Transport.Std.StdM) : IO Unit := do
  let options : Blob.Azure.Facade.ListContainersOptions :=
    { namePrefix := some exampleBlob.container }
  let result ← runStd (Blob.Azure.Facade.listContainers client options)
  match result with
  | .error _ =>
      reporter.check "list: one page names the example container" false
      reporter.check "list: continuation marker is the response field" false
  | .ok page => do
      reporter.check "list: one page names the example container"
        (page.containers.any (fun container => container.name == exampleBlob.container))
      reporter.check "list: continuation marker is the response field"
        (page.nextMarker == some "cursor-A")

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

private def checkSas (reporter : Reporter) : IO Unit := do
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
        match Http.Url.parse? (Blob.Azure.Facade.SasUrl.render sas) with
        | none => false
        | some url =>
            let signaturePresent :=
              match urlQueryValue? url "sig" with
              | some signature => !signature.isEmpty
              | none => false
            url.scheme == endpoint.scheme &&
              url.host == endpoint.host &&
              url.path == "/" ++ blob.container ++ "/" ++ blob.blob &&
              urlQueryValue? url "sp" == some options.signedPermissions &&
              urlQueryValue? url "sv" == some options.signedVersion &&
              urlQueryValue? url "sr" == some "b" &&
              signaturePresent
  reporter.check "service SAS: the supported link binds the endpoint, blob, and options" bound

/-! ## Entry point -/

private def summary (reporter : Reporter) : IO UInt32 := do
  let failures ← reporter.failures.get
  let total ← reporter.total.get
  if failures == 0 then
    IO.println s!"PASS all {total} example checks"
    pure 0
  else
    IO.println s!"FAIL {failures} of {total} example checks"
    pure 1

def run (args : List String) : IO UInt32 := do
  match args with
  | peer :: artifacts :: fixtures :: _ =>
      let reporter ← Reporter.new
      withPeer reporter peer (artifacts ++ "/example.txt") fixtures fun running => do
        let client := clientFor running.port
        checkPut reporter client
        checkGet reporter client
        checkList reporter client
        checkSas reporter
        finishPeer running
      summary reporter
  | _ => do
      IO.eprintln "usage: blob-azure-example <compiled peer> <artifacts> <fixtures>"
      pure 2

end AzureExample

def main (args : List String) : IO UInt32 :=
  AzureExample.run args
