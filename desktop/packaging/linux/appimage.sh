#!/bin/bash
# Builds Conduit Desktop's AppImage from the tree package.sh stages
# ($out/stage): an AppDir with the app, its daemon and their library
# dependencies, packed with appimagetool. The .deb and the .rpm this
# complements; where they need a package manager, this runs anywhere.
#
#   desktop/packaging/linux/appimage.sh [--version V] [--out DIR] [--stage DIR]
#
# --version: X.Y.Z (default 0.0.0), checked as the Mac's (macos/lib.sh).
# --out: the packages' folder (default desktop/target/linux/Conduit-<version>,
#   as package.sh); an earlier AppDir or image in it is moved aside, never
#   deleted.
# --stage: the staged tree to pack (default <out>/stage, as package.sh leaves
#   it). Run package.sh first (it builds the app, conduitd and the notices);
#   this script packs what it staged and builds nothing itself.
#
# Layout: usr/bin/conduit-desktop with conduitd at usr/bin/conduitd/, where
# the app finds its daemon (paths::packaged_daemon_for) and its model logo
# catalog and notices beside them; linuxdeploy deploys the linked libraries
# into usr/lib and sets the rpaths ($ORIGIN/../lib), so the extracted or
# mounted image runs with no wrapper and no LD_LIBRARY_PATH.
#
# The image carries the binaries' libraries as linuxdeploy finds them, plus
# the ones the renderer dlopens at run time (Vulkan, the EGL/GL fallbacks,
# the Wayland clients), taken from the build machine when present. It runs on
# any distribution with a C library at least as new as the build machine's,
# like the .deb built on the oldest supported Ubuntu. The base system
# (glibc, the loader) is not bundled, as no AppImage bundles it.
#
# Needs Linux x86_64 and the build machine's libraries; the pinned tools it
# downloads (linuxdeploy, appimagetool) land in desktop/target/appimage/<version>
# and are checked against tools.env, like nfpm in package.sh.
set -euo pipefail
umask 022
here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=../macos/lib.sh
. "$here/../macos/lib.sh"
# shellcheck source=tools.env
. "$here/tools.env"

version=0.0.0
out=""
stage=""
while [ $# -gt 0 ]; do
  case "$1" in
    --version) version="$2"; shift ;;
    --out) out="$2"; shift ;;
    --stage) stage="$2"; shift ;;
    -h | --help) awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; exit 0 ;;
    *) die "unknown argument: $1 (see --help)" ;;
  esac
  shift
done

