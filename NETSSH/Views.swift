import SwiftUI
import GameController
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
    /// Not a date: the user could set the clock back.
    @State var backgroundedAt: ContinuousClock.Instant?

    init() { CrashReporting.apply(Vault.shared); BackupRows.removeOldFile(); SFTPModel.removeOldDownloads(); MacAway.shared.start() }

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
                if p == .background { backgroundedAt = .now }
                // Clear backgroundedAt once it's used. It used to stay set, so the Face ID sheet itself
                // (which makes the app inactive, then active again) re-locked the app right after every
                // successful unlock, and Face ID kept scanning in a loop.
                if p == .active, let t = backgroundedAt {
                    backgroundedAt = nil
                    if vault.settings.useFaceID || vault.settings.usePIN,
                       t.duration(to: .now) > .seconds(vault.settings.autoLockMinutes * 60) { appLock.locked = true }
                }
                UIApplication.shared.isIdleTimerDisabled = vault.settings.preventSleep && !sessions.open.isEmpty
                // A sign-in link that opened the app waits for the auto-lock check above.
                if p == .background { Account.shared.away = true }
                if p == .active { Account.shared.away = false; Account.shared.openHeldLink() }
            }
            // Unlocking the app counts for locked sessions too, so it never asks twice in a row.
            .onChange(of: appLock.locked) { _, l in if !l { SessionLockPolicy.appUnlocked(); Account.shared.openHeldLink() } }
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

extension View {
    /// Delete for a row: by swiping, and in its menu, because a mouse can't swipe. `delete` must only ask (see deleteQuestion).
    func deleteActions(_ delete: @escaping () -> Void) -> some View {
        swipeActions { Button("Delete", action: delete).tint(.red) }
            .contextMenu { Button("Delete", systemImage: "trash", role: .destructive, action: delete) }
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
                    NavigationStack { HostsView(compact: true) }.tabItem { Label("Hosts", systemImage: "server.rack") }.tag(0)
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
        .hostForm($newHost)
        .sheet(isPresented: $compactSettings) {
            NavigationStack { SettingsView().toolbar { Button("Done") { compactSettings = false } } }
        }
    }
}

// MARK: - Hosts

/// The first letter on a colour that stays the same for a host, so it is easy to find again.
struct HostIcon: View {
    let host: Host
    static let colors: [SwiftUI.Color] = [
        .init(red: 1, green: 0.71, blue: 0.33), .init(red: 0.44, green: 0.83, blue: 0.65), .init(red: 0.56, green: 0.72, blue: 1),
        .init(red: 1, green: 0.62, blue: 0.54), .init(red: 0.78, green: 0.66, blue: 1), .init(red: 0.95, green: 0.83, blue: 0.40)]
    var body: some View {
        let u = host.id.uuid
        Text(String(host.title.prefix(1)).uppercased()).font(.headline).foregroundStyle(SwiftUI.Color(white: 0.1))
            .frame(width: 36, height: 36).background(Self.colors[Int(u.0 ^ u.7 ^ u.15) % Self.colors.count], in: .rect(cornerRadius: 9))
            .accessibilityHidden(true)
            .dynamicTypeSize(.large)   // the tile keeps its size, so its letter must too
    }
}

/// Next to each other, or below each other with the accessibility text sizes, where a row has no room for both.
struct RowStack<Content: View>: View {
    @Environment(\.dynamicTypeSize) private var size
    @ViewBuilder var content: Content
    var body: some View {
        if size.isAccessibilitySize { VStack(alignment: .leading, spacing: 6) { content } } else { HStack { content } }
    }
}

/// All hosts, or the ones of a group.
struct HostsView: View {
    @EnvironmentObject var v: Vault
    @EnvironmentObject var sessions: Sessions
    /// nil: the first page, with the groups and the hosts that are in none.
    var group: HostGroup?
    /// iPhone: Keychain, Snippets and so on are behind a menu button, because there is no sidebar.
    var compact = false
    @State var page: SidebarItem?
    @State var search = ""
    @State var editing: Host?
    @State var newGroup = false
    @State var groupName = ""
    @State var sortAZ = true
    @State var importing = false
    @State var installFor: Host?
    @State var filesFor: Host?
    @State var deleting: PendingDelete?
    @State var aiToolsFor: Host?
    @State var aiFolder: AIFolderRequest?
    @State var imported: ImportResult?

