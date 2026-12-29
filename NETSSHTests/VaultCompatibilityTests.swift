import XCTest
@testable import NET_SSH   // the app's module name: PRODUCT_NAME "NET SSH" with the space turned into "_"

/// Guards people's saved data across updates.
///
/// `vault.json` on every device was written by an older version of the app. Swift's synthesized `Codable`
/// does not use a property's default value when a key is missing: a new non-optional field makes the whole
/// file fail to decode, and `Vault.init` then starts empty, which looks to the user like all hosts were lost.
/// New fields must be optional (like `AppSettings.uiStyle`). These tests decode a file exactly as 1.0/1.1
/// wrote it, so adding a non-optional field fails here instead of on users' phones.
///
/// Never edit `vault10` to make a test pass. If a test fails, make the new field optional instead.
@MainActor
final class VaultCompatibilityTests: XCTestCase {

    /// A vault.json as written by NET SSH 1.0 (build 1) and 1.1 (build 2). UUIDs are uppercase and dates are
    /// seconds since 2001-01-01, which is what JSONEncoder's defaults produce. Optional values that were nil are absent.
    static let vault10 = #"""
    {
      "hosts": [
        {"id": "6F1C2B8E-1D2A-4C55-9E0B-1A2B3C4D5E60", "label": "Cloud PC", "hostname": "203.0.113.10", "port": 22,
         "username": "admin", "groupID": "0B6E9A3C-2F7D-4E1A-8B5C-111111111111", "tags": ["prod", "web"],
         "keyID": "9D8C7B6A-5F4E-4D3C-2B1A-222222222222", "backspaceCtrlH": false, "agentForwarding": true,
         "useMosh": false, "useTelnet": false, "charset": "utf-8", "env": {"LANG": "en_US.UTF-8"},
         "lastConnected": 787000000.5},
        {"id": "7A2D3C9F-2E3B-4D66-8F1C-2B3C4D5E6F70", "label": "", "hostname": "pi.local", "port": 2222,
         "username": "pi", "tags": [], "backspaceCtrlH": true, "agentForwarding": false, "useMosh": false,
         "useTelnet": false, "charset": "utf-8", "env": {}}
      ],
      "groups": [{"id": "0B6E9A3C-2F7D-4E1A-8B5C-111111111111", "name": "Servers"}],
      "keys": [{"id": "9D8C7B6A-5F4E-4D3C-2B1A-222222222222", "label": "laptop", "type": "ED25519",
                "publicKey": "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA test"}],
      "identities": [{"id": "3C4D5E6F-7081-4293-A4B5-333333333333", "label": "Deploy", "username": "deploy",
                      "keyID": "9D8C7B6A-5F4E-4D3C-2B1A-222222222222"}],
      "snippets": [{"id": "4D5E6F70-8192-43A4-B5C6-444444444444", "name": "Restart", "script": "sudo systemctl restart {{SERVICE}}",
                    "package": "Ops"}],
      "forwards": [{"id": "5E6F7081-92A3-44B5-C6D7-555555555555", "label": "DB", "kind": "Local",
                    "hostID": "6F1C2B8E-1D2A-4C55-9E0B-1A2B3C4D5E60", "bindAddress": "127.0.0.1", "localPort": 5433,
                    "destination": "127.0.0.1", "destinationPort": 5432}],
      "knownHosts": [{"id": "6F708192-A3B4-45C6-D7E8-666666666666", "host": "203.0.113.10:22", "keyType": "ssh-ed25519",
                      "fingerprint": "SHA256:abcdefghijklmnopqrstuvwxyz0123456789ABCDEFG", "added": 786000000}],
      "logs": [{"id": "708192A3-B4C5-46D7-E8F9-777777777777", "date": 787000100, "hostTitle": "Cloud PC", "user": "admin",
                "device": "iPhone", "duration": 42.5}],
      "settings": {"fontSize": 13, "themeName": "Default", "scrollback": 1000, "keepAlive": 60, "pinchToZoom": true,
                   "preventSleep": true, "useFaceID": true, "usePIN": false, "pin": "", "autoLockMinutes": 1,
                   "emulation": "xterm-256color", "boldBright": false, "bell": "Vibration", "uiStyle": "Liquid Glass",
                   "appearance": "Dark"}
    }
    """#

    /// Mirrors `Vault.Snapshot` (private there). If Snapshot gains a field, add it here as optional too.
    struct Snapshot: Codable {
        var hosts: [NET_SSH.Host]; var groups: [HostGroup]; var keys: [SSHKey]; var identities: [Identity]
        var snippets: [Snippet]; var forwards: [PortForward]; var knownHosts: [KnownHost]; var logs: [SessionLog]
        var settings: AppSettings
    }

    private func decode10() throws -> Snapshot {
        try JSONDecoder().decode(Snapshot.self, from: Data(Self.vault10.utf8))
    }

    func testOldVaultStillDecodes() throws {
        let s = try decode10()
        XCTAssertEqual(s.hosts.count, 2)
        XCTAssertEqual(s.hosts[0].title, "Cloud PC")
        XCTAssertEqual(s.hosts[1].title, "pi.local")
        XCTAssertEqual(s.hosts[1].port, 2222)
        XCTAssertNil(s.hosts[1].lastConnected)
        XCTAssertEqual(s.hosts[0].keyID, s.keys[0].id)
        XCTAssertEqual(s.hosts[0].groupID, s.groups[0].id)
        XCTAssertEqual(s.hosts[0].env["LANG"], "en_US.UTF-8")
        XCTAssertEqual(s.identities[0].keyID, s.keys[0].id)
        XCTAssertEqual(s.forwards[0].kind, .local)
        XCTAssertEqual(s.forwards[0].hostID, s.hosts[0].id)
        XCTAssertEqual(s.knownHosts[0].host, "203.0.113.10:22")
        XCTAssertEqual(s.logs[0].duration, 42.5)
        XCTAssertEqual(s.settings.uiStyle, "Liquid Glass")
        XCTAssertTrue(s.settings.useFaceID)
    }

    /// Secrets live in the Keychain under these account names. Renaming them would orphan every saved password and key.
    func testKeychainAccountNamesAreStable() throws {
        let s = try decode10()
        XCTAssertEqual(s.hosts[0].passwordAccount, "host-pw-6F1C2B8E-1D2A-4C55-9E0B-1A2B3C4D5E60")
        XCTAssertEqual(s.keys[0].secretAccount, "key-9D8C7B6A-5F4E-4D3C-2B1A-222222222222")
        XCTAssertEqual(s.keys[0].passphraseAccount, "key-pp-9D8C7B6A-5F4E-4D3C-2B1A-222222222222")
        XCTAssertEqual(s.identities[0].passwordAccount, "id-pw-3C4D5E6F-7081-4293-A4B5-333333333333")
    }

    func testSaveAndReloadKeepsEverything() throws {
        let s = try decode10()
        let again = try JSONDecoder().decode(Snapshot.self, from: try JSONEncoder().encode(s))
        XCTAssertEqual(again.hosts, s.hosts)
        XCTAssertEqual(again.groups, s.groups)
        XCTAssertEqual(again.keys, s.keys)
        XCTAssertEqual(again.identities, s.identities)
        XCTAssertEqual(again.snippets, s.snippets)
        XCTAssertEqual(again.forwards, s.forwards)
        XCTAssertEqual(again.knownHosts, s.knownHosts)
        XCTAssertEqual(again.logs, s.logs)
        XCTAssertEqual(again.settings, s.settings)
    }

    func testSnippetVariables() {
        XCTAssertEqual(Snippet(name: "x", script: "echo {{B}} {{A}} {{B}} {{not valid}}").variables, ["A", "B"])
        XCTAssertEqual(Snippet(name: "x", script: "uptime").variables, [])
    }
}

/// The sync header lies in the user's cloud storage. Whatever it says, the key must be as strong as the format promises.
final class SyncHeaderTests: XCTestCase {
    private let salt = Data(repeating: 7, count: 16)
    /// A header that opens with `key`, with these settings.
    private func header(iter: Int = SyncCrypto.iter, kdf: String = "pbkdf2-sha256", salt: Data, key: Data) throws -> String {
        let h = SyncCrypto.Header(kdf: kdf, iter: iter, salt: salt.base64EncodedString(), check: try SyncCrypto.seal(key, Data(SyncCrypto.check.utf8), aad: SyncCrypto.header))
        return String(decoding: try JSONEncoder().encode(h), as: UTF8.self)
    }

    func testOwnHeaderOpensWithItsPasswordOnly() throws {
        let made = try SyncCrypto.newHeader("correct horse")
        XCTAssertEqual(SyncCrypto.open(made.text, password: "correct horse"), made.key)
        XCTAssertNil(SyncCrypto.open(made.text, password: "wrong horse"))
    }

    func testSettingsOutOfRangeAreRefused() throws {
        for n in [Int.min, -1, 0, 1, 1000, SyncCrypto.iter - 1, 5_000_001, Int(UInt32.max) + 1, Int.max] { XCTAssertNil(SyncCrypto.derive("pw", salt: salt, iter: n), "\(n)") }
        XCTAssertNil(SyncCrypto.derive("pw", salt: Data(), iter: SyncCrypto.iter)); XCTAssertNil(SyncCrypto.derive("pw", salt: salt.prefix(15), iter: SyncCrypto.iter))
        // Also when the header fits its own settings.
        XCTAssertNil(SyncCrypto.open(try header(iter: 0, salt: salt, key: Data(count: 32)), password: "pw"))
        let key = try XCTUnwrap(SyncCrypto.derive("pw", salt: salt))
        XCTAssertEqual(SyncCrypto.open(try header(salt: salt, key: key), password: "pw"), key)
        XCTAssertNil(SyncCrypto.open(try header(kdf: "none", salt: salt, key: key), password: "pw"))
    }
}
