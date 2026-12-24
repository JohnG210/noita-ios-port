#!/usr/bin/env bash
# Build Noita.app for iOS (arm64) from upstream mina4mac's generated C (build/noita/gen, build/msvcp120/gen,
# build/gen_all: tools/package_app.sh output for the owner's Steam noita.exe) and the unchanged runtime sources.
# Run PLATFORM=<same> build-deps.sh first.
# Usage: PLATFORM=sim|device [BUILD=<CFBundleVersion>] build-app.sh [-O2|-O1|-O0]
#   sim:    build/sim/Noita.app (ad-hoc signed, for simctl)
#   device: build/device/Noita.app + build/device/Noita-b<BUILD>.ipa (ad-hoc signed; AltStore re-signs)
# The app contains code recompiled from the owner's noita.exe: a private per-user build, never distribute it.
set -euo pipefail
[ -f "${NOITA_ENV:-$HOME/.config/noita-ios/env}" ] && . "${NOITA_ENV:-$HOME/.config/noita-ios/env}"  # local settings (README)
export PATH=/opt/homebrew/bin:$PATH
PLATFORM=${PLATFORM:-sim}
BUILD=${BUILD:-1}
OPT=${1:--O2}
IOS=$(cd "$(dirname "$0")" && pwd)
ROOT=${NOITA_WORKSPACE:-$HOME/noita-ios-work}  # mina4mac, deps, SteamKit (ci/prepare-workspace.sh)
BUNDLE_ID=${BUNDLE_ID:-io.github.noita-ios-port.noita}; export BUNDLE_ID
M4M=$ROOT/mina4mac
DEPS=$ROOT/deps
D=$IOS/build/deps-$PLATFORM
OUT=$IOS/build/$PLATFORM
OBJ=$OUT/obj
APP=$OUT/Noita.app
case $PLATFORM in
sim)    SDK=iphonesimulator; TARGET=arm64-apple-ios17.0-simulator; MEMF=() ;;
# iOS devices give apps far less address space than upstream's 0x2000_0000_0000 guest base (runtime/cpu.h).
device) SDK=iphoneos; TARGET=arm64-apple-ios17.0; MEMF=(-DMEM_HOST_BASE=0x7000004000ull) ;;
*) echo "PLATFORM must be sim or device"; exit 1 ;;
esac
SYSROOT=$(xcrun --sdk $SDK --show-sdk-path)
CC="$(xcrun --sdk $SDK --find clang)"
mkdir -p "$OBJ/noita" "$OBJ/msvcp120" "$OBJ/rt" "$OBJ/glue"

[ -f "$M4M/build/gen_all/table.c" ] || { echo "no generated C: run tools/package_app.sh in $M4M first"; exit 1; }
grep -q "ifndef MEM_HOST_BASE" "$M4M/runtime/cpu.h" || { echo "apply patches/mina4mac-mem-base.patch to $M4M"; exit 1; }
grep -q "VM_FLAGS_FIXED" "$M4M/runtime/rt.c" || { echo "apply patches/mina4mac-mem-base.patch (rt.c part) to $M4M"; exit 1; }
# Windows-identical RTTI names: Noita's save schema hash depends on them (PC saves otherwise read as "old version")
grep -qF 'if (!strncmp(d.s, "?A", 2)) d.s += 2;' "$M4M/runtime/undname.c" || { echo "apply patches/mina4mac-undname-msvc.patch to $M4M"; exit 1; }
grep -q "mina4mac_before_exit" "$M4M/runtime/msvcr120.c" || { echo "apply patches/mina4mac-exit-hook.patch to $M4M"; exit 1; }
[ -d "$D/sdl-config" ] || { echo "run PLATFORM=$PLATFORM build-deps.sh first"; exit 1; }

PREFIXMAP="-ffile-prefix-map=$ROOT/=noita-ios/ -ffile-prefix-map=$IOS/=noita-ios/ios/"  # no build-machine paths in __FILE__ strings
BASE=(-target $TARGET -isysroot "$SYSROOT" -c "$OPT" $PREFIXMAP -ffp-contract=off -fno-strict-aliasing -w ${MEMF[@]+"${MEMF[@]}"}
      -I "$M4M/runtime" -I "$M4M/build/gen_all")
