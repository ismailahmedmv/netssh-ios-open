import Foundation
import Security
import SwiftUI

// MARK: - Models

struct HostGroup: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
}

struct Host: Codable, Identifiable, Hashable {
    var id = UUID()
    var label: String = ""
    var hostname: String = ""
    var port: Int = 22
    var username: String = ""
    var groupID: UUID?
    var tags: [String] = []
    var identityID: UUID?
    var keyID: UUID?
    var startupSnippetID: UUID?
    var jumpHostID: UUID?
    var backspaceCtrlH = false
    var agentForwarding = false
    var useMosh = false
    var useTelnet = false
    var charset = "utf-8"
    var env: [String: String] = [:]
    var lastConnected: Date?
    var askToOpen: Bool?            // ask for Face ID before opening a connected session (Settings › Applies to: Only hosts I mark). Local only, not synced.
    var title: String { label.isEmpty ? hostname : label }
    var passwordAccount: String { "host-pw-\(id.uuidString)" }
}

struct SSHKey: Codable, Identifiable, Hashable {
    var id = UUID()
    var label: String
    var type: String          // ED25519, RSA, ECDSA
    var publicKey: String
    var secretAccount: String { "key-\(id.uuidString)" }
    var passphraseAccount: String { "key-pp-\(id.uuidString)" }
    /// The public key, or the one made from the private key: earlier versions saved imported RSA keys without it.
    var publicLine: String {
        if !publicKey.isEmpty { return publicKey }
        return Secrets.get(secretAccount).flatMap { try? KeyTools.read($0, passphrase: Secrets.get(passphraseAccount)) }?.publicLine ?? ""
    }
}

struct Identity: Codable, Identifiable, Hashable {
    var id = UUID()
    var label: String
    var username: String
    var keyID: UUID?
    var passwordAccount: String { "id-pw-\(id.uuidString)" }
}

struct Snippet: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var script: String
    var package: String = ""
    var variables: [String] {
        guard let r = try? NSRegularExpression(pattern: "\\{\\{([A-Za-z0-9_]+)\\}\\}") else { return [] }
        let ns = script as NSString
        return Array(Set(r.matches(in: script, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range(at: 1)) })).sorted()
    }
}

enum ForwardKind: String, Codable, CaseIterable { case local = "Local", remote = "Remote", dynamic = "Dynamic" }

struct PortForward: Codable, Identifiable, Hashable {
    var id = UUID()
    var label: String = ""
    var kind: ForwardKind = .local
    var hostID: UUID?
    var bindAddress: String = "127.0.0.1"
    var localPort: Int = 8080
    var destination: String = "127.0.0.1"
    var destinationPort: Int = 80
    var enabled: Bool?              // synced; the Windows app can turn a rule off. nil = on, also in older vault.json files
    var isOn: Bool { enabled ?? true }
}

struct KnownHost: Codable, Identifiable, Hashable {
    var id = UUID()
    var host: String       // "host:port"
    var keyType: String
    var fingerprint: String
    var added = Date()
}

struct SessionLog: Codable, Identifiable, Hashable {
    var id = UUID()
    var date = Date()
    var hostTitle: String
    var user: String
    var device: String = UIDevice.current.name
    var duration: TimeInterval = 0
}

struct AppSettings: Codable, Equatable {
    var fontSize: Double = 13
    var themeName: String = "Default"
    var scrollback: Int = 1000
    var keepAlive: Int = 60
    var pinchToZoom = true
    var preventSleep = true
    var useFaceID = false
    var usePIN = false
    var pin: String = ""            // stored hashed in Keychain in production build; kept here only as flag
    var autoLockMinutes = 1
    var emulation = "xterm-256color"
    var boldBright = false
    var bell = "Vibration"
    var uiStyle: String?            // saved value: "iOS 27" (shown as Solid) or "Liquid Glass" (shown as Glass); nil = iOS 27
    var appearance: String?         // "System", "Light", "Dark"; nil = System
    // Session lock (Security & Privacy › Open sessions). Optional so older vault.json files still decode.
    var sessionLock: Bool?                  // ask before opening a connected session
    var sessionLockBiometricOnly: Bool?     // true = Face ID / Touch ID only, no passcode fallback
    var sessionLockMinutes: Int?            // 0 = every time; nil = 1 min
    var sessionLockAllHosts: Bool?          // nil/true = all hosts; false = only hosts with askToOpen
    var sendCrashReports: Bool?             // anonymous crash reports (CrashReporting.swift); nil = on
}

