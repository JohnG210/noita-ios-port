#!/usr/bin/env bash
# Home-screen icons from the owner's game icon (data/icon.bmp). Private build only; output is gitignored.
set -euo pipefail
[ -f "${NOITA_ENV:-$HOME/.config/noita-ios/env}" ] && . "${NOITA_ENV:-$HOME/.config/noita-ios/env}"  # local settings (README)
IOS=$(cd "$(dirname "$0")" && pwd); SRC=${1:-$NOITA_DIR/data/icon.bmp}; O=$IOS/build/icons
mkdir -p "$O"
sips -s format png "$SRC" --out "$O/src.png" >/dev/null
for spec in AppIcon60x60@2x:120 AppIcon60x60@3x:180 AppIcon76x76@2x~ipad:152 AppIcon76x76~ipad:76; do
    sips -z "${spec#*:}" "${spec#*:}" "$O/src.png" --out "$O/${spec%%:*}.png" >/dev/null
done
cp "$O/src.png" "$O/../icon-source.png"; rm "$O/src.png"; ls "$O"
