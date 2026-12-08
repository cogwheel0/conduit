#!/bin/bash
# Builds libconduit_tailscale (embedded userspace tsnet) from source.
#
# Usage:
#   native/tailscale/build.sh macos   [out-dir]
#   native/tailscale/build.sh android [jniLibs-dir]
#   native/tailscale/build.sh ios     [out-xcframework-dir]
#
# Omit logtail telemetry uploads and unused daemon subsystems to keep Conduit
# private and reduce mobile binary size.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo_root="$(cd "$here/../.." && pwd)"
target="${1:-macos}"
out_arg="${2:-}"

GO_BIN="${GO:-$(command -v go || true)}"
if [ -z "$GO_BIN" ]; then
  echo "error: go toolchain not found on PATH (set GO=...)" >&2
  exit 1
fi

# Strip logtail telemetry and subsystems Conduit never uses.
TS_BUILD_TAGS="ts_omit_logtail,ts_omit_ssh,ts_omit_serve,ts_omit_webclient,ts_omit_taildrop,ts_omit_drive,ts_omit_capture,ts_omit_acme,ts_omit_aws,ts_omit_kube,ts_omit_bird,ts_omit_tap,ts_omit_wakeonlan,ts_omit_dbus,ts_omit_syspolicy,ts_omit_tpm,ts_omit_completion,ts_omit_debugportmapper,ts_omit_desktop_sessions,ts_omit_doctor,ts_omit_hardwareattestation,ts_omit_osrouter,ts_omit_portlist,ts_omit_posture,ts_omit_relayserver,ts_omit_sdnotify,ts_omit_synology,ts_omit_systray,ts_omit_tailnetlock"
LDFLAGS="-s -w"

cd "$here"

