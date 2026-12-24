# Noita on iOS (private per-user build of mina4mac)

Status, build 12 (2026-12-24; build 11 reviewed FAIL, never published):
- steam/NoitaSteam.cs (SteamKit2 3.4.0 NativeAOT, adapted from the RimWorld port): sign-in (QR, password + Steam
  Guard), TryAnotherCM handled as a server move (a waiting password sign-in survives), Workshop subscriptions ->
  depot manifest/chunks -> Documents/noita/mods/<mod_id.txt name or workshop_<id>>, .workshop marker, replace with
  rollback, never overwrites an unmarked folder. rd.xml (gen_rdxml.py) now also has EnumSerializer.Create*<TEnum>
  and StructValueChecker/TypeHelper<T> directives (both failed on device without them).
- glue/steam_ui.m: Keychain item (AfterFirstUnlockThisDeviceOnly), Steam card for the setup screen, and a Steam
  button on Noita's main menu (game_setup.c ios_menu_watch: no run reporting, or the world stopped unpaused) that opens
  the card as an overlay view (presenting a view controller over SDL's started a run on the title screen: dev-mods4).
  Test hooks NOITA_STEAM_SHEET / NOITA_STEAM_AUTOSYNC: Simulator or a bundle id ending in .dev only.
- Build 12 fixes from the build 11 review: only token-invalid results (InvalidPassword, AccessDenied, Expired,
  Revoked, ...) drop the stored login, transient ones keep it (retry with backoff, counter reset on connect);
  Keychain delete is taken before a new sign-in and never while one is pending; memset_s on the token buffer;
  1 GB caps on Workshop depot/zip downloads. Steam Cloud save download (NoitaSteam.cs CloudGetSave + steam_ui.m
  ios_steam_apply_cloud_save) is in the code but its button shows only in the dev bundle.
- Cloud evidence (dev build): b12/dev-cloud4 (1072 cloud files listed), b12-cloudget1 (save00 423 files staged,
  checksums verified, then discarded); Simulator cloudapply1/3/4, cloudcont1 (swap-in with backup; the menu
  offers Continue; Noita warns the cloud run is from an older version: its world files date from Nov 2024).
- Device evidence: evidence/b11/dev-mods3 (16 installed), dev-mods4..8, dev-modsmenu3, dev-title2, signin-note.txt.

Status, build 10 (2026-12-24):
- SEEK keeps the ring (touch_overlay.m); ring drawn brighter in SEEK. Device b10-seek1: trigger 32767 past the ring,
  0 inside, ring visible. (Build 9's device IPA predates this change: always check strings in the built binary.)
- ios_main.c: SDL_JoystickUpdate() each frame; input_trace.c timestamps + JoystickGetButton.
- app/Settings.bundle: "Show setup screen at next launch" (noita-ios.showSetup, one-shot). Sim settoggle verified.
- launcher.m: mods/ created in the new copy, .noita-old kept unless every mod moved.

Status, build 9 (2026-12-23):
- glue/launcher.m: native setup screen before the game when no game folder is found (NOITA_LAUNCHER=1 forces it):
  zip import via UIDocumentPicker, unpacked off the main thread with progress (glue/unzip.c = the RimWorld port's
  zip reader, MIT), noita.exe SHA-256 check, atomic-ish placement into Documents/noita keeping mods/, deletes a zip
  that sat in Documents. Test hooks NOITA_LAUNCHER_ZIP (path or Documents-relative), NOITA_LAUNCHER_AUTOPLAY.
  Device: layout (dev-launcher1), full 1.5 GB import -> game (dev-import1, before zip deletion was added).
  Simulator (sim-launcher-test.sh): first run without game files, Documents zip import + deletion. Files picker untried.
- Build 8 controls confirmed by the owner (real touches, app switching).

Status, build 8 (2026-12-23):
- Fix: SDL could set window focus during the game's startup and the game missed FOCUS_GAINED: controller
  opened, never polled (evidence/b8: b7-ctl1/2, b7-ctl-stub, b7-ctl-nomod and the build 6 binary b6-recheck
  all read nothing). ensure_focus() now replays focus (lost+gained) 30 frames after the app becomes active,
  and after each return from the background. b8-focus1/2: reads and inventory open.

Status, build 7 (2026-12-23):
- FMOD 2.01.23 iOS linked (setup-fmod-ios.sh); owner heard audio on the Duo.
- Missing-floor fix: game_setup.c writes mods/noita_ios/magic.xml (VIRTUAL_RESOLUTION_X/Y scaled from 427x242
  by the fitted window), added by the mod via ModMagicNumbersFileAdd. Duo unfolded screenshot (b7 floor3) and
  Duo cover shape in the Simulator (magic1): terrain to the bottom edge.
- touch_overlay.m compact corner-anchored layout; SEEK fire mode (mod: nearest on-screen enemy with a clear
  RaytraceSurfaces line; app aims/fires). Device log: targets seen/lost, RT follows (b7 seek2).
- ios_fix_orientation(): portrait drawable at a cover-screen launch re-requests landscape (not yet seen firing).
- steam/: SteamKit2 NativeAOT spike, not in this build (STEAMKIT=1 only).

Status, build 6 (2026-12-23, iOS 27.2 SDK; on the iPhone Duo via the NOITA_TOUCH_SCRIPT test hook, not real fingers):
- Fix: SDL never gave the window input focus when the app launched straight into the foreground, and Noita
  reads controllers only with focus (opened, never polled). ios_main.c ensure_focus() calls SDL's internal
  SDL_SetKeyboardFocus while the scene is foreground-active. Build 5's pad was most likely dead (inferred);
  build 4's pad test ran in a launch that became active after the window existed (evidence/device/pad5 log), and
  re-running the build 4 binary on a normal launch read no controller input (evidence/b6/b4-recheck; diag3-5 = pre-fix
  build 6 code, same result; focus1 = the fix, polled at once).
- glue/touch_overlay.m: app-drawn controls as an SDL virtual game controller (Noita's pad bindings): move stick
  (up = LT levitate, far down = down/eat), aim stick (>= 0.6 past the game's 0.5 threshold), fire modes RING /
  AIM / AUTO (AUTO holds RT and the last aim), Kick B, Throw Y, Use A, Items Back, Fly LT, LB/RB, Start; 100 ms
  minimum press; haptics. Hidden in menus; Items only in the inventory (mod reads InventoryGuiComponent.mActive).
  NOITA_TOUCH=apple keeps GCVirtualController. Verified: move and aim axes read; RT read in RING (past the ring only, touch3), AIM (light push inside the ring,
  aim1) and AUTO (log), AUTO firing (screenshot),
  Items opens the inventory with Items-only controls (screenshot). Not verified: real fingers, Kick/Throw/Use/
  Fly/LB/RB effects, physical controllers.

Status, build 5 (2026-12-23, iOS 27.2 SDK; smoke-run on the iPhone Duo inner screen: 1280x900 edge to edge,
  pad hidden at the main menu and drawn in the world, 60 fps, ~900 MB; menus driven by scripted clicks):
- Full screen: glue/game_setup.c sets config.xml's window/backbuffer/internal size to the screen's shape (at least
  1280x720). Simulator screenshots: Duo outer shape 1280x880 (menus, pause menu; gameplay from a run with the same size set
  by hand) and iPhone 17 Pro 1564x720 (menus, gameplay), edge to edge with the HUD in the corners.
- On-screen pad hides in menus, via the noita_ios mod (world frames / pause state -> mina4mac_telemetry). Runs show
  "Mods used: yes". Simulator, from the log (the pad itself isn't drawn reliably there): hidden at the main menu (the app's startup
  flag; mods don't run at the title screen), shown in the world, hidden in the pause menu.
- Gestures: 3 fingers = Escape (pause/back), 4 = Tab (inventory), 2 = flip pad visibility. GCVirtualController
  throws at init with Menu/Options buttons (iOS 27.2), hence gestures. Escape verified in the Simulator via the same
  key path (SDL_SendKeyboardKey); real multi-finger taps not performed.
- FMOD for iOS: setup-fmod-ios.sh + build-app.sh link it statically when present; runtime/fmod.c (patch) uses the
  linked symbols. Ambient AVAudioSession. Not built with FMOD yet (owner download needed): silent.
Build 4 (on the iPhone Duo, iOS 27.4): gameplay at 60 fps, ~900 MB; controls verified through SDL's game-controller
  path with a scripted SDL virtual pad. Touch-to-mouse taps implemented, not exercised.

Device history: build 1 mmap hint ignored (got 0x7000000000); build 2 0x400004000 inside a reserved region; build 3
0x7000004000 granted. Build 4: SDL's accelerometer-as-joystick off (it took joystick slot 0 and the game then read no controller at all:
confirmed on the Duo by re-enabling it), on-screen pad toggle, input tracing (capped) and 5 s fps/memory stats in the log.

The app contains code recompiled from the owner's own `noita.exe` by upstream
[mina4mac](https://github.com/paulstraw/mina4mac) (MIT, pinned f967323, supports Steam build sha256 808d2a0a...).
It is a private per-user build: never distribute the app or IPA. Game data is not in the app; the owner copies
their own Noita folder into it. Generated C and game files never enter git.

## Build (Apple-silicon Mac, Xcode 27.2)
1. Upstream Mac build first (produces the generated C): `tools/package_app.sh <Steam Noita folder>` in mina4mac,
   then apply `patches/mina4mac-mem-base.patch` to the mina4mac checkout.
2. Layout: `$NOITA_WORKSPACE/{mina4mac,deps/{SDL,gl4es}}` (ci/prepare-workspace.sh) (SDL `release-2.32.10`, gl4es `afa2a346`).
3. `./make-icons.sh` (icons from the owner's `data/icon.bmp`), then for each platform:
   `PLATFORM=sim ./build-deps.sh && PLATFORM=sim ./build-app.sh` and
   `PLATFORM=device ./build-deps.sh && PLATFORM=device BUILD=<n> ./build-app.sh` (writes `build/device/Noita-b<n>.ipa`
   and refuses to package if the binary holds build-machine paths or the IPA holds game files).
4. `./sim-run.sh <tag> <seconds> ["MINA4MAC_CLICKS=t:x,y;..."]`: dedicated "Noita Test iPhone" Simulator, game folder
   APFS-cloned into the app container, screenshot + log (+ crash reports from that run) in `build/evidence/<tag>/`.
   Clicks are game-window pixels (1280x720): release-notes Ok 84,661; New Game 639,352; first mode 445,250;
   clicks at 640,360 skip the intro.

## Install on the phone
Install from the private AltStore source. Then copy the Noita game folder (Steam, Windows depot, build Jan 25 2025:
the folder with `noita.exe` and `data/`) into the app: Mac Finder > iPhone > Files > drag the folder onto Noita
(or Files app > On My iPhone > Noita). The app finds it anywhere up to two levels below its Documents folder.
Log: On My iPhone > Noita > `mina4mac.log` (previous launch: `mina4mac.log.1`).

## What changed relative to upstream, and why
Upstream runtime sources are compiled unchanged except `cpu.h` (one `#ifndef`); everything else is glue, shims or
dependency patches.

| Change | Why |
|---|---|
| `build-app.sh`: same generated C and runtime, `-target arm64-apple-ios17.0[-simulator]` | iOS SDK instead of macOS |
| `patches/mina4mac-mem-base.patch` + device `-DMEM_HOST_BASE=0x7000004000ull` | Upstream maps the 4 GB guest space at 0x2000_0000_4000 (32 TiB), outside an iOS app's address space. On an iPhone (iOS 27.4) mmap hints are ignored (build 1 got 0x7000000000) and 0x2f4000000-0xfc0000000 is one reserved region (build 2's 0x400004000 failed with no space), so the device build uses 0x7000004000 and rt.c maps it with `vm_allocate(VM_FLAGS_FIXED)` (never overwrites). On failure the log lists the task's address limits, every region and which candidate bases are free. Simulator keeps upstream's value |
| `shim/OpenGL/*.h` | iOS has no desktop GL/CGL headers; desktop GL comes from gl4es, "context current" from SDL |
| gl4es (desktop GL 2.1 / GLSL 110 to GLES) | Noita uses ~50 legacy GL 2.1 calls (upstream glsurvey); iOS only has GLES. gl4es's headers map glXXX to gl4es_glXXX on Apple, so the bridge links straight to it |
| `patches/gl4es-darwin-alias.patch` | Two `__attribute__((alias))` uses Darwin doesn't support |
| `patches/gl4es-ios-mainfbo.patch` (`gl4es_setMainFBO`) | iOS has no default framebuffer object; "framebuffer 0" must be a real FBO |
| `glue/gl_missing.c` | 14 GL 3.x names gl4es lacks: fence sync forwarded to GLES `APPLE_sync`; others logged no-ops |
| SDL built with `glue/sdl_gles_rename.h` (generated) and its GLES1/2 renderers off | SDL's UIKit view must call real GLES for its own framebuffer; Noita doesn't use SDL_Renderer |
| `glue/ios_main.c`: game window = offscreen FBO of the size the game asks for (1280x720), scaled into the view at swap | The game sets its viewport from its configured size and never reads the real one back; on iOS it drew zoomed into a corner. Also rebinds SDL's view renderbuffer before presenting (SDL presents whatever is bound) |
| `glue/ios_main.c`: touch-to-mouse event filter | SDL's touch-synthesized mouse events are in view points; the game wants window pixels. Letterbox taps clamp to the picture edge |
| `glue/ios_main.c`: game-folder finder + message box | Owner-supplied files; tells the user what to copy if missing |
| `glue/controls.m`: Apple `GCVirtualController` | On-screen gamepad that SDL sees as a controller, so Noita's own controller mode works (Noita switches to gamepad mode on the first button press); hides while a physical controller is connected; two-finger tap hides/shows it |
| `SDL_HINT_ACCELEROMETER_AS_JOYSTICK=0` (glue/ios_main.c) | SDL on iOS otherwise exposes the accelerometer as joystick 0, ahead of the on-screen pad |
| `glue/input_trace.c` (REDIR of SDL joystick/controller calls) | Logs what controllers the game sees and opens; capped at 200 lines |
| `NOITA_PAD_SCRIPT` test hook (glue/ios_main.c) | Env-only: attaches an SDL virtual controller and replays axis/button/pad-toggle steps, so device runs can test controls; inert without the variable |
| `glue/game_setup.c` | Screen-shaped config.xml (NOITA_FIT_SCREEN=0 skips), noita_ios mod install + enable (NOITA_IOS_MOD=0 skips), menu watcher for the pad |
| `setup-fmod-ios.sh`, FMOD link in build-app.sh, `runtime/fmod.c` patch | iOS FMOD is static libraries; the game's FMOD bridge finds the linked symbols instead of dlopening dylibs |
| `glue/touch_overlay.m` | Custom touch controls (SDL virtual controller, fire modes, NOITA_TOUCH_SCRIPT test hook) |
| `dev-install.sh`, `dev-run.sh` | Re-sign as <BUNDLE_ID>.dev, install/launch on a test device over the network, screenshot the active display, pull the log |
| `glue/scene_bridge.m` (from the Balatro port) + `UIApplicationSceneManifest` | iOS 27 SDK apps must adopt UIScene or are killed at launch; SDL 2.32 predates it. Logs scene lifecycle |
| `patches/luajit-ios-unwind.patch` (`LUAJIT_IOS_UNWIND`), JIT off | LuaJIT forces no-unwind on iOS; mina4mac's Lua bridge relies on external unwinding to restore guest state. arm64 iOS has the same unwinder as macOS. No JIT, so no StikDebug/JIT setup is needed |
| `main.c` built with `-Dmain=mina4mac_main`; log at `Documents/mina4mac.log` | SDL2main owns `main` on iOS |
| `-ffile-prefix-map` everywhere | No build-machine paths in the binary |

## Known limits
- Simulator GLES is Apple's CPU rasterizer (`GLRendererFloat`): 2-4 fps there; not representative of devices.
  Lowering `internal_size` in config.xml speeds it up but breaks Noita's UI layout; don't.
- gl4es warns `GL_PIXEL_PACK_BUFFER` unhandled (no visible effect so far).
- Device: tested only on an iPhone Duo (iOS 27.4); long sessions, heat and other models are untested.
- `compile.py` records each object's compile command (`.o.cmd`), so flag changes such as the guest base rebuild.
