#!/bin/sh
# Check the watch Control screen's height budget, touch targets and accessibility wiring.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
python3 - "$ROOT/Watch/RemoteView.swift" <<'PY'
import re
import sys
from pathlib import Path

source = Path(sys.argv[1]).read_text()
view = source.split("struct RemoteView: View {", 1)[1].split("enum RemoteTouch", 1)[0]


def section(name):
    match = re.search(rf"^    private (?:var|func) {name}\b.*?^    }}", view, re.M | re.S)
    return match.group() if match else ""


def require(condition, message):
    if not condition:
        failures.append(message)


failures = []
controls = section("controls")
click = section("primaryClickButton")
pad_button = section("padButton")
chip = section("padModeChip")
trackpad = section("trackpad")
control_style = view.partition("private struct ControlButtonStyle: ButtonStyle")[2]

require(re.search(r"enum RemoteTouch\s*{\s*static let minHeight: CGFloat = 38\b", source),
        "RemoteTouch.minHeight must stay at 38pt")
require(
    all(".buttonStyle(ControlButtonStyle(" in button for button in (controls, click, pad_button))
    and re.search(
        r"configuration\.label\s*\.frame\(maxWidth: \.infinity\)"
        r"\s*\.frame\(height: RemoteTouch\.minHeight\)", control_style
    )
    and ".contentShape(Rectangle())" in control_style
    and ".frame(height: RemoteTouch.minHeight)" not in controls,
    "the five controls need 38pt labels in a style and row that fit them",
)

chip_frame = re.search(r"\.frame\(width: (\d+), height: (\d+)\)", chip)
require(chip_frame and all(28 <= int(size) <= 32 for size in chip_frame.groups())
        and ".buttonStyle(.plain)" in chip and ".contentShape(Rectangle())" in chip,
        "the pad mode button needs a compact 28–32pt tap area")
require(".overlay(alignment: .topTrailing) { padModeChip" in trackpad
        and re.search(r"\.padding\(\.horizontal, (3[2-9]|[4-9]\d)\)", trackpad),
        "the corner chip needs clearance from the centered hint")

body = view.split("var body: some View {", 1)[1].split(".navigationTitle", 1)[0]
floor = re.search(r"let minTrackpadHeight: CGFloat = (\d+)", view)
require(floor and int(floor[1]) >= 40 and "minHeight: Self.minTrackpadHeight" in trackpad,
        "the trackpad needs a floor of at least 40pt")
require(
    "remote.displays.count > 1" in body
    and "if showsDisplayPicker { displayPicker }" in body
    and "let displayPickerHeight: CGFloat = 20" in view
    and ".frame(height: Self.displayPickerHeight)" in section("displayPicker")
    and "showsDisplayPicker ? Self.displayPickerHeight + Self.controlSpacing : 0" in body,
    "a visible display picker adds 20pt plus its gap to the height budget",
)
require(
    "VStack(spacing: Self.controlSpacing)" in body
    and re.search(
        r"geo\.size\.height\s*- RemoteTouch\.minHeight\s*- Self\.minTrackpadHeight"
        r"\s*- 2 \* Self\.controlSpacing\s*- pickerSpace", body
    )
    and "preview.frame(height: min(preferredPreviewHeight, max(0, availablePreviewHeight)))" in body
    and "remote.previewZoom > 1 ? 96 : 56" in body,
    "both preview heights must fit the space left after reserving the trackpad, controls and gaps",
)

require(".handGestureShortcut(.primaryAction)" in click and '.accessibilityLabel("Click")' in click,
        "the click button needs its Double Tap shortcut and accessibility label")
require('.accessibilityLabel(padOnly ? "Show screen preview" : "Full trackpad")' in chip,
        "both pad mode accessibility labels must remain")

if failures:
    for failure in failures:
        print(f"check-remote-layout: FAIL — {failure}", file=sys.stderr)
    sys.exit(1)
print("check-remote-layout: OK (layout and accessibility wiring)")
PY
