#!/bin/bash
# Apple's automated accessibility audit on every main screen (NETSSHUITests/AccessibilityAuditTests.swift),
# at the default and the largest text size, on a fresh iPhone simulator install with an empty vault.
# Run before every major release.
# The Mac Catalyst and iPad layouts are checked by hand with Accessibility Inspector.
set -euo pipefail
cd "$(dirname "$0")/.."

XCODEGEN=${XCODEGEN:-$(command -v xcodegen || echo "$HOME/.local/bin/xcodegen")}
PKGS=${PKGS:-build-ci/SourcePackages}
OUT=build-ci
mkdir -p "$OUT"
"$XCODEGEN" generate --quiet

SIM=$(xcrun simctl list devices available -j | python3 -c '
import json, re, sys
devs = json.load(sys.stdin)["devices"]
ver = {k: [int(x) for x in m.group(1).split("-")] for k in devs
       for m in [re.search(r"SimRuntime\.iOS-(\d+(?:-\d+)*)$", k)] if m}
for k in sorted(ver, key=ver.get, reverse=True):
    for d in devs[k]:
        if d["name"].startswith("iPhone"):
            print(d["udid"]); sys.exit()
')
[ -n "$SIM" ] || { echo "No iPhone simulator found."; exit 1; }
xcrun simctl uninstall "$SIM" com.picad.netssh 2>/dev/null || true   # empty vault, no test hosts on screen

RESULT="$OUT/a11y-$(date +%Y%m%d-%H%M%S).xcresult"
echo "== Accessibility audit on $SIM"
if xcodebuild test -project NETSSH.xcodeproj -scheme NETSSH -only-testing:NETSSHUITests -destination "id=$SIM" \
     -derivedDataPath "$OUT/dd-ios" -clonedSourcePackagesDirPath "$PKGS" -resultBundlePath "$RESULT" \
     -skipPackagePluginValidation -skipMacroValidation CODE_SIGNING_ALLOWED=NO > "$OUT/a11y.log" 2>&1; then
  echo "== Accessibility audit: no issues"
else
  # One line per issue: screen and Apple's description.
  grep -E "error: -\[AccessibilityAuditTests|Accessibility audit" "$OUT/a11y.log" | sed -E 's/.*error: //' | sort -u | head -80
  echo "FAILED: accessibility issues above. Open $RESULT in Xcode to see each element highlighted."
  exit 1
fi
