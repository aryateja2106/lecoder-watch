#!/bin/sh
# install-owner-build.sh — build the iPhone app WITH the owner-only features (installing apps your agents built) and put it on your own connected iPhone. Never for TestFlight or the App Store.
#
#   sh scripts/install-owner-build.sh             # build, then install on the one paired iPhone
#   sh scripts/install-owner-build.sh --build     # build only (simulator), to prove it compiles
#   DEVICE=<name or udid> sh scripts/install-owner-build.sh
#
# The App Store build leaves these out because guideline 2.5.2 forbids an app installing
# other apps; scripts/check-store-build.sh keeps it that way.
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
DD="${DERIVED_DATA:-$ROOT/build/owner}"
# Always: the project file is generated, and a stale one silently misses new files and settings.
xcodegen generate >/dev/null

if [ "${1:-}" = "--build" ]; then
  xcodebuild build -quiet -project MeshWatch.xcodeproj -scheme MeshWatch -configuration Debug \
    -destination 'generic/platform=iOS Simulator' -derivedDataPath "$DD" \
    CODE_SIGNING_ALLOWED=NO MESH_EXTRA_CONDITIONS=MESH_OWNER_BUILD
  echo "install-owner-build: OK — the owner build compiles"
  exit 0
fi

xcodebuild build -quiet -project MeshWatch.xcodeproj -scheme MeshWatch -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath "$DD" -allowProvisioningUpdates \
  MESH_EXTRA_CONDITIONS=MESH_OWNER_BUILD
APP="$DD/Build/Products/Release-iphoneos/MeshWatch.app"
[ -d "$APP" ] || { echo "FAIL: no app at $APP"; exit 1; }
if [ -z "${DEVICE:-}" ]; then
  LIST="$(mktemp)"
  trap 'rm -f "$LIST"' EXIT
  xcrun devicectl list devices --json-output "$LIST" >/dev/null
  DEVICE="$(python3 -c '
import json, sys
found = [d["identifier"] for d in json.load(open(sys.argv[1]))["result"]["devices"]
         if d.get("hardwareProperties", {}).get("deviceType") == "iPhone"
         and d.get("connectionProperties", {}).get("pairingState") == "paired"]
print(found[0] if len(found) == 1 else "")' "$LIST")"
fi
[ -n "$DEVICE" ] || { echo "FAIL: need exactly one paired iPhone, or DEVICE=<name>. See: xcrun devicectl list devices"; exit 1; }
xcrun devicectl device install app --device "$DEVICE" "$APP"
echo "install-owner-build: installed on $DEVICE"
