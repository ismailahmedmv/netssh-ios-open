#!/bin/bash
# The screen tests (NETSSHUITests) on a simulator, or on a Mac that is thrown away afterwards.
#   scripts/ui-tests.sh iphone|ipad|mac pictures|checks|core|random
#   scripts/ui-tests.sh iphone|mac build    only builds, into build-ui/products.tar. With that file as build-products/products.tar
#                                           the other parts don't build again. One build is for iPhone and iPad.
# pictures: every screen, both styles, light and dark, normal and largest text.  checks: a walk through every page and setting,
# the update from 1.0, accessibility.  core: a throwaway SSH server on this machine (makes a user "sshtest", so GitHub's machines
# only).  random: random taps, start time, 1,000 hosts.  Results: build-ui/ (pictures, texts, crash reports, xcodebuild.log).
set -euo pipefail
cd "$(dirname "$0")/.."
DEVICE=$1; PART=$2; OUT=$PWD/build-ui; mkdir -p "$OUT"
XCODEGEN=${XCODEGEN:-$(command -v xcodegen || echo "$HOME/.local/bin/xcodegen")}
if [ "$DEVICE" = mac ] || [ "$PART" = core ]; then [ "${GITHUB_ACTIONS:-}" = true ] || { echo "Only on GitHub's machines: this changes the Mac it runs on."; exit 1; }; fi
READY=$PWD/build-products/products.tar
[ -f "$READY" ] || "$XCODEGEN" generate --quiet

if [ "$PART" = core ]; then   # before the build, so a problem here shows at once
  PASS=$(openssl rand -hex 12); echo "::add-mask::$PASS"
  sudo sysadminctl -addUser sshtest -password "$PASS" -shell /bin/bash > /dev/null 2>&1   # its home folder starts empty, so the file list fits on the screen
  # macOS lets only members of this group sign in with SSH, if the group exists.
  ! dscl . -read /Groups/com.apple.access_ssh > /dev/null 2>&1 || sudo dseditgroup -o edit -a sshtest -t user com.apple.access_ssh
  export TEST_RUNNER_NETSSH_WORK=/private/tmp/netssh-work; mkdir -p -m 777 $TEST_RUNNER_NETSSH_WORK; chmod 777 $TEST_RUNNER_NETSSH_WORK
  D=$(mktemp -d); ssh-keygen -q -t ed25519 -N "" -f "$D/host"; ssh-keygen -q -t ed25519 -N "" -C test -f "$D/client"
  sudo mkdir -p /Users/sshtest/.ssh; sudo cp "$D/client.pub" /Users/sshtest/.ssh/authorized_keys
  sudo sh -c 'printf "PS1=\"$ \"\nexport LANG=en_US.UTF-8\n" > /Users/sshtest/.bashrc; echo ". ~/.bashrc" > /Users/sshtest/.bash_profile; touch /Users/sshtest/.hushlogin'
  sudo chown -R sshtest:staff /Users/sshtest; sudo chmod 700 /Users/sshtest/.ssh; sudo chmod 600 /Users/sshtest/.ssh/authorized_keys
  printf 'Port 2222\nListenAddress 127.0.0.1\nHostKey %s\nPidFile %s/pid\nPasswordAuthentication yes\nKbdInteractiveAuthentication no\nUsePAM yes\nAllowUsers sshtest\nMaxStartups 100\nAcceptEnv *\nSubsystem sftp internal-sftp\n' "$D/host" "$D" > "$D/config"
  sudo chown root "$D/host"; sudo /usr/sbin/sshd -f "$D/config" -E "$D/log"
  mkdir "$D/web"; echo "netssh test page" > "$D/web/index.html"; python3 -m http.server 18081 --bind 127.0.0.1 --directory "$D/web" > /dev/null 2>&1 & WEB=$!
  trap 'kill $WEB; sudo kill "$(cat "$D/pid")" || true' EXIT
  export TEST_RUNNER_NETSSH_SSH_USER=sshtest TEST_RUNNER_NETSSH_SSH_PASS=$PASS TEST_RUNNER_NETSSH_SSH_PORT=2222 TEST_RUNNER_NETSSH_SSH_KEYFILE=$D/client TEST_RUNNER_NETSSH_HTTP_PORT=18081
  hello() { ssh -i "$D/client" -p 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes sshtest@127.0.0.1 'echo "== The test server works for $(whoami)"' 2>&1 | grep ==; }
  hello || { sleep 5; hello; } || { sleep 10; hello; } || { sudo cat "$D/log"; exit 1; }   # a new user can take a moment
fi

