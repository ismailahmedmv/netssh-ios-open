#!/usr/bin/env python3
"""Tests scripts/testflight.py against a pretend App Store Connect on this machine, with a key made for the test."""
import base64, http.server, json, os, pathlib, subprocess, sys, tempfile, threading, unittest, urllib.parse

SCRIPT = pathlib.Path(__file__).with_name("testflight.py")


class Apple(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def answer(self, body, code=200):
        data = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        s, url = self.server, urllib.parse.urlparse(self.path)
        query = dict(urllib.parse.parse_qsl(url.query))
        s.tokens.append(self.headers["Authorization"].split()[1])
        platform = query.get("filter[preReleaseVersion.platform]") or query.get("filter[platform]")
        if url.path == "/v1/builds":
            assert query["filter[version]"] == "3" and query["filter[app]"] == "6841835588"
            assert query["filter[preReleaseVersion.version]"] == "1.2", "each version has a build 3"
            s.looks[platform] = s.looks.get(platform, 0) + 1
            states = s.builds.get(platform, [])
            if not states:
                return self.answer({"data": []})
            state = states[min(s.looks[platform], len(states)) - 1]
            if state is None:
                return self.answer({"data": []})
            beta = "IN_BETA_TESTING" if platform in s.given or s.automatic else "READY_FOR_BETA_TESTING"
            return self.answer({"data": [{"type": "builds", "id": platform, "attributes": {"processingState": state, "buildAudienceType": s.audience}}],
                                "included": [{"type": "buildBetaDetails", "attributes": {"internalBuildState": s.beta or beta}}]})
        if url.path.endswith("/buildUploads"):
            assert (query["filter[cfBundleShortVersionString]"], query["filter[cfBundleVersion]"]) == ("1.2", "3")
            return self.answer({"data": [{"attributes": {"state": u}} for u in s.uploads.get(platform, [])]})
        if url.path.endswith("/betaBuildLocalizations"):
            return self.answer({"data": s.texts})
        if url.path.endswith("/betaGroups"):
            return self.answer({"data": [{"id": "outside", "attributes": {"isInternalGroup": False}},
                                         {"id": "team", "attributes": {"isInternalGroup": True, "hasAccessToAllBuilds": s.automatic}}]})
        self.answer({"errors": [{"detail": "unknown path"}]}, 404)

    def write(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        self.server.writes.append((self.command, self.path, body))
        if self.path.endswith("/relationships/betaGroups"):
            self.server.given.add(self.path.split("/")[3])
        self.answer({})

    do_POST = do_PATCH = write


class Testflight(unittest.TestCase):
    def setUp(self):
        self.apple = s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Apple)
        s.looks, s.tokens, s.writes, s.given, s.uploads, s.texts = {}, [], [], set(), {}, []
        s.builds, s.audience, s.automatic, s.beta = {"IOS": ["VALID"], "MAC_OS": ["VALID"]}, "INTERNAL_ONLY", True, None
        threading.Thread(target=s.serve_forever, daemon=True).start()
        self.addCleanup(s.server_close)
        self.addCleanup(s.shutdown)
        self.folder = tempfile.TemporaryDirectory()
        self.addCleanup(self.folder.cleanup)
        self.key = pathlib.Path(self.folder.name, "key.pem")
        subprocess.run(["openssl", "genpkey", "-algorithm", "EC", "-pkeyopt", "ec_paramgen_curve:P-256", "-out", self.key], check=True, capture_output=True)

    def run_it(self, *platforms, notes="Try the new list.", wait="3"):
        env = {"PATH": os.environ["PATH"], "ASC_API": f"http://127.0.0.1:{self.apple.server_port}", "ASC_KEY_ID": "K", "ASC_ISSUER_ID": "I",
               "ASC_KEY_P8": self.key.read_text(), "NOTES": notes, "ASC_PAUSE": "0", "ASC_WAIT": wait}
        return subprocess.run([sys.executable, "-I", SCRIPT, "1.2", "3", *platforms], env=env, capture_output=True, text=True, timeout=60)

    def test_waits_then_sets_the_text_for_both(self):
        self.apple.builds["IOS"] = [None, "PROCESSING", "VALID"]
        self.apple.uploads["IOS"] = [{"state": "PROCESSING"}]
        done = self.run_it("ios", "mac")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("iPhone and iPad: waiting for Apple to process it.", done.stdout)
        self.assertIn("iPhone and iPad: the testers have 1.2 (3).", done.stdout)
        self.assertIn("Mac: the testers have 1.2 (3).", done.stdout)
        self.assertEqual([w[2]["data"]["attributes"]["whatsNew"] for w in self.apple.writes], ["Try the new list."] * 2)

    def test_changes_the_text_that_is_there(self):
        self.apple.texts = [{"id": "t1"}]
        self.assertEqual(self.run_it("ios").returncode, 0)
        self.assertEqual([w[:2] for w in self.apple.writes], [("PATCH", "/v1/betaBuildLocalizations/t1")])

    def test_gives_it_only_to_the_internal_group(self):
        self.apple.automatic = False
        done = self.run_it("ios", notes="")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertEqual(self.apple.writes, [("POST", "/v1/builds/IOS/relationships/betaGroups", {"data": [{"type": "betaGroups", "id": "team"}]})])

    def test_leaves_a_build_alone_that_could_go_to_the_store(self):
        self.apple.audience = "APP_STORE_ELIGIBLE"
        done = self.run_it("ios")
        self.assertEqual(done.returncode, 1)
        self.assertIn("isn't marked for internal testing only", done.stdout)
        self.assertEqual(self.apple.writes, [])

    def test_says_why_apple_refused_one_and_still_finishes_the_other(self):
        self.apple.builds["MAC_OS"] = []
        self.apple.uploads["MAC_OS"] = [{"state": "FAILED", "errors": [{"code": "1", "description": "The icon is missing."}]}]
        done = self.run_it("ios", "mac")
        self.assertEqual(done.returncode, 1)
        self.assertIn("iPhone and iPad: the testers have 1.2 (3).", done.stdout)
        self.assertIn("::error::Mac: Apple refused it: The icon is missing.", done.stdout)

    def test_gives_up_on_an_upload_that_never_came(self):
        self.apple.builds["MAC_OS"] = []
        done = self.run_it("mac")
        self.assertEqual(done.returncode, 1)
        self.assertIn("Apple has no upload of 1.2 (3)", done.stdout)

    def test_leaves_the_encryption_question_to_the_owner(self):
        self.apple.beta = "MISSING_EXPORT_COMPLIANCE"
        done = self.run_it("ios")
        self.assertEqual(done.returncode, 1)
        self.assertIn("Only the owner can answer it", done.stdout)

    def test_the_sign_in_is_valid_and_the_key_stays_out_of_the_log(self):
        done = self.run_it("ios")
        head, body, signature = self.apple.tokens[0].split(".")
        raw = base64.urlsafe_b64decode(signature + "==")
        self.assertEqual(len(raw), 64)
        number = lambda b: b"\x02" + bytes([len(b)]) + b
        r, s = (number((b"\0" + part.lstrip(b"\0")) if part.lstrip(b"\0")[0] > 127 else part.lstrip(b"\0")) for part in (raw[:32], raw[32:]))
        der = pathlib.Path(self.folder.name, "sig")
        der.write_bytes(b"\x30" + bytes([len(r + s)]) + r + s)
        public = pathlib.Path(self.folder.name, "public.pem")
        subprocess.run(["openssl", "pkey", "-in", self.key, "-pubout", "-out", public], check=True, capture_output=True)
        check = subprocess.run(["openssl", "dgst", "-sha256", "-verify", public, "-signature", der], input=f"{head}.{body}".encode(), capture_output=True)
        self.assertEqual(check.returncode, 0, check.stdout)
        self.assertNotIn("PRIVATE", done.stdout + done.stderr)
        self.assertNotIn(self.apple.tokens[0], done.stdout + done.stderr)


if __name__ == "__main__":
    unittest.main()
