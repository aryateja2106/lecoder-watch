// mesh-input — macOS input injection for meshd. Reads NDJSON commands on stdin and
// posts real HID events through Quartz Event Services (the only way a remote client
// can drive this Mac's cursor/keyboard; a watch app cannot inject input itself).
//
//   mesh-input                    stream mode — one JSON object per line on stdin
//   mesh-input --check            print {"trusted":…}; exit 0 when Accessibility is granted
//   mesh-input --check --prompt   same, but ask macOS to show the Accessibility dialog
//   mesh-input --displays         print the display arrangement as JSON and exit
//   mesh-input --dry-run          stream mode that PRINTS each event instead of posting
//                                 it. Nothing reaches the Mac, which is the only way to
//                                 read a chord's real sequence back on a machine
//                                 somebody is using (scripts/check-mesh-chords.sh).
//
// Events (t = type):
//   {"t":"move","dx":3,"dy":-2}            relative cursor move (drag when button held)
//   {"t":"moveTo","x":0.5,"y":0.25,"display":2}  absolute, normalized within a display
//   {"t":"click","button":"left","count":2}
//   {"t":"down"} / {"t":"up"}              hold/release left button (drag lock)
//   {"t":"scroll","dx":0,"dy":-40}         pixel scroll
//   {"t":"key","key":"c","mods":["cmd"]}   a CHORD: every modifier goes down, the key is
//                                          pressed and released while they are held, and
//                                          they lift again in reverse. One line on the
//                                          wire, one atomic sequence, all-or-nothing.
//   {"t":"text","s":"hello"}               arbitrary Unicode, no keycode needed
//   {"t":"media","key":"playpause"}        media / brightness / backlight keys
//   {"t":"window","place":"left","display":2}    snap the frontmost window
//
// Without Accessibility permission for THIS binary, macOS silently drops every event.
// ponytail: one long-lived process reading stdin, so a drag streams at gesture rate
// instead of paying a process launch per event. If it ever needs to report per-event
// results, add a reply line on stdout and a reader in meshd.

import Foundation
import CoreGraphics
import ApplicationServices
import AppKit

let flags = Set(CommandLine.arguments.dropFirst())

/// Print what would be posted; post nothing. Every property of a chord that can be
/// wrong — the order of the events, the keycodes, the modifier flags each one carries —
/// is observable this way without a single HID event reaching the Mac. That matters
/// because the alternative test is "press ⌘⇧4 on the developer's own machine and look",
/// which nobody can run twice in a row.
let dryRun = flags.contains("--dry-run")

// MARK: - Which login session this is

/// Two people can be logged in to one Mac. Only one of them is on the physical screen;
/// the other session keeps running behind it, usually locked, and that can be the one
/// meshd belongs to. `screencapture` still works there, so the remote shows a picture.
struct LoginSession {
    let onConsole: Bool
    let locked: Bool

    static func current() -> LoginSession {
        let info = CGSessionCopyCurrentDictionary() as? [String: Any] ?? [:]
        // Absent means "no window server to ask"; keep the old route in that case.
        return LoginSession(onConsole: info["kCGSSessionOnConsoleKey"] as? Bool ?? true,
                            locked: info["CGSSessionScreenIsLocked"] as? Bool ?? false)
    }
}

// MARK: - Permission check mode

if flags.contains("--check") {
    let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
    let trusted = AXIsProcessTrustedWithOptions([promptKey: flags.contains("--prompt")] as CFDictionary)
    // Screen Recording is the other grant this product needs, and it fails silently:
    // a denied `screencapture` still exits 0 and produces a wallpaper-only image, so
    // only the TCC preflight tells the truth. --prompt shows the real system dialog
    // (once per process launch) and registers us in the Settings list.
    let screen = CGPreflightScreenCaptureAccess()
    if flags.contains("--prompt") && !screen { CGRequestScreenCaptureAccess() }
    let path = (CommandLine.arguments.first ?? "mesh-input")
        .replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"")
    let session = LoginSession.current()
    print("{\"trusted\":\(trusted),\"screen\":\(screen),\"onConsole\":\(session.onConsole),\"locked\":\(session.locked),\"path\":\"\(path)\"}")
    exit(trusted ? 0 : 1)
}

// MARK: - Displays

/// Active displays in CGGetActiveDisplayList order, which is also `screencapture -D`
/// order (1 = main). Bounds are already AX coordinates: origin top-left of the main
/// display, y downward — the same space CGEvent cursor positions live in.
struct Display {
    let index: Int          // 1-based, matches screencapture -D
    let id: CGDirectDisplayID
    let bounds: CGRect
    let isMain: Bool
}