/// "1 host", "3 hosts"
func counted(_ n: Int, _ one: String, _ many: String) -> String { "\(n) \(n == 1 ? one : many)" }

// MARK: - Vault store (JSON in Application Support; secrets in Keychain)

@MainActor
final class Vault: ObservableObject {
    static let shared = Vault()

    @Published var hosts: [Host] = [] { didSet { save(); Tomb.track(oldValue.map(\.id), hosts.map(\.id)); forgetSecrets(oldValue, hosts) { [$0.passwordAccount] } } }
    @Published var groups: [HostGroup] = [] { didSet { save() } }
    @Published var keys: [SSHKey] = [] { didSet { save(); Tomb.track(oldValue.map(\.id), keys.map(\.id)); forgetSecrets(oldValue, keys) { [$0.secretAccount, $0.passphraseAccount] } } }
    @Published var identities: [Identity] = [] { didSet { save(); forgetSecrets(oldValue, identities) { [$0.passwordAccount] } } }
    @Published var snippets: [Snippet] = [] { didSet { save(); Tomb.track(oldValue.map(\.id), snippets.map(\.id)) } }
    @Published var forwards: [PortForward] = [] { didSet { save() } }
    @Published var knownHosts: [KnownHost] = [] { didSet { save() } }
    @Published var logs: [SessionLog] = [] { didSet { save() } }
    @Published var settings = AppSettings() { didSet { save() } }

    private var loading = false
    /// vault.json is there but couldn't be read, so the app started empty. save() then keeps a copy of it first.
    private var unreadable = false
    /// What vault.json and a backup file hold. A field added later must be optional, or older files stop loading.
    struct Snapshot: Codable {
        var hosts: [Host]; var groups: [HostGroup]; var keys: [SSHKey]; var identities: [Identity]
        var snippets: [Snippet]; var forwards: [PortForward]; var knownHosts: [KnownHost]; var logs: [SessionLog]
        var settings: AppSettings

        /// How many items it holds, not counting logs and settings.
        var count: Int { hosts.count + groups.count + keys.count + identities.count + snippets.count + forwards.count + knownHosts.count }
        /// "2 hosts, 1 key, 1 snippet"; empty when it holds no items.
        var summary: String {
            let parts: [(Int, String, String)] = [
                (hosts.count, "host", "hosts"), (groups.count, "group", "groups"), (keys.count, "key", "keys"),
                (identities.count, "identity", "identities"), (snippets.count, "snippet", "snippets"),
                (forwards.count, "port forward", "port forwards"), (knownHosts.count, "known host", "known hosts")]
            return parts.filter { $0.0 > 0 }.map { counted($0.0, $0.1, $0.2) }.joined(separator: ", ")
        }
    }

