#!/bin/sh
# The Runner's "Check Native Screens" build phase: refuses an iOS build whose
# Dart and Xcode sides disagree about native screens.
#
# The Dart side is --dart-define=CONDUIT_NATIVE_SCREENS=true, which Flutter
# hands Xcode in DART_DEFINES (comma-separated, each define base64). The Xcode
# side is the CONDUIT_NATIVE_SCREENS build setting: YES in Debug.xcconfig,
# and in a release or profile build only with
# XCODE_XCCONFIG_FILE=ios/Flutter/NativeScreens.xcconfig.
#
# A debug build always has the Xcode side and takes the define or not, so
# a plain `flutter run` passes. Elsewhere the two go together: an Xcode
# archive made after a `flutter build` with the define would otherwise carry
# the Dart side without the Swift one.

defined=no
remaining="${DART_DEFINES:-}"
while [ -n "$remaining" ]; do
  case "$remaining" in
    *,*) entry="${remaining%%,*}"; remaining="${remaining#*,}" ;;
    *) entry="$remaining"; remaining="" ;;
  esac
  # A define given twice has its last value, as the Dart compiler takes it.
  case "$(printf '%s' "$entry" | base64 --decode 2>/dev/null)" in
    CONDUIT_NATIVE_SCREENS=true) defined=yes ;;
    CONDUIT_NATIVE_SCREENS=*) defined=no ;;
  esac
done

if [ "$defined" = yes ] && [ "${CONDUIT_NATIVE_SCREENS:-NO}" != YES ]; then
  echo "error: --dart-define=CONDUIT_NATIVE_SCREENS=true without the Xcode side: build with XCODE_XCCONFIG_FILE=\"\$PWD/ios/Flutter/NativeScreens.xcconfig\", or without the define (a stale ios/Flutter/Generated.xcconfig from an earlier flutter build counts: run flutter build again)."
  exit 1
fi

case "${CONFIGURATION:-}" in
  Debug*) exit 0 ;;
esac

if [ "$defined" = no ] && [ "${CONDUIT_NATIVE_SCREENS:-NO}" = YES ]; then
  echo "error: ios/Flutter/NativeScreens.xcconfig without --dart-define=CONDUIT_NATIVE_SCREENS=true: pass both, or neither."
  exit 1
fi
exit 0