func activeDisplays() -> [Display] {
    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    var count: UInt32 = 0
    guard CGGetActiveDisplayList(16, &ids, &count) == .success, count > 0 else { return [] }
    return (0..<Int(count)).map { i in
        Display(index: i + 1, id: ids[i], bounds: CGDisplayBounds(ids[i]),
                isMain: CGDisplayIsMain(ids[i]) != 0)
    }
}

/// 1-based index, or the main display when the caller did not say.
func display(_ index: Int?) -> Display? {
    let all = activeDisplays()
    if let index, let match = all.first(where: { $0.index == index }) { return match }
    return all.first(where: \.isMain) ?? all.first
}

// MARK: - Event synthesis

if flags.contains("--displays") {
    let rows = activeDisplays().map { d -> String in
        let name = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == d.id
        }?.localizedName ?? "Display \(d.index)"
        let escaped = name.replacingOccurrences(of: "\"", with: "")
        return "{\"index\":\(d.index),\"id\":\(d.id),\"x\":\(Int(d.bounds.minX)),\"y\":\(Int(d.bounds.minY))," +
               "\"width\":\(Int(d.bounds.width)),\"height\":\(Int(d.bounds.height))," +
               "\"main\":\(d.isMain),\"name\":\"\(escaped)\"}"
    }
    print("{\"ok\":true,\"displays\":[\(rows.joined(separator: ","))]}")
    exit(0)
}

let source = CGEventSource(stateID: .hidSystemState)
var leftIsDown = false

/// Virtual keycodes for the keys a wrist-sized key bar actually needs.
let KEYCODES: [String: CGKeyCode] = [
    "return": 36, "enter": 36, "tab": 48, "space": 49, "delete": 51, "backspace": 51,
    "escape": 53, "esc": 53, "forwarddelete": 117, "home": 115, "end": 119,
    "pageup": 116, "pagedown": 121, "left": 123, "right": 124, "down": 125, "up": 126,
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
    "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
    "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45, "m": 46,
    "1": 18, "2": 19, "3": 20, "4": 21, "5": 23, "6": 22, "7": 26, "8": 28, "9": 25, "0": 29,
    "-": 27, "=": 24, "[": 33, "]": 30, ";": 41, "'": 39, ",": 43, ".": 47, "/": 44,
    "\\": 42, "`": 50, "grave": 50,
    "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97,
    "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
]

/// Modifiers need both a flag (so the app sees ⌘) and a real key event (so things
/// like ⌘Tab, which watch the key being *held*, actually work).
let MODIFIERS: [String: (key: CGKeyCode, flag: CGEventFlags)] = [
    "cmd": (55, .maskCommand), "command": (55, .maskCommand), "meta": (55, .maskCommand),
    "shift": (56, .maskShift),
    "opt": (58, .maskAlternate), "option": (58, .maskAlternate), "alt": (58, .maskAlternate),
    "ctrl": (59, .maskControl), "control": (59, .maskControl),
    "fn": (63, .maskSecondaryFn),
]

/// How long to wait after posting an event before posting the next one.
///
/// This used to be a flat 1.2ms after EVERY event, cursor moves included. A full batch
/// is 200 events (MAX_EVENTS in meshd's input.ts), so a busy drag spent 240ms asleep
/// before its last event landed, on top of the watch's own ~40ms flush. That is most of
/// what "the mouse is slow and laggy" actually was.
///
/// It was also wrong in the other direction exactly where it mattered. A mouseUp posted
/// immediately behind its own mouseDown gets dropped by the WindowServer, and 1.2ms is
/// nowhere near enough separation to stop that — which is why clicks landed only some
/// of the time, and why the answer is not simply "sleep less".
///
/// So the pause is chosen per event now instead of applied to all of them:
///
///  - Position updates (moves, scrolls) get none. They supersede one another, and every
///    move we send is absolute, so a dropped intermediate is invisible while pacing it
///    costs the whole batch.
///  - Key, text and media events keep the old 1.2ms. Losing half of a down/up pair there
///    leaves a stuck modifier or a missing character, and nothing on that path was ever
///    reported as slow.
///  - A click gets a real fence between its down and its up.
///
/// Both numbers are knobs on purpose. This is a timing race against another process's
/// event queue, and the right values are whichever ones hold up on real hardware.
let clickFence: UInt32 = 50_000   // µs inside a click, between its down and its up
let keyFence: UInt32   = 1_200    // µs after a key, text or media event

