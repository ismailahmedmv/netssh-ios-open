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
    @State var locked = Vault.shared.settings.useFaceID || Vault.shared.settings.usePIN
    @State var backgroundedAt: Date?

    var body: some Scene {
        WindowGroup {
            ZStack {
                RootView()
                if locked { LockView(locked: $locked) }
                if phase != .active && !locked { Rectangle().fill(.ultraThinMaterial).ignoresSafeArea() }
            }
            .onOpenURL { u in if u.scheme == "netssh" { Account.shared.handleCallback(u) } }
            .onAppear { Platform.setMacMinimumWindowSize() }
            #if targetEnvironment(simulator)
            .task {
                let env = ProcessInfo.processInfo.environment
                NSLog("NETSSHSYNC hook cb=%d", env["NETSSH_CALLBACK"]?.count ?? -1)
                if let cb = env["NETSSH_CALLBACK"], let u = URL(string: cb) { Account.shared.handleCallback(u); for _ in 0..<60 where Account.shared.session == nil { try? await Task.sleep(for: .seconds(1)) } }
                if env["NETSSH_AUTOSYNC"] != nil { Account.shared.syncNow() }
            }
            #endif
            .environmentObject(vault)
            .environmentObject(sessions)
            .preferredColorScheme(preferredScheme(vault.settings))
            .onChange(of: phase) { _, p in
                if p == .background { backgroundedAt = Date() }
                if p == .active, let t = backgroundedAt,
                   vault.settings.useFaceID || vault.settings.usePIN,
                   Date().timeIntervalSince(t) > Double(vault.settings.autoLockMinutes * 60) { locked = true }
                UIApplication.shared.isIdleTimerDisabled = vault.settings.preventSleep && !sessions.open.isEmpty
            }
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
        if (v.settings.uiStyle ?? "iOS 27") == "Liquid Glass" {
            if #available(iOS 18.0, *) { content.scrollContentBackground(.hidden).containerBackground(for: .navigation) { Wallpaper() } }
            else { content.scrollContentBackground(.hidden).background(Wallpaper()) }
        } else { content }
    }
}
extension View {
    func netBG() -> some View { modifier(NetBG()) }
    @ViewBuilder func glassRow() -> some View {
        if (Vault.shared.settings.uiStyle ?? "iOS 27") == "Liquid Glass" { self.listRowBackground(Rectangle().fill(.ultraThinMaterial)) } else { self }
    }
}
func preferredScheme(_ s: AppSettings) -> ColorScheme? { switch s.appearance ?? "System" { case "Light": return .light; case "Dark": return .dark; default: return nil } }

struct RootView: View {
    @EnvironmentObject var sessions: Sessions
    @Environment(\.horizontalSizeClass) var sizeClass
    @State var selection: SidebarItem? = .hosts
    @State var tab = 0
    @State var newHost: Host?
    @State var compactSettings = false

    var body: some View {
        Group {
            if sizeClass == .regular {
                // iPad full screen / wide split, and Mac: sidebar + detail, terminal shown inline.
                SplitRootView(selection: $selection)
            } else {
                // iPhone, and iPad in a narrow Split View or Slide Over: tabs + full-screen terminal.
                TabView(selection: $tab) {
                    NavigationStack { VaultsView() }.tabItem { Label("Vaults", systemImage: "archivebox") }.tag(0)
                    NavigationStack { ConnectionsView() }.tabItem { Label("Connections", systemImage: "terminal") }.tag(1)
                    NavigationStack { ProfileView() }.tabItem { Label("Profile", systemImage: "person.crop.circle") }.tag(2)
                }
                .fullScreenCover(item: $sessions.active) { s in TerminalScreen(session: s) }
            }
        }
        // Keep the sidebar selection and the active session in step.
        .onAppear { if let a = sessions.active { selection = .session(a.id) } }
        .onChange(of: sessions.active?.id) { _, id in
            if let id { selection = .session(id) }
            else if case .session? = selection { selection = .connections }
        }
        .onChange(of: selection) { _, sel in
            if case .session(let id)? = sel {
                if sessions.active?.id != id { sessions.active = sessions.open.first { $0.id == id } }
            } else if sizeClass == .regular, sessions.active != nil {
                sessions.active = nil   // the session keeps running; it just isn't on screen
            }
        }
        .onChange(of: sessions.open.map(\.id)) { _, ids in
            if case .session(let id)? = selection, !ids.contains(id) { selection = .connections }
        }
        .onReceive(NotificationCenter.default.publisher(for: .netNewHost)) { _ in
            if sessions.active == nil || sizeClass == .regular { newHost = Host() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .netQuickConnect)) { _ in
            if sizeClass == .regular { selection = .connections } else { sessions.active = nil; tab = 1 }
        }
        .onReceive(NotificationCenter.default.publisher(for: .netShowSettings)) { _ in
            if sizeClass == .regular { selection = .settings } else if sessions.active == nil { compactSettings = true }
        }
        .sheet(item: $newHost) { h in HostEditor(host: h) }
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

    var filtered: [Host] {
        let h = v.hosts.filter { search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) || $0.hostname.localizedCaseInsensitiveContains(search) || $0.tags.contains { $0.localizedCaseInsensitiveContains(search) } }
        return h.sorted { sortAZ ? $0.title.lowercased() < $1.title.lowercased() : $0.title.lowercased() > $1.title.lowercased() }
    }

