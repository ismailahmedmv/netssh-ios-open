#!/usr/bin/env python3
"""Looks up every library in the released apps in OSV (https://osv.dev), the free public list of known security holes.

    python3 scripts/library-scan.py                 # names every new finding
    python3 scripts/library-scan.py --count-only    # only how many, for public build logs

Fails if a known hole is not in scripts/library-scan.json, or if anything couldn't be looked up: an unfinished scan is never
a pass. Only library names and versions are sent. No account or key is needed.

It reads what is there: Xcode's Package.resolved (iPhone, iPad, Mac) and Gradle's own list (Android, and Windows in desktop/,
which needs the Android SDK and a JDK). library-scan.json holds the libraries copied into the code by hand ("copied") and the
findings already looked at ("known"), each with the reason it can wait and the version or commit that was looked at ("at"). Fix a finding by updating the library. Add it to
"known" only if it can't affect the app or has no fix yet.
"""
import json, pathlib, re, subprocess, sys, time, urllib.error, urllib.request
from concurrent.futures import ThreadPoolExecutor

ROOT = pathlib.Path(__file__).resolve().parent.parent
RESOLVED = "NETSSH.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
CANARY = {"ecosystem": "Maven", "name": "org.apache.logging.log4j:log4j-core", "version": "2.14.1"}   # not in the apps: Log4Shell


def swift_libraries(text):
    for pin in json.loads(text)["pins"]:
        name = re.sub(r"^https://|\.git$", "", pin["location"])
        yield {"ecosystem": "SwiftURL", "name": name, "version": pin["state"].get("version"), "commit": pin["state"]["revision"]}


def gradle_libraries(text):
    for name, version in sorted(set(re.findall(r"^library (\S+:\S+):(\S+)$", text, re.M))):
        yield {"ecosystem": "Maven", "name": name, "version": version}
        if name.endswith("-linux-x64"):   # this machine's copy; people get the Windows one
            yield {"ecosystem": "Maven", "name": name.replace("-linux-x64", "-windows-x64"), "version": version}


def run_gradle(folder):
    result = subprocess.run([str(ROOT / "gradlew") if folder == ROOT else str(folder / "gradlew"), "-q", "--console=plain",
                             "-I", str(ROOT / "scripts/list-libraries.init.gradle.kts"), "listLibraries"],
                            cwd=folder, capture_output=True, text=True)
    if result.returncode:
        sys.exit(f"NOT CHECKED: Gradle couldn't list the libraries of {folder.name}.\n{result.stderr[-3000:]}")
    return result.stdout


def ask(url, body=None):
    for attempt in range(4):
        try:
            data = json.dumps(body).encode() if body is not None else None
            with urllib.request.urlopen(urllib.request.Request(url, data, {"Content-Type": "application/json"}), timeout=30) as answer:
                return json.load(answer)
        except (urllib.error.URLError, TimeoutError, ConnectionError, ValueError) as error:
            if attempt == 3:
                sys.exit(f"NOT CHECKED: osv.dev didn't answer ({error}).")
            time.sleep(2 ** attempt)


def at(library):
    """The version, or the commit if it has none. A known finding counts only for the one that was looked at."""
    return library.get("version") or library.get("commit") or "copied in"


def holes(library):
    """The known holes of one library. Without a version, every hole ever published for it."""
    package = {"package": {"ecosystem": library["ecosystem"], "name": library["name"]}}
    queries = [{**package, "version": library["version"]} if library.get("version") else package]
    if library.get("commit"):
        queries.append({"commit": library["commit"]})
    found = {}
    for query in queries:
        while True:
            answer = ask("https://api.osv.dev/v1/query", query)
            found.update({v["id"]: v for v in answer.get("vulns", []) if not v.get("withdrawn")})
            if not answer.get("next_page_token"):
                break
            query = {**query, "page_token": answer["next_page_token"]}
    return [(library, hole) for hole in found.values()]


def main():
    count_only = sys.argv[1:] == ["--count-only"]
    if sys.argv[1:] and not count_only:
        sys.exit(__doc__)
    notes = json.loads((ROOT / "scripts/library-scan.json").read_text())
    libraries = []
    if (ROOT / RESOLVED).exists():
        libraries += swift_libraries((ROOT / RESOLVED).read_text())
    for folder in (ROOT, ROOT / "desktop"):
        if (folder / "gradlew").exists():
            some = list(gradle_libraries(run_gradle(folder)))
            if not some:
                sys.exit(f"NOT CHECKED: Gradle listed no libraries in {folder.name}.")
            libraries += some
    if not libraries:
        sys.exit("NOT CHECKED: no libraries found.")
    libraries = list({(l["name"], l.get("version")): l for l in libraries + notes["copied"]}.values())
    if not holes(CANARY):
        sys.exit("NOT CHECKED: osv.dev no longer reports a hole that is certainly there.")
    with ThreadPoolExecutor(8) as pool:
        found = [pair for pairs in pool.map(holes, libraries) for pair in pairs]
    known = {(k["id"], k["library"], k["at"]) for k in notes["known"]}
    new = [(l, h) for l, h in found if (h["id"], l["name"], at(l)) not in known]
    gone = known - {(h["id"], l["name"], at(l)) for l, h in found}
    print(f"Checked {len(libraries)} libraries: {len(new)} new, {len(found) - len(new)} already known.")
    if gone:
        print("No longer needed in library-scan.json: " + ", ".join(sorted(k[0] for k in gone)))
    if new and count_only:
        print("Run python3 scripts/library-scan.py on your own computer to see which.")
    elif new:
        for library, hole in new:
            fixed = sorted({e["fixed"] for a in hole.get("affected", []) if a.get("package", {}).get("name") == library["name"]
                            for r in a.get("ranges", []) for e in r["events"] if "fixed" in e})
            print(f"  {library['name']} {library.get('version') or '(copied in)'}: {hole['id']} "
                  f"{hole.get('database_specific', {}).get('severity', '')} {hole.get('summary', '')}"
                  f" | fixed in {', '.join(fixed) or 'nothing yet'} | https://osv.dev/{hole['id']}")
    sys.exit(1 if new else 0)


if __name__ == "__main__":
    main()
