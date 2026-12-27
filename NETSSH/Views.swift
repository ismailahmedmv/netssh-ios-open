import SwiftUI
import LocalAuthentication
import Crypto
import UniformTypeIdentifiers
import SwiftTerm

@main
struct NETSSHApp: App {
    @StateObject var vault = Vault.shared
    @StateObject var sessions = Sessions.shared
    @Environment(\.scenePhase) var phase
    @StateObject var appLock = AppLock.shared
    @State var backgroundedAt: Date?

    init() { CrashReporting.apply(Vault.shared) }

    var body: some Scene {
        WindowGroup {
            ZStack {
                RootView()
                // The lock screen and the privacy blur are in LockCurtain, in a window above the terminal and sheets.
                if appLock.locked { Rectangle().fill(.background).ignoresSafeArea() }
            }
            .onOpenURL { u in if u.scheme == "netssh" { Account.shared.handleCallback(u) } }
            .onAppear { Platform.setMacMinimumWindowSize(); SyncCenter.shared.appBecameActive() }
            .task { await RemoteSwitches.refreshIfOld() }
            #if targetEnvironment(simulator)
            .task {
                let env = ProcessInfo.processInfo.environment
                NSLog("NETSSHSYNC hook cb=%d", env["NETSSH_CALLBACK"]?.count ?? -1)
                if let cb = env["NETSSH_CALLBACK"], let u = URL(string: cb) { Account.shared.adoptLink(u); for _ in 0..<60 where Account.shared.session == nil { try? await Task.sleep(for: .seconds(1)) } }
                if env["NETSSH_AUTOSYNC"] != nil { Account.shared.syncNow() }
            }
            #endif
            .environmentObject(vault)
            .environmentObject(sessions)
            .preferredColorScheme(preferredScheme(vault.settings))
            .onChange(of: phase) { _, p in
                if p == .active { SyncCenter.shared.appBecameActive() } else if p == .background { SyncCenter.shared.appWentAway() }
                if p == .background { backgroundedAt = Date() }
                // Clear backgroundedAt once it's used. It used to stay set, so the Face ID sheet itself
                // (which makes the app inactive, then active again) re-locked the app right after every
                // successful unlock, and Face ID kept scanning in a loop.
                if p == .active, let t = backgroundedAt {
                    backgroundedAt = nil
                    if vault.settings.useFaceID || vault.settings.usePIN,
                       Date().timeIntervalSince(t) > Double(vault.settings.autoLockMinutes * 60) { appLock.locked = true }
                }
                UIApplication.shared.isIdleTimerDisabled = vault.settings.preventSleep && !sessions.open.isEmpty
                // A sign-in link that opened the app waits for the auto-lock check above.
                if p == .background { Account.shared.away = true }
                if p == .active { Account.shared.away = false; Account.shared.openHeldLink() }
            }
            // Unlocking the app counts for locked sessions too, so it never asks twice in a row.
            .onChange(of: appLock.locked) { _, l in if !l { sessions.open.forEach { $0.unlock() }; Account.shared.openHeldLink() } }
            // After the auto-lock check above, so coming back goes from blur to lock with nothing shown in between.
            .onAppear { LockCurtain.shared.update(active: phase == .active) }
            .onChange(of: phase) { _, p in LockCurtain.shared.update(active: p == .active) }
        }
        .commands { NETSSHCommands(sessions: sessions, vault: vault) }
    }
}

// MARK: - Appearance (iOS 27 solid / Liquid Glass, each light + dark)

struct Wallpaper: View {
    @Environment(\.colorScheme) var scheme
    var body: some View {
        let dark = scheme == .dark
        GeometryReader { g in
            let r = max(g.size.width, g.size.height) * 0.55
            ZStack {
                (dark ? SwiftUI.Color(red: 0.03, green: 0.04, blue: 0.09) : SwiftUI.Color(red: 0.93, green: 0.95, blue: 0.98))
                blob(dark ? SwiftUI.Color(red: 0.11, green: 0.44, blue: 0.65) : SwiftUI.Color(red: 0.60, green: 0.85, blue: 1.0), x: 0.15, y: 0.12, r: r, g: g.size)
                blob(dark ? SwiftUI.Color(red: 0.42, green: 0.25, blue: 0.71) : SwiftUI.Color(red: 0.84, green: 0.72, blue: 1.0), x: 0.92, y: 0.32, r: r, g: g.size)
                blob(dark ? SwiftUI.Color(red: 0.06, green: 0.56, blue: 0.53) : SwiftUI.Color(red: 0.62, green: 0.95, blue: 0.86), x: 0.28, y: 0.88, r: r, g: g.size)
            }
        }.ignoresSafeArea()
    }
    func blob(_ c: SwiftUI.Color, x: CGFloat, y: CGFloat, r: CGFloat, g: CGSize) -> some View {
        RadialGradient(colors: [c, c.opacity(0)], center: UnitPoint(x: x, y: y), startRadius: 0, endRadius: r)
    }
}

struct NetBG: ViewModifier {
    @ObservedObject var v = Vault.shared
    func body(content: Content) -> some View {
        // No if/else around `content`: that would make it a new screen when the style changes, and lose its place and what is typed.
        let glass = (v.settings.uiStyle ?? "iOS 27") == "Liquid Glass"
        if #available(iOS 18.0, *) {
            content.scrollContentBackground(glass ? .hidden : .automatic)
                .containerBackground(for: .navigation) { if glass { Wallpaper() } else { SwiftUI.Color(uiColor: .systemGroupedBackground) } }
        } else { content.scrollContentBackground(glass ? .hidden : .automatic).background { if glass { Wallpaper() } } }
    }
}
extension View {
    func netBG() -> some View { modifier(NetBG()) }
    func glassRow() -> some View {
        listRowBackground((Vault.shared.settings.uiStyle ?? "iOS 27") == "Liquid Glass" ? Rectangle().fill(.ultraThinMaterial) : nil)
    }
}
func preferredScheme(_ s: AppSettings) -> ColorScheme? { switch s.appearance ?? "System" { case "Light": return .light; case "Dark": return .dark; default: return nil } }

/// Something the user asked to delete, while NET SSH asks if they are sure.
struct PendingDelete {
    let title: String
    var message = "This can't be undone."
    let delete: () -> Void
}
extension View {
    /// Asks before a delete: set `pending` instead of deleting. The button that sets it must not be a swipe button with
    /// role .destructive, and not .onDelete: those take the row away before the answer.
    func deleteQuestion(_ pending: Binding<PendingDelete?>) -> some View {
        alert(pending.wrappedValue?.title ?? "", isPresented: Binding(get: { pending.wrappedValue != nil }, set: { if !$0 { pending.wrappedValue = nil } }),
              presenting: pending.wrappedValue) { p in
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) { p.delete() }
        } message: { p in Text(p.message) }
    }
}

struct RootView: View {
    @EnvironmentObject var sessions: Sessions
    @Environment(\.horizontalSizeClass) var sizeClass
    @State var selection: SidebarItem? = .hosts
    @State var tab = 0
    @State var newHost: Host?
    @State var compactSettings = false
    /// The session in the full-screen cover, kept while the cover slides away.
    @State var shown: TerminalSession?
    /// Never on iPhone: a large one is "regular" when turned sideways, and changing the layout then would close open forms.
    var split: Bool { sizeClass == .regular && (Platform.isMac || UIDevice.current.userInterfaceIdiom != .phone) }

    var body: some View {
        Group {
            if split {
                // iPad full screen / wide split, and Mac: sidebar + detail, terminal shown inline.
                SplitRootView(selection: $selection)
            } else {
                // iPhone, and iPad in a narrow Split View or Slide Over: tabs + full-screen terminal.
                TabView(selection: $tab) {
                    NavigationStack { VaultsView() }.tabItem { Label("Vaults", systemImage: "archivebox") }.tag(0)
                    NavigationStack { ConnectionsView() }.tabItem { Label("Connections", systemImage: "terminal") }.tag(1)
                    NavigationStack { ProfileView() }.tabItem { Label("Profile", systemImage: "person.crop.circle") }.tag(2)
                }
                // One cover for all sessions, so going to another one doesn't slide the terminal down and up again.
                .fullScreenCover(isPresented: Binding(get: { sessions.active != nil }, set: { if !$0 { sessions.active = nil } }), onDismiss: { shown = nil }) {
                    if let s = sessions.active ?? shown { TerminalScreen(session: s).id(s.id) }
                }
                .onChange(of: sessions.active?.id, initial: true) { _, _ in if let s = sessions.active { shown = s } }
            }
        }
        .syncDeleteQuestion()
        // Keep the sidebar selection and the active session in step.
        .onAppear { if let a = sessions.active { selection = .session(a.id) } }
        .onChange(of: sessions.active?.id) { _, id in
            if let id { selection = .session(id) }
            else if case .session? = selection { selection = .connections }
        }
        .onChange(of: selection) { _, sel in
            if case .session(let id)? = sel {
                if sessions.active?.id != id { sessions.active = sessions.open.first { $0.id == id } }
            } else if split, sessions.active != nil {
                sessions.active = nil   // the session keeps running; it just isn't on screen
            }
        }
        .onChange(of: sessions.open.map(\.id)) { _, ids in
            if case .session(let id)? = selection, !ids.contains(id) { selection = .connections }
        }
        .onReceive(NotificationCenter.default.publisher(for: .netNewHost)) { _ in
            if sessions.active == nil || split { newHost = Host() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .netQuickConnect)) { _ in
            if split { selection = .connections } else { sessions.active = nil; tab = 1 }
        }
        .onReceive(NotificationCenter.default.publisher(for: .netShowSettings)) { _ in
            if split { selection = .settings } else if sessions.active == nil { compactSettings = true }
        }
        .sheet(item: $newHost) { h in HostEditor(host: h).macSheetSize() }
        .sheet(isPresented: $compactSettings) {
            NavigationStack { SettingsView().toolbar { Button("Done") { compactSettings = false } } }
        }
    }
}

