import Foundation
import SwiftUI
import UIKit
import Citadel
import Crypto
import NIOCore
import NIOSSH
import SwiftTerm

// MARK: - Host key check (trust on first use, then verify)

struct ProbeDone: Error {}
final class HostKeyProbe: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    var type = "", fp = ""
    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        (type, fp) = TOFUValidator.fingerprint(hostKey)
        validationCompletePromise.fail(ProbeDone())
    }
    /// Opens a throwaway connection only to read the server's host key (no authentication happens).
    static func fetch(host: String, port: Int) async throws -> (String, String) {
        let probe = HostKeyProbe()
        do {
            let c = try await SSHClient.connect(host: host, port: port, authenticationMethod: .passwordBased(username: "probe", password: ""),
                                                hostKeyValidator: .custom(probe), reconnect: .never)
            try? await c.close()
        } catch { if probe.fp.isEmpty { throw error } }
        if probe.fp.isEmpty { throw SSHError.rejected }
        return (probe.type, probe.fp)
    }
}

final class TOFUValidator: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    let hostID: String
    let ask: (String, String) async -> Bool      // (keyType, fingerprint) -> trust?
    init(hostID: String, ask: @escaping (String, String) async -> Bool) { self.hostID = hostID; self.ask = ask }

    static func fingerprint(_ hostKey: NIOSSHPublicKey) -> (String, String) {
        let openssh = String(openSSHPublicKey: hostKey)
        let parts = openssh.split(separator: " ")
        let type = parts.first.map(String.init) ?? "unknown"
        let blob = parts.count > 1 ? Data(base64Encoded: String(parts[1])) ?? Data() : Data()
        return (type, "SHA256:" + Data(SHA256.hash(data: blob)).base64EncodedString().replacingOccurrences(of: "=", with: ""))
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let (type, fp) = TOFUValidator.fingerprint(hostKey)
        let id = hostID
        Task { @MainActor in
            let vault = Vault.shared
            if let known = vault.knownHosts.first(where: { $0.host == id }) {
                if known.fingerprint == fp { validationCompletePromise.succeed(()) }
                else { validationCompletePromise.fail(SSHError.hostKeyChanged(fp)) }
                return
            }
            if await self.ask(type, fp) {
                vault.knownHosts.append(KnownHost(host: id, keyType: type, fingerprint: fp))
                validationCompletePromise.succeed(())
            } else {
                validationCompletePromise.fail(SSHError.rejected)
            }
        }
    }
}

enum SSHError: LocalizedError {
    case rejected, hostKeyChanged(String), noCredentials, badKey(String)
    static func friendly(_ error: Error) -> String {
        if let e = error as? SSHError { return e.errorDescription ?? "\(e)" }
        let d = String(describing: error)
        if d.contains("connectTimeout") || d.contains("timedOut") || d.contains("Timeout") { return "Connection timed out. Check the address and that the server is reachable." }
        if d.contains("connectionRefused") || d.contains("ECONNREFUSED") || d.contains("errno: 61") || d.contains("errno: 111") { return "Connection refused. Is SSH running on that port?" }
        if d.contains("NIOConnectionError") || d.contains("resolution") || d.contains("dns") { return "Could not connect to the host. Check the hostname/IP and port." }
        if d.contains("allAuthenticationOptionsFailed") || d.contains("authentication") { return "Authentication failed. Check the username, password or key." }
        return error.localizedDescription
    }
    var errorDescription: String? {
        switch self {
        case .rejected: return "Host key was not trusted."
        case .hostKeyChanged(let fp): return "WARNING: the host key has CHANGED (\(fp)). Remove it from Known Hosts only if you trust this change."
        case .noCredentials: return "No password or key set for this host."
        case .badKey(let m): return "Could not read private key: \(m)"
        }
    }
}

// MARK: - Terminal session

@MainActor
final class TerminalSession: NSObject, ObservableObject, Identifiable, TerminalViewDelegate {
    let id = UUID()
    let host: Host
    @Published var status: String = "Connecting…"
    @Published var title: String = ""
    @Published var connected = false
    @Published var log: [String] = []
    @Published var pendingHostKey: (type: String, fingerprint: String)?
    private var hostKeyContinuation: CheckedContinuation<Bool, Never>?

