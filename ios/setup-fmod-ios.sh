#!/usr/bin/env bash
# setup-fmod-ios.sh [package]: install the FMOD Engine for iOS (the owner's own download from fmod.com; never
# commit or redistribute it) for build-app.sh, which links it into the app when present.
#   package: a .dmg or .zip of the FMOD Engine 2.01.x iOS SDK (default: newest ~/Downloads/fmodstudioapi201*ios*)
#   result:  $ROOT/deps/fmod-ios/{device,sim}/{libfmod.a,libfmodstudio.a} + inc/ (ROOT = $NOITA_WORKSPACE)
# Noita ships FMOD 2.01.05: the runtime must be 2.01.x (any patch release; mina4mac's Mac build uses 2.01.23).
# Uses the release libraries (not the "L" logging ones). Checks the version and that each library has arm64.
set -euo pipefail
[ -f "${NOITA_ENV:-$HOME/.config/noita-ios/env}" ] && . "${NOITA_ENV:-$HOME/.config/noita-ios/env}"  # local settings (README)
cd "$(dirname "$0")"
ROOT=${NOITA_WORKSPACE:-$HOME/noita-ios-work}
DST=$ROOT/deps/fmod-ios
PKG=${1:-${FMOD_SDK:-}}; PKG=${PKG:-$(ls -t "$HOME"/Downloads/fmodstudioapi201*ios* 2>/dev/null | head -1 || true)}
[ -n "$PKG" ] && [ -e "$PKG" ] || { echo "no FMOD iOS package: download 'FMOD Engine' 2.01.x for iOS from fmod.com (Download > Older > 2.01) into ~/Downloads"; exit 1; }
TMP=$(mktemp -d /tmp/fmod-ios.XXXXXX)
MNT=""
cleanup() { [ -n "$MNT" ] && hdiutil detach -quiet "$MNT" 2>/dev/null; rm -rf "$TMP"; }
trap cleanup EXIT
case "$PKG" in
  *.dmg) MNT=$TMP/mnt; mkdir -p "$MNT"; hdiutil attach -readonly -nobrowse -noverify -quiet -mountpoint "$MNT" "$PKG"; SRC=$MNT ;;
  *.zip) unzip -q "$PKG" -d "$TMP/x"; SRC=$TMP/x ;;
  *) [ -d "$PKG" ] && SRC=$PKG || { echo "$PKG: expected .dmg, .zip or a folder"; exit 1; } ;;
esac
find_one() { find "$SRC" -name "$1" -not -path "*/examples/*" 2>/dev/null | head -1; }
CORE_DEV=$(find_one libfmod_iphoneos.a); STUDIO_DEV=$(find_one libfmodstudio_iphoneos.a)
CORE_SIM=$(find_one libfmod_iphonesimulator.a); STUDIO_SIM=$(find_one libfmodstudio_iphonesimulator.a)
HDR=$(find_one fmod_common.h)
for v in CORE_DEV STUDIO_DEV HDR; do [ -n "${!v}" ] || { echo "$PKG: no ${v} library/header found"; find "$SRC" -name "*.a" | head; exit 1; }; done
version=$(sed -nE 's/^#define FMOD_VERSION +0x([0-9a-fA-F]+).*/\1/p' "$HDR")
case "$version" in 000201??) ;; *) echo "FMOD_VERSION 0x$version: Noita needs 2.01.x (0x000201xx)"; exit 1 ;; esac
rm -rf "$DST"; mkdir -p "$DST/device" "$DST/sim" "$DST/inc"
cp "$CORE_DEV" "$DST/device/libfmod.a"; cp "$STUDIO_DEV" "$DST/device/libfmodstudio.a"
if [ -n "$CORE_SIM" ] && [ -n "$STUDIO_SIM" ]; then
  cp "$CORE_SIM" "$DST/sim/libfmod.a"; cp "$STUDIO_SIM" "$DST/sim/libfmodstudio.a"
else
  rmdir "$DST/sim"; echo "note: no Simulator libraries in the package (device only)"
fi
cp "$(dirname "$HDR")"/*.h "$DST/inc/"
S_HDR=$(find_one fmod_studio.h); [ -n "$S_HDR" ] && cp "$(dirname "$S_HDR")"/*.h "$DST/inc/"
for lib in "$DST"/*/*.a; do
  lipo -archs "$lib" | tr ' ' '\n' | grep -qx arm64 || { echo "$lib has no arm64 slice"; exit 1; }
done
echo "FMOD 0x$version for iOS: $PKG -> $DST ($(ls "$DST" | tr '\n' ' '))"
