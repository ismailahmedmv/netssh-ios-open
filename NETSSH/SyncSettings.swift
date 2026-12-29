import SwiftUI
import Combine
import Security

// Sync v2 on iPhone, iPad and Mac: where the vault lives, the sync key, automatic sync, and the Sync screen.

enum SyncProvider: String, CaseIterable, Identifiable {
    case off, icloud, gdrive
    var id: String { rawValue }
    var title: String { switch self { case .off: "Off"; case .icloud: "iCloud"; case .gdrive: "Google Drive" } }
    var detail: String {
        switch self {
        case .off: "Everything stays on this device."
        case .icloud: "iPhone, iPad and Mac with your Apple ID."
        case .gdrive: "Every device, including Android and Windows."
        }
    }
    var icon: String { switch self { case .off: "iphone"; case .icloud: "icloud.fill"; case .gdrive: "externaldrive.fill.badge.icloud" } }
}

/// The vault key on this device. With "Share with my Apple devices" on, it's a synchronizable Keychain item,
/// so iCloud Keychain hands it to the user's other Apple devices and they don't ask for the password.
enum SyncKeyStore {
    static let service = "com.picad.netssh.sync"
    private static func account(_ p: SyncProvider) -> String { "sync-key-v2-\(p.rawValue)" }

    static func get(_ p: SyncProvider) -> Data? {
        #if targetEnvironment(simulator)
        return UserDefaults.standard.string(forKey: "sim-" + account(p)).flatMap { Data(base64Encoded: $0) }
        #else
        var q = base(p); q[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny
        q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        return SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess ? out as? Data : nil
        #endif
    }

    static func set(_ key: Data?, _ p: SyncProvider, shared: Bool) {
        #if targetEnvironment(simulator)
        UserDefaults.standard.set(key?.base64EncodedString(), forKey: "sim-" + account(p))
        #else
        var del = base(p); del[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny
        SecItemDelete(del as CFDictionary)
        guard let key else { return }
        var add = base(p)
        add[kSecValueData as String] = key
        add[kSecAttrSynchronizable as String] = shared
        add[kSecAttrAccessible as String] = shared ? kSecAttrAccessibleAfterFirstUnlock : kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let st = SecItemAdd(add as CFDictionary, nil)
        if st != errSecSuccess { NSLog("NETSSH sync key save failed: %d", st) }
        #endif
    }

    private static func base(_ p: SyncProvider) -> [String: Any] {
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account(p)]
        #if targetEnvironment(macCatalyst)
        q[kSecUseDataProtectionKeychain as String] = true
        #endif
        return q
    }
}

@MainActor final class SyncCenter: ObservableObject {
    static let shared = SyncCenter()

    enum PasswordNeed { case none, create, enter }

    @Published var provider: SyncProvider { didSet { UserDefaults.standard.set(provider.rawValue, forKey: "sync-provider"); changedProvider() } }
    @Published var auto: Bool { didSet { UserDefaults.standard.set(auto, forKey: "sync-auto") } }
    @Published var shareKey: Bool { didSet { UserDefaults.standard.set(shareKey, forKey: "sync-share-key"); rekey() } }
    @Published var busy = false
    @Published var status = ""
    @Published var needs: PasswordNeed = .none
    @Published var lastSync: Date?
    @Published var googleConnected = GoogleAuth.shared.connected
    /// (deletions, total) when a sync stopped to ask before deleting most of the vault. Automatic sync waits meanwhile.
    @Published var confirmDelete: (deletions: Int, total: Int)?

    private var engines: [SyncProvider: SyncEngine] = [:]
    private var debounce: Task<Void, Never>?
    private var timer: Timer?
    private var applying = false
    private var watch: AnyCancellable?