    let terminalView: SwiftTerm.TerminalView
    private(set) var client: SSHClient?
    private var writer: TTYStdinWriter?
    private var started = Date()

    init(host: Host) {
        self.host = host
        self.terminalView = SwiftTerm.TerminalView(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
        super.init()
        terminalView.terminalDelegate = self
        terminalView.inputAccessoryView = UIView(frame: .zero)   // NET SSH draws its own key bar
        terminalView.feed(text: "\u{1b}[2 q")                     // steady block cursor
        applyAppearance()
    }

    func applyAppearance() {
        let s = Vault.shared.settings
        terminalView.font = UIFont.monospacedSystemFont(ofSize: CGFloat(s.fontSize), weight: .regular)
        let theme = TerminalTheme.named(s.themeName)
        terminalView.isOpaque = false   // SwiftTerm clears the context each draw; an opaque view turns that into black
        terminalView.nativeBackgroundColor = theme.background
        terminalView.nativeForegroundColor = theme.foreground
        terminalView.layer.backgroundColor = theme.background.cgColor
        terminalView.superview?.backgroundColor = theme.background
        terminalView.keyboardAppearance = .dark
    }

    func answerHostKey(_ trust: Bool) {
        pendingHostKey = nil
        hostKeyContinuation?.resume(returning: trust)
        hostKeyContinuation = nil
    }

    private func authMethod() throws -> SSHAuthenticationMethod {
        let vault = Vault.shared
        let identity = vault.identity(host.identityID)
        let user = !host.username.isEmpty ? host.username : (identity?.username ?? "root")
        if let key = vault.key(host.keyID ?? identity?.keyID), let pem = Secrets.get(key.secretAccount) {
            let pp = Secrets.get(key.passphraseAccount).map { Data($0.utf8) }
            do {
                switch key.type {
                case "RSA": return .rsa(username: user, privateKey: try Insecure.RSA.PrivateKey(sshRsa: pem, decryptionKey: pp))
                default: return .ed25519(username: user, privateKey: try Curve25519.Signing.PrivateKey(sshEd25519: pem, decryptionKey: pp))
                }
            } catch { throw SSHError.badKey(error.localizedDescription) }
        }
        if let pw = Secrets.get(host.passwordAccount) ?? identity.flatMap({ Secrets.get($0.passwordAccount) }) {
            return .passwordBased(username: user, password: pw)
        }
        throw SSHError.noCredentials
    }

    func start() {
        Task { await run() }
    }

    private func say(_ s: String) { log.append(s); status = s }

    private func run() async {
        do {
            say("Resolving \(host.hostname)")
            let auth = try authMethod()
            let validator = TOFUValidator(hostID: "\(host.hostname):\(host.port)") { [weak self] type, fp in
                await withCheckedContinuation { cont in
                    Task { @MainActor in
                        self?.hostKeyContinuation = cont
                        self?.pendingHostKey = (type, fp)
                    }
                }
            }
            var target = host
            var client: SSHClient
            if let jump = Vault.shared.host(host.jumpHostID) {
                say("Connecting via jump host \(jump.title)")
                let jumpSession = TerminalSession(host: jump)
                let jc = try await SSHClient.connect(host: jump.hostname, port: jump.port,
                                                     authenticationMethod: try jumpSession.authMethod(),
                                                     hostKeyValidator: .custom(TOFUValidator(hostID: "\(jump.hostname):\(jump.port)") { _, _ in true }),
                                                     reconnect: .never)
                client = try await jc.jump(to: SSHClientSettings(host: target.hostname, port: target.port,
                                                                 authenticationMethod: { auth }, hostKeyValidator: .custom(validator)))
            } else {
                let hid = "\(host.hostname):\(host.port)"
                if !Vault.shared.knownHosts.contains(where: { $0.host == hid }) {
                    say("Checking host key of \(host.hostname)")
                    let (type, fp) = try await HostKeyProbe.fetch(host: host.hostname, port: host.port)
                    let trusted = await withCheckedContinuation { cont in
                        self.hostKeyContinuation = cont
                        self.pendingHostKey = (type, fp)
                    }
                    guard trusted else { throw SSHError.rejected }
                    Vault.shared.knownHosts.append(KnownHost(host: hid, keyType: type, fingerprint: fp))
                    say("Host key saved (\(fp))")
                }
                say("Connecting to \(host.hostname):\(host.port)")
                client = try await SSHClient.connect(host: host.hostname, port: host.port,
                                                     authenticationMethod: auth,
                                                     hostKeyValidator: .custom(validator),
                                                     reconnect: .never)
            }
            target.lastConnected = Date()
            if let i = Vault.shared.hosts.firstIndex(where: { $0.id == target.id }) { Vault.shared.hosts[i].lastConnected = Date() }
            self.client = client
            say("Authenticated")
            applyAppearance()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.applyAppearance() }
            connected = true
            started = Date()
            let term = terminalView.terminalDimensions
            let pty = SSHChannelRequestEvent.PseudoTerminalRequest(
                wantReply: true, term: Vault.shared.settings.emulation,
                terminalCharacterWidth: term.cols, terminalRowHeight: term.rows,
                terminalPixelWidth: 0, terminalPixelHeight: 0, terminalModes: .init([:]))
            let env = host.env.map { SSHChannelRequestEvent.EnvironmentRequest(wantReply: false, name: $0.key, value: $0.value) }
            try await client.withPTY(pty, environment: env) { inbound, outbound in
                await MainActor.run { self.writer = outbound }
                if let snip = Vault.shared.snippet(self.host.startupSnippetID), snip.variables.isEmpty {
                    try await outbound.write(ByteBuffer(string: snip.script + "\n"))
                }
                for try await chunk in inbound {
                    switch chunk {
                    case .stdout(let buf), .stderr(let buf):
                        let bytes = Array(buf.readableBytesView)
                        await MainActor.run { self.terminalView.feed(byteArray: bytes[...]) }
                    }
                }
            }
            finish("Disconnected")
        } catch {
            finish(SSHError.friendly(error))
        }
    }

