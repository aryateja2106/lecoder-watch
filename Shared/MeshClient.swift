import Foundation
import CoreGraphics

/// Talks to a single machine's `meshd` over Tailscale. iPhone-only (the watch never calls this).
struct MeshClient {
    let machine: Machine

    /// Tailscale does not always find a direct path. When it falls back to a DERP
    /// relay a single round trip measures ~0.5s, so 3s was declaring healthy machines
    /// dead. The phone can afford to wait; the watch polls three machines over two
    /// addresses each and cannot, so it keeps a tight budget and backs off instead.
    var timeout: TimeInterval = {
        #if os(watchOS)
        return 1.5
        #else
        return 8
        #endif
    }()

    /// The capabilities this machine's daemon advertised on `/health` (or in the
    /// relayed snapshot), passed in by the caller. The 0.5.0 protocol additions are
    /// gated on these so the app keeps working against deployed 0.4.1 daemons:
    /// when the list is absent or lacks a capability, the gated query params below
    /// are silently omitted — the request degrades to exactly what an old daemon
    /// serves anyway — and the gated *methods* refuse with `.unsupported` instead
    /// of 404ing a daemon that never grew the route.
    var capabilities: [String]? = nil

    /// Whether the daemon advertised a capability. `nil` capabilities read as
    /// "assume old daemon" — the conservative answer for everything gated.
    func supports(_ capability: String) -> Bool {
        capabilities?.contains(capability) ?? false
    }

    /// Set once at launch by `DemoMachine.install()`. Returns nil for every real machine;
    /// a hook rather than a direct call so this file still compiles on its own in the checks.
    static var answerLocally: ((Machine, _ path: String, _ method: String, _ body: Data?) throws -> Data?)?

    enum MeshError: Error {
        case badURL, http(Int), decode
        /// The daemon did not advertise the named capability, so the call was
        /// refused client-side rather than sent to a route that does not exist.
        case unsupported(String)
        /// The daemon answered non-2xx with a reason in its `error` field. Kept as
        /// text because "pane w9:p2 not found" tells the user what to do and a bare
        /// 400 does not — the refusal used to be thrown away with the body.
        ///
        /// The status travels WITH the reason rather than replacing it: meshd answers
        /// 401 as `{"error":"unauthorized"}`, so a refusal that dropped the code would
        /// have made every expired token look like an ordinary failure and silently
        /// taken the "run mesh pair" prompt off the screen.
        case refused(Int, String)

        var statusCode: Int? {
            switch self {
            case .http(let code), .refused(let code, _): return code
            case .badURL, .decode, .unsupported: return nil
            }
        }

        var reason: String? {
            switch self {
            case .refused(_, let why): return why
            case .unsupported(let cap): return "this machine's daemon is too old for \(cap)"
            case .http(let code): return "the machine answered \(code)"
            case .badURL, .decode: return nil
            }
        }
    }

    /// The `error` string out of a daemon refusal body, or nil when the body is not
    /// one (an HTML proxy page, an empty 502). Trimmed to one line so a stray stack
    /// trace cannot push the rest of the screen off.
    static func daemonReason(in data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let why = obj["error"] as? String else { return nil }
        let line = why.split(separator: "\n").first.map(String.init) ?? why
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : String(trimmed.prefix(200))
    }

    private func request(_ path: String, method: String = "GET", body: Data? = nil) async throws -> Data {
        try await requestFrame(path, method: method, body: body).data
    }

