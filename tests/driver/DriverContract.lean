/-
  The public contract for `Blob.Driver`.

  A downstream caller invokes the pure decision surface and, for the loopback cases, a
  test-only executor carries the request a decision names through `Blob.Transport.Std` to a
  scripted local peer. The executor interprets the returned actions; it does not decide retries
  or redirects itself. Nothing here claims that a production transport executes Driver
  decisions.

  The peer binds `127.0.0.1` only. It captures method, request target, and the presence of the
  six credential/signing field names, never their values.
-/
import Blob.Driver
import Blob.S3.Error
import Blob.SigV4
import Blob.Transport
import BlobTransportStd

open Blob

namespace BlobDriverContract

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

/-! ## The loopback peer -/

structure Peer where
  port : Nat
  child : IO.Process.Child { stdin := .null, stdout := .piped, stderr := .inherit }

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

private def startPeer (executable : String) (args : Array String) : IO Peer := do
  let child : IO.Process.Child { stdin := .null, stdout := .piped, stderr := .inherit } ←
    IO.Process.spawn {
      cmd := executable
      args
      stdin := .null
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

private def withPeer (reporter : Reporter) (label executable : String) (args : Array String)
    (body : Peer → IO Unit) : IO Unit := do
  try
    let peer ← startPeer executable args
    let outcome ←
      try
        body peer
        pure none
      catch error => pure (some error)
    stopPeer peer
    match outcome with
    | none => pure ()
    | some error => reporter.fail label (toString error)
  catch error => reporter.fail label (toString error)

/-! ## Captured request -/

structure Capture where
  method : String := ""
  target : String := ""
  fields : Array String := #[]
deriving Repr

private def parseCapture (text : String) : Capture := Id.run do
  let mut capture : Capture := {}
  for raw in text.splitOn "\n" do
    let line := raw.trimAscii.toString
    if !line.isEmpty then
      match line.splitOn " " with
      | ["METHOD", method] => capture := { capture with method }
      | ["TARGET", target] => capture := { capture with target }
      | ["FIELD", field] => capture := { capture with fields := capture.fields.push field.toLower }
      | _ => pure ()
  capture

private def capturePath (artifacts capturePrefix : String) (index : Nat) : String :=
  s!"{artifacts}/{capturePrefix}.{index}"

private def captureCount (artifacts capturePrefix : String) : IO Nat := do
  let mut index := 0
  let mut go := true
  while go do
    if ← System.FilePath.pathExists (s!"{artifacts}/{capturePrefix}.{index}") then
      index := index + 1
    else
      go := false
  pure index

private def readCapture (path : String) : IO (Option Capture) := do
  if ← System.FilePath.pathExists path then
    pure (some (parseCapture (← IO.FS.readFile path)))
  else
    pure none

private def readCapture! (path : String) : IO Capture := do
  match ← readCapture path with
  | some capture => pure capture
  | none => throw (IO.userError s!"no capture at {path}")

private def fieldPresent (capture : Capture) (name : String) : Bool :=
  capture.fields.any (· == name)

/-! ## Requests and the test-only executor -/

private def header! (name value : String) : IO Http.Header :=
  match Http.Header.of? name value with
  | .ok header => pure header
  | .error _ => throw (IO.userError s!"invalid fixture header {name}")

private def urlFor (port : Nat) (path : String) : Http.Url :=
  { scheme := "http", host := "127.0.0.1", port := some port, path }

private def credentials : Blob.SigV4.Credentials :=
  { accessKeyId := "AKIDEXAMPLE"
    secretAccessKey := "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY"
    sessionToken := some "fixture-session-token" }

private def timestamp : Blob.SigV4.Timestamp := { date := "20200101", time := "000000" }

private def signing : Blob.Driver.Signing :=
  { credentials, timestamp, region := "us-east-1", service := "s3" }

private def unsignedSigning : Blob.Driver.Signing :=
  { signing with unsignedPayload := true }

private def signWith (inputs : Blob.Driver.Signing) (region : String) (request : Http.Request) :
    Except String Http.Request :=
  Blob.SigV4.signRequest
    { request
      credentials := inputs.credentials
      timestamp := inputs.timestamp
      region
      service := inputs.service
      payloadHash := inputs.payloadHash
      unsignedPayload := inputs.unsignedPayload }

private def signedRequest (inputs : Blob.Driver.Signing) (request : Http.Request) :
    IO Http.Request :=
  match signWith inputs inputs.region request with
  | .ok signed => pure signed
  | .error detail => throw (IO.userError detail)

private def send (request : Http.Request) : IO Http.Response := do
  match ← Blob.Transport.Std.runStd {} (Blob.Transport.buffered request) with
  | .ok response => pure response
  | .error error => throw (IO.userError s!"loopback exchange failed: {reprStr error}")

private def locationOf (response : Http.Response) : IO Http.Url := do
  match response.header? "Location" with
  | none => throw (IO.userError "the peer response carries no Location")
  | some location =>
      match Http.Url.parse? location with
      | some url => pure url
      | none => throw (IO.userError s!"the peer Location does not parse: {location}")

private def decodeCode (response : Http.Response) : Option String :=
  match Blob.S3.Error.parse response.body with
  | .ok error => some error.code
  | .error _ => none

private def decodedCode! (response : Http.Response) : IO String := do
  match decodeCode response with
  | some code => pure code
  | none => throw (IO.userError s!"the response body carries no decodable S3 code (status {response.status.code})")

private def countHeader (headers : Array Http.Header) (name : String) : Nat :=
  headers.foldl (fun count header => if header.nameEq name then count + 1 else count) 0

/-- Count each SigV4 signer field by name, the same detector used for both the signed
positive control and the unsigned absence assertions. -/
private def checkSignerFields (reporter : Reporter) (label : String) (request : Http.Request)
    (expected : Nat) : IO Unit := do
  let field := if expected == 1 then "one" else "no"
  reporter.checkEq s!"{label}: {field} Authorization" expected
    (countHeader request.headers "Authorization")
  reporter.checkEq s!"{label}: {field} x-amz-date" expected
    (countHeader request.headers "x-amz-date")
  reporter.checkEq s!"{label}: {field} payload hash" expected
    (countHeader request.headers "x-amz-content-sha256")
  reporter.checkEq s!"{label}: {field} session token" expected
    (countHeader request.headers "x-amz-security-token")

private def withoutSignerFields (request : Http.Request) : Http.Request :=
  { request with
    headers := request.headers.filter fun header =>
      !(header.nameEq "Host" || header.nameEq "Authorization" || header.nameEq "x-amz-date"
        || header.nameEq "x-amz-content-sha256" || header.nameEq "x-amz-security-token") }

private def inertSource : Http.BodySource :=
  { length := some 4
    openReader := throw (IO.userError "the inert body source must not be opened") }

private def replayableSource (bytes : ByteArray) : Http.BodySource :=
  { length := some bytes.size
    openReader := do
      let sent ← IO.mkRef false
      pure
        { next := do
            if ← sent.get then
              pure .end
            else
              sent.set true
              pure (.piece bytes) } }

private def emptySource : Http.BodySource :=
  { length := some 0, openReader := pure { next := pure .end } }

private def wholeBody (text : String) : ByteArray := text.toUTF8

/-- Drain one fresh cursor over a body source to `end`. Only the payload is assembled here; no
piece is rendered, so a payload mismatch is reported as a failed condition. -/
private def drainSource (source : Http.BodySource) : IO (Except String ByteArray) := do
  let reader ← source.openReader
  let mut bytes := ByteArray.empty
  let mut failure : Option String := none
  let mut go := true
  while go do
    match ← reader.next with
    | .piece piece => bytes := bytes.append piece
    | .end => go := false
    | .error detail =>
        failure := some detail
        go := false
  match failure with
  | some detail => return .error detail
  | none => return .ok bytes

/-- Compare a preserved body source against the source it came from by opening a fresh cursor on
each, draining both to `end`, and asserting equal optional lengths and equal byte sequences.
The bytes themselves are never printed. -/
private def checkSourcePreserved (reporter : Reporter) (label : String)
    (original returned : Http.BodySource) : IO Unit := do
  reporter.checkEq s!"{label}: preserved source length" original.length returned.length
  let originalDrained ← drainSource original
  let returnedDrained ← drainSource returned
  match originalDrained, returnedDrained with
  | .ok originalBytes, .ok returnedBytes =>
      reporter.check s!"{label}: preserved source bytes" (originalBytes == returnedBytes)
  | .error detail, _ =>
      reporter.fail s!"{label}: preserved source bytes" detail
  | _, .error detail =>
      reporter.fail s!"{label}: preserved source bytes" detail

private def redirectTag : Blob.Driver.RedirectDecision → String
  | .follow _ => "follow"
  | .notFollowed reason => s!"notFollowed {repr reason}"
  | .signingRefused detail => s!"signingRefused {detail}"

private def regionTag : Blob.Driver.RegionDecision → String
  | .follow _ => "follow"
  | .notFollowed reason => s!"notFollowed {repr reason}"
  | .signingRefused detail => s!"signingRefused {detail}"

private def stepTag : Blob.Driver.Step String → String
  | .retry delay => s!"retry {delay}"
  | .follow _ => "follow"
  | .region _ => "region"
  | .notFollowed reason => s!"notFollowed {repr reason}"
  | .final response => s!"final {response.status.code}"
  | .failed _ => "failed"
  | .signingRefused detail => s!"signingRefused {detail}"

private def retryPolicy : Http.Policy.Retry.Policy String :=
  { maxAttempts := 3
    initialDelayMs := 10
    maxDelayMs := 22
    multiplier := 2
    jitterCapMs := 5
    retryableCodes := ["ServiceUnavailable"] }

private def redirectLimits (maxRedirects : Nat) : Http.Policy.Redirect.Limits :=
  { maxRedirects }

/-! ## S1 — operation replay safety -/

private def scenarioS1 (reporter : Reporter) (executable artifacts : String) : IO Unit := do
  withPeer reporter "S1 peer" executable
      #["retry-safety", s!"{artifacts}/s1"] fun peer => do
    let attempt : Http.Policy.Retry.Attempt String :=
      { attempt := 1, code := some "ServiceUnavailable", transportFailure := false }

    let post  : Http.Request := { method := .post, url := urlFor peer.port "/post" }
    let _ ← send post
    reporter.checkEq "S1 POST retry decision" (.stop .notIdempotent)
      (Blob.Driver.decideRetry retryPolicy (Blob.Driver.Operation.ofMethod .post) attempt 3)

    let oneShot : Http.Request := { method := .get, url := urlFor peer.port "/one-shot" }
    let _ ← send oneShot
    reporter.checkEq "S1 one-shot GET retry decision" (.stop .notReplayable)
      (Blob.Driver.decideRetry retryPolicy (Blob.Driver.Operation.oneShot .get) attempt 3)

    let put : Http.Request :=
      { method := .put, url := urlFor peer.port "/source"
        bodySource := some (replayableSource (wholeBody "put!")) }
    let _ ← send put
    let putOperation : Blob.Driver.Operation :=
      { method := .put, idempotent := true, replayable := true, bodyReplayable := false }
    reporter.checkEq "S1 non-replayable source retry decision" (.stop .bodyNotReplayable)
      (Blob.Driver.decideRetry retryPolicy putOperation attempt 3)

    reporter.checkEq "S1 schedules no second exchange" 3
      (← captureCount artifacts "s1")

/-! ## S2 — typed retry inputs and delay -/

private def scenarioS2 (reporter : Reporter) (_executable _artifacts : String) : IO Unit := do
  let operation := Blob.Driver.Operation.ofMethod .get
  let first : Http.Policy.Retry.Attempt String :=
    { attempt := 1, code := some "ServiceUnavailable" }
  let second : Http.Policy.Retry.Attempt String :=
    { attempt := 2, code := some "ServiceUnavailable" }
  let third : Http.Policy.Retry.Attempt String :=
    { attempt := 3, code := some "ServiceUnavailable" }
  reporter.checkEq "S2 attempt 1 delay" (.retry 13)
    (Blob.Driver.decideRetry retryPolicy operation first 3)
  reporter.checkEq "S2 attempt 2 delay capped" (.retry 22)
    (Blob.Driver.decideRetry retryPolicy operation second 3)
  reporter.checkEq "S2 attempt 3 exhausted" (.stop .attemptsExhausted)
    (Blob.Driver.decideRetry retryPolicy operation third 3)
  reporter.checkEq "S2 same inputs are deterministic" (.retry 13)
    (Blob.Driver.decideRetry retryPolicy operation first 3)

/-! ## S3 — retryable 503 then success -/

private def scenarioS3 (reporter : Reporter) (executable artifacts : String) : IO Unit := do
  withPeer reporter "S3 peer" executable
      #["retry-503-200", s!"{artifacts}/s3"] fun peer => do
    let request : Http.Request := { method := .get, url := urlFor peer.port "/start" }
    let first ← send request
    let code ← decodedCode! first
    reporter.checkEq "S3 first response status" 503 first.status.code
    let input : Blob.Driver.StepInput String :=
      { operation := Blob.Driver.Operation.ofMethod .get
        retry := retryPolicy
        jitter := 3
        state := { attempt := 1, hops := 0 }
        request
        destination := request.url }
    let firstStep := Blob.Driver.step input (.response first (some code))
    match firstStep with
    | .retry 13 =>
        reporter.pass "S3 first step retries with the typed delay"
        match Blob.Driver.State.advance input.state firstStep with
        | none => reporter.fail "S3 retry advances state" "no next state"
        | some nextState =>
            reporter.checkEq "S3 retry advances the attempt" 2 nextState.attempt
            let second ← send request
            let secondStep := Blob.Driver.step
              { input with state := nextState, request } (.response second none)
            match secondStep with
            | .final response =>
                reporter.checkEq "S3 second step is final 200" 200 response.status.code
            | other =>
                reporter.fail "S3 second step is final 200" s!"got {stepTag other}"
            reporter.checkEq "S3 peer saw exactly two requests" 2
              (← captureCount artifacts "s3")
    | other =>
        reporter.fail "S3 first step retries with the typed delay" s!"got {stepTag other}"

/-! ## S4 — non-retryable response -/

private def scenarioS4 (reporter : Reporter) (executable artifacts : String) : IO Unit := do
  withPeer reporter "S4 peer" executable
      #["non-retryable-400", s!"{artifacts}/s4"] fun peer => do
    let request : Http.Request := { method := .get, url := urlFor peer.port "/bad" }
    let response ← send request
    let code ← decodedCode! response
    reporter.checkEq "S4 response status" 400 response.status.code
    let attempt : Http.Policy.Retry.Attempt String :=
      { attempt := 1, code := some code, transportFailure := false }
    reporter.checkEq "S4 decideRetry stops as not retryable" (.stop .notRetryable)
      (Blob.Driver.decideRetry retryPolicy (Blob.Driver.Operation.ofMethod .get) attempt 3)
    let input : Blob.Driver.StepInput String :=
      { operation := Blob.Driver.Operation.ofMethod .get
        retry := retryPolicy
        jitter := 3
        state := { attempt := 1, hops := 0 }
        request
        destination := request.url }
    match Blob.Driver.step input (.response response (some code)) with
    | .final finalResponse =>
        reporter.checkEq "S4 step is final for the response" 400 finalResponse.status.code
    | other =>
        reporter.fail "S4 step is final for the response" s!"got {stepTag other}"
    reporter.checkEq "S4 schedules no retry exchange" 1
      (← captureCount artifacts "s4")

/-! ## S5a — redirect status, method, and body rules -/

private structure RedirectCase where
  label : String
  capturePrefix : String
  status : Nat
  request : Http.Request
  inputs : Option Blob.Driver.Signing
  /-- Sign the initial request before the decision, so the signed case proves the field
  detector finds the four signer fields before the unsigned case asserts their absence. -/
  signInput : Bool
  expectedMethod : Http.Method
  expectedBody : ByteArray
  expectedSource : Bool

private def checkMatrixCase (reporter : Reporter) (executable artifacts : String)
    (redirectCase : RedirectCase) : IO Unit := do
  let capturePrefix := redirectCase.capturePrefix
  withPeer reporter s!"S5a {redirectCase.label} peer" executable
      #["redirect-matrix", s!"{artifacts}/{capturePrefix}", toString redirectCase.status]
      fun peer => do
    let base :=
      { redirectCase.request with url := urlFor peer.port redirectCase.request.url.path }
    let request ←
      match redirectCase.inputs, redirectCase.signInput with
      | some inputs, true =>
          let signed ← signedRequest inputs base
          checkSignerFields reporter s!"S5a {redirectCase.label} signed input" signed 1
          pure signed
      | _, _ => pure base
    let response ← send request
    reporter.checkEq s!"S5a {redirectCase.label}: status" redirectCase.status
      response.status.code
    let destination ← locationOf response
    let decision := Blob.Driver.decideRedirect (redirectLimits 5) 0
      (Blob.Driver.Operation.ofMethod request.method) request response.status destination
      redirectCase.inputs
    match decision with
    | .follow next =>
        reporter.pass s!"S5a {redirectCase.label}: follows"
        reporter.checkEq s!"S5a {redirectCase.label}: destination" destination next.request.url
        reporter.checkEq s!"S5a {redirectCase.label}: method" redirectCase.expectedMethod
          next.request.method
        reporter.check s!"S5a {redirectCase.label}: body"
          (next.request.body.toList == redirectCase.expectedBody.toList)
        reporter.checkEq s!"S5a {redirectCase.label}: bodySource presence"
          redirectCase.expectedSource next.request.bodySource.isSome
        if redirectCase.expectedSource then
          match redirectCase.request.bodySource, next.request.bodySource with
          | some original, some returned =>
              checkSourcePreserved reporter s!"S5a {redirectCase.label}" original returned
          | _, none =>
              reporter.fail s!"S5a {redirectCase.label}: preserved source bytes"
                "the returned request has no body source"
          | none, _ =>
              reporter.fail s!"S5a {redirectCase.label}: preserved source bytes"
                "the initial request has no body source"
        reporter.checkEq s!"S5a {redirectCase.label}: followed count" 1 next.followed
        reporter.checkEq s!"S5a {redirectCase.label}: same origin" false next.crossOrigin
        match redirectCase.inputs with
        | some _ =>
            checkSignerFields reporter s!"S5a {redirectCase.label} signed follow" next.request 1
        | none =>
            checkSignerFields reporter s!"S5a {redirectCase.label} unsigned follow" next.request 0
    | other =>
        reporter.fail s!"S5a {redirectCase.label}: follows" (redirectTag other)
    reporter.checkEq s!"S5a {redirectCase.label}: one initial request" 1
      (← captureCount artifacts capturePrefix)

private def scenarioS5a (reporter : Reporter) (executable artifacts : String) : IO Unit := do
  let cases : Array RedirectCase := #[
    { label := "GET 307", capturePrefix := "s5a-get-307", status := 307
      request := { method := .get, url := urlFor 0 "/start" }
      inputs := some signing, signInput := true
      expectedMethod := .get, expectedBody := .empty, expectedSource := false },
    { label := "GET 307 unsigned", capturePrefix := "s5a-get-307-unsigned", status := 307
      request := { method := .get, url := urlFor 0 "/start" }
      inputs := none, signInput := false
      expectedMethod := .get, expectedBody := .empty, expectedSource := false },
    { label := "HEAD 308", capturePrefix := "s5a-head-308", status := 308
      request := { method := .head, url := urlFor 0 "/start" }
      inputs := some signing, signInput := false
      expectedMethod := .head, expectedBody := .empty, expectedSource := false },
    { label := "PUT 307", capturePrefix := "s5a-put-307", status := 307
      request := { method := .put, url := urlFor 0 "/start", body := wholeBody "put-body" }
      inputs := some signing, signInput := false
      expectedMethod := .put, expectedBody := wholeBody "put-body", expectedSource := false },
    { label := "PUT 308 source", capturePrefix := "s5a-put-308-source", status := 308
      request := { method := .put, url := urlFor 0 "/start"
                   bodySource := some (replayableSource (wholeBody "put!")) }
      inputs := some unsignedSigning, signInput := false
      expectedMethod := .put, expectedBody := .empty, expectedSource := true },
    { label := "DELETE 308", capturePrefix := "s5a-delete-308", status := 308
      request := { method := .delete, url := urlFor 0 "/start" }
      inputs := some signing, signInput := false
      expectedMethod := .delete, expectedBody := .empty, expectedSource := false },
    { label := "POST 301", capturePrefix := "s5a-post-301", status := 301
      request := { method := .post, url := urlFor 0 "/start", body := wholeBody "post-body" }
      inputs := some signing, signInput := false
      expectedMethod := .get, expectedBody := .empty, expectedSource := false },
    { label := "POST 302", capturePrefix := "s5a-post-302", status := 302
      request := { method := .post, url := urlFor 0 "/start", body := wholeBody "post-body" }
      inputs := some signing, signInput := false
      expectedMethod := .get, expectedBody := .empty, expectedSource := false },
    { label := "POST 303 source", capturePrefix := "s5a-post-303-source", status := 303
      request := { method := .post, url := urlFor 0 "/start"
                   bodySource := some (replayableSource (wholeBody "post")) }
      inputs := some signing, signInput := false
      expectedMethod := .get, expectedBody := .empty, expectedSource := false },
    { label := "HEAD 303", capturePrefix := "s5a-head-303", status := 303
      request := { method := .head, url := urlFor 0 "/start" }
      inputs := some signing, signInput := false
      expectedMethod := .head, expectedBody := .empty, expectedSource := false } ]
  for redirectCase in cases do
    checkMatrixCase reporter executable artifacts redirectCase

