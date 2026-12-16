#!/bin/sh
# check-daily-use-fixes.sh — what the app says happened is what happened: replies to a closed pane, new sessions, splits and pane kills report failure (#83 #90 #91 #82), info-level questions keep their banner (#80), a drag always ends in a release (#85), a failed clipboard push says so (#84), and folder names with + or & open (#86).
#
# The daemon half is a real meshd on a free port with a throwaway token, a temp HOME and a
# private tmux socket. tmux is wrapped so one subcommand can be told to fail, which is the
# only way to reach "the session is there but the text did not land". Nothing here talks to
# :8899, ~/.mesh, the user's own tmux server, the real clipboard or the real pointer.
#
# The Swift half compiles the shipped code. Shared/ is linked as it is; the three functions
# that live in app-only files are cut out of those files and run against stand-ins for the
# watch link, the clipboard and the pointer. Every failure is listed, not just the first.
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
[ "$(uname)" = "Darwin" ] || { echo "check-daily-use-fixes: SKIP (macOS only)"; exit 0; }
command -v bun >/dev/null 2>&1 || { echo "check-daily-use-fixes: SKIP (no bun)"; exit 0; }
command -v tmux >/dev/null 2>&1 || { echo "check-daily-use-fixes: SKIP (no tmux)"; exit 0; }

TMP="$(mktemp -d)"; DAEMON_PID=""; fail=0
REAL_TMUX="$(command -v tmux)"; SOCK="mesh-daily-$$"
bad() { echo "FAIL: $1"; fail=1; }
cleanup() {
  [ -n "$DAEMON_PID" ] && { kill "$DAEMON_PID" 2>/dev/null || true; wait "$DAEMON_PID" 2>/dev/null || true; }
  "$REAL_TMUX" -L "$SOCK" kill-server 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT

# ---------- the daemon ----------
mkdir -p "$TMP/home/.mesh"
cat > "$TMP/mux" <<EOF
#!/bin/sh
[ -e "$TMP/refuse-\$1" ] && { echo "refused \$1" >&2; exit 1; }
exec "$REAL_TMUX" -L "$SOCK" -f /dev/null "\$@"
EOF
chmod +x "$TMP/mux"
head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n' > "$TMP/token"
printf 'authorization: Bearer %s\n' "$(cat "$TMP/token")" > "$TMP/hdr"
PORT="$(bun -e 'const s=Bun.listen({hostname:"127.0.0.1",port:0,socket:{data(){}}});console.log(s.port);s.stop()')"
mux() { "$TMP/mux" "$@"; }

# /bin/sh in every pane: a check must not run the developer's shell profile.
export SHELL=/bin/sh
HOME="$TMP/home" mux new-session -d -s keep -x 80 -y 24 "exec cat"
mux set-option -g default-shell /bin/sh
mux set-option -g default-command "exec cat"

MESHD_TOKEN="$(cat "$TMP/token")" HOME="$TMP/home" MESHD_HOST=127.0.0.1 MESHD_PORT="$PORT" \
MESHD_EVENTS_PATH="$TMP/events.jsonl" MESHD_EXPOSURES_PATH="$TMP/exposures.json" MESH_MUX="$TMP/mux" \
CMUX_BIN=/usr/bin/false CMUX_BRIDGE=http://127.0.0.1:1 MESHD_TELEMETRY=off \
  bun "$ROOT/install/payload/meshd/server.ts" >"$TMP/meshd.log" 2>&1 &
DAEMON_PID=$!
i=0; until curl -sf -o /dev/null "http://127.0.0.1:$PORT/health" 2>/dev/null; do
  i=$((i+1)); [ "$i" -lt 50 ] || { echo "FAIL: throwaway meshd never came up"; cat "$TMP/meshd.log"; exit 1; }; sleep 0.2
done

# call METHOD PATH [BODY] → CODE and $TMP/body
call() {
  CODE="$(curl -s -m 20 -o "$TMP/body" -w '%{http_code}' -H @"$TMP/hdr" -X "$1" ${3:+-d "$3"} "http://127.0.0.1:$PORT$2")"
}
refused() { # LABEL [TEXT the reason must contain]
  case "$CODE" in 4*) ;; *) bad "$1: answered $CODE $(cat "$TMP/body")"; return 0 ;; esac
  grep -q '"error":"..*"' "$TMP/body" || bad "$1: refused without a reason: $(cat "$TMP/body")"
  [ -z "${2:-}" ] || grep -qF -- "$2" "$TMP/body" || bad "$1: the reason does not say '$2': $(cat "$TMP/body")"
}
worked() { case "$CODE" in 2*) ;; *) bad "$1: answered $CODE $(cat "$TMP/body")" ;; esac; }
alive() { mux list-sessions -F '#{session_name}' | grep -qxF -- "$1"; }
panes() { mux list-panes -s -t "$1" | wc -l | tr -d ' '; }