SDLF=(-I "$D/sdl-config" -I "$DEPS/SDL/include" -D_THREAD_SAFE)
GLF=(-I "$IOS/shim" -I "$DEPS/gl4es/include" "${SDLF[@]}")
# The SDL2 bridge's window/context/swap calls go through the iOS glue (glue/ios_main.c).
REDIR=(-DSDL_GL_CreateContext=ios_SDL_GL_CreateContext -DSDL_GL_SetAttribute=ios_SDL_GL_SetAttribute
       -DSDL_GL_MakeCurrent=ios_SDL_GL_MakeCurrent -DSDL_GL_SwapWindow=ios_SDL_GL_SwapWindow
       -DSDL_CreateWindow=ios_SDL_CreateWindow -DSDL_SetWindowSize=ios_SDL_SetWindowSize
       -DSDL_GetWindowSize=ios_SDL_GetWindowSize -DSDL_GL_GetDrawableSize=ios_SDL_GL_GetDrawableSize
       # controller calls: traced in glue/input_trace.c
       -DSDL_NumJoysticks=ios_SDL_NumJoysticks -DSDL_IsGameController=ios_SDL_IsGameController
       -DSDL_GameControllerOpen=ios_SDL_GameControllerOpen -DSDL_JoystickOpen=ios_SDL_JoystickOpen
       -DSDL_GameControllerGetAxis=ios_SDL_GameControllerGetAxis
       -DSDL_GameControllerGetButton=ios_SDL_GameControllerGetButton -DSDL_JoystickGetAxis=ios_SDL_JoystickGetAxis
       -DSDL_JoystickGetButton=ios_SDL_JoystickGetButton)

compile_list() {  # compile_list <objdir> <extra flags...> -- <sources...>  (parallel, skips up-to-date)
    local dir=$1; shift; local flags=(); while [ "$1" != "--" ]; do flags+=("$1"); shift; done; shift
    python3 "$IOS/compile.py" "$dir" "$CC" "${BASE[@]}" ${flags[@]+"${flags[@]}"} -- "$@"
}
GLUE=("$CC" -target $TARGET -isysroot "$SYSROOT" -c -O2 -Wall $PREFIXMAP)

echo "== runtime ($PLATFORM)"
LAUNCHER=(heap.c proc.c msvcr120.c msvcr120_stdio.c msvcr120_string.c kernel32.c kernel32_file.c undname.c
          msvcr120_concrt.c sync.c hle.c msvcr120_math.c shlwapi.c shell32.c galaxy.c steam.c wininet.c ws2_32.c
          user32.c fmod.c fmod_stub.c thread.c sdl2_stdlib.c joblog.c sched.c rt.c)
compile_list "$OBJ/rt" "${GLF[@]}" -- "${LAUNCHER[@]/#/$M4M/runtime/}" "$M4M/build/gen_all/table.c"
compile_list "$OBJ/rt" "${GLF[@]}" -- "$M4M/runtime/opengl32.c" "$M4M/build/gen_all/gl_gen.c"
compile_list "$OBJ/rt" "${GLF[@]}" "${REDIR[@]}" -- "$M4M/runtime/sdl2.c" "$M4M/build/gen_all/sdl2_gen.c"
compile_list "$OBJ/rt" -Dmain=mina4mac_main -- "$M4M/runtime/main.c"
compile_list "$OBJ/rt" -I "$D/luajit/src" -fexceptions -- "$M4M/runtime/lua51.c"

echo "== generated game code"
t0=$(date +%s)
compile_list "$OBJ/noita" -- "$M4M"/build/noita/gen/chunk*.c
compile_list "$OBJ/msvcp120" -- "$M4M"/build/msvcp120/gen/chunk*.c
echo "   $(( $(date +%s) - t0 )) s"

