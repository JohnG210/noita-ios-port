#!/bin/bash
[ -f "${NOITA_ENV:-$HOME/.config/noita-ios/env}" ] && . "${NOITA_ENV:-$HOME/.config/noita-ios/env}"  # local settings (README)
IOSDIR=$(cd "$(dirname "$0")/.." && pwd)
# ctl-test.sh <tag> [runs]: scripted touch controls on the test device; prints game controller reads per run.
cd "$IOSDIR" || exit 1
TAG=$1; RUNS=${2:-1}
S="3:move=1,0;5:move=0,0;7:inventory=0,0;7.2:inventory=up;9:inventory=0,0;9.2:inventory=up;11:aim=1,0;13:aim=0,0"
for k in $(seq 1 "$RUNS"); do
  T=$TAG$k
  APP_ENV="{\"NOITA_TOUCH_SCRIPT\":\"$S\",\"NOITA_FIRE_MODE\":\"RING\"}" SHOTS=1 ./dev-run.sh "$T" 45 \
    "MINA4MAC_CLICKS=7:84,681;11:718,497;15:639,384;19:444,305" >/dev/null 2>&1
  rm -f build/device-logs/$T/screen*.png
  L=build/device-logs/$T/mina4mac.log
  echo "run $k: bg=$(grep -cE 'resign|background' "$L") reads=$(grep -cE 'GetAxis|GetButton' "$L") inv=$(grep -c 'game state p=2' "$L")"
  grep -E 'focus (replayed|given)|input focus' "$L" | cut -c1-90
done