    var body: some View {
        List {
            if !v.groups.isEmpty {
                Section("Groups") {
                    ForEach(v.groups) { g in
                        Label("\(g.name)  ·  \(v.hosts.filter { $0.groupID == g.id }.count) hosts", systemImage: "folder.fill")
                            .swipeActions { Button("Delete", role: .destructive) { v.groups.removeAll { $0.id == g.id } } }
                    }
                }
            }
            Section("Hosts") {
                ForEach(filtered) { h in
                    Button { sessions.connect(h) } label: {
                        HStack {
                            HostIcon(host: h)
                            VStack(alignment: .leading) {
                                Text(h.title).foregroundStyle(.primary)
                                Text("\(h.useTelnet ? "telnet" : h.useMosh ? "mosh" : "ssh"), \(h.username.isEmpty ? h.hostname : h.username)\(h.tags.isEmpty ? "" : " · #" + h.tags.joined(separator: " #"))")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if sessions.open.contains(where: { $0.host.id == h.id && $0.connected }) { Circle().fill(.green).frame(width: 8) }
                        }
                    }
                    .swipeActions {
                        Button("Delete", role: .destructive) { v.hosts.removeAll { $0.id == h.id } }
                        Button("Edit") { editing = h }.tint(.blue)
                        Button("Duplicate") { var c = h; c.id = UUID(); c.label += " copy"; v.hosts.append(c) }.tint(.gray)
                    }
                    .glassRow()
                    .contextMenu {
                        Button("Add SSH Key to Server", systemImage: "key.viewfinder") { installFor = h }
                        Button("Edit") { editing = h }
                        Button("Duplicate") { var c = h; c.id = UUID(); c.label += " copy"; v.hosts.append(c) }
                        Button("Delete", role: .destructive) { v.hosts.removeAll { $0.id == h.id } }
                    }
                }
            }
        }
        .searchable(text: $search)
        .netBG().navigationTitle("Hosts")
        .toolbar {
            Menu { Button("New Host", systemImage: "server.rack") { DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { editing = Host() } }
                   Button("New Group", systemImage: "folder") { DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { newGroup = true } }
                   Button("Import Hosts (~/.ssh/config)", systemImage: "square.and.arrow.down") { importing = true } } label: { Image(systemName: "plus") }
            Menu { Button("A–z") { sortAZ = true }; Button("Z–a") { sortAZ = false } } label: { Image(systemName: "ellipsis") }
        }
        .sheet(item: $editing) { h in HostEditor(host: h) }
        .sheet(item: $installFor) { h in InstallKeyView(hostID: h.id) }
        .alert("New Group", isPresented: $newGroup) {
            TextField("Name", text: $groupName)
            Button("Save") { if !groupName.isEmpty { v.groups.append(HostGroup(name: groupName)); groupName = "" } }
            Button("Cancel", role: .cancel) {}
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data, .text, .plainText]) { r in
            guard let url = try? r.get(), url.startAccessingSecurityScopedResource() else { return }
            defer { url.stopAccessingSecurityScopedResource() }
            if let text = try? String(contentsOf: url, encoding: .utf8) { v.hosts += SSHConfigImporter.parse(text) }
        }
    }
}

enum SSHConfigImporter {
    static func parse(_ text: String) -> [Host] {
        var out: [Host] = []; var cur: Host?
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            let p = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "=" }).map { String($0).trimmingCharacters(in: .whitespaces) }
            guard p.count == 2 else { continue }
            switch p[0].lowercased() {
            case "host":
                if let c = cur, !c.hostname.isEmpty { out.append(c) }
                cur = p[1].contains("*") ? nil : Host(label: p[1], hostname: p[1])
            case "hostname": cur?.hostname = p[1]
            case "user": cur?.username = p[1]
            case "port": cur?.port = Int(p[1]) ?? 22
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
    enum F: Hashable { case label, host, user, pass }
    @FocusState var focus: F?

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
                    SecureField("Password", text: $password).focused($focus, equals: .pass).submitLabel(.done).onSubmit { focus = nil }
                    Picker("Identity", selection: $host.identityID) { Text("None").tag(UUID?.none); ForEach(v.identities) { Text($0.label).tag(UUID?.some($0.id)) } }
                    Picker("SSH Key", selection: $host.keyID) { Text("None").tag(UUID?.none); ForEach(v.keys) { Text("\($0.label) (\($0.type))").tag(UUID?.some($0.id)) } }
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
                    ForEach(host.env.keys.sorted(), id: \.self) { k in Text("\(k)=\(host.env[k] ?? "")").font(.system(.body, design: .monospaced)) }
                        .onDelete { idx in let ks = host.env.keys.sorted(); idx.forEach { host.env[ks[$0]] = nil } }
                    HStack { TextField("NAME", text: $newEnvKey).textInputAutocapitalization(.characters); TextField("value", text: $newEnvVal)
                        Button("Add") { if !newEnvKey.isEmpty { host.env[newEnvKey] = newEnvVal; newEnvKey = ""; newEnvVal = "" } } }
                }
                Section { Picker("Charset", selection: $host.charset) { ForEach(["utf-8", "iso-8859-1", "windows-1252"], id: \.self) { Text($0) } } }
                Section("Telnet") { Toggle("Use Telnet (coming soon)", isOn: $host.useTelnet).disabled(true) }
            }
            .scrollDismissesKeyboard(.immediately)
            .toolbar { ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("Done") { focus = nil } } }
            .alert("Invalid host", isPresented: Binding(get: { invalid != nil }, set: { if !$0 { invalid = nil } })) { Button("OK") {} } message: { Text(invalid ?? "") }
            .netBG().navigationTitle(v.hosts.contains { $0.id == host.id } ? "Edit Host" : "New Host")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(action: { dismiss() }) { Image(systemName: "xmark") } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(action: save) { Image(systemName: "checkmark") }.disabled(host.hostname.isEmpty)
                }
            }
            .onAppear { tags = host.tags.joined(separator: ", "); password = Secrets.get(host.passwordAccount) ?? "" }
        }
    }
    func save() {
        host.hostname = host.hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        host.username = host.username.trimmingCharacters(in: .whitespacesAndNewlines)
        host.label = host.label.trimmingCharacters(in: .whitespacesAndNewlines)
        let ok = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_:[]%"))
        if host.hostname.isEmpty || host.hostname.unicodeScalars.contains(where: { !ok.contains($0) }) {
            invalid = "\"\(host.hostname)\" is not a valid IP address or hostname."; return
        }
        if !(1...65535).contains(host.port) { invalid = "Port must be between 1 and 65535."; return }
        host.tags = tags.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        Secrets.set(password, for: host.passwordAccount)
        if let i = v.hosts.firstIndex(where: { $0.id == host.id }) { v.hosts[i] = host } else { v.hosts.append(host) }
        dismiss()
    }
}

