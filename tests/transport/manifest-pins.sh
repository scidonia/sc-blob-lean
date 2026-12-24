#!/usr/bin/env bash
# Run the materialized-manifest pin contract: parse every repository lake-manifest.json as structured
# JSON, bind each package object by name to its url, rev, and inputRev fields, and assert the
# transport stack pins, the leanin / «leanin-core» co-presence, the required package presence,
# and the absence of old pins.
#
# Run this from the repository dev shell:
#   nix develop path:$PWD -c tests/transport/manifest-pins.sh
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$repo_root"

lean --run tests/transport/ManifestPins.lean
