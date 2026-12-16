// AppsLibraryView.swift — every web app an agent built for you, across every machine, in one list.
//
// The App Store build lists web apps only and cannot install anything: guideline 2.5.2
// forbids an app installing other apps and 3.2.2(i) a store-like list of them. Native rows
// and installing are compiled only into owner builds (MESH_OWNER_BUILD, see
// docs/self-serve-apps.md), so the store binary holds no hidden installer either.
//
// Each daemon knows only the apps published or registered on its own machine (`/built-apps`).
// Until now the phone showed them one machine at a time, three taps deep in the Terminal tab,
// so the same app built three ways on three boxes looked like three unrelated rows nobody
// compared. This screen asks every paired machine at once, groups rows by app name, and
// reuses the exact Open / Install behaviour of the per-machine screen. Reached from the
// Machines tab's library button.
import SwiftUI

struct AppsLibraryView: View {
    @EnvironmentObject var store: MeshStore

    /// One row per (machine, app). Kept flat so a group is just a filter over it.
    struct Entry: Identifiable, Hashable {
        var machine: Machine
        var app: MeshApp
        var id: String { "\(machine.host)/\(app.slug)" }
    }

    @State private var entries: [Entry] = []
    @State private var unreachable: [String] = []
    @State private var loading = false
    #if MESH_OWNER_BUILD
    @State private var installMessage: String?
    #endif

    /// Apps with the same display name on several machines sit under one header, newest
    /// first — the "built three ways" case reads as one app with three builds.
    private var groups: [(name: String, entries: [Entry])] {
        let byName = Dictionary(grouping: entries) { $0.app.name }
        return byName
            .map { (name: $0.key, entries: $0.value.sorted { ($0.app.updated) > ($1.app.updated) }) }
            .sorted { ($0.entries.first?.app.updated ?? "") > ($1.entries.first?.app.updated ?? "") }
    }