    private var url: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("vault.json")
    }

    init() {
        loading = true
        if let d = try? Data(contentsOf: url), let s = try? JSONDecoder().decode(Snapshot.self, from: d) {
            hosts = s.hosts; groups = s.groups; keys = s.keys; identities = s.identities
            snippets = s.snippets; forwards = s.forwards; knownHosts = s.knownHosts; logs = s.logs; settings = s.settings
        } else { unreadable = FileManager.default.fileExists(atPath: url.path) }
        loading = false
        // A device backup brings vault.json to a new phone, but the PIN stays in the old phone's Keychain. No PIN
        // would ever match then, so turn it off. Not when the Keychain just can't be read: see Secrets.isMissing.
        if settings.usePIN, Secrets.isMissing("app-pin") { settings.usePIN = false; save() }
        #if targetEnvironment(simulator)
        if hosts.isEmpty, let pem = try? String(contentsOf: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("seed.pem"), encoding: .utf8) {
            let k = SSHKey(label: "demo-ed25519", type: "ED25519", publicKey: "ssh-ed25519 AAAA")
            _ = Secrets.set(pem, for: k.secretAccount)
            keys = [k, SSHKey(label: "work-laptop", type: "RSA", publicKey: "ssh-rsa AAAA"), SSHKey(label: "raspberry-pi", type: "ECDSA", publicKey: "ecdsa-sha2-nistp256 AAAA")]
            var h = Host(); h.label = "Demo Server"; h.hostname = "203.0.113.10"; h.username = "demo"; h.keyID = k.id
            var h2 = Host(); h2.label = "Home Router"; h2.hostname = "192.168.1.1"; h2.username = "admin"
            var h3 = Host(); h3.label = "Raspberry Pi"; h3.hostname = "pi.local"; h3.username = "pi"
            var h4 = Host(); h4.label = "Web Server"; h4.hostname = "web.example.com"; h4.username = "deploy"; h4.port = 2222
            hosts = [h, h2, h3, h4]
            defer { save() }
            snippets = [Snippet(name: "Disk usage", script: "df -h"), Snippet(name: "System update", script: "sudo apt update && sudo apt upgrade -y"), Snippet(name: "Top processes", script: "ps aux --sort=-%cpu | head")]
        }
        #endif
    }

    func save() {
        guard !loading else { return }
        CrashReporting.rememberVaultStrings(self)
        let s = Snapshot(hosts: hosts, groups: groups, keys: keys, identities: identities, snippets: snippets,
                         forwards: forwards, knownHosts: knownHosts, logs: logs, settings: settings)
        if unreadable, let old = try? Data(contentsOf: url) {
            // Without this copy, the first save would replace the user's data with an empty vault for good.
            unreadable = false
            let copy = url.deletingLastPathComponent().appendingPathComponent("vault-unreadable-\(Int(Date().timeIntervalSince1970)).json")
            try? old.write(to: copy, options: [.withoutOverwriting, .completeFileProtection])
        }
        if let d = try? JSONEncoder().encode(s) {
            try? d.write(to: url, options: [.atomic, .completeFileProtection])
        }
    }

    /// Deletes the Keychain entries of items that are gone, so a deleted host or key leaves no password behind.
    private func forgetSecrets<T: Identifiable>(_ old: [T], _ new: [T], accounts: (T) -> [String]) {
        guard !loading else { return }
        let kept = Set(new.map(\.id))
        for item in old where !kept.contains(item.id) {
            for account in accounts(item) { Secrets.set(nil, for: account) }
        }
    }

    func exportBackup() -> Data? {
        let s = Snapshot(hosts: hosts, groups: groups, keys: keys, identities: identities, snippets: snippets,
                         forwards: forwards, knownHosts: knownHosts, logs: [], settings: settings)
        return try? JSONEncoder().encode(s)
    }

    func hosts(in group: UUID) -> [Host] { hosts.filter { $0.groupID == group } }
    /// Deletes a group. Its hosts stay, without a group.
    func deleteGroup(_ id: UUID) {
        groups.removeAll { $0.id == id }
        hosts = withoutLostGroups(hosts)
    }

    /// How many hosts log in with this key, as their own key or through their identity.
    func hostCount(using k: SSHKey) -> Int { hosts.filter { ($0.keyID ?? identity($0.identityID)?.keyID) == k.id }.count }

    // MARK: Restore from a backup (the screen is RestoreView)

    /// Reads a backup file; nil if it isn't one.
    nonisolated static func readBackup(_ d: Data) -> Snapshot? { try? JSONDecoder().decode(Snapshot.self, from: d) }

    /// The items of a backup that aren't on this device, by id, and known hosts by host name.
    func missing(from b: Snapshot) -> Snapshot {
        Self.items(of: b, notIn: Snapshot(hosts: hosts, groups: groups, keys: keys, identities: identities, snippets: snippets,
                                          forwards: forwards, knownHosts: knownHosts, logs: [], settings: settings))
    }

    /// "Add what is missing". Changes nothing that is here already, and no settings. Returns what was added.
    func addMissing(from b: Snapshot) -> Snapshot {
        let added = missing(from: b)
        groups += added.groups
        keys += added.keys
        identities += added.identities
        snippets += added.snippets
        forwards += added.forwards
        knownHosts += added.knownHosts
        hosts += withoutLostGroups(added.hosts)
        Tomb.restore(added)
        SyncCenter.backupRestored()
        return added
    }

    /// "Replace everything": the lists match the backup afterwards; session logs stay. Returns what was put back.
    /// Each list is set once, never emptied first: `forgetSecrets` compares the old list with the new one, so an
    /// item that is in both keeps its password or private key. Settings are separate, see `restoreSettings`.
    func replaceAll(with b: Snapshot) -> Snapshot {
        let added = missing(from: b)
        var all = Self.items(of: b, notIn: nil)
        // "Ask for Face ID to open" is a lock setting, so for a host that is here already this device decides.
        for i in all.hosts.indices {
            if let mine = host(all.hosts[i].id) { all.hosts[i].askToOpen = mine.askToOpen }
        }
        groups = all.groups
        keys = all.keys
        identities = all.identities
        snippets = all.snippets
        forwards = all.forwards
        knownHosts = all.knownHosts
        hosts = withoutLostGroups(all.hosts)
        Tomb.restore(added)
        SyncCenter.backupRestored()
        return all
    }

    /// The part of "Replace everything" that brings back the look and the terminal settings. It names what it takes:
    /// Face ID, PIN, auto-lock and the session lock stay as they are here, so a file can't turn a lock on or off.
    func restoreSettings(from b: Snapshot) {
        var s = settings
        s.fontSize = b.settings.fontSize
        s.themeName = b.settings.themeName
        s.scrollback = b.settings.scrollback
        s.keepAlive = b.settings.keepAlive
        s.pinchToZoom = b.settings.pinchToZoom
        s.preventSleep = b.settings.preventSleep
        s.emulation = b.settings.emulation
        s.boldBright = b.settings.boldBright
        s.bell = b.settings.bell
        s.uiStyle = b.settings.uiStyle
        s.appearance = b.settings.appearance
        settings = s
    }

    /// How many keys have no private key in the Keychain, such as keys that came from a backup.
    var keysWithoutPrivateKey: Int { keys.filter { Secrets.isMissing($0.secretAccount) }.count }

    /// The items of `b` that `old` doesn't have. An item that is in `b` twice counts once.
    private static func items(of b: Snapshot, notIn old: Snapshot?) -> Snapshot {
        func pick<T, K: Hashable>(_ list: KeyPath<Snapshot, [T]>, by key: KeyPath<T, K>) -> [T] {
            var seen = Set((old?[keyPath: list] ?? []).map { $0[keyPath: key] })
            return b[keyPath: list].filter { seen.insert($0[keyPath: key]).inserted }
        }
        return Snapshot(hosts: pick(\.hosts, by: \.id), groups: pick(\.groups, by: \.id), keys: pick(\.keys, by: \.id),
                        identities: pick(\.identities, by: \.id), snippets: pick(\.snippets, by: \.id), forwards: pick(\.forwards, by: \.id),
                        knownHosts: pick(\.knownHosts, by: \.host), logs: [], settings: b.settings)
    }

    /// Hosts whose group doesn't exist become hosts without a group.
    private func withoutLostGroups(_ list: [Host]) -> [Host] {
        var list = list
        for i in list.indices where !groups.contains(where: { $0.id == list[i].groupID }) { list[i].groupID = nil }
        return list
    }

    func host(_ id: UUID?) -> Host? { hosts.first { $0.id == id } }
    func key(_ id: UUID?) -> SSHKey? { keys.first { $0.id == id } }
    func identity(_ id: UUID?) -> Identity? { identities.first { $0.id == id } }
    func snippet(_ id: UUID?) -> Snippet? { snippets.first { $0.id == id } }
    func group(_ id: UUID?) -> HostGroup? { groups.first { $0.id == id } }
}