case "$target" in
  macos)
    out_dir="${out_arg:-$repo_root/apps/daemon/build/tailscale}"
    mkdir -p "$out_dir"
    arch="${GOARCH:-$(uname -m | sed 's/x86_64/amd64/')}"
    CGO_ENABLED=1 GOOS=darwin GOARCH="$arch" \
      CGO_CFLAGS="-mmacosx-version-min=14.0" \
      CGO_LDFLAGS="-mmacosx-version-min=14.0" \
      "$GO_BIN" build -trimpath -tags "$TS_BUILD_TAGS" -ldflags "$LDFLAGS" \
      -buildmode=c-shared -o "$out_dir/libconduit_tailscale.dylib" .
    if command -v install_name_tool >/dev/null 2>&1; then
      install_name_tool -id "@rpath/libconduit_tailscale.dylib" "$out_dir/libconduit_tailscale.dylib"
    fi
    echo "Built $out_dir/libconduit_tailscale.dylib"
    ;;

  android)
    # Where Gradle's own build puts them (android/build.gradle.kts moves the
    # app's build directory to build/app): a second copy in src/main/jniLibs
    # would make packaging fail on duplicate libraries.
    out_dir="${out_arg:-$repo_root/build/app/tailscale/jniLibs}"
    ndk_root="${ANDROID_NDK_HOME:-${ANDROID_NDK_ROOT:-}}"
    if [ -z "$ndk_root" ] && [ -d "${ANDROID_HOME:-$HOME/Library/Android/sdk}/ndk" ]; then
      ndk_root="$(ls -d "${ANDROID_HOME:-$HOME/Library/Android/sdk}/ndk"/* 2>/dev/null | sort -V | tail -n 1)"
    fi
    if [ -z "$ndk_root" ] || [ ! -d "$ndk_root" ]; then
      echo "error: Android NDK not found (set ANDROID_NDK_HOME)" >&2
      exit 1
    fi
    host_tag="$(uname -s | tr '[:upper:]' '[:lower:]')-$(uname -m)"
    toolchain="$ndk_root/toolchains/llvm/prebuilt/$host_tag/bin"
    if [ ! -d "$toolchain" ]; then
      toolchain="$ndk_root/toolchains/llvm/prebuilt/darwin-x86_64/bin"
    fi
    api_level="${ANDROID_MIN_SDK:-24}"

    build_android_abi() {
      local abi="$1" goarch="$2" cc="$3" goarm="${4:-}"
      mkdir -p "$out_dir/$abi"
      echo "Building Android $abi ($goarch)..."
      CGO_ENABLED=1 GOOS=android GOARCH="$goarch" GOARM="$goarm" \
        CC="$toolchain/$cc" \
        "$GO_BIN" build -trimpath -tags "$TS_BUILD_TAGS" -ldflags "$LDFLAGS" \
        -buildmode=c-shared -o "$out_dir/$abi/libconduit_tailscale.so" .
    }

    build_android_abi "arm64-v8a" "arm64" "aarch64-linux-android${api_level}-clang" ""
    build_android_abi "armeabi-v7a" "arm" "armv7a-linux-androideabi${api_level}-clang" "7"
    echo "Built Android jniLibs in $out_dir"
    ;;

  ios)
    out_dir="${out_arg:-$repo_root/ios/Frameworks}"
    tmp_dir="$(mktemp -d)"
    trap 'rm -rf "$tmp_dir"' EXIT

    ios_sdk="$(xcrun --sdk iphoneos --show-sdk-path)"
    sim_sdk="$(xcrun --sdk iphonesimulator --show-sdk-path)"
    ios_cc="$(xcrun --sdk iphoneos --find clang)"
    sim_cc="$(xcrun --sdk iphonesimulator --find clang)"

    mkdir -p "$tmp_dir/device" "$tmp_dir/sim" "$tmp_dir/headers"

    echo "Building iOS device (arm64)..."
    CGO_ENABLED=1 GOOS=ios GOARCH=arm64 \
      CC="$ios_cc" \
      CGO_CFLAGS="-isysroot $ios_sdk -miphoneos-version-min=16.0 -arch arm64" \
      CGO_LDFLAGS="-isysroot $ios_sdk -miphoneos-version-min=16.0 -arch arm64" \
      "$GO_BIN" build -trimpath -tags "$TS_BUILD_TAGS" -ldflags "$LDFLAGS" \
      -buildmode=c-archive -o "$tmp_dir/device/libconduit_tailscale.a" .

    echo "Building iOS simulator (arm64)..."
    CGO_ENABLED=1 GOOS=ios GOARCH=arm64 \
      CC="$sim_cc" \
      CGO_CFLAGS="-isysroot $sim_sdk -mios-simulator-version-min=16.0 -arch arm64" \
      CGO_LDFLAGS="-isysroot $sim_sdk -mios-simulator-version-min=16.0 -arch arm64" \
      "$GO_BIN" build -trimpath -tags "$TS_BUILD_TAGS" -ldflags "$LDFLAGS" \
      -buildmode=c-archive -o "$tmp_dir/sim/libconduit_tailscale.a" .

    cp "$tmp_dir/device/libconduit_tailscale.h" "$tmp_dir/headers/conduit_tailscale.h"
    cat > "$tmp_dir/headers/module.modulemap" <<'EOF'
module ConduitTailscale {
    header "conduit_tailscale.h"
    export *
}
EOF

    mkdir -p "$out_dir"
    rm -rf "$out_dir/ConduitTailscale.xcframework"
    xcodebuild -create-xcframework \
      -library "$tmp_dir/device/libconduit_tailscale.a" -headers "$tmp_dir/headers" \
      -library "$tmp_dir/sim/libconduit_tailscale.a" -headers "$tmp_dir/headers" \
      -output "$out_dir/ConduitTailscale.xcframework"
    echo "Built $out_dir/ConduitTailscale.xcframework"
    ;;

  *)
    echo "Usage: $0 [macos|android|ios] [out-dir]" >&2
    exit 1
    ;;
esac