/// The named modifier bits, in the order Apple prints them on a menu (⌃⌥⇧⌘). Fixed on
/// purpose: a dry-run line has to be the same string whatever order the client listed
/// its modifiers in, or the test would be asserting the client's Set iteration order.
func describeFlags(_ mask: CGEventFlags) -> String {
    var parts: [String] = []
    if mask.contains(.maskControl) { parts.append("ctrl") }
    if mask.contains(.maskAlternate) { parts.append("opt") }
    if mask.contains(.maskShift) { parts.append("shift") }
    if mask.contains(.maskCommand) { parts.append("cmd") }
    if mask.contains(.maskSecondaryFn) { parts.append("fn") }
    return parts.isEmpty ? "-" : parts.joined(separator: "+")
}

/// One line per event, keyboard events named because they are the ones a chord is made
/// of. Anything else prints its raw type — enough to prove it happened and in what
/// order, without pretending this is a general-purpose CGEvent printer.
///
/// A modifier comes back as `flags`, not `keydown`: asked for a keyDown on keycode 55,
/// Quartz hands back a .flagsChanged event, which is exactly what the hardware ⌘ key
/// emits. Whether it went down or came up is in the flags on the line, the way the
/// WindowServer reads it too.
func describe(_ event: CGEvent) -> String {
    let mods = describeFlags(event.flags)
    let code = event.getIntegerValueField(.keyboardEventKeycode)
    switch event.type {
    case .keyDown:      return "keydown \(code) \(mods)"
    case .keyUp:        return "keyup \(code) \(mods)"
    case .flagsChanged: return "flags \(code) \(mods)"
    default:            return "event \(event.type.rawValue) \(mods)"
    }
}

/// Where events enter the system. The HID tap is the hardware's own entrance, and the
/// hardware belongs to whoever is on the physical screen: posted from a session in the
/// background, events never reach that session and its cursor snaps back to the corner,
/// with no error anywhere. Measured 2026-12-15 on a Mac with two accounts logged in: 0 of
/// 6 moves landed through the HID tap, 6 of 6 through the session tap.
///
/// Re-read at most once a second, because this process outlives a user switch and a drag
/// posts far too many events to ask every time. Uptime, not wall-clock: a clock that steps
/// back would freeze the answer.
var tapReadAt = -Double.infinity
var tap = CGEventTapLocation.cghidEventTap
/// Set while something is pressed down and not yet up: both halves must enter the same
/// way, or the half that went in elsewhere stays held.
var tapPinned = false
func eventTap() -> CGEventTapLocation {
    let now = ProcessInfo.processInfo.systemUptime
    if !tapPinned, now - tapReadAt > 1 {
        tapReadAt = now
        tap = LoginSession.current().onConsole ? .cghidEventTap : .cgSessionEventTap
    }
    return tap
}

/// Keep one entrance for everything `body` presses and lets go of.
func pinningTap(_ body: () -> Void) {
    _ = eventTap()
    let wasPinned = tapPinned
    tapPinned = true
    body()
    tapPinned = wasPinned
}

func post(_ event: CGEvent?, settle: UInt32 = 0) {
    guard let event else { return }
    // Before the post, never after: a --dry-run that still injected would be worse than
    // having no test at all.
    if dryRun { print(describe(event)); return }
    event.post(tap: eventTap())
    if settle > 0 { usleep(settle) }
}

/// The last place we sent the cursor. A move takes up to a millisecond to show up in what
/// Quartz reports, and one batch is often "go there, click": read back at once, the click
/// landed where the pointer had been before the tap. `posted` is what the event carried,
/// `exact` the same place before rounding, so slow drags add up instead of stalling.
var sent: (posted: CGPoint, exact: CGPoint, at: TimeInterval)?

/// Through the session tap, a press throws the cursor back to the corner unless the move
/// before it has arrived AND went to a whole-numbered point (measured: 0 of 6 kept their
/// place without either one, 6 of 6 with both). The rounding is in moveCursor; this is the
/// wait. It watches for arrival because a fixed 2 ms was too short for the first event of a
/// fresh process. Only presses wait, and only on that route; moves never do.
let pressFence: UInt32 = 1_000    // µs per look at the cursor, and once after it arrives
func settleBeforePress() {
    guard let sent, !dryRun, eventTap() == .cgSessionEventTap,
          ProcessInfo.processInfo.systemUptime - sent.at < 0.1 else { return }
    for _ in 0..<50 where CGEvent(source: nil)?.location != sent.posted { usleep(pressFence) }
    usleep(pressFence)
}

