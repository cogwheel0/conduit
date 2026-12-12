#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
unset EXACT_IDENTITY EXACT_PROFILE EXACT_MAC_PROFILE
export DEVELOPMENT_TEAM=X2662V5DT2
bun prepare.ts
out="$PWD/sidecar"
(cd ../daemon && dart build cli -t bin/conduitd.dart -o "$out")
bun exact.mjs mac --bundle "$@"
