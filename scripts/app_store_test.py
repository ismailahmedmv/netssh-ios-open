#!/usr/bin/env python3
"""Tests scripts/app-store.py against a pretend App Store Connect on this machine, with a key made for the test."""
import http.server, json, os, pathlib, subprocess, sys, threading, unittest, urllib.parse

SCRIPT = pathlib.Path(__file__).with_name("app-store.py")


def version(number, text, state):
    return {"id": number, "attributes": {"versionString": text, "appVersionState": state}}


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
        if url.path == "/v1/apps/6841835588/appStoreVersions":
            assert query["filter[platform]"] == "IOS"
            return self.answer({"data": s.versions})
        if url.path == "/v1/apps/6841835588":
            return self.answer({"data": {"attributes": {"primaryLocale": "en-GB"}}})
        if url.path == "/v1/reviewSubmissions":
            assert query["filter[app]"] == "6841835588" and query["filter[platform]"] == "IOS"
            return self.answer({"data": [r for r in s.reviews if r["attributes"]["state"] in query["filter[state]"].split(",")]})
        if url.path.startswith("/v1/reviewSubmissions/"):
            return self.answer({"data": [{"relationships": {"appStoreVersion": {"data": {"type": "appStoreVersions", "id": i}}}} for i in s.items]})
        if url.path == "/v1/builds":
            assert (query["filter[preReleaseVersion.version]"], query["filter[version]"]) == ("1.2", "3.1")
            state = s.builds.pop(0) if len(s.builds) > 1 else s.builds[0]
            return self.answer({"data": [{"id": "b1", "attributes": {"processingState": state, "buildAudienceType": s.audience, "usesNonExemptEncryption": s.encryption}}] if state else []})
        if url.path.endswith("/appStoreVersionLocalizations"):
            return self.answer({"data": [{"id": i, "attributes": {"locale": i, "whatsNew": t}} for i, t in s.texts.items()]})
        self.answer({"errors": [{"detail": "unknown path"}]}, 404)

    def write(self):
        s, body = self.server, json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        s.writes.append((self.command, self.path, body["data"]))
        if s.refuse and self.path == s.refuse:
            return self.answer({"errors": [{"detail": "A screenshot is missing."}]}, 409)
        self.answer({"data": {"id": {"/v1/appStoreVersions": "new", "/v1/reviewSubmissions": "r1"}.get(self.path, "x"), "attributes": {}}}, 201)

    do_POST = do_PATCH = write