    private func finish(_ msg: String) {
        if connected {
            Vault.shared.logs.insert(SessionLog(hostTitle: host.title, user: host.username, duration: Date().timeIntervalSince(started)), at: 0)
        }
        connected = false
        writer = nil
        say(msg)
        terminalView.feed(text: "\r\n\u{1b}[33m[\(msg)]\u{1b}[0m\r\n")
    }

    func disconnect() {
        Task { try? await client?.close() }
    }

    func send(text: String) {
        sendBytes(Array(text.utf8)[...])
    }

    /// Keystrokes go through one ordered queue so fast typing / pastes never arrive out of order.
    private lazy var outQueue: AsyncStream<[UInt8]>.Continuation = {
        let (stream, cont) = AsyncStream<[UInt8]>.makeStream()
        Task { @MainActor [weak self] in
            for await bytes in stream {
                guard let w = self?.writer else { continue }
                try? await w.write(ByteBuffer(bytes: bytes))
            }
        }
        return cont
    }()

    private func sendBytes(_ data: ArraySlice<UInt8>) {
        guard writer != nil else { return }
        var bytes = Array(data)
        if host.backspaceCtrlH { bytes = bytes.map { $0 == 0x7f ? 0x08 : $0 } }
        outQueue.yield(bytes)
    }