echo "== glue"
# gl4es's GL/gl.h maps glXXX to its gl4es_glXXX functions, so the bridge links to gl4es directly;
# glue/gl_missing.c supplies the few names gl4es lacks.
"${GLUE[@]}" -I "$DEPS/gl4es/include" "$IOS/glue/gl_missing.c" -o "$OBJ/glue/gl_missing.o"
"${GLUE[@]}" -w "$D/glue/sdl_gles_shim.c" -o "$OBJ/glue/sdl_gles_shim.o"
"${GLUE[@]}" "${SDLF[@]}" -I "$DEPS/gl4es/include" "$IOS/glue/ios_main.c" -o "$OBJ/glue/ios_main.o"
"${GLUE[@]}" -fobjc-arc "${SDLF[@]}" "$IOS/glue/scene_bridge.m" -o "$OBJ/glue/scene_bridge.o"
"${GLUE[@]}" -fobjc-arc "$IOS/glue/controls.m" -o "$OBJ/glue/controls.o"
"${GLUE[@]}" -fobjc-arc "${SDLF[@]}" "$IOS/glue/touch_overlay.m" -o "$OBJ/glue/touch_overlay.o"
"${GLUE[@]}" -fobjc-arc "$IOS/glue/launcher.m" -o "$OBJ/glue/launcher.o"
"${GLUE[@]}" -fobjc-arc "$IOS/glue/steam_ui.m" -o "$OBJ/glue/steam_ui.o"
"${GLUE[@]}" -w "$IOS/glue/unzip.c" -o "$OBJ/glue/unzip.o"
"${GLUE[@]}" "${SDLF[@]}" "$IOS/glue/input_trace.c" -o "$OBJ/glue/input_trace.o"
"${GLUE[@]}" "$IOS/glue/game_setup.c" -o "$OBJ/glue/game_setup.o"

