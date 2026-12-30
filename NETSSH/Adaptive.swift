import SwiftUI

// MARK: - iPad and Mac layout
//
// iPhone (and iPad in a narrow Split View / Slide Over) keeps the original tab bar with the
// terminal in a full-screen cover. When the window is regular width (iPad full screen, a wide
// split, or a Mac window) the app switches to a sidebar + detail layout, and open sessions are
// listed in the sidebar so the terminal sits next to the hosts list instead of covering it.

enum SidebarItem: Hashable {
    case hosts, keychain, forwards, snippets, knownHosts, logs
    case connections, account, settings
    case session(UUID)

    @MainActor @ViewBuilder var page: some View {
        switch self {
        case .hosts: HostsView()
        case .keychain: KeychainView()
        case .forwards: ForwardsView()
        case .snippets: SnippetsView()
        case .knownHosts: KnownHostsView()
        case .logs: LogsView()
        case .connections: ConnectionsView()
        case .account: SyncSettingsView()
        case .settings: SettingsView()
        case .session: EmptyView()
        }
    }
}

struct SplitRootView: View {
    @EnvironmentObject var v: Vault
    @EnvironmentObject var sessions: Sessions
    @Binding var selection: SidebarItem?
    @State var columns: NavigationSplitViewVisibility = .all
    @Environment(\.dynamicTypeSize) var largest

    var body: some View {
        NavigationSplitView(columnVisibility: $columns) {
            List(selection: $selection) {
                Section("Vault") {
                    row(.hosts, "Hosts", "server.rack", .blue, v.hosts.count)
                    row(.keychain, "Keychain", "key.fill", .orange, v.keys.count + v.identities.count)
                    row(.forwards, "Port Forwarding", "arrow.right.circle.fill", .green, v.forwards.count)
                    row(.snippets, "Snippets", "curlybraces", .purple, v.snippets.count)
                    row(.knownHosts, "Known Hosts", "touchid", .gray, v.knownHosts.count)
                    row(.logs, "Logs", "clock.fill", .secondary, v.logs.count)
                }
                Section("Connections") {
                    row(.connections, "Quick Connect", "bolt.horizontal.fill", .teal, 0)
                    ForEach(Array(sessions.open.enumerated()), id: \.element.id) { i, s in
                        clickable(.session(s.id), SessionSidebarRow(session: s, index: i))
                            .tag(SidebarItem.session(s.id))
                            .contextMenu {
                                Button("Duplicate Session", systemImage: "plus.square.on.square") { sessions.connect(s.host) }
                                Button("Close Session", systemImage: "xmark", role: .destructive) { sessions.close(s) }
                            }
                    }
                }
                Section("Profile") {
                    row(.account, "Sync", "arrow.triangle.2.circlepath.circle.fill", .indigo, 0)
                    row(.settings, "Settings", "gearshape.fill", .gray, 0)
                }
            }
            .accessibilityIdentifier("sidebar, \(selection.map { "\($0)" } ?? "nothing"), clicked \(clicked.map { "\($0)" } ?? "nothing")")   // not spoken; the screen tests compare it with the page
            .navigationTitle("NET SSH")
            .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 340)
        } detail: {
            #if targetEnvironment(macCatalyst)
            // Drawn again a moment after each change, see below.
            detail.opacity(checks.isMultiple(of: 2) ? 1 : 0.999)
            #else
            detail
            #endif
        }
        .navigationSplitViewStyle(.balanced)
        #if targetEnvironment(macCatalyst)
        .onChange(of: selection) { _, _ in
            Task { try? await Task.sleep(for: .milliseconds(400)); checks += 1 }
        }
        #endif
    }

    /// On the Mac, a click that came while the app was still busy with the one before (or with starting) marked its row, but the old page
    /// stayed until the next click (Dec 30, 2026). So a click also sets the page itself, and the page is drawn again a moment later.
    @State private var checks = 0
    @State private var clicked: SidebarItem?
    @ViewBuilder private func clickable(_ item: SidebarItem, _ row: some View) -> some View {
        #if targetEnvironment(macCatalyst)
        row.contentShape(Rectangle()).simultaneousGesture(TapGesture().onEnded {
            clicked = item
            if selection != item { selection = item }
            // The list may still set the row clicked just before. The last click counts.
            Task { try? await Task.sleep(for: .milliseconds(300)); if clicked == item, selection != item { selection = item } }
        })
        #else
        row
        #endif
    }

    @ViewBuilder var detail: some View {
        switch selection ?? .hosts {
        case .session(let id):
            if let s = sessions.open.first(where: { $0.id == id }) {
                // Own navigation bar in the terminal's colours, so the title is light on dark
                // (it was dark text on the navy terminal background in light mode).
                NavigationStack {
                    TerminalScreen(session: s, embedded: true)
                        .navigationTitle(s.host.title)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbarBackground(SwiftUI.Color(uiColor: TerminalTheme.named(v.settings.themeName).background), for: .navigationBar)
                        .toolbarBackground(.visible, for: .navigationBar)
                        .toolbarColorScheme(.dark, for: .navigationBar)
                }.id(s.id)
            } else {
                ContentUnavailableView("No session", systemImage: "terminal", description: Text("Pick a host to connect."))
            }
        case let item:
            NavigationStack { item.page }.id(item)
        }
    }

    func row(_ item: SidebarItem, _ t: String, _ icon: String, _ c: SwiftUI.Color, _ n: Int) -> some View {
        clickable(item, HStack {
            Image(systemName: icon).font(.system(size: 15)).foregroundStyle(.white).frame(width: 26, height: 26).background(c, in: .rect(cornerRadius: 6))
            Text(t)
            Spacer()
            if n > 0, !largest.isAccessibilitySize { Text("\(n)").foregroundStyle(.secondary).font(.callout) }   // the largest text needs the whole width for the name
        })
        .tag(item)
    }
}