// MARK: - Keychain

enum Secrets {
    static let service = "com.ismail.netssh"

    @discardableResult
    static func set(_ value: String?, for account: String) -> Bool {
        #if targetEnvironment(simulator)
        UserDefaults.standard.set(value, forKey: "sim-"+account); return true
        #endif
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: account]
        #if targetEnvironment(macCatalyst)
        q[kSecUseDataProtectionKeychain as String] = true   // iOS-style keychain on Mac, not the login keychain
        #endif
        SecItemDelete(q as CFDictionary)
        guard let value, !value.isEmpty else { return true }
        var add = q
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let st = SecItemAdd(add as CFDictionary, nil)
        if st != errSecSuccess { NSLog("NETSSH keychain save failed: %d", st) }
        return st == errSecSuccess
    }

    static func get(_ account: String) -> String? {
        #if targetEnvironment(simulator)
        return UserDefaults.standard.string(forKey: "sim-"+account)
        #endif
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: account,
                                kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        #if targetEnvironment(macCatalyst)
        q[kSecUseDataProtectionKeychain as String] = true
        #endif
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    /// true only if the Keychain says there is no such entry. An entry that can't be read right now (the device
    /// is locked, say) is not missing.
    static func isMissing(_ account: String) -> Bool {
        #if targetEnvironment(simulator)
        return UserDefaults.standard.string(forKey: "sim-"+account) == nil
        #endif
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: account,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        #if targetEnvironment(macCatalyst)
        q[kSecUseDataProtectionKeychain as String] = true
        #endif
        return SecItemCopyMatching(q as CFDictionary, nil) == errSecItemNotFound
    }
}
