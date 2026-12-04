/-
  The pure retry and redirect composition layer.

  An operation declares, once, how it may be replayed: whether its semantics are idempotent,
  whether the caller may send it again at all, and whether a body source can open a fresh
  cursor. A retry decision is derived from that declaration plus the caller's retry policy, the
  one-based failed attempt, and caller-supplied jitter. A redirect decision is derived from the
  upstream `Http.Policy.Redirect` policy, which owns the 301/302/303/307/308 method and body
  rules, the cross-origin credential sanitation, and the hop cap. The composition classifies a
  region correction or redirect before it classifies an ordinary retryable failure.

  Nothing here performs an effect. A decision is data: the adapter sends the returned request
  and waits for the returned delay. The module reads no clock, draws no random value, opens no
  socket, sleeps, and names no monad or transport type. Re-signing a same-origin redirect or a
  region correction is the pure signer over the caller's explicit credential, timestamp,
  service, and region; a cross-origin hop is never signed and never re-supplies old-origin
  credentials.

  A carried request may hold bearer material (`Authorization`, a session token, a presigned
  URL), so the decision structures deliberately derive no `Repr`. Errors carry only the
  signer's structural refusal text, never a credential or signature value.
-/
import Http.Value
import Http.Policy.Retry
import Http.Policy.Redirect
import Blob.SigV4

namespace Blob.Driver

open Http

/-! ## Per-operation replay knowledge -/

/-- What one operation permits when a call fails.

`idempotent` is a property of the operation's semantics, not of the method the request happens
to carry after a redirect: a POST replayed as a GET by a 303 is still not the original
operation's idempotent replay. `replayable` is the caller's permission to send the operation
again at all; a presigned or otherwise one-shot request sets it to `false` even when its method
is GET. `bodyReplayable` says a body source can open a fresh cursor for a replay; it is moot for
a request without a body source and must be `true` there, because a whole-body `ByteArray` is
already a replayable value. -/
structure Operation where
  /-- The operation's own request method. -/
  method : Http.Method
  /-- Whether replaying the operation has the same effect as sending it once. -/
  idempotent : Bool
  /-- Whether the caller may issue the operation again at all. -/
  replayable : Bool := true
  /-- Whether a body-backed request can open a fresh source cursor for a replay. -/
  bodyReplayable : Bool := true
deriving Repr, BEq, DecidableEq

/-- An ordinary operation whose idempotency is the HTTP method's. This is an explicit choice by
the caller: the decision functions never read a redirected request's current method. -/
def Operation.ofMethod (method : Http.Method) : Operation :=
  { method, idempotent := Http.Policy.Retry.isIdempotent method }

/-- A presigned or other one-shot operation: its URL or body is a bearer value, so the caller
may not replay it. The method still names the request shape. -/
def Operation.oneShot (method : Http.Method) : Operation :=
  { method, idempotent := Http.Policy.Retry.isIdempotent method, replayable := false }

/-- Whether the operation may be replayed after a failure. Idempotency alone is not enough: a
one-shot operation is never replayed, and a body whose cursor cannot be reopened is not either. -/
def Operation.retryAllowed (operation : Operation) : Bool :=
  operation.replayable && operation.idempotent && operation.bodyReplayable

/-! ## Retry decisions -/

/-- Why a retry was refused, in the order the decision checks them. -/
inductive RetryStop where
  /-- The failed attempt already reached the policy's maximum, which counts the first call. -/
  | attemptsExhausted
  /-- The operation is not idempotent, so a replay could repeat its effect. -/
  | notIdempotent
  /-- The operation is one-shot or presigned, so replaying it would reuse a bearer value. -/
  | notReplayable
  /-- The body source cannot open a fresh cursor for a replay. -/
  | bodyNotReplayable
  /-- The failure is not in the caller's retryable set. -/
  | notRetryable
deriving Repr, BEq, DecidableEq

/-- A typed retry outcome. `.retry` carries the delay the adapter must wait, as data. -/
inductive RetryDecision where
  /-- Wait `delayMs` and replay the call. The delay already includes the capped backoff and the
  caller's normalized jitter. -/
  | retry (delayMs : Nat)
  /-- Do not replay the call, for the reported reason. -/
  | stop (reason : RetryStop)
