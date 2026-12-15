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

# The AppDir, laid out as an installed system is: usr/lib/conduit (the app,
# where it looks for conduitd beside itself), usr/bin's entry, the desktop
# entry and icons where desktops find them.
apkdir="$out/AppDir"
move_aside "$apkdir"
mkdir -p "$apkdir"
cp -a "$stage/." "$apkdir/"
mkdir -p "$apkdir/usr/bin" \
  "$apkdir/usr/share/applications" "$apkdir/usr/share/icons/hicolor"
for size in 16 24 32 48 64 128 256 512; do
  mkdir -p "$apkdir/usr/share/icons/hicolor/${size}x${size}/apps"
  cp "$here/icons/${size}x${size}/conduit-desktop.png" \
    "$apkdir/usr/share/icons/hicolor/${size}x${size}/apps/conduit-desktop.png"
done
# The packaged entry names /usr/bin/conduit-desktop; inside the image the
# bare name resolves through PATH once integrated, as a normal desktop entry
# should. Same file otherwise.
sed 's|^Exec=/usr/bin/conduit-desktop|Exec=conduit-desktop|' \
  "$here/conduit-desktop.desktop" >"$apkdir/usr/share/applications/conduit-desktop.desktop"
cp "$apkdir/usr/share/applications/conduit-desktop.desktop" "$apkdir/conduit-desktop.desktop"
cp "$here/icons/256x256/conduit-desktop.png" "$apkdir/conduit-desktop.png"
ln -sfn ../lib/conduit/conduit-desktop "$apkdir/usr/bin/conduit-desktop"
log "staged the AppDir at $apkdir"

# The libraries the binaries need, at the layout's paths (rpaths get fixed
# to match), then the ones the renderer dlopens, which no dependency scan
# sees. A candidate missing from the build machine is skipped with a note;
# the smoke test is what proves the image runs.
export APPIMAGE_EXTRACT_AND_RUN=1
log "linuxdeploy: the linked libraries"
"$linuxdeploy" --appdir "$apkdir" \
  --executable "$apkdir/usr/lib/conduit/conduit-desktop" \
  --executable "$apkdir/usr/lib/conduit/conduitd/bin/conduitd" \
  --desktop-file "$apkdir/conduit-desktop.desktop" \
  --icon-file "$apkdir/conduit-desktop.png"
mkdir -p "$apkdir/usr/lib"
for so in libvulkan.so.1 libEGL.so.1 libGLESv2.so.2 libGL.so.1 \
          libwayland-client.so.0 libwayland-egl.so.1 libwayland-cursor.so.0 \
          libxkbcommon.so.0 libxkbcommon-x11.so.0; do
  target="$(ldconfig -p 2>/dev/null | awk -v n="$so" '$1 == n { print $NF; exit }')"
  if [ -z "$target" ] || [ ! -f "$target" ]; then
    warn "no $so on this system; not bundled (the renderer needs it at run time)"
    continue
  fi
  [ -e "$apkdir/usr/lib/$so" ] || cp -L "$target" "$apkdir/usr/lib/$so"
done

# Our AppRun, after linuxdeploy's: point the loader at the bundled
# libraries, then run the app by its real path (conduitd is found beside it).
cat >"$apkdir/AppRun" <<'EOF'
#!/bin/sh
here="$(CDPATH= cd -- "$(dirname -- "$(readlink -f -- "$0")")" && pwd)"
LD_LIBRARY_PATH="$here/usr/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export LD_LIBRARY_PATH
exec "$here/usr/lib/conduit/conduit-desktop" "$@"
EOF
chmod 0755 "$apkdir/AppRun"
if command -v desktop-file-validate >/dev/null; then
  desktop-file-validate "$apkdir/conduit-desktop.desktop"
fi

image="$out/Conduit-$version-x86_64.AppImage"
move_aside "$image"
log "appimagetool: $(basename "$image")"
ARCH=x86_64 "$appimagetool" --no-appstream "$apkdir" "$image"
chmod 0755 "$image"
printf '%s (%s, SHA-256 %s; unsigned)\n' "$(basename "$image")" "$(du -h "$image" | cut -f1)" \
  "$(sha256sum "$image" | awk '{print $1}')" >&2
