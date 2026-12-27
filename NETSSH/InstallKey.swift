import SwiftUI
import Citadel
import Crypto
import NIOCore

/// One-tap "add my public key to the server": log in once (usually with the password), append the key to
/// ~/.ssh/authorized_keys with the right permissions (no duplicates), then verify that key login works.
enum KeyInstaller {
    struct Failure: LocalizedError { let msg: String; var errorDescription: String? { msg } }

    static func keyAuth(_ user: String, _ key: SSHKey) throws -> SSHAuthenticationMethod {
        guard let pem = Secrets.get(key.secretAccount) else { throw Failure(msg: "The private key is missing.") }
        return try KeyTools.read(pem, passphrase: Secrets.get(key.passphraseAccount)).auth(user)
    }

    /// The connection to the host's jump host, or nil if it has none.
    @MainActor static func jumpConnection(for host: Host) async throws -> SSHClient? {
        guard let id = host.jumpHostID else { return nil }
        guard let jump = Vault.shared.host(id) else { throw SSHError.jumpHostGone }
        let hid = "\(jump.hostname):\(jump.port)"
        guard Vault.shared.knownHosts.contains(where: { $0.host == hid }) else { throw Failure(msg: "Connect to the jump host \(jump.title) once first, to check its host key.") }
        do {
            return try await SSHClient.connect(host: jump.hostname, port: jump.port, authenticationMethod: try TerminalSession.authMethod(for: jump),
                                               hostKeyValidator: .custom(TOFUValidator(hostID: hid) { _, _ in false }), reconnect: .never)
        } catch { throw Failure(msg: "Could not log in to the jump host \(jump.title). \(SSHError.friendly(error))") }
    }

    @MainActor static func install(host: Host, username: String, password: String, key: SSHKey) async throws -> (verified: Bool, message: String) {
        await RemoteSwitches.refreshIfOld()
        if let off = RemoteSwitches.offMessage(.installKey) { throw Failure(msg: off) }
        let line = key.publicLine.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "'", with: "").replacingOccurrences(of: "\n", with: " ")
        let parts = line.split(separator: " ")
        guard (line.hasPrefix("ssh-") || line.hasPrefix("ecdsa-")), parts.count > 1, parts[1].count >= 60 else {
            throw Failure(msg: "This key has no valid public key. Delete it and import it again.") }
        let hid = "\(host.hostname):\(host.port)"
        let validator = TOFUValidator(hostID: hid) { _, _ in false }   // host key must already be trusted
        let auth: SSHAuthenticationMethod
        if !password.isEmpty { auth = .passwordBased(username: username, password: password) }
        else if let k = Vault.shared.key(host.keyID) { auth = try keyAuth(username, k) }
        else { throw Failure(msg: "Enter the server password.") }
        let jump = try await jumpConnection(for: host)
        defer { if let jump { Task { try? await jump.close() } } }
        func open(_ auth: SSHAuthenticationMethod) async throws -> SSHClient {
            if let jump { return try await jump.jump(to: SSHClientSettings(host: host.hostname, port: host.port, authenticationMethod: { auth }, hostKeyValidator: .custom(validator))) }
            return try await SSHClient.connect(host: host.hostname, port: host.port, authenticationMethod: auth, hostKeyValidator: .custom(validator), reconnect: .never)
        }
        let c: SSHClient
        do { c = try await open(auth) } catch { throw Failure(msg: SSHError.friendly(error)) }
        let cmd = "umask 077; mkdir -p ~/.ssh && touch ~/.ssh/authorized_keys && chmod 700 ~/.ssh && chmod 600 ~/.ssh/authorized_keys && " +
            "if grep -qF '\(line)' ~/.ssh/authorized_keys; then echo NETSSH_EXISTS; else " +
            "if [ -n \"$(tail -c 1 ~/.ssh/authorized_keys)\" ]; then echo >> ~/.ssh/authorized_keys; fi; " +   // a last line without a line end would swallow the new key
            "printf '%s\\n' '\(line)' >> ~/.ssh/authorized_keys && echo NETSSH_ADDED; fi"
        let out: String
        do { out = String(buffer: try await c.executeCommand(cmd)) } catch { try? await c.close(); throw Failure(msg: "The server did not accept the key: \(error.localizedDescription)") }
        try? await c.close()
        guard out.contains("NETSSH_") else { throw Failure(msg: "The server did not accept the key (is this a standard OpenSSH server?).") }
        var ok = false
        if let c2 = try? await open(try keyAuth(username, key)) { ok = true; try? await c2.close() }
        return (ok, (out.contains("NETSSH_EXISTS") ? "The key was already on the server. " : "Key added to ~/.ssh/authorized_keys. ") +
            (ok ? "Key login verified ✓" : "Could not verify key login — the server may not allow public-key authentication. This host's sign-in was not changed."))
    }
}

