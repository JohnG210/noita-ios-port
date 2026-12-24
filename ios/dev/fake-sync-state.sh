#!/bin/bash
[ -f "${NOITA_ENV:-$HOME/.config/noita-ios/env}" ] && . "${NOITA_ENV:-$HOME/.config/noita-ios/env}"  # local settings (README)
IOSDIR=$(cd "$(dirname "$0")/.." && pwd)
# fake-sync-state.sh cloud|both : make the test device's Noita Dev look like "only Steam Cloud changed" or
# "both changed", by altering one save file on the phone (and, for "cloud", the last-sync record to match it).
set -e
U=${DEVICE_UDID:?set DEVICE_UDID (README: Development)}; B=${BUNDLE_ID:-io.github.noita-ios-port.noita}.dev
REL="persistent/flags/intro_has_played"
KEY="%WinAppDataLocalLow%Nolla_Games_Noita/save00/$REL"
T=$(mktemp -d)
xcrun devicectl device copy from --device $U --domain-type appDataContainer --domain-identifier $B \
  --source "Library/Application Support/steam/cloud-synced.txt" --destination $T/synced.txt >/dev/null
printf 'sync-test %s\n' "$(date +%s)" > $T/flag
SHA=$(shasum -a1 $T/flag | cut -c1-40)
if [ "$1" = cloud ] || [ "$1" = both ]; then
  # cloud: record == the new phone file (so only Steam Cloud differs); both: record holds a third value
  [ "$1" = both ] && RSHA=$(printf 'other %s' "$(date +%s)" | shasum -a1 | cut -c1-40) || RSHA=$SHA
  python3 - "$T/synced.txt" "$KEY" "$RSHA" <<'EOF'
import sys
p,key,sha=sys.argv[1:]
lines=[l for l in open(p).read().splitlines() if l[41:]!=key]
lines.append(sha+" "+key); open(p,"w").write("\n".join(lines)+"\n")
EOF
  xcrun devicectl device copy to --device $U --domain-type appDataContainer --domain-identifier $B \
    --source $T/synced.txt --destination "Library/Application Support/steam/cloud-synced.txt" >/dev/null
fi
xcrun devicectl device copy to --device $U --domain-type appDataContainer --domain-identifier $B \
  --source $T/flag --destination "Library/Application Support/mina4mac/AppData/LocalLow/Nolla_Games_Noita/save00/$REL" >/dev/null
echo "faked: $1 ($REL -> $SHA)"
rm -rf $T
