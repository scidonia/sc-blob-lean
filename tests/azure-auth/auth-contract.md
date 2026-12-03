# Azure Shared Key and service-SAS contract

`Blob.Azure.Auth` is consumed from a downstream Lake package: every case imports the module root
and invokes one exported function. The inputs are fixed values; no case reads a clock, opens a
socket, or contacts Azure. `AuthContract.lean` prints one `PASS`/`FAIL` line per assertion and
exits nonzero on a mismatch. Its compile-time opacity probe also emits one labelled result for
each attempted downstream payload extraction; the focused gate below turns a reachable payload
into a nonzero exit.

The published strings are Microsoft's, reproduced exactly. Their `Authorization` and signature
text is reference only because Microsoft does not publish the signing key. Every signature case
uses the published Azurite emulator key `devstoreaccount1` as a local HMAC-SHA256 key and asserts
the base64 result of `Blob.Crypto` over the same string. That key is test material, never a live
credential, and is never printed.

The fixed date is epoch second `1435361952`, whose `Blob.Time.rfc1123` spelling is
`Fri, 26 Jun 2015 23:39:12 GMT`.

## Focused opacity gate

The downstream extraction probe is the gate for the three public route types. For each type it
elaborates an `example` that names no constructor and no field, applies an anonymous `cases` to
the value, and uses `assumption` to extract the payload at its wire type (`SecretKey` as
`ByteArray`, `Signature` as `String`, `SignedRequest` as `Http.Request`). Run it in strict mode
from the repository root:

```bash
nix develop path:$PWD -c bash -c 'cd tests/azure-auth && lake build Blob.Azure.Auth && AZURE_AUTH_OPACITY_STRICT=1 lake env lean AuthContract.lean'
```

`lake env lean AuthContract.lean` elaborates the contract module directly, so a changed
environment is never masked by an up-to-date `.olean`. Under `AZURE_AUTH_OPACITY_STRICT=1` a
reachable payload is a compile error and the command exits nonzero, naming each type whose payload
a downstream `cases` can extract. The ordinary `run.sh` build keeps the same diagnostic as a
warning so the runtime assertions still run. No key, signature, request value, or payload is
printed in either mode.

The probe's controls select one probe at a time. The expected rejection succeeds; a missing public
type and an unrelated compiler diagnostic are distinct setup failures with nonzero status, never
passes:

```bash
# expected rejection on the opaque stand-in: PASS, exit 0
nix develop path:$PWD -c bash -c 'cd tests/azure-auth && lake build Blob.Azure.Auth && AZURE_AUTH_OPACITY_CONTROL=opaque lake env lean AuthContract.lean'
# setup failure: the public type is missing, exit nonzero
nix develop path:$PWD -c bash -c 'cd tests/azure-auth && lake build Blob.Azure.Auth && AZURE_AUTH_OPACITY_CONTROL=missing-type lake env lean AuthContract.lean'
# setup failure: a compiler diagnostic that is not an opacity rejection, exit nonzero
nix develop path:$PWD -c bash -c 'cd tests/azure-auth && lake build Blob.Azure.Auth && AZURE_AUTH_OPACITY_CONTROL=unrelated-error lake env lean AuthContract.lean'
```

Only a non-inductive diagnostic (`is not an inductive type`) counts as a rejection. A private
constructor does not count: it still exposes its fields to the anonymous `cases`/`assumption`
extraction, so the probe must report a reachable payload rather than accept a privacy diagnostic.
A `SETUP` line is always an error, so a generic compile error cannot stand in for opacity.

## AZ1 — Published Shared Key string-to-sign

`sharedKeyStringToSign` over the Microsoft Get Blob request (blank positional `Date`, `x-ms-date`
generated from the fixed epoch, canonicalized `x-ms-date` and `x-ms-version`, resource path, and
sorted query lines) returns exactly the 144-byte published string.

## AZ2 — Shared Key signature

`signSharedKey` over the AZ1 input and the Azurite key returns a `SignedRequest` whose
`toHttpRequest` carries exactly `x-ms-date: Fri, 26 Jun 2015 23:39:12 GMT` and exactly
`Authorization: SharedKey myaccount:1u9lui2jDxj0+fpbHjQ5m5NnastJRSYM+PSmfi8TXx4=`; the whole
field binds the account name to the signature field. `reprStr` of the successful `SignedRequest`
omits that signature and the key.

## AZ3 — Published service-SAS string-to-sign

`serviceSasStringToSign` over `sv=2012-02-12` and the six published fields returns exactly
`r\n2009-02-09\n2009-02-10\n/myaccount/pictures\nYWJjZGVmZw==\n2012-02-12` (67 UTF-8 bytes, no
trailing newline).

## AZ4 — Service-SAS signature

`serviceSasSignature` over the AZ3 input and the Azurite key returns a `Signature` whose
`toBase64` is exactly `k3gmY4DHB1MIDV7twX0Qsuok4QAd9sVwASo2vGalUeA=`. `reprStr` of the successful
`Signature` omits that value.

## AZ5 — Duplicate canonicalized header

`sharedKeyStringToSign` refuses a request carrying two distinct `x-ms-meta-name` values with
exactly `duplicate signed header`. For each value marker, the same `String.contains` detector first
finds that marker in a positive-control string, then confirms the marker is absent from the error;
a further control shows the request carries both values.