    var shown: [Host] {
        let h: [Host]
        if let group { h = v.hosts(in: group.id) }
        else if search.isEmpty { h = v.hosts.filter { h in !v.groups.contains { $0.id == h.groupID } } }
        else { h = v.hosts }
        let found = h.filter { search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) || $0.hostname.localizedCaseInsensitiveContains(search) || $0.tags.contains { $0.localizedCaseInsensitiveContains(search) } }
        return found.sorted { sortAZ ? $0.title.lowercased() < $1.title.lowercased() : $0.title.lowercased() > $1.title.lowercased() }
    }

    var body: some View {
        let shown = shown   // sorted once, not for every use
        List {
            if group == nil, search.isEmpty, !v.groups.isEmpty {
                Section("Groups") { ForEach(v.groups) { groupRow($0) } }
            }
            if !shown.isEmpty {
                if let group {
                    Section { rows(shown) } footer: { Text("A new host you add here goes into this group.").accessibilityLabel("A new host you add here goes into the group \(group.name).") }
                } else { Section("Hosts") { rows(shown) } }
            }
        }
        .searchable(text: $search)
        .overlay {
            if !search.isEmpty { if shown.isEmpty { ContentUnavailableView.search(text: search) } }
            else if group != nil {
                if shown.isEmpty {
                    ContentUnavailableView {
                        Label("No hosts in this group", systemImage: "folder")
                    } description: { Text("A new host you add here goes into this group.") } actions: {
                        Button("New Host") { newHost() }.buttonStyle(.borderedProminent)
                    }
                }
            } else if v.hosts.isEmpty && v.groups.isEmpty {
                ContentUnavailableView {
                    Label("Add your first server", systemImage: "server.rack")
                } description: {
                    Text("You need its address, your username and a password or key.")
                } actions: {
                    Button("New Host") { newHost() }.buttonStyle(.borderedProminent)
                    Button("Import hosts from a file") { importing = true }
                }
            }
        }
        .netBG().navigationTitle(group.map { g in v.groups.first { $0.id == g.id }?.name ?? g.name } ?? "Hosts")
        .toolbar {
            if compact, group == nil { ToolbarItem(placement: .topBarLeading) { pagesMenu } }
            ToolbarItemGroup(placement: .topBarTrailing) {
                if group != nil {
                    Button(action: newHost) { Image(systemName: "plus") }.accessibilityLabel("New Host")
                } else if Platform.isMac {
                    // Mac: one click makes a new host; the arrow beside it keeps New Group and Import.
                    Menu {
                        Button("New Group", systemImage: "folder") { newGroup = true }
                        Button("Import Hosts from a File", systemImage: "square.and.arrow.down") { importing = true }
                    } label: { Label("New Host", systemImage: "plus") } primaryAction: { newHost() }
                    .labelStyle(.titleAndIcon)
                } else {
                    Menu { Button("New Host", systemImage: "server.rack") { DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { newHost() } }
                           Button("New Group", systemImage: "folder") { DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { newGroup = true } }
                           Button("Import Hosts from a File", systemImage: "square.and.arrow.down") { importing = true } } label: { Image(systemName: "plus") }.accessibilityLabel("Add")
                }
                if !compact { Menu { sortPicker } label: { Image(systemName: "arrow.up.arrow.down") }.accessibilityLabel("Sort") }
            }
        }
        .navigationDestination(item: $page) { $0.page }
        .hostForm($editing)
        .sheet(item: $installFor) { h in InstallKeyView(hostID: h.id).macSheetSize() }
        .deleteQuestion($deleting)
        .sheet(item: $aiToolsFor) { h in AIToolsView(host: h).macSheetSize() }
        .sheet(item: $filesFor) { h in HostFilesView(host: h) }
        .modifier(AIFolderPrompt(request: $aiFolder))
        .alert("New Group", isPresented: $newGroup) {
            TextField("Name", text: $groupName)
            Button("Save") {
                let name = groupName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty { v.groups.append(HostGroup(name: name)) }
                groupName = ""
            }
            Button("Cancel", role: .cancel) { groupName = "" }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data, .text, .plainText]) { r in
            guard let url = try? r.get(), url.startAccessingSecurityScopedResource() else { return }
            defer { url.stopAccessingSecurityScopedResource() }
            let result = v.importHosts(try? String(contentsOf: url, encoding: .utf8))
            // The file picker has to close first.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { imported = result }
        }
        .alert(imported?.title ?? "", isPresented: Binding(get: { imported != nil }, set: { if !$0 { imported = nil } }), presenting: imported) { _ in Button("OK") {} } message: { r in if let m = r.message { Text(m) } }
    }

    func newHost() { editing = Host(groupID: group?.id) }

    var pagesMenu: some View {
        Menu {
            Section {
                Button("Keychain", systemImage: "key") { page = .keychain }
                Button("Port Forwarding", systemImage: "arrow.left.arrow.right") { page = .forwards }
                Button("Snippets", systemImage: "curlybraces") { page = .snippets }
                Button("Known Hosts", systemImage: "touchid") { page = .knownHosts }
                Button("Logs", systemImage: "clock") { page = .logs }
            }
            sortPicker
        } label: { Image(systemName: "line.3.horizontal") }.accessibilityLabel("Other pages")
    }
    var sortPicker: some View {
        Picker("Sort", selection: $sortAZ) { Text("Sort A to Z").tag(true); Text("Sort Z to A").tag(false) }.pickerStyle(.inline).labelsHidden()
    }

    func groupRow(_ g: HostGroup) -> some View {
        NavigationLink { HostsView(group: g, compact: compact) } label: {
            HStack(spacing: 12) {
                Image(systemName: "folder.fill").font(.system(size: 17)).foregroundStyle(.white)   // the tile keeps its size, so its icon must too
                    .frame(width: 36, height: 36).background(.blue, in: .rect(cornerRadius: 9)).accessibilityHidden(true)
                VStack(alignment: .leading) {
                    Text(g.name)
                    Text(counted(v.hosts(in: g.id).count, "host", "hosts")).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .swipeActions { Button("Delete") { askDelete(g) }.tint(.red) }
        .contextMenu { Button("Delete Group", systemImage: "trash", role: .destructive) { askDelete(g) } }
        .glassRow()
    }

    func rows(_ hosts: [Host]) -> some View {
        ForEach(hosts) { h in
            HStack(spacing: 4) {
                Button { sessions.connect(h) } label: {
                    HStack(spacing: 12) {
                        HostIcon(host: h)
                        VStack(alignment: .leading) {
                            HStack(spacing: 5) {
                                Text(h.title).foregroundStyle(.primary)
                                if SessionLockPolicy.applies(to: h) {
                                    Image(systemName: "lock.fill").font(.caption2).foregroundStyle(.secondary).accessibilityLabel("Asks for \(Biometry.name)")
                                }
                            }
                            Text("ssh, \(v.userName(for: h))\(h.tags.isEmpty ? "" : " · #" + h.tags.joined(separator: " #"))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        if sessions.open.contains(where: { $0.host.id == h.id && $0.connected }) { Circle().fill(.green).frame(width: 8).accessibilityLabel("Connected") }
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Menu { hostMenu(h) } label: { Image(systemName: "ellipsis").foregroundStyle(.secondary).frame(width: 44, height: 44).contentShape(Rectangle()) }
                    .buttonStyle(.borderless).accessibilityLabel("More for \(h.title)")
            }
            .swipeActions {
                Button("Delete") { askDelete(h) }.tint(.red)
                Button("Edit") { editing = h }.tint(.blue)
                Button("Duplicate") { duplicate(h) }.tint(.gray)
            }
            .contextMenu { hostMenu(h) }
            .glassRow()
        }
    }

    /// The three-dot button and a long press show the same.
    @ViewBuilder func hostMenu(_ h: Host) -> some View {
        Section {
            Button("Connect", systemImage: "play") { sessions.connect(h) }
            Button("Files", systemImage: "folder") { filesFor = h }
            Button("Edit", systemImage: "pencil") { editing = h }
        }
        Section {
            Button("Add SSH Key to Server", systemImage: "key.viewfinder") { installFor = h }
            Button("Install AI Tools…", systemImage: "wand.and.stars") { aiToolsFor = h }
            AIOpenWithMenu(host: h, folderFor: $aiFolder)
            Button("Duplicate", systemImage: "plus.square.on.square") { duplicate(h) }
        }
        Section { Button("Delete", systemImage: "trash", role: .destructive) { askDelete(h) } }
    }

    func askDelete(_ h: Host) {
        deleting = PendingDelete(title: "Delete host “\(h.title)”?", message: "Its saved password is removed too. This can't be undone.") {
            v.hosts.removeAll { $0.id == h.id }
        }
    }
    func askDelete(_ g: HostGroup) {
        let n = v.hosts(in: g.id).count
        let kept = n == 0 ? "" : "Its \(counted(n, "host stays", "hosts stay")) in the list, without a group. "
        deleting = PendingDelete(title: "Delete group “\(g.name)”?", message: kept + "This can't be undone.") { v.deleteGroup(g.id) }
    }
    /// Copies a host with its saved password, which is in the Keychain under the host's id.
    func duplicate(_ h: Host) {
        var c = h; c.id = UUID(); c.label = h.title + " copy"
        if let pw = Secrets.get(h.passwordAccount) { Secrets.set(pw, for: c.passwordAccount) }
        v.hosts.append(c)
    }
}

/// A form field with its name above it, so the name stays visible after typing.
struct NamedField<Field: View>: View {
    let name: String
    @ViewBuilder let field: Field
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name).font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
            field.accessibilityLabel(name)
        }
    }
}

extension View {
    /// The New Host / Edit Host form as a sheet. "Save and Connect" connects once the form is gone, because the terminal can't open on top of it.
    /// `connect` replaces connecting to the saved host. With it, an existing host has the button too.
    func hostForm(_ host: Binding<Host?>, saved: @escaping () -> Void = {}, connect: ((Host) -> Void)? = nil) -> some View { modifier(HostForm(host: host, saved: saved, connect: connect)) }
}
private struct HostForm: ViewModifier {
    @Binding var host: Host?
    let saved: () -> Void, connect: ((Host) -> Void)?
    @State private var next: Host?
    func body(content: Content) -> some View {
        content.sheet(item: $host, onDismiss: { if let h = next { next = nil; if let connect { connect(h) } else { Sessions.shared.connect(h) } } }) { h in
            HostEditor(host: h, canConnect: connect != nil, done: { h, connects in if connects { next = h }; saved() }).macSheetSize()
        }
    }
}

struct HostEditor: View {
    @EnvironmentObject var v: Vault
    @Environment(\.dismiss) var dismiss
    @State var host: Host
    /// Offers "Save and Connect" for a host that exists already.
    var canConnect = false
    /// Called with the saved host when the form is saved, not when it is cancelled. true: with "Save and Connect".
    var done: (Host, Bool) -> Void = { _, _ in }
    @State var password = ""
    @State var tags = ""
    @State var newEnv = NewVariable()
    @State var more = false
    @State var invalid: String?
    @State var asking = false
    @State var unmarked = false   // the owner took the lock off
    @State var auth: Auth = .password
    @State var keySheet: KeySheet?
    @State var installKey = false
    enum Auth: Hashable { case password, key }
    enum KeySheet: Identifiable { case generate, paste; var id: Int { hashValue } }
    enum F: Hashable { case host, user, pass, name, port, tags }
    @FocusState var focus: F?

    var keyTitle: String { v.key(host.keyID).map { "\($0.label) (\($0.type))" } ?? "Choose a key" }
    var isNew: Bool { !v.hosts.contains { $0.id == host.id } }
    /// What is behind "More options" when it is closed. A port that isn't the usual one is worth seeing.
    var moreNote: String { host.port == 22 ? "Name, port, group…" : "Port \(host.port)" }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    NamedField(name: "Address") {
                        TextField("Address", text: $host.hostname, prompt: Text("192.0.2.10 or example.com")).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                            .focused($focus, equals: .host).submitLabel(.next).onSubmit { focus = .user }
                    }
                    NamedField(name: "Username") {
                        TextField("Username", text: $host.username, prompt: Text(v.userName(for: host))).textInputAutocapitalization(.never).autocorrectionDisabled()
                            .focused($focus, equals: .user).submitLabel(.next).onSubmit { focus = .pass }
                    }
                    Picker("Sign in with", selection: $auth) { Text("Password").tag(Auth.password); Text("SSH Key").tag(Auth.key) }
                        .pickerStyle(.segmented)
                    if auth == .password {
                        NamedField(name: "Password (optional)") {
                            SecureField("Password (optional)", text: $password, prompt: Text("Asked when you connect")).focused($focus, equals: .pass).submitLabel(.done).onSubmit { focus = nil }
                        }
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
                } footer: {
                    if host.username.isEmpty { Text("Without a username, NET SSH signs in as \(v.userName(for: host)).") }
                }
                if auth == .key, let k = v.key(host.keyID), host.lastConnected == nil, !host.hostname.isEmpty {
                    Section {
                        VStack(alignment: .leading, spacing: 10) {
                            Label { Text("**New server?** \(k.label) needs to be on \(host.title) before you can sign in with it.") } icon: { Image(systemName: "key.viewfinder").foregroundStyle(NetTheme.accent) }
                            Button("Add Key to Server…") { if commit() { installKey = true } }.buttonStyle(.borderedProminent)
                        }.padding(.vertical, 4)
                    }
                }
                Section {
                    Button { withAnimation { more.toggle() } } label: {
                        HStack {
                            Text("More options").foregroundStyle(.primary)
                            Spacer()
                            if !more { Text(moreNote).foregroundStyle(.secondary) }
                            Image(systemName: more ? "chevron.down" : "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.secondary).accessibilityHidden(true)
                        }.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).accessibilityLabel("More options").accessibilityValue(more ? "Open" : "Closed, \(moreNote)")
                    if more { moreOptions }
                }
                if more, v.settings.sessionLock == true {
                    let all = v.settings.sessionLockAllHosts ?? true
                    Section {
                        Toggle("Ask for \(Biometry.name) to open", isOn: Binding(get: { all || host.askToOpen == true }, set: setAsk))
                            .disabled(all || asking)
                    } header: { Text("Security") } footer: {
                        Text(all ? "Settings › Security & Privacy asks for every host. Pick \"Only hosts I mark\" there to choose hosts one by one."
                                 : "Asks before opening this host's session when it is already connected.")
                    }
                }
            }
            .scrollDismissesKeyboard(Platform.isMac ? .never : .immediately)
            .alert("Check this host", isPresented: Binding(get: { invalid != nil }, set: { if !$0 { invalid = nil } })) { Button("OK") {} } message: { Text(invalid ?? "") }
            .netBG().navigationTitle(isNew ? "New Host" : "Edit Host")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(action: { dismiss() }) { Image(systemName: "xmark") }.accessibilityLabel("Cancel") } }
            .safeAreaInset(edge: .bottom) { saveButtons }
            .onAppear {
                guard !loaded else { return }   // it also appears when coming back from the Terminal page
                loaded = true
                tags = host.tags.joined(separator: ", "); password = Secrets.get(host.passwordAccount) ?? ""
                auth = host.keyID != nil ? .key : .password
                more = !isNew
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
    @State var loaded = false

    /// Taking the lock off a saved host is for its owner only.
    func setAsk(_ on: Bool) {
        guard !on, SessionLockPolicy.isMarked(host.id) else { host.askToOpen = on; return }
        asking = true
        Task {
            let refusal = await SessionLockPolicy.refusal("Stop asking before opening \(host.title)")
            asking = false
            if let refusal { if !refusal.isEmpty { invalid = refusal } } else { host.askToOpen = false; unmarked = true }
        }
    }

    @ViewBuilder var moreOptions: some View {
        NamedField(name: "Name") { TextField("Name", text: $host.label, prompt: Text("Same as the address")).focused($focus, equals: .name) }
        NamedField(name: "Port") { TextField("Port", value: $host.port, format: .number.grouping(.never)).keyboardType(.numberPad).focused($focus, equals: .port) }
        Picker("Group", selection: $host.groupID) { Text("None").tag(UUID?.none); ForEach(v.groups) { Text($0.name).tag(UUID?.some($0.id)) } }
        NamedField(name: "Tags") { TextField("Tags", text: $tags, prompt: Text("web, production")).textInputAutocapitalization(.never).autocorrectionDisabled().focused($focus, equals: .tags) }
        Picker("Jump host", selection: $host.jumpHostID) { Text("None").tag(UUID?.none); ForEach(v.hosts.filter { $0.id != host.id }) { Text($0.title).tag(UUID?.some($0.id)) } }
        Picker("Startup snippet", selection: $host.startupSnippetID) { Text("None").tag(UUID?.none); ForEach(v.snippets) { Text($0.name).tag(UUID?.some($0.id)) } }
        Picker("Saved identity", selection: $host.identityID) { Text("None").tag(UUID?.none); ForEach(v.identities) { Text($0.label).tag(UUID?.some($0.id)) } }
        NavigationLink { HostTerminalOptions(host: $host, newEnv: $newEnv) } label: { LabeledContent("Terminal", value: "Charset, Backspace") }
    }

    /// Done is here and not in a bar of the keyboard: iOS puts that bar over these buttons, where it swallows the taps.
    var saveButtons: some View {
        let connects = isNew || canConnect, typing = focus != nil && !Platform.isMac
        let empty = host.hostname.trimmingCharacters(in: .whitespaces).isEmpty
        return VStack(spacing: 4) {
            Button { save(connects: connects) } label: { Text(connects ? "Save and Connect" : "Save").wideLabel() }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(empty)
            if connects || typing {
                ZStack {
                    if connects { Button { save(connects: false) } label: { Text("Save only").frame(minHeight: 36) }.disabled(empty) }
                    if typing { HStack { Spacer(); Button { focus = nil } label: { Text("Done").fontWeight(.semibold).frame(minHeight: 36).padding(.horizontal, 8) } } }
                }.buttonStyle(.borderless)
            }
        }
        .frame(maxWidth: 500).padding(.horizontal, 16).padding(.vertical, 8).frame(maxWidth: .infinity).background(.bar)
    }

    func save(connects: Bool) { if commit() { done(host, connects); dismiss() } }
    /// Checks and stores the host without closing the form. Returns false when a field is invalid.
    @discardableResult func commit() -> Bool {
        host.hostname = host.hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        host.username = host.username.trimmingCharacters(in: .whitespacesAndNewlines)
        host.label = host.label.trimmingCharacters(in: .whitespacesAndNewlines)
        if let problem = HostAddress.problem(host: host.hostname, port: host.port) {
            if !(1...65535).contains(host.port) { more = true }   // so the port can be seen
            invalid = problem; return false
        }
        if !newEnv.name.isEmpty { host.env[newEnv.name] = newEnv.value; newEnv = NewVariable() }   // typed, but Add wasn't tapped
        host.tags = tags.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        // Password mode signs in with the password only. Key mode keeps any saved password, which
        // "Add Key to Server" can use for its one password sign-in.
        if auth == .password { host.keyID = nil }
        Secrets.set(password, for: host.passwordAccount)
        if let i = v.hosts.firstIndex(where: { $0.id == host.id }) { v.hosts[i] = host } else { v.hosts.append(host) }
        let on = host.askToOpen == true
        if on || unmarked { Sessions.shared.open.filter { $0.host.id == host.id }.forEach { $0.mark(on) } }
        return true
    }
}

/// An environment variable that is being typed.
struct NewVariable { var name = "", value = "" }

/// New Host › More options › Terminal.
struct HostTerminalOptions: View {
    @Binding var host: Host
    @Binding var newEnv: NewVariable
    @State var deleting: PendingDelete?
    var body: some View {
        Form {
            Section {
                Picker("Charset", selection: $host.charset) { ForEach(["utf-8", "iso-8859-1", "windows-1252"], id: \.self) { Text($0) } }
                Toggle("Backspace as CTRL+H", isOn: $host.backspaceCtrlH)
            }
            Section("Environment variables") {
                ForEach(host.env.keys.sorted(), id: \.self) { k in
                    Text("\(k)=\(host.env[k] ?? "")").font(.system(.body, design: .monospaced))
                        .deleteActions {
                            deleting = PendingDelete(title: "Delete variable “\(k)”?", message: "It is removed when you save the host.") { host.env[k] = nil }
                        }
                }
                HStack { TextField("NAME", text: $newEnv.name).textInputAutocapitalization(.characters); TextField("value", text: $newEnv.value)
                    Button("Add") { if !newEnv.name.isEmpty { host.env[newEnv.name] = newEnv.value; newEnv = NewVariable() } } }
            }
        }
        .deleteQuestion($deleting)
        .netBG().navigationTitle("Terminal").navigationBarTitleDisplayMode(.inline)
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
                    RowStack {
                        VStack(alignment: .leading) {
                            Label(k.label, systemImage: "key.fill")
                            Text("Key Type: \(k.type)").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Add to Server", systemImage: "arrow.up.to.line") { installKey = k }
                            .buttonStyle(.bordered).controlSize(.small).disabled(v.hosts.isEmpty)
                            .dynamicTypeSize(...DynamicTypeSize.xLarge).lineLimit(1).layoutPriority(1)   // larger text would leave no room for the key's name
                    }
                    .glassRow()
                    .contextMenu { Button("Add to Server", systemImage: "arrow.up.to.line") { installKey = k }
                                   Button("Copy public key") { UIPasteboard.general.string = k.publicLine }
                                   Button("Delete", systemImage: "trash", role: .destructive) { askDelete(k) } }
                    .swipeActions { Button("Delete") { askDelete(k) }.tint(.red)
                                    Button("Add to Server") { installKey = k }.tint(.green) }
                }
            }
            Section("Identities") {
                ForEach(v.identities) { i in
                    Label("\(i.label) · \(i.username)", systemImage: "person.fill")
                        .deleteActions {
                            deleting = PendingDelete(title: "Delete identity “\(i.label)”?") { v.identities.removeAll { $0.id == i.id } }
                        }
                        .glassRow()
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
        let used = n == 0 ? "" : counted(n, "host uses this key. It", "hosts use this key. They") + " will ask for a password instead. "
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
                TextField("Username", text: $identity.username).textInputAutocapitalization(.never).autocorrectionDisabled()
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
                    .deleteActions {
                        deleting = PendingDelete(title: "Delete snippet “\(s.name)”?") { v.snippets.removeAll { $0.id == s.id } }
                    }
                    .glassRow()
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
                        Text(String(f.kind.rawValue.prefix(1))).font(.system(size: 17, weight: .bold)).foregroundStyle(.white).frame(width: 30, height: 30).background(.green, in: .rect(cornerRadius: 7))
                        VStack(alignment: .leading) {
                            Text(f.label.isEmpty ? "\(f.kind.rawValue) Rule" : f.label)
                            Text(f.summary(host: v.host(f.hostID)?.title ?? "?") + (f.isOn ? "" : " (off)")).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { editing = f }.accessibilityElement(children: .combine).accessibilityAddTraits(.isButton)
                    .deleteActions { deleting = PendingDelete(title: "Delete port forward “\(f.label.isEmpty ? "\(f.kind.rawValue) Rule" : f.label)”?") { v.forwards.removeAll { $0.id == f.id } } }
                    .glassRow()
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
                NamedField(name: "Label") { TextField("Label", text: $rule.label, prompt: Text("Optional")) }
                Picker("Host", selection: $rule.hostID) { Text("Select a host").tag(UUID?.none); ForEach(v.hosts) { Text($0.title).tag(UUID?.some($0.id)) } }
                NamedField(name: rule.kind == .remote ? "Port on the server" : "Local port") { TextField("Port", value: $rule.localPort, format: .number.grouping(.never)).keyboardType(.numberPad) }
                NamedField(name: "Bind address") { TextField("Bind address", text: $rule.bindAddress).textInputAutocapitalization(.never).autocorrectionDisabled() }
                if rule.kind != .dynamic {
                    NamedField(name: "Destination address") { TextField("Destination address", text: $rule.destination).textInputAutocapitalization(.never).autocorrectionDisabled() }
                    NamedField(name: "Destination port") { TextField("Destination port", value: $rule.destinationPort, format: .number.grouping(.never)).keyboardType(.numberPad) }
                }
            }
            .scrollDismissesKeyboard(Platform.isMac ? .never : .immediately)   // on an iPad on its side it covers most of the form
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
                .deleteActions { askDelete(k) }
                .glassRow()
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
    @Environment(\.dynamicTypeSize) private var size
    var body: some View {
        List(v.logs) { l in
            RowStack {
                VStack(alignment: .leading) { Text(l.date, style: .date).font(.caption.bold()); Text(l.date, style: .time).font(.caption2).foregroundStyle(.secondary) }
                    .frame(width: size.isAccessibilitySize ? nil : 90, alignment: .leading)
                VStack(alignment: .leading) { Text(l.user.isEmpty ? "—" : l.user).font(.caption); Text(l.device).font(.caption2).foregroundStyle(.secondary) }
                Spacer()
                Text(l.hostTitle).font(.caption)
            }
            .glassRow()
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
    var body: some View {
        List {
            Section {
                RowStack {
                    TextField("ssh user@hostname -p port", text: $quick).textInputAutocapitalization(.never).autocorrectionDisabled().onSubmit(go)
                    Button("CONNECT", action: go).font(.caption.bold()).disabled(quick.isEmpty)
                }
                .glassRow()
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
                        .contextMenu { Button("Close Session", systemImage: "xmark", role: .destructive) { sessions.close(s) } }
                        .glassRow()
                    }
                }
            }
            let recent = v.hosts.filter { $0.lastConnected != nil }.sorted { $0.lastConnected! > $1.lastConnected! }.prefix(5)
            if !recent.isEmpty {
                Section("Recent connections") {
                    ForEach(Array(recent)) { h in
                        Button { sessions.connect(h) } label: { HStack { HostIcon(host: h); VStack(alignment: .leading) { Text(h.title); Text(verbatim: "ssh \(h.username.isEmpty ? "" : h.username + "@")\(h.hostname) -p \(h.port)").font(.caption).foregroundStyle(.secondary) } }.foregroundStyle(SwiftUI.Color.primary) }
                            .glassRow()
                    }
                }
            }
        }
        .scrollDismissesKeyboard(Platform.isMac ? .never : .immediately)   // it covers the tabs
        .alert("Quick Connect", isPresented: Binding(get: { invalid != nil }, set: { if !$0 { invalid = nil } })) { Button("OK") {} } message: { Text(invalid ?? "") }
        .hostForm($newHost, saved: { quick = "" })
        .netBG().navigationTitle("Connections")
        .navigationBarTitleDisplayMode(.inline)
    }
    func go() {
        guard let a = HostAddress.parse(quick) else { invalid = "Type an address, for example user@192.0.2.1 or user@example.com -p 2222."; return }
        if let problem = HostAddress.problem(host: a.host, port: a.port) { invalid = problem; return }
        let h = Host(label: a.host, hostname: a.host, port: a.port, username: a.user)
        // A typed username must match, so "ssh root@host" doesn't log in as the saved host's other user.
        if let existing = v.hosts.first(where: { $0.hostname == h.hostname && $0.port == h.port && (h.username.isEmpty || $0.username == h.username) }) { sessions.connect(existing); quick = "" }
        else { newHost = h }   // so its username and password or key can be filled in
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

/// What the app is doing while it connects. Not behind a question: VoiceOver would read it there.
private struct ConnectSteps: View {
    @ObservedObject var questions: ConnectQuestions
    let log: [String]
    var body: some View {
        if !questions.asking {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(log.enumerated()), id: \.offset) { Text("• " + $1).font(.caption.monospaced()) }
            }.foregroundStyle(.white).padding().background(.ultraThinMaterial, in: .rect(cornerRadius: 12)).padding()
        }
    }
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
    @State var editing: Host?
    @StateObject var keyboard = HardwareKeyboard()
    /// The key row, when the user chose. nil: shown when no hardware keyboard is attached.
    @State var showKeys: Bool?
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
                if let end = session.end {
                    SessionEndCard(end: end, keyRefused: session.keyRefused, reconnect: session.reconnect, edit: v.host(session.host.id).map { h in { editing = h } },
                                   addKey: { installKey = true }, close: { sessions.close(session) })
                } else if !session.connected {
                    ConnectSteps(questions: session.questions, log: session.log)
                }
                VStack { Spacer(); SignInBanner(session: session) }
                    .animation(reduceMotion ? nil : .spring(duration: 0.3), value: session.signInLink)
            }
            keyBar
        }
        .connectQuestions(session.questions)
        .modifier(ServerRequests(session: session))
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
        .sheet(isPresented: $showSnippets) { SnippetPicker(session: session).appData().presentationDetents([.medium, .large]) }
        .sheet(isPresented: $showSFTP) { if let c = session.client { SFTPView(client: c, server: session.host.title) } }
        .sheet(isPresented: $showAITools) { AIToolsView(host: session.host).macSheetSize() }
        .sheet(isPresented: $installKey, onDismiss: {
            // Connect again once the key is on the server.
            if keyAdded { keyAdded = false; session.reconnect() }
        }) { InstallKeyView(keyID: session.host.keyID ?? v.identity(session.host.identityID)?.keyID, hostID: session.host.id, added: { keyAdded = true }).macSheetSize() }
        .hostForm($editing, connect: { _ in session.reconnect() })
        .onAppear {
            session.checkLock()
            session.applyAppearance()
            if !session.locked, session.connected { session.terminalView.becomeFirstResponder() }   // before that there is nothing to type, and the keyboard would cover a question
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { session.applyAppearance() }
        }
        .onDisappear { session.noteHidden() }
        .onChange(of: phase) { _, p in
            if p == .background { session.noteHidden() }
            if p == .active, sessions.active?.id == session.id { session.checkLock() }
        }
        .onChange(of: session.locked) { _, l in
            // A locked session takes no typing, from the screen or a hardware keyboard.
            guard l else { if session.connected { session.terminalView.becomeFirstResponder() }; return }
            session.terminalView.resignFirstResponder()
            // Its sheets would stay on top of the lock and usable.
            showSnippets = false; showSFTP = false; showAITools = false; installKey = false; editing = nil
        }
        // Typing goes to the terminal once it is connected, also after a question took the keyboard. After the end it does nothing, so the keyboard goes away.
        .onChange(of: session.connected) { _, c in
            if session.locked { return }
            if c { _ = session.terminalView.becomeFirstResponder() } else { _ = session.terminalView.resignFirstResponder() }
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
                    if keyboard.attached { Button(keysShown ? "Hide Key Row" : "Show Key Row", systemImage: "keyboard") { showKeys = !keysShown } }
                } label: { chipLabel("plus") }.accessibilityLabel("Add")
                Menu {
                    ForEach(sessions.open) { s in
                        Button { sessions.active = s } label: { Label(s.host.title, systemImage: s.id == session.id ? "checkmark" : (s.connected ? "circle.fill" : "circle")) }
                    }
                } label: { chipLabel("square.grid.2x2") }.accessibilityLabel("Sessions")
            }
            if keysShown { softKeys }
        }
        .padding(.horizontal, 10).padding(.top, 10).padding(.bottom, 6)
        .background(NetTheme.panel, in: UnevenRoundedRectangle(topLeadingRadius: embedded ? 0 : 22, topTrailingRadius: embedded ? 0 : 22))
    }

    /// A Mac always has a hardware keyboard, so the on-screen key row is only for iPhone and iPad.
    var keysShown: Bool { !Platform.isMac && (showKeys ?? !keyboard.attached) }

    var softKeys: some View {
        HStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    Button { session.terminalView.paste(nil) } label: {   // tells the shell that it is a paste, so several lines don't run on their own
                        Image(systemName: "doc.on.clipboard").frame(minWidth: 40, minHeight: 40)
                    }.accessibilityLabel("Paste")
                    key("esc") { send([0x1b]) }
                    key("tab") { send([0x09]) }
                    key("ctrl", on: ctrlOn) { ctrlOn.toggle(); session.terminalView.controlModifier = ctrlOn }
                    key("alt", on: altOn) { altOn.toggle(); session.terminalView.metaModifier = altOn }
                    key("^C") { send([0x03]) }
                    key("←") { session.terminalView.sendKeyLeft() }
                    key("↑") { session.terminalView.sendKeyUp() }
                    key("↓") { session.terminalView.sendKeyDown() }
                    key("→") { session.terminalView.sendKeyRight() }
                    key("home") { session.terminalView.sendKeyHome() }
                    key("end") { session.terminalView.sendKeyEnd() }
                    key("pgup", label: "Page Up") { send([0x1b, 0x5b, 0x35, 0x7e]) }
                    key("pgdn", label: "Page Down") { send([0x1b, 0x5b, 0x36, 0x7e]) }
                    key("/") { send(Array("/".utf8)) }
                    key("?") { send(Array("?".utf8)) }
                    key("|") { send(Array("|".utf8)) }
                    key("-") { send(Array("-".utf8)) }
                    key("~") { send(Array("~".utf8)) }
                    key("shift\ntab") { send([0x1b, 0x5b, 0x5a]) }
                    key("AI\nTools") { showAITools = true }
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
    func key(_ t: String, label: String? = nil, on: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: { UIImpactFeedbackGenerator(style: .light).impactOccurred(); action() }) {
            Text(t).font(.system(size: t.contains("\n") ? 12 : 16, weight: .medium)).multilineTextAlignment(.center).lineSpacing(-2)
                .frame(minWidth: 40, minHeight: 40).padding(.horizontal, 4)
                .background(on ? NetTheme.accent.opacity(0.25) : .clear, in: .rect(cornerRadius: 10))
        }.accessibilityLabel(label ?? t.replacingOccurrences(of: "\n", with: " "))
    }
}

