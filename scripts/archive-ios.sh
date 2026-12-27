#!/bin/bash
# Archives the iPhone and iPad app without a signing key: scripts/archive-ios.sh OUTPUT.xcarchive [BUILD_NUMBER]
#
# The entitlements (iCloud, Sign in with Apple) are normally added while signing. An unsigned app has none, and the later
# export only signs what it finds. So this adds them with an ad-hoc signature, which needs no certificate.
set -euo pipefail
ARCHIVE=${1:?usage: scripts/archive-ios.sh OUTPUT.xcarchive [BUILD_NUMBER]}
BUILD=${2:-}
cd "$(dirname "$0")/.."
OUT=build-ci; mkdir -p "$OUT"

SDK=$(xcrun --sdk iphoneos --show-sdk-version)
echo "== $(xcodebuild -version | tr '\n' ' ')with the iOS $SDK SDK"
[ "${SDK%%.*}" -ge 27 ] || { echo "The iOS 27 SDK or newer is needed."; exit 1; }

ARGS=(-project NETSSH.xcodeproj -scheme NETSSH -configuration Release -destination generic/platform=iOS
      -archivePath "$ARCHIVE" -clonedSourcePackagesDirPath "$OUT/SourcePackages" -derivedDataPath "$OUT/dd"
      -skipPackagePluginValidation -skipMacroValidation CODE_SIGNING_ALLOWED=NO)
[ -z "$BUILD" ] || ARGS+=("CURRENT_PROJECT_VERSION=$BUILD")
xcodebuild archive "${ARGS[@]}" > "$OUT/archive.log" 2>&1 \
  || { grep -E "error:" "$OUT/archive.log" | sort -u | head -40; tail -40 "$OUT/archive.log"; echo "FAILED: archive"; exit 1; }

APP="$ARCHIVE/Products/Applications/NET SSH.app"
if [ -d "$APP/Frameworks" ]; then
  find "$APP/Frameworks" -mindepth 1 -maxdepth 1 -print0 | xargs -0 -n1 codesign --force --sign -
fi
codesign --force --sign - --entitlements Support/NETSSH.entitlements "$APP"
codesign -d --entitlements - --xml "$APP" 2>/dev/null > "$OUT/entitlements.plist"
grep -q com.apple.developer.icloud-services "$OUT/entitlements.plist" \
  || { echo "FAILED: the entitlements are missing"; exit 1; }
/usr/libexec/PlistBuddy -c "Print CFBundleIdentifier" -c "Print CFBundleShortVersionString" -c "Print CFBundleVersion" "$APP/Info.plist"
echo "== Archive ready"
