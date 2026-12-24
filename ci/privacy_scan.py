#!/usr/bin/env python3
"""ci/privacy_scan.py [root]: privacy + no-game-redistribution gate for this repository.

Fails (exit 1) on personal data, credentials, private infrastructure, game files, game-derived code (mina4mac's
generated C) or FMOD SDK files. Scans git-tracked files when root is a git work tree, else all files.
Owner-specific strings come from PRIVACY_DENYLIST (newline-separated, e.g. a CI secret), so the repo itself never
has to name what it must not contain.
"""
import os, re, subprocess, sys

ROOT = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else ".")
GENERIC = [
    (r"7656119\d{10}", "SteamID64"),
    (r"(?i)/Users/(?!Shared/)[a-z0-9_.-]+/", "macOS home path"),
    (r"(?i)/home/[a-z0-9_.-]+/", "Linux home path"),
    (r"\b10\.\d{1,3}\.\d{1,3}\.\d{1,3}\b", "private IPv4 (10/8)"),
    (r"\b192\.168\.\d{1,3}\.\d{1,3}\b", "private IPv4 (192.168/16)"),
    (r"\b172\.(1[6-9]|2\d|3[01])\.\d{1,3}\.\d{1,3}\b", "private IPv4 (172.16/12)"),
    (r"\b0000[0-9A-F]{4}-[0-9A-F]{16}\b", "iPhone UDID"),
    (r"\bgh[pousr]_[A-Za-z0-9]{30,}\b", "GitHub token"),
    (r"\bgithub_pat_[A-Za-z0-9_]{40,}\b", "GitHub fine-grained token"),
    (r"-----BEGIN [A-Z ]*PRIVATE KEY-----", "private key"),
    (r"\bAKIA[0-9A-Z]{16}\b", "AWS key"),
    (r"(?i)eyJ[a-z0-9_-]{20,}\.eyJ[a-z0-9_-]{20,}\.", "JWT / Steam refresh token"),
    (r"[A-Za-z0-9._%+-]+@(gmail|icloud|me|outlook|hotmail|yahoo)\.com", "personal e-mail"),
]
GAME_FILE = re.compile(r"(?i)(\.wak|\.exe|\.dll|\.bank|\.ipa|\.salakieli|_petri)$|(^|/)(gen_all|gen)/|(^|/)Nolla_Games_Noita/"
                       r"|(^|/)libfmod[a-z]*\.(a|dylib)$|(^|/)fmod(_studio)?(_common|_errors|_output|_codec|_dsp)?\.h(pp)?$"
                       r"|(^|/)data/(scripts|biome|entities|materials\.xml)")
# mina4mac output: lifted x86 functions (e.g. "void f_00401000(CPU *c)") must never be committed.
GENERATED = re.compile(r"(?m)^\s*(static\s+)?void\s+f_00[0-9a-f]{6}\s*\(\s*CPU\s*\*")
SKIP_DIRS = {".git", "bin", "obj", "build"}
deny = [l.strip() for l in os.environ.get("PRIVACY_DENYLIST", "").splitlines() if l.strip()]

def files():
    try:
        out = subprocess.check_output(["git", "-C", ROOT, "ls-files", "-z"], stderr=subprocess.DEVNULL)
        return [f for f in out.decode().split("\0") if f]
    except Exception:
        res = []
        for d, ds, fs in os.walk(ROOT):
            ds[:] = [x for x in ds if x not in SKIP_DIRS]
            res += [os.path.relpath(os.path.join(d, f), ROOT) for f in fs]
        return res

problems = []
for rel in files():
    path = os.path.join(ROOT, rel)
    if not os.path.isfile(path):
        continue
    if GAME_FILE.search(rel):
        problems.append((rel, 0, "game/FMOD/generated file"))
        continue
    data = open(path, "rb").read()
    if b"\0" in data[:8192]:  # binary (screenshots): only the denylist applies
        for d in deny:
            if d.encode() in data:
                problems.append((rel, 0, "denylisted string in a binary file"))
        continue
    text = data.decode("utf-8", "replace")
    if rel != "ci/privacy_scan.py" and GENERATED.search(text):
        problems.append((rel, 0, "mina4mac generated code"))
    for n, line in enumerate(text.splitlines(), 1):
        if rel == "ci/privacy_scan.py":
            continue
        for pat, what in GENERIC:
            if re.search(pat, line):
                problems.append((rel, n, what))
        low = line.lower()
        for d in deny:
            if d.lower() in low:
                problems.append((rel, n, "denylisted string"))

for rel, n, what in problems:
    print(f"{rel}:{n}: {what}")  # never print the matched text itself
print(f"privacy scan: {len(problems)} problem(s), {len(deny)} denylist entries")
sys.exit(1 if problems else 0)
