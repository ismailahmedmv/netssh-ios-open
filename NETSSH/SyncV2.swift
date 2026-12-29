import Foundation
import UIKit
import Security
import CryptoKit
import CommonCrypto

// NET SSH sync v2: format, crypto, merge and the iOS/iPadOS/macOS vault mapping.
// Contract: docs/sync-v2-format.md. Android has the same code in SyncV2.kt; both are checked against testdata/sync-v2.
// Storage (iCloud / Google Drive) plugs in through SyncStore; the Settings UI is wired up separately.

// MARK: - JSON value (keeps unknown keys and prints sorted-key JSON)

enum JV: Codable, Equatable {
    case null, bool(Bool), int(Int64), double(Double), string(String), array([JV]), object([String: JV])

    init(from d: Decoder) throws {
        let c = try d.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let i = try? c.decode(Int64.self) { self = .int(i) }
        else if let x = try? c.decode(Double.self) { self = .double(x) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JV].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JV].self)) }
    }
    func encode(to e: Encoder) throws {
        var c = e.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .int(let i): try c.encode(i)
        case .double(let x): try c.encode(x)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }
    static func num(_ x: Double) -> JV { x.rounded() == x && abs(x) < 9e15 ? .int(Int64(x)) : .double(x) }
    static func str(_ s: String?) -> JV { s.map { .string($0) } ?? .null }
    static func id(_ u: UUID?) -> JV { u.map { .string($0.uuidString.lowercased()) } ?? .null }

    var asString: String? { if case .string(let s) = self { return s }; return nil }
    var asInt: Int? { switch self { case .int(let i): return Int(i); case .double(let x): return Int(x); default: return nil } }
    var asDouble: Double? { switch self { case .int(let i): return Double(i); case .double(let x): return x; default: return nil } }
    var asBool: Bool? { if case .bool(let b) = self { return b }; return nil }
    var asUUID: UUID? { asString.flatMap(UUID.init(uuidString:)) }
    var asObject: [String: JV]? { if case .object(let o) = self { return o }; return nil }

    /// Sorted-key JSON, used to tell whether an item changed since the last sync.
    var canon: String {
        switch self {
        case .null: return "null"
        case .bool(let b): return b ? "true" : "false"
        case .int(let i): return String(i)
        case .double(let x): return String(x)
        case .string(let s): return JV.quote(s)
        case .array(let a): return "[" + a.map(\.canon).joined(separator: ",") + "]"
        case .object(let o): return "{" + o.keys.sorted().map { JV.quote($0) + ":" + o[$0]!.canon }.joined(separator: ",") + "}"
        }
    }
    private static func quote(_ s: String) -> String {
        var out = "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case _ where u.value < 0x20: out += String(format: "\\u%04x", u.value)
            default: out.unicodeScalars.append(u)
            }
        }
        return out + "\""
    }
}

// MARK: - Crypto

enum SyncCrypto {
    static let iter = 210_000, check = "netssh-vault-check", header = "vault.json"

    /// What a header may ask for (docs/sync-v2-format.md). It comes from the user's cloud storage, so it can't be trusted to ask for enough.
    static let iterRange = iter...5_000_000, minSalt = 16

