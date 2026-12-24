#!/usr/bin/env python3
"""ci/publish_feed.py <ipa> <build> [--notes TEXT]: publish a built IPA to YOUR OWN private AltStore source.

Never publish to a public place: the IPA contains code recompiled from your noita.exe. Settings (env / settings file):
  FEED_MODE    source   write <FEED_DIR>/source.json + <FEED_DIR>/ipa/<ipa> (any private static web server)
               altrepo  copy <ipa> into <FEED_DIR>/ipa/ (older Noita IPAs moved to <FEED_DIR>/../backups), then run
                        FEED_REFRESH_CMD (e.g. a feed aggregator) — for an existing multi-app source
  FEED_DIR     folder on this machine, or on FEED_SSH (an ssh host alias) when set
  FEED_URL     public base URL of FEED_DIR (source mode: download links; both modes: verification of source.json)
  FEED_SOURCE_URL  URL of the source.json to verify (default FEED_URL/source.json)
  BUNDLE_ID    must match the IPA
"""
import argparse, datetime, hashlib, json, os, plistlib, shlex, subprocess, sys, urllib.request, zipfile

ap = argparse.ArgumentParser()
ap.add_argument("ipa"); ap.add_argument("build"); ap.add_argument("--notes", default="")
a = ap.parse_args()
env = os.environ.get
mode, fdir, ssh = env("FEED_MODE", "source"), env("FEED_DIR"), env("FEED_SSH", "")
url = (env("FEED_URL") or "").rstrip("/")
if not fdir:
    sys.exit("FEED_DIR is not set: nothing to publish to")
name = os.path.basename(a.ipa)
sha = hashlib.sha256(open(a.ipa, "rb").read()).hexdigest()
with zipfile.ZipFile(a.ipa) as z:
    info = plistlib.loads(z.read("Payload/Noita.app/Info.plist"))
bundle, ver = info["CFBundleIdentifier"], info["CFBundleShortVersionString"]
assert str(info["CFBundleVersion"]) == a.build, "build number mismatch"

def run(cmd):  # on FEED_SSH when set
    full = ["ssh", ssh, cmd] if ssh else ["bash", "-c", cmd]
    subprocess.run(full, check=True)

def put(src, dst):
    if ssh:
        subprocess.run(["scp", "-q", src, f"{ssh}:{dst}"], check=True)
    else:
        subprocess.run(["cp", src, dst], check=True)

q = shlex.quote
run(f"mkdir -p {q(fdir + '/ipa')}")
put(a.ipa, f"{fdir}/ipa/.{name}.part")
if mode == "altrepo":
    bk = q(env("FEED_BACKUP_DIR")) if env("FEED_BACKUP_DIR") else '"$HOME/noita-feed-backups"'  # outside the feed
    run(f"cd {q(fdir + '/ipa')} && mkdir -p {bk} && for f in Noita-*.ipa; do [ -e \"$f\" ] && [ \"$f\" != {q(name)} ] && mv \"$f\" {bk}/; done; "
        f"mv .{q(name)}.part {q(name)}")
    if env("FEED_REFRESH_CMD"):
        subprocess.run(["bash", "-c", env("FEED_REFRESH_CMD")], check=True)
elif mode == "source":
    if not url:
        sys.exit("source mode needs FEED_URL (where FEED_DIR is served)")
    run(f"cd {q(fdir + '/ipa')} && mv .{q(name)}.part {q(name)}")
    src = {
        "name": env("FEED_NAME", "Noita (private build)"), "identifier": bundle + ".source",
        "apps": [{
            "name": "Noita", "bundleIdentifier": bundle, "developerName": "Nolla Games (game) / noita-ios-port",
            "subtitle": f"Private build {a.build}", "localizedDescription":
                "Your own private build of the Noita iOS port. Do not share: it contains code recompiled from your copy of noita.exe.",
            "tintColor": "D9813B",
            "versions": [{"version": ver, "buildVersion": a.build, "date": datetime.date.today().isoformat(),
                          "localizedDescription": a.notes or f"Build {a.build}", "downloadURL": f"{url}/ipa/{name}",
                          "size": os.path.getsize(a.ipa), "sha256": sha, "minOSVersion": "17.0"}],
        }],
    }
    tmp = a.ipa + ".source.json"
    json.dump(src, open(tmp, "w"), indent=2)
    put(tmp, f"{fdir}/source.json")
else:
    sys.exit(f"FEED_MODE {mode}: expected source or altrepo")

check = env("FEED_SOURCE_URL") or (url + "/source.json" if url else "")
if check:
    d = json.load(urllib.request.urlopen(check, timeout=30))
    app = next((x for x in d.get("apps", []) if x.get("bundleIdentifier") == bundle), None)
    vers = (app or {}).get("versions", [])
    ok = any(str(v.get("buildVersion")) == a.build and v.get("sha256", sha) == sha for v in vers)
    print(f"{check}: build {a.build} {'listed' if ok else 'NOT listed'}")
    sys.exit(0 if ok else 1)
print(f"published {name} (sha256 {sha})")