// MARK: - Vaults

struct VaultsView: View {
    @EnvironmentObject var v: Vault
    var body: some View {
        List {
            NavigationLink { HostsView() } label: { row("Hosts", "server.rack", .blue, v.hosts.count) }.glassRow()
            NavigationLink { KeychainView() } label: { row("Keychain", "key.fill", .orange, v.keys.count + v.identities.count) }.glassRow()
            NavigationLink { ForwardsView() } label: { row("Port Forwarding", "arrow.right.circle.fill", .green, v.forwards.count) }.glassRow()
            NavigationLink { SnippetsView() } label: { row("Snippets", "curlybraces", .purple, v.snippets.count) }.glassRow()
            NavigationLink { KnownHostsView() } label: { row("Known Hosts", "touchid", .gray, v.knownHosts.count) }.glassRow()
            NavigationLink { LogsView() } label: { row("Logs", "clock.fill", .secondary, v.logs.count) }.glassRow()
        }
        .netBG().navigationTitle("Personal")
        .navigationBarTitleDisplayMode(.inline)
    }
    func row(_ t: String, _ icon: String, _ c: SwiftUI.Color, _ n: Int) -> some View {
        HStack {
            Image(systemName: icon).foregroundStyle(.white).frame(width: 30, height: 30).background(c, in: .rect(cornerRadius: 7))
            Text(t).fontWeight(.medium)
            Spacer()
            if n > 0 { Text("\(n)").foregroundStyle(.secondary) }
        }
    }
}

struct HostIcon: View {
    let host: Host
    var body: some View {
        let c: SwiftUI.Color = host.useTelnet ? .purple : host.useMosh ? .green : .orange
        Text(String(host.title.prefix(1)).uppercased()).font(.headline).foregroundStyle(.white)
            .frame(width: 36, height: 36).background(c.gradient, in: .rect(cornerRadius: 9))
    }
}

struct HostsView: View {
    @EnvironmentObject var v: Vault
    @EnvironmentObject var sessions: Sessions
    @State var search = ""
    @State var editing: Host?
    @State var newGroup = false
    @State var groupName = ""
    @State var sortAZ = true
    @State var importing = false
    @State var installFor: Host?
    @State var deleting: PendingDelete?
    @State var aiToolsFor: Host?
    @State var aiFolder: AIFolderRequest?
    @State var imported: String?

    var filtered: [Host] {
        let h = v.hosts.filter { search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) || $0.hostname.localizedCaseInsensitiveContains(search) || $0.tags.contains { $0.localizedCaseInsensitiveContains(search) } }
        return h.sorted { sortAZ ? $0.title.lowercased() < $1.title.lowercased() : $0.title.lowercased() > $1.title.lowercased() }
    }

    var body: some View {
        List {
            if !v.groups.isEmpty {
                Section("Groups") {
                    ForEach(v.groups) { g in
                        Label("\(g.name)  ·  \(counted(v.hosts.filter { $0.groupID == g.id }.count, "host", "hosts"))", systemImage: "folder.fill")
                            .swipeActions { Button("Delete") { askDelete(g) }.tint(.red) }
                    }
                    .glassRow()
                }
            }
            Section("Hosts") {
                ForEach(filtered) { h in
                    Button { sessions.connect(h) } label: {
                        HStack {
                            HostIcon(host: h)
                            VStack(alignment: .leading) {
                                HStack(spacing: 5) {
                                    Text(h.title).foregroundStyle(.primary)
                                    if SessionLockPolicy.applies(to: h) {
                                        Image(systemName: "lock.fill").font(.caption2).foregroundStyle(.secondary).accessibilityLabel("Asks for \(Biometry.name)")
                                    }
                                }
                                Text("\(h.useTelnet ? "telnet" : h.useMosh ? "mosh" : "ssh"), \(h.username.isEmpty ? h.hostname : h.username)\(h.tags.isEmpty ? "" : " · #" + h.tags.joined(separator: " #"))")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if sessions.open.contains(where: { $0.host.id == h.id && $0.connected }) { Circle().fill(.green).frame(width: 8) }
                        }
                        .foregroundStyle(SwiftUI.Color.primary)   // a row, not a blue link
                    }
                    .swipeActions {
                        Button("Delete") { askDelete(h) }.tint(.red)
                        Button("Edit") { editing = h }.tint(.blue)
                        Button("Duplicate") { duplicate(h) }.tint(.gray)
                    }
                    .glassRow()
                    .contextMenu {
                        Button("Add SSH Key to Server", systemImage: "key.viewfinder") { installFor = h }
                        Button("Install AI Tools…", systemImage: "wand.and.stars") { aiToolsFor = h }
                        AIOpenWithMenu(host: h, folderFor: $aiFolder)
                        Button("Edit") { editing = h }
                        Button("Duplicate") { duplicate(h) }
                        Button("Delete", role: .destructive) { askDelete(h) }
                    }
                }
            }
        }
        .searchable(text: $search)
        .overlay {
            if v.hosts.isEmpty && v.groups.isEmpty && search.isEmpty {
                ContentUnavailableView {
                    Label("No hosts yet", systemImage: "server.rack")
                } description: {
                    Text("Add a server to connect to it over SSH.")
                } actions: {
                    Button("New Host") { editing = Host() }.buttonStyle(.borderedProminent)
                    Button("Import from ~/.ssh/config") { importing = true }
                }
            }
        }
        .netBG().navigationTitle("Hosts")
        .toolbar {
            if Platform.isMac {
                // Mac: one click makes a new host; the arrow beside it keeps New Group and Import.
                Menu {
                    Button("New Group", systemImage: "folder") { newGroup = true }
                    Button("Import Hosts (~/.ssh/config)", systemImage: "square.and.arrow.down") { importing = true }
                } label: { Label("New Host", systemImage: "plus") } primaryAction: { editing = Host() }
                .labelStyle(.titleAndIcon)
            } else {
                Menu { Button("New Host", systemImage: "server.rack") { DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { editing = Host() } }
                       Button("New Group", systemImage: "folder") { DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { newGroup = true } }
                       Button("Import Hosts (~/.ssh/config)", systemImage: "square.and.arrow.down") { importing = true } } label: { Image(systemName: "plus") }
            }
            Menu { Button("A–z") { sortAZ = true }; Button("Z–a") { sortAZ = false } } label: { Image(systemName: "ellipsis") }
        }
        .sheet(item: $editing) { h in HostEditor(host: h).macSheetSize() }
        .sheet(item: $installFor) { h in InstallKeyView(hostID: h.id).macSheetSize() }
        .deleteQuestion($deleting)
        .sheet(item: $aiToolsFor) { h in AIToolsView(host: h).macSheetSize() }
        .modifier(AIFolderPrompt(request: $aiFolder))
        .alert("New Group", isPresented: $newGroup) {
            TextField("Name", text: $groupName)
            Button("Save") { if !groupName.isEmpty { v.groups.append(HostGroup(name: groupName)); groupName = "" } }
            Button("Cancel", role: .cancel) {}
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data, .text, .plainText]) { r in
            guard let url = try? r.get(), url.startAccessingSecurityScopedResource() else { return }
            defer { url.stopAccessingSecurityScopedResource() }
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { imported = "This file can't be read."; return }
            let found = SSHConfigImporter.parse(text)
            let new = found.filter { f in !v.hosts.contains { $0.label == f.label && $0.hostname == f.hostname && $0.port == f.port && $0.username == f.username } }
            v.hosts += new
            imported = found.isEmpty ? "No hosts were found in this file." : new.isEmpty ? "All hosts in this file are here already." : "\(counted(new.count, "host", "hosts")) added."
        }
        .alert("Import Hosts", isPresented: Binding(get: { imported != nil }, set: { if !$0 { imported = nil } })) { Button("OK") {} } message: { Text(imported ?? "") }
    }
    func askDelete(_ h: Host) {
        deleting = PendingDelete(title: "Delete host “\(h.title)”?", message: "Its saved password is removed too. This can't be undone.") {
            v.hosts.removeAll { $0.id == h.id }
        }
    }
    func askDelete(_ g: HostGroup) {
        let n = v.hosts.filter { $0.groupID == g.id }.count
        let kept = n == 0 ? "" : "Its \(counted(n, "host stays", "hosts stay")) in the list, without a group. "
        deleting = PendingDelete(title: "Delete group “\(g.name)”?", message: kept + "This can't be undone.") { v.deleteGroup(g.id) }
    }
    /// Copies a host with its saved password, which is in the Keychain under the host's id.
    func duplicate(_ h: Host) {
        var c = h; c.id = UUID(); c.label += " copy"
        if let pw = Secrets.get(h.passwordAccount) { Secrets.set(pw, for: c.passwordAccount) }
        v.hosts.append(c)
    }
}