    private init() {
        let d = UserDefaults.standard
        provider = SyncProvider(rawValue: d.string(forKey: "sync-provider") ?? "") ?? .off
        auto = d.object(forKey: "sync-auto") as? Bool ?? true
        shareKey = d.object(forKey: "sync-share-key") as? Bool ?? true
        lastSync = d.object(forKey: "sync-last-\(provider.rawValue)") as? Date
        checkForLoss()
        // Any change to the vault schedules a sync a few seconds later (not the changes sync itself makes).
        watch = Vault.shared.objectWillChange.sink { [weak self] _ in
            Task { @MainActor in guard let self, !self.applying, !self.busy else { return }; self.kick(after: 3) }
        }
    }

    var key: Data? { provider == .off ? nil : SyncKeyStore.get(provider) }
    var ready: Bool { provider != .off && (provider != .gdrive || googleConnected) }

    private func engine() -> SyncEngine? {
        guard provider != .off else { return nil }
        if let e = engines[provider] { return e }
        let store: SyncStore = provider == .icloud ? CloudKitStore() : GoogleDriveStore()
        let e = SyncEngine(store: store, device: SyncV2.deviceID, deviceName: UIDevice.current.name, platform: SyncV2.platform,
                           adapter: GuardedAdapter(center: self), ledgerURL: ledgerURL(provider))
        engines[provider] = e; return e
    }

    private func ledgerURL(_ p: SyncProvider) -> URL {
        SyncV2.ledgerURL.deletingLastPathComponent().appendingPathComponent("sync-ledger-\(p.rawValue).nsv")
    }

    private func changedProvider() {
        status = ""; needs = .none; confirmDelete = nil
        lastSync = UserDefaults.standard.object(forKey: "sync-last-\(provider.rawValue)") as? Date
        if ready { syncNow() }
    }

    private func rekey() { if provider != .off, let k = key { SyncKeyStore.set(k, provider, shared: shareKey) } }

    // MARK: Actions

    func connectGoogle() {
        Task {
            do { try await GoogleAuth.shared.connect(); googleConnected = true; status = "Google Drive connected."; syncNow() }
            catch { status = error.localizedDescription }
        }
    }

    func disconnectGoogle() {
        GoogleAuth.shared.disconnect(); googleConnected = false; engines[.gdrive] = nil; confirmDelete = nil
        if provider == .gdrive { status = "Google Drive disconnected. Your data stays on this device." }
    }

    /// Creates the vault (first device) or checks the password against it, then syncs.
    func submitPassword(_ password: String) {
        guard let e = engine() else { return }
        busy = true; status = ""
        Task {
            defer { busy = false }
            do {
                guard let k = try await e.unlock(password) else { status = "That's not the sync password for this vault."; return }
                SyncKeyStore.set(k, provider, shared: shareKey); needs = .none
                await runSync()
            } catch { status = error.localizedDescription }
        }
    }

    func forgetKey() {
        guard provider != .off else { return }
        SyncKeyStore.set(nil, provider, shared: shareKey); needs = .enter; confirmDelete = nil
        status = "Sync password removed from this device."
    }

    func syncNow() {
        guard ready, !busy else { return }
        busy = true
        Task { defer { busy = false }; await runSync() }
    }

    /// The user agreed to the deletions.
    func confirmDeletes() {
        confirmDelete = nil
        guard ready, !busy else { return }
        busy = true
        Task { defer { busy = false }; await runSync(allowMassDelete: true) }
    }

    /// The user wants to keep the items: put them back on this device from the ledger, then sync.
    func keepVault() {
        confirmDelete = nil
        UserDefaults.standard.set(true, forKey: Self.recoverVault)
        syncNow()
    }
    private var restoredCount = 0

