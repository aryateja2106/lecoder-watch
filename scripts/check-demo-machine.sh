#!/bin/sh
# check-demo-machine.sh — the built-in demo computer answers every call the phone makes, through the real MeshClient, without touching the network: health, sessions, output, the waiting menu, an answer, chat, files, screen, input.
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
command -v swiftc >/dev/null 2>&1 || { echo "check-demo-machine: SKIP — no swiftc"; exit 0; }
[ "$(uname)" = Darwin ] || { echo "check-demo-machine: SKIP — needs macOS frameworks"; exit 0; }
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
# DEPS is the one line in check-all.sh that names the shared sources.
cd "$ROOT"
eval "$(grep '^DEPS=' scripts/check-all.sh)"
EXTRA=""
for f in Shared/MeshClient.swift Shared/DemoMachine.swift; do case " $DEPS " in *" $f "*) ;; *) EXTRA="$EXTRA $f" ;; esac; done
cat >"$TMP/main.swift" <<'SWIFT'
import Foundation
func expect(_ ok: Bool, _ what: String) { if !ok { print("FAIL: check-demo-machine: \(what)"); exit(1) } }
func refused(_ what: String, _ call: () async throws -> Void) async { do { try await call(); expect(false, what) } catch {} }
// Any call that leaves the device trips this instead of reaching a network.
final class NoNetwork: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { print("FAIL: check-demo-machine: dialled \(request.url?.absoluteString ?? "?")"); exit(1) }
}
URLProtocol.registerClass(NoNetwork.self)
DemoMachine.install()
let machine = Machine.demo()
expect(machine.isDemo && machine.isConfigured, "the demo machine reads as unpaired")
expect(!Machine(uid: nil, host: "demo-mac", ip: "100.64.0.1", port: 8899, token: "t").isDemo, "a real machine named demo-mac is treated as the demo")
var client = MeshClient(machine: machine)
let health = try await client.healthInfo()
client.capabilities = health.capabilities
expect(health.ok && !client.supports("pty"), "the demo claims a pty websocket it cannot serve")
_ = try await client.stats(); _ = try await client.usage(); _ = try await client.tailnet()
_ = try await client.doctor(); _ = try await client.displays(); _ = try await client.inputStatus()
_ = try await client.apps(); _ = try await client.volume(delta: 5); _ = try await client.systemAction("lock")
try await client.registerPush(deviceToken: "00")
expect(try await client.meshApps().isEmpty, "the demo lists apps")
let agents = try await client.agents()
expect(agents.count == 3, "expected three sample sessions")
let events = try await client.events()
let snapshot = MeshSnapshot(updatedISO: "", machines: [MachineSnapshot(host: health.host!, config: machine, reachable: true, agents: agents)], usage: nil, quickCommands: nil, events: events)
expect(sessionsNeedingAttention(from: snapshot).map(\.session) == ["checkout-fix"], "the waiting agent does not show as needing you")
var out = try await client.output(agent: "checkout-fix")
let menu = AgentMenu.parse(lines: out.lines)
expect(menu?.options.count == 3 && menu?.highlighted == 1, "the waiting question does not parse as a menu")
try await client.send(agent: "checkout-fix", key: "down")
out = try await client.output(agent: "checkout-fix")
expect(AgentMenu.parse(lines: out.lines)?.highlighted == 2, "arrow keys do not move the highlight")
try await client.send(agent: "checkout-fix", key: "enter")
out = try await client.output(agent: "checkout-fix")
expect(AgentMenu.parse(lines: out.lines) == nil && out.lines.joined().contains("42 tests pass"), "Enter did not answer the question")
let after = try await client.events(since: events.last!.createdISO)
expect(after.count == 1 && after[0].level == "info", "answering did not post a finished event")
try await client.send(agent: "checkout-fix", text: "thanks\n")
let chat = try await client.chat(agent: "checkout-fix")
expect(chat.messages.last?.text == DemoMachine.cannedReply, "a typed message gets no sample reply")
expect(Set(chat.messages.map(\.id)).count == chat.messages.count, "chat ids repeat")
try await client.newSession(name: "mine", cmd: "claude", initialText: "hi")
expect(try await client.agents().count == 4, "New session did nothing")
try await client.kill(agent: "mine")
await refused("sending to a closed session succeeded") { try await client.send(agent: "mine", text: "x") }
let home = try await client.fsList()
expect(home.rows.map(\.name) == ["projects"], "the demo home folder is wrong")
expect(try await client.fsRead(path: "/Users/demo/projects/shop/README.md").text.contains("demo"), "a sample file does not open")
let before = try await client.screenFrame(width: 720).data
expect(before.starts(with: [0xFF, 0xD8]), "the demo screen is not a JPEG")
try await client.input([.moveTo(x: 0.1, y: 0.1), .text("hello")])
expect(try await client.screenFrame(width: 720).data != before, "pointer and typing do not change the screen")
try await client.setClipboard("abc")
expect(try await client.clipboard() == "abc", "the clipboard does not round-trip")
// The second question arrives on its own, half a minute in.
var clock = Date()
let later = DemoMachine(now: { clock })
_ = try later.respond("/events", method: "GET", body: nil)
clock += 31
let late = try JSONDecoder().decode([AgentEvent].self, from: later.respond("/events", method: "GET", body: nil))
expect(late.last?.session == "docs-update" && late.last?.level == "warning", "the second agent never asks")
if CommandLine.arguments.count > 1 { try await client.screenFrame(width: 1440).data.write(to: URL(fileURLWithPath: CommandLine.arguments[1])) }
print("check-demo-machine: OK — every screen's calls answered on the device, no network")
SWIFT
# shellcheck disable=SC2086
swiftc -o "$TMP/demo" "$TMP/main.swift" $DEPS $EXTRA 2>"$TMP/log" \
  || { echo "FAIL: check-demo-machine: does not compile"; cat "$TMP/log"; exit 1; }
"$TMP/demo" "$@"