struct SessionSidebarRow: View {
    @ObservedObject var session: TerminalSession
    let index: Int
    var body: some View {
        HStack {
            HostIcon(host: session.host).scaleEffect(0.8).frame(width: 30, height: 30)
            VStack(alignment: .leading) {
                Text(session.host.title).lineLimit(1)
                Text(session.status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Circle().fill(session.connected ? .green : .orange).frame(width: 8)
        }
        .help(index < 9 ? "⌘\(index + 1)" : "")
    }
}

// MARK: - Keyboard shortcuts and the Mac menu bar
//
// Menu commands are posted as notifications so the views that own the state (sheets, the
// terminal) can react without the scene having to know about them.

extension Notification.Name {
    static let netNewHost = Notification.Name("netssh.newHost")
    static let netQuickConnect = Notification.Name("netssh.quickConnect")
    static let netShowSettings = Notification.Name("netssh.showSettings")
    static let netShowSnippets = Notification.Name("netssh.showSnippets")
    static let netShowSFTP = Notification.Name("netssh.showSFTP")
    static let netShowAITools = Notification.Name("netssh.showAITools")
}

struct NETSSHCommands: Commands {
    @ObservedObject var sessions: Sessions
    @ObservedObject var vault: Vault
    /// The lock screen is only a window on top, so the menu and its shortcuts would still reach the app behind it.
    @ObservedObject var appLock = AppLock.shared
    /// The session on screen is waiting for Face ID. Checked when a command runs, not with .disabled: the session
    /// publishes this change itself, so the menu wouldn't update.
    var sessionLocked: Bool { sessions.active?.locked ?? false }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Host") { post(.netNewHost) }.keyboardShortcut("n").disabled(appLock.locked)
            Button("Quick Connect…") { post(.netQuickConnect) }.keyboardShortcut("k").disabled(appLock.locked)
        }
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { post(.netShowSettings) }.keyboardShortcut(",").disabled(appLock.locked)
        }
        CommandMenu("Session") {
            Button("Snippets…") { if !sessionLocked { post(.netShowSnippets) } }
                .keyboardShortcut("s", modifiers: [.command, .shift]).disabled(appLock.locked || sessions.active == nil)
            Button("SFTP Files…") { if !sessionLocked { post(.netShowSFTP) } }
                .keyboardShortcut("f", modifiers: [.command, .shift]).disabled(appLock.locked || !(sessions.active?.connected ?? false))
            Button("Install AI Tools…") { if !sessionLocked { post(.netShowAITools) } }.disabled(appLock.locked || sessions.active == nil)
            Button("Duplicate Session") { if let s = sessions.active, !sessionLocked { sessions.connect(s.host) } }
                .keyboardShortcut("d", modifiers: [.command, .shift]).disabled(appLock.locked || sessions.active == nil)
            Button("Close Session") { if let s = sessions.active { sessions.close(s) } }
                .keyboardShortcut("w", modifiers: [.command, .option]).disabled(appLock.locked || sessions.active == nil)
            Divider()
            Button("Previous Session") { sessions.cycle(-1) }
                .keyboardShortcut("[", modifiers: [.command, .shift]).disabled(appLock.locked || sessions.open.count < 2)
            Button("Next Session") { sessions.cycle(1) }
                .keyboardShortcut("]", modifiers: [.command, .shift]).disabled(appLock.locked || sessions.open.count < 2)
            ForEach(Array(sessions.open.prefix(9).enumerated()), id: \.element.id) { i, s in
                Button(s.host.title) { sessions.active = s }
                    .keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: .command).disabled(appLock.locked)
            }
        }
        CommandGroup(after: .toolbar) {
            Button("Bigger Text") { zoom(1) }.keyboardShortcut("+").disabled(appLock.locked)
            Button("Smaller Text") { zoom(-1) }.keyboardShortcut("-").disabled(appLock.locked)
            Button("Default Text Size") { vault.settings.fontSize = 13; sessions.open.forEach { $0.applyAppearance() } }
                .keyboardShortcut("0").disabled(appLock.locked)
        }
    }

    func post(_ n: Notification.Name) { NotificationCenter.default.post(name: n, object: nil) }
    func zoom(_ d: Double) {
        vault.settings.fontSize = min(21, max(4, vault.settings.fontSize + d))
        sessions.open.forEach { $0.applyAppearance() }
    }
}