if [ "$DEVICE" = mac ]; then
  DEST="platform=macOS,variant=Mac Catalyst"
else
  SIM=$(xcrun simctl list devices available -j | DEVICE=$DEVICE python3 -c '
import json, os, re, sys
devs = json.load(sys.stdin)["devices"]
ver = {k: [int(x) for x in m.group(1).split("-")] for k in devs for m in [re.search(r"SimRuntime\.iOS-(\d+(?:-\d+)*)$", k)] if m}
for k in sorted(ver, key=ver.get, reverse=True):
    for d in devs[k]:
        if d["name"].lower().startswith(os.environ["DEVICE"]):
            print(d["udid"]); sys.exit()
')
  [ -n "$SIM" ] || { echo "No $DEVICE simulator found."; exit 1; }
  DEST="id=$SIM"
  [ "$PART" = build ] || xcrun simctl boot "$SIM" 2>/dev/null || true   # a starting simulator slows the build down
fi
ARGS=(-project NETSSH.xcodeproj -scheme NETSSH -clonedSourcePackagesDirPath build-ci/SourcePackages -derivedDataPath "$OUT/dd" -destination "$DEST"
      -skipPackagePluginValidation -skipMacroValidation CODE_SIGNING_ALLOWED=NO)
P="$OUT/dd/Build/Products"
if [ -f "$READY" ]; then mkdir -p "$P"; tar -xf "$READY" -C "$P"; else
  # Fetching the libraries fails now and then, and leaves half a download behind that fails again.
  for i in 1 2 3; do
    xcodebuild -resolvePackageDependencies "${ARGS[@]:0:6}" -skipPackagePluginValidation -skipMacroValidation > "$OUT/packages.log" 2>&1 && break
    tail -3 "$OUT/packages.log"; [ $i != 3 ] || exit 1; rm -rf ~/Library/Caches/org.swift.swiftpm build-ci/SourcePackages; sleep 20
  done
  if ! xcodebuild build-for-testing "${ARGS[@]}" > "$OUT/build.log" 2>&1; then grep -E "error:" "$OUT/build.log" | sort -u | head -40; tail -5 "$OUT/build.log"; rm -rf "$OUT/dd"; exit 1; fi
  echo "== Built"
fi
if [ "$PART" = build ]; then (cd "$P" && tar -cf "$OUT/products.tar" ./*.xctestrun Debug-*/*.app); rm -rf "$OUT/dd"; ls -lh "$OUT/products.tar"; exit 0; fi
RUN=$(ls "$P"/*.xctestrun)

if [ "$DEVICE" = mac ]; then
  # Signed for this machine only and without the sandbox, so the tests can put made-up data in place.
  for a in "$P/Debug-maccatalyst/NET SSH.app" "$P/Debug-maccatalyst/NETSSHUITests-Runner.app"; do codesign --force --deep --sign - "$a"; done
  export TEST_RUNNER_NETSSH_THROWAWAY_MAC=yes
  # The tests read the whole menu bar. On GitHub's Intel Macs the service that draws icons can hang, and with it the recent apps in
  # the Apple menu, and so every app that is asked for its menus. So: a fresh icon service, and no recent apps in that menu.
  sudo rm -rf /Library/Caches/com.apple.iconservices.store || true
  sudo killall iconservicesagent iconservicesd 2> /dev/null || true
  for k in applications documents servers; do
    perl -e 'alarm 20; exec @ARGV' osascript -e "tell application \"System Events\" to set recent $k limit of appearance preferences to 0" || echo "== Recent $k are still in the Apple menu"
  done
  rm -f ~/Library/Application\ Support/com.apple.sharedfilelist/com.apple.LSSharedFileList.Recent*; killall sharedfilelistd 2> /dev/null || true
else
  xcrun simctl bootstatus "$SIM" -b > /dev/null
  xcrun simctl spawn "$SIM" defaults write com.apple.Preferences AutomaticMinimizationEnabled 0 || true
  # The simulator's Face ID, for the session lock test.
  xcrun simctl spawn "$SIM" notifyutil -s com.apple.BiometricKit.enrollmentChanged 1 -p com.apple.BiometricKit.enrollmentChanged || true
fi

case $PART in
  pictures) ONLY=(PictureTests);;
  checks) ONLY=(WalkTests AccessibilityAuditTests);;
  random) ONLY=(RandomTests);;
  core) ONLY=(CoreTests);;
esac
T=(); for o in "${ONLY[@]}"; do T+=("-only-testing:NETSSHUITests/$o"); done
fail=0
RESULT="$OUT/result.xcresult"; rm -rf "$RESULT"
# Every half minute what the app is busy with, to tell an app that hangs from a machine that stalls.
if [ "${GITHUB_ACTIONS:-}" = true ]; then
  (while sleep 30; do
    pid=$(pgrep -x "NET SSH" | tail -1) || continue
    echo "$(date -u +%T) load $(sysctl -n vm.loadavg) app $(ps -o %cpu=,rss= -p "$pid")" >> "$OUT/busy.txt"
  done) & BUSY=$!
fi
xcodebuild test-without-building -xctestrun "$RUN" -destination "$DEST" "${T[@]}" -resultBundlePath "$RESULT" > "$OUT/xcodebuild.log" 2>&1 || fail=1
if [ $fail = 1 ] && ! grep -q "^Test Case" "$OUT/xcodebuild.log" && grep -q "failed to initialize for UI testing" "$OUT/xcodebuild.log"; then
  echo "No test ran, because the machine was too slow to begin. Started once more."; rm -rf "$RESULT"; fail=0
  xcodebuild test-without-building -xctestrun "$RUN" -destination "$DEST" "${T[@]}" -resultBundlePath "$RESULT" > "$OUT/xcodebuild.log" 2>&1 || fail=1
fi
# GitHub's Macs stall for minutes at times. Tests that failed only because Xcode got no answer in time run once more, and it is
# written down. A test that failed for any other reason stays failed.
if [ $fail = 1 ] && [ "${GITHUB_ACTIONS:-}" = true ]; then
  AGAIN=$(python3 scripts/stalled-tests.py "$OUT/xcodebuild.log")
  if [ -n "$AGAIN" ]; then
    echo "STALLED, run once more: $AGAIN" | tr '\n' ' '; echo
    T=(); for t in $AGAIN; do T+=("-only-testing:NETSSHUITests/$t"); done
    mv "$OUT/xcodebuild.log" "$OUT/xcodebuild-1.log"
    xcodebuild test-without-building -xctestrun "$RUN" -destination "$DEST" "${T[@]}" -resultBundlePath "$OUT/again.xcresult" > "$OUT/xcodebuild.log" 2>&1 \
      && python3 scripts/stalled-tests.py --only "$OUT/xcodebuild-1.log" && fail=0
    cat "$OUT/xcodebuild-1.log" >> "$OUT/xcodebuild.log"
  fi
fi
[ -z "${BUSY:-}" ] || kill "$BUSY"
grep -E "^Test Case.*(passed|failed)|error: |Executed [0-9]+ tests|measured \[" "$OUT/xcodebuild.log" | sed -E 's/^.*NETSSHUITests\/([A-Za-z]+\.swift)/\1/' | sort -u | cut -c1-400 | head -150 || true
[ $fail = 0 ] || tail -3 "$OUT/xcodebuild.log"
[ "$PART" != core ] || sudo tail -5 "$D/log"

# Pictures and texts out of the result, named after what they show.
for r in "$RESULT" "$OUT/again.xcresult"; do
[ -e "$r" ] || continue
xcrun xcresulttool export attachments --path "$r" --output-path "$OUT/attachments" > /dev/null 2>&1 || echo "No attachments"
python3 - "$OUT" <<'PY'
import json, os, re, shutil, sys
out = sys.argv[1]; src = os.path.join(out, "attachments"); man = os.path.join(src, "manifest.json")
os.makedirs(os.path.join(out, "pictures"), exist_ok=True)
for t in json.load(open(man)) if os.path.exists(man) else []:
    for a in t["attachments"]:
        name = re.sub(r"_\d+_[0-9A-F-]{36}(?=\.\w+$)", "", a["suggestedHumanReadableName"])
        ext = os.path.splitext(a["exportedFileName"])[1]; name = re.sub(r'["/:<>|*?\r\n]', "_", os.path.splitext(name)[0])   # GitHub refuses these in file names
        f = os.path.join(src, a["exportedFileName"])
        if ext == ".txt":
            text = open(f, errors="replace").read()
            print("== " + name + "\n" + text[:6000]); open(os.path.join(out, name + ".txt"), "a").write(text)
        elif ext in (".png", ".jpg", ".jpeg", ".heic"): shutil.copy(f, os.path.join(out, "pictures", name + ext))
shutil.rmtree(src, ignore_errors=True)
PY
done
for f in ~/Library/Logs/DiagnosticReports/NET*SSH*; do [ ! -e "$f" ] || { cp "$f" "$OUT/"; echo "CRASH REPORT: $(basename "$f")"; fail=1; }; done
rm -rf "$OUT/dd" "$RESULT" "$OUT/again.xcresult"
exit $fail
