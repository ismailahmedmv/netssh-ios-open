#!/bin/bash
# Archives the app without a signing key: scripts/archive-ios.sh OUTPUT.xcarchive [BUILD_NUMBER] [ios|mac] [SHOWN]
#
# SHOWN is the build number that the app itself shows. On the Mac it is another one than Apple's.
#
# The entitlements (iCloud, Sign in with Apple) are normally added while signing. An unsigned app has none, and the later
# export only signs what it finds. So this adds them with an ad-hoc signature, which needs no certificate.
set -euo pipefail
ARCHIVE=${1:?usage: scripts/archive-ios.sh OUTPUT.xcarchive [BUILD_NUMBER] [ios|mac] [SHOWN]}
BUILD=${2:-}
case "${3:-ios}" in
  ios) SDK_NAME=iphoneos; DESTINATION="generic/platform=iOS"; ENTITLEMENTS=Support/NETSSH.entitlements; IN= ;;
  mac) SDK_NAME=macosx; DESTINATION="generic/platform=macOS,variant=Mac Catalyst"; ENTITLEMENTS=Support/NETSSH-Mac.entitlements; IN=/Contents ;;
  *) echo "The third value is ios or mac."; exit 2 ;;
esac
cd "$(dirname "$0")/.."
OUT=build-ci; mkdir -p "$OUT"

SDK=$(xcrun --sdk $SDK_NAME --show-sdk-version)
echo "== $(xcodebuild -version | tr '\n' ' ')with the $SDK_NAME $SDK SDK"
[ "${SDK%%.*}" -ge 27 ] || { echo "The 27 SDK or newer is needed."; exit 1; }

ARGS=(-project NETSSH.xcodeproj -scheme NETSSH -configuration Release -destination "$DESTINATION"
      -archivePath "$ARCHIVE" -clonedSourcePackagesDirPath "$OUT/SourcePackages" -derivedDataPath "$OUT/dd"
      -skipPackagePluginValidation -skipMacroValidation CODE_SIGNING_ALLOWED=NO)
[ -z "$BUILD" ] || ARGS+=("CURRENT_PROJECT_VERSION=$BUILD" "NETSSH_BUILD=${4:-$BUILD}")
xcodebuild archive "${ARGS[@]}" > "$OUT/archive.log" 2>&1 \
  || { grep -E "error:" "$OUT/archive.log" | sort -u | head -40; tail -40 "$OUT/archive.log"; echo "FAILED: archive"; exit 1; }

APP="$ARCHIVE/Products/Applications/NET SSH.app"
if [ -d "$APP$IN/Frameworks" ]; then
  find "$APP$IN/Frameworks" -mindepth 1 -maxdepth 1 -print0 | xargs -0 -n1 codesign --force --sign -
fi
codesign --force --sign - --entitlements "$ENTITLEMENTS" "$APP"
codesign -d --entitlements - --xml "$APP" 2>/dev/null > "$OUT/entitlements.plist"
grep -q com.apple.developer.icloud-services "$OUT/entitlements.plist" \
  || { echo "FAILED: the entitlements are missing"; exit 1; }
/usr/libexec/PlistBuddy -c "Print CFBundleIdentifier" -c "Print CFBundleShortVersionString" -c "Print CFBundleVersion" "$APP$IN/Info.plist"
echo "== Archive ready"