[ "$(uname -s)-$(uname -m)" = Linux-x86_64 ] || die "the Linux AppImage is built on Linux x86_64"
check_version "$version"
out="${out:-$DESKTOP_DIR/target/linux/Conduit-$version}"
case "$out" in /*) ;; *) out="$PWD/$out" ;; esac
stage="${stage:-$out/stage}"
case "$stage" in /*) ;; *) stage="$PWD/$stage" ;; esac

app_src="$stage/usr/lib/conduit"
[ -x "$app_src/conduit-desktop" ] || die "no staged $app_src/conduit-desktop: run package.sh first (or pass --stage)"
[ -x "$app_src/conduitd/bin/conduitd" ] || die "no staged $app_src/conduitd/bin/conduitd: run package.sh first (or pass --stage)"
[ -f "$app_src/THIRD_PARTY_NOTICES.md" ] || die "no staged THIRD_PARTY_NOTICES.md in $app_src: run package.sh first (or pass --stage)"
[ -d "$app_src/conduitd/model_logos" ] || die "no staged $app_src/conduitd/model_logos: run package.sh first (or pass --stage)"

# A pinned tool, downloaded once and checked against tools.env; an
# environment variable of the same name uses that instead.
tool() { # tool VERSION URL SHA256 NAME OVERRIDE
  local ver="$1" url="$2" sum="$3" name="$4" override="$5"
  if [ -n "$override" ]; then printf '%s\n' "$override"; return 0; fi
  local root="$DESKTOP_DIR/target/appimage/$ver"
  local file="$root/$(basename "$url")"
  if [ ! -f "$file" ]; then
    mkdir -p "$root"
    log "downloading $name $ver"
    curl -fsSL --retry 3 -o "$file.part" "$url"
    mv "$file.part" "$file"
  fi
  local actual
  actual="$(sha256sum "$file" | awk '{print $1}')"
  if [ "$actual" != "$sum" ]; then
    move_aside "$file"
    die "$name archive checksum $actual does not match tools.env ($sum)"
  fi
  chmod 0755 "$file"
  printf '%s\n' "$file"
}

linuxdeploy="$(tool "$LINUXDEPLOY_VERSION" "$LINUXDEPLOY_URL" "$LINUXDEPLOY_SHA256" linuxdeploy "${LINUXDEPLOY:-}")"
appimagetool="$(tool "$APPIMAGETOOL_VERSION" "$APPIMAGETOOL_URL" "$APPIMAGETOOL_SHA256" appimagetool "${APPIMAGETOOL:-}")"

# The AppDir, laid out so the app's own lookup rules work inside it:
# conduitd (and its library folder and model logos) beside the app.
apkdir="$out/AppDir"
move_aside "$apkdir"
mkdir -p "$apkdir/usr/bin" \
  "$apkdir/usr/share/applications" "$apkdir/usr/share/icons/hicolor"
cp "$app_src/conduit-desktop" "$apkdir/usr/bin/conduit-desktop"
cp -a "$app_src/conduitd" "$apkdir/usr/bin/conduitd"
cp "$app_src/THIRD_PARTY_NOTICES.md" "$apkdir/usr/bin/THIRD_PARTY_NOTICES.md"
for size in 16 24 32 48 64 128 256 512; do
  mkdir -p "$apkdir/usr/share/icons/hicolor/${size}x${size}/apps"
  cp "$here/icons/${size}x${size}/conduit-desktop.png" \
    "$apkdir/usr/share/icons/hicolor/${size}x${size}/apps/conduit-desktop.png"
done
# The packaged entry names /usr/bin/conduit-desktop; inside the image the
# bare name resolves through PATH once integrated, as a normal desktop entry
# should. Same file otherwise; the app's WM_CLASS comes from there.
sed 's|^Exec=/usr/bin/conduit-desktop|Exec=conduit-desktop|' \
  "$here/conduit-desktop.desktop" >"$apkdir/usr/share/applications/conduit-desktop.desktop"
log "staged the AppDir at $apkdir"

# linuxdeploy deploys the linked libraries into AppDir/usr/lib and fixes the
# rpaths of the binaries already in place. It also links the desktop file
# and the icon at the root and AppRun -> usr/bin/conduit-desktop.
export APPIMAGE_EXTRACT_AND_RUN=1
log "linuxdeploy: the linked libraries"
"$linuxdeploy" --appdir "$apkdir" \
  --deploy-deps-only "$apkdir/usr/bin/conduit-desktop" \
  --deploy-deps-only "$apkdir/usr/bin/conduitd" \
  --desktop-file "$apkdir/usr/share/applications/conduit-desktop.desktop" \
  --icon-file "$here/icons/256x256/conduit-desktop.png"

# The libraries the renderer dlopens, which no dependency scan sees. A
# candidate missing from the build machine is skipped with a note; the
# smoke test is what proves the image runs.
mkdir -p "$apkdir/usr/lib"
ldconfig_cache="$(ldconfig -p 2>/dev/null || true)"
for so in libvulkan.so.1 libEGL.so.1 libGLESv2.so.2 libGL.so.1 \
          libwayland-client.so.0 libwayland-egl.so.1 libwayland-cursor.so.0 \
          libxkbcommon.so.0 libxkbcommon-x11.so.0; do
  target="$(awk -v n="$so" '$1 == n { print $NF; exit }' <<<"$ldconfig_cache")"
  if [ -z "$target" ] || [ ! -f "$target" ]; then
    warn "no $so on this system; not bundled (the renderer needs it at run time)"
    continue
  fi
  [ -e "$apkdir/usr/lib/$so" ] || cp -L "$target" "$apkdir/usr/lib/$so"
done

if command -v desktop-file-validate >/dev/null; then
  desktop-file-validate "$apkdir/usr/share/applications/conduit-desktop.desktop"
fi

image="$out/Conduit-$version-x86_64.AppImage"
move_aside "$image"
log "appimagetool: $(basename "$image")"
ARCH=x86_64 "$appimagetool" --no-appstream "$apkdir" "$image"
chmod 0755 "$image"
printf '%s (%s, SHA-256 %s; unsigned)\n' "$(basename "$image")" "$(du -h "$image" | cut -f1)" \
  "$(sha256sum "$image" | awk '{print $1}')" >&2