deriving Repr, BEq, DecidableEq

/-- The refused-retry reason. The order matches `Http.Policy.Retry.Policy.decide` so the reason
agrees with the upstream decision it explains. -/
private def stopReason {Code : Type} (policy : Http.Policy.Retry.Policy Code)
    (operation : Operation) (attempt : Http.Policy.Retry.Attempt Code) : RetryStop :=
  if attempt.attempt ≥ policy.maxAttempts then
    .attemptsExhausted
  else if !operation.replayable then
    .notReplayable
  else if !operation.idempotent then
    .notIdempotent
  else if !operation.bodyReplayable then
    .bodyNotReplayable
  else
    .notRetryable

/-- Decide whether to replay a failed call.

The upstream `Http.Policy.Retry.Policy.decide` owns the attempt bound, the capped exponential
backoff, and the jitter normalization; this function supplies the operation's replay permission
as its idempotency argument and maps its decision to the typed reason. A one-shot, non-idempotent,
or non-reopenable operation stops even when the failure code is in the retryable set and the
transport failed. `attempt.attempt` is one-based, and `policy.maxAttempts` counts the first
call. No clock or random source is read: the caller supplies `jitter` and receives `delayMs`. -/
def decideRetry {Code : Type} [BEq Code] (policy : Http.Policy.Retry.Policy Code)
    (operation : Operation) (attempt : Http.Policy.Retry.Attempt Code) (jitter : Nat) :
    RetryDecision :=
  match Http.Policy.Retry.Policy.decide policy operation.retryAllowed attempt jitter with
  | .retry delayMs => .retry delayMs
  | .stop => .stop (stopReason policy operation attempt)

/-! ## Credential and signing sanitation -/

/-- Whether a field is a signature or signing-time field that a fresh signature replaces. -/
private def isSigningHeader (header : Http.Header) : Bool :=
  header.nameEq "Authorization" || header.nameEq "x-amz-date"
    || header.nameEq "x-amz-content-sha256" || header.nameEq "x-amz-security-token"

/-- Whether a request already carries any SigV4 signer field. An unsigned request may be
redirected same-origin without new signing inputs; a signed one may not, because the stale
signature would otherwise be dropped silently. -/
private def hasSigningFields (request : Http.Request) : Bool :=
  request.headers.any isSigningHeader

/-- Whether a field carries a credential that belongs to the old origin. -/
private def isCredentialHeader (header : Http.Header) : Bool :=
  header.nameEq "Authorization" || header.nameEq "Cookie"
    || header.nameEq "Proxy-Authorization"

/-- Whether a field is the caller's `Host`. The destination URL is authoritative, so a fresh
hop removes it and lets the renderer derive the new one. -/
private def isHostHeader (header : Http.Header) : Bool :=
  header.nameEq "Host"

/-- Remove the fields a fresh hop must not carry. A stale signature and its signing metadata
are always removed, because the destination URL or region changed and the old signature is no
longer valid; a cross-origin hop also loses its old-origin credentials. `SigV4.signRequest`
appends `Authorization`, `x-amz-date`, `x-amz-content-sha256`, and `x-amz-security-token`
rather than replacing them, so these fields must be removed before a redirect is re-signed and
must never survive a cross-origin hop. The caller's `Host` is removed in both cases. -/
private def sanitizeForHop (headers : Array Http.Header) (crossOrigin : Bool) :
    Array Http.Header :=
  headers.filter fun header =>
    !isHostHeader header && !isSigningHeader header
      && !(crossOrigin && isCredentialHeader header)

/-- Whether a followed request still carries an incremental body source. A whole-body
`ByteArray` is already a replayable value; only a source needs a fresh cursor, which is what
`Operation.bodyReplayable` names. -/
private def preservesBodySource (request : Http.Request) : Bool :=
  request.bodySource.isSome

