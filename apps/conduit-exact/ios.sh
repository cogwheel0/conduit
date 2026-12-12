#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
unset EXACT_IDENTITY EXACT_PROFILE EXACT_MAC_PROFILE
export DEVELOPMENT_TEAM=X2662V5DT2
bun prepare.ts
# The simulator runs Dart from kernel_blob.bin, absent from Release assets.
mode=Debug
flags=(--no-release --no-profile)
for arg in "$@"; do
  if [[ $arg == --device ]]; then
    mode=Release
    flags=(--no-debug --no-profile)
  fi
done
# Exact signs the selected slices as it embeds them in the app.
(cd engine && flutter pub get && flutter build ios-framework --no-codesign "${flags[@]}" --output="$PWD/build/exact")
for framework in engine/build/exact/"$mode"/*.xcframework; do
  rsync -a --delete "$framework/" "ios/modules/$(basename "$framework")/"
done
bun exact.mjs ios "$@"