    /// `request` with the response kept. Everything used to discard it, so a caller
    /// could not tell a cropped frame from a whole display — and the watch answered by
    /// zooming a crop that was already the zoom, which is why text got *worse* the
    /// further you zoomed in.
    ///
    /// Every address reaches the same daemon, so the next one is only worth trying
    /// when this one got no answer out of it. A 4xx IS its answer — 401 bad token, 404
    /// no such session, 409 already running — and trying on used to re-send every
    /// refused POST and then throw the LAST error: on a phone without MagicDNS that is
    /// "hostname could not be found" from the bare-name address, in place of the
    /// daemon's own refusal. Transport failures and 5xx still move on, and if every
    /// address fails a daemon's 5xx outranks a later transport error for the same reason.
    private func requestFrame(_ path: String, method: String = "GET",
                              body: Data? = nil) async throws -> (data: Data, response: HTTPURLResponse?) {
        if let data = try Self.answerLocally?(machine, path, method, body) { return (data, nil) }
        guard !machine.baseURLs.isEmpty else {
            throw MeshError.badURL
        }
        var answered: Error?
        var lastError: Error?
        for base in machine.baseURLs {
            guard let url = URL(string: path, relativeTo: base) else { continue }
            var req = URLRequest(url: url)
            req.httpMethod = method
            req.timeoutInterval = timeout
            req.setValue("Bearer \(machine.token)", forHTTPHeaderField: "Authorization")
            if let body {
                req.httpBody = body
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            let data: Data, resp: URLResponse
            do {
                (data, resp) = try await URLSession.shared.data(for: req)
            } catch {
                // Cancelled (a newer search, a deadline, a closed screen) is not this
                // address failing, and the next one would only be cancelled too.
                if Task.isCancelled { throw error }
                lastError = error
                continue
            }
            guard let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) else {
                return (data, resp as? HTTPURLResponse)
            }
            // The daemon puts its reason in the body of every refusal it authors.
            // Throwing the status alone reduced "herdr pane not found" and
            // "unsupported key" to an indistinguishable 400.
            let refusal = Self.daemonReason(in: data)
                .map { MeshError.refused(http.statusCode, $0) } ?? MeshError.http(http.statusCode)
            // 421 is the Host guard refusing the NAME this address was dialled by, not the
            // request: another address (the ip vs the bare name) can be accepted.
            if (400...499).contains(http.statusCode) && http.statusCode != 421 { throw refusal }
            answered = refusal
        }
        throw answered ?? lastError ?? MeshError.badURL
    }

    /// Redeem a one-time pairing code (`mesh pair` on the machine) for its real
    /// token. This is the only call that runs without one, so it is deliberately
    /// static — there is no configured `Machine` yet, which is the point.
    static func claimPair(address: String, port: Int, code: String) async throws -> PairResult {
        let host = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, let url = URL(string: "http://\(host):\(port)/pair/claim") else {
            throw MeshError.badURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 10
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(["code": normalizedPairingCode(code)])
        let (data, resp) = try await URLSession.shared.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw MeshError.http(http.statusCode)
        }
        return try JSONDecoder().decode(PairResult.self, from: data)
    }

    func health() async throws -> Bool {
        _ = try await request("/health")
        return true
    }

    func healthInfo() async throws -> HealthInfo {
        let data = try await request("/health")
        return try JSONDecoder().decode(HealthInfo.self, from: data)
    }

    func stats() async throws -> Stats {
        let data = try await request("/stats")
        return try JSONDecoder().decode(Stats.self, from: data)
    }

    /// Setup truth for this machine. `fix: true` POSTs /doctor/fix, which makes macOS
    /// show the Accessibility and Screen Recording dialogs on that Mac — the only way
    /// to prompt for them, since TCC only ever asks from the process that needs the
    /// grant. The report comes back either way so the UI can show what still failed.
    func doctor(fix: Bool = false) async throws -> DoctorReport {
        let data = try await request(fix ? "/doctor/fix" : "/doctor", method: fix ? "POST" : "GET")
        return try JSONDecoder().decode(DoctorReport.self, from: data)
    }

    func agents() async throws -> [Agent] {
        let data = try await request("/agents")
        return try JSONDecoder().decode([Agent].self, from: data)
    }

    func usage() async throws -> UsageSnapshot {
        let data = try await request("/usage")
        return try JSONDecoder().decode(UsageSnapshot.self, from: data)
    }

