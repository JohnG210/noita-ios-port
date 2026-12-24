#!/bin/bash
[ -f "${NOITA_ENV:-$HOME/.config/noita-ios/env}" ] && . "${NOITA_ENV:-$HOME/.config/noita-ios/env}"  # local settings (README)
IOSDIR=$(cd "$(dirname "$0")/.." && pwd)
# dev-test.sh <tag> <secs> <app-env-json> [clicks]: run Noita Dev on the test device and print the sync/Steam lines.
cd "$IOSDIR"
APP_ENV="$3" SHOTS=1 ./dev-run.sh "$1" "$2" ${4:+"$4"} >/dev/null 2>&1
L=build/device-logs/$1/mina4mac.log
echo "bg=$(grep -cE 'resign|background' "$L")"
grep -aE "steam-sync|Steam Cloud (check|upload:|upload done|save staged)|cloud save applied|subscribed|steam-ui\] cloud" "$L" | sed "s/^.*Noita\[[0-9:]*\] //" | cut -c1-200