enum SSHConfigImporter {
    static func parse(_ text: String) -> [Host] {
        var out: [Host] = []; var cur: Host?
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            // Keyword and value may be separated by spaces, tabs or "=", and the value may be in quotes.
            let p = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" || $0 == "=" }).map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: " \t=\"")) }
            guard p.count == 2 else { continue }
            switch p[0].lowercased() {
            case "host":
                if let c = cur, !c.hostname.isEmpty { out.append(c) }
                // "Host web www": the first name is the label. Patterns are rules for other hosts, not hosts.
                let name = p[1].split(whereSeparator: \.isWhitespace).map(String.init).first { !$0.contains(where: "*?!".contains) }
                cur = name.map { Host(label: $0, hostname: $0) }
            case "hostname": cur?.hostname = p[1]
            case "user": cur?.username = p[1]
            case "port": cur?.port = Int(p[1]).flatMap { (1...65535).contains($0) ? $0 : nil } ?? 22
            default: break
            }
        }
        if let c = cur, !c.hostname.isEmpty { out.append(c) }
        return out
    }
}

struct HostEditor: View {
    @EnvironmentObject var v: Vault
    @Environment(\.dismiss) var dismiss
    @State var host: Host
    @State var password = ""
    @State var tags = ""
    @State var newEnvKey = ""
    @State var newEnvVal = ""
    @State var invalid: String?
    @State var deleting: PendingDelete?
    @State var auth: Auth = .password
    @State var keySheet: KeySheet?
    @State var installKey = false
    /// Called with the saved host when the form is saved, not when it is cancelled.
    var saved: (Host) -> Void = { _ in }
    enum Auth: Hashable { case password, key }
    enum KeySheet: Identifiable { case generate, paste; var id: Int { hashValue } }
    enum F: Hashable { case label, host, user, pass }
    @FocusState var focus: F?

    var keyTitle: String { v.key(host.keyID).map { "\($0.label) (\($0.type))" } ?? "Choose a key" }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Label", text: $host.label).focused($focus, equals: .label).submitLabel(.next).onSubmit { focus = .host }
                    TextField("IP or Hostname", text: $host.hostname).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                        .focused($focus, equals: .host).submitLabel(.next).onSubmit { focus = .user }
                    Picker("Parent Group", selection: $host.groupID) { Text("None").tag(UUID?.none); ForEach(v.groups) { Text($0.name).tag(UUID?.some($0.id)) } }
                    TextField("Tags (comma separated)", text: $tags).textInputAutocapitalization(.never)
                    Toggle("Backspace as CTRL+H", isOn: $host.backspaceCtrlH)
                }
                Section("Credentials") {
                    TextField("Username", text: $host.username).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .focused($focus, equals: .user).submitLabel(.next).onSubmit { focus = .pass }
                    Picker("Sign in with", selection: $auth) { Text("Password").tag(Auth.password); Text("SSH Key").tag(Auth.key) }
                        .pickerStyle(.segmented)
                    if auth == .password {
                        SecureField("Password", text: $password).focused($focus, equals: .pass).submitLabel(.done).onSubmit { focus = nil }
                    } else {
                        LabeledContent("Key") {
                            Menu {
                                Picker("Key", selection: $host.keyID) { ForEach(v.keys) { Text("\($0.label) (\($0.type))").tag(UUID?.some($0.id)) } }
                                    .pickerStyle(.inline).labelsHidden()
                                Divider()
                                Button("Generate New Key…", systemImage: "key") { keySheet = .generate }
                                Button("Paste or Import Key…", systemImage: "doc.on.clipboard") { keySheet = .paste }
                            } label: { Text(keyTitle).foregroundStyle(host.keyID == nil ? SwiftUI.Color.secondary : NetTheme.accent) }
                        }
                    }
                    Picker("Saved identity (optional)", selection: $host.identityID) { Text("None").tag(UUID?.none); ForEach(v.identities) { Text($0.label).tag(UUID?.some($0.id)) } }
                }
                if auth == .key, let k = v.key(host.keyID), host.lastConnected == nil, !host.hostname.isEmpty {
                    Section {
                        VStack(alignment: .leading, spacing: 10) {
                            Label { Text("**New server?** \(k.label) needs to be on \(host.title) before you can sign in with it.") } icon: { Image(systemName: "key.viewfinder").foregroundStyle(NetTheme.accent) }
                            Button("Add Key to Server…") { if commit() { installKey = true } }.buttonStyle(.borderedProminent)
                        }.padding(.vertical, 4)
                    }
                }
                Section("SSH / Mosh") {
                    Toggle("Use SSH", isOn: Binding(get: { !host.useMosh && !host.useTelnet }, set: { if $0 { host.useMosh = false; host.useTelnet = false } }))
                    Toggle("Use Mosh (coming soon)", isOn: $host.useMosh).disabled(true)
                    TextField("Port", value: $host.port, format: .number.grouping(.never)).keyboardType(.numberPad)
                }
                Section {
                    Picker("Startup Snippet", selection: $host.startupSnippetID) { Text("None").tag(UUID?.none); ForEach(v.snippets) { Text($0.name).tag(UUID?.some($0.id)) } }
                    Toggle("SSH Agent Forwarding", isOn: $host.agentForwarding).disabled(true)
                    Picker("Host Chaining (Jump Host)", selection: $host.jumpHostID) { Text("None").tag(UUID?.none); ForEach(v.hosts.filter { $0.id != host.id }) { Text($0.title).tag(UUID?.some($0.id)) } }
                }
                Section("Environment variables") {
                    ForEach(host.env.keys.sorted(), id: \.self) { k in
                        Text("\(k)=\(host.env[k] ?? "")").font(.system(.body, design: .monospaced))
                            .swipeActions { Button("Delete") {
                                deleting = PendingDelete(title: "Delete variable “\(k)”?", message: "It is removed when you save the host.") { host.env[k] = nil }
                            }.tint(.red) }
                    }
                    HStack { TextField("NAME", text: $newEnvKey).textInputAutocapitalization(.characters); TextField("value", text: $newEnvVal)
                        Button("Add") { if !newEnvKey.isEmpty { host.env[newEnvKey] = newEnvVal; newEnvKey = ""; newEnvVal = "" } } }
                }
                if v.settings.sessionLock == true {
                    let all = v.settings.sessionLockAllHosts ?? true
                    Section {
                        Toggle("Ask for \(Biometry.name) to open", isOn: Binding(get: { all || host.askToOpen == true }, set: { host.askToOpen = $0 }))
                            .disabled(all)
                    } header: { Text("Security") } footer: {
                        Text(all ? "Settings › Security & Privacy asks for every host. Pick \"Only hosts I mark\" there to choose hosts one by one."
                                 : "Asks before opening this host's session when it is already connected.")
                    }
                }
                Section { Picker("Charset", selection: $host.charset) { ForEach(["utf-8", "iso-8859-1", "windows-1252"], id: \.self) { Text($0) } } }
                Section("Telnet") { Toggle("Use Telnet (coming soon)", isOn: $host.useTelnet).disabled(true) }
            }
            .scrollDismissesKeyboard(Platform.isMac ? .never : .immediately)
            .toolbar { if !Platform.isMac { ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("Done") { focus = nil } } } }
            .alert("Invalid host", isPresented: Binding(get: { invalid != nil }, set: { if !$0 { invalid = nil } })) { Button("OK") {} } message: { Text(invalid ?? "") }
            .deleteQuestion($deleting)
            .netBG().navigationTitle(v.hosts.contains { $0.id == host.id } ? "Edit Host" : "New Host")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(action: { dismiss() }) { Image(systemName: "xmark") } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(action: save) { Image(systemName: "checkmark") }.disabled(host.hostname.isEmpty)
                }
            }
            .onAppear {
                tags = host.tags.joined(separator: ", "); password = Secrets.get(host.passwordAccount) ?? ""
                auth = host.keyID != nil ? .key : .password
            }
            .onChange(of: auth) { _, a in if a == .key, host.keyID == nil { host.keyID = v.keys.last?.id } }
            .sheet(item: $keySheet, onDismiss: {
                // Select a key that was just generated or pasted.
                if let k = v.keys.last, !keysBefore.contains(k.id) { host.keyID = k.id }
            }) { s in
                Group { switch s { case .generate: GenerateKeyView(); case .paste: PasteKeyView() } }
                    .macSheetSize()
                    .onAppear { keysBefore = Set(v.keys.map(\.id)) }
            }
            .sheet(isPresented: $installKey, onDismiss: {
                // The install screen may have changed the saved host (key, username); show its result here.
                if let h = v.hosts.first(where: { $0.id == host.id }) { host.keyID = h.keyID; host.username = h.username; host.lastConnected = h.lastConnected }
            }) { InstallKeyView(keyID: host.keyID, hostID: host.id).macSheetSize() }
        }
    }
    @State var keysBefore: Set<UUID> = []
    func save() { if commit() { saved(host); dismiss() } }
    /// Checks and stores the host without closing the form. Returns false when a field is invalid.
    @discardableResult func commit() -> Bool {
        host.hostname = host.hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        host.username = host.username.trimmingCharacters(in: .whitespacesAndNewlines)
        host.label = host.label.trimmingCharacters(in: .whitespacesAndNewlines)
        if let problem = HostAddress.problem(host: host.hostname, port: host.port) { invalid = problem; return false }
        if !newEnvKey.isEmpty { host.env[newEnvKey] = newEnvVal; newEnvKey = ""; newEnvVal = "" }   // typed, but Add wasn't tapped
        host.tags = tags.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        // Password mode signs in with the password only. Key mode keeps any saved password, which
        // "Add Key to Server" can use for its one password sign-in.
        if auth == .password { host.keyID = nil }
        Secrets.set(password, for: host.passwordAccount)
        if let i = v.hosts.firstIndex(where: { $0.id == host.id }) { v.hosts[i] = host } else { v.hosts.append(host) }
        return true
    }
}