/-- The caller's pure signing parameters for a same-origin redirect or a region correction.
`region` is the caller's current region for an ordinary redirect; a region correction substitutes
the provider hint for it. `payloadHash` and `unsignedPayload` describe the body of the request
being signed, not the request that failed, since the signer does not open a body source. The
structure derives no `Repr`: it holds bearer credentials. -/
structure Signing where
  /-- The caller's credential. -/
  credentials : Blob.SigV4.Credentials
  /-- The explicit signing instant, supplied by the caller's clock. -/
  timestamp : Blob.SigV4.Timestamp
  /-- The caller's current SigV4 region; a region correction substitutes the provider hint. -/
  region : String
  /-- The SigV4 service name. -/
  service : String := "s3"
  /-- The payload digest of the request being signed's body, when the caller supplies one. -/
  payloadHash : Option String := none
  /-- Whether to sign the S3 `UNSIGNED-PAYLOAD` literal, as a source-backed request does. -/
  unsignedPayload : Bool := false

/-- Sign one hop with the caller's explicit credential, instant, service, and target region. The
caller must have removed stale signing fields first; `SigV4.signRequest` appends the new
`Authorization`, date, payload hash, and session token rather than replacing them. -/
private def signWith (signing : Signing) (region : String) (request : Http.Request) :
    Except String Http.Request :=
  Blob.SigV4.signRequest
    { request := request
      credentials := signing.credentials
      timestamp := signing.timestamp
      region
      service := signing.service
      payloadHash := signing.payloadHash
      unsignedPayload := signing.unsignedPayload }

/-! ## Redirect decisions -/

/-- Why a redirect was not followed. This mirrors `Http.Policy.Redirect.Reason` and adds the
refusals the driver must apply around the policy: a one-shot request may not be redirected
because the redirect would replay or alter its bearer URL, and a body source the caller cannot
reopen may not be carried to the next hop. -/
inductive RedirectStop where
  /-- The status is not a 3xx redirect. -/
  | notRedirect (code : Nat)
  /-- The status is a 3xx this policy does not follow: 300, 304, 305, 306, or an unknown
  redirect status. -/
  | unsupportedRedirectStatus (code : Nat)
  /-- Following would exceed the caller's redirect cap. -/
  | hopLimit (limit : Nat)
  /-- The redirect would preserve an incremental body source whose fresh cursor the caller
  cannot open. A whole-body value is already replayable and is not refused here. -/
  | bodyNotReplayable
  /-- The operation is one-shot or presigned and must not be redirected. -/
  | notReplayable
deriving Repr, BEq, DecidableEq

/-- The request for the next hop, already sanitized and, when same-origin, re-signed. -/
structure RedirectNext where
  /-- The destination URL, adjusted method and body, and sanitized fields. The old signature and
  its signing metadata are gone; a cross-origin hop has also lost `Authorization`, `Cookie`, and
  `Proxy-Authorization`. A same-origin hop is re-signed for the caller's current region when
  signing inputs are supplied; an originally unsigned same-origin hop with no inputs is followed
  sanitized and unsigned. A cross-origin hop is always unsigned because old-origin credentials
  are never re-supplied. -/
  request : Http.Request
  /-- Redirects followed including this hop. -/
  followed : Nat
  /-- Whether this hop crossed origins. A cross-origin hop is credential-free and unsigned. -/
  crossOrigin : Bool

/-- What to do with a response that is a redirect. -/
inductive RedirectDecision where
  /-- Follow the redirect with the sanitized and (same-origin only) re-signed next request. -/
  | follow (next : RedirectNext)
  /-- Do not follow the redirect, for the reported reason. -/
  | notFollowed (reason : RedirectStop)
  /-- The next request is same-origin, the original carried SigV4 signer fields, and the caller
  supplied no signing parameters; or the supplied signer refused the next request. The detail is
  the signer's structural text, which carries no credential, signature, or URL. -/
  | signingRefused (detail : String)

/-- Map the upstream refusal to the driver's, which adds only the replay refusal. -/
private def stopOfReason : Http.Policy.Redirect.Reason → RedirectStop
  | .notRedirect code => .notRedirect code
  | .unsupportedRedirectStatus code => .unsupportedRedirectStatus code
  | .hopLimit limit => .hopLimit limit

/-- Decide whether to follow a redirect response.