func cursor() -> CGPoint {
    if let sent, ProcessInfo.processInfo.systemUptime - sent.at < 0.1 { return sent.exact }
    let now = CGEvent(source: nil)?.location ?? .zero
    if let sent, sent.posted == now { return sent.exact }
    return now
}

/// A press goes where the cursor was really put, not to the fraction we remember.
func pressPoint() -> CGPoint {
    let exact = cursor()
    if let sent, sent.exact == exact { return sent.posted }
    return exact
}

/// The WindowServer stops the cursor at the edge of the screens, so what we remember has
/// to stop there too — otherwise a drag past the edge has to be undone before it moves.
func onScreen(_ point: CGPoint) -> CGPoint {
    let all = activeDisplays().map(\.bounds)
    if all.isEmpty || all.contains(where: { $0.contains(point) }) { return point }
    let from = cursor()
    guard let b = all.first(where: { $0.contains(from) }) ?? all.first else { return point }
    return CGPoint(x: min(max(point.x, b.minX), b.maxX - 1), y: min(max(point.y, b.minY), b.maxY - 1))
}

/// `delta` is the movement the user actually made, for apps that read raw deltas
/// (editors, canvases, games) rather than positions. It must stay nil for absolute
/// jumps: the WindowServer re-derives position from a delta and runs it through
/// pointer acceleration, so a delta-carrying jump lands somewhere near the target
/// rather than on it.
func moveCursor(to target: CGPoint, delta: CGVector? = nil) {
    let exact = onScreen(target)
    let point = eventTap() == .cgSessionEventTap
        ? CGPoint(x: exact.x.rounded(.down), y: exact.y.rounded(.down)) : exact
    let type: CGEventType = leftIsDown ? .leftMouseDragged : .mouseMoved
    let event = CGEvent(mouseEventSource: source, mouseType: type,
                        mouseCursorPosition: point, mouseButton: .left)
    if let delta {
        event?.setDoubleValueField(.mouseEventDeltaX, value: delta.dx)
        event?.setDoubleValueField(.mouseEventDeltaY, value: delta.dy)
    }
    post(event)
    if !dryRun { sent = (point, exact, ProcessInfo.processInfo.systemUptime) }
}

func mouseButton(_ name: String?) -> CGMouseButton {
    switch (name ?? "left").lowercased() {
    case "right": return .right
    case "middle", "center", "other": return .center
    default: return .left
    }
}

func click(_ button: CGMouseButton, count: Int) {
    let point = pressPoint()
    settleBeforePress()
    let (downType, upType): (CGEventType, CGEventType)
    switch button {
    case .right: (downType, upType) = (.rightMouseDown, .rightMouseUp)
    case .center: (downType, upType) = (.otherMouseDown, .otherMouseUp)
    default: (downType, upType) = (.leftMouseDown, .leftMouseUp)
    }
    pinningTap {
        for n in 1...max(1, min(count, 3)) {
            for type in [downType, upType] {
                let event = CGEvent(mouseEventSource: source, mouseType: type,
                                    mouseCursorPosition: point, mouseButton: button)
                event?.setIntegerValueField(.mouseEventClickState, value: Int64(n))
                post(event, settle: clickFence)
            }
        }
    }
}

/// Hold/release the left button so a following `move` becomes a drag.
func hold(_ down: Bool) {
    let point = pressPoint()
    settleBeforePress()
    leftIsDown = down
    if down { _ = eventTap(); tapPinned = true }
    defer { if !down { tapPinned = false } }
    post(CGEvent(mouseEventSource: source,
                 mouseType: down ? .leftMouseDown : .leftMouseUp,
                 mouseCursorPosition: point, mouseButton: .left), settle: keyFence)
}

func scroll(dx: Int32, dy: Int32) {
    post(CGEvent(scrollWheelEvent2Source: source, units: .pixel,
                 wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0))
}