// MARK: - Keychain

struct KeychainView: View {
    @EnvironmentObject var v: Vault
    @State var sheet: KeySheet?
    @State var installKey: SSHKey?
    @State var deleting: PendingDelete?
    enum KeySheet: Identifiable { case generate, paste, identity; var id: Int { hashValue } }
    var body: some View {
        List {
            Section("SSH Keys") {
                ForEach(v.keys) { k in
                    HStack {
                        VStack(alignment: .leading) {
                            Label(k.label, systemImage: "key.fill")
                            Text("Key Type: \(k.type)").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Add to Server", systemImage: "arrow.up.to.line") { installKey = k }
                            .buttonStyle(.bordered).controlSize(.small).disabled(v.hosts.isEmpty)
                    }
                    .glassRow()
                    .contextMenu { Button("Add to Server", systemImage: "arrow.up.to.line") { installKey = k }
                                   Button("Copy public key") { UIPasteboard.general.string = k.publicLine } }
                    .swipeActions { Button("Delete") { askDelete(k) }.tint(.red)
                                    Button("Add to Server") { installKey = k }.tint(.green) }
                }
            }
            Section("Identities") {
                ForEach(v.identities) { i in
                    Label("\(i.label) · \(i.username)", systemImage: "person.fill")
                        .swipeActions { Button("Delete") {
                            deleting = PendingDelete(title: "Delete identity “\(i.label)”?") { v.identities.removeAll { $0.id == i.id } }
                        }.tint(.red) }
                }
            }
        }
        .netBG().navigationTitle("Keychain")
        .toolbar {
            Menu {
                Button("New Identity", systemImage: "person") { DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { sheet = .identity } }
                Divider()
                Button("Paste Key", systemImage: "doc.on.clipboard") { DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { sheet = .paste } }
                Button("Generate Key", systemImage: "key") { DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { sheet = .generate } }
            } label: { Image(systemName: "plus") }
        }
        .sheet(item: $installKey) { k in InstallKeyView(keyID: k.id).macSheetSize() }
        .deleteQuestion($deleting)
        .sheet(item: $sheet) { s in
            Group {
                switch s {
                case .generate: GenerateKeyView()
                case .paste: PasteKeyView()
                case .identity: IdentityEditor()
                }
            }.macSheetSize()
        }
    }
    func askDelete(_ k: SSHKey) {
        let n = v.hostCount(using: k)
        let used = n == 0 ? "" : counted(n, "host uses this key. It", "hosts use this key. They") + " will need a saved password instead. "
        deleting = PendingDelete(title: "Delete key “\(k.label)”?", message: used + "The private key is removed from this \(Platform.deviceName) and can't be recovered.") {
            v.keys.removeAll { $0.id == k.id }
        }
    }
}

struct GenerateKeyView: View {
    @EnvironmentObject var v: Vault
    @Environment(\.dismiss) var dismiss
    @State var label = Platform.isMac ? "mac-key" : UIDevice.current.userInterfaceIdiom == .pad ? "ipad-key" : "iphone-key"
    @State var generated: (String, String)?
    var body: some View {
        NavigationStack {
            Form {
                TextField("Label", text: $label)
                LabeledContent("Type", value: "ED25519")
                if let g = generated {
                    Section("Public key") {
                        Text(g.1).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        Button("Copy") { UIPasteboard.general.string = g.1 }
                        ShareLink(item: g.1)
                    }
                }
            }
            .netBG().navigationTitle("Generate Key")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(generated == nil ? "Generate" : "Done") {
                        if generated == nil {
                            let g = KeyTools.generateEd25519(comment: label)
                            let k = SSHKey(label: label, type: "ED25519", publicKey: g.publicLine)
                            Secrets.set(g.privatePEM, for: k.secretAccount)
                            v.keys.append(k); generated = (g.privatePEM, g.publicLine)
                        } else { dismiss() }
                    }
                }
            }
        }
    }
}

struct PasteKeyView: View {
    @FocusState var typing: Bool
    @EnvironmentObject var v: Vault
    @Environment(\.dismiss) var dismiss
    @State var label = ""
    @State var pem = ""
    @State var passphrase = ""
    @State var error: String?
    var body: some View {
        NavigationStack {
            Form {
                TextField("Label", text: $label).focused($typing)
                Section("Private key (OpenSSH format)") {
                    TextEditor(text: $pem).font(.system(.caption, design: .monospaced)).frame(minHeight: 160)
                        .focused($typing).accessibilityLabel("Private key")
                    Button("Paste from clipboard") { pem = UIPasteboard.general.string ?? "" }
                }
                SecureField("Passphrase (optional)", text: $passphrase).focused($typing)
                if let error { Text(error).foregroundStyle(.red) }
            }
            .netBG().navigationTitle("Paste Key")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save", action: save).disabled(pem.isEmpty) }
            }
        }
    }
    func save() {
        typing = false   // the keyboard would hide what is wrong
        let read: KeyTools.Private
        do { read = try KeyTools.read(pem, passphrase: passphrase) } catch { self.error = error.localizedDescription; return }
        let k = SSHKey(label: label.isEmpty ? read.type : label, type: read.type, publicKey: read.publicLine)
        guard Secrets.set(pem, for: k.secretAccount) else { error = "Could not save the key to the Keychain."; return }
        Secrets.set(passphrase, for: k.passphraseAccount)
        v.keys.append(k); dismiss()
    }
}

struct IdentityEditor: View {
    @EnvironmentObject var v: Vault
    @Environment(\.dismiss) var dismiss
    @State var identity = Identity(label: "", username: "")
    @State var password = ""
    var body: some View {
        NavigationStack {
            Form {
                TextField("Label", text: $identity.label)
                TextField("Username", text: $identity.username).textInputAutocapitalization(.never)
                SecureField("Password", text: $password)
                Picker("Key", selection: $identity.keyID) { Text("None").tag(UUID?.none); ForEach(v.keys) { Text($0.label).tag(UUID?.some($0.id)) } }
            }
            .netBG().navigationTitle("New Identity")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { Secrets.set(password, for: identity.passwordAccount); v.identities.append(identity); dismiss() }.disabled(identity.username.isEmpty) }
            }
        }
    }
}

// MARK: - Snippets, forwards, known hosts, logs

struct SnippetsView: View {
    @EnvironmentObject var v: Vault
    @State var editing: Snippet?
    @State var deleting: PendingDelete?
    var body: some View {
        List {
            ForEach(v.snippets) { s in
                VStack(alignment: .leading) { Text(s.name); Text(s.script).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1) }
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())   // the whole row, not only the text
                    .onTapGesture { editing = s }.accessibilityAddTraits(.isButton)
                    .swipeActions { Button("Delete") {
                        deleting = PendingDelete(title: "Delete snippet “\(s.name)”?") { v.snippets.removeAll { $0.id == s.id } }
                    }.tint(.red) }
            }
        }
        .overlay { if v.snippets.isEmpty { ContentUnavailableView("Create snippet", systemImage: "curlybraces", description: Text("Save your most used commands as snippets to reuse them in one click.")) } }
        .netBG().navigationTitle("Snippets")
        .toolbar { Button { editing = Snippet(name: "", script: "") } label: { Image(systemName: "plus") } }
        .sheet(item: $editing) { s in SnippetEditor(snippet: s).macSheetSize() }
        .deleteQuestion($deleting)
    }
}

struct SnippetEditor: View {
    @EnvironmentObject var v: Vault
    @Environment(\.dismiss) var dismiss
    @State var snippet: Snippet
    var body: some View {
        NavigationStack {
            Form {
                TextField("Name", text: $snippet.name)
                TextField("Package (optional)", text: $snippet.package)
                Section(footer: Text("Use {{variable}} to be asked for a value when it runs.")) {
                    TextEditor(text: $snippet.script).font(.system(.body, design: .monospaced)).frame(minHeight: 140).accessibilityLabel("Script")
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                }
            }
            .netBG().navigationTitle("Snippet")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") {
                    if let i = v.snippets.firstIndex(where: { $0.id == snippet.id }) { v.snippets[i] = snippet } else { v.snippets.append(snippet) }
                    dismiss() }.disabled(snippet.name.isEmpty || snippet.script.isEmpty) }
            }
        }
    }
}