    /// Whole main screen, or one display when `display` is given (1-based).
    ///
    /// `width` is the longest edge; meshd clamps it to 240…2000 and defaults to 480.
    /// It used to be honoured ONLY on the `?display=` path, so a caller that did not name
    /// a display silently got 480px however much detail it asked for — and the client only
    /// names a display when the Mac has more than one. On a single-display Mac, which is
    /// most of them, no width could ever take effect. Both paths now carry it.
    /// meshd 0.5.0+ ("screenRegion"): `rect` crops to a normalized region of the
    /// display — x, y, w, h in 0…1, top-left origin, the same rect
    /// `visibleRect(zoom:pan:containerAspect:imageAspect:)` computes — captured at
    /// NATIVE pixel resolution, which is what makes zoom sharp instead of a blur of
    /// stretched downsample. `quality` (1…100) sets the JPEG encode quality. Both are
    /// sent only when `capabilities` advertise "screenRegion": an old daemon ignores
    /// unknown params but must never be *interpreted* as having cropped, so the
    /// client simply never asks one for a crop.
    func screenImage(display: Int? = nil, width: Int? = nil,
                     rect: CGRect? = nil, quality: Int? = nil) async throws -> Data {
        try await screenFrame(display: display, width: width, rect: rect, quality: quality).data
    }

    /// The header meshd stamps on a frame it really cropped, carrying the region it
    /// served as `x,y,w,h` normalized (install/payload/meshd/input.ts). Named once,
    /// here, because check-inspect-crop.sh compares this literal against the daemon's.
    static let screenRectHeader = "x-mesh-rect"

    /// Parse `screenRectHeader`. Absent, malformed or degenerate = "no crop", which is
    /// the only safe reading: a caller that guesses a crop from, say, the aspect ratio
    /// draws the picture somewhere it is not, and on the phone that moves every
    /// tap-to-place-cursor away from the thing it was aimed at.
    static func servedRect(header: String?) -> CGRect? {
        let n = (header ?? "").split(separator: ",").compactMap {
            Double($0.trimmingCharacters(in: .whitespaces))
        }
        guard n.count == 4, n[2] > 0, n[3] > 0 else { return nil }
        return CGRect(x: n[0], y: n[1], width: n[2], height: n[3])
    }

    /// The query both entry points send, written once so a parameter can never again be
    /// honoured on one path and quietly dropped on the other — that is exactly how
    /// `width` came to work only when a display was named, which on a single-display
    /// Mac (most of them) meant never.
    private func screenImageQuery(display: Int?, width: Int?,
                                  rect: CGRect?, quality: Int?) -> String {
        var query: [String] = []
        if let display { query.append("display=\(display)") }
        if let width { query.append("width=\(min(2000, max(240, width)))") }
        if supports("screenRegion") {
            if let rect {
                // Clamp into the unit square and drop degenerate slivers — the daemon
                // rejects w/h ≤ 0.01 with a 400, and a full frame beats a hard error.
                let x = min(max(Double(rect.origin.x), 0), 1)
                let y = min(max(Double(rect.origin.y), 0), 1)
                let w = min(max(Double(rect.size.width), 0), 1 - x)
                let h = min(max(Double(rect.size.height), 0), 1 - y)
                if w > 0.01, h > 0.01 {
                    query.append(String(format: "x=%.4f&y=%.4f&w=%.4f&h=%.4f", x, y, w, h))
                }
            }
            if let quality { query.append("q=\(min(100, max(1, quality)))") }
        }
        return query.isEmpty ? "" : "?" + query.joined(separator: "&")
    }

    /// `screenImage`, plus the region the daemon says the bytes actually cover — nil
    /// when it served the whole display. The caller needs this to know whether to
    /// magnify the frame itself or leave it alone; it must never be inferred.
    func screenFrame(display: Int? = nil, width: Int? = nil,
                     rect: CGRect? = nil, quality: Int? = nil) async throws -> (data: Data, rect: CGRect?) {
        let query = screenImageQuery(display: display, width: width, rect: rect, quality: quality)
        let (data, response) = try await requestFrame("/screen.jpg" + query)
        return (data, MeshClient.servedRect(header: response?.value(forHTTPHeaderField: MeshClient.screenRectHeader)))
    }

    func displays() async throws -> DisplayList {
        let data = try await request("/displays")
        return try JSONDecoder().decode(DisplayList.self, from: data)
    }

    func tailnet() async throws -> TailnetSnapshot {
        let data = try await request("/tailnet")
        return try JSONDecoder().decode(TailnetSnapshot.self, from: data)
    }

    func events(since: String? = nil) async throws -> [AgentEvent] {
        let query = since.map { "?since=\($0.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? $0)" } ?? ""
        let data = try await request("/events\(query)")
        return try JSONDecoder().decode([AgentEvent].self, from: data)
    }

