#!/bin/sh
# Self-check: remote input lands when meshd's login session is not the one on screen.
#
# Two accounts logged in to one Mac: the watch showed the wallpaper and every click and key
# vanished, because events entered through the hardware's tap, which only serves the session
# on the physical screen. Nothing reports that, so this moves the cursor and reads it back.
#
# The live half runs only when this session is BOTH in the background and locked, where
# nobody can be using the pointer. Anywhere else it says SKIP and checks the routing only.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/install/payload/bin/mesh-input.swift"
[ "$(uname)" = "Darwin" ] || { echo "SKIP: macOS only"; exit 0; }
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

/usr/bin/swiftc -O -o "$TMP/mesh-input" "$SRC" || { echo "FAIL: mesh-input.swift does not compile"; exit 1; }
state="$("$TMP/mesh-input" --check || true)"
for field in onConsole locked; do
  echo "$state" | grep -q "\"$field\":\(true\|false\)" || { echo "FAIL: --check does not report $field"; exit 1; }
done
awk '/^func post\(/,/^}/' "$SRC" | grep -q 'event.post(tap: eventTap())' \
  || { echo "FAIL: post() does not choose its entrance by session"; exit 1; }

case "$state" in
  *'"trusted":true'*'"onConsole":false,"locked":true'*) ;;
  *) echo "check-input-background-session: OK (routing only; SKIP live move — needs Accessibility and a locked background session)"; exit 0 ;;
esac

cat > "$TMP/cursor.swift" <<'SWIFT'
import CoreGraphics
let p = CGEvent(source: nil)?.location ?? .zero
print("\(Int(p.x)),\(Int(p.y))")
SWIFT
/usr/bin/swiftc -o "$TMP/cursor" "$TMP/cursor.swift"
at() { printf '%s\n' "$1" | "$TMP/mesh-input"; sleep 0.3; "$TMP/cursor"; }
first="$(at '{"t":"moveTo","x":0.25,"y":0.25}')"
second="$(at '{"t":"moveTo","x":0.777,"y":0.457}')"
if [ "$first" = "$second" ]; then
  echo "FAIL: the cursor did not follow — stayed at $first"
  exit 1
fi
# "Go there, then click" arrives as one batch. The press must not use the position from
# before the move, and the cursor must still be there afterwards: both went wrong once.
# Middle button, on a locked screen nobody is looking at.
at '{"t":"moveTo","x":0.25,"y":0.25}' >/dev/null
batch="$(at '{"t":"moveTo","x":0.777,"y":0.457}
{"t":"click","button":"middle"}')"
if [ "$batch" != "$second" ]; then
  echo "FAIL: after move + click the cursor was at $batch, expected $second — taps would miss"
  exit 1
fi
at '{"t":"moveTo","x":0,"y":0}' >/dev/null
echo "check-input-background-session: OK (cursor went $first then $second in a locked background session)"
