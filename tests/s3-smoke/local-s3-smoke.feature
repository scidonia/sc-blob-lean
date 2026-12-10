Feature: Manual local S3-compatible smoke

  A developer runs the local S3 smoke from the repository root. The run builds the smoke
  executable, starts a fresh RustFS 1.0.1 server on a loopback port with a temporary volume and
  explicit non-production credentials, and drives the S3 operations against it. The server and
  the smoke executable read the same host system clock. Every terminal status record is keyed to
  one S3 operation and carries the values that operation observed, so a failure names both the
  operation and the value that differed. No cloud endpoint, ambient AWS credential, or CI job is
  involved.

  Background:
    Given the developer invokes the smoke from the repository root

  Scenario: A complete run against a fresh loopback server reports every operation
    Given a fresh RustFS 1.0.1 server listens on 127.0.0.1 with a temporary volume, the region "us-east-1", access key "smoke-test-access-key", secret key "smoke-test-secret-key", and its console and observability endpoint disabled
    And the bucket "blob-s3-smoke" does not exist yet
    And the object "smoke/object.txt" is put with the 28 bytes of UTF-8 "the local smoke object body\n" and content type "text/plain"
    And the listing uses the prefix "smoke/"
    And the multipart upload targets "smoke/multipart.txt" with content type "text/plain", part 1 is 80 repetitions of 65,536 ASCII "A" bytes followed by the 7 bytes "part1\n\n" (5,242,887 bytes), and part 2 is the 14 bytes "part-two-tail\n"
    And the presigned GET reads "smoke/multipart.txt" at the shared host instant with a 3,600-second lifetime
    And the presigned PUT writes the 26 bytes of UTF-8 "the presigned upload body\n" to "smoke/presigned.txt" with content type "text/plain"
    And the expired presigned GET is signed at "2000-01-01T00:00:00Z" (epoch 946,684,800) with a 60-second lifetime
    When the developer runs `nix develop path:$PWD -c tests/s3-smoke/run.sh`
    Then the command exits 0
    And the report contains one terminal record per S3 call, in the order below, and every record is `PASS`
      | operation             | observed fields                                              |
      | bucket.create         | bucket=blob-s3-smoke                                         |
      | bucket.list           | bucket=blob-s3-smoke                                         |
      | object.put            | key=smoke/object.txt bytes=28 content-type=text/plain        |
      | object.get            | key=smoke/object.txt bytes=28 content-type=text/plain        |
      | object.head           | key=smoke/object.txt bytes=28 content-type=text/plain        |
      | list.find             | prefix=smoke/ key=smoke/object.txt bytes=28                  |
      | object.delete         | key=smoke/object.txt                                         |
      | list.absent           | prefix=smoke/ key=smoke/object.txt                           |
      | multipart.create      | key=smoke/multipart.txt                                      |
      | multipart.upload      | key=smoke/multipart.txt part=1 bytes=5242887                 |
      | multipart.upload      | key=smoke/multipart.txt part=2 bytes=14                      |
      | multipart.complete    | key=smoke/multipart.txt bytes=5242901 content-type=text/plain |
      | multipart.get         | key=smoke/multipart.txt bytes=5242901 content-type=text/plain |
      | presigned.get         | key=smoke/multipart.txt bytes=5242901 content-type=text/plain |
      | presigned.expired_get | status=403 code=AccessDenied message=Request has expired     |
      | presigned.put         | key=smoke/presigned.txt bytes=26 content-type=text/plain     |
    And the `object.get` response body is exactly the 28 bytes that `object.put` sent for "smoke/object.txt", and both records name the same key and the same "text/plain" content type
    And the body of "smoke/multipart.txt" after `multipart.complete`, the authenticated `multipart.get` response body, and the `presigned.get` response body each equal, byte for byte, part 1 followed by part 2 (5,242,901 bytes) for that key with content type "text/plain"
    And the body read back after the `presigned.put` is exactly the 26-byte "the presigned upload body\n" input, for "smoke/presigned.txt" with content type "text/plain"
    And the `list.find` response names "smoke/object.txt" with its 28-byte size under the prefix "smoke/", and the later `list.absent` response names the same key under the same prefix as absent
    And the `bucket.list` response names "blob-s3-smoke" among the buckets the service returned
    And the `presigned.expired_get` response is HTTP 403 with S3 code `AccessDenied` and a message that, trimmed of surrounding whitespace and compared without case, equals "Request has expired"
    And no terminal record begins with `FAIL` or `SKIP`, and no terminal record reports an operation outside the table and the one `conditional.write` record below
    And the report contains exactly one `conditional.write` terminal record, in one of these accepted forms, and the run parses that record into the named fields
      | accepted `conditional.write` result |
      | result=supported createOnly=success duplicate=conflict matches=success stale=conflict |
      | result=provider-refusal step=createOnly class=other code=NotImplemented |
      | result=provider-refusal step=duplicate class=other code=NotImplemented |
      | result=provider-refusal step=matches class=other code=NotImplemented |
      | result=provider-refusal step=stale class=other code=NotImplemented |
    And a `result=supported` record is accepted only when the conditional-write sequence ran on one fresh key with distinct bodies: `createOnly` succeeded and returned a token, a second `createOnly` on the same key was rejected as a conflict, a `.matches` write carrying the returned token succeeded and returned a different token, and a write carrying the now-stale first token was rejected as a conflict, so the second token is demonstrably newer than the first
    And a `result=provider-refusal` record is accepted only when the first refused conditional call produced a decoded `.service` response whose class is `.other` and whose code is exactly `NotImplemented`; its `step` field names that call, and the record reports a provider limitation rather than a client failure
    And a lone successful conditional PUT, a refusal with any other class or code, and a `conditional.write` record in any other form are each a failure, not one of the accepted results
    And the report contains the object key "smoke/object.txt", so the value parsing runs on a non-empty report
    And each forbidden-output check below first matches its control text using the same check, and that check then finds no such material in the report
      | forbidden output            | control text                                                                 |
      | the access key              | smoke-test-access-key                                                        |
      | the secret key              | smoke-test-secret-key                                                        |
      | a signed request parameter  | X-Amz-Expires=3600                                                           |
      | a signature parameter       | Signature=0000000000000000000000000000000000000000000000000000000000000000 |
      | a presigned URL             | http://control.invalid/smoke/multipart.txt?X-Amz-Signature=0000000000000000 |
    And the presigned-URL check recognizes an absolute URL whose query carries `X-Amz-Signature`, so an unrelated documentation or mirror URL is not reported as a leak
    And the control texts are kept apart from the report and never appear in it

  Scenario: A client secret the server does not hold fails the bucket check and skips its dependents
    Given a fresh RustFS 1.0.1 server listens on 127.0.0.1 with a temporary volume, the region "us-east-1", access key "smoke-test-access-key", and secret key "smoke-test-secret-key"
    And the smoke executable's secret key is changed to a value the server does not hold, while the server's secret key and every other setting stay unchanged
    When the developer runs `S3_SMOKE_TEST_BAD_CREDENTIALS=1 nix develop path:$PWD -c tests/s3-smoke/run.sh`
    Then the command exits nonzero
    And the first terminal record begins `FAIL bucket.create` and names the service error code `SignatureDoesNotMatch`
    And the report contains exactly one terminal record that begins with `FAIL`
    And the report then contains one `SKIP` terminal record for each operation below, in the order below, whose reason names the failed `bucket.create` check
      | operation             |
      | bucket.list           |
      | object.put            |
      | object.get            |
      | object.head           |
      | list.find             |
      | object.delete         |
      | list.absent           |
      | multipart.create      |
      | multipart.upload      |
      | multipart.complete    |
      | multipart.get         |
      | presigned.get         |
      | presigned.expired_get |
      | presigned.put         |
    And the report contains exactly one additional `SKIP conditional.write` terminal record, whose reason is exactly `reason=blocked by FAIL bucket.create`, so the conditional check is reported as blocked by the failed bucket instead of as a provider result
    And no terminal record reports an operation outside the `FAIL bucket.create` record, the `SKIP` records above, and the `SKIP conditional.write` record
    And each forbidden-output check below first matches its control text using the same check, and that check then finds no such material in the report
      | forbidden output            | control text                                                                 |
      | the access key              | smoke-test-access-key                                                        |
      | the secret key              | smoke-test-secret-key                                                        |
      | a signed request parameter  | X-Amz-Expires=3600                                                           |
      | a signature parameter       | Signature=0000000000000000000000000000000000000000000000000000000000000000 |
      | a presigned URL             | http://control.invalid/smoke/multipart.txt?X-Amz-Signature=0000000000000000 |
    And the presigned-URL check recognizes an absolute URL whose query carries `X-Amz-Signature`, so an unrelated documentation or mirror URL is not reported as a leak
    And the control texts are kept apart from the report and never appear in it