/-! ## S5b — ordinary and region redirect re-signing -/

private def checkSignatureBinding (reporter : Reporter) (label : String)
    (returned : Http.Request) (initialAuthorization : String) (inputs : Blob.Driver.Signing)
    (region : String) : IO Unit := do
  let stripped := withoutSignerFields returned
  match signWith inputs region stripped with
  | .error detail => reporter.fail s!"{label}: recomputed signature" detail
  | .ok expected =>
      let returnedAuth := returned.header? "Authorization"
      let expectedAuth := expected.header? "Authorization"
      reporter.checkEq s!"{label}: one Authorization" 1
        (countHeader returned.headers "Authorization")
      reporter.checkEq s!"{label}: one x-amz-date" 1
        (countHeader returned.headers "x-amz-date")
      reporter.checkEq s!"{label}: one payload hash" 1
        (countHeader returned.headers "x-amz-content-sha256")
      reporter.checkEq s!"{label}: one session token" 1
        (countHeader returned.headers "x-amz-security-token")
      reporter.check s!"{label}: Authorization binds the returned request"
        (expectedAuth == returnedAuth)
      match returnedAuth with
      | none => reporter.fail s!"{label}: Authorization is present" "no Authorization field"
      | some auth =>
          reporter.check s!"{label}: signature differs from the initial one"
            (auth != initialAuthorization)

