# Noita for iPhone (unofficial port)

> **Unofficial fan project, not affiliated with Nolla Games or Valve.** This repository contains **no game files and no game code**. You build the app yourself on your own Mac, from **your own Steam copy of Noita**, and install it only on **your own** devices. The IPA you build contains code recompiled from your `noita.exe`, so **never share or publish it**. See [Legal](#legal).

This runs the Windows (Steam) build of **Noita** natively on iPhone and iPad. Paul Straw's [mina4mac](https://github.com/paulstraw/mina4mac) statically recompiles the game's x86 code to C, and this repository builds that C for iOS. Rendering goes through gl4es (desktop OpenGL on GLES), and the app adds touch controls, a setup screen and Steam (Workshop mods and Steam Cloud saves). There's no emulator and no Wine, and it doesn't need JIT or StikDebug: it's a normal app you install with AltStore or SideStore.

| Setup screen | Playing with touch controls |
|---|---|
| ![Setup screen](docs/screenshots/setup-ready.png) | ![Touch controls](docs/screenshots/gameplay-touch-controls.png) |

| Steam panel on the main menu | Save changed on two devices |
|---|---|
| ![Steam panel](docs/screenshots/steam-panel.png) | ![Save conflict prompt](docs/screenshots/save-conflict.png) |

## Features

- **Native speed:** recompiled game code, around 60 fps on a recent iPhone. Full-screen layouts for phone and foldable screen shapes (iPad untested).
- **Touch controls:**
  - Move stick: push up to levitate, down to eat.
  - Aim stick, with four fire modes:
    - **RING:** fire once the stick is past its inner ring.
    - **AIM:** fire whenever you aim.
    - **SEEK:** RING while you aim; with your thumb off the stick, it auto-aims at the nearest visible enemy.
    - **AUTO:** fire continuously.
  - Buttons: Kick, Throw, Use, Items, Fly, and previous/next item.
  - Menus work by tapping. A connected game controller should work too (untested).
- **Setup screen:** import your game as a zip from the Files app (iCloud Drive, a network share and so on). It's checked against the supported build, and it shows the sound and Steam status.
- **Sound:** FMOD, linked into your build from your own free fmod.com download (see [Sound](#sound-fmod)).
- **Steam:** an orange **Steam** button on Noita's main menu.
  - **Sign-in:** QR code, or password plus Steam Guard. Only the sign-in token Steam returns is kept, in the iOS Keychain; your password is never stored.
  - **Workshop mods:** downloaded automatically at the main menu. New mods arrive switched off.
  - **Steam Cloud saves, synced automatically:**
    - When Noita starts, the app compares your phone's save with Steam Cloud. If only one side changed, it uploads or downloads.
    - When you **Save & Quit**, the phone's save is uploaded.
    - If the phone and another device (a PC or Steam Deck) both changed the save since the last sync, you're asked which one to keep, and the other is kept as a backup on the phone.
    - Saves sync between your PC, Steam Deck and phone through Steam Cloud, the same way Steam does it.
- **No achievements**, and nothing posted to your Steam profile.

## What you need

- **Noita on Steam.** Only the current Steam build (Jan 25 2025, depot 881101, `noita.exe` sha256 `808d2a0a…79bd`) is supported.
- **An Apple-silicon Mac** with Xcode (iOS 27 SDK), [Homebrew](https://brew.sh), `cmake`, `ninja`, `uv`, and the .NET 11 SDK with the `ios` workload. Also whatever [mina4mac](https://github.com/paulstraw/mina4mac#readme) needs for its one-time recompile of your game.
- **Optional:** the **FMOD Engine 2.01.x for iOS**, a free download from [fmod.com](https://www.fmod.com/download) (Download › Older › 2.01). Without it, the game runs silent.
- **To install the app:** AltStore or SideStore, and somewhere private to host your AltStore source (any web server only you use, a NAS, or a private host on your LAN).

## Build it

### 1. Fork this repository and write your settings

Fork it, clone your fork onto your Mac, and create `~/.config/noita-ios/env` (it never goes into git):

```sh
NOITA_DIR="$HOME/Games/Noita"            # your Steam Noita folder (noita.exe + data/), copied from your PC
NOITA_WORKSPACE="$HOME/noita-ios-work"   # build workspace: mina4mac, dependencies, SteamKit
BUNDLE_ID=io.github.yourname.noita       # your app's bundle id
DOTNET="$HOME/.dotnet/dotnet"            # .NET 11 SDK with the ios workload
FMOD_SDK="$HOME/Downloads/fmodstudioapi20123ios-installer.dmg"   # optional: sound

# your private AltStore source (see step 4)
FEED_MODE=source
FEED_DIR=/Volumes/web/noita              # or a folder on FEED_SSH=<ssh host alias>
FEED_URL=https://noita.example.lan       # where FEED_DIR is served
```

Copy the Noita folder from your PC's Steam library (`steamapps/common/Noita`), or download the Windows build on the Mac with [SteamCMD](https://developer.valvesoftware.com/wiki/SteamCMD): `steamcmd +@sSteamCmdForcePlatformType windows +login <your account> +app_update 881100 validate +quit`.

### 2. Build once on your Mac

```sh
bash ci/prepare-workspace.sh     # one-time: mina4mac + patches + recompile of YOUR noita.exe, SDL, gl4es, SteamKit, FMOD
bash ci/build-ipa.sh 1 ~/noita-ios-out    # -> ~/noita-ios-out/Noita-0.1-b1.ipa
```

The first run takes a while, because mina4mac recompiles the whole game. Later builds take a few minutes.

### 3. Or build with GitHub Actions on your Mac

`.github/workflows/build-ipa.yml` runs on a **self-hosted runner on your own Mac**, because the build needs your game and your FMOD download, and neither may go to GitHub. The IPA never leaves your Mac: there are no artifacts, caches or releases.

1. In your fork, go to **Settings › Actions › Runners › New self-hosted runner** (macOS, ARM64). Follow GitHub's steps on your Mac, and when asked for labels, add **`noita-build`**. Install it as a service (`./svc.sh install && ./svc.sh start`).
2. The runner reads the same `~/.config/noita-ios/env`.
3. **Actions › build-ipa › Run workflow.** Enter a build number and, optionally, tick *Publish*. It runs these steps:
   1. privacy scan;
   2. tests;
   3. `prepare-workspace.sh`;
   4. build;
   5. IPA audit (right bundle id and build, device binary, no game files, no build-machine paths);
   6. publish to your private source.

Security: only people with write access can start `build-ipa`. In **Settings › Actions › General**, set "Require approval for all external contributors", so pull requests from forks can't run anything on your runner. The `checks` workflow, which runs on pushes and PRs, only uses GitHub's own runners.

### 4. Host your own private AltStore source

`ci/publish_feed.py` (the workflow's *Publish* step, or run it yourself) copies the IPA to `FEED_DIR/ipa/` and writes `FEED_DIR/source.json`. Serve that folder from a web server **only you can reach**, then add `FEED_URL/source.json` as a source in AltStore. If you already run an AltStore source that aggregates several apps, set `FEED_MODE=altrepo` and `FEED_REFRESH_CMD` instead.

**Never** use a public host (GitHub Pages, Releases, a public bucket) for the IPA.

## Use it on the phone

1. **Install** Noita from your source in AltStore.
2. **Game files:** zip your Noita folder on the Mac (right-click › Compress) and put the zip in iCloud Drive or on a share. Open Noita and tap **Import zip…**. The app unpacks it, checks the version and deletes the zip. You can also copy the folder into *Files › On My iPhone › Noita*.
3. **Sound:** the setup screen's *Sound* card says whether FMOD is built in. If it says *Not in this build*, see [Sound](#sound-fmod).
4. **Steam:** tap **Steam** on the title screen and sign in, either by scanning the QR code with the Steam app on another phone or with **Use password…** plus Steam Guard. From then on:
   - mods download by themselves at the main menu (restart Noita to load new ones; enable them in *Mods*);
   - saves sync by themselves when Noita starts and when you Save & Quit.
5. **First sync:** if your phone already has a different save, Noita asks which save to keep. Choose *Use the Steam Cloud save* to continue your PC run.
6. **Setup screen again later**, for example to import a new game version: *Settings › Noita › Show setup screen at next launch*, then close Noita from the app switcher and open it again.

Backups: replaced saves are kept in the app's `Library/Application Support/steam/save-backups` (the newest 5 phone saves and 3 cloud copies).

## Sound (FMOD)

iOS only runs code that was built into the app, so FMOD can't be added on the phone. It has to be linked when you build:

1. Create a free account at [fmod.com](https://www.fmod.com) and download **FMOD Engine › 2.01.xx › iOS** (Noita uses FMOD 2.01; newer major versions won't work).
2. Set `FMOD_SDK=/path/to/the/download` (.dmg or .zip) in `~/.config/noita-ios/env`, or run `ios/setup-fmod-ios.sh /path/to/download`.
3. Build again. The *Sound* card now shows "✓ Built into this app (FMOD)".

FMOD's licence lets you use the engine; don't redistribute the SDK, and don't commit it. Its files are blocked by the privacy scan.

## How it works

- **Game code:** mina4mac (pinned commit) lifts `noita.exe` and `msvcp120.dll` to C on your Mac. `ios/build-app.sh` compiles that C, with mina4mac's runtime, for `arm64-apple-ios`. Patches in [`ios/patches/`](ios/patches):
  - `mina4mac-mem-base`: an iOS address-space base for the 4 GB guest memory;
  - `mina4mac-undname-msvc`: Windows-identical type names, so PC saves load without the "old version" warning;
  - `mina4mac-exit-hook`: uploads the save on Save & Quit.
- **Graphics:** gl4es (desktop GL 2.1 on GLES) into an offscreen framebuffer, scaled to the screen. **Input:** an SDL virtual game controller fed by the touch overlay. **Lua:** LuaJIT, in interpreter mode.
- **Steam:** SteamKit2 3.4.0 compiled with .NET NativeAOT into a static library ([`ios/steam/NoitaSteam.cs`](ios/steam/NoitaSteam.cs)), covering sign-in, Workshop download and Steam Cloud (list, download, upload batches). Sync decisions compare the phone's save, Steam Cloud's, and a record of what both held at the last sync.
- **Engineering notes and history:** [`ios/PORT-NOTES.md`](ios/PORT-NOTES.md).

## Development

`ios/dev/` has helper scripts:

- re-signing as `<BUNDLE_ID>.dev` and installing/launching on a device over the network (`DEVICE_UDID`, `DEV_TEAM` in your settings file);
- Simulator runs (`SIM_UDID`);
- test hooks: environment variables honoured only by `.dev` bundles and the Simulator.

`bash ci/run-tests.sh` runs the offline tests. `python3 ci/privacy_scan.py .` must pass before every push. Set the `PRIVACY_DENYLIST` Actions secret to strings that must never appear, such as your name, hostnames or account names.

## Troubleshooting

- **Logs:** *Files › On My iPhone › Noita › `mina4mac.log`* (the previous launch is `mina4mac.log.1`). Logs can contain your Steam account ID, so share them privately.
- **"Couldn't unpack that zip":** the zip is incomplete or isn't the Jan 25 2025 Steam build.
- **No sound:** see [Sound](#sound-fmod).
- **Steam says it can't connect:** Noita plays offline and syncs on the next start.

## Legal

Noita © Nolla Games. Steam © Valve. This project is not affiliated with or endorsed by either. The repository holds only original code, build scripts and patches. It never contains game files, game data, game-derived (recompiled) code, FMOD files, saves or credentials, and `ci/privacy_scan.py` enforces that on every push. You may only build and use the app with your own legally obtained copy of the game, for yourself. The screenshots show the game running and are included for illustration only.

## Credits

- [mina4mac](https://github.com/paulstraw/mina4mac) by Paul Straw (MIT): the static recompiler and runtime this port is built on.
- [SDL](https://libsdl.org) (zlib), [gl4es](https://github.com/ptitSeb/gl4es) (MIT), [LuaJIT](https://luajit.org) (MIT), [SteamKit2](https://github.com/SteamRE/SteamKit) (LGPL-2.1; built from source on your Mac, so you can always relink it), and FMOD by Firelight Technologies (your own licence).
- Zip reader from the RimWorld iOS port, based on port17 by samilry (MIT).

Original code in this repository: [MIT](LICENSE).
