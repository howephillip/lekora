#!/bin/zsh
# Signs Lekora again and installs it on your iPhone, over the copy that's there (its data stays).
#
# With a free Apple developer account an app opens for 7 days after it was signed. Run this before
# they're over (twice a week leaves room for a missed one). It builds what's on `main`, never
# unfinished work, and touches nothing on the phone unless the new copy is signed properly.
#
#   tools/refresh_phone.sh          build, check, install
#   tools/refresh_phone.sh --check  everything but installing
#   tools/refresh_phone.sh --testing  Lekora Testing instead, a second app beside it (docs/testing-app.md)
#
# The iPhone is the paired one that's reachable; with several, set LEKORA_PHONE to its UDID.
set -eu
set -o pipefail
BUNDLE=app.lekora.Lekora NAME=Lekora
REPO=${0:A:h:h}
WORK=${LEKORA_REFRESH_DIR:-$HOME/Library/Caches/lekora-refresh}
edition=()
if [[ "${1:-}" == --testing ]]; then
  shift; BUNDLE=app.lekora.LekoraTesting NAME="Lekora Testing"; WORK+=-testing
  edition=(LEKORA_EDITION=Testing "LEKORA_NAME=$NAME")
fi
PROFILES="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
APP=$WORK/build/Build/Products/Debug-iphoneos/Lekora.app
mkdir -p $WORK
say() { print -r -- "$*" }
fail() { say "FAILED: $*"; exit 1 }

zmodload zsh/system
: >> $WORK/lock
zsystem flock -t 0 $WORK/lock 2>/dev/null || fail "another refresh is running"  # held until this ends

expiry() {  # of a provisioning profile, in seconds since 1970
  security cms -D -i "$1" 2>/dev/null > $WORK/profile.plist
  date -j -u -f "%Y-%m-%dT%H:%M:%SZ" "$(plutil -extract ExpirationDate raw $WORK/profile.plist)" +%s
}
is_ours() {
  security cms -D -i "$1" 2>/dev/null > $WORK/profile.plist
  [[ "$(plutil -extract Entitlements.application-identifier raw $WORK/profile.plist 2>/dev/null)" == *.$BUNDLE ]]
}

# 1. The phone
if [[ -z "${LEKORA_PHONE:-}" ]]; then
  xcrun devicectl list devices --json-output $WORK/devices.json >/dev/null 2>&1 || fail "couldn't look for iPhones"
  found=($(python3 - $WORK/devices.json <<'PY'
import json, sys
for d in json.load(open(sys.argv[1]))["result"]["devices"]:
    hw, link = d.get("hardwareProperties", {}), d.get("connectionProperties", {})
    if hw.get("reality") == "physical" and hw.get("deviceType") == "iPhone" and link.get("pairingState") == "paired" \
            and link.get("tunnelState") != "unavailable":
        print(hw["udid"])
PY
))
  (( ${#found} )) || fail "no paired iPhone is reachable (is it on, near this Mac, and on the same Wi-Fi?)"
  (( ${#found} == 1 )) || fail "several iPhones are reachable; set LEKORA_PHONE to the UDID of the one to refresh"
  LEKORA_PHONE=$found[1]
fi

# 2. What's on main, as it was committed
rm -rf $WORK/src.new && mkdir -p $WORK/src.new
git -C $REPO archive main | tar -x -C $WORK/src.new
rsync -a --delete $WORK/src.new/ $WORK/src/ && rm -rf $WORK/src.new

# 3. A new signature. Xcode keeps using a profile until it has run out, so ours is set aside for
#    Xcode to fetch a new one, and put back if that doesn't work.
aside=$WORK/profiles-aside
rm -rf $aside && mkdir -p $aside
for p in "$PROFILES"/*.mobileprovision(N); do is_ours "$p" && mv "$p" $aside/; done
put_back() { for p in $aside/*.mobileprovision(N); do mv "$p" "$PROFILES"/; done }
# Optimised: without it, reading a large 3D model takes many times longer (docs/file-viewer.md).
rm -rf $APP  # a new profile isn't signed into an app folder that's already there
if ! xcodebuild build -project $WORK/src/app/Lekora.xcodeproj -scheme Lekora -destination "id=$LEKORA_PHONE" \
    -derivedDataPath $WORK/build -allowProvisioningUpdates SWIFT_OPTIMIZATION_LEVEL=-O $edition > $WORK/build.log 2>&1; then
  put_back
  grep -E 'error:' $WORK/build.log | sort -u | head -5 || true
  fail "$NAME didn't build (log: $WORK/build.log)"
fi

# Only the app that was asked for: never one edition over the other.
[[ "$(plutil -extract CFBundleIdentifier raw $APP/Info.plist)" == $BUNDLE ]] || { put_back; fail "this isn't $NAME" }

# 4. Only a properly signed copy with days to go is installed
codesign --verify --deep --strict $APP 2>/dev/null || { put_back; fail "the new copy isn't signed properly" }
until=$(expiry $APP/embedded.mobileprovision)
(( until - $(date +%s) > 5 * 86400 )) || { put_back; fail "Apple gave a signature that ends $(date -r $until)" }
rm -rf $aside
if [[ "${1:-}" == --check ]]; then say "CHECKED: ready to install, would open until $(date -r $until '+%A, %B %-d at %-I:%M %p')"; exit 0; fi

# 5. Install over the copy on the phone
xcrun devicectl device install app --device $LEKORA_PHONE $APP > $WORK/install.log 2>&1 \
  || { tail -5 $WORK/install.log; fail "it didn't install (is the iPhone unlocked and near this Mac?)" }
print $until > $WORK/opens-until
say "DONE: $NAME ($(git -C $REPO rev-parse --short main)) is on the iPhone and opens until $(date -r $until '+%A, %B %-d at %-I:%M %p')"