    func panes(agent: String) async throws -> [Pane] {
        let data = try await request("/agents/\(Self.pathSegment(agent))/panes")
        return try JSONDecoder().decode(PaneList.self, from: data).panes
    }

    /// meshd 0.5.0+ ("captureJoin"): `join` unwraps soft-wrapped physical lines back
    /// into logical ones (`capture-pane -J`), and `plain` additionally strips
    /// box-drawing and braille-spinner glyphs and collapses space runs — the reader
    /// mode a 21-column watch needs. Sent only when the daemon advertises the
    /// capability; against an old daemon the flags are dropped and the output is
    /// byte-identical to today's.
    func output(agent: String, lines: Int = 80, pane: String? = nil,
                join: Bool = false, plain: Bool = false, ansi: Bool = false) async throws -> AgentOutput {
        var path = "/agents/\(Self.pathSegment(agent))/output?lines=\(lines)"
        // meshd 0.8 ("captureAnsi"): keep SGR colour escapes and report the cursor cell.
        if ansi && supports("captureAnsi") { path += "&ansi=1" }
        if let pane, !pane.isEmpty {
            let enc = pane.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? pane
            path += "&pane=\(enc)"
        }
        if supports("captureJoin") {
            if join { path += "&join=1" }
            if plain { path += "&plain=1" }
        }
        let data = try await request(path)
        return try JSONDecoder().decode(AgentOutput.self, from: data)
    }

    /// meshd 0.5.0+ ("paste"): `paste: true` asks the daemon to deliver multi-line
    /// text via `load-buffer` + bracketed `paste-buffer` instead of keystrokes, so a
    /// TUI like Claude Code receives one paste rather than a submit per newline. The
    /// flag is only put on the wire when advertised; the daemon itself also falls
    /// back to the send-keys path when the buffer route fails, so either end being
    /// old degrades to today's behavior.
    func send(agent: String, text: String? = nil, key: String? = nil, pane: String? = nil,
              paste: Bool = false) async throws {
        var payload: [String: Any] = [:]
        if let text { payload["text"] = text }
        if let key { payload["key"] = key }
        if let pane, !pane.isEmpty { payload["pane"] = pane }
        if paste, supports("paste") { payload["paste"] = true }
        let body = try JSONSerialization.data(withJSONObject: payload)
        _ = try await request("/agents/\(Self.pathSegment(agent))/send", method: "POST", body: body)
    }

    /// Create a new rmux session (optionally launching a command, e.g. "claude" / "codex").
    ///
    /// `cols`/`rows` (meshd 0.5.0+) set the new PTY's size, so a session created
    /// from the wrist can be 60×30 instead of a default 80×24 that wraps four times
    /// on a watch. Sent unconditionally: the daemon reads only the fields it knows,
    /// so an old one ignores them and creates the session at its default size —
    /// harmless, and gating would buy nothing.
    func newSession(name: String, cmd: String? = nil, cwd: String? = nil, initialText: String? = nil,
                    cols: Int? = nil, rows: Int? = nil) async throws {
        var payload: [String: Any] = ["name": name]
        if let cmd, !cmd.isEmpty { payload["cmd"] = cmd }
        if let cwd, !cwd.isEmpty { payload["cwd"] = cwd }
        if let initialText, !initialText.isEmpty { payload["initialText"] = initialText }
        if let cols, cols > 0 { payload["cols"] = cols }
        if let rows, rows > 0 { payload["rows"] = rows }
        let body = try JSONSerialization.data(withJSONObject: payload)
        _ = try await request("/agents/new", method: "POST", body: body)
    }

    // MARK: - Remote files (endpoints live since 0.4.x — /fs ships in every deployed daemon)

    /// List a directory on the machine. `nil` path = the daemon's home directory.
    func fsList(path: String? = nil) async throws -> FsListing {
        let query = path.map {
            "?path=\($0.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? $0)"
        } ?? ""
        let data = try await request("/fs\(query)")
        return try JSONDecoder().decode(FsListing.self, from: data)
    }