/// A chord, and the reason it is one function rather than a caller's for-loop: the
/// modifiers go down, the key goes down and up while they are held, and the modifiers
/// lift in reverse. Quartz has no shape for "simultaneous" — it is separate events or
/// nothing — so the guarantee this function makes is that nothing gets between them.
///
/// All-or-nothing on the modifiers, which is the half that used to be missing. It
/// compactMapped them, so a name the table did not know simply fell out and the chord
/// fired without it: a ⌘⇧4 whose "cmd" did not map was not a failed screenshot, it was
/// a "$" typed into whatever had focus. The helper has no reply channel and can only
/// refuse silently; meshd's input.ts checks the same names first and tells the client
/// which one it could not map.
func pressKey(_ name: String, mods: [String]) {
    pinningTap { pressChord(name, mods: mods) }
}

private func pressChord(_ name: String, mods: [String]) {
    guard let code = KEYCODES[name.lowercased()] else { return }
    var held: [(key: CGKeyCode, flag: CGEventFlags)] = []
    var pressed = Set<CGKeyCode>()
    for raw in mods {
        guard let mod = MODIFIERS[raw.lowercased()] else { return }
        // "cmd" and "command" are one physical key. Pressing it twice would make the
        // first release lift a modifier the rest of the chord still needs.
        if pressed.insert(mod.key).inserted { held.append(mod) }
    }
    let allFlags = held.reduce(CGEventFlags()) { $0.union($1.flag) }

    var accumulated = CGEventFlags()
    for mod in held {
        accumulated.formUnion(mod.flag)
        let event = CGEvent(keyboardEventSource: source, virtualKey: mod.key, keyDown: true)
        event?.flags = accumulated
        post(event, settle: keyFence)
    }
    for isDown in [true, false] {
        let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: isDown)
        event?.flags = allFlags
        post(event, settle: keyFence)
    }
    for mod in held.reversed() {
        accumulated.subtract(mod.flag)
        let event = CGEvent(keyboardEventSource: source, virtualKey: mod.key, keyDown: false)
        event?.flags = accumulated
        post(event, settle: keyFence)
    }
}

/// Media, brightness and backlight live on the NX system-defined channel, not the
/// keyboard one — there is no virtual keycode for them. Subtype 8 with the key in the
/// high half of data1 is how the hardware Fn row reports itself.
let MEDIA_KEYS: [String: Int32] = [
    "volumeup": 0, "volumedown": 1,
    "brightnessup": 2, "brightnessdown": 3,
    "mute": 7,
    "playpause": 16, "play": 16, "pause": 16,
    "next": 17, "previous": 18, "prev": 18,
    "fastforward": 19, "rewind": 20,
    "keyboardbrightnessup": 21, "keyboardbrightnessdown": 22,
]

func pressMedia(_ name: String) {
    guard let code = MEDIA_KEYS[name.lowercased()] else { return }
    for isDown in [true, false] {
        let state: Int32 = isDown ? 0xA : 0xB
        let event = NSEvent.otherEvent(with: .systemDefined,
                                       location: .zero,
                                       modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(state) << 8),
                                       timestamp: 0,
                                       windowNumber: 0,
                                       context: nil,
                                       subtype: 8,
                                       data1: Int((code << 16) | (state << 8)),
                                       data2: -1)
        post(event?.cgEvent, settle: keyFence)
    }
}

/// Type arbitrary text without mapping it to keycodes — handles any layout and emoji.
func typeText(_ text: String) {
    let units = Array(text.utf16)
    guard !units.isEmpty else { return }
    for start in stride(from: 0, to: units.count, by: 16) {
        var chunk = Array(units[start..<min(start + 16, units.count)])
        for isDown in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: isDown)
            event?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
            post(event, settle: keyFence)
        }
    }
}

// MARK: - Window placement

// The Accessibility permission this process already needs for CGEvent also buys
// AXUIElement, so snapping windows costs no extra grant and no helper app.
// AX is top-left origin, AppKit is bottom-left, hence the flip.
func frontmostWindow() -> AXUIElement? {
    guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    var value: AnyObject?
    guard AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &value) == .success,
          let window = value else { return nil }
    return (window as! AXUIElement)
}

/// Usable area of one display in AX coordinates (menu bar and Dock excluded).
/// AppKit measures y upward from the bottom of the zero-origin screen; AX measures it
/// downward from the top of that same screen, so the flip is against its height.
func workArea(of screen: Display) -> CGRect {
    let match = NSScreen.screens.first {
        ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == screen.id
    }
    guard let ns = match,
          let origin = NSScreen.screens.first(where: { $0.frame.origin == .zero }) else { return screen.bounds }
    let visible = ns.visibleFrame
    return CGRect(x: visible.minX,
                  y: origin.frame.height - visible.maxY,
                  width: visible.width,
                  height: visible.height)
}

