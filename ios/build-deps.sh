#!/usr/bin/env bash
# Build the static iOS dependencies (Apple-silicon Mac): SDL2, gl4es, LuaJIT (interpreter only), arm64.
# Usage: PLATFORM=sim|device build-deps.sh [sdl|gl4es|luajit ...]   (default PLATFORM=sim, all deps)
set -euo pipefail
[ -f "${NOITA_ENV:-$HOME/.config/noita-ios/env}" ] && . "${NOITA_ENV:-$HOME/.config/noita-ios/env}"  # local settings (README)
export PATH=/opt/homebrew/bin:$PATH
PLATFORM=${PLATFORM:-sim}
IOS=$(cd "$(dirname "$0")" && pwd)
ROOT=${NOITA_WORKSPACE:-$HOME/noita-ios-work}
DEPS=$ROOT/deps
M4M=$ROOT/mina4mac
MIN=17.0
case $PLATFORM in
sim)    SDK=iphonesimulator; MINFLAG=-mios-simulator-version-min=$MIN ;;
device) SDK=iphoneos;        MINFLAG=-miphoneos-version-min=$MIN ;;
*) echo "PLATFORM must be sim or device"; exit 1 ;;
esac
SYSROOT=$(xcrun --sdk $SDK --show-sdk-path)
PREFIXMAP="-ffile-prefix-map=$ROOT/=noita-ios/"  # no build-machine paths in __FILE__ strings
CMAKE_IOS=(-G Ninja -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT=$SDK -DCMAKE_OSX_ARCHITECTURES=arm64
           -DCMAKE_OSX_DEPLOYMENT_TARGET=$MIN -DCMAKE_BUILD_TYPE=Release "-DCMAKE_C_FLAGS=$PREFIXMAP")
OUT=$IOS/build/deps-$PLATFORM
mkdir -p "$OUT/lib" "$OUT/glue"
WANT=" ${*:-sdl gl4es luajit} "
want() { [[ "$WANT" == *" $1 "* ]]; }

if want sdl; then
    python3 "$IOS/glue/gen_sdl_rename.py" "$OUT/glue"
    B=$DEPS/build-sdl-$PLATFORM
    rm -rf "$B"
    cmake -S "$DEPS/SDL" -B "$B" "${CMAKE_IOS[@]}" -DSDL_SHARED=OFF -DSDL_STATIC=ON -DSDL_TEST=OFF \
        "-DCMAKE_OBJC_FLAGS=-include $OUT/glue/sdl_gles_rename.h $PREFIXMAP" >"$OUT/sdl-cfg.log" 2>&1
    # SDL_Renderer's GLES1/GLES2 backends link gl* directly (they'd bind to gl4es). Noita draws through opengl32,
    # not SDL_Renderer, and SDL keeps its Metal renderer, so switch those two off in the generated config.
    cfg=$(find "$B" -path "*SDL2/SDL_config.h" | head -1)
    sed -i '' -E 's/^#define SDL_VIDEO_RENDER_OGL_ES2? 1$/\/* & (off: noita-ios) *\//' "$cfg"
    cmake --build "$B" >"$OUT/sdl-build.log" 2>&1
    cp "$B/libSDL2.a" "$B/libSDL2main.a" "$OUT/lib/"
    ln -sfn "$(dirname "$cfg")" "$OUT/sdl-config"
    # The view code must reference only the renamed (real GLES) functions.
    if nm "$OUT/lib/libSDL2.a" 2>/dev/null | grep -E " U _gl[A-Z]" | sort -u | grep .; then
        echo "SDL still references gl* directly (would bind to gl4es)"; exit 1
    fi
    echo "sdl ok"
fi

if want gl4es; then
    (cd "$DEPS/gl4es" && git checkout -q -- . && for p in "$IOS"/patches/gl4es-*.patch; do git apply "$p"; done)
    B=$DEPS/build-gl4es-$PLATFORM
    rm -rf "$B" "$DEPS/gl4es/lib"
    cmake -S "$DEPS/gl4es" -B "$B" "${CMAKE_IOS[@]}" -DNOX11=ON -DNOEGL=ON -DSTATICLIB=ON -DNO_GBM=ON \
        >"$OUT/gl4es-cfg.log" 2>&1
    cmake --build "$B" >"$OUT/gl4es-build.log" 2>&1
    cp "$DEPS/gl4es/lib/libGL.a" "$OUT/lib/libgl4es.a"
    echo "gl4es ok"
fi

if want luajit; then
    # Interpreter only (iOS forbids JIT on device; same in the Simulator for parity). LuaJIT forces LJ_NO_UNWIND
    # on every iOS target; mina4mac's Lua bridge needs external unwinding (Lua errors unwind through guest frames,
    # whose cleanups restore guest state), so patches/luajit-ios-unwind.patch adds an arm64-only opt-in.
    rm -rf "$OUT/luajit" && rsync -a --exclude .git "$M4M/third_party/luajit/" "$OUT/luajit/"
    (cd "$OUT/luajit" && patch -p1 -s < "$IOS/patches/luajit-ios-unwind.patch")
    CC_DIR=$(dirname "$(xcrun --sdk $SDK --find clang)")
    FLAGS="-DLUAJIT_IOS_UNWIND -DLUAJIT_UNWIND_EXTERNAL"
    make -C "$OUT/luajit" -j"$(sysctl -n hw.ncpu)" DEFAULT_CC=clang HOST_CC="clang" CROSS="$CC_DIR/" \
        TARGET_FLAGS="-arch arm64 -isysroot $SYSROOT $MINFLAG" TARGET_SYS=iOS \
        XCFLAGS="$FLAGS $PREFIXMAP" BUILDMODE=static amalg >"$OUT/luajit-build.log" 2>&1
    cp "$OUT/luajit/src/libluajit.a" "$OUT/lib/"
    # Check what the target compiler actually decides, not just which flags were passed.
    defs=$(xcrun --sdk $SDK clang -arch arm64 -isysroot "$SYSROOT" $MINFLAG $FLAGS -dM -E -x c "$OUT/luajit/src/lj_arch.h")
    grep -q "define LJ_UNWIND_EXT 1" <<<"$defs" || { echo "luajit: external unwinding not enabled"; exit 1; }
    grep -q "define LJ_HASJIT 0" <<<"$defs" || { echo "luajit: JIT unexpectedly enabled"; exit 1; }
    grep -q "define LJ_TARGET_IOS 1" <<<"$defs" || { echo "luajit: not an iOS target"; exit 1; }
    echo "luajit ok"
fi
ls -la "$OUT/lib"
