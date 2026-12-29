#!/usr/bin/env python3
"""Sends a finished version to App Review. It goes live for everyone by itself when Apple approves it.

    app-store.py look VERSION ios|mac            stops if this version can't be sent now. It changes nothing
    app-store.py submit VERSION ios|mac BUILD    waits until Apple has processed the build, then sends it

Both need ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_P8 and NOTES: what's new, for everyone. Used by .github/workflows/app-store.yml, which waits for the owner's tap first.
It never answers a question from Apple, never removes or replaces a version that is waiting or was refused, and never changes the
description, pictures or privacy answers. Running it again does no harm.
"""
import importlib.util, os, pathlib, sys, time

spec = importlib.util.spec_from_file_location("testflight", pathlib.Path(__file__).with_name("testflight.py"))
apple = importlib.util.module_from_spec(spec)
spec.loader.exec_module(apple)

SENT = ("WAITING_FOR_REVIEW", "IN_REVIEW", "ACCEPTED", "PENDING_APPLE_RELEASE", "PENDING_DEVELOPER_RELEASE", "PROCESSING_FOR_DISTRIBUTION",
        "READY_FOR_DISTRIBUTION")
LIVE_ONCE = ("READY_FOR_DISTRIBUTION", "REPLACED_WITH_NEW_VERSION")
OPEN = "WAITING_FOR_REVIEW,IN_REVIEW,UNRESOLVED_ISSUES,CANCELING,COMPLETING"


def item(kind, known=None, attributes=None, **links):
    data = {"type": kind}
    if known:
        data["id"] = known
    if attributes:
        data["attributes"] = attributes
    if links:
        data["relationships"] = {name: {"data": {"type": k, "id": i}} for name, (k, i) in links.items()}
    return {"data": data}


def number(version):
    return tuple(int(n) for n in (version + ".0.0").split(".")[:3])


def look(version, platform):
    """What App Store Connect has now: this version if it's there, whether it was sent already, and whether the app was ever live.

    The log is public, so it doesn't say what Apple thinks of a version that isn't out."""
    found = apple.call("GET", f"/v1/apps/{apple.APP}/appStoreVersions", {"filter[platform]": platform, "limit": 200})["data"]
    state = {v["id"]: v["attributes"]["appVersionState"] for v in found}
    ours = next((v for v in found if v["attributes"]["versionString"] == version), None)
    if ours and state[ours["id"]] in SENT:
        return ours, True, True
    if any(v is not ours and state[v["id"]] not in LIVE_ONCE for v in found):
        raise apple.Problem("App Store Connect has another version that is unfinished. Finish it there first.")
    was_live = [v["attributes"]["versionString"] for v in found if state[v["id"]] in LIVE_ONCE]
    if any(number(v) >= number(version) for v in was_live):
        raise apple.Problem(f"The store had {max(was_live, key=number)} already, so {version} is too low.")
    if not ours and not was_live:
        raise apple.Problem("The app was never in this store. Make its first version in App Store Connect: text, pictures and privacy answers.")
    if ours and state[ours["id"]] not in ("PREPARE_FOR_SUBMISSION", "READY_FOR_REVIEW"):
        raise apple.Problem(f"App Store Connect has {version}, but it can't be sent from here. Look there for the reason.")
    waiting = apple.call("GET", "/v1/reviewSubmissions", {"filter[app]": apple.APP, "filter[platform]": platform, "filter[state]": OPEN})["data"]
    if waiting:
        raise apple.Problem("App Review has something open. Finish it in App Store Connect first.")
    return ours, False, bool(was_live)


def wait_for_build(version, build, platform):
    end, last = time.time() + apple.WAIT, None
    while True:
        found = apple.call("GET", "/v1/builds", {"filter[app]": apple.APP, "filter[preReleaseVersion.version]": version,
                                                   "filter[version]": build, "filter[preReleaseVersion.platform]": platform})["data"]
        state = found[0]["attributes"]["processingState"] if found else "not there yet"
        if state == "VALID":
            break
        if state in ("FAILED", "INVALID"):
            raise apple.Problem(f"Apple's processing of build {build} ended with {state}. App Store Connect > TestFlight shows why.")
        if time.time() > end:
            raise apple.Problem(f"Build {build} is still {state} at Apple after {apple.WAIT // 60} minutes. Run this job again later.")
        if state != last:
            print(f"Waiting for Apple to process build {build}.", flush=True)
        last = state
        time.sleep(apple.PAUSE)
    if found[0]["attributes"].get("buildAudienceType") != "APP_STORE_ELIGIBLE":
        raise apple.Problem(f"Build {build} is for internal testing only. Apple doesn't take it for the App Store.")
    if found[0]["attributes"].get("usesNonExemptEncryption") is None:
        raise apple.Problem("Apple asks a question about encryption. Only the owner can answer it, in App Store Connect > TestFlight.")
    return found[0]["id"]