    /// Read a text file off the machine, capped at `max` bytes (the daemon says when it cut).
    func fsRead(path: String, max: Int = 65536) async throws -> FsFile {
        let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? path
        let data = try await request("/fs/read?path=\(encoded)&max=\(max)")
        return try JSONDecoder().decode(FsFile.self, from: data)
    }

    /// Write a small text file on the machine (parents created; never over an existing file).
    func fsWrite(path: String, text: String) async throws {
        let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? path
        _ = try await request("/fs/write?path=\(encoded)&mkdirs=1", method: "POST", body: Data(text.utf8))
    }

    /// Create a directory (recursively, like `mkdir -p`) on the machine.
    func fsMkdir(path: String) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["path": path])
        _ = try await request("/fs/mkdir", method: "POST", body: body)
    }

    /// One path segment of a URL, with everything that could end the segment escaped.
    ///
    /// `.urlPathAllowed` deliberately permits `/`, because it is meant for a whole path —
    /// so the two call sites that already "encoded" the agent name were not protecting
    /// against the one character that matters. A session identified by anything other
    /// than a bare mux name — a cwd, a worktree path, later a Claude `session_id` — then
    /// produced `/agents//Users/x/y/send`, which does not match meshd's
    /// `^/agents/([^/]+)/send$` and 404s before session resolution is ever attempted.
    /// Verified against the live daemon: raw segment 404, percent-encoded 200.
    private static let pathSegmentAllowed: CharacterSet = {
        var set = CharacterSet.urlPathAllowed
        set.remove("/")
        return set
    }()

    static func pathSegment(_ raw: String) -> String {
        raw.addingPercentEncoding(withAllowedCharacters: pathSegmentAllowed) ?? raw
    }

    func newPane(agent: String) async throws {
        let body = try JSONSerialization.data(withJSONObject: [:])
        _ = try await request("/agents/\(Self.pathSegment(agent))/panes", method: "POST", body: body)
    }

    /// Kill (delete) an rmux session entirely.
    func kill(agent: String) async throws {
        _ = try await request("/agents/\(Self.pathSegment(agent))", method: "DELETE")
    }

    // MARK: - Mac remote control

    /// Is the Mac's input helper allowed to inject events yet? `?prompt=1` makes
    /// macOS raise the Accessibility dialog on that Mac.
    func inputStatus(prompt: Bool = false) async throws -> InputStatus {
        let data = try await request("/input\(prompt ? "?prompt=1" : "")")
        return try JSONDecoder().decode(InputStatus.self, from: data)
    }

    /// Batch — a drag is dozens of moves, and one request per move would be all latency.
    func input(_ events: [InputEvent]) async throws {
        guard !events.isEmpty else { return }
        let body = try JSONEncoder().encode(["events": events])
        _ = try await request("/input", method: "POST", body: body)
    }

    func clipboard() async throws -> String {
        let data = try await request("/clipboard")
        return try JSONDecoder().decode([String: String].self, from: data)["text"] ?? ""
    }

    func setClipboard(_ text: String) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["text": text])
        _ = try await request("/clipboard", method: "POST", body: body)
    }

    /// Pass `level` (0…100) or `delta`, and/or `muted`. No arguments = read current.
    @discardableResult
    func volume(level: Int? = nil, delta: Int? = nil, muted: Bool? = nil) async throws -> VolumeState {
        var payload: [String: Any] = [:]
        if let level { payload["level"] = level }
        if let delta { payload["delta"] = delta }
        if let muted { payload["muted"] = muted }
        let body = try JSONSerialization.data(withJSONObject: payload)
        let data = try await request("/volume", method: "POST", body: body)
        return try JSONDecoder().decode(VolumeState.self, from: data)
    }

    /// Running and installed apps on the Mac.
    func apps() async throws -> AppList {
        let data = try await request("/apps")
        return try JSONDecoder().decode(AppList.self, from: data)
    }

    /// Bring an app to the front, launching it if needed.
    func activateApp(_ name: String) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["activate": name])
        _ = try await request("/apps", method: "POST", body: body)
    }

    /// Open a terminal window on the machine (Terminal.app, or the desktop's emulator).
    func openTerminal() async throws {
        let body = try JSONSerialization.data(withJSONObject: ["terminal": true])
        _ = try await request("/apps", method: "POST", body: body)
    }

    /// Open the machine's own launcher — Spotlight/Raycast on a Mac, rofi/ulauncher/… on
    /// Linux (MESH_LAUNCHER in ~/.mesh/meshd.env picks it).
    func openLauncher() async throws {
        let body = try JSONSerialization.data(withJSONObject: ["launcher": true])
        _ = try await request("/apps", method: "POST", body: body)
    }

    // MARK: - Chat (meshd 0.6+, capability "chat")

    /// Structured transcript for a session, replacing client-side regex over
    /// `capture-pane` text. `since` is the opaque cursor from the previous call's
    /// `ChatFeed.cursor`; omit it for the first fetch. Callers append new messages by
    /// `id` rather than replacing the list outright.
    func chat(agent: String, since: String? = nil, limit: Int = 200) async throws -> ChatFeed {
        var path = "/agents/\(Self.pathSegment(agent))/chat?limit=\(limit)"
        if let since, !since.isEmpty {
            let enc = since.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? since
            path += "&since=\(enc)"
        }
        let data = try await request(path)
        return try JSONDecoder().decode(ChatFeed.self, from: data)
    }

    // MARK: - Exposed secrets (meshd 0.6+, capability "redact")

    func exposures() async throws -> ExposureList {
        let data = try await request("/exposures")
        return try JSONDecoder().decode(ExposureList.self, from: data)
    }

    /// Mark a fingerprinted secret rotated/ignored/open again. Returns the updated row.
    @discardableResult
    func setExposureStatus(_ fp: String, status: String) async throws -> SecretExposure {
        let body = try JSONSerialization.data(withJSONObject: ["status": status])
        let data = try await request("/exposures/\(Self.pathSegment(fp))", method: "POST", body: body)
        return try JSONDecoder().decode(SecretExposure.self, from: data)
    }

    // MARK: - Hosted apps (meshd 0.6+, capability "apps")
    //
    // An agent-built PWA or native app, published on this machine — distinct from
    // `apps()`/`activateApp(_:)` above, which list and front *running Mac processes*.

    func meshApps() async throws -> [MeshApp] {
        let data = try await request("/built-apps")
        return try JSONDecoder().decode(MeshAppList.self, from: data).apps
    }

    #if MESH_OWNER_BUILD
    /// `target`: "device" (this phone's paired iPhone, via devicectl) or "sim".
    @discardableResult
    func installMeshApp(slug: String, target: String) async throws -> MeshAppInstallResult {
        let body = try JSONSerialization.data(withJSONObject: ["target": target])
        let data = try await request("/built-apps/\(Self.pathSegment(slug))/install", method: "POST", body: body)
        return try JSONDecoder().decode(MeshAppInstallResult.self, from: data)
    }
    #endif

    /// Register this phone's APNs device token so meshd can push alerts directly.
    func registerPush(deviceToken: String) async throws {
        // Read from the embedded profile, never hardcoded: a TestFlight build's token
        // is only valid at the production gateway, and sending it to the sandbox one
        // gets BadDeviceToken — which used to make meshd drop the device for good.
        let body = try JSONSerialization.data(withJSONObject: ["token": deviceToken, "env": APNsEnvironment.current])
        _ = try await request("/push/register", method: "POST", body: body)
    }

    /// Ask THIS machine to broadcast a Wake-on-LAN magic packet for a sleeping
    /// peer. The phone can't send one itself from across the tailnet — WoL is a
    /// LAN broadcast — so any awake machine on the same network does it instead.
    ///
    /// `via` is the sleeping target's directed broadcast address (derived from its
    /// cached /health ipv4+netmask), so a peer aims the packet into the target's
    /// subnet instead of spraying its own. Deployed daemons ≥0.4.0 already accept
    /// an explicit `broadcast` in the body; omitted = today's behavior.
    func wake(mac: String, via broadcast: String? = nil) async throws {
        var payload: [String: String] = ["mac": mac]
        if let broadcast, !broadcast.isEmpty { payload["broadcast"] = broadcast }
        let body = try JSONSerialization.data(withJSONObject: payload)
        _ = try await request("/wake", method: "POST", body: body)
    }

    /// Power/session action: displaysleep, lock, screensaver, sleep.
    func system(_ action: String) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["action": action])
        _ = try await request("/system", method: "POST", body: body)
    }

    /// `system(_:)` with the truth kept: meshd 0.5.0 runs every /system action
    /// through a checked spawn and reports {ok, exitCode, stderr} honestly, so a
    /// failed `pmset` finally *looks* failed instead of rendering as success. Old
    /// daemons answer {ok:true, action} no matter what happened — `SystemResult`
    /// decodes both shapes.
    ///
    /// The two 0.5.0-only actions, "shutdown" and "restart", are refused client-side
    /// unless the daemon advertises "power": an old daemon would reject them anyway,
    /// and the UI should never offer a button the fleet cannot honor.
    func systemAction(_ action: String) async throws -> SystemResult {
        if (action == "shutdown" || action == "restart") && !supports("power") {
            throw MeshError.unsupported("power")
        }
        let body = try JSONSerialization.data(withJSONObject: ["action": action])
        let data = try await request("/system", method: "POST", body: body)
        return (try? JSONDecoder().decode(SystemResult.self, from: data))
            ?? SystemResult(ok: nil, exitCode: nil, stderr: nil, action: action, error: nil)
    }

    /// Open a link in the machine's default browser (meshd 0.5.0+, "openUrl") —
    /// the whole "browser on the wrist" flow is this plus the existing screen peek.
    /// http/https only, checked here as well as daemon-side: a `file:` or custom
    /// scheme launched on a remote Mac is an attack surface, not a feature.
    func openURL(_ url: URL) async throws {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw MeshError.badURL
        }
        guard supports("openUrl") else { throw MeshError.unsupported("openUrl") }
        let body = try JSONSerialization.data(withJSONObject: ["url": url.absoluteString])
        _ = try await request("/open", method: "POST", body: body)
    }

    /// Which Live Activity token is being registered with `uploadLAToken`.
    /// Raw values are the daemon's wire vocabulary — do not rename.
    enum LATokenKind: String {
        /// The push-to-start token: lets meshd *begin* a Live Activity remotely.
        case start
        /// A running activity's update token, scoped to one session.
        case update
    }

    /// Register a Live Activity push token so meshd can start/update/end the
    /// session card over APNs (meshd 0.5.0+, "laPush"). `session` names the mux
    /// session an update token belongs to; start tokens are session-less.
    func uploadLAToken(kind: LATokenKind, token: String, session: String? = nil) async throws {
        guard supports("laPush") else { throw MeshError.unsupported("laPush") }
        // Same environment the device token is registered with (MeshClient.registerPush).
        // Omitting it made the daemon default to sandbox, so a TestFlight build's Live
        // Activity push went to the wrong APNs gateway and was rejected.
        var payload: [String: String] = [
            "kind": kind.rawValue, "token": token, "env": APNsEnvironment.current,
        ]
        if let session, !session.isEmpty { payload["session"] = session }
        let body = try JSONSerialization.data(withJSONObject: payload)
        _ = try await request("/la/token", method: "POST", body: body)
    }

    /// Kill a single pane within a session.
    func killPane(agent: String, paneId: String) async throws {
        _ = try await request("/agents/\(Self.pathSegment(agent))/panes/\(Self.pathSegment(paneId))", method: "DELETE")
    }

    // MARK: - Hand-off (meshd 0.6+, capability "handoff")

    /// Conversations each installed CLI kept for this session's own working directory.
    func resumable(agent: String) async throws -> ResumableList {
        guard supports("handoff") else { throw MeshError.unsupported("handoff") }
        let data = try await request("/agents/\(Self.pathSegment(agent))/resumable")
        return try JSONDecoder().decode(ResumableList.self, from: data)
    }

    /// Same listing for a directory that may not have a live session yet — the
    /// new-session sheet's "Resume" section. `cwd` must be absolute; the daemon 400s
    /// otherwise, so this refuses the same way before ever sending it.
    func resumable(cwd: String) async throws -> ResumableList {
        guard supports("handoff") else { throw MeshError.unsupported("handoff") }
        guard cwd.hasPrefix("/") else { throw MeshError.badURL }
        let enc = cwd.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? cwd
        let data = try await request("/resumable?cwd=\(enc)")
        return try JSONDecoder().decode(ResumableList.self, from: data)
    }

    /// Interrupt `agent` and hand its conversation to another CLI (`to`, one of
    /// `ResumableList.targets`): the daemon writes HANDOFF.md into the session's
    /// working directory and relaunches the pane under it.
    @discardableResult
    func handoff(agent: String, to: String) async throws -> HandoffResult {
        guard supports("handoff") else { throw MeshError.unsupported("handoff") }
        let body = try JSONSerialization.data(withJSONObject: ["to": to])
        let data = try await request("/agents/\(Self.pathSegment(agent))/handoff", method: "POST", body: body)
        return try JSONDecoder().decode(HandoffResult.self, from: data)
    }

    // MARK: - Chat search (capability "chatSearch")

    /// `.urlQueryAllowed` keeps `&`, `=` and `+`, which is right for a whole query and
    /// wrong for one value: "c++" would arrive as "c  " and "a&b" as "a".
    private static let queryValueAllowed: CharacterSet = {
        var set = CharacterSet.urlQueryAllowed
        set.remove(charactersIn: "&=+#")
        return set
    }()

    /// This machine's own matches. `federate=0` because the phone asks every machine
    /// itself; letting each one fan out too would list every peer's hits twice.
    func searchChats(_ q: String, limit: Int = 20) async throws -> [ChatSearchHit] {
        guard supports("chatSearch") else { throw MeshError.unsupported("chatSearch") }
        let enc = q.addingPercentEncoding(withAllowedCharacters: Self.queryValueAllowed) ?? q
        let data = try await request("/sessions/search?q=\(enc)&limit=\(limit)&federate=0")
        return try JSONDecoder().decode(ChatSearchResults.self, from: data).results
    }

    /// How meshd would reopen a stored conversation. Starts nothing — hand the plan to
    /// `newSession(name:cmd:cwd:)`.
    func resumeChat(runtime: String, id: String) async throws -> ChatResumePlan {
        guard supports("chatSearch") else { throw MeshError.unsupported("chatSearch") }
        let body = try JSONSerialization.data(withJSONObject: [:])
        let data = try await request("/sessions/\(Self.pathSegment(runtime))/\(Self.pathSegment(id))/resume",
                                     method: "POST", body: body)
        return try JSONDecoder().decode(ChatResumePlan.self, from: data)
    }
}