// MARK: - Keychain

struct KeychainView: View {
    @EnvironmentObject var v: Vault
    @State var sheet: KeySheet?
    @State var installKey: SSHKey?
    enum KeySheet: Identifiable { case generate, paste, identity; var id: Int { hashValue } }
    var body: some View {
        List {
            Section("SSH Keys") {
                ForEach(v.keys) { k in
                    VStack(alignment: .leading) {
                        Label(k.label, systemImage: "key.fill")
                        Text("Key Type: \(k.type)").font(.caption).foregroundStyle(.secondary)
                    }
                    .glassRow()
                    .contextMenu { Button("Add to Server", systemImage: "arrow.up.to.line") { installKey = k }
                                   Button("Copy public key") { UIPasteboard.general.string = k.publicKey } }
                    .swipeActions { Button("Delete", role: .destructive) { Secrets.set(nil, for: k.secretAccount); v.keys.removeAll { $0.id == k.id } }
                                    Button("Add to Server") { installKey = k }.tint(.green) }
                }
            }
            Section("Identities") {
                ForEach(v.identities) { i in
                    Label("\(i.label) · \(i.username)", systemImage: "person.fill")
                        .swipeActions { Button("Delete", role: .destructive) { v.identities.removeAll { $0.id == i.id } } }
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
        .sheet(item: $installKey) { k in InstallKeyView(keyID: k.id) }
        .sheet(item: $sheet) { s in
            switch s {
            case .generate: GenerateKeyView()
            case .paste: PasteKeyView()
            case .identity: IdentityEditor()
            }
        }
    }
}

enum KeyTools {
    static func sshString(_ s: String) -> Data { var d = Data(); d.append(u32(UInt32(s.utf8.count))); d.append(Data(s.utf8)); return d }
    static func sshData(_ b: Data) -> Data { var d = Data(); d.append(u32(UInt32(b.count))); d.append(b); return d }
    static func u32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.bigEndian) { Data($0) } }

    /// Generates an unencrypted OpenSSH ED25519 private key + public key line.
    static func generateEd25519(comment: String) -> (privatePEM: String, publicLine: String) {
        let key = Curve25519.Signing.PrivateKey()
        let pub = key.publicKey.rawRepresentation
        let pubBlob = sshString("ssh-ed25519") + sshData(pub)
        let check = UInt32.random(in: 0...UInt32.max)
        var priv = u32(check) + u32(check) + sshString("ssh-ed25519") + sshData(pub) + sshData(key.rawRepresentation + pub) + sshString(comment)
        var pad: UInt8 = 1
        while priv.count % 8 != 0 { priv.append(pad); pad += 1 }
        var body = Data("openssh-key-v1".utf8); body.append(0)
        body += sshString("none") + sshString("none") + sshString("") + u32(1) + sshData(pubBlob) + sshData(priv)
        let b64 = body.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        let pem = "-----BEGIN OPENSSH PRIVATE KEY-----\n\(b64)\n-----END OPENSSH PRIVATE KEY-----\n"
        return (pem, "ssh-ed25519 \(pubBlob.base64EncodedString()) \(comment)")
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
    @EnvironmentObject var v: Vault
    @Environment(\.dismiss) var dismiss
    @State var label = ""
    @State var pem = ""
    @State var passphrase = ""
    @State var error: String?
    var body: some View {
        NavigationStack {
            Form {
                TextField("Label", text: $label)
                Section("Private key (OpenSSH format)") {
                    TextEditor(text: $pem).font(.system(.caption, design: .monospaced)).frame(minHeight: 160)
                    Button("Paste from clipboard") { pem = UIPasteboard.general.string ?? "" }
                }
                SecureField("Passphrase (optional)", text: $passphrase)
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
        let pp = passphrase.isEmpty ? nil : Data(passphrase.utf8)
        var type = "ED25519"; var pub = ""
        if let k = try? Curve25519.Signing.PrivateKey(sshEd25519: pem, decryptionKey: pp) {
            pub = "ssh-ed25519 " + (KeyTools.sshString("ssh-ed25519") + KeyTools.sshData(k.publicKey.rawRepresentation)).base64EncodedString()
        } else if (try? Insecure.RSA.PrivateKey(sshRsa: pem, decryptionKey: pp)) != nil {
            type = "RSA"
        } else { error = "Unsupported or invalid key (ED25519 and RSA OpenSSH keys are supported)."; return }
        let k = SSHKey(label: label.isEmpty ? type : label, type: type, publicKey: pub)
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
    var body: some View {
        List {
            ForEach(v.snippets) { s in
                VStack(alignment: .leading) { Text(s.name); Text(s.script).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1) }
                    .onTapGesture { editing = s }
                    .swipeActions { Button("Delete", role: .destructive) { v.snippets.removeAll { $0.id == s.id } } }
            }
        }
        .overlay { if v.snippets.isEmpty { ContentUnavailableView("Create snippet", systemImage: "curlybraces", description: Text("Save your most used commands as snippets to reuse them in one click.")) } }
        .netBG().navigationTitle("Snippets")
        .toolbar { Button { editing = Snippet(name: "", script: "") } label: { Image(systemName: "plus") } }
        .sheet(item: $editing) { s in SnippetEditor(snippet: s) }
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
                    TextEditor(text: $snippet.script).font(.system(.body, design: .monospaced)).frame(minHeight: 140)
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
    var body: some View {
        List {
            ForEach(v.forwards) { f in
                HStack {
                    Text(String(f.kind.rawValue.prefix(1))).bold().foregroundStyle(.white).frame(width: 30, height: 30).background(.green, in: .rect(cornerRadius: 7))
                    VStack(alignment: .leading) {
                        Text(f.label.isEmpty ? "\(f.kind.rawValue) Rule" : f.label)
                        Text("\(f.localPort) → \(v.host(f.hostID)?.title ?? "?") \(f.destination):\(f.destinationPort)").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .onTapGesture { editing = f }
                .swipeActions { Button("Delete", role: .destructive) { v.forwards.removeAll { $0.id == f.id } } }
            }
        }
        .overlay { if v.forwards.isEmpty { ContentUnavailableView("Set up Port Forwarding", systemImage: "arrow.right.circle", description: Text("Save port forwarding to access databases, web apps, and other services.")) } }
        .netBG().navigationTitle("Port Forwarding")
        .toolbar { Button { editing = PortForward() } label: { Image(systemName: "plus") } }
        .sheet(item: $editing) { f in ForwardEditor(rule: f) }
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
                     : rule.kind == .remote ? "Remote port forwarding opens a port on the server and forwards it to an address reachable from this iPhone."
                     : "Dynamic port forwarding turns NET SSH into a SOCKS proxy.").font(.footnote).foregroundStyle(.secondary)
                TextField("Label", text: $rule.label)
                Picker("Host", selection: $rule.hostID) { Text("Select a host").tag(UUID?.none); ForEach(v.hosts) { Text($0.title).tag(UUID?.some($0.id)) } }
                TextField("Local port", value: $rule.localPort, format: .number.grouping(.never)).keyboardType(.numberPad)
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
    var body: some View {
        List {
            ForEach(v.knownHosts) { k in
                VStack(alignment: .leading) { Text(k.host); Text("\(k.keyType) · \(k.fingerprint)").font(.caption2.monospaced()).foregroundStyle(.secondary) }
            }
            .onDelete { v.knownHosts.remove(atOffsets: $0) }
        }
        .overlay { if v.knownHosts.isEmpty { ContentUnavailableView("Known hosts will appear here", systemImage: "touchid") } }
        .netBG().navigationTitle("Known Hosts")
        .toolbar { EditButton() }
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
                        }
                        .swipeActions { Button("Close", role: .destructive) { sessions.close(s) } }
                    }
                }
            }
            let recent = v.hosts.filter { $0.lastConnected != nil }.sorted { $0.lastConnected! > $1.lastConnected! }.prefix(5)
            if !recent.isEmpty {
                Section("Recent connections") {
                    ForEach(Array(recent)) { h in
                        Button { sessions.connect(h) } label: { HStack { HostIcon(host: h); VStack(alignment: .leading) { Text(h.title); Text("ssh \(h.username.isEmpty ? "" : h.username + "@")\(h.hostname) -p \(h.port)").font(.caption).foregroundStyle(.secondary) } } }
                    }
                }
            }
        }
        .netBG().navigationTitle("Connections")
        .navigationBarTitleDisplayMode(.inline)
    }
    func go() {
        guard let h = sessions.quickConnect(quick) else { return }
        if let existing = v.hosts.first(where: { $0.hostname == h.hostname && $0.port == h.port }) { sessions.connect(existing) }
        else { v.hosts.append(h); sessions.connect(h) }
        quick = ""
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
    @State var zoomBase: Double?
    @State var ctrlOn = false
    @State var altOn = false

    var bg: SwiftUI.Color { SwiftUI.Color(uiColor: TerminalTheme.named(v.settings.themeName).background) }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                TerminalHost(session: session)
                    .gesture(MagnificationGesture().onChanged { m in
                        guard v.settings.pinchToZoom else { return }
                        if zoomBase == nil { zoomBase = v.settings.fontSize }
                        v.settings.fontSize = min(21, max(4, (zoomBase ?? 13) * m)); session.applyAppearance()
                    }.onEnded { _ in zoomBase = nil })
                if !session.connected && session.pendingHostKey == nil {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(session.log, id: \.self) { Text("• " + $0).font(.caption.monospaced()) }
                    }.foregroundStyle(.white).padding().background(.ultraThinMaterial, in: .rect(cornerRadius: 12)).padding()
                }
            }
            keyBar
        }
        .background(bg.ignoresSafeArea())
        .modifier(TerminalScheme(embedded: embedded))
        .alert("Unknown host", isPresented: Binding(get: { session.pendingHostKey != nil }, set: { _ in })) {
            Button("Cancel", role: .cancel) { session.answerHostKey(false) }
            Button("Trust & Save") { session.answerHostKey(true) }
        } message: {
            Text("The authenticity of \(session.host.hostname) can't be established.\n\(session.pendingHostKey?.type ?? "") fingerprint:\n\(session.pendingHostKey?.fingerprint ?? "")")
        }
        .sheet(isPresented: $showSnippets) { SnippetPicker(session: session).presentationDetents([.medium, .large]) }
        .sheet(isPresented: $showSFTP) { if let c = session.client { SFTPView(client: c) } }
        .onAppear {
            session.applyAppearance()
            session.terminalView.becomeFirstResponder()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { session.applyAppearance() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .terminalViewControlModifierReset)) { _ in ctrlOn = false }
        .onReceive(NotificationCenter.default.publisher(for: .terminalViewMetaModifierReset)) { _ in altOn = false }
        .onReceive(NotificationCenter.default.publisher(for: .netShowSnippets)) { _ in if sessions.active?.id == session.id { showSnippets = true } }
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
                    Button("Run") { send(fill(s), newline: true); pending = nil; dismiss() }
                }
            }
        }
    }
    func fill(_ s: Snippet) -> String { s.variables.reduce(s.script) { $0.replacingOccurrences(of: "{{\($1)}}", with: values[$1] ?? "") } }
    func run(_ s: Snippet, newline: Bool) {
        if !s.variables.isEmpty { pending = s; return }
        send(s.script, newline: newline); dismiss()
    }
    func send(_ text: String, newline: Bool) {
        let targets = allTabs ? sessions.open : [session]
        targets.forEach { $0.send(text: text + (newline ? "\n" : "")) }
    }
}

