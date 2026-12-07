#!/usr/bin/env bash
# Compile the private listing peer, then build and run the public listing contract, the
# decode-error propagation check, and the bucket capability table. Each executable prints one
# PASS or FAIL line per case and exits nonzero on a mismatch.
#
# Run this from the repository root in the dev shell:
#   nix develop path:$PWD -c tests/s3-list/run.sh
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
mkdir -p "$repo_root/.lake/build"
artifacts=$(mktemp -d "$repo_root/.lake/build/blob-s3-list-check.XXXXXX")
trap 'rm -rf "$artifacts"' EXIT

cc -O2 -std=c11 -Wall -Wextra \
  -o "$artifacts/blob-s3-list-peer" "$repo_root/tests/s3-list/peer.c"

cd "$repo_root/tests/s3-list"
lake build blob-s3-list-check
lake exe blob-s3-list-check "$artifacts/blob-s3-list-peer"

lake build blob-s3-list-decode-errors
lake exe blob-s3-list-decode-errors "$artifacts/blob-s3-list-peer"

# The existing XML reader checks for the same two refusals. The focused case above proves the
# public one-page operation preserves the decoder's typed result; these confirm the decoder
# itself still refuses those bodies with its own parser category.
cd "$repo_root"
lake build Blob

# The bucket capability table reads the provider descriptors directly: every descriptor
# advertises ListBuckets and CreateBucket, and the operation gate accepts both.
lake env lean --run tests/s3-list/BucketCapabilityTable.lean

lake env lean --run tests/xml/S3MalformedDocument.lean
lake env lean --run tests/xml/S3TruncatedListWithoutToken.lean
