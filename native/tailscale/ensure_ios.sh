#!/bin/bash
# Keeps ios/Frameworks/ConduitTailscale.xcframework current and writes
# ios/Frameworks/ConduitTailscale.xcconfig, which ios/Flutter/Debug.xcconfig
# and Release.xcconfig include to link it. Neither file is tracked.
#
# The Runner scheme runs this as a build pre-action, before Xcode reads the
# xcconfigs, so the same build links what it made; CI runs it as a step.
# A pre-action's output is not in the build log: see ConduitTailscale.log.
# Linking a library older than its sources, for want of Go, sets
# CONDUIT_TAILSCALE_STALE, which the Runner's build phase turns into a warning.
# Like Flutter's Generated.xcconfig, the file is the checkout's, not one
# build's: builds of one checkout that overlap share it, as they share build/.
#
# CONDUIT_SKIP_TAILSCALE=1, or no Go toolchain and no library built before
# that has every function the app calls, leaves the app without the inbuilt
# Tailscale.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
out_dir="$(cd "$here/../.." && pwd)/ios/Frameworks"
xcfw="$out_dir/ConduitTailscale.xcframework"
xcconfig="$out_dir/ConduitTailscale.xcconfig"
functions='start status logout stop free_string version check_route set_tailnet_only rebind'
mkdir -p "$out_dir"
exec > >(tee "$out_dir/ConduitTailscale.log") 2>&1

write_xcconfig() {
  local next="$xcconfig.$$"
  {
    echo '// Written by native/tailscale/ensure_ios.sh. Not tracked.'
    if [ "${2:-}" = stale ]; then echo 'CONDUIT_TAILSCALE_STALE = YES'; fi
    if [ "$1" = link ]; then
      local common='-lconduit_tailscale -framework Network -framework SystemConfiguration -lresolv' name
      for name in $functions; do common="$common -Wl,-u,_conduit_ts_$name"; done
      echo "CONDUIT_TAILSCALE_LDFLAGS[sdk=iphoneos*] = -L\"\$(PROJECT_DIR)/Frameworks/ConduitTailscale.xcframework/ios-arm64\" $common"
      echo "CONDUIT_TAILSCALE_LDFLAGS[sdk=iphonesimulator*] = -L\"\$(PROJECT_DIR)/Frameworks/ConduitTailscale.xcframework/ios-arm64-simulator\" $common"
    fi
  } > "$next"
  # Rewritten only when it changes, so Xcode sees no new settings.
  if cmp -s "$next" "$xcconfig"; then rm -f "$next"; else mv "$next" "$xcconfig"; fi
}

if [ "${CONDUIT_SKIP_TAILSCALE:-}" = 1 ]; then
  echo 'CONDUIT_SKIP_TAILSCALE=1: building without the inbuilt Tailscale.'
  write_xcconfig skip
  exit 0
fi

stale=1
if [ -d "$xcfw" ] && [ -z "$(find "$here" -maxdepth 1 \( -name '*.go' -o -name go.mod -o -name go.sum -o -name build.sh \) -newer "$xcfw" -print -quit)" ]; then
  stale=0
fi

if [ "$stale" = 1 ]; then
  # Xcode gives a pre-action a short PATH, without Homebrew's.
  go_bin="${GO:-}"
  if [ -z "$go_bin" ]; then
    for candidate in /opt/homebrew/bin/go /usr/local/go/bin/go /usr/local/bin/go "$(command -v go || true)"; do
      if [ -n "$candidate" ] && [ -x "$candidate" ]; then go_bin="$candidate"; break; fi
    done
  fi
  if [ -n "$go_bin" ] && [ -x "$go_bin" ]; then
    echo "Building ConduitTailscale.xcframework with $go_bin..."
    # Built aside and moved in whole, so a failed build leaves the last
    # good library, and a failure fails the build that ran this. Cut off
    # between the two moves, it puts the last good one back.
    staging="$(mktemp -d "$out_dir/.staging.XXXXXX")"
    trap '[ -d "$xcfw" ] || [ ! -d "$staging/last" ] || mv "$staging/last" "$xcfw"; rm -rf "$staging"' EXIT
    GO="$go_bin" bash "$here/build.sh" ios "$staging"
    if [ -d "$xcfw" ]; then mv "$xcfw" "$staging/last"; fi
    mv "$staging/ConduitTailscale.xcframework" "$xcfw"
  elif [ -d "$xcfw" ]; then
    # One it lacks would fail the link.
    for name in $functions; do
      if ! grep -q "conduit_ts_$name(" "$xcfw/ios-arm64/Headers/conduit_tailscale.h"; then
        echo "warning: Go toolchain not found, and the ConduitTailscale.xcframework built before lacks conduit_ts_$name; building without the inbuilt Tailscale."
        write_xcconfig skip
        exit 0
      fi
    done
    echo 'warning: Go toolchain not found; linking the ConduitTailscale.xcframework built before, older than its sources.'
    write_xcconfig link stale
    exit 0
  else
    echo 'Go toolchain not found; building without the inbuilt Tailscale.'
  fi
fi

if [ -d "$xcfw" ]; then write_xcconfig link; else write_xcconfig skip; fi
