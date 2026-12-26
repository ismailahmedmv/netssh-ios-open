#!/bin/bash
# One command to check the iOS/iPad/Mac app still builds and its tests pass.
#   scripts/test.sh            generate the project, run unit tests on an iPhone simulator, build for Mac
#   scripts/test.sh --no-mac   skip the Mac Catalyst build
# Needs Xcode and XcodeGen.
set -euo pipefail
cd "$(dirname "$0")/.."

XCODEGEN=${XCODEGEN:-$(command -v xcodegen || echo "$HOME/.local/bin/xcodegen")}
PKGS=${PKGS:-build-ci/SourcePackages}   # shared package checkout, kept between runs
OUT=build-ci
mkdir -p "$OUT"

echo "== Xcode: $(xcodebuild -version | tr '\n' ' ')"   # no head: closing the pipe early crashes xcodebuild
"$XCODEGEN" generate --quiet

# The first available iPhone simulator; names change with every Xcode, so never hard-code one.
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
[ -n "$SIM" ] || { echo "No iPhone simulator found. Add one in Xcode > Settings > Components."; exit 1; }
echo "== Simulator: $SIM"

COMMON=(-project NETSSH.xcodeproj -scheme NETSSH -clonedSourcePackagesDirPath "$PKGS"
        -skipPackagePluginValidation -skipMacroValidation CODE_SIGNING_ALLOWED=NO)

echo "== Unit tests (iPhone simulator)"
xcodebuild test "${COMMON[@]}" -only-testing:NETSSHTests -destination "id=$SIM" -derivedDataPath "$OUT/dd-ios" \
  -resultBundlePath "$OUT/tests-$(date +%s).xcresult" > "$OUT/test.log" 2>&1 \
  || { tail -60 "$OUT/test.log"; echo "FAILED: unit tests. Full log: $OUT/test.log"; exit 1; }
grep -E "Executed [0-9]+ tests?" "$OUT/test.log" | tail -1

if [ "${1:-}" != "--no-mac" ]; then
  echo "== Mac Catalyst build"
  xcodebuild build "${COMMON[@]}" -destination 'platform=macOS,variant=Mac Catalyst' -derivedDataPath "$OUT/dd-mac" \
    > "$OUT/mac.log" 2>&1 \
    || { tail -60 "$OUT/mac.log"; echo "FAILED: Mac build. Full log: $OUT/mac.log"; exit 1; }
fi
echo "== All good"