class AppStore(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.key = subprocess.run(["openssl", "genpkey", "-algorithm", "EC", "-pkeyopt", "ec_paramgen_curve:P-256"], check=True, capture_output=True, text=True).stdout

    def setUp(self):
        self.apple = s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Apple)
        s.versions, s.reviews, s.items, s.writes = [version("old", "1.1", "READY_FOR_DISTRIBUTION")], [], [], []
        s.builds, s.audience, s.encryption, s.refuse = ["VALID"], "APP_STORE_ELIGIBLE", False, None
        s.texts = {"en-GB": "From a broken run", "de": None, "fr": "Une nouvelle liste."}
        threading.Thread(target=s.serve_forever, daemon=True).start()
        self.addCleanup(s.server_close)
        self.addCleanup(s.shutdown)

    def run_it(self, action="submit", notes="A new list.", wait="5"):
        env = {"PATH": os.environ["PATH"], "ASC_API": f"http://127.0.0.1:{self.apple.server_port}", "ASC_KEY_ID": "K", "ASC_ISSUER_ID": "I",
               "ASC_KEY_P8": self.key, "NOTES": notes, "ASC_PAUSE": "0", "ASC_WAIT": wait}
        done = subprocess.run([sys.executable, "-I", SCRIPT, action, "1.2", "ios", *(["3.1"] if action == "submit" else [])], env=env, capture_output=True, text=True, timeout=60)
        self.assertNotIn("PRIVATE", done.stdout + done.stderr)
        self.assertNotIn("Traceback", done.stderr)
        return done

    def stops(self, reason, action="submit", **more):
        done = self.run_it(action, **more)
        self.assertEqual(done.returncode, 1)
        self.assertIn(reason, done.stdout + done.stderr)
        self.assertFalse([w for w in self.apple.writes if (w[2].get("attributes") or {}).get("submitted")])

    def test_sends_an_update(self):
        self.apple.builds = [None, "PROCESSING", "VALID"]
        done = self.run_it()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("1.2 (build 3.1) is with App Review", done.stdout)
        text = lambda i: ("PATCH", f"/v1/appStoreVersionLocalizations/{i}", {"type": "appStoreVersionLocalizations", "id": i, "attributes": {"whatsNew": "A new list."}})
        app = {"app": {"data": {"type": "apps", "id": "6841835588"}}}
        self.assertEqual(self.apple.writes, [
            ("POST", "/v1/appStoreVersions", {"type": "appStoreVersions", "attributes": {"platform": "IOS", "versionString": "1.2", "releaseType": "AFTER_APPROVAL"}, "relationships": app}),
            ("PATCH", "/v1/appStoreVersions/new", {"type": "appStoreVersions", "id": "new", "attributes": {"releaseType": "AFTER_APPROVAL"},
                                                   "relationships": {"build": {"data": {"type": "builds", "id": "b1"}}}}),
            text("en-GB"), text("de"),   # the French text is someone's own
            ("POST", "/v1/reviewSubmissions", {"type": "reviewSubmissions", "attributes": {"platform": "IOS"}, "relationships": app}),
            ("POST", "/v1/reviewSubmissionItems", {"type": "reviewSubmissionItems", "relationships": {
                "reviewSubmission": {"data": {"type": "reviewSubmissions", "id": "r1"}}, "appStoreVersion": {"data": {"type": "appStoreVersions", "id": "new"}}}}),
            ("PATCH", "/v1/reviewSubmissions/r1", {"type": "reviewSubmissions", "id": "r1", "attributes": {"submitted": True}})])

    def test_looking_changes_nothing(self):
        done = self.run_it("look")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("nothing is in the way of sending 1.2", done.stdout)
        self.assertEqual(self.apple.writes, [])

    def test_leaves_an_unfinished_version_alone(self):
        live = version("old", "1.0", "READY_FOR_DISTRIBUTION")
        for number, state, reason in (("1.0", "REJECTED", "another version that is unfinished"), ("1.1", "WAITING_FOR_REVIEW", "another version"),
                                      ("1.3", "PREPARE_FOR_SUBMISSION", "another version"), ("1.2", "REJECTED", "can't be sent from here"),
                                      ("1.10", "READY_FOR_DISTRIBUTION", "had 1.10 already, so 1.2 is too low"), ("1.3", "REPLACED_WITH_NEW_VERSION", "too low")):
            self.apple.versions = [version("v", number, state), live]
            self.stops(reason, "look")
            self.stops(reason, "submit")
            self.assertNotIn("REJECTED", self.run_it("look").stdout, "the log is public")
        self.apple.versions = []
        self.stops("never in this store", "look")
        self.assertEqual(self.apple.writes, [])

    def test_leaves_an_open_review_alone(self):
        for state in ("UNRESOLVED_ISSUES", "IN_REVIEW", "WAITING_FOR_REVIEW"):
            self.apple.reviews = [{"id": "r0", "attributes": {"state": state}}]
            self.stops("something open")
        self.assertEqual(self.apple.writes, [])

    def test_twice_does_no_harm(self):
        for state in ("WAITING_FOR_REVIEW", "IN_REVIEW", "READY_FOR_DISTRIBUTION"):
            self.apple.versions = [version("v", "1.2", state), version("old", "1.1", "READY_FOR_DISTRIBUTION")]
            self.apple.reviews = [{"id": "r0", "attributes": {"state": "WAITING_FOR_REVIEW"}}]
            done = self.run_it()
            self.assertEqual(done.returncode, 0, done.stdout)
            self.assertIn("was sent already", done.stdout)
        self.assertEqual(self.apple.writes, [])

    def test_goes_on_after_a_broken_run(self):
        self.apple.versions.append(version("v", "1.2", "READY_FOR_REVIEW"))
        self.apple.reviews, self.apple.items = [{"id": "r0", "attributes": {"state": "READY_FOR_REVIEW"}}], ["v"]
        done = self.run_it()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertFalse([w for w in self.apple.writes if w[0] == "POST"])
        self.assertEqual(self.apple.writes[-1][1], "/v1/reviewSubmissions/r0")
        self.apple.writes.clear()
        self.apple.items = ["something else"]
        self.stops("holds something else")

    def test_a_first_version_has_no_whats_new(self):
        self.apple.versions = [version("v", "1.2", "PREPARE_FOR_SUBMISSION")]
        done = self.run_it()
        self.assertEqual(done.returncode, 0, done.stdout)
        self.assertIn("that text wasn't used", done.stdout)
        self.assertFalse([w for w in self.apple.writes if "Localizations" in w[1]])

    def test_only_a_build_that_apple_finished_and_that_may_go_to_the_store(self):
        self.apple.audience = "INTERNAL_ONLY"
        self.stops("internal testing only")
        self.apple.audience, self.apple.encryption = "APP_STORE_ELIGIBLE", None
        self.stops("Only the owner can answer it")
        self.apple.builds = ["INVALID"]
        self.stops("ended with INVALID")
        self.apple.builds = [None]
        self.stops("still not there yet", wait="1")
        self.assertEqual(self.apple.writes, [])

    def test_says_what_apple_misses_and_needs_a_text(self):
        self.apple.refuse = "/v1/reviewSubmissionItems"
        self.stops("A screenshot is missing.")
        self.apple.writes.clear()
        for action in ("look", "submit"):
            for notes in ("", "x" * 4001):
                self.stops("It needs 1 to 4,000", action, notes=notes)
        self.assertEqual(self.apple.writes, [])


if __name__ == "__main__":
    unittest.main()
