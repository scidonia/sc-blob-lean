import Blob.S3.Error

/-
Scenario: an S3 error code maps to the class a caller acts on.

Actor: an S3 response consumer calling the public `Blob.S3.Error` API.
Boundary: `Blob.S3.Error.classOfCode`, applied to one emitted code string.

Given every code the table names, when the consumer classifies it, then the result is the
contracted class; and a code outside the table, including a different spelling of a known code,
is `other` rather than a guessed class.

Why: a retry or credential decision made from a misclassified code is worse than an unclassified
one, so the table is exact and unknown codes stay unknown.
-/

open Blob.S3.Error

private def table : Array (String × ResponseClass) := #[
  ("NoSuchKey", .notFound),
  ("NoSuchBucket", .notFound),
  ("NoSuchUpload", .notFound),
  ("NotFound", .notFound),
  ("AccessDenied", .accessDenied),
  ("InvalidAccessKeyId", .accessDenied),
  ("SignatureDoesNotMatch", .accessDenied),
  ("ExpiredToken", .accessDenied),
  ("TokenRefreshRequired", .accessDenied),
  ("AllAccessDisabled", .accessDenied),
  ("SlowDown", .throttled),
  ("RequestLimitExceeded", .throttled),
  ("RequestThrottled", .throttled),
  ("InternalError", .retryable),
  ("ServiceUnavailable", .retryable),
  ("RequestTimeout", .retryable),
  ("InvalidArgument", .invalidRequest),
  ("InvalidRequest", .invalidRequest),
  ("InvalidBucketName", .invalidRequest),
  ("KeyTooLong", .invalidRequest),
  ("EntityTooLarge", .invalidRequest),
  ("MalformedXML", .invalidRequest),
  ("IncompleteBody", .invalidRequest),
  ("InvalidPart", .invalidRequest),
  ("InvalidPartOrder", .invalidRequest),
  ("InvalidRange", .invalidRequest),
  ("PreconditionFailed", .conflict),
  ("ConditionalRequestConflict", .conflict),
  ("BucketAlreadyExists", .conflict),
  ("BucketAlreadyOwnedByYou", .conflict),
  ("OperationAborted", .conflict)
]

def main : IO Unit := do
  let known := table.all fun entry => classOfCode entry.1 == entry.2
  let unknown := classOfCode "SomethingNew" == .other
  let wrongCase := classOfCode "nosuchkey" == .other
  if known && unknown && wrongCase then
    IO.println "PASS S3E2: every tabled code maps exactly and an unknown code is other"
  else
    let mismatches := table.filterMap fun entry =>
      if classOfCode entry.1 == entry.2 then
        none
      else
        some s!"{entry.1}: expected {repr entry.2}, got {repr (classOfCode entry.1)}"
    IO.eprintln
      s!"FAIL S3E2: known={known}, unknown={unknown}, wrongCase={wrongCase}; mismatches: {repr mismatches}"
    IO.Process.exit 1