    // MARK: TerminalViewDelegate
    nonisolated func send(source: SwiftTerm.TerminalView, data: ArraySlice<UInt8>) {
        if Thread.isMainThread { MainActor.assumeIsolated { self.sendBytes(data) } }
        else { DispatchQueue.main.sync { MainActor.assumeIsolated { self.sendBytes(data) } } }
    }
    nonisolated func sizeChanged(source: SwiftTerm.TerminalView, newCols: Int, newRows: Int) {
        Task { @MainActor in try? await self.writer?.changeSize(cols: newCols, rows: newRows, pixelWidth: 0, pixelHeight: 0) }
    }
    nonisolated func setTerminalTitle(source: SwiftTerm.TerminalView, title: String) { Task { @MainActor in self.title = title } }
    nonisolated func hostCurrentDirectoryUpdate(source: SwiftTerm.TerminalView, directory: String?) {}
    nonisolated func scrolled(source: SwiftTerm.TerminalView, position: Double) {}
    nonisolated func requestOpenLink(source: SwiftTerm.TerminalView, link: String, params: [String: String]) {
        if let u = URL(string: link) { Task { @MainActor in UIApplication.shared.open(u) } }
    }
    nonisolated func bell(source: SwiftTerm.TerminalView) {
        Task { @MainActor in UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
    }
    nonisolated func clipboardCopy(source: SwiftTerm.TerminalView, content: Data) {
        if let s = String(data: content, encoding: .utf8) { Task { @MainActor in UIPasteboard.general.string = s } }
    }
    nonisolated func iTermContent(source: SwiftTerm.TerminalView, content: ArraySlice<UInt8>) {}
    nonisolated func rangeChanged(source: SwiftTerm.TerminalView, startY: Int, endY: Int) {}
}

// MARK: - Session manager

@MainActor
final class Sessions: ObservableObject {
    static let shared = Sessions()
    @Published var open: [TerminalSession] = []
    @Published var active: TerminalSession?

    func connect(_ host: Host) {
        let s = TerminalSession(host: host)
        open.append(s)
        active = s
        s.start()
    }

    func close(_ s: TerminalSession) {
        s.disconnect()
        open.removeAll { $0.id == s.id }
        if active?.id == s.id { active = nil }
    }

    /// Parses "ssh user@host -p 2222" or "user@host:port" or "host"
    func quickConnect(_ text: String) -> Host? {
        var t = text.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("ssh ") { t.removeFirst(4) }
        var port = 22
        var parts = t.split(separator: " ").map(String.init)
        if let i = parts.firstIndex(of: "-p"), i + 1 < parts.count { port = Int(parts[i + 1]) ?? 22; parts.removeSubrange(i...i + 1) }
        guard var target = parts.first, !target.isEmpty else { return nil }
        var user = ""
        if let at = target.firstIndex(of: "@") { user = String(target[..<at]); target = String(target[target.index(after: at)...]) }
        if let c = target.lastIndex(of: ":"), let p = Int(target[target.index(after: c)...]) { port = p; target = String(target[..<c]) }
        return Host(label: target, hostname: target, port: port, username: user)
    }
}

// MARK: - Themes

struct TerminalTheme {
    let name: String; let background: UIColor; let foreground: UIColor
    static let all: [TerminalTheme] = [
        .init(name: "Default", background: UIColor(red: 0.098, green: 0.122, blue: 0.212, alpha: 1), foreground: UIColor(red: 0.13, green: 0.80, blue: 0.52, alpha: 1)),
        .init(name: "Classic", background: UIColor(red: 0.04, green: 0.05, blue: 0.08, alpha: 1), foreground: UIColor(white: 0.85, alpha: 1)),
        .init(name: "Termius Dark", background: UIColor(red: 0.05, green: 0.1, blue: 0.2, alpha: 1), foreground: UIColor(red: 0.5, green: 0.82, blue: 1, alpha: 1)),
        .init(name: "Light", background: .white, foreground: .black),
        .init(name: "Solarized Dark", background: UIColor(red: 0, green: 0.17, blue: 0.21, alpha: 1), foreground: UIColor(red: 0.58, green: 0.63, blue: 0.63, alpha: 1)),
        .init(name: "Dracula", background: UIColor(red: 0.16, green: 0.16, blue: 0.21, alpha: 1), foreground: UIColor(red: 0.97, green: 0.97, blue: 0.95, alpha: 1)),
        .init(name: "Hacker", background: .black, foreground: .green),
    ]
    /// Name shown in Settings. `name` is what is saved, so it stays the same for existing users.
    var title: String { name == "Termius Dark" ? "Midnight Blue" : name }
    static func named(_ n: String) -> TerminalTheme { all.first { $0.name == n } ?? all[0] }
}