    private func runSync(allowMassDelete: Bool = false) async {
        guard let e = engine() else { return }
        await RemoteSwitches.refreshIfOld()
        if let off = RemoteSwitches.offMessage(.sync) { status = off; return }
        // Locked device: vault.json and Keychain secrets can't be read, and missing ones would sync as deletions.
        guard UIApplication.shared.isProtectedDataAvailable else { return }
        do {
            let k = key
            restoredCount = 0
            let restores = Self.restores
            if let k { checkForLoss(); try restore(e, key: k) }           // before the merge, or lost data counts as deleted
            let r = try await e.sync(key: k, allowMassDelete: allowMassDelete)
            recovered(restoresAtStart: restores); confirmDelete = nil
            lastSync = Date(); UserDefaults.standard.set(lastSync, forKey: "sync-last-\(provider.rawValue)")
            needs = .none
            status = restoredCount > 0 ? "\(restoredCount) item\(restoredCount == 1 ? "" : "s") put back on this device. Nothing was deleted anywhere."
                   : r.unreadable.isEmpty ? "Up to date: \(r.total) items on \(r.devices) device\(r.devices == 1 ? "" : "s")."
                                          : "Synced, but \(r.unreadable.count) device file(s) couldn't be opened. Is that device using an old sync password?"
        } catch let f as SyncEngine.Failure {
            switch f {
            case .needsPassword(let first): needs = first ? .create : .enter; status = ""
            case .needsConfirm(let n, let total):
                confirmDelete = (n, total)
                status = "Sync paused: it would delete \(n) of your \(total) items on all your devices."
            }
        } catch {
            status = error.localizedDescription
        }
    }

    // MARK: Recovery after a lost vault

    private static let recoverVault = "sync-recover-vault", recoverSecrets = "sync-recover-secrets", secretsMarker = "sync-secrets-marker"

    /// If this device has synced before (it has a ledger) but its vault or Keychain secrets are gone, the next merge would
    /// take every missing item for a deletion and delete it on all devices. The flags stay set, across restarts, until a
    /// sync after the restore succeeds. Runs at start (before anything can overwrite vault.json) and before each sync.
    private func checkForLoss() {
        guard provider != .off, FileManager.default.fileExists(atPath: ledgerURL(provider).path) else { return }
        let d = UserDefaults.standard, v = Vault.shared
        let empty = v.hosts.isEmpty && v.keys.isEmpty && v.identities.isEmpty && v.snippets.isEmpty && v.forwards.isEmpty && v.knownHosts.isEmpty && v.groups.isEmpty
        if empty {
            // Missing, can't be read (locked device or damaged), or lists items although the app loaded none.
            let url = SyncV2.ledgerURL.deletingLastPathComponent().appendingPathComponent("vault.json")
            let lost: Bool
            if let data = try? Data(contentsOf: url) {
                let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                lost = o == nil || ["hosts", "keys", "identities", "snippets", "forwards", "knownHosts"].contains { ((o?[$0] as? [Any])?.isEmpty) == false }
            } else { lost = true }
            if lost { d.set(true, forKey: Self.recoverVault) }
        }
        // The marker is a this-device-only Keychain item: it's missing after a restore to a new device or a Keychain reset.
        if UIApplication.shared.isProtectedDataAvailable, Secrets.get(Self.secretsMarker) == nil { d.set(true, forKey: Self.recoverSecrets) }
    }

    /// Call after a backup file was restored. It holds no passwords or private keys, so an item that was deleted here and
    /// comes back from the file has none. The next sync would take that for a removed password and remove it on every
    /// device, so first it puts back the ones it still knows.
    static func backupRestored() { UserDefaults.standard.set(true, forKey: recoverSecrets); restores += 1 }
    private static var restores = 0

    /// Puts back from the ledger what this device lost: missing items, and missing passwords and private keys.
    private func restore(_ e: SyncEngine, key: Data) throws {
        let d = UserDefaults.standard
        guard d.bool(forKey: Self.recoverVault) || d.bool(forKey: Self.recoverSecrets) else { return }
        let ledger = e.ledger(key: key); guard !ledger.isEmpty else { return }
        let a = GuardedAdapter(center: self)
        if d.bool(forKey: Self.recoverVault) {
            let lost = SyncMerge.lost(ledger: ledger, present: try a.snapshot().present, understands: { a.understands($0) })
            a.apply(lost)
            restoredCount = lost.filter { $0.kind != "settings" }.count
        }
        guard d.bool(forKey: Self.recoverSecrets) else { return }
        let v = Vault.shared
        func fix(_ account: String, _ value: JV?) { if let s = value?.asString, !s.isEmpty, Secrets.get(account) == nil { Secrets.set(s, for: account) } }
        for r in ledger where !r.deleted {
            guard let data = r.data, let id = UUID(uuidString: r.id) else { continue }
            switch r.kind {
            case "host": if let h = v.host(id) { fix(h.passwordAccount, data["password"]) }
            case "key": if let k = v.key(id) { fix(k.secretAccount, data["privateKey"]); fix(k.passphraseAccount, data["passphrase"]) }
            case "identity": if let i = v.identity(id) { fix(i.passwordAccount, data["password"]) }
            default: break
            }
        }
    }