struct ForwardsView: View {
    @EnvironmentObject var v: Vault
    @State var editing: PortForward?
    @State var deleting: PendingDelete?
    var body: some View {
        List {
            Section {
                ForEach(v.forwards) { f in
                    HStack {
                        Text(String(f.kind.rawValue.prefix(1))).bold().foregroundStyle(.white).frame(width: 30, height: 30).background(.green, in: .rect(cornerRadius: 7))
                        VStack(alignment: .leading) {
                            Text(f.label.isEmpty ? "\(f.kind.rawValue) Rule" : f.label)
                            Text(f.summary(host: v.host(f.hostID)?.title ?? "?") + (f.isOn ? "" : " (off)")).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { editing = f }.accessibilityElement(children: .combine).accessibilityAddTraits(.isButton)
                    .swipeActions { Button("Delete") { deleting = PendingDelete(title: "Delete port forward “\(f.label.isEmpty ? "\(f.kind.rawValue) Rule" : f.label)”?") { v.forwards.removeAll { $0.id == f.id } } }.tint(.red) }
                }
            } footer: { if !v.forwards.isEmpty { Text(note) } }
        }
        .overlay { if v.forwards.isEmpty { ContentUnavailableView("Set up Port Forwarding", systemImage: "arrow.right.circle", description: Text("Save port forwarding to access databases, web apps, and other services.")) } }
        .netBG().navigationTitle("Port Forwarding")
        .toolbar { Button { editing = PortForward() } label: { Image(systemName: "plus") } }
        .sheet(item: $editing) { f in ForwardEditor(rule: f).macSheetSize() }
        .deleteQuestion($deleting)
    }
    var note: String {
        let base = "Rules start when you connect to their host and stop when that session closes. Changes apply the next time you connect."
            + (v.forwards.allSatisfy(\.isOn) ? "" : " A rule marked off was turned off in the Windows app and doesn't start here.")
        if Platform.isMac { return base }
        return base + " \(UIDevice.current.systemName) pauses NET SSH soon after you leave it, and forwarding pauses with it."
            + (UIDevice.current.userInterfaceIdiom == .pad ? " To use a port in another app, keep both apps on screen." : "")
    }
}

struct ForwardEditor: View {
    @EnvironmentObject var v: Vault
    @Environment(\.dismiss) var dismiss
    @State var rule: PortForward
    var body: some View {
        NavigationStack {
            Form {
                Picker("Type", selection: $rule.kind) { ForEach(ForwardKind.allCases, id: \.self) { Text($0.rawValue) } }.pickerStyle(.segmented)
                Text(rule.kind == .local ? "Local port forwarding lets you access a remote server's listening port as though it were local."
                     : rule.kind == .remote ? "Remote port forwarding opens a port on the server and forwards it to an address reachable from this \(Platform.deviceName)."
                     : "Dynamic port forwarding turns NET SSH into a SOCKS proxy.").font(.footnote).foregroundStyle(.secondary)
                TextField("Label", text: $rule.label)
                Picker("Host", selection: $rule.hostID) { Text("Select a host").tag(UUID?.none); ForEach(v.hosts) { Text($0.title).tag(UUID?.some($0.id)) } }
                TextField(rule.kind == .remote ? "Port on the server" : "Local port", value: $rule.localPort, format: .number.grouping(.never)).keyboardType(.numberPad)
                TextField("Bind address", text: $rule.bindAddress)
                if rule.kind != .dynamic {
                    TextField("Destination address", text: $rule.destination)
                    TextField("Destination port", value: $rule.destinationPort, format: .number.grouping(.never)).keyboardType(.numberPad)
                }
            }
            .netBG().navigationTitle("Port Forwarding")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(action: { dismiss() }) { Image(systemName: "xmark") } }
                ToolbarItem(placement: .confirmationAction) { Button(action: {
                    if let i = v.forwards.firstIndex(where: { $0.id == rule.id }) { v.forwards[i] = rule } else { v.forwards.append(rule) }
                    dismiss() }) { Image(systemName: "checkmark") }.disabled(rule.hostID == nil) }
            }
        }
    }
}

struct KnownHostsView: View {
    @EnvironmentObject var v: Vault
    @State var editing = false
    @State var deleting: PendingDelete?
    var body: some View {
        List {
            ForEach(v.knownHosts) { k in
                HStack {
                    // Its own Edit mode, because the system one only works with .onDelete (see deleteQuestion).
                    if editing {
                        Button { askDelete(k) } label: { Image(systemName: "minus.circle.fill").foregroundStyle(.red) }
                            .buttonStyle(.borderless).accessibilityLabel("Delete \(k.host)")
                    }
                    VStack(alignment: .leading) { Text(k.host); Text("\(k.keyType) · \(k.fingerprint)").font(.caption2.monospaced()).foregroundStyle(.secondary) }
                }
                .swipeActions { Button("Delete") { askDelete(k) }.tint(.red) }
            }
        }
        .overlay { if v.knownHosts.isEmpty { ContentUnavailableView("Known hosts will appear here", systemImage: "touchid") } }
        .netBG().navigationTitle("Known Hosts")
        .toolbar { Button(editing ? "Done" : "Edit") { withAnimation { editing.toggle() } } }
        .deleteQuestion($deleting)
    }
    func askDelete(_ k: KnownHost) {
        deleting = PendingDelete(title: "Delete known host “\(k.host)”?") { v.knownHosts.removeAll { $0.id == k.id } }
    }
}

struct LogsView: View {
    @EnvironmentObject var v: Vault
    var body: some View {
        List(v.logs) { l in
            HStack {
                VStack(alignment: .leading) { Text(l.date, style: .date).font(.caption.bold()); Text(l.date, style: .time).font(.caption2).foregroundStyle(.secondary) }.frame(width: 90, alignment: .leading)
                VStack(alignment: .leading) { Text(l.user.isEmpty ? "—" : l.user).font(.caption); Text(l.device).font(.caption2).foregroundStyle(.secondary) }
                Spacer()
                Text(l.hostTitle).font(.caption)
            }
        }
        .netBG().navigationTitle("Session logs")
    }
}

// MARK: - Connections

struct ConnectionsView: View {
    @EnvironmentObject var v: Vault
    @EnvironmentObject var sessions: Sessions
    @State var quick = ""
    @State var invalid: String?
    @State var newHost: Host?
    @State var connectNext: Host?
    var body: some View {
        List {
            Section {
                HStack {
                    TextField("ssh user@hostname -p port", text: $quick).textInputAutocapitalization(.never).autocorrectionDisabled().onSubmit(go)
                    Button("CONNECT", action: go).font(.caption.bold()).disabled(quick.isEmpty)
                }
            }
            if !sessions.open.isEmpty {
                Section("Open sessions") {
                    ForEach(sessions.open) { s in
                        Button { sessions.active = s } label: {
                            HStack { HostIcon(host: s.host); VStack(alignment: .leading) { Text(s.host.title); Text(s.status).font(.caption).foregroundStyle(.secondary) }
                                Spacer(); Circle().fill(s.connected ? .green : .orange).frame(width: 8) }
                                .foregroundStyle(SwiftUI.Color.primary)
                        }
                        .swipeActions { Button("Close", role: .destructive) { sessions.close(s) } }
                    }
                }
            }
            let recent = v.hosts.filter { $0.lastConnected != nil }.sorted { $0.lastConnected! > $1.lastConnected! }.prefix(5)
            if !recent.isEmpty {
                Section("Recent connections") {
                    ForEach(Array(recent)) { h in
                        Button { sessions.connect(h) } label: { HStack { HostIcon(host: h); VStack(alignment: .leading) { Text(h.title); Text("ssh \(h.username.isEmpty ? "" : h.username + "@")\(h.hostname) -p \(h.port)").font(.caption).foregroundStyle(.secondary) } }.foregroundStyle(SwiftUI.Color.primary) }
                    }
                }
            }
        }
        .alert("Quick Connect", isPresented: Binding(get: { invalid != nil }, set: { if !$0 { invalid = nil } })) { Button("OK") {} } message: { Text(invalid ?? "") }
        // Connects once the form is gone, because the terminal can't open on top of a sheet.
        .sheet(item: $newHost, onDismiss: { if let h = connectNext { connectNext = nil; sessions.connect(h) } }) { h in
            HostEditor(host: h, saved: { connectNext = $0; quick = "" }).macSheetSize()
        }
        .netBG().navigationTitle("Connections")
        .navigationBarTitleDisplayMode(.inline)
    }
    func go() {
        guard let a = HostAddress.parse(quick) else { invalid = "Type an address, for example user@192.0.2.1 or user@example.com -p 2222."; return }
        if let problem = HostAddress.problem(host: a.host, port: a.port) { invalid = problem; return }
        let h = Host(label: a.host, hostname: a.host, port: a.port, username: a.user)
        // A typed username must match, so "ssh root@host" doesn't log in as the saved host's other user.
        if let existing = v.hosts.first(where: { $0.hostname == h.hostname && $0.port == h.port && (h.username.isEmpty || $0.username == h.username) }) { sessions.connect(existing); quick = "" }
        else { newHost = h }   // a new server needs a password or a key first
    }
}

// MARK: - Terminal

struct TerminalHost: UIViewRepresentable {
    let session: TerminalSession
    func makeUIView(context: Context) -> SwiftTerm.TerminalView { session.terminalView }
    func updateUIView(_ uiView: SwiftTerm.TerminalView, context: Context) { session.applyAppearance() }
}