## AZ6 — Duplicate signed standard header

`sharedKeyStringToSign` refuses a request carrying two distinct `Content-Type` values with
exactly `duplicate signed header`. The same detector first finds each value marker in a
positive-control string and then confirms it is absent from the error; the fixture control also
shows both values are present.

## AZ7 — Modern zero-length PUT

With an empty body and `x-ms-version: 2015-02-21`, `sharedKeyStringToSign` returns the exact
130-byte string whose `Content-Length` field is blank, and `signSharedKey` produces the Azurite-key
signature `xGXG0xDZ4LffNUrgvdRqISw8BZe4MJz8EbGZmcCE038=`.

## AZ8 — Legacy zero-length PUT

With an empty body and `x-ms-version: 2014-02-14`, `sharedKeyStringToSign` returns the exact
131-byte string whose `Content-Length` field is `0`, and `signSharedKey` produces the Azurite-key
signature `7JJ/LiI9u1vDLsJ4UgrHjPFQ7IpXmK7/BpVNtb+MoFA=`.

## AZ9 — Credential and diagnostic secrecy

`reprStr` of `SecretKey`, `Credentials`, `SharedKeyInput`, `ServiceSasInput`, a successful
`Signature`, and a successful `SignedRequest` omits the key and signature values. A duplicate
signed header request's error contains neither the key, the known Shared Key signature, the known
service-SAS signature, nor either duplicate value. Positive controls prove the key, both known
signatures, and the detector markers are detectable in the same run. For each duplicate value, the
same `String.contains` detector first finds the marker in a positive-control string and then
confirms the error omits it. Because `SecretKey`, `Signature`, and `SignedRequest` are public route
types, a compile-time probe also attempts an anonymous downstream `cases` extraction of each
payload at its wire type; the probe reports a labelled failure while the payload is reachable and
is rejected by the compiler once the type is opaque. Under `AZURE_AUTH_OPACITY_STRICT=1` that
labelled failure is a compile error, so the focused gate exits nonzero.

## AZ10 — Encoded resource path and sorted query

The AZ1 request with an encoded path `/my%63ontainer` and `Http.Query.params` supplied
in the order `timeout`, `restype`, `comp` returns the exact AZ1 positional and header lines with
the resource `/myaccount/my%63ontainer` and the sorted query lines `comp:metadata`,
`restype:container`, and `timeout:20`. The URI-derived path stays encoded exactly as in the
request URI; query names and values are canonicalized separately. No raw query parser or live URL
service is used.

## AZ11 — Unsupported service-SAS version is refused

The AZ3 published input with only its `signedVersion` changed to `2013-08-15` is not a supported
form. `serviceSasStringToSign` and `serviceSasSignature` each return exactly the error text
`unsupported service SAS version`; the error carries neither the supplied version nor any other
input value. The `2012-02-12` form remains the only supported version, so AZ3 and AZ4 keep their
published inputs.

## AZ12 — Case-folded repeated query names

`sharedKeyStringToSign` over the AZ1 request with parsed query pairs `Comp=z`, `comp=a`,
`RESTYPE=container`, and `TIMEOUT=20` lowercases each query name, groups the two `comp` values
after case folding, sorts the group's values to `a,z`, comma-joins them, and orders the
canonicalized names. The full string is the AZ1 string with its query lines replaced by
`comp:a,z`, `restype:container`, and `timeout:20`.

## AZ13 — Source-backed body length and conflict

For a source-backed PUT with `bodySource.length = some 5` and an empty in-memory body, a local
`BodySource` counts every `openReader` call. A positive control opens the reader and observes the
same counter reach one; the counter is reset, then `sharedKeyStringToSign` uses `5` as the
Content-Length field, returns the full AZ7 string with `5` in that field, and leaves the counter at
zero. With `length = none` it returns exactly `source-backed request length is unknown`. With a
nonempty in-memory body alongside the source it returns exactly the request's own
`Request.bodyConflict?` text, which is
`the request carries both whole-body bytes and a body source`. Neither error echoes input.

## AZ14 — Raw query text is refused

A request whose query is `Http.Query.raw` text cannot be canonicalized without changing its bytes.
Both `sharedKeyStringToSign` and `signSharedKey` return exactly
`a signed request must carry constructing query parameters; raw query text cannot be canonicalized without changing its bytes`;
the raw text is not parsed, re-encoded, or echoed.

## AZ15 — Canonicalized header LWS collapse and quoted whitespace

`sharedKeyStringToSign` over the AZ1 request carrying one `x-ms-meta-lws` value
`left \t \t right; note="inside \t  quoted"` returns exactly the AZ1 positional and header lines
with the additional line `x-ms-meta-lws:left right; note="inside \t  quoted"`. In those literals
`\t` denotes an actual tab. Every linear-whitespace run outside a quoted string becomes one
ASCII space; whitespace inside the quoted text is preserved byte for byte. The assertion
compares the full string-to-sign, and its failure label names no value.

Microsoft's normative linear-whitespace rule includes CRLF, space, and tab. This boundary contract
pins only the representable SP/HT subset: the in-memory `Http.Request` carries header values built
through `Http.Header.of?`, which refuses CR and LF as field content, so CR/LF cannot occur in a
header value here. Collapse therefore covers runs of space and tab outside a quoted string, while
whitespace inside the quoted text is preserved byte for byte.