The upstream `Http.Policy.Redirect.decide` is the authority for the 301/302/303/307/308 method
and body rules, stale framing removal, `Host` removal, cross-origin credential stripping, and
the hop bound. A one-shot operation is refused before the policy is consulted, because following
would replay its bearer URL. A follow candidate that still carries an incremental body source is
refused with `bodyNotReplayable` when the caller says that source has no fresh cursor; a
body-dropping 303 or POST 301/302 has already cleared the source, and a whole-body value needs
no cursor. The candidate then drops the old signature and its signing metadata, because the
destination changed. A same-origin hop is re-signed with the caller's explicit signing
parameters and current region when those are supplied. When they are absent, an originally
unsigned request is followed sanitized and unsigned, while an originally signed request is a
typed signing refusal rather than a silent loss of its signature. A cross-origin hop is returned
credential-free and unsigned, and the caller's signing parameters are not applied to it. `hops`
counts redirects already followed; a followed decision reports `hops + 1` and the caller carries
that count into the next decision. A refusal does not advance the hop count because no hop is
taken. -/
def decideRedirect (limits : Http.Policy.Redirect.Limits) (hops : Nat)
    (operation : Operation) (request : Http.Request) (status : Http.Status)
    (destination : Http.Url) (signing : Option Signing := none) : RedirectDecision :=
  if !operation.replayable then
    .notFollowed .notReplayable
  else
    match Http.Policy.Redirect.decide limits hops request status destination with
    | .notFollowed reason => .notFollowed (stopOfReason reason)
    | .follow next =>
      if !operation.bodyReplayable && preservesBodySource next.request then
        .notFollowed .bodyNotReplayable
      else
        let cleaned : Http.Request :=
          { next.request with
            headers := sanitizeForHop next.request.headers next.crossOrigin }
        if next.crossOrigin then
          .follow { request := cleaned, followed := next.followed, crossOrigin := true }
        else
          match signing with
          | none =>
            if hasSigningFields request then
              .signingRefused
                "a same-origin redirect of a signed request requires explicit signing parameters"
            else
              .follow { request := cleaned, followed := next.followed, crossOrigin := false }
          | some signing =>
            match signWith signing signing.region cleaned with
            | .ok request =>
              .follow { request := request, followed := next.followed, crossOrigin := false }
            | .error detail => .signingRefused detail

/-! ## Region corrections -/

/-- The re-signed request for a region correction. -/
structure RegionNext where
  /-- The next request. It is signed for `region` when the hop stays on the same origin; a
  cross-origin hop is returned without credentials and without a signature. -/
  request : Http.Request
  /-- The provider-hinted region named by the response. -/
  region : String
  /-- Redirects followed including this correction. -/
  followed : Nat
  /-- Whether the destination crossed origins. A cross-origin correction carries no
  old-origin credentials, and the driver does not re-sign it. -/
  crossOrigin : Bool

/-- What to do with a region correction. -/
inductive RegionDecision where
  /-- Follow the correction with the re-signed (same-origin) or sanitized (cross-origin) request. -/
  | follow (next : RegionNext)
  /-- Do not follow the correction, for the reported reason. -/
  | notFollowed (reason : RedirectStop)
  /-- The signer refused the next request. The detail is the signer's structural text, which
  carries no credential, signature, or URL. -/
  | signingRefused (detail : String)

/-- The provider's bucket-region hint, when the response carries one. S3 sends
`x-amz-bucket-region` on a permanent redirect and on the region-specific 400. -/
def regionHint (response : Http.Response) : Option String :=
  response.header? "x-amz-bucket-region"

/-- Whether a response is a region correction: a 301 permanent redirect or a 400 that names the
bucket's region. A 400 without the hint is an ordinary service error and is classified as a
retryable or terminal failure instead. -/
def isRegionCorrection (response : Http.Response) : Bool :=
  (response.status.code == 301 || response.status.code == 400) && (regionHint response).isSome

/-- Whether a status is in the 3xx redirect class. -/
private def isRedirectStatus (status : Http.Status) : Bool :=
  300 ≤ status.code && status.code < 400

/-- Retarget a request for a 400 region correction: the destination URL, the same method and
body, and no stale host or signature fields. -/
private def retarget (request : Http.Request) (destination : Http.Url) (crossOrigin : Bool) :
    Http.Request :=
  { request with
    url := destination
    headers := sanitizeForHop request.headers crossOrigin }