private def scenarioS5b (reporter : Reporter) (executable artifacts : String) : IO Unit := do
  -- A same-origin ordinary 307 is followed with a freshly bound signature.
  withPeer reporter "S5b ordinary peer" executable
      #["redirect-matrix", s!"{artifacts}/s5b-307", "307"] fun peer => do
    let base : Http.Request := { method := .get, url := urlFor peer.port "/start" }
    let request ← signedRequest signing base
    let initialAuthorization := (request.header? "Authorization").getD ""
    let response ← send request
    let destination ← locationOf response
    let decision := Blob.Driver.decideRedirect (redirectLimits 5) 0
      (Blob.Driver.Operation.ofMethod .get) request response.status destination (some signing)
    match decision with
    | .follow next =>
        reporter.pass "S5b ordinary 307: follows"
        reporter.checkEq "S5b ordinary 307: exact destination" destination next.request.url
        checkSignatureBinding reporter "S5b ordinary 307" next.request initialAuthorization
          signing signing.region
    | other =>
        reporter.fail "S5b ordinary 307: follows" (redirectTag other)

    let unsigned := Blob.Driver.decideRedirect (redirectLimits 5) 0
      (Blob.Driver.Operation.ofMethod .get) request response.status destination none
    match unsigned with
    | .signingRefused _ =>
        reporter.pass "S5b ordinary 307 without Signing is refused"
    | other =>
        reporter.fail "S5b ordinary 307 without Signing is refused" (redirectTag other)

  -- A 301 with a region hint is re-signed for the hinted region.
  withPeer reporter "S5b 301 region peer" executable
      #["redirect-301-region", s!"{artifacts}/s5b-301"] fun peer => do
    let base : Http.Request := { method := .get, url := urlFor peer.port "/start" }
    let request ← signedRequest signing base
    let initialAuthorization := (request.header? "Authorization").getD ""
    let response ← send request
    let destination ← locationOf response
    let region := (response.header? "x-amz-bucket-region").getD ""
    reporter.checkEq "S5b 301 region: response hint" "eu-west-1" region
    match Blob.Driver.decideRegion (redirectLimits 5) 0
        (Blob.Driver.Operation.ofMethod .get) signing request response destination region with
    | .follow next =>
        reporter.pass "S5b 301 region: follows"
        reporter.checkEq "S5b 301 region: hinted region" "eu-west-1" next.region
        reporter.checkEq "S5b 301 region: followed count" 1 next.followed
        reporter.checkEq "S5b 301 region: destination" destination next.request.url
        checkSignatureBinding reporter "S5b 301 region" next.request initialAuthorization
          signing "eu-west-1"
        match signWith signing "us-east-1" (withoutSignerFields next.request) with
        | .ok current =>
            reporter.check "S5b 301 region: differs from the current-region signature"
              (current.header? "Authorization" != next.request.header? "Authorization")
        | .error _ =>
            reporter.fail "S5b 301 region: current-region comparison" "signer refused"
    | other =>
        reporter.fail "S5b 301 region: follows" (regionTag other)

  -- A 400 region correction is a bounded re-signed hop.
  withPeer reporter "S5b 400 region peer" executable
      #["region-400", s!"{artifacts}/s5b-400"] fun peer => do
    let base : Http.Request := { method := .get, url := urlFor peer.port "/start" }
    let request ← signedRequest signing base
    let initialAuthorization := (request.header? "Authorization").getD ""
    let response ← send request
    let destination := urlFor peer.port "/eu"
    let region := (response.header? "x-amz-bucket-region").getD ""
    reporter.checkEq "S5b 400 region: status" 400 response.status.code
    reporter.checkEq "S5b 400 region: response hint" "eu-west-1" region
    match Blob.Driver.decideRegion (redirectLimits 5) 0
        (Blob.Driver.Operation.ofMethod .get) signing request response destination region with
    | .follow next =>
        reporter.pass "S5b 400 region: follows"
        reporter.checkEq "S5b 400 region: hinted region" "eu-west-1" next.region
        reporter.checkEq "S5b 400 region: followed count" 1 next.followed
        reporter.checkEq "S5b 400 region: destination" destination next.request.url
        checkSignatureBinding reporter "S5b 400 region" next.request initialAuthorization
          signing "eu-west-1"
        match signWith signing "us-east-1" (withoutSignerFields next.request) with
        | .ok current =>
            reporter.check "S5b 400 region: differs from the current-region signature"
              (current.header? "Authorization" != next.request.header? "Authorization")
        | .error _ =>
            reporter.fail "S5b 400 region: current-region comparison" "signer refused"
    | other =>
        reporter.fail "S5b 400 region: follows" (regionTag other)