# #83 — text for a pane that has closed
mux split-window -t keep "exec cat"
GONE="$(mux list-panes -t keep -F '#{pane_id}' | tail -1)"
mux kill-pane -t "$GONE"
call POST /agents/keep/send "{\"text\":\"to-closed-pane\",\"pane\":\"$GONE\"}"
refused "#83 text to a closed pane" "$GONE"
call POST /agents/keep/send "{\"text\":\"to-closed-pane\",\"key\":\"enter\",\"pane\":\"$GONE\"}"
refused "#83 text and Enter to a closed pane"
call POST /agents/keep/send '{"text":"to-live-pane"}'; worked "#83 text to a live session"
sleep 0.3
mux capture-pane -p -t keep > "$TMP/screen"
grep -q to-live-pane "$TMP/screen" || bad "#83 text to a live session never arrived"
grep -q to-closed-pane "$TMP/screen" && bad "#83 text for a closed pane was typed into another one"

# #90 — sessions that never start
call POST /agents/new '{"name":"badcmd","cmd":"/no/such/binary"}'; refused "#90 a command that does not exist"
call POST /agents/new '{"name":"badsized","cmd":"/no/such/binary","cols":60,"rows":30}'; refused "#90 the same, sized from the watch"
mux new-session -d -s badtwin-2 "exec cat"
call POST /agents/new '{"name":"badtwi","cmd":"/no/such/binary"}'
[ "$CODE" = 409 ] || refused "#90 a dead session whose name starts another's"
touch "$TMP/refuse-new-session"
call POST /agents/new '{"name":"nomux"}'; refused "#90 the mux refusing" "refused new-session"
rm "$TMP/refuse-new-session"
touch "$TMP/refuse-send-keys"
call POST /agents/new '{"name":"notext","cmd":"exec cat","initialText":"hello"}'; refused "#90 the first text not landing" "refused send-keys"
rm "$TMP/refuse-send-keys"
call POST /agents/new '{"name":"good","cmd":"exec cat","initialText":"first-words"}'; worked "#90 a good session"
sleep 0.3
mux capture-pane -p -t good | grep -q first-words || bad "#90 a good session lost its first text"
call POST /agents/new '{"name":"plain","cols":60,"rows":30}'; worked "#90 a sized session with no command"
alive plain || bad "#90 the sized session is not there"
call POST /agents/new '{"name":"next.js"}'; worked "#90 a name with a dot"

# #82 — a pane is only killed through the session it belongs to
mux new-session -d -s meshd "exec cat"
INFRA="$(mux list-panes -t meshd -F '#{pane_id}')"
esc() { printf '%%25%s' "${1#%}"; }
call DELETE "/agents/keep/panes/$(esc "$INFRA")"; refused "#82 another session's pane"
alive meshd || { bad "#82 the protected session was closed through another name"; mux new-session -d -s meshd "exec cat"; INFRA="$(mux list-panes -t meshd -F '#{pane_id}')"; }
call DELETE "/agents/mesh/panes/$(esc "$INFRA")"; refused "#82 a name that only starts the protected one"
alive meshd || bad "#82 the protected session was closed through a shortened name"
call DELETE "/agents/keep/panes/%259999"; refused "#82 a pane that does not exist"
mux split-window -t keep "exec cat"
OWN="$(mux list-panes -t keep -F '#{pane_id}' | tail -1)"
touch "$TMP/refuse-kill-pane"
call DELETE "/agents/keep/panes/$(esc "$OWN")"; refused "#82 the mux refusing the kill" "refused kill-pane"
rm "$TMP/refuse-kill-pane"
call DELETE "/agents/keep/panes/$(esc "$OWN")"; worked "#82 the session's own pane"
[ "$(panes keep)" = 1 ] || bad "#82 the session's own pane is still there"

# #91 — a split the mux has no room for
mux new-session -d -s tiny -x 20 -y 2 "exec cat"
BEFORE="$(panes tiny)"
call POST /agents/tiny/panes '{"dir":"v"}'; refused "#91 a split with no room"
[ "$(panes tiny)" = "$BEFORE" ] || bad "#91 the test window was split after all; it proves nothing"
call POST /agents/keep/panes '{"dir":"v","cwd":"/no/such/dir"}'; worked "#91 a normal split"
[ "$(panes keep)" = 2 ] || bad "#91 the normal split added no pane"

