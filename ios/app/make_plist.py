#!/usr/bin/env python3
"""make_plist.py <template> <out> <sim|device> <build> <sdk>: Info.plist for the target platform.

Device builds get the platform and DT* SDK keys an Xcode build would write (AltStore and iOS read them), and both
get CFBundleVersion = build. Text edits keep the template's formatting.
"""
import os
import subprocess
import sys

tpl, out, platform, build, sdk = sys.argv[1:6]
s = open(tpl).read().replace("$(BUNDLE_ID)", os.environ.get("BUNDLE_ID", "io.github.noita-ios-port.noita"))
s = s.replace("<key>CFBundleVersion</key>\n\t<string>1</string>", f"<key>CFBundleVersion</key>\n\t<string>{build}</string>")
assert f"<string>{build}</string>" in s
if platform == "device":
    s = s.replace("<string>iPhoneSimulator</string>", "<string>iPhoneOS</string>")
    ver = subprocess.run(["xcrun", "--sdk", sdk, "--show-sdk-version"], capture_output=True, text=True).stdout.strip()
    build_ver = subprocess.run(["xcrun", "--sdk", sdk, "--show-sdk-build-version"], capture_output=True, text=True).stdout.strip()
    xc = subprocess.run(["xcodebuild", "-version"], capture_output=True, text=True).stdout.split()
    xcode = xc[1].replace(".", "").ljust(4, "0") if len(xc) > 1 else ""
    dt = {"DTPlatformName": "iphoneos", "DTPlatformVersion": ver, "DTSDKName": f"iphoneos{ver}",
          "DTSDKBuild": build_ver, "DTXcode": xcode, "DTCompiler": "com.apple.compilers.llvm.clang.1_0"}
    keys = "".join(f"\t<key>{k}</key>\n\t<string>{v}</string>\n" for k, v in dt.items())
    s = s.replace("</dict>\n</plist>", keys + "</dict>\n</plist>")
open(out, "w").write(s)
