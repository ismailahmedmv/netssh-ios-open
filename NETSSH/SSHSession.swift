import Foundation
import SwiftUI
import UIKit
import AudioToolbox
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
    /// The server refused a key sign-in; the terminal then offers "Add Key to Server".
    @Published var keyRefused = false
    @Published var log: [String] = []
    @Published var pendingHostKey: (type: String, fingerprint: String)?
    /// Waiting for Face ID / passcode before it can be shown again (see SessionLock.swift).
    @Published var locked = false
    /// When the session last went out of view; nil while it is on screen.
    var hiddenSince: Date?
    /// A sign-in link an AI tool printed (see SignInBanner).
    @Published var signInLink: URL?
    /// A command typed into the shell once it is ready, e.g. `claude` from "Open With".
    var startupCommand: String?
    private var outputTail = ""
    private var dismissedLinks: Set<String> = []
    private var hostKeyContinuation: CheckedContinuation<Bool, Never>?

    let terminalView: SwiftTerm.TerminalView
    private(set) var client: SSHClient?
    private var writer: TTYStdinWriter?
    private var started = Date()
    /// Which host `pendingHostKey` is about: the jump host or the target.
    @Published var pendingHostKeyHost: String?
    /// The connection to the jump host that `client` runs through, if there is one.
    private var jumpClient: SSHClient?
    /// Set when the user closes the session, so a connection that is still being set up is dropped too.
    private var closed = false
    /// Translates text for a host whose charset isn't UTF-8.
    private let charset: HostCharset?
    private var scrollback: Int?
    private var keepAlive: Task<Void, Never>?
    private var stoppedAnswering = false
    private var forwards: [RunningForward] = []
    /// The Port Forwarding rules this session runs or is starting.
    private(set) var forwardIDs: Set<UUID> = []

    init(host: Host) {
        self.host = host
        self.charset = HostCharset(host.charset)
        let tv = NetTerminalView(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
        self.terminalView = tv
        super.init()
        tv.enableMacSelection()
        terminalView.terminalDelegate = self
        terminalView.inputAccessoryView = UIView(frame: .zero)   // NET SSH draws its own key bar
        terminalView.focusEffect = nil   // no blue focus ring over the text on Mac and iPad keyboards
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
        terminalView.useBrightColors = s.boldBright
        terminalView.collapseBrightColorsToBase = false   // off only keeps bold from turning bright; a program can still pick bright colors itself
        if scrollback != s.scrollback { scrollback = s.scrollback; terminalView.changeScrollback(s.scrollback) }
    }

    func answerHostKey(_ trust: Bool) {
        pendingHostKey = nil
        pendingHostKeyHost = nil
        hostKeyContinuation?.resume(returning: trust)
        hostKeyContinuation = nil
    }

    private func authMethod() throws -> SSHAuthenticationMethod { try Self.authMethod(for: host) }

    static func authMethod(for host: Host) throws -> SSHAuthenticationMethod {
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

    /// Shows the "Unknown host" question and waits for the answer.
    private func askHostKey(_ name: String, _ type: String, _ fp: String) async -> Bool {
        if closed { return false }
        answerHostKey(false)   // only one question at a time, so none is left waiting forever
        return await withCheckedContinuation { cont in
            self.hostKeyContinuation = cont
            self.pendingHostKeyHost = name
            self.pendingHostKey = (type, fp)
        }
    }

    /// Asks about an unknown host before connecting to it. Citadel gives a login 10 seconds in total,
    /// so asking during the connection would time out while the user reads the fingerprint.
    private func confirmHostKey(_ hostname: String, _ port: Int) async throws {
        let hid = "\(hostname):\(port)"
        if Vault.shared.knownHosts.contains(where: { $0.host == hid }) { return }
        say("Checking host key of \(hostname)")
        let (type, fp) = try await HostKeyProbe.fetch(host: hostname, port: port)
        guard await askHostKey(hostname, type, fp) else { throw SSHError.rejected }
        Vault.shared.knownHosts.append(KnownHost(host: hid, keyType: type, fingerprint: fp))
        say("Host key saved (\(fp))")
    }

    private func run() async {
        do {
            say("Resolving \(host.hostname)")
            let auth = try authMethod()
            let validator = TOFUValidator(hostID: "\(host.hostname):\(host.port)") { [weak self, name = host.hostname] type, fp in
                await self?.askHostKey(name, type, fp) ?? false
            }
            var target = host
            var client: SSHClient
            if let jump = Vault.shared.host(host.jumpHostID) {
                try await confirmHostKey(jump.hostname, jump.port)
                say("Connecting via jump host \(jump.title)")
                let jumpSession = TerminalSession(host: jump)
                let jc = try await SSHClient.connect(host: jump.hostname, port: jump.port,
                                                     authenticationMethod: try jumpSession.authMethod(),
                                                     hostKeyValidator: .custom(TOFUValidator(hostID: "\(jump.hostname):\(jump.port)") { _, _ in false }),   // already asked above
                                                     reconnect: .never)
                jumpClient = jc
                if closed { closeClients(); return }
                client = try await jc.jump(to: SSHClientSettings(host: target.hostname, port: target.port,
                                                                 authenticationMethod: { auth }, hostKeyValidator: .custom(validator)))
            } else {
                try await confirmHostKey(host.hostname, host.port)
                say("Connecting to \(host.hostname):\(host.port)")
                client = try await SSHClient.connect(host: host.hostname, port: host.port,
                                                     authenticationMethod: auth,
                                                     hostKeyValidator: .custom(validator),
                                                     reconnect: .never)
            }
            // Closed while it was still connecting: drop the connection instead of keeping it open unseen.
            if closed { self.client = client; closeClients(); return }
            target.lastConnected = Date()
            if let i = Vault.shared.hosts.firstIndex(where: { $0.id == target.id }) { Vault.shared.hosts[i].lastConnected = Date() }
            self.client = client
            say("Authenticated")
            applyAppearance()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.applyAppearance() }
            connected = true
            started = Date()
            startKeepAlive(client)
            startForwards()
            let term = terminalView.terminalDimensions
            let pty = SSHChannelRequestEvent.PseudoTerminalRequest(
                wantReply: true, term: Vault.shared.settings.emulation,
                terminalCharacterWidth: term.cols, terminalRowHeight: term.rows,
                terminalPixelWidth: 0, terminalPixelHeight: 0, terminalModes: .init([:]))
            let env = host.env.map { SSHChannelRequestEvent.EnvironmentRequest(wantReply: false, name: $0.key, value: $0.value) }
            let startupCommand = self.startupCommand
            try await client.withPTY(pty, environment: env) { inbound, outbound in
                await MainActor.run { self.writer = outbound }
                if let snip = Vault.shared.snippet(self.host.startupSnippetID), snip.variables.isEmpty {
                    let line = Array((snip.script + "\n").utf8)
                    try await outbound.write(ByteBuffer(bytes: self.charset?.encode(line) ?? line))
                }
                if let cmd = startupCommand {
                    let line = Array((cmd + "\n").utf8)
                    try await outbound.write(ByteBuffer(bytes: self.charset?.encode(line) ?? line))
                }
                for try await chunk in inbound {
                    switch chunk {
                    case .stdout(let buf), .stderr(let buf):
                        let bytes = Array(buf.readableBytesView)
                        await MainActor.run {
                            let text = self.charset?.decode(bytes) ?? bytes
                            self.terminalView.feed(byteArray: text[...])
                            self.scanForSignIn(text)
                        }
                    }
                }
            }
            finish("Disconnected")
        } catch {
            let msg = SSHError.friendly(error)
            let usesKey = Vault.shared.key(host.keyID ?? Vault.shared.identity(host.identityID)?.keyID) != nil
            keyRefused = usesKey && msg.hasPrefix("Authentication failed")
            finish(msg)
        }
    }

    private func startKeepAlive(_ client: SSHClient) {
        keepAlive = Task { [weak self] in
            do { try await KeepAlive.run(client) { await MainActor.run { Duration.seconds(Vault.shared.settings.keepAlive) } } } catch { return }
            self?.stoppedAnswering = true
            self?.closeClients()
        }
    }

    // MARK: Port Forwarding

    private var live: Bool { connected && !closed }

    /// The shell doesn't wait for the rules. The server normally answers before it shows its prompt.
    private func startForwards() {
        for rule in Vault.shared.forwards where rule.hostID == host.id && rule.isOn { startForward(rule) }
    }

    /// Does nothing when another session to the same host already runs the rule.
    private func startForward(_ rule: PortForward, announce: Bool = true) {
        if Sessions.shared.open.contains(where: { $0.forwardIDs.contains(rule.id) }) { return }
        forwardIDs.insert(rule.id)
        Task {
            do {
                guard let client else { throw ForwardError("Not connected.") }
                forwards.append(try await RunningForward.start(rule, over: client))
                if live, announce { note("Forwarding \(rule.summary(host: host.title))") }
            } catch {
                if live {
                    forwardIDs.remove(rule.id)
                    note("Port forwarding \(rule.label.isEmpty ? rule.summary(host: host.title) : rule.label): \(error.localizedDescription)", color: 31)
                } else { handOver(rule.id) }
            }
            if !live { stopForwards() }   // the session ended while the port was being opened
        }
    }

    private func stopForwards() {
        let old = forwards
        forwards = []
        Task { for f in old { await f.stop(); handOver(f.rule.id) } }
    }

    /// Lets go of a rule. Another open session to this host takes it over, so closing one of two doesn't end it.
    private func handOver(_ id: UUID) {
        forwardIDs.remove(id)
        guard let other = Sessions.shared.open.first(where: { $0 !== self && $0.live && $0.host.id == host.id }),
              let rule = Vault.shared.forwards.first(where: { $0.id == id && $0.hostID == host.id && $0.isOn }) else { return }
        other.startForward(rule, announce: false)
    }

    /// iOS may have closed the ports while the app was suspended.
    func reopenForwards() async {
        for f in forwards {
            do { try await f.reopen() } catch { note("Port forwarding: \(error.localizedDescription)", color: 31) }
        }
    }

    /// Starts on a new line when the shell is open, because there may be a prompt on this one.
    private func note(_ text: String, color: Int = 2) {
        terminalView.feed(text: (writer == nil ? "" : "\r\n") + "\u{1b}[\(color)m\(text)\u{1b}[0m\r\n")
    }

    private func finish(_ msg: String) {
        if connected {
            Vault.shared.logs.insert(SessionLog(hostTitle: host.title, user: host.username, duration: Date().timeIntervalSince(started)), at: 0)
        }
        connected = false
        writer = nil
        closeClients()
        let msg = stoppedAnswering ? "The server stopped answering" : msg
        say(msg)
        terminalView.feed(text: "\r\n\u{1b}[33m[\(msg)]\u{1b}[0m\r\n")
    }

    /// Keeps the last few KB of output and looks for an AI tool's sign-in link in it.
    private func scanForSignIn(_ bytes: [UInt8]) {
        let chunk = String(decoding: bytes, as: UTF8.self)
        outputTail += chunk
        if outputTail.count > 8000 { outputTail = String(outputTail.suffix(6000)) }
        // Only scan when a URL just arrived or is still being printed (a long link can span chunks).
        guard chunk.contains("https://") || outputTail.suffix(1200).contains("https://") else { return }
        let link = SignInLinkScanner.find(in: outputTail, columns: terminalView.terminalDimensions.cols)
        if let link, link != signInLink, !dismissedLinks.contains(link.absoluteString) { signInLink = link }
    }

    func dismissSignInLink() {
        if let l = signInLink { dismissedLinks.insert(l.absoluteString) }
        signInLink = nil
        outputTail = ""
    }

    func disconnect() {
        closed = true
        answerHostKey(false)   // a question nobody can see any more would wait forever
        closeClients()
    }

    /// Closes the connection first, then the jump host it runs through.
    private func closeClients() {
        keepAlive?.cancel()
        stopForwards()
        let target = client, jump = jumpClient
        jumpClient = nil
        Task { try? await target?.close() }
        // Doesn't wait for the line above to finish: a jump host that stopped answering never confirms it.
        if let jump { Task { try? await Task.sleep(for: .seconds(1)); try? await jump.close() } }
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
        if let charset { bytes = charset.encode(bytes) }
        if host.backspaceCtrlH { bytes = bytes.map { $0 == 0x7f ? 0x08 : $0 } }
        outQueue.yield(bytes)
    }

    // MARK: TerminalViewDelegate
    nonisolated func send(source: SwiftTerm.TerminalView, data: ArraySlice<UInt8>) {
        if Thread.isMainThread { MainActor.assumeIsolated { self.sendBytes(data) } }
        else { DispatchQueue.main.sync { MainActor.assumeIsolated { self.sendBytes(data) } } }
    }
    nonisolated func sizeChanged(source: SwiftTerm.TerminalView, newCols: Int, newRows: Int) {
        Task { @MainActor in
            (self.terminalView as? NetTerminalView)?.gridChanged(cols: newCols, rows: newRows)
            try? await self.writer?.changeSize(cols: newCols, rows: newRows, pixelWidth: 0, pixelHeight: 0)
        }
    }
    nonisolated func setTerminalTitle(source: SwiftTerm.TerminalView, title: String) { Task { @MainActor in self.title = title } }
    nonisolated func hostCurrentDirectoryUpdate(source: SwiftTerm.TerminalView, directory: String?) {}
    nonisolated func scrolled(source: SwiftTerm.TerminalView, position: Double) {}
    nonisolated func requestOpenLink(source: SwiftTerm.TerminalView, link: String, params: [String: String]) {
        if let u = URL(string: link) { Task { @MainActor in UIApplication.shared.open(u) } }
    }
    nonisolated func bell(source: SwiftTerm.TerminalView) {
        Task { @MainActor in
            switch Vault.shared.settings.bell {
            case "None": break
            case "Sound": AudioServicesPlaySystemSound(1057)   // short system tick; silent mode mutes it
            default: UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            }
        }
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
    @Published var open: [TerminalSession] = [] {
        // "Prevent Sleeping" starts with the first session, not only after the app has been in the background.
        didSet { UIApplication.shared.isIdleTimerDisabled = Vault.shared.settings.preventSleep && !open.isEmpty }
    }
    @Published var active: TerminalSession?
    private var extraTime = UIBackgroundTaskIdentifier.invalid

    init() {
        if Platform.isMac { return }   // a Mac app keeps running in the background
        let center = NotificationCenter.default   // UIKit posts both on the main thread
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { [weak self] _ in MainActor.assumeIsolated { self?.enteredBackground() } }
        center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { [weak self] _ in MainActor.assumeIsolated { self?.enteringForeground() } }
    }

    /// iOS suspends the app soon after the user leaves it. This asks for a little more time (usually about 30 seconds),
    /// so a forwarded port can be used in another app for a moment.
    private func enteredBackground() {
        guard extraTime == .invalid, open.contains(where: { !$0.forwardIDs.isEmpty }) else { return }
        extraTime = UIApplication.shared.beginBackgroundTask(withName: "Port Forwarding") { [weak self] in MainActor.assumeIsolated { self?.endExtraTime() } }
    }
    private func endExtraTime() {
        guard extraTime != .invalid else { return }
        UIApplication.shared.endBackgroundTask(extraTime)
        extraTime = .invalid
    }
    private func enteringForeground() {
        endExtraTime()
        for s in open { Task { await s.reopenForwards() } }
    }

    func connect(_ host: Host, run command: String? = nil) {
        let s = TerminalSession(host: host)
        s.startupCommand = command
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

// MARK: - Mac text selection

/// SwiftTerm's iOS view only starts a selection after a long press, and a mouse drag scrolls
/// the view instead. On the Mac that means click-and-drag never selects, so Copy has nothing
/// to copy. This subclass adds the Mac behaviour: drag to select, then Cmd+C, Edit > Copy or
/// right-click > Copy. Double-click (word) and triple-click (line) still come from SwiftTerm.
/// When the server asks for the mouse (tmux, vim with mouse on), drags go to the server as
/// before, and Shift-drag selects locally, like Terminal.app and iTerm.
final class NetTerminalView: SwiftTerm.TerminalView {
    private var gridCols = 0
    private var gridRows = 0
    private var remoteMouse = false
    private var dragAnchor: SwiftTerm.Position?
    private var macHelper: MacSelectionHelper?

    func enableMacSelection() {
        guard Platform.isMac, macHelper == nil else { return }
        let helper = MacSelectionHelper(view: self)
        macHelper = helper
        // A Mac has no touch screen: the scroll view's own drag would only turn a mouse drag
        // into scrolling. Trackpad and wheel scrolling use scroll events, so they still work.
        panGestureRecognizer.allowedTouchTypes = []
        let drag = UIPanGestureRecognizer(target: self, action: #selector(macDrag(_:)))
        drag.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue),
                                  NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        drag.maximumNumberOfTouches = 1
        drag.delegate = helper
        addGestureRecognizer(drag)
        helper.drag = drag
        addInteraction(UIContextMenuInteraction(delegate: helper))
    }

    // MARK: Grid size and mouse mode (neither is public on the view)

    /// Called from TerminalSession's sizeChanged delegate callback whenever the grid changes.
    func gridChanged(cols: Int, rows: Int) { gridCols = cols; gridRows = rows }

    override nonisolated func mouseModeChanged(source: SwiftTerm.Terminal) {
        let on = source.mouseMode != .off
        super.mouseModeChanged(source: source)
        Task { @MainActor [weak self] in self?.remoteMouse = on }
    }

    /// true when a mouse drag should be sent to the server instead of selecting text.
    func serverWantsMouse(shift: Bool) -> Bool { remoteMouse && allowMouseReporting && !shift }

    // MARK: Copy

    /// On the Mac the selection stays after Copy, as in other Mac apps.
    override func copy(_ sender: Any?) {
        guard Platform.isMac else { return super.copy(sender) }
        if let text = getSelection(), !text.isEmpty { UIPasteboard.general.string = text }
    }

    // MARK: Drag to select

    private var cellSize: CGSize? {
        guard gridCols > 0, gridRows > 0 else { return nil }
        let f = getOptimalFrameSize()
        let size = CGSize(width: f.width / CGFloat(gridCols), height: f.height / CGFloat(gridRows))
        return size.width > 0 && size.height > 0 ? size : nil
    }

    /// The caret position (between two cells) nearest to a point in content coordinates.
    /// Rows count from the top of the scrollback, as the view's content does.
    private func caret(at p: CGPoint, cell: CGSize) -> SwiftTerm.Position {
        let col = min(gridCols, max(0, Int((p.x / cell.width).rounded())))
        let row = max(0, Int(p.y / cell.height))
        return SwiftTerm.Position(col: col, row: row)
    }

    @objc private func macDrag(_ g: UIPanGestureRecognizer) {
        guard let cell = cellSize else { return }
        let p = g.location(in: self)
        switch g.state {
        case .began:
            _ = becomeFirstResponder()
            let t = g.translation(in: self)
            dragAnchor = caret(at: CGPoint(x: p.x - t.x, y: p.y - t.y), cell: cell)
            select(to: p, cell: cell)
        case .changed:
            autoScroll(toward: p, cell: cell)
            select(to: p, cell: cell)
        case .ended:
            select(to: p, cell: cell)
            dragAnchor = nil
        default:
            dragAnchor = nil
        }
    }

    private func select(to p: CGPoint, cell: CGSize) {
        guard let a = dragAnchor else { return }
        let b = caret(at: p, cell: cell)
        if a == b { selectNone(); return }
        let aFirst = a.row < b.row || (a.row == b.row && a.col < b.col)
        setSelectionRange(start: aFirst ? a : b, end: aFirst ? b : a)
    }

    /// Dragging above or below the visible rows scrolls one row at a time.
    private func autoScroll(toward p: CGPoint, cell: CGSize) {
        let maxY = max(0, contentSize.height - bounds.height)
        if p.y < bounds.minY {
            contentOffset.y = max(0, contentOffset.y - cell.height)
        } else if p.y > bounds.maxY {
            contentOffset.y = min(maxY, contentOffset.y + cell.height)
        }
    }

    // MARK: Right-click menu

    func contextMenu() -> UIMenu {
        let copy = UIAction(title: "Copy", image: UIImage(systemName: "doc.on.doc"),
                            attributes: hasActiveSelection ? [] : .disabled) { [weak self] _ in self?.copy(nil) }
        let paste = UIAction(title: "Paste", image: UIImage(systemName: "doc.on.clipboard"),
                             attributes: UIPasteboard.general.hasStrings ? [] : .disabled) { [weak self] _ in self?.paste(nil) }
        let all = UIAction(title: "Select All", image: UIImage(systemName: "selection.pin.in.out")) { [weak self] _ in
            self?.selectAll(nil)
        }
        return UIMenu(children: [copy, paste, all])
    }
}

/// Gesture and context-menu delegate for NetTerminalView. A separate object, so the scroll
/// view stays the delegate of its own gestures.
@MainActor
private final class MacSelectionHelper: NSObject, UIGestureRecognizerDelegate, UIContextMenuInteractionDelegate {
    weak var view: NetTerminalView?
    weak var drag: UIPanGestureRecognizer?
    init(view: NetTerminalView) { self.view = view }

    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard let view else { return false }
        return !view.serverWantsMouse(shift: g.modifierFlags.contains(.shift))
    }

    /// SwiftTerm's own selection and mouse-report drags wait for ours, so one drag does one thing.
    /// Its scroll-event gestures (which have scroll types) are left alone.
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        guard g === drag, let view, other.view === view, other !== view.panGestureRecognizer,
              let pan = other as? UIPanGestureRecognizer else { return false }
        return pan.allowedScrollTypesMask.isEmpty
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard let view, !view.serverWantsMouse(shift: false) else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak view] _ in view?.contextMenu() }
    }
}