# #82 #83 #90 — only the session that was named: not a window index, a prefix, or "window.pane"
mux new-session -d -s 0 "exec cat"; mux new-session -d -s web2 "exec cat"; mux new-session -d -s old.name "exec cat"
ZERO="$(mux list-panes -a -F '#{session_name} #{pane_id}' | sed -n 's/^0 //p')"
call GET /agents/0/panes
[ "$(grep -o '"paneId":"[^"]*"' "$TMP/body")" = "\"paneId\":\"$ZERO\"" ] || bad "#82 a session called 0 lists other panes: $(cat "$TMP/body")"
call DELETE "/agents/0/panes/$(esc "$INFRA")"; refused "#82 meshd's pane through a session called 0"
alive meshd || bad "#82 a session called 0 closed the protected session"
call POST /agents/web/send '{"text":"wrong-session"}'; refused "#83 a closed session whose name starts another's"
call GET /agents/web/output; refused "#83 reading it"
call GET /agents/web/pty; [ "$CODE" = 404 ] || bad "#83 a terminal opens on another session: $CODE"
call GET /agents/web2/pty; [ "$CODE" = 426 ] || bad "#83 a terminal does not open on a live session: $CODE"
call DELETE /agents/web; refused "#83 closing it"
alive web2 || bad "#83 closing a gone session closed another"
call POST /agents/0/send '{"text":"for-zero"}'; worked "#83 a session called 0"
sleep 0.3
mux capture-pane -p -t "$ZERO" | grep -q for-zero || bad "#83 text for the session called 0 went elsewhere"
mux list-panes -a -F '#{session_name} #{pane_id}' | while read -r s p; do
  if mux capture-pane -p -t "$p" | grep -q wrong-session; then echo "$s"; fi
done > "$TMP/wrong"
[ ! -s "$TMP/wrong" ] || bad "#83 text for a closed session was typed into $(cat "$TMP/wrong")"
call POST /agents/new '{"name":"old.name","cmd":"exec cat"}'; [ "$CODE" = 409 ] || bad "#90 an existing dotted name answered $CODE"
call POST /agents/new '{"name":"new.name","cmd":"exec cat","initialText":"dotted-words"}'; worked "#90 a first text to a dotted name"
sleep 0.3
call GET /agents/new.name/output; grep -q dotted-words "$TMP/body" || bad "#90 the dotted session has no first text: $(cat "$TMP/body")"
call DELETE /agents/new.name; worked "#82 closing a dotted name"
alive new.name && bad "#82 the dotted session is still there"

# ---------- the apps ----------
mkdir -p "$TMP/home/C++ & R=D #1" "$TMP/home/C"
echo inside > "$TMP/home/C++ & R=D #1/note.txt"
{
  echo 'import Foundation'
  echo 'enum AlertLane { case needsAttention, error, turnEnd }'
  echo 'struct Lanes {'
  awk '/^    func lane\(level/,/^    }/' "$ROOT/iOS/NotificationManager.swift"
  echo '}'
  cat <<'SWIFT'
struct FakePointer {
    let log: Log
    final class Log: @unchecked Sendable { var sent: [String] = []; var failures = 0 }
    struct Down: Error {}
    func input(_ events: [InputEvent]) async throws {
        if log.failures > 0 { log.failures -= 1; throw Down() }
        log.sent += events.map(\.t)
    }
}
@MainActor final class Phone {
    struct Named { let host = "studio" }
    let log = FakePointer.Log()
    var client: FakePointer { FakePointer(log: log) }
    let machine = Named()
    var inputBlocked = false
    var naturalScrolling = false
    func flash(_ line: String) {}
    func settle() async { await sendChain?.value }
SWIFT
  awk '/private var staleNote/{on=0} /private var holding = false/{if(!seen){on=1;seen=1}} /^    func dragBegan\(\)/{if(!seen){on=1;seen=1}} on' "$ROOT/iOS/RemoteScreenView.swift"
  cat <<'SWIFT'
    private var staleNote: String { "stale" }
}
final class WKInterfaceDevice {
    enum Haptic { case success, failure }
    static func current() -> WKInterfaceDevice { WKInterfaceDevice() }
    func play(_ h: Haptic) {}
}
final class WatchLink: @unchecked Sendable {
    static let shared = WatchLink()
    enum Ack: Sendable { case delivered(Data?), queued, failed(String) }
    var answer: Ack = .delivered(nil)
    func send(_ c: WatchCommand, queueIfUnreachable: Bool = true) {}
    func acknowledge(_ c: WatchCommand, timeout: TimeInterval = 8, queueWhenUnreachable: Bool = false) async -> Ack { answer }
}
struct FakeClipboard {
    var error: Error?
    func setClipboard(_ text: String) async throws { if let error { throw error } }
}
@MainActor final class Wrist {
    struct Named { let host = "studio" }
    let machine = Named()
    var client = FakeClipboard()
    var viaRelay = false
    var note: String?
SWIFT
  awk '/^    func pushClipboard\(/,/^    }/' "$ROOT/Watch/RemoteView.swift"
  echo '}'
} > "$TMP/subject.swift"

cat > "$TMP/main.swift" <<'SWIFT'
import Foundation

setvbuf(stdout, nil, _IONBF, 0)
var failed = false
func expect(_ ok: Bool, _ line: String) { if !ok { print("FAIL: \(line)"); failed = true } }
let env = ProcessInfo.processInfo.environment
let home = env["CHECK_HOME"]!, gone = env["CHECK_GONE"]!
let token = try! String(contentsOfFile: env["CHECK_TOKEN_FILE"]!, encoding: .utf8)
let machine = Machine(host: "studio", ip: "127.0.0.1", port: Int(env["CHECK_PORT"]!)!, token: token)
let client = MeshClient(machine: machine, capabilities: ["handoff"])

// #80 — whatever raises a needs-attention or error banner must also hold it up.
for level in [nil, "info", "", "warning", "needs-input", "error", "finished"] as [String?] {
    for title in ["Claude needs attention", "Codex needs input", "Claude stopped"] {
        let now = ISO8601DateFormatter().string(from: Date())
        let event = AgentEvent(id: "1", host: "studio", session: "web", level: level, title: title, createdISO: now)
        let data = try! JSONSerialization.data(withJSONObject: ["name": "web", "windows": 1, "attached": false] as [String: Any])
        let agent = try! JSONDecoder().decode(Agent.self, from: data)
        let snap = MeshSnapshot(updatedISO: now, machines: [MachineSnapshot(host: "studio", reachable: true, agents: [agent])], events: [event])
        let list = sessionsNeedingAttention(from: snap)
        let raised = Lanes().lane(level: level, title: title) != .turnEnd
        expect(raised == !list.isEmpty, "#80 level \(level ?? "nil"), \"\(title)\": banner=\(raised) but listed=\(!list.isEmpty)")
        let banner = meshNotificationId(host: "studio", session: "web")
        let swept = !notificationIdsToClear(delivered: [banner], attention: list.map { ($0.host, $0.session) }).isEmpty
        expect(!(raised && swept), "#80 level \(level ?? "nil"), \"\(title)\": the banner is raised, then swept away")
        let row = derivedSessionDisplayState(level: level, title: title, eventDate: Date(), attached: false)
        expect(raised == (row == .waiting || row == .error), "#80 level \(level ?? "nil"), \"\(title)\": banner=\(raised) but the row says \(row)")
    }
}

// #83 — the daemon's reason reaches the app as a thrown error with words in it.
do {
    try await client.send(agent: "keep", text: "from-swift", pane: gone)
    expect(false, "#83 the app was told a reply to a closed pane was delivered")
} catch {
    expect((error as? MeshClient.MeshError)?.reason?.contains(gone) == true, "#83 the app got no reason: \(error)")
}

// #86 — a folder whose name means something in a query, through the real daemon.
let folder = home + "/C++ & R=D #1"
func attempt(_ label: String, _ work: () async throws -> Bool) async {
    do { expect(try await work(), "#86 \(label) reached a different path") }
    catch { expect(false, "#86 \(label): \((error as? MeshClient.MeshError)?.reason ?? "\(error)")") }
}
await attempt("list") { try await client.fsList(path: folder).entries?.contains { $0.name == "note.txt" } == true }
await attempt("read") { try await client.fsRead(path: folder + "/note.txt").text == "inside\n" }
await attempt("write") {
    try await client.fsWrite(path: folder + "/new+one.txt", text: "x")
    return FileManager.default.fileExists(atPath: folder + "/new+one.txt")
}
await attempt("resume list") { try await client.resumable(cwd: folder).cwd == folder }
print("URL \(machine.terminalURL(session: "c++ & d", pane: "a&b:0.1")!.absoluteString)")

// #85 — the picture stalls mid-drag, and then the network drops the first try too.
let phone = Phone()
phone.dragBegan(); await phone.settle()
phone.inputBlocked = true; phone.log.failures = 1
phone.dragEnded(); await phone.settle()
expect(phone.log.sent == ["down", "up"], "#85 drag ended during a stall, the Mac saw \(phone.log.sent)")
phone.send([.click()]); await phone.settle()
expect(!phone.log.sent.contains("click"), "#85 a click got through while the picture is stalled")

// #84 — both routes to the Mac, failing and working.
let wrist = Wrist()
func push() async -> String? { let r: Any? = await wrist.pushClipboard("draft"); try? await Task.sleep(for: .milliseconds(50)); return r as? String }
wrist.client.error = MeshClient.MeshError.refused(401, "unauthorized")
var why = await push()
expect(why == "unauthorized", "#84 a refused clipboard returned \(why ?? "no failure")")
expect(wrist.note?.contains("copied") != true, "#84 a refused clipboard still says \"\(wrist.note ?? "")\"")
wrist.viaRelay = true; wrist.note = nil
WatchLink.shared.answer = .failed("iPhone not reachable")
why = await push()
expect(why == "iPhone not reachable", "#84 a relay that never arrived returned \(why ?? "no failure")")
expect(wrist.note?.contains("copied") != true, "#84 a relay that never arrived still says \"\(wrist.note ?? "")\"")
WatchLink.shared.answer = .delivered(nil)
why = await push()
expect(why == nil && wrist.note == "copied to Mac", "#84 a delivered relay reads as \(why ?? wrist.note ?? "nothing")")
wrist.viaRelay = false; wrist.client.error = nil; wrist.note = nil
why = await push()
expect(why == nil && wrist.note == "copied to Mac", "#84 a working clipboard reads as \(why ?? wrist.note ?? "nothing")")

exit(failed ? 1 : 0)
SWIFT

if /usr/bin/swiftc -Onone -o "$TMP/run" "$TMP/main.swift" "$TMP/subject.swift" \
     "$ROOT/Shared/Models.swift" "$ROOT/Shared/MeshClient.swift" "$ROOT/Shared/RiskClassifier.swift" \
     "$ROOT/Shared/APNsEnvironment.swift" "$ROOT/Shared/ScreenZoom.swift" "$ROOT/Shared/AlertGating.swift" 2>"$TMP/err"; then
  CHECK_HOME="$TMP/home" CHECK_GONE="$GONE" CHECK_PORT="$PORT" CHECK_TOKEN_FILE="$TMP/token" "$TMP/run" > "$TMP/out" || fail=1
  grep -v '^URL ' "$TMP/out" || true
  GOT="$(U="$(sed -n 's/^URL //p' "$TMP/out")" bun -e 'const p=new URL(process.env.U).searchParams;console.log(p.get("session")+"|"+p.get("pane"))')" || GOT=""
  [ "$GOT" = "c++ & d|a&b:0.1" ] || bad "#86 terminalURL arrives as '$GOT'"
else
  bad "the Swift half does not compile"; grep 'error:' "$TMP/err" | head -10
fi

# What only a view can get wrong, read from the source.
grep -q 'onDragEnded: { remote.dragEnded() }' "$ROOT/iOS/RemoteScreenView.swift" \
  || bad "#85 the view still decides whether a finished drag is released"
grep -q 'onDisappear { remote.dragEnded()' "$ROOT/iOS/RemoteScreenView.swift" \
  || bad "#85 leaving the screen mid-drag releases nothing"
awk '/Button\("Send to Mac clipboard"\)/,/\.font/' "$ROOT/Watch/RemoteView.swift" | tr -d '\n' \
  | grep -q 'await remote.pushClipboard(text).*guard copyFailure == nil else { return }.*text = ""' \
  || bad "#84 the sheet drops the draft before it knows the Mac has it"
grep -q 'if !body.isEmpty, !(await send(text: body)) { return }' "$ROOT/iOS/TerminalView.swift" \
  || bad "#83 the phone presses Enter after a refused reply, which hides the refusal"
grep -Eq 'try\? await client\.(newPane|killPane)' "$ROOT/iOS/TerminalView.swift" \
  && bad "#82 #91 the phone throws away a refused pane change"

[ "$fail" -eq 0 ] || exit 1
echo "check-daily-use-fixes: OK"
