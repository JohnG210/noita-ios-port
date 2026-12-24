#!/usr/bin/env bash
# ci/build-ipa.sh <build> <out dir>: build the device IPA (CFBundleVersion = <build>) from this checkout, in the
# workspace ($NOITA_WORKSPACE/ios-ci, so dependency builds survive between runs). Writes <out>/Noita-<ver>-b<build>.ipa,
# its .sha256 and ipa-path.txt. The IPA holds code recompiled from your noita.exe: keep it to yourself.
set -euo pipefail
[ -f "${NOITA_ENV:-$HOME/.config/noita-ios/env}" ] && . "${NOITA_ENV:-$HOME/.config/noita-ios/env}"
BUILD=${1:?usage: build-ipa.sh <build> <out dir>}; OUTDIR=${2:?usage: build-ipa.sh <build> <out dir>}
REPO=$(cd "$(dirname "$0")/.." && pwd)
WS=${NOITA_WORKSPACE:-$HOME/noita-ios-work}; export NOITA_WORKSPACE=$WS
DOTNET=${DOTNET:-dotnet}
export PATH=/opt/homebrew/bin:$PATH
case "$BUILD" in ''|*[!0-9]*) echo "build must be a number"; exit 1 ;; esac

bash "$REPO/ci/prepare-workspace.sh"
IOS=$WS/ios-ci
rsync -a --delete --exclude build "$REPO/ios/" "$IOS/"

D=$IOS/build/deps-device
if [ ! -f "$D/lib/libSDL2.a" ] || [ ! -f "$D/lib/libgl4es.a" ] || [ ! -f "$D/lib/libluajit.a" ]; then
    echo "== dependencies (first build only)"; PLATFORM=device bash "$IOS/build-deps.sh"
fi

echo "== SteamKit (NativeAOT)"
SP=$WS/steam/ci
mkdir -p "$SP"; rsync -a --delete --exclude bin --exclude obj --exclude out-dev --exclude out-sim "$REPO/ios/steam/" "$SP/"
(cd "$SP" && "$DOTNET" publish -c Release -r ios-arm64 -o out-dev -p:SteamKitDir="$WS/steam/SteamKit" 2>&1 | grep -E " error |-> .*out-dev") || { echo "SteamKit build failed"; exit 1; }

echo "== icons from your game's data/icon.bmp"
bash "$IOS/make-icons.sh" "$NOITA_DIR/data/icon.bmp" >/dev/null

echo "== app"
STEAM_OUT=$SP PLATFORM=device BUILD=$BUILD bash "$IOS/build-app.sh"
VER=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$IOS/build/device/Noita.app/Info.plist")
mkdir -p "$OUTDIR"
IPA=$OUTDIR/Noita-$VER-b$BUILD.ipa
cp "$IOS/build/device/Noita-b$BUILD.ipa" "$IPA"
shasum -a 256 "$IPA" | tee "$IPA.sha256"
echo "$IPA" > "$OUTDIR/ipa-path.txt"