/// Whether a hardware keyboard is attached to the iPhone or iPad.
@MainActor final class HardwareKeyboard: ObservableObject {
    @Published private(set) var attached = HardwareKeyboard.now
    private var watching: [NSObjectProtocol] = []
    init() {
        watching = [Notification.Name.GCKeyboardDidConnect, .GCKeyboardDidDisconnect].map {
            NotificationCenter.default.addObserver(forName: $0, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.attached = Self.now } }
        }
    }
    deinit { watching.forEach { NotificationCenter.default.removeObserver($0) } }
    static var now: Bool {
        #if targetEnvironment(simulator)
        return UserDefaults.standard.bool(forKey: "sim-hardware-keyboard")   // it always has the Mac's keyboard
        #else
        return GCKeyboard.coalesced != nil
        #endif
    }
}

/// Over the terminal when it isn't connected any more, or never was.
struct SessionEndCard: View {
    let end: SessionEnd
    let keyRefused: Bool
    let reconnect: () -> Void
    /// nil when the host has been deleted.
    let edit: (() -> Void)?
    let addKey: () -> Void, close: () -> Void
    var body: some View {
        ViewThatFits(in: .vertical) { card; ScrollView { card }.scrollBounceBehavior(.basedOnSize) }
            .frame(maxWidth: 420, maxHeight: .infinity, alignment: .bottom).padding(16)
    }
    var card: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(end.title).font(.headline).accessibilityAddTraits(.isHeader)
            Text(end.message).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if keyRefused { Button(action: addKey) { Label("Add Key to Server…", systemImage: "key.viewfinder").wideLabel() }.buttonStyle(.borderedProminent) }
            Button(action: reconnect) { Text(end.again).wideLabel() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            ButtonPair {
                Button { edit?() } label: { Text("Edit Host").wideLabel() }.buttonStyle(.bordered).disabled(edit == nil)
            } second: {
                Button(action: close) { Text("Close").wideLabel() }.buttonStyle(.bordered)
            }
        }
        .padding(16).frame(maxWidth: .infinity).background(.regularMaterial, in: .rect(cornerRadius: 18))
        .accessibilityElement(children: .contain)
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
        let targets = allTabs ? sessions.open.filter { !$0.needsUnlock } : [session]   // nothing is typed into a locked session, or one that would lock when shown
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
            AboutSection()
        }
        .netBG().navigationTitle("Profile")
        .modifier(RestoreFlow(choosing: $restoring))
    }
}