extension Sessions {
    /// Moves to the previous (-1) or next (+1) open session, wrapping around.
    func cycle(_ step: Int) {
        guard !open.isEmpty else { return }
        let i = open.firstIndex { $0.id == active?.id } ?? 0
        active = open[(i + step + open.count) % open.count]
    }
}

// MARK: - Platform helpers

enum Platform {
    static var isMac: Bool {
        #if targetEnvironment(macCatalyst)
        return true
        #else
        return ProcessInfo.processInfo.isiOSAppOnMac
        #endif
    }

    /// "iPhone", "iPad" or "Mac", for texts such as "on this iPhone".
    @MainActor static var deviceName: String { isMac ? "Mac" : UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone" }

    /// Keeps the Mac window wide enough for the sidebar layout (below this it would fall back to tabs).
    @MainActor static func setMacMinimumWindowSize() {
        #if targetEnvironment(macCatalyst)
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            scene.sizeRestrictions?.minimumSize = CGSize(width: 760, height: 480)
        }
        #endif
    }

    /// Height of the app's current window, used to keep Mac sheets inside it.
    @MainActor static var windowHeight: CGFloat {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        return scene?.coordinateSpace.bounds.height ?? 800
    }
}

extension View {
    /// Mac only: give a sheet a fixed size that always fits inside the window.
    ///
    /// With "Optimize Interface for Mac", a sheet holding a Form was sized taller than the window,
    /// so its lower half was clipped by the window edge instead of scrolling (the New Host form
    /// stopped below Username, and Tab could not reach the hidden fields). A fixed frame that is
    /// shorter than the window makes the Form scroll inside the sheet. iPhone and iPad are unchanged.
    @MainActor @ViewBuilder func macSheetSize(width: CGFloat = 560, height: CGFloat = 640) -> some View {
        #if targetEnvironment(macCatalyst)
        appData().frame(width: width, height: min(height, max(320, Platform.windowHeight - 100)))
        #else
        appData()
        #endif
    }
    /// The app's data for a sheet. A sheet normally takes it over from the page below, but on the Mac "Add SSH Key to Server"
    /// in a group's page came up without it, which closed the app (Dec 30, 2026).
    @MainActor func appData() -> some View { environmentObject(Vault.shared).environmentObject(Sessions.shared) }
}