    /// nil when the settings are out of range or the system couldn't make the key. A key is never made up.
    static func derive(_ password: String, salt: Data, iter: Int = iter) -> Data? {
        guard iterRange.contains(iter), salt.count >= minSalt else { return nil }
        var out = [UInt8](repeating: 0, count: 32); let s = [UInt8](salt)
        let status = CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), password, password.utf8.count, s, s.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(iter), &out, 32)
        return Int(status) == Int(kCCSuccess) ? Data(out) : nil
    }
    static func seal(_ key: Data, _ plain: Data, aad: String) throws -> String {
        let box = try AES.GCM.seal(plain, using: SymmetricKey(data: key), authenticating: Data(aad.utf8))
        return "v2." + Data(box.nonce).base64EncodedString() + "." + (box.ciphertext + box.tag).base64EncodedString()
    }
    /// nil if the text isn't v2, or the key or file name is wrong.
    static func unseal(_ key: Data, _ sealed: String, aad: String) -> Data? {
        let p = sealed.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".", omittingEmptySubsequences: false)
        guard p.count == 3, p[0] == "v2", let iv = Data(base64Encoded: String(p[1])), let ct = Data(base64Encoded: String(p[2])), ct.count >= 16,
              let nonce = try? AES.GCM.Nonce(data: iv),
              let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: ct.dropLast(16), tag: ct.suffix(16)) else { return nil }
        return try? AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: Data(aad.utf8))
    }

    struct Header: Codable { var v = 2; var kdf = "pbkdf2-sha256"; var iter = SyncCrypto.iter; var salt: String; var check: String }
    struct NoKey: LocalizedError { var errorDescription: String? { "The sync key could not be made. Try again." } }

    static func newHeader(_ password: String) throws -> (text: String, key: Data) {
        var salt = Data(count: 16)
        guard salt.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }) == errSecSuccess, let key = derive(password, salt: salt) else { throw NoKey() }
        let h = Header(salt: salt.base64EncodedString(), check: try seal(key, Data(check.utf8), aad: header))
        let enc = JSONEncoder(); enc.outputFormatting = .sortedKeys
        return (String(decoding: try enc.encode(h), as: UTF8.self), key)
    }
    /// The vault key if the password is right for this header.
    static func open(_ headerText: String, password: String) -> Data? {
        guard let h = try? JSONDecoder().decode(Header.self, from: Data(headerText.utf8)), h.v == 2, h.kdf == "pbkdf2-sha256",
              let salt = Data(base64Encoded: h.salt), let key = derive(password, salt: salt, iter: h.iter) else { return nil }
        return checks(headerText, key) ? key : nil
    }
    static func checks(_ headerText: String, _ key: Data) -> Bool {
        guard let h = try? JSONDecoder().decode(Header.self, from: Data(headerText.utf8)), let p = unseal(key, h.check, aad: header) else { return false }
        return String(decoding: p, as: UTF8.self) == check
    }
    /// Same as Android's UUID.nameUUIDFromBytes("group:<name>"): UUID v3 (MD5).
    static func groupID(_ name: String) -> UUID {
        var b = Array(Insecure.MD5.hash(data: Data("group:\(name)".utf8)))
        b[6] = (b[6] & 0x0F) | 0x30; b[8] = (b[8] & 0x3F) | 0x80
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }
}

// MARK: - Records and merge

struct Rec: Codable, Equatable {
    var kind, id: String
    var updatedAt: Int64
    var by: String
    var deleted: Bool
    var data: [String: JV]?
    var key: String { kind + "/" + id }

    func beats(_ o: Rec) -> Bool {
        if updatedAt != o.updatedAt { return updatedAt > o.updatedAt }
        if deleted != o.deleted { return deleted }
        return by > o.by
    }
    func sameVersion(_ o: Rec) -> Bool { updatedAt == o.updatedAt && by == o.by && deleted == o.deleted }

    init(kind: String, id: String, updatedAt: Int64, by: String, deleted: Bool, data: [String: JV]? = nil) {
        self.kind = kind; self.id = id.lowercased(); self.updatedAt = updatedAt; self.by = by; self.deleted = deleted; self.data = deleted ? nil : data
    }
    enum CodingKeys: String, CodingKey { case kind, id, updatedAt, by, deleted, data }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        self.init(kind: try c.decode(String.self, forKey: .kind), id: try c.decode(String.self, forKey: .id), updatedAt: try c.decode(Int64.self, forKey: .updatedAt),
                  by: try c.decodeIfPresent(String.self, forKey: .by) ?? "", deleted: try c.decodeIfPresent(Bool.self, forKey: .deleted) ?? false,
                  data: try c.decodeIfPresent([String: JV].self, forKey: .data))
    }
    func encode(to e: Encoder) throws {
        var c = e.container(keyedBy: CodingKeys.self)
        try c.encode(kind, forKey: .kind); try c.encode(id, forKey: .id); try c.encode(updatedAt, forKey: .updatedAt); try c.encode(by, forKey: .by)
        try c.encode(deleted, forKey: .deleted); if !deleted { try c.encode(data ?? [:], forKey: .data) }
    }
}

