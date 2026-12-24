#!/usr/bin/env bash
# ci/prepare-workspace.sh: set up (or check) the build workspace outside the repo, $NOITA_WORKSPACE:
#   mina4mac/        upstream mina4mac at the pinned commit, this repo's patches applied, and its generated C for
#                    YOUR noita.exe (tools/package_app.sh, run once; it reads $NOITA_DIR, the game is never copied)
#   deps/SDL, deps/gl4es   pinned sources (build-deps.sh builds them per platform)
#   deps/fmod-ios/   FMOD Engine for iOS from $FMOD_SDK (your own fmod.com download), if set
#   steam/SteamKit   SteamKit2 3.4.0 + steam/steamkit-ios-starttime.patch
# Idempotent: a second run only checks. Nothing here ever enters git, Actions caches or artifacts.
set -euo pipefail
[ -f "${NOITA_ENV:-$HOME/.config/noita-ios/env}" ] && . "${NOITA_ENV:-$HOME/.config/noita-ios/env}"
REPO=$(cd "$(dirname "$0")/.." && pwd)
IOS=$REPO/ios
WS=${NOITA_WORKSPACE:-$HOME/noita-ios-work}
: "${NOITA_DIR:?set NOITA_DIR to your Noita folder (Steam, build Jan 25 2025: the folder with noita.exe and data/)}"
export PATH=/opt/homebrew/bin:$PATH

MINA4MAC_URL=https://github.com/paulstraw/mina4mac.git
MINA4MAC_REF=f96732357195dfbdbd6dd57ccbc944bc03ef1b10
SDL_URL=https://github.com/libsdl-org/SDL.git;     SDL_REF=5d249570393f7a37e037abf22cd6012a4cc56a71  # release-2.32.10
GL4ES_URL=https://github.com/ptitSeb/gl4es.git;    GL4ES_REF=afa2a3466a91b6e84c284e95e7586107c4cbd869
STEAMKIT_URL=https://github.com/SteamRE/SteamKit.git; STEAMKIT_REF=3.4.0
STEAM_EXE_SHA=808d2a0ab51ea0b46e9ad2aeb3327a4b0ce3feae04f32ba26326bf585b5779bd  # Steam depot 881101, Jan 25 2025

say() { echo "== $*"; }
mkdir -p "$WS/deps" "$WS/steam"

[ -f "$NOITA_DIR/noita.exe" ] || { echo "no noita.exe in NOITA_DIR=$NOITA_DIR"; exit 1; }
sha=$(shasum -a 256 "$NOITA_DIR/noita.exe" | cut -d' ' -f1)
[ "$sha" = "$STEAM_EXE_SHA" ] || { echo "noita.exe sha256 $sha: only the Steam build of Jan 25 2025 is supported ($STEAM_EXE_SHA)"; exit 1; }

# at <dir> <url> <ref>: clone if missing; check out <ref> when the tree is clean, else require HEAD == ref
at() {
    local dir=$1 url=$2 ref=$3
    [ -d "$dir/.git" ] || git clone -q "$url" "$dir"
    local want; want=$(git -C "$dir" rev-parse -q --verify "$ref^{commit}" 2>/dev/null || true)
    if [ -z "$want" ]; then git -C "$dir" fetch -q --tags origin; want=$(git -C "$dir" rev-parse "$ref^{commit}"); fi
    if [ "$(git -C "$dir" rev-parse HEAD)" != "$want" ]; then
        [ -z "$(git -C "$dir" status --porcelain --untracked-files=no)" ] || { echo "$dir has local changes and is not at $ref"; exit 1; }
        git -C "$dir" checkout -q "$want"
    fi
}
# patched <dir> <patch>: apply unless already applied
patched() {
    if git -C "$1" apply --check -R "$2" 2>/dev/null; then return; fi
    git -C "$1" apply "$2" && echo "   applied $(basename "$2")"
}

say "mina4mac ($MINA4MAC_REF)"
at "$WS/mina4mac" "$MINA4MAC_URL" "$MINA4MAC_REF"
git -C "$WS/mina4mac" submodule update -q --init --recursive
for p in "$IOS"/patches/mina4mac-*.patch; do patched "$WS/mina4mac" "$p"; done
if [ ! -f "$WS/mina4mac/build/gen_all/table.c" ]; then
    say "generating C from your noita.exe (upstream tools/package_app.sh; takes a while, once)"
    (cd "$WS/mina4mac" && tools/package_app.sh "$NOITA_DIR")
fi
[ -f "$WS/mina4mac/build/gen_all/table.c" ] || { echo "mina4mac produced no generated C"; exit 1; }

say "SDL, gl4es"
at "$WS/deps/SDL" "$SDL_URL" "$SDL_REF"
[ -d "$WS/deps/gl4es/.git" ] && git -C "$WS/deps/gl4es" checkout -q -- .  # build-deps.sh applies its patches itself
at "$WS/deps/gl4es" "$GL4ES_URL" "$GL4ES_REF"

say "SteamKit $STEAMKIT_REF"
if [ -d "$WS/steam/SteamKit/.git" ] && git -C "$WS/steam/SteamKit" apply --check -R "$IOS/steam/steamkit-ios-starttime.patch" 2>/dev/null; then
    [ "$(git -C "$WS/steam/SteamKit" describe --tags)" = "$STEAMKIT_REF" ] || { echo "SteamKit patched but not at $STEAMKIT_REF"; exit 1; }
else
    at "$WS/steam/SteamKit" "$STEAMKIT_URL" "$STEAMKIT_REF"
    patched "$WS/steam/SteamKit" "$IOS/steam/steamkit-ios-starttime.patch"
fi

if [ -n "${FMOD_SDK:-}" ]; then
    if [ ! -f "$WS/deps/fmod-ios/device/libfmod.a" ] || [ "$FMOD_SDK" -nt "$WS/deps/fmod-ios/device/libfmod.a" ]; then
        say "FMOD from $FMOD_SDK"
        NOITA_WORKSPACE=$WS bash "$IOS/setup-fmod-ios.sh" "$FMOD_SDK"
    else say "FMOD: installed"; fi
else
    [ -f "$WS/deps/fmod-ios/device/libfmod.a" ] && say "FMOD: installed" || say "FMOD: not set (FMOD_SDK): the app will be silent"
fi
say "workspace ready: $WS"
