#!/usr/bin/env python3
"""After an upload: waits until Apple has processed it, sets "What to Test" and gives it to the team's own testers.

    testflight.py VERSION BUILD ios [mac]    needs ASC_KEY_ID, ASC_ISSUER_ID and ASC_KEY_P8. NOTES: what to test

Used by .github/workflows/testflight.yml. It never uploads, never adds a person or makes a group, and never sends a build to
outside testers or to App Review: it stops if a build isn't marked for internal testing only. Running it again does no harm.
"""
import base64, json, os, subprocess, sys, tempfile, time, urllib.error, urllib.parse, urllib.request

APP = "6841835588"   # NET SSH, com.picad.netssh
API = os.environ.get("ASC_API", "https://api.appstoreconnect.apple.com")
PLATFORMS = {"ios": ("IOS", "iPhone and iPad"), "mac": ("MAC_OS", "Mac")}
WAIT = int(os.environ.get("ASC_WAIT", 45 * 60))   # seconds, for all of it
PAUSE = int(os.environ.get("ASC_PAUSE", 30))
MISSING = "the upload to show up"


class Problem(Exception):
    pass


def b64(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=")


def token():
    """A sign-in for the next ten minutes, signed with the key. openssl writes the two numbers of the signature as ASN.1."""
    now = int(time.time())
    text = b64(json.dumps({"alg": "ES256", "kid": os.environ["ASC_KEY_ID"], "typ": "JWT"}).encode()) + b"." + \
        b64(json.dumps({"iss": os.environ["ASC_ISSUER_ID"], "iat": now, "exp": now + 600, "aud": "appstoreconnect-v1"}).encode())
    with tempfile.NamedTemporaryFile() as key:   # readable by this user only, deleted at the end
        key.write(os.environ["ASC_KEY_P8"].strip().encode() + b"\n")
        key.flush()
        run = subprocess.run(["openssl", "dgst", "-sha256", "-sign", key.name], input=text, capture_output=True)
    if run.returncode:
        sys.exit("The Apple key can't be used. Check it in the testflight environment.")
    signature, at, numbers = run.stdout, 2, b""
    for _ in range(2):
        length = signature[at + 1]
        numbers += signature[at + 2:at + 2 + length].lstrip(b"\0").rjust(32, b"\0")
        at += 2 + length
    return (text + b"." + b64(numbers)).decode()


def call(method, path, query=None, body=None):
    url = API + path + ("?" + urllib.parse.urlencode(query) if query else "")
    for attempt in range(5):
        request = urllib.request.Request(url, json.dumps(body).encode() if body else None, method=method, headers={
            "Authorization": "Bearer " + token(), "Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(request, timeout=60) as answer:
                return json.loads(answer.read() or b"{}")
        except urllib.error.HTTPError as error:
            if error.code not in (429, 500, 502, 503, 504) or attempt == 4:
                try:
                    text = "; ".join(e.get("detail") or e.get("title", "") for e in json.load(error)["errors"])
                except (ValueError, KeyError, TypeError):
                    text = "no reason given"
                sys.exit(f"Apple answered {error.code}: {text}")
        except (urllib.error.URLError, TimeoutError, ConnectionError) as error:
            if attempt == 4:
                sys.exit(f"Apple didn't answer: {error}")
        time.sleep(PAUSE)


def step(version, number, platform, notes, done):
    """Does what can be done now. Returns what it is waiting for, or None when the testers have the build."""
    query = {"filter[app]": APP, "filter[preReleaseVersion.version]": version, "filter[version]": number,
             "filter[preReleaseVersion.platform]": platform, "include": "buildBetaDetail"}
    found = call("GET", "/v1/builds", query)
    if not found["data"]:
        uploads = call("GET", f"/v1/apps/{APP}/buildUploads", {
            "filter[cfBundleShortVersionString]": version, "filter[cfBundleVersion]": number, "filter[platform]": platform})["data"]
        states = [u["attributes"]["state"] for u in uploads]
        failed = next((s for s in states if s["state"] == "FAILED"), None)
        if failed and all(s["state"] == "FAILED" for s in states):
            raise Problem("Apple refused it: " + "; ".join(e.get("description", "") for e in failed.get("errors", [])))
        return "Apple to process it" if states else MISSING
    build = found["data"][0]
    state = build["attributes"]["processingState"]
    if state in ("FAILED", "INVALID"):
        raise Problem(f"Apple's processing ended with {state}. App Store Connect > TestFlight shows why.")
    if state != "VALID":
        return "Apple to process it"
    if build["attributes"].get("buildAudienceType") != "INTERNAL_ONLY":
        raise Problem("This build isn't marked for internal testing only, so it was left alone.")
    if notes and not done.get("notes"):
        texts = call("GET", f"/v1/builds/{build['id']}/betaBuildLocalizations")["data"]
        for text in texts:
            call("PATCH", f"/v1/betaBuildLocalizations/{text['id']}",
                 body={"data": {"type": "betaBuildLocalizations", "id": text["id"], "attributes": {"whatsNew": notes}}})
        if not texts:
            call("POST", "/v1/betaBuildLocalizations", body={"data": {
                "type": "betaBuildLocalizations", "attributes": {"locale": "en-US", "whatsNew": notes},
                "relationships": {"build": {"data": {"type": "builds", "id": build["id"]}}}}})
        done["notes"] = True
    if not done.get("groups"):
        groups = call("GET", f"/v1/apps/{APP}/betaGroups", {"limit": 200})["data"]
        groups = [g for g in groups if g["attributes"].get("isInternalGroup")]
        if not groups:
            raise Problem("There is no group of internal testers in App Store Connect > TestFlight.")
        by_hand = [{"type": "betaGroups", "id": g["id"]} for g in groups if not g["attributes"].get("hasAccessToAllBuilds")]
        if by_hand:
            call("POST", f"/v1/builds/{build['id']}/relationships/betaGroups", body={"data": by_hand})
        done["groups"] = True
    ready = next((i["attributes"].get("internalBuildState") for i in found.get("included", []) if i["type"] == "buildBetaDetails"), None)
    if ready in ("MISSING_EXPORT_COMPLIANCE", "IN_EXPORT_COMPLIANCE_REVIEW"):
        raise Problem("Apple asks a question about encryption. Only the owner can answer it, in App Store Connect > TestFlight.")
    if ready in ("PROCESSING_EXCEPTION", "EXPIRED"):
        raise Problem(f"TestFlight says {ready}.")
    return None if ready == "IN_BETA_TESTING" else "TestFlight to give it to the testers"


def main():
    version, number, wanted, notes = sys.argv[1], sys.argv[2], sys.argv[3:], os.environ.get("NOTES", "").strip()
    if len(notes) > 4000:
        sys.exit(f"What to Test has {len(notes)} characters. Apple takes 4,000.")
    end, waiting, done, problems = time.time() + WAIT, {p: "" for p in wanted}, {p: {} for p in wanted}, []
    while waiting:
        for name in list(waiting):
            platform, label = PLATFORMS[name]
            try:
                reason = step(version, number, platform, notes, done[name])
            except Problem as problem:
                problems.append(f"{label}: {problem}")
                del waiting[name]
                continue
            if reason is None:
                print(f"{label}: the testers have {version} ({number}).", flush=True)
                del waiting[name]
            elif reason == MISSING and time.time() > end - WAIT * 2 / 3:
                problems.append(f"{label}: Apple has no upload of {version} ({number}).")
                del waiting[name]
            elif reason != waiting[name]:
                print(f"{label}: waiting for {reason}.", flush=True)
                waiting[name] = reason
        if waiting and time.time() > end:
            problems += [f"{PLATFORMS[n][1]}: still waiting for {r} after {WAIT // 60} minutes." for n, r in waiting.items()]
            break
        if waiting:
            time.sleep(PAUSE)
    for problem in problems:
        print("::error::" + problem)
    sys.exit(1 if problems else 0)


if __name__ == "__main__":
    if len(sys.argv) < 4 or not sys.argv[2].isdigit() or any(p not in PLATFORMS for p in sys.argv[3:]):
        sys.exit(__doc__)
    main()