enum NetTheme {
    static let accent = SwiftUI.Color(red: 0.13, green: 0.80, blue: 0.52)
    static let chip = SwiftUI.Color(red: 0.196, green: 0.220, blue: 0.298)
    static let pill = SwiftUI.Color(red: 0.11, green: 0.275, blue: 0.275)
    static let panel = SwiftUI.Color(red: 0.133, green: 0.153, blue: 0.239)
}

struct TerminalScreen: View {
    @EnvironmentObject var v: Vault
    @EnvironmentObject var sessions: Sessions
    @ObservedObject var session: TerminalSession
    /// true when shown inside the iPad/Mac split view instead of a full-screen cover.
    var embedded = false
    @State var showSnippets = false
    @State var showSFTP = false
    @State var showAITools = false
    @State var zoomBase: Double?
    @State var ctrlOn = false
    @State var altOn = false
    @Environment(\.scenePhase) var phase
    @State var installKey = false
    @State var keyAdded = false
    @Environment(\.accessibilityReduceMotion) var reduceMotion

    var bg: SwiftUI.Color { SwiftUI.Color(uiColor: TerminalTheme.named(v.settings.themeName).background) }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                TerminalHost(session: session)
                    // Inner margin so text doesn't start at the window or sidebar edge (Mac and iPad split view).
                    .padding(.horizontal, Platform.isMac || embedded ? 12 : 0)
                    .padding(.top, Platform.isMac || embedded ? 10 : 0)
                    .padding(.bottom, Platform.isMac || embedded ? 4 : 0)
                    .gesture(MagnificationGesture().onChanged { m in
                        guard v.settings.pinchToZoom else { return }
                        if zoomBase == nil { zoomBase = v.settings.fontSize }
                        // Saved only at the end: saving writes the whole vault and starts a sync.
                        session.zoom(to: min(21, max(4, ((zoomBase ?? 13) * m).rounded())))
                    }.onEnded { _ in
                        zoomBase = nil
                        if let size = session.zoomSize, size != v.settings.fontSize { v.settings.fontSize = size }
                        session.zoomSize = nil
                        sessions.open.forEach { $0.applyAppearance() }
                    })
                if !session.connected && session.pendingHostKey == nil {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(session.log, id: \.self) { Text("• " + $0).font(.caption.monospaced()) }
                        if session.keyRefused {
                            Button("Add Key to Server…", systemImage: "key.viewfinder") { installKey = true }
                                .buttonStyle(.borderedProminent).padding(.top, 6)
                        }
                    }.foregroundStyle(.white).padding().background(.ultraThinMaterial, in: .rect(cornerRadius: 12)).padding()
                }
                VStack { Spacer(); SignInBanner(session: session) }
                    .animation(reduceMotion ? nil : .spring(duration: 0.3), value: session.signInLink)
            }
            keyBar
        }
        .blur(radius: session.locked ? 18 : 0)
        .allowsHitTesting(!session.locked)
        .accessibilityHidden(session.locked)
        .overlay {
            if session.locked {
                SessionLockView(session: session)
                    .overlay(alignment: .topLeading) {
                        if !embedded {
                            Button { sessions.active = nil } label: { Label("Back", systemImage: "chevron.left").padding() }
                        }
                    }
            }
        }
        .background(bg.ignoresSafeArea())
        .modifier(TerminalScheme(embedded: embedded))
        .alert("Unknown host", isPresented: Binding(get: { session.pendingHostKey != nil }, set: { _ in })) {
            Button("Cancel", role: .cancel) { session.answerHostKey(false) }
            Button("Trust & Save") { session.answerHostKey(true) }
        } message: {
            Text("The authenticity of \(session.pendingHostKeyHost ?? session.host.hostname) can't be established.\n\(session.pendingHostKey?.type ?? "") fingerprint:\n\(session.pendingHostKey?.fingerprint ?? "")")
        }
        .sheet(isPresented: $showSnippets) { SnippetPicker(session: session).presentationDetents([.medium, .large]) }
        .sheet(isPresented: $showSFTP) { if let c = session.client { SFTPView(client: c, server: session.host.title) } }
        .sheet(isPresented: $showAITools) { AIToolsView(host: session.host).macSheetSize() }
        .sheet(isPresented: $installKey, onDismiss: {
            // Reconnect with the key once it is on the server. Not when the lock closed the sheet: that would open a new, unlocked session.
            defer { keyAdded = false }
            if keyAdded, !session.locked, let h = v.hosts.first(where: { $0.id == session.host.id }) { sessions.close(session); sessions.connect(h) }
        }) { InstallKeyView(keyID: session.host.keyID ?? v.identity(session.host.identityID)?.keyID, hostID: session.host.id, added: { keyAdded = true }).macSheetSize() }
        .onAppear {
            session.checkLock()
            session.applyAppearance()
            if !session.locked { session.terminalView.becomeFirstResponder() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { session.applyAppearance() }
        }
        .onDisappear { session.noteHidden() }
        .onChange(of: phase) { _, p in
            if p == .background { session.noteHidden() }
            if p == .active, sessions.active?.id == session.id { session.checkLock() }
        }
        .onChange(of: session.locked) { _, l in
            // A locked session takes no typing, from the screen or a hardware keyboard.
            guard l else { session.terminalView.becomeFirstResponder(); return }
            session.terminalView.resignFirstResponder()
            // Its sheets would stay on top of the lock and usable.
            showSnippets = false; showSFTP = false; showAITools = false; installKey = false
        }
        .onReceive(NotificationCenter.default.publisher(for: .terminalViewControlModifierReset)) { _ in ctrlOn = false }
        .onReceive(NotificationCenter.default.publisher(for: .terminalViewMetaModifierReset)) { _ in altOn = false }
        .onReceive(NotificationCenter.default.publisher(for: .netShowSnippets)) { _ in if sessions.active?.id == session.id { showSnippets = true } }
        .onReceive(NotificationCenter.default.publisher(for: .netShowAITools)) { _ in if sessions.active?.id == session.id { showAITools = true } }
        .onReceive(NotificationCenter.default.publisher(for: .netShowSFTP)) { _ in
            if sessions.active?.id == session.id, session.client != nil, session.connected { showSFTP = true }
        }
    }

    var titleText: String {
        let t = session.title.trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? (session.host.username.isEmpty ? session.host.title : "\(session.host.username)@\(session.host.hostname)") : t
    }

    var keyBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                if !embedded { chip("chevron.left", label: "Hide terminal") { sessions.active = nil } }
                HStack(spacing: 8) {
                    Image(systemName: session.connected ? "terminal.fill" : "terminal").font(.system(size: 15, weight: .semibold))
                    Text(titleText).font(.system(size: 15, weight: .medium)).lineLimit(1).truncationMode(.tail).minimumScaleFactor(0.8)
                    Spacer(minLength: 4)
                    Button { sessions.close(session) } label: { Image(systemName: "xmark.circle").font(.system(size: 17)) }
                        .accessibilityLabel("Close session")
                }
                .padding(.horizontal, 12).frame(height: 40)
                .background(NetTheme.pill, in: .rect(cornerRadius: 12))
                .foregroundStyle(NetTheme.accent)
                Menu {
                    Button("Snippets", systemImage: "curlybraces") { showSnippets = true }
                    Button("SFTP Files", systemImage: "folder") { showSFTP = true }.disabled(session.client == nil || !session.connected)
                    Button("Install AI Tools…", systemImage: "wand.and.stars") { showAITools = true }
                    Button("Duplicate session", systemImage: "plus.square.on.square") { sessions.connect(session.host) }
                } label: { chipLabel("plus") }.accessibilityLabel("Add")
                Menu {
                    ForEach(sessions.open) { s in
                        Button { sessions.active = s } label: { Label(s.host.title, systemImage: s.id == session.id ? "checkmark" : (s.connected ? "circle.fill" : "circle")) }
                    }
                } label: { chipLabel("square.grid.2x2") }.accessibilityLabel("Sessions")
            }
            // A Mac always has a hardware keyboard, so the on-screen key row is only for iPhone and iPad.
            if !Platform.isMac { softKeys }
        }
        .padding(.horizontal, 10).padding(.top, 10).padding(.bottom, 6)
        .background(NetTheme.panel, in: UnevenRoundedRectangle(topLeadingRadius: embedded ? 0 : 22, topTrailingRadius: embedded ? 0 : 22))
    }

    var softKeys: some View {
        HStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    key("shift\ntab") { send([0x1b, 0x5b, 0x5a]) }
                    key("esc") { send([0x1b]) }
                    key("tab") { send([0x09]) }
                    key("ctrl", on: ctrlOn) { ctrlOn.toggle(); session.terminalView.controlModifier = ctrlOn }
                    key("alt", on: altOn) { altOn.toggle(); session.terminalView.metaModifier = altOn }
                    key("^C") { send([0x03]) }
                    key("←") { session.terminalView.sendKeyLeft() }
                    key("↑") { session.terminalView.sendKeyUp() }
                    key("↓") { session.terminalView.sendKeyDown() }
                    key("→") { session.terminalView.sendKeyRight() }
                    key("/") { send(Array("/".utf8)) }
                    key("?") { send(Array("?".utf8)) }
                    key("|") { send(Array("|".utf8)) }
                    key("-") { send(Array("-".utf8)) }
                    key("~") { send(Array("~".utf8)) }
                    key("AI\nTools") { showAITools = true }
                    Button { if let t = UIPasteboard.general.string { session.terminalView.send(txt: t) } } label: {
                        Image(systemName: "doc.on.clipboard").frame(minWidth: 40, minHeight: 40)
                    }.accessibilityLabel("Paste")
                }.padding(.horizontal, 4)
            }
            Button {
                let tv = session.terminalView
                if tv.isFirstResponder { _ = tv.resignFirstResponder() } else { _ = tv.becomeFirstResponder() }
            } label: {
                Image(systemName: "keyboard.chevron.compact.down").font(.system(size: 17)).frame(width: 46, height: 40)
                    .background(NetTheme.chip, in: .rect(cornerRadius: 12))
            }.accessibilityLabel("Keyboard")
        }
        .foregroundStyle(NetTheme.accent)
    }

    func send(_ b: [UInt8]) { session.terminalView.send(b) }

    func chipLabel(_ icon: String) -> some View {
        Image(systemName: icon).font(.system(size: 17, weight: .semibold)).frame(width: 46, height: 40)
            .background(NetTheme.chip, in: .rect(cornerRadius: 12)).foregroundStyle(NetTheme.accent)
    }
    func chip(_ icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { chipLabel(icon) }.accessibilityLabel(label)
    }
    func key(_ t: String, on: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: { UIImpactFeedbackGenerator(style: .light).impactOccurred(); action() }) {
            Text(t).font(.system(size: t.contains("\n") ? 12 : 16, weight: .medium)).multilineTextAlignment(.center).lineSpacing(-2)
                .frame(minWidth: 40, minHeight: 40).padding(.horizontal, 4)
                .background(on ? NetTheme.accent.opacity(0.25) : .clear, in: .rect(cornerRadius: 10))
        }.accessibilityLabel(t.replacingOccurrences(of: "\n", with: " "))
    }
}