def submit(version, build_number, platform, notes):
    ours, sent, was_live = look(version, platform)
    if sent:
        return f"{version} was sent already: {ours['attributes']['appVersionState']}."
    build = wait_for_build(version, build_number, platform)
    if not ours:
        ours = apple.call("POST", "/v1/appStoreVersions", body=item(
            "appStoreVersions", attributes={"platform": platform, "versionString": version, "releaseType": "AFTER_APPROVAL"}, app=("apps", apple.APP)))["data"]
    apple.call("PATCH", f"/v1/appStoreVersions/{ours['id']}", body=item(
        "appStoreVersions", ours["id"], {"releaseType": "AFTER_APPROVAL"}, build=("builds", build)))
    if was_live:   # Apple has no What's New for the first version of an app. A text that someone wrote in another language stays
        language = apple.call("GET", f"/v1/apps/{apple.APP}")["data"]["attributes"]["primaryLocale"]
        for text in apple.call("GET", f"/v1/appStoreVersions/{ours['id']}/appStoreVersionLocalizations")["data"]:
            if text["attributes"]["locale"] != language and text["attributes"].get("whatsNew"):
                continue
            apple.call("PATCH", f"/v1/appStoreVersionLocalizations/{text['id']}", body=item("appStoreVersionLocalizations", text["id"], {"whatsNew": notes}))

    # One that an earlier, broken run began but didn't send is used again.
    begun = apple.call("GET", "/v1/reviewSubmissions", {"filter[app]": apple.APP, "filter[platform]": platform, "filter[state]": "READY_FOR_REVIEW"})["data"]
    review = begun[0] if begun else apple.call("POST", "/v1/reviewSubmissions", body=item(
        "reviewSubmissions", attributes={"platform": platform}, app=("apps", apple.APP)))["data"]
    items = apple.call("GET", f"/v1/reviewSubmissions/{review['id']}/items", {"include": "appStoreVersion"})["data"] if begun else []
    inside = [((i.get("relationships", {}).get("appStoreVersion") or {}).get("data") or {}).get("id") for i in items]
    if any(i != ours["id"] for i in inside):
        raise apple.Problem("A submission that isn't sent yet holds something else. Look at it in App Store Connect first.")
    if not inside:
        apple.call("POST", "/v1/reviewSubmissionItems", body=item(
            "reviewSubmissionItems", reviewSubmission=("reviewSubmissions", review["id"]), appStoreVersion=("appStoreVersions", ours["id"])))
    apple.call("PATCH", f"/v1/reviewSubmissions/{review['id']}", body=item("reviewSubmissions", review["id"], {"submitted": True}))
    return f"{version} (build {build_number}) is with App Review. It goes live for everyone by itself when Apple approves it." + (
        "" if was_live else " Apple shows no What's New for a first version, so that text wasn't used.")


def main(action, version, name, build=None):
    platform, label = apple.PLATFORMS[name]
    notes = os.environ.get("NOTES", "").strip()
    try:
        if not 0 < len(notes) <= 4000:
            raise apple.Problem(f"What's new has {len(notes)} characters. It needs 1 to 4,000. Nothing was changed.")
        if action == "look":
            _, sent, _ = look(version, platform)
            print(f"{label}: " + (f"{version} was sent already." if sent else f"nothing is in the way of sending {version}. Nothing was changed."))
        else:
            print(f"{label}: {submit(version, build, platform, notes)}")
    except apple.Problem as problem:
        print(f"::error::{label}: {problem}")
        sys.exit(1)


if __name__ == "__main__":
    if len(sys.argv) != {"look": 4, "submit": 5}.get("".join(sys.argv[1:2])) or sys.argv[3] not in apple.PLATFORMS:
        sys.exit(__doc__)
    main(*sys.argv[1:])
