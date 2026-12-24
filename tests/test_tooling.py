"""Offline tests for the release tooling (no game files, no network, no Mac needed)."""
import json, os, plistlib, subprocess, sys, tempfile, unittest, zipfile

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCAN = os.path.join(REPO, "ci", "privacy_scan.py")
PUBLISH = os.path.join(REPO, "ci", "publish_feed.py")


def scan(files, deny=""):
    with tempfile.TemporaryDirectory() as d:
        for rel, body in files.items():
            p = os.path.join(d, rel)
            os.makedirs(os.path.dirname(p), exist_ok=True)
            open(p, "wb").write(body if isinstance(body, bytes) else body.encode())
        env = dict(os.environ, PRIVACY_DENYLIST=deny)
        r = subprocess.run([sys.executable, SCAN, d], capture_output=True, text=True, env=env)
        return r.returncode, r.stdout


class PrivacyScan(unittest.TestCase):
    def test_clean_tree_passes(self):
        code, out = scan({"ios/glue/a.m": "int x = 1; // nothing personal\n"})
        self.assertEqual(code, 0, out)

    def test_catches_personal_and_private_data(self):
        cases = {
            # built at run time so this file itself stays clean for the scanner
            "a.sh": "cd /" + "Users/someone/project\n",
            "b.sh": "DUO=" + "0000" + "8160-0012345678901234\n",
            "c.sh": "HOST=" + "10." + "1.2.3\n",
            "d.txt": "steam " + "7656119" + "8012345678\n",
        }
        for rel, body in cases.items():
            code, out = scan({rel: body})
            self.assertEqual(code, 1, rel)
            self.assertNotIn(body.strip().split()[-1], out, "the scanner must not echo what it found")

    def test_catches_game_files_and_generated_code(self):
        for rel in ["data.wak", "noita.exe", "x/msvcp120.dll", "gen_all/table.c", "deps/libfmodstudio.a", "Noita-0.1-b1.ipa"]:
            self.assertEqual(scan({rel: "x"})[0], 1, rel)
        self.assertEqual(scan({"lifted.c": "void f_00401000(CPU *c) { }\n"})[0], 1)

    def test_denylist(self):
        self.assertEqual(scan({"a.md": "built by Alice Example\n"}, deny="alice example")[0], 1)
        self.assertEqual(scan({"shot.png": b"\x89PNG\0\0 alice example"}, deny="alice example")[0], 1)


def fake_ipa(path, bundle="io.github.noita-ios-port.noita", build="7"):
    info = {"CFBundleIdentifier": bundle, "CFBundleVersion": build, "CFBundleShortVersionString": "0.1"}
    with zipfile.ZipFile(path, "w") as z:
        z.writestr("Payload/Noita.app/Info.plist", plistlib.dumps(info))
        z.writestr("Payload/Noita.app/Noita", b"binary")


class PublishSource(unittest.TestCase):
    def test_source_mode_writes_a_valid_listed_source(self):
        with tempfile.TemporaryDirectory() as d:
            ipa = os.path.join(d, "Noita-0.1-b7.ipa")
            fake_ipa(ipa)
            feed = os.path.join(d, "feed")
            env = dict(os.environ, FEED_MODE="source", FEED_DIR=feed, FEED_URL="file://" + feed, FEED_SSH="")
            r = subprocess.run([sys.executable, PUBLISH, ipa, "7", "--notes", "hello"], capture_output=True, text=True, env=env)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            src = json.load(open(os.path.join(feed, "source.json")))
            v = src["apps"][0]["versions"][0]
            self.assertEqual((v["buildVersion"], v["localizedDescription"]), ("7", "hello"))
            self.assertTrue(os.path.exists(os.path.join(feed, "ipa", "Noita-0.1-b7.ipa")))

    def test_build_mismatch_refused(self):
        with tempfile.TemporaryDirectory() as d:
            ipa = os.path.join(d, "Noita-0.1-b7.ipa")
            fake_ipa(ipa)
            env = dict(os.environ, FEED_MODE="source", FEED_DIR=os.path.join(d, "f"), FEED_URL="file://" + d)
            r = subprocess.run([sys.executable, PUBLISH, ipa, "8"], capture_output=True, text=True, env=env)
            self.assertNotEqual(r.returncode, 0)


if __name__ == "__main__":
    unittest.main()