/// The full-screen terminal forces dark mode for its presentation. Inside the split view that
/// would turn the whole window dark, so there it only darkens its own subtree.
struct TerminalScheme: ViewModifier {
    let embedded: Bool
    func body(content: Content) -> some View {
        if embedded { content.environment(\.colorScheme, .dark) } else { content.preferredColorScheme(.dark) }
    }
}

struct SnippetPicker: View {
    @EnvironmentObject var v: Vault
    @EnvironmentObject var sessions: Sessions
    @Environment(\.dismiss) var dismiss
    let session: TerminalSession
    @State var pending: Snippet?
    @State var pendingRuns = true   // false: "Paste", so no Enter at the end
    @State var values: [String: String] = [:]
    @State var allTabs = false

    var body: some View {
        NavigationStack {
            List {
                Toggle("Run on all open sessions", isOn: $allTabs)
                ForEach(v.snippets) { s in
                    HStack {
                        VStack(alignment: .leading) { Text(s.name); Text(s.script).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1) }
                        Spacer()
                        Button("Paste") { run(s, newline: false) }.buttonStyle(.bordered)
                        Button("Run") { run(s, newline: true) }.buttonStyle(.borderedProminent)
                    }
                }
            }
            .netBG().navigationTitle("Snippets")
            .sheet(item: $pending) { s in
                Form {
                    ForEach(s.variables, id: \.self) { name in TextField(name, text: Binding(get: { values[name] ?? "" }, set: { values[name] = $0 })) }
                    Button(pendingRuns ? "Run" : "Paste") { send(fill(s), newline: pendingRuns); pending = nil; dismiss() }
                }
            }
        }
    }
    func fill(_ s: Snippet) -> String { s.variables.reduce(s.script) { $0.replacingOccurrences(of: "{{\($1)}}", with: values[$1] ?? "") } }
    func run(_ s: Snippet, newline: Bool) {
        if !s.variables.isEmpty { pendingRuns = newline; pending = s; return }
        send(s.script, newline: newline); dismiss()
    }
    func send(_ text: String, newline: Bool) {
        let targets = allTabs ? sessions.open.filter { !$0.locked } : [session]   // nothing is typed into a locked session
        targets.forEach { $0.send(text: text + (newline ? "\n" : "")) }
    }
}

// MARK: - Profile / Settings

struct ProfileView: View {
    @State var restoring = false
    var body: some View {
        List {
            Section {
                NavigationLink { SyncSettingsView() } label: { Label("Sync", systemImage: "arrow.triangle.2.circlepath.circle.fill") }
                NavigationLink { SettingsView() } label: { Label("Settings", systemImage: "gearshape.fill") }
                BackupRows(restoring: $restoring)
            }
            Section { LabeledContent("Version", value: appVersion); Text("NET SSH stores everything on this device. Passwords and keys are kept in the Keychain. Optional sync is end-to-end encrypted and uses your own iCloud or Google Drive.").font(.footnote).foregroundStyle(.secondary) }
        }
        .netBG().navigationTitle("Profile")
        .modifier(RestoreFlow(choosing: $restoring))
    }
    var appVersion: String {
        let info = Bundle.main.infoDictionary
        return "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
    }
}

/// "Back up vault" and "Restore from backup". In Settings as well as in Profile, because iPad and Mac have no Profile page.
struct BackupRows: View {
    @EnvironmentObject var v: Vault
    @Binding var restoring: Bool
    @State var exportURL: URL?
    var body: some View {
        Button { exportURL = backupFile() } label: { row("Back up vault (file)", "Saves hosts, groups, snippets and settings, but no passwords or private keys", "arrow.up.arrow.down") }
        if let exportURL { ShareLink(item: exportURL) { Label("Share backup file", systemImage: "square.and.arrow.up") } }
        Button { restoring = true } label: { row("Restore from backup", "Choose a NET SSH backup file", "arrow.counterclockwise") }
    }
    func row(_ title: String, _ note: String, _ icon: String) -> some View {
        Label { VStack(alignment: .leading) { Text(title); Text(note).font(.caption).foregroundStyle(.secondary) } } icon: { Image(systemName: icon) }
    }
    func backupFile() -> URL? {
        guard let d = v.exportBackup() else { return nil }
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("NETSSH-backup.json")
        try? d.write(to: u); return u
    }
}

/// A backup file the user picked, already read.
struct BackupFile: Identifiable {
    let id = UUID()
    let name: String
    let saved: Date?
    let content: Vault.Snapshot
}

/// The steps after "Restore from backup": the file picker, then RestoreView, or a message if it isn't a backup.
/// Put it after .netBG(), which rebuilds everything before it when the style changes.
struct RestoreFlow: ViewModifier {
    @Binding var choosing: Bool
    @State var file: BackupFile?
    @State var notABackup = false
    func body(content: Content) -> some View {
        content
            .fileImporter(isPresented: $choosing, allowedContentTypes: [.json]) { r in
                guard case .success(let url) = r else { return }
                let picked = read(url)
                // The file picker has to close first.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { if let picked { file = picked } else { notABackup = true } }
            }
            .sheet(item: $file) { f in RestoreView(file: f).macSheetSize() }
            .alert("This is not a NET SSH backup file.", isPresented: $notABackup) { Button("OK") {} }
    }
    func read(_ url: URL) -> BackupFile? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let d = try? Data(contentsOf: url), let backup = Vault.readBackup(d) else { return nil }
        let saved = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        return BackupFile(name: url.lastPathComponent, saved: saved, content: backup)
    }
}

/// Shows what a backup holds, asks how to restore it, then says what was restored.
struct RestoreView: View {
    @EnvironmentObject var v: Vault
    @Environment(\.dismiss) var dismiss
    let file: BackupFile
    @State var replace = false
    @State var asking = false
    @State var restored: Vault.Snapshot?
    @State var hollowKeys = 0       // keys that have no private key on this device after restoring

    var body: some View {
        NavigationStack {
            Form { if let restored { result(restored) } else { choice } }
                .netBG().navigationTitle("Restore from backup").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    if restored == nil { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
                    ToolbarItem(placement: .confirmationAction) {
                        if restored != nil { Button("Done") { dismiss() } }
                        else { Button("Restore") { if replace { asking = true } else { finish(v.addMissing(from: file.content)) } }.disabled(!replace && newItems == 0) }
                    }
                }
                .alert("Replace everything on this \(Platform.deviceName)?", isPresented: $asking) {
                    Button("Cancel", role: .cancel) {}
                    Button("Replace", role: .destructive) { finish(v.replaceAll(with: file.content)) }
                } message: { Text("Hosts, keys and snippets that are not in the backup will be deleted. This can't be undone.") }
        }
        // Last, because another style rebuilds the screens under this sheet and could close it before the result is read.
        .onDisappear { if replace, restored != nil { v.restoreSettings(from: file.content) } }
    }

    var newItems: Int { v.missing(from: file.content).count }

    @ViewBuilder var choice: some View {
        let b = file.content
        Section {
            LabeledContent("Hosts", value: "\(b.hosts.count)")
            LabeledContent("Groups", value: "\(b.groups.count)")
            LabeledContent("Keys", value: "\(b.keys.count)")
            LabeledContent("Snippets", value: "\(b.snippets.count)")
            LabeledContent("Port forwards", value: "\(b.forwards.count)")
        } header: {
            Text(file.name + (file.saved.map { " · saved \($0.formatted(date: .abbreviated, time: .omitted))" } ?? "")).textCase(nil)
        }
        Section {
            option("Add what is missing", "\(counted(newItems, "new item", "new items")). Nothing on this \(Platform.deviceName) is changed or deleted.", false)
            option("Replace everything", "This \(Platform.deviceName) will match the backup. Asks once more first.", true)
        }
    }