/-- Clean and sign the next request. A same-origin hop is re-signed with the hinted region; a
cross-origin hop is returned credential-free and unsigned, because the redirect policy removed
the old-origin credentials and the driver must not silently re-supply them. -/
private def signForRegion (signing : Signing) (region : String) (crossOrigin : Bool)
    (followed : Nat) (request : Http.Request) : RegionDecision :=
  let next : Http.Request :=
    { request with headers := sanitizeForHop request.headers crossOrigin }
  if crossOrigin then
    .follow { request := next, region, followed, crossOrigin }
  else
    match signWith signing region next with
    | .ok signed => .follow { request := signed, region, followed, crossOrigin }
    | .error detail => .signingRefused detail

/-- Decide a region correction.

A 301 uses the upstream redirect policy for the method and body rules, then re-signs the
sanitized request for the hinted region. A 400 has no redirect status, so the request is
retargeted with its method and body unchanged and re-signed; that correction still counts
against the same redirect hop bound, because it is a bounded next hop rather than a retry of the
same target. A region correction preserves the body, so it is refused with `bodyNotReplayable`
when the caller says the request's incremental body source has no fresh cursor; a whole-body
value is not refused. A refused correction takes no hop. A cross-origin correction is returned
credential-free without a signature. A one-shot operation is refused before any request is
built. -/
def decideRegion (limits : Http.Policy.Redirect.Limits) (hops : Nat)
    (operation : Operation) (signing : Signing) (request : Http.Request)
    (response : Http.Response) (destination : Http.Url) (region : String) :
    RegionDecision :=
  if !operation.replayable then
    .notFollowed .notReplayable
  else if response.status.code == 400 then
    if hops ≥ limits.maxRedirects then
      .notFollowed (.hopLimit limits.maxRedirects)
    else if !operation.bodyReplayable && preservesBodySource request then
      .notFollowed .bodyNotReplayable
    else
      let crossOrigin := !Http.Policy.Redirect.sameOrigin request.url destination
      signForRegion signing region crossOrigin (hops + 1)
        (retarget request destination crossOrigin)
  else
    match Http.Policy.Redirect.decide limits hops request response.status destination with
    | .follow next =>
      if !operation.bodyReplayable && preservesBodySource next.request then
        .notFollowed .bodyNotReplayable
      else
        signForRegion signing region next.crossOrigin next.followed next.request
    | .notFollowed reason => .notFollowed (stopOfReason reason)

/-! ## Call state and composition -/

/-- The state the caller threads through one logical call.

`attempt` is the one-based count of failed attempts against the current target; `hops` is the
number of redirects already followed, which the redirect policy's bound counts. A followed
redirect restarts `attempt` at one while carrying `hops` forward, so a redirect does not consume
the target's ordinary retry budget and the separate hop limit still bounds the chain. -/
structure State where
  /-- The failed attempts against the current target, one-based. -/
  attempt : Nat := 1
  /-- Redirect hops followed so far, including region corrections. -/
  hops : Nat := 0
deriving Repr, BEq, DecidableEq

/-- The state after a retry: the next attempt is one more against the same target. -/
def State.afterRetry (state : State) : State :=
  { state with attempt := state.attempt + 1 }

/-- The state after a followed redirect or region correction: the new target's retry budget
starts over at one, while the redirect hop count carries the policy's cumulative `followed`. -/
def State.afterRedirect (state : State) (followed : Nat) : State :=
  { state with attempt := 1, hops := followed }

/-- What the adapter observed for the attempt it just made. A decoded failure code is supplied
by the caller; `transportFailure` marks a failure below HTTP, which has no response and is
classified only by the retry policy. -/
inductive Observation (Code : Type) where
  /-- A complete response, with the caller's decoded failure code when one applies. -/
  | response (response : Http.Response) (code : Option Code)
  /-- A failure below HTTP, with the caller's decoded failure code when one applies. -/
  | transportFailure (code : Option Code)

/-- The caller-supplied constants and current state for one exchange. The request and the
already-resolved destination are those of the attempt just made; the signer parameters are the
caller's explicit credential, instant, service, and current region for a same-origin redirect
or a region correction. -/
structure StepInput (Code : Type) where
  /-- The operation's explicit replay knowledge. -/
  operation : Operation
  /-- The caller's retry policy. -/
  retry : Http.Policy.Retry.Policy Code
  /-- The caller-drawn jitter, as pure data. -/
  jitter : Nat := 0
  /-- The redirect hop bound. -/
  limits : Http.Policy.Redirect.Limits := {}
  /-- The call's attempt and hop state. -/
  state : State := {}
  /-- The request the adapter sent. -/
  request : Http.Request
  /-- The already-resolved redirect destination for this response. -/
  destination : Http.Url
  /-- The signing parameters for a same-origin redirect or region correction, when supplied. -/
  signing : Option Signing := none