    private func recovered(restoresAtStart: Int) {
        let d = UserDefaults.standard
        d.removeObject(forKey: Self.recoverVault)
        // A backup restored while this sync was running still needs the next one to put its passwords back.
        if Self.restores == restoresAtStart { d.removeObject(forKey: Self.recoverSecrets) }
        if Secrets.get(Self.secretsMarker) == nil { Secrets.set("1", for: Self.secretsMarker) }
    }

    // MARK: Automatic sync

    /// Called when the app comes to the front, after edits, and every 5 minutes while open.
    func kick(after seconds: Double = 0) {
        guard auto, ready, key != nil, confirmDelete == nil else { return }
        debounce?.cancel()
        debounce = Task { [weak self] in
            if seconds > 0 { try? await Task.sleep(for: .seconds(seconds)) }
            guard !Task.isCancelled else { return }
            self?.syncNow()
        }
    }

    func appBecameActive() {
        kick()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { _ in Task { @MainActor in SyncCenter.shared.kick() } }
    }
    func appWentAway() { timer?.invalidate(); timer = nil }

    /// Wraps the vault mapping so changes made by sync don't schedule another sync.
    private struct GuardedAdapter: VaultAdapter {
        let center: SyncCenter
        func understands(_ r: Rec) -> Bool { AppleVaultAdapter.shared.understands(r) }
        func snapshot() throws -> (local: [String: [String: JV]], present: Set<String>) { try AppleVaultAdapter.shared.snapshot() }
        func apply(_ records: [Rec]) {
            center.applying = true
            AppleVaultAdapter.shared.apply(records)
            DispatchQueue.main.async { center.applying = false }
        }
    }
}

// MARK: - "This sync would delete most of your vault"

/// Shown over the whole app while a sync is paused for this question.
struct SyncDeleteQuestion: ViewModifier {
    @ObservedObject var c = SyncCenter.shared
    /// The question waits for the unlock, like the sign-in link question: it could delete everything.
    @ObservedObject var appLock = AppLock.shared
    func body(content: Content) -> some View {
        content.alert(c.confirmDelete.map { "This sync would delete \($0.deletions) of your \($0.total) items" } ?? "",
                      isPresented: Binding(get: { c.confirmDelete != nil && !appLock.locked }, set: { _ in })) {
            Button("Keep my vault", role: .cancel) { c.keepVault() }
            Button("Delete them everywhere", role: .destructive) { c.confirmDeletes() }
        } message: {
            Text("They would be deleted on all your devices. This usually means this device lost its data, not that you deleted them.")
        }
    }
}
extension View { func syncDeleteQuestion() -> some View { modifier(SyncDeleteQuestion()) } }

// MARK: - Sync screen

struct SyncSettingsView: View {
    @ObservedObject var c = SyncCenter.shared
    @ObservedObject var old = Account.shared
    @State var showPassword = false
    @State var p1 = ""
    @State var p2 = ""
    @State var confirmForget = false