func windowFrame(_ window: AXUIElement) -> CGRect? {
    var positionValue: AnyObject?
    var sizeValue: AnyObject?
    guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &positionValue) == .success,
          AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeValue) == .success
    else { return nil }
    var point = CGPoint.zero
    var size = CGSize.zero
    AXValueGetValue(positionValue as! AXValue, .cgPoint, &point)
    AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
    return CGRect(origin: point, size: size)
}

/// Snapping "left" should mean the left half of the screen the window is already on,
/// not always the built-in one.
func displayContaining(_ window: AXUIElement) -> Display? {
    guard let frame = windowFrame(window) else { return nil }
    let centre = CGPoint(x: frame.midX, y: frame.midY)
    return activeDisplays().first { $0.bounds.contains(centre) }
}

func placeWindow(_ place: String, displayIndex: Int?) {
    guard let window = frontmostWindow() else { return }
    let screen = displayIndex.flatMap { index in activeDisplays().first { $0.index == index } }
        ?? displayContaining(window)
        ?? display(nil)
    guard let screen else { return }
    let a = workArea(of: screen)
    guard a.width > 0 else { return }
    let target: CGRect
    switch place.lowercased() {
    case "left":   target = CGRect(x: a.minX, y: a.minY, width: a.width / 2, height: a.height)
    case "right":  target = CGRect(x: a.midX, y: a.minY, width: a.width / 2, height: a.height)
    case "top":    target = CGRect(x: a.minX, y: a.minY, width: a.width, height: a.height / 2)
    case "bottom": target = CGRect(x: a.minX, y: a.midY, width: a.width, height: a.height / 2)
    case "center": target = CGRect(x: a.minX + a.width * 0.15, y: a.minY + a.height * 0.1,
                                   width: a.width * 0.7, height: a.height * 0.8)
    case "full":   target = a
    default: return
    }
    var origin = target.origin
    var size = target.size
    // Position before size: a window pinned at the right edge cannot grow until it moves.
    if let p = AXValueCreate(.cgPoint, &origin) {
        AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, p)
    }
    if let sz = AXValueCreate(.cgSize, &size) {
        AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sz)
    }
}

// MARK: - Dispatch

func number(_ object: [String: Any], _ key: String, _ fallback: Double = 0) -> Double {
    (object[key] as? NSNumber)?.doubleValue ?? fallback
}

func integer(_ object: [String: Any], _ key: String) -> Int? {
    (object[key] as? NSNumber)?.intValue
}

func clamp01(_ value: Double) -> Double { min(max(value, 0), 1) }

func apply(_ command: [String: Any]) {
    switch (command["t"] as? String ?? "").lowercased() {
    case "move":
        let from = cursor()
        let dx = number(command, "dx")
        let dy = number(command, "dy")
        moveCursor(to: CGPoint(x: from.x + dx, y: from.y + dy), delta: CGVector(dx: dx, dy: dy))
    case "moveto":
        // Normalized within one display, so a tap on the watch's preview of screen 2
        // lands on screen 2 — the preview and the coordinates share an index.
        guard let screen = display(integer(command, "display")) else { break }
        // Inset by a point: the exact corner of a display sits on the seam with its
        // neighbour and the WindowServer drops the event, leaving a dead spot in the
        // top-left of the watch's preview.
        let bounds = screen.bounds.insetBy(dx: 1, dy: 1)
        moveCursor(to: CGPoint(x: bounds.minX + bounds.width * clamp01(number(command, "x")),
                               y: bounds.minY + bounds.height * clamp01(number(command, "y"))))
    case "click":
        click(mouseButton(command["button"] as? String), count: Int(number(command, "count", 1)))
    case "down": hold(true)
    case "up": hold(false)
    case "scroll":
        scroll(dx: Int32(number(command, "dx").rounded()), dy: Int32(number(command, "dy").rounded()))
    case "key":
        pressKey(command["key"] as? String ?? "", mods: command["mods"] as? [String] ?? [])
    case "text":
        typeText(command["s"] as? String ?? "")
    case "media":
        pressMedia(command["key"] as? String ?? "")
    case "window":
        placeWindow(command["place"] as? String ?? "", displayIndex: integer(command, "display"))
    default:
        break
    }
}

while let line = readLine(strippingNewline: true) {
    guard !line.isEmpty,
          let data = line.data(using: .utf8),
          let command = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    else { continue }
    apply(command)
}

// stdin closed (meshd exited) — release anything we were holding.
if leftIsDown { hold(false) }