enum SyncMerge {
    static let tombTTL: Int64 = 180 * 86_400_000

    /// See docs/sync-v2-format.md, "Merge". `local`: key ("kind/id") -> data the app has now. `present`: every key the app has,
    /// including ones it can't sync. `understands`: records the app can show; others are kept unchanged and passed on.
    static func merge(device: String, now: Int64, understands: (Rec) -> Bool, local: [String: [String: JV]], present: Set<String>,
                      ledger: [Rec], remotes: [Rec]) -> (winners: [Rec], apply: [Rec]) {
        let led = Dictionary(ledger.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        let remoteKeys = Set(remotes.map(\.key))
        var mine: [String: Rec] = [:]
        for (key, data) in local {
            let parts = key.split(separator: "/", maxSplits: 1).map(String.init); guard parts.count == 2 else { continue }
            let l = led[key]
            var merged = (l.flatMap { $0.deleted ? nil : $0.data }) ?? [:]
            for (k, v) in data { merged[k] = v }
            if let l, !l.deleted, JV.object(l.data ?? [:]).canon == JV.object(merged).canon { var r = l; r.data = merged; mine[key] = r }
            else if l == nil, remoteKeys.contains(key) { mine[key] = Rec(kind: parts[0], id: parts[1], updatedAt: 0, by: device, deleted: false, data: merged) }
            else { mine[key] = Rec(kind: parts[0], id: parts[1], updatedAt: now, by: device, deleted: false, data: merged) }
        }
        for (key, l) in led where mine[key] == nil {
            mine[key] = (l.deleted || !understands(l) || present.contains(key)) ? l : Rec(kind: l.kind, id: l.id, updatedAt: now, by: device, deleted: true)
        }
        var win = mine
        for r in remotes { if let w = win[r.key], !r.beats(w) { continue }; win[r.key] = r }
        let apply = win.values.filter { w in
            if let m = mine[w.key], w.sameVersion(m) { return false }
            return !(w.deleted && !present.contains(w.key))
        }.sorted { $0.key < $1.key }
        let winners = win.values.filter { !($0.deleted && now - $0.updatedAt > tombTTL) }.sorted { $0.key < $1.key }
        return (winners, apply)
    }

    /// After this device lost its vault (file missing or unreadable), the merge would take every item in the ledger that
    /// the app no longer has for a deletion, and delete it on every device. These are the live ledger records to put back
    /// first: the ones the app can show but doesn't have, plus settings (always there, but reset to defaults). Same as Android.
    static func lost(ledger: [Rec], present: Set<String>, understands: (Rec) -> Bool) -> [Rec] {
        ledger.filter { !$0.deleted && $0.data != nil && understands($0) && (!present.contains($0.key) || $0.kind == "settings") }
    }
}

// MARK: - Storage, ledger, engine

/// Where the vault files live: iCloud (CloudKit) or Google Drive's app folder.
protocol SyncStore {
    func list() async throws -> [String]
    func read(_ name: String) async throws -> String?
    func write(_ name: String, _ text: String) async throws
    func delete(_ name: String) async throws
}

/// The app's side of sync: its data as records, and applying winning records back.
@MainActor protocol VaultAdapter {
    func understands(_ r: Rec) -> Bool
    /// Throws when the data can't be read completely right now. The sync then stops before it changes anything.
    func snapshot() throws -> (local: [String: [String: JV]], present: Set<String>)
    /// Create/update live records the app understands; delete the local item for a tombstone or a record it can't show.
    func apply(_ records: [Rec])
}

struct DeviceFile: Codable { var v = 2; var device, name, platform: String; var writtenAt: Int64; var records: [Rec] }

final class SyncEngine {
    struct Report { var applied, total, devices: Int; var unreadable: [String] }
    enum Failure: LocalizedError {
        case needsPassword(firstDevice: Bool)
        /// This sync would delete `deletions` of the `total` items this device last synced. Nothing was changed: ask the user,
        /// then call sync again with allowMassDelete.
        case needsConfirm(deletions: Int, total: Int)
        var errorDescription: String? {
            switch self {
            case .needsPassword(let first): return first ? "Create a sync password." : "Enter your sync password."
            case .needsConfirm(let n, let total): return "This sync would delete \(n) of your \(total) items."
            }
        }
    }
    /// Ask first when one sync turns more than half of the live items, and at least 5, into deletions made here. Same as Android.
    static func isMassDelete(_ deletions: Int, of total: Int) -> Bool { deletions >= 5 && deletions * 2 > total }