/-! ## S6a — redirect loop hop bound -/

private def scenarioS6a (reporter : Reporter) (executable artifacts : String) : IO Unit := do
  withPeer reporter "S6a peer" executable
      #["redirect-loop", s!"{artifacts}/s6a"] fun peer => do
    let limits := redirectLimits 2
    let operation := Blob.Driver.Operation.ofMethod .get
    let initial : Http.Request := { method := .get, url := urlFor peer.port "/loop0" }
    let firstResponse ← send initial
    let firstDestination ← locationOf firstResponse
    match Blob.Driver.decideRedirect limits 0 operation initial firstResponse.status
        firstDestination (some signing) with
    | .follow first =>
        reporter.checkEq "S6a first follow count" 1 first.followed
        let secondResponse ← send first.request
        let secondDestination ← locationOf secondResponse
        match Blob.Driver.decideRedirect limits first.followed operation first.request
            secondResponse.status secondDestination (some signing) with
        | .follow second =>
            reporter.checkEq "S6a second follow count" 2 second.followed
            let thirdResponse ← send second.request
            let thirdDestination ← locationOf thirdResponse
            match Blob.Driver.decideRedirect limits second.followed operation second.request
                thirdResponse.status thirdDestination (some signing) with
            | .notFollowed (.hopLimit 2) =>
                reporter.pass "S6a third redirect stops at the hop limit"
            | .notFollowed reason =>
                reporter.fail "S6a third redirect stops at the hop limit"
                  s!"got {repr reason}"
            | other =>
                reporter.fail "S6a third redirect stops at the hop limit" (redirectTag other)
            reporter.checkEq "S6a peer saw exactly three requests" 3
              (← captureCount artifacts "s6a")
        | other =>
            reporter.fail "S6a second follow count" (redirectTag other)
    | other =>
        reporter.fail "S6a first follow count" (redirectTag other)