struct InstallKeyView: View {
    @EnvironmentObject var v: Vault
    @Environment(\.dismiss) var dismiss
    @State var keyID: UUID?
    @State var hostID: UUID?
    @State var username = ""
    @State var password = ""
    @State var useForHost = true
    @State var busy = false
    @State var result: (Bool, String)?
    @State var trustPrompt: (String, String)?
    @State var generating = false
    /// Called when the key is on the server.
    var added: () -> Void = {}

    var host: Host? { v.hosts.first { $0.id == hostID } }

    var body: some View {
        NavigationStack {
            Form {
                Section { Text("NET SSH logs in once with your password and adds the public key to ~/.ssh/authorized_keys. After that you connect with the key — no password.")
                    .font(.footnote).foregroundStyle(.secondary) }
                Section {
                    if v.keys.isEmpty { Button("Generate a new key first", systemImage: "key") { generating = true } }
                    else { Picker("Key", selection: $keyID) { ForEach(v.keys) { Text("\($0.label) (\($0.type))").tag(Optional($0.id)) } } }
                    Picker("Server", selection: $hostID) { ForEach(v.hosts) { Text($0.title).tag(Optional($0.id)) } }
                    TextField("Username", text: $username).textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField(host.flatMap { Secrets.get($0.passwordAccount) } != nil ? "Using saved password" : "Server password", text: $password)
                    Toggle("Use this key for the host from now on", isOn: $useForHost)
                }
                Section {
                    Button { Task { await run() } } label: { HStack { Spacer(); if busy { ProgressView() } else { Text("Add Key to Server").bold() }; Spacer() } }
                        .disabled(busy || keyID == nil || hostID == nil || username.isEmpty)
                    if let (ok, m) = result { Text(m).foregroundStyle(ok ? .green : .red) }
                }
            }
            .netBG().navigationTitle("Add Key to Server").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(result?.0 == true ? "Done" : "Cancel") { dismiss() } } }
            .onAppear { if keyID == nil { keyID = v.keys.first?.id }; if hostID == nil { hostID = v.hosts.first?.id }; if username.isEmpty { username = host?.username ?? "" } }
            .onChange(of: hostID) { _, _ in username = host?.username ?? "" }
            .alert("Unknown host", isPresented: Binding(get: { trustPrompt != nil }, set: { if !$0 { trustPrompt = nil } })) {
                Button("Trust & Save") { if let h = host, let t = trustPrompt { v.knownHosts.append(KnownHost(host: "\(h.hostname):\(h.port)", keyType: t.0, fingerprint: t.1)); trustPrompt = nil; Task { await run() } } }
                Button("Cancel", role: .cancel) { trustPrompt = nil; busy = false }
            } message: { Text("\(trustPrompt?.0 ?? "") fingerprint:\n\(trustPrompt?.1 ?? "")") }
            .sheet(isPresented: $generating, onDismiss: { keyID = v.keys.last?.id }) { GenerateKeyView().macSheetSize() }
        }
    }

    func run() async {
        guard let h = host, let k = v.key(keyID) else { return }
        busy = true; result = nil
        let hid = "\(h.hostname):\(h.port)"
        if !v.knownHosts.contains(where: { $0.host == hid }) {
            do {
                let jump = try await KeyInstaller.jumpConnection(for: h)
                defer { if let jump { Task { try? await jump.close() } } }
                trustPrompt = try await HostKeyProbe.fetch(host: h.hostname, port: h.port, through: jump)
            } catch { result = (false, SSHError.friendly(error)); busy = false }
            return
        }
        let pw = password.isEmpty ? (Secrets.get(h.passwordAccount) ?? "") : password
        do {
            let (verified, m) = try await KeyInstaller.install(host: h, username: username, password: pw, key: k)
            result = (verified, m)
            if verified { added() }
            if verified, useForHost, let i = v.hosts.firstIndex(where: { $0.id == h.id }) { v.hosts[i].keyID = k.id; v.hosts[i].username = username }
        } catch { result = (false, error.localizedDescription) }
        busy = false
    }
}