# SteamKit2 (C#, NativeAOT static library from ../steam/spike, steam/NoitaSteam.cs): on by default; STEAMKIT=0 builds
# without Steam (the setup screen's Steam card then says so).
STEAML=()
rm -f "$OBJ/glue/steam_spike.o"
if [ "${STEAMKIT:-1}" = 1 ]; then
    if [ "$PLATFORM" = device ]; then RID=ios-arm64 SOUT=out-dev; else RID=iossimulator-arm64 SOUT=out-sim; fi
    SLIB=${STEAM_OUT:-$ROOT/steam/spike}/$SOUT/libnoitasteam.a
    NAOT=$(ls -d "$HOME"/.nuget/packages/microsoft.netcore.app.runtime.nativeaot.$RID/*/runtimes/$RID/native | tail -1)
    "${GLUE[@]}" "$IOS/glue/steam_spike.c" -o "$OBJ/glue/steam_spike.o"
    STEAML=("$SLIB" "$NAOT/libbootstrapperdll.o" "$NAOT/libRuntime.WorkstationGC.a" "$NAOT/libRuntime.VxsortDisabled.a"
        "$NAOT/libeventpipe-disabled.a" "$NAOT/libstandalonegc-disabled.a" "$NAOT/libaotminipal.a" "$NAOT/libstdc++compat.a"
        "$NAOT/libSystem.Native.a" "$NAOT/libSystem.Globalization.Native.a" "$NAOT/libSystem.IO.Compression.Native.a"
        "$NAOT/libbrotlienc.a" "$NAOT/libbrotlidec.a" "$NAOT/libbrotlicommon.a" "$NAOT/libzstd.a"
        "$NAOT/libSystem.Net.Security.Native.a" "$NAOT/libSystem.Security.Cryptography.Native.Apple.a"
        -framework Security -framework Network -framework CoreFoundation -framework GSS -lz -licucore -lc++)
    echo "== SteamKit: $SLIB"
fi

# FMOD for iOS (setup-fmod-ios.sh, the owner's own download): static libraries linked in whole, so runtime/fmod.c
# finds FMOD_* with dlsym(RTLD_DEFAULT). Without them the game runs silent (fmod_stub.c).
FMODDIR=$ROOT/deps/fmod-ios/$PLATFORM
FMODL=()
if [ -f "$FMODDIR/libfmod.a" ] && [ -f "$FMODDIR/libfmodstudio.a" ]; then
    FMODL=(-Wl,-force_load,"$FMODDIR/libfmod.a" -Wl,-force_load,"$FMODDIR/libfmodstudio.a")
    echo "== FMOD: $FMODDIR"
else
    echo "== FMOD: none ($FMODDIR): audio silent"
fi

# Simulator only: Keychain needs entitlements, which a Simulator app gets from an __entitlements section (not from
# ad-hoc codesign, which breaks the launch). The device build gets them from its signing.
SIMENT=()
if [ "$PLATFORM" = sim ]; then
    cat > "$OBJ/sim.entitlements" <<ENT
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>application-identifier</key><string>SIMTEAM000.$BUNDLE_ID</string>
<key>keychain-access-groups</key><array><string>SIMTEAM000.$BUNDLE_ID</string></array>
</dict></plist>
ENT
    SIMENT=(-Xlinker -sectcreate -Xlinker __TEXT -Xlinker __entitlements -Xlinker "$OBJ/sim.entitlements")
fi

echo "== link"
rm -rf "$APP" && mkdir -p "$APP"
"$CC" -target $TARGET -isysroot "$SYSROOT" -o "$APP/Noita" \
    "$OBJ"/noita/*.o "$OBJ"/msvcp120/*.o "$OBJ"/rt/*.o "$OBJ"/glue/*.o \
    "$D/lib/libSDL2main.a" "$D/lib/libSDL2.a" "$D/lib/libgl4es.a" "$D/lib/libluajit.a" ${FMODL[@]+"${FMODL[@]}"} ${STEAML[@]+"${STEAML[@]}"} \
    -framework UIKit -framework Foundation -framework CoreGraphics -framework QuartzCore -framework OpenGLES \
    -framework Metal -framework AVFoundation -framework AudioToolbox -framework CoreAudio -framework CoreMotion \
    -framework GameController -framework CoreHaptics -framework CoreBluetooth -framework CoreVideo \
    -framework CoreFoundation -framework UniformTypeIdentifiers -framework Security -framework CoreImage \
    ${SIMENT[@]+"${SIMENT[@]}"} -lz -liconv -lc++
# No build-machine paths in the shipped binary: debug-map entries (N_OSO/N_SO) from the .NET Steam library carry them.
xcrun strip -S "$APP/Noita"
LEAKS=$(strings -a "$APP/Noita" | grep -c "/Users/" || true)  # grep -c reads everything: no SIGPIPE under pipefail
if [ "$LEAKS" != 0 ]; then echo "build-machine paths left in the binary: $LEAKS"; exit 1; fi
python3 "$IOS/app/make_plist.py" "$IOS/app/Info.plist" "$APP/Info.plist" "$PLATFORM" "$BUILD" "$SDK"
[ -d "$IOS/build/icons" ] && cp "$IOS"/build/icons/*.png "$APP/"
rm -rf "$APP/Settings.bundle"; cp -R "$IOS/app/Settings.bundle" "$APP/"  # Settings > Noita: setup screen toggle
codesign -s - -f "$APP" >/dev/null 2>&1
echo "$APP: $(du -sh "$APP" | cut -f1)"

if [ "$PLATFORM" = device ]; then
    IPA=$OUT/Noita-b$BUILD.ipa
    rm -rf "$OUT/stage" "$IPA" && mkdir -p "$OUT/stage/Payload"
    cp -R "$APP" "$OUT/stage/Payload/"
    (cd "$OUT/stage" && zip -qry "$IPA" Payload)  # keeps directory entries (Payload/, Payload/Noita.app/)
    if strings "$APP/Noita" | grep -q "$HOME"; then echo "build-machine paths in the binary"; exit 1; fi
    if unzip -l "$IPA" | grep -qiE "\.wak|noita\.exe|\.dll"; then echo "game files in the IPA"; exit 1; fi
    echo "$IPA: $(du -h "$IPA" | cut -f1) sha256 $(shasum -a 256 "$IPA" | cut -d' ' -f1)"
fi