// MARK: - Profile / Settings

struct ProfileView: View {
    @EnvironmentObject var v: Vault
    @State var exportURL: URL?
    var body: some View {
        List {
            Section {
                NavigationLink { AccountView() } label: { Label("Account & Sync", systemImage: "arrow.triangle.2.circlepath.circle.fill") }
                NavigationLink { SettingsView() } label: { Label("Settings", systemImage: "gearshape.fill") }
                Button { exportURL = backupFile() } label: { Label("Back up vault (file)", systemImage: "arrow.up.arrow.down") }
                if let exportURL { ShareLink(item: exportURL) { Label("Share backup file", systemImage: "square.and.arrow.up") } }
            }
            Section { LabeledContent("Version", value: appVersion); Text("NET SSH stores everything on this device. Passwords and keys are kept in the Keychain. Optional sync is end-to-end encrypted.").font(.footnote).foregroundStyle(.secondary) }
        }
        .netBG().navigationTitle("Profile")
    }
    var appVersion: String {
        let info = Bundle.main.infoDictionary
        return "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
    }
    func backupFile() -> URL? {
        guard let d = v.exportBackup() else { return nil }
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("NETSSH-backup.json")
        try? d.write(to: u); return u
    }
}

struct SettingsView: View {
    @EnvironmentObject var v: Vault
    @State var setPIN = false
    @State var pin = ""
    var body: some View {
        Form {
            Section("Appearance") {
                Picker("Style", selection: Binding(get: { v.settings.uiStyle ?? "iOS 27" }, set: { v.settings.uiStyle = $0 })) {
                    Text("Solid").tag("iOS 27"); Text("Glass").tag("Liquid Glass") }.pickerStyle(.segmented)
                Picker("Mode", selection: Binding(get: { v.settings.appearance ?? "System" }, set: { v.settings.appearance = $0 })) {
                    Text("System").tag("System"); Text("Light").tag("Light"); Text("Dark").tag("Dark") }.pickerStyle(.segmented)
            }
            Section("Terminal") {
                VStack(alignment: .leading) {
                    Text("Font size \(Int(v.settings.fontSize))")
                    Slider(value: $v.settings.fontSize, in: 4...21, step: 1)
                }
                Picker("Theme", selection: $v.settings.themeName) { ForEach(TerminalTheme.all, id: \.name) { Text($0.title).tag($0.name) } }
                Picker("Emulation Type", selection: $v.settings.emulation) { ForEach(["xterm-256color", "xterm", "vt100", "linux"], id: \.self) { Text($0) } }
                Toggle("Use Bright Colors for Bold Text", isOn: $v.settings.boldBright)
                Stepper("Back Buffer \(v.settings.scrollback) lines", value: $v.settings.scrollback, in: 500...20000, step: 500)
                Stepper("Keep Alive \(v.settings.keepAlive) sec", value: $v.settings.keepAlive, in: 0...600, step: 15)
                Picker("Bell", selection: $v.settings.bell) { ForEach(["None", "Vibration", "Sound"], id: \.self) { Text($0) } }
                Toggle("Pinch to Zoom", isOn: $v.settings.pinchToZoom)
                Toggle("Prevent Sleeping", isOn: $v.settings.preventSleep)
            }
            Section("Security & Privacy") {
                Toggle("Use \(Biometry.name)", isOn: $v.settings.useFaceID)
                Toggle("Use PIN Code", isOn: Binding(get: { v.settings.usePIN }, set: { on in if on { setPIN = true } else { v.settings.usePIN = false; Secrets.set(nil, for: "app-pin") } }))
                Picker("Automatically lock", selection: $v.settings.autoLockMinutes) { Text("Immediately").tag(0); Text("After 1 min").tag(1); Text("After 5 min").tag(5); Text("After 15 min").tag(15) }
            }
        }
        .netBG().navigationTitle("Settings")
        .alert("Set PIN", isPresented: $setPIN) {
            SecureField("4–8 digits", text: $pin).keyboardType(.numberPad)
            Button("Save") { if pin.count >= 4 { Secrets.set(pin, for: "app-pin"); v.settings.usePIN = true }; pin = "" }
            Button("Cancel", role: .cancel) { pin = "" }
        }
    }
}