/-- The next action the adapter executes. Every constructor is data; none performs the action. -/
inductive Step (Code : Type) where
  /-- Wait `delayMs` and replay the request against the same target. -/
  | retry (delayMs : Nat)
  /-- Follow the sanitized redirect request to its destination; a same-origin hop with signing
  inputs is re-signed. -/
  | follow (next : RedirectNext)
  /-- Follow a region correction with the re-signed or sanitized request. -/
  | region (next : RegionNext)
  /-- The redirect was not followed. This is terminal: an ordinary retry must not bypass it. -/
  | notFollowed (reason : RedirectStop)
  /-- The call ends with this response. -/
  | final (response : Http.Response)
  /-- The call ends with this transport failure. -/
  | failed (attempt : Http.Policy.Retry.Attempt Code)
  /-- A same-origin redirect of an originally signed request, or a region correction, was
  recognized but the caller supplied no signing parameters; or the signer refused the next
  request. The detail is the signer's structural text, which carries no credential, signature,
  or URL. -/
  | signingRefused (detail : String)

/-- The state after the adapter executes a step. A retry advances the target-local attempt
count. A followed redirect or region correction restarts it at one and carries the policy's
cumulative hop count, so the separate hop bound keeps counting while the new target gets its own
retry budget. A terminal step returns `none`: there is no next decision. -/
def State.advance {Code : Type} (state : State) : Step Code → Option State
  | .retry _ => some (state.afterRetry)
  | .follow next => some (state.afterRedirect next.followed)
  | .region next => some (state.afterRedirect next.followed)
  | .notFollowed _ => none
  | .final _ => none
  | .failed _ => none
  | .signingRefused _ => none

/-- Classify a redirect or region response through the driver's redirect decisions. -/
private def redirectStep {Code : Type} (input : StepInput Code) (status : Http.Status) :
    Step Code :=
  match decideRedirect input.limits input.state.hops input.operation input.request status
      input.destination input.signing with
  | .follow next => .follow next
  | .notFollowed reason => .notFollowed reason
  | .signingRefused detail => .signingRefused detail

/-- Decide the next action for one observation.

Ordering is deliberate. A recognized region correction is classified first, then a redirect
status, and only then an ordinary retryable failure. A redirect decision is terminal when it is
not followed, so a retry cannot bypass it. A transport failure has no response and goes directly
through the retry policy. A response that is neither a correction nor a redirect is either
retried (with its caller-decoded code) or returned as the final response. -/
def step {Code : Type} [BEq Code] (input : StepInput Code) (observed : Observation Code) :
    Step Code :=
  match observed with
  | .transportFailure code =>
    let attempt : Http.Policy.Retry.Attempt Code :=
      { attempt := input.state.attempt, code, transportFailure := true }
    match decideRetry input.retry input.operation attempt input.jitter with
    | .retry delayMs => .retry delayMs
    | .stop _ => .failed attempt
  | .response response code =>
    if isRegionCorrection response then
      match regionHint response with
      | some region =>
        if !input.operation.replayable then
          .notFollowed .notReplayable
        else
          match input.signing with
          | some signing =>
            match decideRegion input.limits input.state.hops input.operation signing
                input.request response input.destination region with
            | .follow next => .region next
            | .notFollowed reason => .notFollowed reason
            | .signingRefused detail => .signingRefused detail
          | none =>
            .signingRefused "a region correction requires explicit signing parameters"
      | none => redirectStep input response.status
    else if isRedirectStatus response.status then
      redirectStep input response.status
    else
      let attempt : Http.Policy.Retry.Attempt Code :=
        { attempt := input.state.attempt, code, transportFailure := false }
      match decideRetry input.retry input.operation attempt input.jitter with
      | .retry delayMs => .retry delayMs
      | .stop _ => .final response

end Blob.Driver
