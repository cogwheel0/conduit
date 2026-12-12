#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
variant=${CONDUIT_PUSH_VARIANT:-foss}
case "$variant" in
  play|foss) ;;
  *) echo 'CONDUIT_PUSH_VARIANT must be play or foss' >&2; exit 2 ;;
esac
export ORG_GRADLE_PROJECT_conduitPushVariant="$variant"
bun prepare.ts
(cd engine && flutter pub get && flutter build aar --no-debug --no-profile --target-platform android-arm64)
export CONDUIT_ENGINE_REPO="$PWD/engine/build/host/outputs/repo"
export GRADLE_USER_HOME="$PWD/.exact/gradle"
mkdir -p "$GRADLE_USER_HOME/init.d"
cp android.gradle "$GRADLE_USER_HOME/init.d/conduit.gradle"
bun exact.mjs android "$@"
apk=target/android/app/outputs/apk/release/app-release.apk
if [[ -f "$apk" ]]; then
  cp "$apk" "target/android/conduit-exact-$variant.apk"
fi
