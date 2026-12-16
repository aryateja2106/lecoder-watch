// DemoMachine.swift — the built-in demo computer: answers every MeshClient call on the phone itself with sample sessions, so a person (or App Review) can try the whole app without owning a Mac that runs meshd. No network, no real commands.
//
// `install()` hooks it into `MeshClient.requestFrame`, the one place every call goes through, so the
// screens cannot tell it from a real machine and nothing in the UI is faked separately.
// Replies are encoded from the same Codable types the client decodes, so the demo cannot
// drift from the wire format without failing to compile.
//
// The watch never answers locally: like a real fleet on a watch off the tailnet it relays
// through the phone, so an answer given on the wrist shows up on the phone.
import Foundation
import CoreGraphics
import CoreText
import ImageIO

extension Machine {
    /// `.invalid` never resolves (RFC 2606): even a missed code path cannot dial out.
    static let demoAddress = "demo.invalid"
    static let demoHost = "demo-mac"
    var isDemo: Bool { ip == Machine.demoAddress }
    static func demo() -> Machine {
        Machine(uid: UUID(), host: demoHost, ip: demoAddress, port: 8899, token: "demo")
    }
}

final class DemoMachine: @unchecked Sendable {
    static let shared = DemoMachine()

    /// Called once from each app's init, before anything polls.
    static func install() {
        MeshClient.answerLocally = { machine, path, method, body in
            guard machine.isDemo else { return nil }
            #if os(watchOS)
            // Not reachable from the wrist, like a real machine off the tailnet: the relay
            // through the phone then keeps one shared demo state.
            throw URLError(.cannotFindHost)
            #else
            return try shared.respond(path, method: method, body: body)
            #endif
        }
    }

    /// No "pty" (the terminal then polls text, which a local answer can serve), and nothing
    /// that needs a second machine, a push server or an installed app.
    static let capabilities = ["events", "newPane", "paneTarget", "usage", "agents", "screenPeek", "input", "files",
                               "doctor", "power", "openUrl", "sessionStatus", "paste", "captureJoin", "chat", "apps",
                               // Answered with a whole frame and no crop header, which the client reads as "not cropped".
                               "screenRegion", "laPush"]
    static let cannedReply = "This is the demo computer, so this reply is a sample. Pair your own Mac or Linux box to talk to a real agent."

    private struct Session {
        var name: String, type: String, title: String, cwd: String
        var status: String
        var lines: [String]
        /// An open question: what the options do is fixed per session in `answer`.
        var options: [String] = []
        var highlighted = 1
        var chat: [ChatMessage] = []
    }

    private let lock = NSLock()
    private let started: Date
    private var sessions: [Session] = []
    private var events: [AgentEvent] = []
    private var files: [String: String] = [:]
    private var folders: Set<String> = []
    private var clipboard = "Copied on the demo computer"
    private var volume = VolumeState(ok: true, level: 40, muted: false)
    private var frontApp = "Terminal"
    private var pointer = CGPoint(x: 0.62, y: 0.55)
    private var typed = ""
    private var secondQuestionAsked = false
    private var counter = 0
    private let now: () -> Date

    private static let home = "/Users/demo"
    private static let project = home + "/projects/shop"

    init(now: @escaping () -> Date = Date.init) {
        self.now = now
        started = now()
        seed()
    }

    // MARK: Answering

