#!/usr/bin/env bash
[ -f "${NOITA_ENV:-$HOME/.config/noita-ios/env}" ] && . "${NOITA_ENV:-$HOME/.config/noita-ios/env}"  # local settings (README)
IOSDIR=$(cd "$(dirname "$0")/.." && pwd)
# Install and launch the Simulator build on a dedicated device, then screenshot it.
# Usage: sim-run.sh <tag> [seconds before screenshot, default 40] [extra SIMCTL_CHILD_ env, e.g. NOITA_LOG_CONSOLE=1]
# Game files: APFS-cloned from $NOITA_DIR into the app's Documents/noita (once; private, never packaged).
set -uo pipefail
TAG=${1:?tag}; WAIT=${2:-40}; shift 2 2>/dev/null || shift $#
IOS=$(cd "$(dirname "$0")" && pwd)
APP=$IOS/build/sim/Noita.app  # PLATFORM=sim build-app.sh
BUNDLE=${BUNDLE_ID:-io.github.noita-ios-port.noita}
NAME=${SIM_NAME:-"Noita Test iPhone"}  # SIM_NAME="Duo Test" for the iPhone Duo shape
EV=$IOS/build/evidence/$TAG; mkdir -p "$EV"
UDID=$(xcrun simctl list devices available | sed -n "s/^ *$NAME (\([0-9A-F-]*\)).*/\1/p" | head -1)
if [ -z "$UDID" ]; then
    UDID=$(xcrun simctl create "$NAME" ${SIM_TYPE:-com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro} com.apple.CoreSimulator.SimRuntime.iOS-27-2)
fi
echo "device $UDID"
xcrun simctl boot "$UDID" 2>/dev/null; xcrun simctl bootstatus "$UDID" -b >/dev/null
xcrun simctl terminate "$UDID" $BUNDLE 2>/dev/null
xcrun simctl install "$UDID" "$APP" || exit 1
DATA=$(xcrun simctl get_app_container "$UDID" $BUNDLE data)
if [ ! -f "$DATA/Documents/noita/noita.exe" ]; then
    mkdir -p "$DATA/Documents"
    cp -cR "$NOITA_DIR" "$DATA/Documents/noita"
    echo "game files cloned into the app container"
fi
for kv in "$@"; do export "SIMCTL_CHILD_$kv"; done
xcrun simctl launch "$UDID" $BUNDLE > "$EV/launch.txt" 2>&1
PID=$(sed -n 's/.*: \([0-9]*\)$/\1/p' "$EV/launch.txt"); echo "pid $PID"
sleep "$WAIT"
xcrun simctl io "$UDID" screenshot ${SIM_DISPLAY:+--display=$SIM_DISPLAY} "$EV/screen.png" >/dev/null 2>&1
if xcrun simctl spawn "$UDID" launchctl list | grep -q "$BUNDLE"; then echo "app still running"; else echo "app NOT running"; fi
cp "$DATA/Documents/mina4mac.log" "$EV/" 2>/dev/null
find ~/Library/Logs/DiagnosticReports -name "Noita*" -newer "$EV/launch.txt" -exec cp {} "$EV/" \; 2>/dev/null  # this run only
echo "evidence: $EV"; ls "$EV"
tail -25 "$EV/mina4mac.log" 2>/dev/null