    var body: some View {
        List {
            Section {
                VStack(spacing: 8) {
                    Image(systemName: "arrow.triangle.2.circlepath.icloud.fill").font(.system(size: 44)).foregroundStyle(.tint)
                    Text("Sync").font(.title2.bold())
                    Text("Keep hosts, keys, snippets, port forwards and settings the same on all your devices. Your vault is encrypted on this device before it's stored in your own iCloud or Google Drive.")
                        .font(.callout).multilineTextAlignment(.center).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity).padding(.vertical, 6)
            }.listRowBackground(SwiftUI.Color.clear)

            Section("Sync with") {
                ForEach(SyncProvider.allCases) { p in
                    Button { c.provider = p } label: {
                        HStack(spacing: 12) {
                            Image(systemName: p.icon).frame(width: 28).foregroundStyle(.tint)
                            VStack(alignment: .leading) { Text(p.title).foregroundStyle(.primary); Text(p.detail).font(.caption).foregroundStyle(SwiftUI.Color.secondary) }
                            Spacer()
                            if c.provider == p { Image(systemName: "checkmark").foregroundStyle(.tint).fontWeight(.semibold) }
                        }
                    }
                }
            }.glassRow()

            if c.provider == .gdrive {
                Section(footer: Text("NET SSH only gets a hidden folder of its own in your Drive. It can't see your other files.")) {
                    if c.googleConnected {
                        Label("Google Drive connected", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        Button("Disconnect Google Drive", role: .destructive) { c.disconnectGoogle() }
                    } else {
                        Button { c.connectGoogle() } label: { Label("Connect Google Drive", systemImage: "link") }
                    }
                }.glassRow()
            }

            if c.ready {
                Section(footer: Text(c.needs == .create
                    ? "This is the first device. The sync password encrypts your vault. You'll enter it once on each new device. It can't be recovered."
                    : "Use the same sync password on all your devices. It never leaves your devices.")) {
                    if c.needs != .none {
                        Button { p1 = ""; p2 = ""; showPassword = true } label: {
                            Label(c.needs == .create ? "Create Sync Password" : "Enter Sync Password", systemImage: "key.fill")
                        }
                    } else {
                        Button { c.syncNow() } label: { Label("Sync Now", systemImage: "arrow.triangle.2.circlepath") }
                        Toggle("Sync automatically", isOn: $c.auto)
                    }
                    LabeledContent("Last synced", value: c.lastSync.map { $0.formatted(.relative(presentation: .named)) } ?? "Never")
                }.disabled(c.busy).glassRow()

                if c.needs == .none {
                    Section(footer: Text("Keeps the sync key in iCloud Keychain, so your other iPhone, iPad and Mac start syncing without asking for the password. Anyone who gets into your Apple ID and a device passcode could then open your vault.")) {
                        Toggle("Share key with my Apple devices", isOn: $c.shareKey)
                        Button("Forget Sync Password on This Device", role: .destructive) { confirmForget = true }
                    }.glassRow()
                }
            }

            if c.busy { HStack { Spacer(); ProgressView(); Spacer() }.listRowBackground(SwiftUI.Color.clear) }
            if !c.status.isEmpty { Text(c.status).font(.callout).foregroundStyle(.secondary).listRowBackground(SwiftUI.Color.clear) }

            if old.session != nil {
                Section(footer: Text("Sync no longer uses a NET SSH account. You can sign out; your data stays on this device.")) {
                    NavigationLink { AccountView() } label: { Label("Old NET SSH account", systemImage: "person.crop.circle.badge.clock") }
                }.glassRow()
            }
        }
        .netBG().navigationTitle("Sync").navigationBarTitleDisplayMode(.inline)
        .alert(c.needs == .create ? "Create Sync Password" : "Enter Sync Password", isPresented: $showPassword) {
            SecureField("Sync password", text: $p1)
            if c.needs == .create { SecureField("Repeat password", text: $p2) }
            Button(c.needs == .create ? "Create" : "Unlock") {
                if c.needs == .create && (p1.count < 8 || p1 != p2) { c.status = "Passwords must match and be at least 8 characters." }
                else { c.submitPassword(p1) }
                p1 = ""; p2 = ""
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(c.needs == .create ? "At least 8 characters. Write it down: it can't be recovered." : "The sync password you set on your other device.")
        }
        .confirmationDialog("Forget the sync password on this device?", isPresented: $confirmForget, titleVisibility: .visible) {
            Button("Forget Password", role: .destructive) { c.forgetKey() }
        } message: { Text("Sync stops on this device until you enter it again. Nothing is deleted.") }
    }
}