struct LockView: View {
    @Binding var locked: Bool
    @EnvironmentObject var v: Vault
    @State var pin = ""
    @State var attempts = 0
    @State var waitUntil: Date?
    @State var wrong = false
    @State var shake: CGFloat = 0
    var body: some View {
        VStack(spacing: 24) {
            Image(systemName: "lock.fill").font(.system(size: 44))
            Text("NET SSH is locked").font(.title3.bold())
            if v.settings.usePIN {
                SecureField("PIN", text: $pin).keyboardType(.numberPad).multilineTextAlignment(.center).font(.title)
                    .frame(width: 180).padding().background(.thinMaterial, in: .rect(cornerRadius: 12))
                    .onChange(of: pin) { _, p in check(p) }
                    .modifier(Shake(amount: shake))
                if wrong { Text("Wrong PIN. \(5 - attempts) attempts left.").font(.caption).foregroundStyle(.red) }
                if let w = waitUntil, w > Date() { Text("Too many failed attempts. Try again later.").font(.caption).foregroundStyle(.red) }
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
        if p == real { locked = false; wrong = false } else {
            attempts += 1; pin = ""; wrong = true
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            withAnimation(.default) { shake += 1 }
            if attempts >= 5 { waitUntil = Date().addingTimeInterval(60); attempts = 0 }
        }
    }
    func faceID() {
        let ctx = LAContext()
        // Many Macs have no Touch ID, so on Mac the login password is accepted as well.
        let policy: LAPolicy = Platform.isMac ? .deviceOwnerAuthentication : .deviceOwnerAuthenticationWithBiometrics
        ctx.evaluatePolicy(policy, localizedReason: "Unlock NET SSH") { ok, _ in
            if ok { DispatchQueue.main.async { locked = false } }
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
