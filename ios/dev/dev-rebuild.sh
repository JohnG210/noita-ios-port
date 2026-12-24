#!/bin/bash
[ -f "${NOITA_ENV:-$HOME/.config/noita-ios/env}" ] && . "${NOITA_ENV:-$HOME/.config/noita-ios/env}"  # local settings (README)
IOSDIR=$(cd "$(dirname "$0")/.." && pwd)
# dev-rebuild.sh [steam]: rebuild (optionally the SteamKit library first) and install Noita Dev on the test device.
set -e
export DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1
if [ "$1" = steam ]; then
    rsync -a "$IOSDIR/steam/" ${NOITA_WORKSPACE:-$HOME/noita-ios-work}/steam/spike/
    (cd ${NOITA_WORKSPACE:-$HOME/noita-ios-work}/steam/spike && ${DOTNET:-dotnet} publish -c Release -r ios-arm64 -o out-dev 2>&1 | grep -E " error|-> .*out-dev")
fi
cd "$IOSDIR"
PLATFORM=device BUILD=${BUILD:-13} ./build-app.sh > build/app-device.log 2>&1 || { echo "build failed"; grep " error" build/app-device.log | head; exit 1; }
tail -1 build/app-device.log
./dev-install.sh 2>&1 | grep -E "^signed|fail" | grep -v "direct codesign"
