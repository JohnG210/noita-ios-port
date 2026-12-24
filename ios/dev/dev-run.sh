#!/bin/bash
[ -f "${NOITA_ENV:-$HOME/.config/noita-ios/env}" ] && . "${NOITA_ENV:-$HOME/.config/noita-ios/env}"  # local settings (README)
IOSDIR=$(cd "$(dirname "$0")/.." && pwd)
# dev-run.sh <tag> <seconds> ["MINA4MAC_CLICKS=t:x,y;..."] (env NOITA_PAD_SCRIPT, APP_ENV json, SHOTS=n optional): launch Noita Dev on the test device over the network, wait,
# screenshot the active display (the test device has two; the default "primary" is the cover screen, black when unfolded)
# and pull the log into build/device-logs/<tag>/. Phone must be unlocked.
set -uo pipefail
cd "$(dirname "$0")"
DUO=${DEVICE_UDID:?set DEVICE_UDID (README: Development)}
ID=${BUNDLE_ID:-io.github.noita-ios-port.noita}.dev
TAG=$1; SECS=${2:-30}; CLICKS=${3:-}
EV="$PWD/build/device-logs/$TAG"; rm -rf "$EV"; mkdir -p "$EV"
# Environment for the app: the optional KEY=VALUE third argument plus NOITA_PAD_SCRIPT if set (devicectl's -e
# replaces any DEVICECTL_CHILD_* variables, so everything goes into one JSON).
ENV=$(python3 -c 'import json,os,sys
e={}
if sys.argv[1]: k,v=sys.argv[1].split("=",1); e[k]=v
if os.environ.get("NOITA_PAD_SCRIPT"): e["NOITA_PAD_SCRIPT"]=os.environ["NOITA_PAD_SCRIPT"]
e.update(json.loads(os.environ.get("APP_ENV") or "{}"))  # e.g. APP_ENV='{"NOITA_VIRTUAL_PAD":"0"}' 
print(json.dumps(e))' "$CLICKS")
printf "%s\n" "$ENV" > "$EV/launch-env.json"  # what this run was launched with (clicks, pad script)
xcrun devicectl device process launch --device "$DUO" --terminate-existing -e "$ENV" "$ID" > "$EV/launch.txt" 2>&1 ||
  { cat "$EV/launch.txt"; exit 1; }
date > "$EV/launched-at.txt"
shots=${SHOTS:-1}
for i in $(seq 1 "$shots"); do
  sleep $((SECS / shots))
  DISP=$(xcrun devicectl device info displays --device "$DUO" --json-output "$EV/displays.json" >/dev/null 2>&1;
         python3 - "$EV/displays.json" <<'EOF'
import json, sys
d = json.load(open(sys.argv[1]))
def walk(o):
    if isinstance(o, dict):
        if "uniqueId" in o and o.get("active"): yield o["uniqueId"]
        for v in o.values(): yield from walk(v)
    elif isinstance(o, list):
        for v in o: yield from walk(v)
ids = list(walk(d)); print(ids[0] if ids else "")
EOF
)
  xcrun devicectl device capture screenshot --device "$DUO" ${DISP:+--display-unique-id "$DISP"} \
    --destination "$EV/screen$i.png" >/dev/null 2>&1 || echo "screenshot $i failed"
done
alive=$(xcrun devicectl device info processes --device "$DUO" 2>/dev/null | grep -c "Noita.app/Noita")
echo "app running: $alive" | tee "$EV/alive.txt"
xcrun devicectl device copy from --device "$DUO" --domain-type appDataContainer --domain-identifier "$ID" \
  --source Documents/mina4mac.log --destination "$EV/mina4mac.log" >/dev/null 2>&1 || echo "no log"
echo "evidence: $EV"
grep -E "^\[ios\] stats|guest memory" "$EV/mina4mac.log" 2>/dev/null | tail -6