    let store: SyncStore, device: String, deviceName: String, platform: String, adapter: VaultAdapter, ledgerURL: URL
    var clock: () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    var ownFile: String { "dev-\(device).nsv" }

    init(store: SyncStore, device: String, deviceName: String, platform: String, adapter: VaultAdapter, ledgerURL: URL) {
        self.store = store; self.device = device; self.deviceName = deviceName; self.platform = platform; self.adapter = adapter; self.ledgerURL = ledgerURL
    }

    /// Opens the vault with a password (or creates it on the first device). Returns the key to keep, or nil for a wrong password.
    func unlock(_ password: String) async throws -> Data? {
        if let h = try await store.read(SyncCrypto.header) { return SyncCrypto.open(h, password: password) }
        let (h, key) = try SyncCrypto.newHeader(password); try await store.write(SyncCrypto.header, h); return key
    }

    /// The records as of this device's last sync. Empty if there is no ledger or it can't be read (no deletions follow from that).
    func ledger(key: Data) -> [Rec] {
        (try? Data(contentsOf: ledgerURL)).flatMap { SyncCrypto.unseal(key, String(decoding: $0, as: UTF8.self), aad: "ledger") }
            .flatMap { try? JSONDecoder().decode([Rec].self, from: $0) } ?? []
    }

    func sync(key: Data?, allowMassDelete: Bool = false) async throws -> Report {
        guard let header = try await store.read(SyncCrypto.header) else { throw Failure.needsPassword(firstDevice: true) }
        guard let key, SyncCrypto.checks(header, key) else { throw Failure.needsPassword(firstDevice: false) }
        let now = clock(); let dec = JSONDecoder()
        var remotes: [Rec] = [], unreadable: [String] = [], stale: [String] = [], devices = 1
        let names = try await store.list()
        for name in names where name.hasPrefix("dev-") && name.hasSuffix(".nsv") && name != ownFile {
            guard let text = try await store.read(name), let plain = SyncCrypto.unseal(key, text, aad: name),
                  let f = try? dec.decode(DeviceFile.self, from: plain) else { unreadable.append(name); continue }
            remotes += f.records; devices += 1
            if now - f.writtenAt > 90 * 86_400_000 { stale.append(name) }
        }
        let ledger = self.ledger(key: key)
        let adapter = self.adapter, device = self.device
        let (local, present) = try await MainActor.run { try adapter.snapshot() }
        let r = await MainActor.run { SyncMerge.merge(device: device, now: now, understands: adapter.understands, local: local, present: present, ledger: ledger, remotes: remotes) }
        if !allowMassDelete {
            let live = Set(ledger.filter { !$0.deleted }.map(\.key))
            let deletions = r.winners.filter { $0.deleted && $0.by == device && $0.updatedAt == now && live.contains($0.key) }.count
            if Self.isMassDelete(deletions, of: live.count) { throw Failure.needsConfirm(deletions: deletions, total: live.count) }
        }
        await MainActor.run { adapter.apply(r.apply) }
        let enc = JSONEncoder(); enc.outputFormatting = .sortedKeys
        // Nothing changed anywhere: don't rewrite our file (keeps automatic sync cheap).
        if r.apply.isEmpty, stale.isEmpty, names.contains(ownFile), (try? enc.encode(r.winners)) == (try? enc.encode(ledger)) {
            return Report(applied: 0, total: r.winners.filter { !$0.deleted }.count, devices: devices, unreadable: unreadable)
        }
        let file = DeviceFile(device: device, name: deviceName, platform: platform, writtenAt: now, records: r.winners)
        try await store.write(ownFile, try SyncCrypto.seal(key, try enc.encode(file), aad: ownFile))
        try Data(try SyncCrypto.seal(key, try enc.encode(r.winners), aad: "ledger").utf8).write(to: ledgerURL, options: [.atomic, .completeFileProtection])
        for name in stale { try await store.delete(name) }
        return Report(applied: r.apply.count, total: r.winners.filter { !$0.deleted }.count, devices: devices, unreadable: unreadable)
    }
}

// MARK: - iOS / iPadOS / macOS vault mapping

@MainActor final class AppleVaultAdapter: VaultAdapter {
    static let shared = AppleVaultAdapter()
    private let kinds: Set<String> = ["host", "group", "key", "identity", "snippet", "forward", "known", "settings"]
    func understands(_ r: Rec) -> Bool { kinds.contains(r.kind) }