    func option(_ title: String, _ note: String, _ value: Bool) -> some View {
        Button { replace = value } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: replace == value ? "largecircle.fill.circle" : "circle").foregroundStyle(replace == value ? NetTheme.accent : .secondary)
                VStack(alignment: .leading, spacing: 3) { Text(title); Text(note).font(.caption).foregroundStyle(.secondary) }
                Spacer(minLength: 0)
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(replace == value ? .isSelected : [])
    }

    @ViewBuilder func result(_ r: Vault.Snapshot) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 3) {
                Text("\(counted(r.count, "item", "items")) restored").foregroundStyle(NetTheme.accent)
                if !r.summary.isEmpty { Text(r.summary).font(.caption).foregroundStyle(.secondary) }
            }
        }
        if hollowKeys > 0 {
            Section {
                Label {
                    Text("\(counted(hollowKeys, "key has", "keys have")) no private key on this \(Platform.deviceName). Passwords and private keys are never in a backup file. Import the \(hollowKeys == 1 ? "key" : "keys") again, or use sync.")
                } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow) }
                .font(.footnote)
            }
        }
    }

    func finish(_ r: Vault.Snapshot) { hollowKeys = v.keysWithoutPrivateKey; restored = r }
}

struct SettingsView: View {
    @EnvironmentObject var v: Vault
    @State var restoring = false
    @State var setPIN = false
    @State var pin = ""
    @State var pinAgain = ""
    @State var badPIN = false
    var keepAliveNote: String {
        let base = "Keep Alive stops an idle connection from being dropped, and closes it when the server no longer answers."
        if Platform.isMac { return base }
        return base + " \(UIDevice.current.systemName) pauses NET SSH soon after you leave it, and Keep Alive pauses with it."
    }
    var body: some View {
        Form {
            Section("Vault") { BackupRows(restoring: $restoring) }
            Section("Appearance") {
                Picker("Style", selection: Binding(get: { v.settings.uiStyle ?? "iOS 27" }, set: { v.settings.uiStyle = $0 })) {
                    Text("Solid").tag("iOS 27"); Text("Glass").tag("Liquid Glass") }.pickerStyle(.segmented)
                Picker("Mode", selection: Binding(get: { v.settings.appearance ?? "System" }, set: { v.settings.appearance = $0 })) {
                    Text("System").tag("System"); Text("Light").tag("Light"); Text("Dark").tag("Dark") }.pickerStyle(.segmented)
            }
            Section {
                VStack(alignment: .leading) {
                    Text("Font size \(Int(v.settings.fontSize))")
                    Slider(value: $v.settings.fontSize, in: 4...21, step: 1)
                }
                Picker("Theme", selection: $v.settings.themeName) { ForEach(TerminalTheme.all, id: \.name) { Text($0.title).tag($0.name) } }
                Picker("Emulation Type", selection: $v.settings.emulation) { ForEach(["xterm-256color", "xterm", "vt100", "linux"], id: \.self) { Text($0) } }
                Toggle("Use Bright Colors for Bold Text", isOn: $v.settings.boldBright)
                Stepper("Back Buffer \(v.settings.scrollback) lines", value: $v.settings.scrollback, in: 500...20000, step: 500)
                Stepper(v.settings.keepAlive == 0 ? "Keep Alive off" : "Keep Alive \(v.settings.keepAlive) sec", value: $v.settings.keepAlive, in: 0...600, step: 15)
                Picker("Bell", selection: $v.settings.bell) { ForEach(["None", "Vibration", "Sound"], id: \.self) { Text($0) } }
                Toggle("Pinch to Zoom", isOn: $v.settings.pinchToZoom)
                Toggle("Prevent Sleeping", isOn: $v.settings.preventSleep)
            } header: { Text("Terminal") } footer: {
                Text(keepAliveNote)
            }
            Section("Security & Privacy") {
                Toggle("Use \(Biometry.name)", isOn: $v.settings.useFaceID)
                Toggle("Use PIN Code", isOn: Binding(get: { v.settings.usePIN }, set: { on in if on { setPIN = true } else { v.settings.usePIN = false; Secrets.set(nil, for: "app-pin") } }))
                Picker("Automatically lock", selection: $v.settings.autoLockMinutes) { Text("Immediately").tag(0); Text("After 1 min").tag(1); Text("After 5 min").tag(5); Text("After 15 min").tag(15) }
            }
            SessionLockSettings()
            if CrashReporting.hasKey {
                Section {
                    Toggle("Send Crash Reports", isOn: Binding(get: { v.settings.sendCrashReports ?? true },
                                                               set: { v.settings.sendCrashReports = $0; CrashReporting.apply(v) }))
                } footer: {
                    Text("If NET SSH crashes, send an anonymous report so the bug can be fixed. Reports never include your hosts, usernames, keys, passwords or terminal text.")
                }
            }
        }
        .netBG().navigationTitle("Settings")
        .alert("Set PIN", isPresented: $setPIN) {
            SecureField("4–8 digits", text: $pin).keyboardType(.numberPad)
            SecureField("Repeat", text: $pinAgain).keyboardType(.numberPad)
            Button("Save") {
                if (4...8).contains(pin.count), pin.allSatisfy(\.isNumber), pin == pinAgain, Secrets.set(pin, for: "app-pin") { v.settings.usePIN = true } else { badPIN = true }
                pin = ""; pinAgain = ""
            }
            Button("Cancel", role: .cancel) { pin = ""; pinAgain = "" }
        }
        .alert("PIN not set", isPresented: $badPIN) { Button("OK") {} } message: { Text("Use 4 to 8 digits, and type the same ones twice.") }
        .modifier(RestoreFlow(choosing: $restoring))
    }
}

struct LockView: View {
    @Binding var locked: Bool
    @EnvironmentObject var v: Vault
    @State var pin = ""
    // Saved, so quitting the app doesn't give a fresh set of tries.
    @AppStorage("lock-attempts") var attempts = 0
    @AppStorage("lock-wait-until") var waitStamp = 0.0
    @State var wrong = false
    @State var shake: CGFloat = 0
    @State var asking = false
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    /// A wait of more than a minute means the clock was moved back. It is ignored, or it could last for days.
    var waitUntil: Date? { let d = Date(timeIntervalSince1970: waitStamp); return d.timeIntervalSinceNow > 61 ? nil : d }
    var body: some View {
        VStack(spacing: 24) {
            Image(systemName: "lock.fill").font(.system(size: 44))
            Text("NET SSH is locked").font(.title3.bold())
            if v.settings.usePIN {
                SecureField("PIN", text: $pin).keyboardType(.numberPad).multilineTextAlignment(.center).font(.title)
                    .frame(width: 180).padding().background(.thinMaterial, in: .rect(cornerRadius: 12))
                    .onChange(of: pin) { _, p in check(p) }
                    .modifier(Shake(amount: shake))
                TimelineView(.periodic(from: .now, by: 1)) { t in   // so the message goes away when the wait is over
                    if let w = waitUntil, w > t.date { Text("Too many failed attempts. Try again in \(counted(Int(w.timeIntervalSince(t.date)) + 1, "second", "seconds")).") }
                    else if wrong, attempts > 0 { Text("Wrong PIN. \(counted(5 - attempts, "attempt", "attempts")) left.") }
                }.font(.caption).foregroundStyle(.red)
            }
            if v.settings.useFaceID { Button("Use \(Biometry.name)", action: faceID) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
        .onAppear { if v.settings.useFaceID { faceID() } }
    }
    func check(_ p: String) {
        if let w = waitUntil, w > Date() { pin = ""; return }
        guard let real = Secrets.get("app-pin"), p.count >= real.count else { return }
        if p == real { attempts = 0; waitStamp = 0; locked = false; wrong = false } else {
            attempts += 1; pin = ""; wrong = true
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            if !reduceMotion { withAnimation(.default) { shake += 1 } }
            if attempts >= 5 { waitStamp = Date().timeIntervalSince1970 + 60; attempts = 0 }
        }
    }
    func faceID() {
        // One prompt at a time: a second evaluatePolicy while one is showing cancels both.
        guard !asking else { return }
        asking = true
        let ctx = LAContext()
        // Face ID first, then the device passcode (the Mac login password on a Mac without Touch ID).
        // Face ID alone left people stuck once it locked itself out after failed scans.
        ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Unlock NET SSH") { ok, _ in
            DispatchQueue.main.async { asking = false; if ok { attempts = 0; waitStamp = 0; locked = false } }
        }
    }
}


enum Biometry {
    /// "Face ID", "Touch ID" or "Optic ID" for this device; "Touch ID or Password" on a Mac without Touch ID.
    static var name: String {
        let ctx = LAContext()
        _ = ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        switch ctx.biometryType {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        case .opticID: return "Optic ID"
        default: return Platform.isMac ? "Touch ID or Password" : "Face ID"
        }
    }
}

struct Shake: GeometryEffect {
    var amount: CGFloat
    var animatableData: CGFloat { get { amount } set { amount = newValue } }
    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(translationX: 10 * sin(amount * .pi * 6), y: 0))
    }
}
