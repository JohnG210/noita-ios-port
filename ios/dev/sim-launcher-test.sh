#!/bin/bash
[ -f "${NOITA_ENV:-$HOME/.config/noita-ios/env}" ] && . "${NOITA_ENV:-$HOME/.config/noita-ios/env}"  # local settings (README)
IOSDIR=$(cd "$(dirname "$0")/.." && pwd)
# sim-launcher-test.sh: Simulator checks of the launcher's first run (no game files) and zip import from Documents
# (the zip must be deleted after installing). Launches directly (sim-run.sh would restore the game folder).
# The Sim's game folder is set aside and restored afterwards.
set -u
cd "$IOSDIR" || exit 1
U=${SIM_UDID:?set SIM_UDID}; B=${BUNDLE_ID:-io.github.noita-ios-port.noita}
EV=build/evidence
xcrun simctl boot $U 2>/dev/null; xcrun simctl bootstatus $U -b >/dev/null
open -g -a "$(xcode-select -p)/../Applications/Simulator.app" 2>/dev/null
xcrun simctl install $U build/sim/Noita.app
D=$(xcrun simctl get_app_container $U $B data)/Documents
mkdir -p "$D"
rm -rf "$D/.noita-test-aside"
[ -d "$D/noita" ] && mv "$D/noita" "$D/.noita-test-aside"
shot() { xcrun simctl io $U screenshot --display=1 "$1" >/dev/null 2>&1 || xcrun simctl io $U screenshot "$1" >/dev/null 2>&1; }

echo "== 1. first run, no game files"
mkdir -p $EV/firstrun; rm -f "$D/mina4mac.log"
xcrun simctl launch --terminate-running-process $U $B >/dev/null
sleep 25; shot $EV/firstrun/screen.png
cp "$D/mina4mac.log" $EV/firstrun/ 2>/dev/null
grep launcher $EV/firstrun/mina4mac.log | sed 's#/Users/.*/Documents#Documents#'

echo "== 2. import a zip placed in Documents, then play"
mkdir -p $EV/docimport; rm -f "$D/mina4mac.log"
cp -c ${NOITA_WORKSPACE:-$HOME/noita-ios-work}/test-game.zip "$D/Noita-for-iPhone.zip"
SIMCTL_CHILD_NOITA_LAUNCHER_ZIP=Noita-for-iPhone.zip SIMCTL_CHILD_NOITA_LAUNCHER_AUTOPLAY=1 \
    xcrun simctl launch --terminate-running-process $U $B >/dev/null
for i in $(seq 1 40); do sleep 5; grep -q "game window" "$D/mina4mac.log" 2>/dev/null && break; done
sleep 5; shot $EV/docimport/screen.png
cp "$D/mina4mac.log" $EV/docimport/ 2>/dev/null
grep -E "launcher|game window" $EV/docimport/mina4mac.log | sed 's#/Users/.*/Documents#Documents#'
echo "zip left in Documents: $(ls "$D" | grep -c Noita-for-iPhone.zip)"
ls "$D"
xcrun simctl terminate $U $B 2>/dev/null

echo "== restore"
if [ -d "$D/.noita-test-aside" ]; then rm -rf "$D/noita"; mv "$D/.noita-test-aside" "$D/noita"; fi
ls "$D"; xcrun simctl shutdown $U
