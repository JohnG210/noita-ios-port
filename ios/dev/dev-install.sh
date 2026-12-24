#!/bin/bash
[ -f "${NOITA_ENV:-$HOME/.config/noita-ios/env}" ] && . "${NOITA_ENV:-$HOME/.config/noita-ios/env}"  # local settings (README)
IOSDIR=$(cd "$(dirname "$0")/.." && pwd)
# dev-install.sh: re-sign build/device/Noita.app as ${BUNDLE_ID:-io.github.noita-ios-port.noita}.dev ("Noita Dev") with the team
# profile that includes the test device, install it on the test device over the network. Optional: LAUNCH=1 to launch afterwards.
# Signing: tries codesign directly; if the keychain refuses over SSH (errSecInternalComponent), signs via a launchd
# job in the GUI session (launchctl bootstrap gui/<uid>), where the keychain allows codesign.
set -euo pipefail
cd "$(dirname "$0")"
DUO=${DEVICE_UDID:?set DEVICE_UDID (README: Development)}
ID=${BUNDLE_ID:-io.github.noita-ios-port.noita}.dev
TEAM=${DEV_TEAM:?set DEV_TEAM}
IDENT=41D435D589ACE7F217D31E7F0113988E5B199907
PROF=""
for p in "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles/"*.mobileprovision; do
  if security cms -D -i "$p" 2>/dev/null | grep -q "$DUO"; then PROF="$p"; break; fi
done
[ -n "$PROF" ] || { echo "no profile containing the test device"; exit 1; }
OUT="$PWD/build/dev"
rm -rf "$OUT"; mkdir -p "$OUT"
cp -R build/device/Noita.app "$OUT/"
APP="$OUT/Noita.app"
rm -rf "$APP/_CodeSignature"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $ID" "$APP/Info.plist"
/usr/libexec/PlistBuddy -c "Delete :CFBundleDisplayName" "$APP/Info.plist" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Add :CFBundleDisplayName string Noita Dev" "$APP/Info.plist"
cp "$PROF" "$APP/embedded.mobileprovision"
cp sign/dev-entitlements.plist "$OUT/ent.plist"
sed -i '' "s/TEAMID/$TEAM/g; s/BUNDLEID/$ID/g" "$OUT/ent.plist"

sign() { /usr/bin/codesign --force --sign "$IDENT" --entitlements "$OUT/ent.plist" --generate-entitlement-der "$APP"; }
if ! sign > "$OUT/codesign.log" 2>&1; then
  echo "direct codesign failed: $(tail -1 "$OUT/codesign.log")"
  echo "signing in the GUI session via a one-shot launchd job"
  printf '#!/bin/bash\n/usr/bin/codesign --force --sign %s --entitlements "%s" --generate-entitlement-der "%s" > "%s" 2>&1\necho $? > "%s"\n' \
    "$IDENT" "$OUT/ent.plist" "$APP" "$OUT/codesign.log" "$OUT/gui.done" > "$OUT/sign.sh"
  chmod +x "$OUT/sign.sh"
  LBL=noita-ios.sign
  cat > "$OUT/$LBL.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>Label</key><string>$LBL</string>
<key>ProgramArguments</key><array><string>/bin/bash</string><string>$OUT/sign.sh</string></array>
<key>RunAtLoad</key><true/><key>LaunchOnlyOnce</key><true/></dict></plist>
PL
  launchctl bootout "gui/$(id -u)/$LBL" 2>/dev/null || true
  launchctl bootstrap "gui/$(id -u)" "$OUT/$LBL.plist" || { echo "launchctl bootstrap failed"; exit 1; }
  for _ in $(seq 1 "${SIGN_WAIT:-60}"); do [ -f "$OUT/gui.done" ] && break; sleep 1; done
  launchctl bootout "gui/$(id -u)/$LBL" 2>/dev/null || true
  [ -f "$OUT/gui.done" ] || { echo "GUI signing did not finish (keychain dialog on the MacBook?)"; exit 3; }
  [ "$(cat "$OUT/gui.done")" = 0 ] || { cat "$OUT/codesign.log"; exit 1; }
fi
codesign -v "$APP" && echo "signed $(codesign -dv "$APP" 2>&1 | grep -E '^Identifier')"
xcrun devicectl device install app --device "$DUO" "$APP" > "$OUT/install.log" 2>&1 || { tail -20 "$OUT/install.log"; exit 1; }
grep -E "installationURL|bundleID|App installed" "$OUT/install.log" | head -3
if [ "${LAUNCH:-0}" = 1 ]; then
  xcrun devicectl device process launch --device "$DUO" --terminate-existing "$ID" 2>&1 | tail -3
fi