    var body: some View {
        List {
            Section {
                Text("Less Search. More Agents.")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text("\(entries.count) build\(entries.count == 1 ? "" : "s") of \(groups.count) app\(groups.count == 1 ? "" : "s") across \(reachedCount) machine\(reachedCount == 1 ? "" : "s").")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if entries.isEmpty && !loading {
                ContentUnavailableView(
                    "No apps yet",
                    systemImage: "square.grid.2x2",
                    description: Text("Ask an agent on any machine to build a web app and it appears here.")
                )
            }
            ForEach(groups, id: \.name) { group in
                Section(group.name) {
                    ForEach(group.entries) { entry in
                        #if MESH_OWNER_BUILD
                        MeshAppRow(app: entry.app, host: entry.machine.host, showHost: true,
                                   install: { await install(entry) })
                        #else
                        MeshAppRow(app: entry.app, host: entry.machine.host, showHost: true)
                        #endif
                    }
                }
            }
            if !unreachable.isEmpty {
                Section {
                    Text("Couldn't reach \(unreachable.joined(separator: ", ")).")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            #if MESH_OWNER_BUILD
            if let installMessage {
                Section { Text(installMessage).font(.caption).foregroundStyle(.secondary) }
            }
            #endif
        }
        .navigationTitle("Apps")
        .toolbar { if loading { ProgressView().controlSize(.small) } }
        .task { await load() }
        .refreshable { await load() }
    }

    private var reachedCount: Int { store.machines.count - unreachable.count }

    /// Every machine at once; a machine that does not answer is named, never silently dropped.
    private func load() async {
        loading = true
        defer { loading = false }
        var found: [Entry] = []
        var down: [String] = []
        await withTaskGroup(of: (Machine, [MeshApp]?).self) { group in
            for machine in store.machines {
                group.addTask { [store] in
                    (machine, try? await store.client(for: machine).meshApps())
                }
            }
            for await (machine, apps) in group {
                if let apps { found += MeshAppRow.listable(apps).map { Entry(machine: machine, app: $0) } }
                else { down.append(machine.host) }
            }
        }
        entries = found
        unreachable = down.sorted()
    }

    #if MESH_OWNER_BUILD
    private func install(_ entry: Entry) async -> Bool {
        let result = await MeshAppRow.install(entry.app, on: entry.machine, via: store)
        installMessage = result.message
        return result.ok
    }
    #endif
}

/// The one row for a built app — shared by the fleet library and the per-machine screen.
struct MeshAppRow: View {
    let app: MeshApp
    let host: String
    var showHost: Bool = false
    #if MESH_OWNER_BUILD
    /// Runs the install and says whether it took; only then is the app remembered as here.
    let install: () async -> Bool
    /// Slugs this phone has launched or installed — the only record iOS lets an app keep
    /// of what else is on the device. Comma-joined because @AppStorage stores strings.
    @AppStorage("installedAppSlugs") private var installedSlugs = ""
    @State private var openFailed = false

    private var installedHere: Bool { installedSlugs.split(separator: ",").contains(Substring(app.slug)) }
    #endif

    /// The rows this build may show: everything for the owner, web apps in the store build.
    static func listable(_ apps: [MeshApp]) -> [MeshApp] {
        #if MESH_OWNER_BUILD
        return apps
        #else
        return apps.filter { $0.kind != "native" }
        #endif
    }

    var body: some View {
        HStack(spacing: 12) {
            // The app's own icon when the machine has one — the one thing that tells a
            // person which app this is without reading. A glyph otherwise.
            if let icon = app.icon, let url = URL(string: icon) {
                AsyncImage(url: url) { image in
                    image.resizable().aspectRatio(contentMode: .fill)
                } placeholder: {
                    Color(.tertiarySystemFill)
                }
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else {
                Image(systemName: app.kind == "native" ? "iphone.badge.play" : "globe")
                    .font(.title2)
                    .foregroundStyle(app.kind == "native" ? Color.blue : Color.green)
                    .frame(width: 44, height: 44)
                    .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(app.name).font(.headline)
                Text([kindLabel, showHost ? host : nil, updatedLabel].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    // Which devices this build is for — the glance that sends someone to the
                    // right one. Nothing is drawn when the daemon could not read the bundle.
                    ForEach(app.platforms ?? [], id: \.self) { platform in
                        Image(systemName: Self.symbol(for: platform))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(platform)
                    }
                    #if MESH_OWNER_BUILD
                    if installedHere {
                        Label("on this iPhone", systemImage: "checkmark.circle.fill")
                            .font(.caption2).foregroundStyle(.green)
                    } else if openFailed {
                        Text("not installed here").font(.caption2).foregroundStyle(.orange)
                    }
                    #endif
                }
            }
            Spacer()
            #if MESH_OWNER_BUILD
            if app.kind == "native" {
                if let scheme = app.scheme, installedHere {
                    Button("Open") { launch(scheme) }
                        .buttonStyle(.borderedProminent).controlSize(.small)
                } else {
                    Button(app.scheme != nil && !openFailed ? "Open" : "Install") {
                        if let scheme = app.scheme, !openFailed { launch(scheme) }
                        else { Task { if await install() { markInstalled() } } }
                    }
                    .buttonStyle(.bordered).controlSize(.small)
                }
            } else {
                openButton
            }
            #else
            openButton
            #endif
        }
    }

    private var openButton: some View {
        Button("Open") { Self.open(app) }
            .buttonStyle(.bordered).controlSize(.small)
    }

    #if MESH_OWNER_BUILD
    /// Launch by the app's own scheme. iOS answers false when nothing owns it — that is
    /// "not installed here", and the button becomes Install.
    private func launch(_ scheme: String) {
        guard let url = URL(string: "\(scheme)://") else { return }
        UIApplication.shared.open(url) { ok in
            if ok { markInstalled() } else { openFailed = true }
        }
    }

    private func markInstalled() {
        guard !installedHere else { return }
        installedSlugs = (installedSlugs.split(separator: ",").map(String.init) + [app.slug]).joined(separator: ",")
        openFailed = false
    }
    #endif

    static func symbol(for platform: String) -> String {
        switch platform {
        case "iphone": "iphone"
        case "ipad": "ipad"
        case "watch": "applewatch"
        case "mac": "macbook"
        case "vision": "visionpro"
        case "web": "globe"
        default: "questionmark.square"
        }
    }

    private var updatedLabel: String {
        guard let date = parseISO(app.updated) else { return app.updated }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    private var kindLabel: String {
        #if MESH_OWNER_BUILD
        // Tells the owner which install route the button will take before they tap it.
        if app.kind == "native" { return app.install != nil ? "Native · wireless" : "Native · via \(host)" }
        #endif
        return "Web"
    }

    static func open(_ app: MeshApp) {
        guard let raw = app.url, let url = URL(string: raw) else { return }
        // Real Safari, not SFSafariViewController: Add to Home Screen only exists there.
        UIApplication.shared.openWebLink(url)
    }

    #if MESH_OWNER_BUILD
    /// Wireless when the machine serves an .ipa over HTTPS (`install` is the itms-services
    /// URL iOS handles itself); otherwise the machine's own devicectl push, which needs the
    /// phone paired and reachable from it. Returns the one line to show the user.
    static func install(_ app: MeshApp, on machine: Machine, via store: MeshStore) async -> (ok: Bool, message: String) {
        if let raw = app.install, let url = URL(string: raw) {
            let opened = await UIApplication.shared.open(url)
            return (opened, opened ? "iOS is asking to install \(app.name)." : "Couldn't open the installer link.")
        }
        do {
            let result = try await store.client(for: machine).installMeshApp(slug: app.slug, target: "device")
            return (result.ok, result.ok ? "\(app.name) installed." : (result.error ?? "Install failed."))
        } catch {
            return (false, "Couldn't reach \(machine.host) to install.")
        }
    }
    #endif
}