// MARK: - Reading a served frame

// The two decisions `screenFrame`'s rect forces on whoever draws it. They live beside
// the protocol they come from and not in the watch view, because a self-check can
// compile this file while Watch/RemoteView.swift drags in WatchKit and cannot be built
// off a device at all — and this repo has shipped four features that were dead in the
// app while a green build said otherwise.

/// The zoom and pan the CLIENT must still apply on top of an arrived frame.
///
/// A frame with a served rect already *is* the region that was asked for, cut at
/// native pixels by `screencapture -R`. Scaling and offsetting it again shows 1/zoom
/// of the crop: at 6x that is roughly 100 real source pixels stretched across a 44mm
/// watch, which is why zooming in used to make text less readable rather than more.
/// A nil rect is the whole display — a pre-0.5.0 daemon, or one that declined the crop
/// — and there client-side zoom is the only magnification there is.
func frameTransform(servedRect: CGRect?, zoom: CGFloat, pan: CGPoint) -> (zoom: CGFloat, pan: CGPoint) {
    servedRect == nil ? (zoom, pan) : (1, .zero)
}

/// How far one sideways pan tap moves the view: exactly one viewport, so consecutive
/// taps tile the display instead of overlapping or leaping past it.
///
/// It was a hardcoded ±0.5 of the whole display while `clampedPan`'s slack is only
/// (1 - 1/zoom)/2 — 0.25 at 2x, 0.42 at 6x — so every side tap saturated against an
/// edge and left exactly three reachable columns at any zoom. That is the "I can only
/// zoom, I cannot move from one corner to another" complaint.
func panStep(zoom: CGFloat, pan: CGPoint, containerAspect: Double, imageAspect: Double) -> Double {
    Double(visibleRect(zoom: zoom, pan: pan,
                       containerAspect: containerAspect, imageAspect: imageAspect).width)
}