    private func lid(_ u: UUID) -> String { u.uuidString.lowercased() }

    func snapshot() throws -> (local: [String: [String: JV]], present: Set<String>) {
        // The device may have been locked since the sync started. The Keychain can't be read then, so every password would
        // look removed, and the merge would remove it on every device.
        guard UIApplication.shared.isProtectedDataAvailable else { throw SyncStoreError(message: "The device was locked. It syncs again when you come back.") }
        let v = Vault.shared; var out: [String: [String: JV]] = [:]; var present = Set<String>()
        for g in v.groups { out["group/\(lid(g.id))"] = ["name": .string(g.name)] }
        for h in v.hosts {
            out["host/\(lid(h.id))"] = [
                "label": .string(h.label), "hostname": .string(h.hostname), "port": .int(Int64(h.port)), "username": .string(h.username),
                "groupId": .id(h.groupID), "tags": .array(h.tags.map { .string($0) }), "identityId": .id(h.identityID), "keyId": .id(h.keyID),
                "startupSnippetId": .id(h.startupSnippetID), "jumpHostId": .id(h.jumpHostID), "backspaceCtrlH": .bool(h.backspaceCtrlH),
                "agentForwarding": .bool(h.agentForwarding), "useMosh": .bool(h.useMosh), "useTelnet": .bool(h.useTelnet), "charset": .string(h.charset),
                "env": .object(h.env.mapValues { .string($0) }), "password": .str(Secrets.get(h.passwordAccount)),
            ]
        }
        for k in v.keys {
            present.insert("key/\(lid(k.id))")
            guard let pk = Secrets.get(k.secretAccount) else { continue }
            out["key/\(lid(k.id))"] = ["label": .string(k.label), "type": .string(k.type), "publicKey": .string(k.publicKey),
                                       "privateKey": .string(pk), "passphrase": .str(Secrets.get(k.passphraseAccount))]
        }
        for i in v.identities {
            out["identity/\(lid(i.id))"] = ["label": .string(i.label), "username": .string(i.username), "keyId": .id(i.keyID), "password": .str(Secrets.get(i.passwordAccount))]
        }
        for s in v.snippets { out["snippet/\(lid(s.id))"] = ["name": .string(s.name), "script": .string(s.script), "package": .string(s.package)] }
        for f in v.forwards {
            out["forward/\(lid(f.id))"] = ["label": .string(f.label), "kind": .string(f.kind.rawValue.lowercased()), "hostId": .id(f.hostID),
                                           "bindAddress": .string(f.bindAddress), "localPort": .int(Int64(f.localPort)),
                                           "destination": .string(f.destination), "destinationPort": .int(Int64(f.destinationPort))]
            if let on = f.enabled { out["forward/\(lid(f.id))"]?["enabled"] = .bool(on) }
        }
        for k in v.knownHosts { out["known/\(k.host.lowercased())"] = ["host": .string(k.host), "keyType": .string(k.keyType), "fingerprint": .string(k.fingerprint)] }
        let st = v.settings
        out["settings/app"] = ["theme": .string(st.themeName), "fontSize": .num(st.fontSize.rounded()), "uiStyle": .str(st.uiStyle), "appearance": .str(st.appearance),
                               "scrollback": .int(Int64(st.scrollback)), "keepAlive": .int(Int64(st.keepAlive)), "emulation": .string(st.emulation),
                               "boldBright": .bool(st.boldBright), "bell": .string(st.bell), "pinchToZoom": .bool(st.pinchToZoom)]
        present.formUnion(out.keys)
        return (out, present)
    }

