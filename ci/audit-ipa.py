#!/usr/bin/env python3
"""ci/audit-ipa.py <ipa> <build> [bundle id]: release gate for a built IPA.

Fails unless: the bundle id / CFBundleVersion are the expected ones, it is an iPhoneOS arm64 build, it contains no
game files (Noita data, executables, DLLs, FMOD banks) and no build-machine paths (/Users/..., /home/...) anywhere.
"""
import os, plistlib, re, subprocess, sys, tempfile, zipfile

ipa, build = sys.argv[1], sys.argv[2]
bundle = sys.argv[3] if len(sys.argv) > 3 else os.environ.get("BUNDLE_ID", "io.github.noita-ios-port.noita")
GAME = re.compile(r"(?i)(\.wak|\.exe|\.dll|\.bank|\.salakieli|\.bin_petri)$|(^|/)data/|(^|/)Nolla_Games_Noita/")
HOME = re.compile(rb"/(Users|home)/[A-Za-z0-9_.-]+/")
fails = []

with zipfile.ZipFile(ipa) as z:
    names = z.namelist()
    apps = sorted({n.split("/")[1] for n in names if n.startswith("Payload/") and n.count("/") >= 2})
    if apps != ["Noita.app"]:
        fails.append(f"expected one Payload/Noita.app, found {apps}")
    for n in names:
        if GAME.search(n):
            fails.append(f"game file in the IPA: {n}")
        if not n.endswith("/") and HOME.search(z.read(n)):
            fails.append(f"build-machine path inside {n}")
    info = plistlib.loads(z.read("Payload/Noita.app/Info.plist"))
    if info.get("CFBundleIdentifier") != bundle:
        fails.append(f"CFBundleIdentifier {info.get('CFBundleIdentifier')} != {bundle}")
    if str(info.get("CFBundleVersion")) != str(build):
        fails.append(f"CFBundleVersion {info.get('CFBundleVersion')} != {build}")
    if info.get("DTPlatformName") != "iphoneos":
        fails.append(f"DTPlatformName {info.get('DTPlatformName')} (expected iphoneos)")
    with tempfile.TemporaryDirectory() as t:
        b = os.path.join(t, "Noita")
        open(b, "wb").write(z.read("Payload/Noita.app/Noita"))
        archs = subprocess.run(["lipo", "-archs", b], capture_output=True, text=True).stdout.split()
        if archs != ["arm64"]:
            fails.append(f"binary architectures {archs} (expected arm64)")
        plat = subprocess.run(["xcrun", "vtool", "-show-build", b], capture_output=True, text=True).stdout
        if "platform IOS" not in plat or "IOSSIMULATOR" in plat:
            fails.append("binary is not an iOS device build")

print(f"{ipa}: {len(names)} entries, {bundle} build {build}")
for f in fails:
    print("FAIL:", f)
sys.exit(1 if fails else 0)