/// What NET SSH promises, and where to read more. In Settings as well as in Profile, because iPad and Mac have no Profile page.
struct AboutSection: View {
    static let site = URL(string: "https://ismailahmedmv.github.io/netssh/")!
    var body: some View {
        Section("About") {
            VStack(alignment: .leading, spacing: 6) {
                Text("Free. No account needed. No ads.").font(.headline)
                Text("Your servers stay on this \(Platform.deviceName) unless you turn on sync. Sync is encrypted and uses your own iCloud or Google Drive.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }.padding(.vertical, 4)
            link("Privacy Policy", "hand.raised", "privacy.html")
            link("Support", "questionmark.circle", "support.html")
            LabeledContent("Version", value: version)
        }
    }
    func link(_ title: String, _ icon: String, _ page: String) -> some View {
        Link(destination: Self.site.appendingPathComponent(page)) {
            HStack { Label(title, systemImage: icon); Spacer(); Image(systemName: "arrow.up.right.square").foregroundStyle(.secondary).accessibilityHidden(true) }
        }
    }
    var version: String {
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
        Label { VStack(alignment: .leading) { Text(title); Text(note).font(.caption).foregroundStyle(SwiftUI.Color.secondary) } } icon: { Image(systemName: icon) }
    }
    func backupFile() -> URL? {
        guard let d = v.exportBackup() else { return nil }
        let u = Self.file
        do { try d.write(to: u, options: [.atomic, .completeFileProtection]) } catch { return nil }
        return u
    }
    private static let file = FileManager.default.temporaryDirectory.appendingPathComponent("NETSSH-backup.json")
    /// Host names and users are in it, so it doesn't stay behind. Called when the app starts: a share may still read it before that.
    static func removeOldFile() { try? FileManager.default.removeItem(at: file) }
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
            AboutSection()
        }
        .netBG().navigationTitle("Settings")
        .alert("Set PIN", isPresented: $setPIN) {
            SecureField("New PIN", text: $pin).keyboardType(.numberPad)
            SecureField("Same PIN again", text: $pinAgain).keyboardType(.numberPad)
            Button("Save") {
                if (4...8).contains(pin.count), pin.allSatisfy(\.isNumber), pin == pinAgain, Secrets.set(pin, for: "app-pin") { v.settings.usePIN = true } else { badPIN = true }
                pin = ""; pinAgain = ""
            }
            Button("Cancel", role: .cancel) { pin = ""; pinAgain = "" }
        } message: { Text("4 to 8 digits. NET SSH asks for it when it opens.") }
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
    @State var autoAsked = false
    @ObservedObject var macAway = MacAway.shared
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
        .onAppear { autoAsk() }
        .onChange(of: macAway.away) { _, away in if !away { autoAsk() } }
    }
    /// Asks once on its own, but not while a Mac's user is in another app.
    func autoAsk() {
        guard v.settings.useFaceID, !macAway.away, !autoAsked else { return }
        autoAsked = true; faceID()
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
        MacAway.shared.questionOpens()
        let ctx = LAContext()
        // Face ID first, then the device passcode (the Mac login password on a Mac without Touch ID).
        // Face ID alone left people stuck once it locked itself out after failed scans.
        ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Unlock NET SSH") { ok, _ in
            DispatchQueue.main.async { asking = false; MacAway.shared.questionClosed(ok: ok); if ok { attempts = 0; waitStamp = 0; AppLock.shared.openedByOwner = true; locked = false } }
        }
    }
}


enum Biometry {
    /// Asked once: a device's sensor doesn't change, and every question to iOS holds up the screen that is being drawn.
    static let type: LABiometryType = {
        let ctx = LAContext()
        _ = ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        return ctx.biometryType
    }()
    /// "Face ID", "Touch ID" or "Optic ID" for this device; "Touch ID or Password" on a Mac without Touch ID.
    static var name: String {
        switch type {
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