    func apply(_ records: [Rec]) {
        let v = Vault.shared
        for r in records {
            guard let id = UUID(uuidString: r.id) ?? (r.kind == "known" || r.kind == "settings" ? UUID() : nil) else { continue }
            let d = (r.deleted || !understands(r)) ? nil : r.data
            func s(_ k: String) -> String? { d?[k]?.asString }
            func i(_ k: String, _ def: Int) -> Int { d?[k]?.asInt ?? def }
            func b(_ k: String, _ def: Bool) -> Bool { d?[k]?.asBool ?? def }
            func u(_ k: String) -> UUID? { d?[k]?.asUUID }
            switch r.kind {
            case "group":
                if let d { if let x = v.groups.firstIndex(where: { $0.id == id }) { v.groups[x].name = d["name"]?.asString ?? "" } else { v.groups.append(HostGroup(id: id, name: s("name") ?? "")) } }
                else { v.groups.removeAll { $0.id == id }; for x in v.hosts.indices where v.hosts[x].groupID == id { v.hosts[x].groupID = nil } }
            case "host":
                guard d != nil else { if let h = v.host(id) { Secrets.set(nil, for: h.passwordAccount) }; v.hosts.removeAll { $0.id == id }; continue }
                var h = v.host(id) ?? { var n = Host(); n.id = id; return n }()
                h.label = s("label") ?? ""; h.hostname = s("hostname") ?? ""; h.port = i("port", 22); h.username = s("username") ?? ""
                h.groupID = u("groupId"); h.tags = d?["tags"].flatMap { if case .array(let a) = $0 { return a.compactMap(\.asString) }; return nil } ?? []
                h.identityID = u("identityId"); h.keyID = u("keyId"); h.startupSnippetID = u("startupSnippetId"); h.jumpHostID = u("jumpHostId")
                h.backspaceCtrlH = b("backspaceCtrlH", false); h.agentForwarding = b("agentForwarding", false); h.useMosh = b("useMosh", false)
                h.useTelnet = b("useTelnet", false); h.charset = s("charset") ?? "utf-8"
                h.env = d?["env"]?.asObject?.compactMapValues(\.asString) ?? [:]
                Secrets.set(s("password"), for: h.passwordAccount)
                if let x = v.hosts.firstIndex(where: { $0.id == id }) { v.hosts[x] = h } else { v.hosts.append(h) }
            case "key":
                guard d != nil else {
                    if let k = v.key(id) { Secrets.set(nil, for: k.secretAccount); Secrets.set(nil, for: k.passphraseAccount) }
                    v.keys.removeAll { $0.id == id }; continue
                }
                let k = SSHKey(id: id, label: s("label") ?? "", type: s("type") ?? "", publicKey: s("publicKey") ?? "")
                Secrets.set(s("privateKey"), for: k.secretAccount); Secrets.set(s("passphrase"), for: k.passphraseAccount)
                if let x = v.keys.firstIndex(where: { $0.id == id }) { v.keys[x] = k } else { v.keys.append(k) }
            case "identity":
                guard d != nil else { if let it = v.identity(id) { Secrets.set(nil, for: it.passwordAccount) }; v.identities.removeAll { $0.id == id }; continue }
                let it = Identity(id: id, label: s("label") ?? "", username: s("username") ?? "", keyID: u("keyId"))
                Secrets.set(s("password"), for: it.passwordAccount)
                if let x = v.identities.firstIndex(where: { $0.id == id }) { v.identities[x] = it } else { v.identities.append(it) }
            case "snippet":
                guard d != nil else { v.snippets.removeAll { $0.id == id }; continue }
                var n = Snippet(name: s("name") ?? "", script: s("script") ?? "", package: s("package") ?? ""); n.id = id
                if let x = v.snippets.firstIndex(where: { $0.id == id }) { v.snippets[x] = n } else { v.snippets.append(n) }
            case "forward":
                guard d != nil else { v.forwards.removeAll { $0.id == id }; continue }
                let kind = ForwardKind.allCases.first { $0.rawValue.lowercased() == (s("kind") ?? "local") } ?? .local
                let f = PortForward(id: id, label: s("label") ?? "", kind: kind, hostID: u("hostId"), bindAddress: s("bindAddress") ?? "127.0.0.1",
                                    localPort: i("localPort", 8080), destination: s("destination") ?? "127.0.0.1", destinationPort: i("destinationPort", 80),
                                    enabled: d?["enabled"]?.asBool)
                if let x = v.forwards.firstIndex(where: { $0.id == id }) { v.forwards[x] = f } else { v.forwards.append(f) }
            case "known":
                v.knownHosts.removeAll { $0.host.lowercased() == r.id }
                if d != nil { v.knownHosts.append(KnownHost(host: s("host") ?? r.id, keyType: s("keyType") ?? "", fingerprint: s("fingerprint") ?? "")) }
            case "settings":
                guard d != nil else { continue }
                var st = v.settings
                st.themeName = s("theme") ?? st.themeName; st.fontSize = d?["fontSize"]?.asDouble ?? st.fontSize
                st.uiStyle = s("uiStyle") ?? st.uiStyle; st.appearance = s("appearance") ?? st.appearance
                st.scrollback = i("scrollback", st.scrollback); st.keepAlive = i("keepAlive", st.keepAlive); st.emulation = s("emulation") ?? st.emulation
                st.boldBright = b("boldBright", st.boldBright); st.bell = s("bell") ?? st.bell; st.pinchToZoom = b("pinchToZoom", st.pinchToZoom)
                v.settings = st
            default: break
            }
        }
    }
}

enum SyncV2 {
    /// Made once per install, never synced.
    static var deviceID: String {
        if let id = UserDefaults.standard.string(forKey: "sync-device-id") { return id }
        let id = UUID().uuidString.lowercased(); UserDefaults.standard.set(id, forKey: "sync-device-id"); return id
    }
    static var platform: String {
        #if targetEnvironment(macCatalyst)
        return "macos"
        #else
        return UIDevice.current.userInterfaceIdiom == .pad ? "ipados" : "ios"
        #endif
    }
    static var ledgerURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("sync-ledger.nsv")
    }
    /// The vault key on this device (later also shared through iCloud Keychain, per the plan).
    static var key: Data? {
        get { Secrets.get("sync-key-v2").flatMap { Data(base64Encoded: $0) } }
        set { Secrets.set(newValue?.base64EncodedString(), for: "sync-key-v2") }
    }
    @MainActor static func engine(_ store: SyncStore) -> SyncEngine {
        SyncEngine(store: store, device: deviceID, deviceName: UIDevice.current.name, platform: platform, adapter: AppleVaultAdapter.shared, ledgerURL: ledgerURL)
    }
}