/-! ## S6b — cross-origin credential and token removal -/

private def sixFields : Array String :=
  #["authorization", "cookie", "proxy-authorization", "x-amz-security-token",
    "x-amz-date", "x-amz-content-sha256"]

private def scenarioS6b (reporter : Reporter) (executable artifacts : String) : IO Unit := do
  -- The target listener starts first so the origin can name its port.
  let targetChild : IO.Process.Child { stdin := .null, stdout := .piped, stderr := .inherit } ←
    IO.Process.spawn {
      cmd := executable
      args := #["cross-origin-target", s!"{artifacts}/s6b-target"]
      stdin := .null
      stdout := .piped
      stderr := .inherit }
  let targetPeer : Peer :=
    { port := 0, child := targetChild }
  let targetLine ← readLineFrom targetChild.stdout 128
  let targetText := targetLine.trimAscii.toString
  let targetPort? : Option Nat :=
    if targetText.startsWith "PORT " then (targetText.drop 5).toString.toNat? else none
  match targetPort? with
  | none =>
      stopPeer targetPeer
      throw (IO.userError s!"the target peer printed {reprStr targetText}")
  | some targetPort =>
      let targetPeer := { targetPeer with port := targetPort }
      let outcome ←
        try
          withPeer reporter "S6b origin peer" executable
              #["cross-origin-origin", s!"{artifacts}/s6b-origin", toString targetPort]
              fun origin => do
            let cookie ← header! "Cookie" "fixture=1"
            let proxy ← header! "Proxy-Authorization" "Basic Zml4dHVyZQ=="
            let unsigned : Http.Request :=
              { method := .get, url := urlFor origin.port "/secret"
                headers := #[cookie, proxy] }
            let request ← signedRequest signing unsigned
            let response ← send request
            let originCapture ← readCapture! (capturePath artifacts "s6b-origin" 0)
            for field in sixFields do
              reporter.check s!"S6b origin positive control: {field}" (fieldPresent originCapture field)
            let destination ← locationOf response
            match Blob.Driver.decideRedirect (redirectLimits 5) 0
                (Blob.Driver.Operation.ofMethod .get) request response.status destination
                none with
            | .follow next =>
                reporter.checkEq "S6b cross-origin hop" true next.crossOrigin
                reporter.checkEq "S6b followed count" 1 next.followed
                let _ ← send next.request
            | other =>
                reporter.fail "S6b cross-origin decision follows" (redirectTag other)
            let targetCapture ← readCapture! (capturePath artifacts "s6b-target" 0)
            for field in sixFields do
              reporter.check s!"S6b target absence: {field}"
                (!fieldPresent targetCapture field)
          pure none
        catch error => pure (some error)
      stopPeer targetPeer
      match outcome with
      | none => pure ()
      | some error => reporter.fail "S6b origin peer" (toString error)

/-! ## S7 — redirect ordering and retry-budget reset -/

private def scenarioS7 (reporter : Reporter) (executable artifacts : String) : IO Unit := do
  withPeer reporter "S7 peer" executable
      #["redirect-retry-200", s!"{artifacts}/s7"] fun peer => do
    let request : Http.Request := { method := .get, url := urlFor peer.port "/start" }
    let first ← send request
    let destination ← locationOf first
    let input : Blob.Driver.StepInput String :=
      { operation := Blob.Driver.Operation.ofMethod .get
        retry := retryPolicy
        jitter := 3
        state := { attempt := 3, hops := 0 }
        request
        destination
        signing := some signing }
    let firstStep := Blob.Driver.step input (.response first (some "ServiceUnavailable"))
    match firstStep with
    | .follow next =>
        reporter.pass "S7 redirect precedes an exhausted retry bound"
        match Blob.Driver.State.advance input.state firstStep with
        | none => reporter.fail "S7 follow advances state" "no next state"
        | some afterRedirect =>
            reporter.checkEq "S7 follow resets attempt" 1 afterRedirect.attempt
            reporter.checkEq "S7 follow keeps the hop count" 1 afterRedirect.hops
            let second ← send next.request
            let code ← decodedCode! second
            let secondStep := Blob.Driver.step
              { input with state := afterRedirect, request := next.request
                           destination := next.request.url }
              (.response second (some code))
            match secondStep with
            | .retry 13 =>
                reporter.pass "S7 redirected target retries with the first-attempt delay"
                match Blob.Driver.State.advance afterRedirect secondStep with
                | none => reporter.fail "S7 retry advances state" "no next state"
                | some afterRetry =>
                    reporter.checkEq "S7 retry advances attempt" 2 afterRetry.attempt
                    reporter.checkEq "S7 retry keeps the hop count" 1 afterRetry.hops
                    let third ← send next.request
                    let thirdStep := Blob.Driver.step
                      { input with state := afterRetry, request := next.request
                                   destination := next.request.url }
                      (.response third none)
                    match thirdStep with
                    | .final response =>
                        reporter.checkEq "S7 final response is 200" 200 response.status.code
                    | other =>
                        reporter.fail "S7 final response is 200" (stepTag other)
                    reporter.checkEq "S7 peer saw exactly three requests" 3
                      (← captureCount artifacts "s7")
            | other =>
                reporter.fail "S7 redirected target retries with the first-attempt delay"
                  (stepTag other)
    | other =>
        reporter.fail "S7 redirect precedes an exhausted retry bound" (stepTag other)

/-! ## S8 — source-cursor replay gate and body-dropping redirects -/

private def scenarioS8 (reporter : Reporter) (_executable _artifacts : String) : IO Unit := do
  let sourceRequest : Http.Request :=
    { method := .post, url := urlFor 1 "/source", bodySource := some inertSource }
  let sourceOperation : Blob.Driver.Operation :=
    { method := .post, idempotent := false, replayable := true, bodyReplayable := false }
  let limits := redirectLimits 5
  for status in [307, 308] do
    let destination := urlFor 1 s!"/{status}"
    match Blob.Driver.decideRedirect limits 0 sourceOperation sourceRequest
        { code := status } destination (some signing) with
    | .notFollowed .bodyNotReplayable =>
        reporter.pass s!"S8 {status} preserving a non-replayable source is refused"
    | other =>
        reporter.fail s!"S8 {status} preserving a non-replayable source is refused"
          (redirectTag other)
  let regionHeader ← header! "x-amz-bucket-region" "eu-west-1"
  let regionResponse : Http.Response :=
    { status := { code := 400 }, headers := #[regionHeader] }
  match Blob.Driver.decideRegion limits 0 sourceOperation signing sourceRequest
      regionResponse (urlFor 1 "/eu") "eu-west-1" with
  | .notFollowed .bodyNotReplayable =>
      reporter.pass "S8 400 region correction preserving the source is refused"
  | other =>
      reporter.fail "S8 400 region correction preserving the source is refused"
        (regionTag other)

  let droppingCases : Array (String × Http.Request) := #[
    ("POST 301", { method := .post, url := urlFor 1 "/start"
                   bodySource := some inertSource }),
    ("POST 302", { method := .post, url := urlFor 1 "/start"
                   bodySource := some inertSource }),
    ("POST 303", { method := .post, url := urlFor 1 "/start"
                   bodySource := some inertSource }),
    ("HEAD 303", { method := .head, url := urlFor 1 "/start"
                   bodySource := some inertSource }) ]
  for (label, request) in droppingCases do
    let status := if label == "POST 301" then 301
      else if label == "POST 302" then 302 else 303
    let expectedMethod := if label == "HEAD 303" then .head else .get
    reporter.checkEq s!"S8 {label}: bodySource present" true request.bodySource.isSome
    match Blob.Driver.decideRedirect limits 0 sourceOperation request
        { code := status } (urlFor 1 "/moved") (some signing) with
    | .follow next =>
        reporter.pass s!"S8 {label}: body-dropping redirect follows"
        reporter.checkEq s!"S8 {label}: method" expectedMethod next.request.method
        reporter.check s!"S8 {label}: body is empty" next.request.body.isEmpty
        reporter.checkEq s!"S8 {label}: bodySource removed" false
          next.request.bodySource.isSome
        reporter.checkEq s!"S8 {label}: signed follow" 1
          (countHeader next.request.headers "Authorization")
    | other =>
        reporter.fail s!"S8 {label}: body-dropping redirect follows" (redirectTag other)

  let wholeBodyRequest : Http.Request :=
    { method := .put, url := urlFor 1 "/start", body := wholeBody "whole-body" }
  let wholeBodyOperation : Blob.Driver.Operation :=
    { method := .put, idempotent := true, replayable := true, bodyReplayable := false }
  match Blob.Driver.decideRedirect limits 0 wholeBodyOperation wholeBodyRequest
      { code := 307 } (urlFor 1 "/moved") (some signing) with
  | .follow next =>
      reporter.pass "S8 whole-body ByteArray remains replayable"
      reporter.check s!"S8 whole body preserved"
        (next.request.body.toList == (wholeBody "whole-body").toList)
  | other =>
      reporter.fail "S8 whole-body ByteArray remains replayable" (redirectTag other)

/-! ## Dispatch -/

private def runAll (reporter : Reporter) (executable artifacts : String) : IO Unit := do
  scenarioS1 reporter executable artifacts
  scenarioS2 reporter executable artifacts
  scenarioS3 reporter executable artifacts
  scenarioS4 reporter executable artifacts
  scenarioS5a reporter executable artifacts
  scenarioS5b reporter executable artifacts
  scenarioS6a reporter executable artifacts
  scenarioS6b reporter executable artifacts
  scenarioS7 reporter executable artifacts
  scenarioS8 reporter executable artifacts

private def runScenario (reporter : Reporter) (executable artifacts selector : String) :
    IO (Except String Unit) := do
  match selector with
  | "S1" => scenarioS1 reporter executable artifacts; pure (.ok ())
  | "S2" => scenarioS2 reporter executable artifacts; pure (.ok ())
  | "S3" => scenarioS3 reporter executable artifacts; pure (.ok ())
  | "S4" => scenarioS4 reporter executable artifacts; pure (.ok ())
  | "S5a" => scenarioS5a reporter executable artifacts; pure (.ok ())
  | "S5b" => scenarioS5b reporter executable artifacts; pure (.ok ())
  | "S6a" => scenarioS6a reporter executable artifacts; pure (.ok ())
  | "S6b" => scenarioS6b reporter executable artifacts; pure (.ok ())
  | "S7" => scenarioS7 reporter executable artifacts; pure (.ok ())
  | "S8" => scenarioS8 reporter executable artifacts; pure (.ok ())
  | other => pure (.error s!"unknown scenario {other}")

def main (args : List String) : IO UInt32 := do
  let (executable, rest) ←
    match args with
    | executable :: rest => pure (executable, rest)
    | [] => throw (IO.userError "usage: DriverContract <peer> <artifacts> [--scenario ID | --all]")
  let (artifacts, selectorArgs) ←
    match rest with
    | artifacts :: selector => pure (artifacts, selector)
    | [] => throw (IO.userError "usage: DriverContract <peer> <artifacts> [--scenario ID | --all]")
  let reporter ← Reporter.new
  let selector ←
    match selectorArgs with
    | ["--all"] => pure "all"
    | ["--scenario", id] => pure id
    | _ => throw (IO.userError "usage: DriverContract <peer> <artifacts> [--scenario ID | --all]")
  if selector == "all" then
    runAll reporter executable artifacts
  else
    match ← runScenario reporter executable artifacts selector with
    | .ok () => pure ()
    | .error detail => throw (IO.userError detail)
  let failures ← reporter.failures.get
  let total ← reporter.total.get
  IO.println s!"{total - failures}/{total} checks passed"
  pure (if failures == 0 then 0 else 1)

end BlobDriverContract

def main (args : List String) : IO UInt32 := BlobDriverContract.main args