    func respond(_ path: String, method: String, body: Data?) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        askSecondQuestionIfDue()
        guard let url = URLComponents(string: path) else { throw MeshClient.MeshError.badURL }
        let query = Dictionary((url.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        let json = body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        let parts = url.path.split(separator: "/").map(String.init)

        if parts.first == "agents" { return try agentsRoute(Array(parts.dropFirst()), method: method, query: query, json: json) }
        switch (method, url.path) {
        case ("GET", "/health"):
            return try encode(HealthInfo(ok: true, host: Machine.demoHost, platform: "darwin", arch: "arm64", uptimeSec: 86_400,
                                         meshdVersion: BuildInfo.version, capabilities: Self.capabilities))
        case ("GET", "/stats"): return try encode(stats())
        case ("GET", "/tailnet"): return try encode(TailnetSnapshot(ok: true, peers: []))
        case ("GET", "/events"):
            let since = query["since"] ?? ""
            return try encode(events.filter { $0.createdISO > since })
        case ("GET", "/usage"): return try encode(usage())
        case (_, "/doctor"), (_, "/doctor/fix"): return try encode(doctor())
        case ("GET", "/screen.jpg"): return try screen(width: Int(query["width"] ?? "") ?? 480)
        case ("GET", "/displays"):
            return try encode(DisplayList(ok: true, displays: [DisplayInfo(index: 1, x: 0, y: 0, width: 1440, height: 900, main: true, name: "Demo display")]))
        case ("GET", "/input"): return try encode(InputStatus(ok: true, trusted: true))
        case ("POST", "/input"): if let body { apply(try JSONDecoder().decode([String: [InputEvent]].self, from: body)["events"] ?? []) }
        case ("GET", "/clipboard"): return try encode(["text": clipboard])
        case ("POST", "/clipboard"): clipboard = json["text"] as? String ?? clipboard
        case ("POST", "/volume"):
            if let level = json["level"] as? Int { volume.level = min(100, max(0, level)) }
            if let delta = json["delta"] as? Int { volume.level = min(100, max(0, (volume.level ?? 0) + delta)) }
            if let muted = json["muted"] as? Bool { volume.muted = muted }
            return try encode(volume)
        case ("GET", "/apps"):
            let names = ["Terminal", "Notes", "Safari", "Finder"]
            return try encode(AppList(ok: true, front: frontApp, running: names.map { MacApp(name: $0, front: $0 == frontApp) },
                                      installed: names + ["Calendar", "Music"]))
        case ("POST", "/apps"): frontApp = json["activate"] as? String ?? "Terminal"
        case ("GET", "/built-apps"): return try encode(MeshAppList(apps: []))
        case ("POST", "/system"): return try encode(SystemResult(ok: true, exitCode: 0, action: json["action"] as? String))
        case ("GET", "/fs"): return try encode(listing(query["path"] ?? Self.home))
        case ("GET", "/fs/read"):
            guard let path = query["path"], let text = files[path] else { throw MeshClient.MeshError.refused(404, "no such file on the demo computer") }
            return try encode(FsFile(path: path, text: text, truncated: false))
        case ("POST", "/fs/write"):
            if let path = query["path"], let body {
                guard files[path] == nil else { throw MeshClient.MeshError.refused(409, "that file already exists") }
                files[path] = String(decoding: body, as: UTF8.self)
            }
        case ("POST", "/fs/mkdir"): if let path = json["path"] as? String { folders.insert(path) }
        case ("POST", _): break // push tokens, open-url and the like: accepted, nothing to do
        default: throw MeshClient.MeshError.refused(404, "the demo computer has no \(url.path)")
        }
        return try encode(["ok": true])
    }

    private func encode<T: Encodable>(_ value: T) throws -> Data { try JSONEncoder().encode(value) }

    // MARK: Sessions

    private func agentsRoute(_ parts: [String], method: String, query: [String: String], json: [String: Any]) throws -> Data {
        guard let name = parts.first else { return try encode(sessions.map(agent)) }
        if method == "POST", name == "new" {
            let wanted = (json["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "session"
            guard !sessions.contains(where: { $0.name == wanted }) else { throw MeshClient.MeshError.refused(409, "\(wanted) already exists") }
            let cmd = (json["cmd"] as? String ?? "").split(separator: " ").first.map(String.init) ?? "shell"
            var session = Session(name: wanted, type: cmd, title: wanted, cwd: json["cwd"] as? String ?? Self.home, status: "idle",
                                  lines: cmd == "shell" ? ["demo@demo-mac ~ %"] : ["\(cmd) (demo)", "", "❯"])
            if let text = json["initialText"] as? String { type(text, into: &session) }
            sessions.append(session)
            return try encode(["ok": true])
        }
        guard let index = sessions.firstIndex(where: { $0.name == name }) else { throw MeshClient.MeshError.refused(404, "no session named \(name)") }
        switch (method, parts.dropFirst().first) {
        case ("DELETE", nil):
            sessions.remove(at: index)
        case ("GET", "panes"):
            return try encode(PaneList(name: name, panes: [pane(sessions[index])]))
        case ("GET", "output"):
            let count = max(1, Int(query["lines"] ?? "") ?? 80)
            return try encode(AgentOutput(name: name, lines: Array(screenLines(sessions[index]).suffix(count))))
        case ("GET", "chat"):
            let session = sessions[index]
            return try encode(ChatFeed(name: name, source: session.chat.isEmpty ? "output" : session.type, cursor: nil, messages: session.chat))
        case ("POST", "send"):
            if let text = json["text"] as? String, !text.isEmpty { type(text, into: &sessions[index]) }
            if let key = json["key"] as? String { press(key, in: &sessions[index]) }
        default:
            throw MeshClient.MeshError.refused(400, "the demo computer keeps one pane per session")
        }
        return try encode(["ok": true])
    }

    private func pane(_ s: Session) -> Pane {
        Pane(paneId: "%\(s.name)", windowIndex: 0, paneIndex: 0, command: s.type, active: true, windowName: s.type, currentPath: s.cwd)
    }

    private func agent(_ s: Session) -> Agent {
        Agent(name: s.name, sessionId: "demo-\(s.name)", title: s.title, windows: 1, createdISO: iso(started.addingTimeInterval(-5_400)),
              attached: true, agentType: s.type, memMB: s.type == "shell" ? 12 : 410, cpuPct: s.status == "working" ? 18 : 1,
              panes: [pane(s)], status: s.status, lastEventLevel: events.last { $0.session == s.name }?.level,
              lastEventISO: events.last { $0.session == s.name }?.createdISO)
    }

    private func screenLines(_ s: Session) -> [String] {
        guard !s.options.isEmpty else { return s.lines }
        return s.lines + s.options.enumerated().map { "\($0.offset + 1 == s.highlighted ? "❯" : " ") \($0.offset + 1). \($0.element)" }
            + ["", "Enter to confirm · Esc to cancel"]
    }

    private func press(_ key: String, in s: inout Session) {
        guard !s.options.isEmpty else {
            if key == "ctrl-c" { s.lines.append("^C"); s.status = "idle" }
            return
        }
        switch key.lowercased() {
        case "up": s.highlighted = max(1, s.highlighted - 1)
        case "down": s.highlighted = min(s.options.count, s.highlighted + 1)
        case "enter": answer(s.highlighted, in: &s)
        case "escape", "esc", "ctrl-c": answer(s.options.count, in: &s)
        default: break
        }
    }

    private func type(_ raw: String, into s: inout Session) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.options.isEmpty {
            if let pick = Int(text), (1...s.options.count).contains(pick) { return answer(pick, in: &s) }
            if text.isEmpty { return answer(s.highlighted, in: &s) }
            answer(s.options.count, in: &s)
        }
        guard !text.isEmpty else { return }
        if s.type == "shell" {
            if s.lines.last?.hasSuffix("%") == true { s.lines.removeLast() }
            s.lines += ["demo@demo-mac ~ % \(text)"] + shellOutput(text) + ["demo@demo-mac ~ %"]
        } else {
            if s.lines.last == "❯" { s.lines.removeLast() }
            s.lines += ["> \(text)", "", "● \(Self.cannedReply)", "", "❯"]
            say("user", text, in: &s)
            say("assistant", Self.cannedReply, in: &s)
        }
    }

    /// The last option is always the "no".
    private func answer(_ pick: Int, in s: inout Session) {
        let accepted = pick < s.options.count
        s.lines.append("  ⎿ \(s.options[pick - 1])")
        s.options = []
        s.highlighted = 1
        let result = accepted
            ? (s.name == "checkout-fix" ? "All 42 tests pass. The checkout total now includes tax." : "Pushed the docs branch. Nothing else to do.")
            : "Understood. I left it alone; tell me what to do instead."
        s.lines += ["", "● \(result)", "", "❯"]
        s.status = "idle"
        say("assistant", result, in: &s)
        record(session: s, level: "info", title: "\(s.type.capitalized) finished", body: result)
    }

    private func shellOutput(_ command: String) -> [String] {
        switch command {
        case "ls": return ["README.md   cart.ts   cart.test.ts"]
        case "pwd": return [Self.project]
        case "git status": return ["On branch checkout-fix", "Changes not staged for commit:", "  modified:   cart.ts"]
        default: return ["\(command): nothing runs on the demo computer"]
        }
    }

    private func say(_ role: String, _ text: String, tool: ChatToolInfo? = nil, in s: inout Session) {
        counter += 1
        s.chat.append(ChatMessage(id: "demo-\(s.name)-\(counter)", ts: iso(now()), role: role, text: text, tool: tool))
    }

    private func record(session s: Session, level: String, title: String, body: String, at date: Date? = nil) {
        counter += 1
        events.append(AgentEvent(id: "demo-\(Int(started.timeIntervalSince1970))-\(counter)", host: Machine.demoHost, source: s.type,
                                 session: s.name, level: level, title: title, body: body, createdISO: iso(date ?? now()),
                                 replyable: true, pane: "%\(s.name)", sessionId: "demo-\(s.name)", cwd: s.cwd))
    }

    /// Half a minute in, the second agent asks something, so the alert, the bell and the
    /// watch can be seen reacting instead of only showing what was already there.
    private func askSecondQuestionIfDue() {
        guard !secondQuestionAsked, now().timeIntervalSince(started) > 30 else { return }
        secondQuestionAsked = true
        guard let i = sessions.firstIndex(where: { $0.name == "docs-update" }) else { return }
        sessions[i].lines += ["", "● Bash(git push origin docs-update)", "", "Do you want to push this branch?"]
        sessions[i].options = ["Yes", "No, tell me what to do instead"]
        sessions[i].status = "waiting"
        record(session: sessions[i], level: "warning", title: "Codex needs your permission", body: "git push origin docs-update")
    }

    // MARK: Sample data

    private func seed() {
        var fix = Session(name: "checkout-fix", type: "claude", title: "Fix the checkout total", cwd: Self.project, status: "waiting", lines: [
            "> The checkout total leaves out tax. Please fix it.", "",
            "● Read(cart.ts)", "  ⎿ Read 84 lines", "",
            "● Update(cart.ts)", "  ⎿ 1 line changed",
            "      - return subtotal", "      + return subtotal + tax(subtotal, region)", "",
            "● Bash(npm test)", "", "Do you want to run this command?"],
            options: ["Yes", "Yes, and don't ask again for npm test", "No, tell me what to do instead"])
        say("user", "The checkout total leaves out tax. Please fix it.", in: &fix)
        say("assistant", "Found it: `cart.ts` returns the subtotal without tax. I changed one line and want to run the tests.", in: &fix)
        say("tool", "", tool: ChatToolInfo(name: "Bash", input: "npm test"), in: &fix)
        let docs = Session(name: "docs-update", type: "codex", title: "Update the README", cwd: Self.project, status: "working", lines: [
            "> Update the README for the new install steps.", "", "● Edited README.md", "  ⎿ 12 lines changed", "", "● Checking the links…"])
        let shell = Session(name: "shell", type: "shell", title: "shell", cwd: Self.project, status: "idle", lines: ["demo@demo-mac ~ %"])
        sessions = [fix, docs, shell]
        record(session: fix, level: "warning", title: "Claude needs your permission", body: "npm test", at: started.addingTimeInterval(-120))
        folders = [Self.home, Self.home + "/projects", Self.project]
        files = [
            Self.project + "/README.md": "# Shop\n\nSample project on the demo computer.\n",
            Self.project + "/cart.ts": "export function total(subtotal: number, region: string) {\n  return subtotal + tax(subtotal, region)\n}\n",
            Self.project + "/cart.test.ts": "test('total includes tax', () => {\n  expect(total(100, 'CA')).toBe(107.25)\n})\n",
        ]
    }

    private func listing(_ path: String) -> FsListing {
        guard folders.contains(path) else { return FsListing(ok: false, error: "no such folder on the demo computer") }
        func isChild(_ p: String) -> Bool { p != path && (p as NSString).deletingLastPathComponent == path }
        let stamp = iso(started)
        let rows = folders.filter(isChild).sorted().map { FsEntry(name: ($0 as NSString).lastPathComponent, path: $0, kind: "dir", size: 0, modifiedISO: stamp) }
            + files.filter { isChild($0.key) }.sorted { $0.key < $1.key }
                .map { FsEntry(name: ($0.key as NSString).lastPathComponent, path: $0.key, kind: "file", size: $0.value.utf8.count, modifiedISO: stamp) }
        return FsListing(ok: true, path: path, parent: path == Self.home ? nil : (path as NSString).deletingLastPathComponent, home: Self.home, entries: rows)
    }

    private func stats() -> Stats {
        let wave = (sin(now().timeIntervalSince(started) / 9) + 1) / 2
        return Stats(host: Machine.demoHost, platform: "darwin", cpuPct: (14 + wave * 22).rounded(), load: [1.8, 1.6, 1.4],
                     mem: MemInfo(usedMB: 9_830, totalMB: 16_384, pct: 60), disk: DiskInfo(path: "/", usedGB: 212, totalGB: 494, pct: 43),
                     topProcs: [ProcInfo(pid: 501, cmd: "claude", cpuPct: 11, memMB: 410, memPct: 2.5),
                                ProcInfo(pid: 502, cmd: "codex", cpuPct: 7, memMB: 380, memPct: 2.3)],
                     agentsCount: sessions.count)
    }

    private func usage() -> UsageSnapshot {
        UsageSnapshot(fetchedAt: iso(now()), providers: [
            UsageProvider(id: "claude", displayName: "Claude (sample)", plan: "Sample plan", limits: [
                UsageLimit(label: "Session", usedPct: 38, resetsAtISO: iso(started.addingTimeInterval(9_000)), periodDurationMs: 18_000_000),
                UsageLimit(label: "Weekly", usedPct: 21, resetsAtISO: iso(started.addingTimeInterval(300_000)), periodDurationMs: 604_800_000)])])
    }

    private func doctor() -> DoctorReport {
        let ok = DoctorReport.Check(ok: true, detail: "ready (sample)")
        return DoctorReport(ok: true, host: Machine.demoHost, platform: "darwin", version: BuildInfo.version, bind: "demo",
                            checks: ["token": ok, "input": ok, "screen": ok, "mux": ok, "push": ok],
                            agents: [.init(name: "claude"), .init(name: "codex"), .init(name: "shell")])
    }

    private func iso(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: date)
    }

    // MARK: Screen and input

    private func apply(_ batch: [InputEvent]) {
        for e in batch {
            switch e.t {
            case "move": pointer = CGPoint(x: min(1, max(0, pointer.x + (e.dx ?? 0) / 1440)), y: min(1, max(0, pointer.y + (e.dy ?? 0) / 900)))
            case "moveTo": pointer = CGPoint(x: min(1, max(0, e.x ?? pointer.x)), y: min(1, max(0, e.y ?? pointer.y)))
            case "text": typed += e.s ?? ""; frontApp = "Notes"
            case "key" where e.key == "delete" || e.key == "backspace": typed = String(typed.dropLast())
            case "key" where e.key == "return" || e.key == "enter": typed += "\n"
            default: break
            }
        }
        typed = String(typed.suffix(400))
    }

    private func screen(width wanted: Int) throws -> Data {
        let width = min(1440, max(240, wanted)), height = width * 900 / 1440
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw MeshClient.MeshError.decode }
        ctx.scaleBy(x: CGFloat(width) / 1440, y: CGFloat(height) / 900)
        // Coordinates below are top-left like a screen; CoreGraphics counts from the bottom.
        func fill(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat, _ g: CGFloat, _ b: CGFloat, radius: CGFloat = 0) {
            ctx.setFillColor(CGColor(red: r, green: g, blue: b, alpha: 1))
            ctx.addPath(CGPath(roundedRect: CGRect(x: x, y: 900 - y - h, width: w, height: h), cornerWidth: radius, cornerHeight: radius, transform: nil))
            ctx.fillPath()
        }
        func draw(_ text: String, _ x: CGFloat, _ y: CGFloat, size: CGFloat = 17, white: CGFloat = 0.92, font: String = "Menlo") {
            let attributes = [kCTFontAttributeName: CTFontCreateWithName(font as CFString, size, nil),
                              kCTForegroundColorAttributeName: CGColor(red: white, green: white, blue: white, alpha: 1)] as CFDictionary
            guard let string = CFAttributedStringCreate(nil, text as CFString, attributes) else { return }
            ctx.textPosition = CGPoint(x: x, y: 900 - y)
            CTLineDraw(CTLineCreateWithAttributedString(string), ctx)
        }
        fill(0, 0, 1440, 900, 0.13, 0.22, 0.38)
        fill(0, 0, 1440, 30, 0.08, 0.10, 0.14)
        draw("\(frontApp)   File   Edit   View", 20, 21, size: 15, font: "Helvetica")
        draw("Demo computer", 1290, 21, size: 15, font: "Helvetica")
        fill(60, 70, 820, 620, 0.09, 0.10, 0.12, radius: 12)
        draw("checkout-fix", 400, 95, size: 15, white: 0.6, font: "Helvetica")
        let shown = screenLines(sessions.first ?? Session(name: "", type: "", title: "", cwd: "", status: "", lines: ["No sessions"]))
        let wrapped = shown.flatMap { line in
            line.count <= 76 ? [line] : stride(from: 0, to: line.count, by: 76).map { String(line.dropFirst($0).prefix(76)) }
        }
        for (row, line) in wrapped.suffix(23).enumerated() {
            draw(line, 80, 130 + CGFloat(row) * 24)
        }
        fill(930, 130, 440, 420, 0.98, 0.96, 0.88, radius: 12)
        draw("Notes", 950, 162, size: 18, white: 0.35, font: "Helvetica")
        let note = typed.isEmpty ? "Type from your phone or watch" : typed
        var row = 0
        for paragraph in note.components(separatedBy: "\n") {
            var rest = Substring(paragraph)
            repeat {
                draw(String(rest.prefix(38)), 950, 200 + CGFloat(row) * 26, white: typed.isEmpty ? 0.6 : 0.1)
                rest = rest.dropFirst(38); row += 1
            } while !rest.isEmpty && row < 13
        }
        fill(470, 820, 500, 62, 0.25, 0.32, 0.44, radius: 16)
        for i in 0..<6 { fill(490 + CGFloat(i) * 80, 828, 46, 46, 0.35 + CGFloat(i) * 0.08, 0.6, 0.9 - CGFloat(i) * 0.1, radius: 10) }
        let tip = CGPoint(x: pointer.x * 1440, y: 900 - pointer.y * 900)
        ctx.addLines(between: [tip, CGPoint(x: tip.x, y: tip.y - 28), CGPoint(x: tip.x + 8, y: tip.y - 21), CGPoint(x: tip.x + 20, y: tip.y - 20)])
        ctx.closePath()
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1)); ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1)); ctx.setLineWidth(2)
        ctx.drawPath(using: .fillStroke)

        let out = NSMutableData()
        guard let image = ctx.makeImage(), let sink = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { throw MeshClient.MeshError.decode }
        CGImageDestinationAddImage(sink, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(sink) else { throw MeshClient.MeshError.decode }
        return out as Data
    }
}
