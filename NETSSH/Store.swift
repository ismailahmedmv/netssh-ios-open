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
        let r = try! NSRegularExpression(pattern: "\\{\\{([A-Za-z0-9_]+)\\}\\}")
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
}

// MARK: - Vault store (JSON in Application Support; secrets in Keychain)

@MainActor
final class Vault: ObservableObject {
    static let shared = Vault()

    @Published var hosts: [Host] = [] { didSet { save(); Tomb.track(oldValue.map(\.id), hosts.map(\.id)) } }
    @Published var groups: [HostGroup] = [] { didSet { save() } }
    @Published var keys: [SSHKey] = [] { didSet { save(); Tomb.track(oldValue.map(\.id), keys.map(\.id)) } }
    @Published var identities: [Identity] = [] { didSet { save() } }
    @Published var snippets: [Snippet] = [] { didSet { save(); Tomb.track(oldValue.map(\.id), snippets.map(\.id)) } }
    @Published var forwards: [PortForward] = [] { didSet { save() } }
    @Published var knownHosts: [KnownHost] = [] { didSet { save() } }
    @Published var logs: [SessionLog] = [] { didSet { save() } }
    @Published var settings = AppSettings() { didSet { save() } }

    private var loading = false
    private struct Snapshot: Codable {
        var hosts: [Host]; var groups: [HostGroup]; var keys: [SSHKey]; var identities: [Identity]
        var snippets: [Snippet]; var forwards: [PortForward]; var knownHosts: [KnownHost]; var logs: [SessionLog]
        var settings: AppSettings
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
        }
        loading = false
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
        let s = Snapshot(hosts: hosts, groups: groups, keys: keys, identities: identities, snippets: snippets,
                         forwards: forwards, knownHosts: knownHosts, logs: logs, settings: settings)
        if let d = try? JSONEncoder().encode(s) {
            try? d.write(to: url, options: [.atomic, .completeFileProtection])
        }
    }

    func exportBackup() -> Data? {
        let s = Snapshot(hosts: hosts, groups: groups, keys: keys, identities: identities, snippets: snippets,
                         forwards: forwards, knownHosts: knownHosts, logs: [], settings: settings)
        return try? JSONEncoder().encode(s)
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
}
