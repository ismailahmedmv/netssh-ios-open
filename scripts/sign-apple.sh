#!/bin/bash
# Signs a finished archive with Apple's cloud signing, checks it, and uploads it: scripts/sign-apple.sh ios|mac internal|store upload|try
#
# Run in the folder with NETSSH.xcarchive. Needs ASC_KEY_ID, ASC_ISSUER_ID and ASC_KEY_P8, and RUNNER_TEMP for the key while it works.
#   internal   Apple gives the build to the team's own testers only. It can't go to outside testers or to the App Store
#   store      Apple also takes the build for the App Store. The upload alone doesn't send it to App Review
#   try        signs and checks, and uploads nothing
set -euo pipefail
[[ $# = 3 && "$1" =~ ^(ios|mac)$ && "$2" =~ ^(internal|store)$ && "$3" =~ ^(upload|try)$ ]] \
  || { echo "usage: scripts/sign-apple.sh ios|mac internal|store upload|try"; exit 2; }
PLATFORM=$1; ACTION=$3
SUMMARY=${GITHUB_STEP_SUMMARY:-/dev/null}
[ "$2" = internal ] && INTERNAL=true || INTERNAL=false
[ -n "${ASC_KEY_ID:-}" ] && [ -n "${ASC_ISSUER_ID:-}" ] && [ -n "${ASC_KEY_P8:-}" ] || { echo "::error::The key is not set up in the testflight environment"; exit 1; }
KEY="$RUNNER_TEMP/asc-key.p8"; trap 'rm -f "$KEY"' EXIT
(umask 077; printf '%s\n' "$ASC_KEY_P8" > "$KEY"); unset ASC_KEY_P8

# Stop if this Xcode no longer knows the setting that keeps a build internal.
xcodebuild -help > help.txt 2>&1 || true
grep -q testFlightInternalTestingOnly help.txt || { echo "::error::testFlightInternalTestingOnly is not supported"; exit 1; }
cat > options.plist <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>export</string>
  <key>testFlightInternalTestingOnly</key><$INTERNAL/>
  <key>teamID</key><string>28N8SZTF84</string>
  <key>signingStyle</key><string>automatic</string>
  <key>iCloudContainerEnvironment</key><string>Production</string>
  <key>manageAppVersionAndBuildNumber</key><false/>
  <key>uploadSymbols</key><true/>
</dict></plist>
PLIST
plutil -lint options.plist

export_app() {  # $1: options, $2: folder
  xcodebuild -exportArchive -archivePath NETSSH.xcarchive -exportOptionsPlist "$1" -exportPath "$2" \
    -allowProvisioningUpdates -authenticationKeyPath "$KEY" -authenticationKeyID "$ASC_KEY_ID" \
    -authenticationKeyIssuerID "$ASC_ISSUER_ID" > export.log 2>&1
}
why() { grep -E "^error:|error: |\*\* " export.log | head -20; exit 1; }

export_app options.plist signed || why
NEEDED="com.apple.developer.icloud-services com.apple.developer.applesignin"
if [ "$PLATFORM" = mac ]; then
  pkgutil --check-signature signed/*.pkg > /dev/null || { echo "::error::The Mac installer isn't signed. Nothing was uploaded."; exit 1; }
  pkgutil --expand-full signed/*.pkg check
  NEEDED="$NEEDED com.apple.security.app-sandbox com.apple.security.network.client"
else
  mkdir check; unzip -q signed/*.ipa -d check
fi
APP=$(find check -type d -name "NET SSH.app" -prune | head -1)
codesign --verify --strict "$APP"
codesign -d --entitlements - --xml "$APP" 2>/dev/null > entitlements.plist
for e in $NEEDED; do
  grep -q "$e" entitlements.plist || { echo "::error::The signed app lacks $e. Nothing was uploaded."; exit 1; }
done
if [ "$ACTION" = try ]; then
  echo "Signed the $PLATFORM app. Nothing was uploaded, as asked." | tee -a "$SUMMARY"; exit 0
fi

plutil -replace destination -string upload options.plist
if ! export_app options.plist uploaded; then
  # Apple may have it already from an earlier try that ended with an error. For the store, build 12.1 is always the testers' build 12,
  # so that is fine in a new run as well. The next job checks what Apple has.
  { [ "${GITHUB_RUN_ATTEMPT:-1}" -gt 1 ] || [ "$INTERNAL" = false ]; } && grep -qiE "already been used|duplicate bundle version|redundant binary" export.log || why
  echo "Apple already has this build of the $PLATFORM app from an earlier try." | tee -a "$SUMMARY"; exit 0
fi
echo "Uploaded the $PLATFORM app to Apple$([ "$INTERNAL" = true ] && echo ", for internal TestFlight testing only")." | tee -a "$SUMMARY"
