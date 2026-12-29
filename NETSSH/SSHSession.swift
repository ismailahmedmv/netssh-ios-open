import Foundation
import SwiftUI
import UIKit
import AudioToolbox
import Citadel
import Crypto
import NIOCore
import NIOSSH
import SwiftTerm

// MARK: - Terminal session

@MainActor
final class TerminalSession: NSObject, ObservableObject, Identifiable, TerminalViewDelegate {
    let id = UUID()
    /// As it was saved when the last connection was started.
    @Published private(set) var host: Host
    @Published var status: String = "Connecting…"
    @Published var title: String = ""
    @Published var connected = false
    /// Why it isn't connected; nil while it is, and while connecting.
    @Published private(set) var end: SessionEnd?
    /// The server refused a key sign-in; the terminal then offers "Add Key to Server".
    @Published private(set) var keyRefused = false
    @Published var log: [String] = []
    /// "Trust this server?" and the password question.
    let questions = ConnectQuestions()
    private lazy var signIn = SignIn(store: Vault.shared, asker: questions.asker { [weak self] in self?.say($0) })
    /// Waiting for Face ID / passcode before it can be shown again (see SessionLock.swift).
    @Published var locked = false { didSet { (terminalView as? NetTerminalView)?.takesTyping = !locked } }
    /// When the session last went out of view; nil while it is on screen.
    /// On a clock that the user can't set and that goes on while the device sleeps.
    var hiddenSince: ContinuousClock.Instant?
    /// A sign-in link an AI tool printed (see SignInBanner).
    @Published var signInLink: URL?
    /// A link whose address the server hid behind other text. It opens after the user has seen it.
    @Published var linkToOpen: URL?
    /// Text the server wants to put on the clipboard, while the user is asked.
    @Published var textToCopy: String?
    /// Text the user wants to paste that would run line by line.
    @Published var textToPaste: String?
    /// The answer for this session. nil: not asked yet.
    private var mayCopy: Bool?
    func answerCopy(_ text: String, allow: Bool) {
        if allow { UIPasteboard.general.string = text }
        mayCopy = allow; textToCopy = nil
    }
    /// A command typed into the shell once it is ready, e.g. `claude` from "Open With".
    var startupCommand: String?
    private var outputTail: [UInt8] = []
    private var scanWaiting = false
    private var dismissedLinks: Set<String> = []

    let terminalView: SwiftTerm.TerminalView
    private(set) var client: SSHClient?
    private var writer: TTYStdinWriter?
    private var started = Date()
    /// The connection to the jump host that `client` runs through, if there is one.
    private var jumpClient: SSHClient?
    /// Set when the user closes the session, so a connection that is still being set up is dropped too.
    private var closed = false
    /// From the start of a connection until it has ended.
    private var running = false
    /// Coming back to the app is being handled.
    private var returning = false
    /// Connecting again without being asked.
    private var automatic = false
    /// The last failure needs the user, so it isn't tried again on its own.
    private var refused = false
    /// The user cancelled a question of the last try, so it isn't asked again on its own.
    private var cancelled = false
    /// How the connection before this one ended.
    private var lastEnd: SessionEnd?
    /// Translates text for a host whose charset isn't UTF-8.
    private var charset: HostCharset?
    private var scrollback: Int?
    private var keepAlive: KeepAlive?
    private var keepAliveTask: Task<Void, Never>?
    private var stoppedAnswering = false
    /// The shell ended on its own, so the connection wasn't lost.
    private var shellEnded = false
    private var stopping: Task<Void, Never>?
    private var forwards: [RunningForward] = []
    /// The Port Forwarding rules this session runs or is starting.
    private(set) var forwardIDs: Set<UUID> = []

    init(host: Host) {
        self.host = host
        self.charset = HostCharset(host.charset)
        // A steady block cursor from the start, so no blinking is ever started.
        let tv = NetTerminalView(frame: CGRect(x: 0, y: 0, width: 400, height: 600), options: TerminalOptions(cursorStyle: .steadyBlock))
        self.terminalView = tv
        super.init()
        tv.enableMacSelection()
        terminalView.terminalDelegate = self
        tv.askToPaste = { [weak self] in self?.textToPaste = $0 }
        terminalView.inputAccessoryView = UIView(frame: .zero)   // NET SSH draws its own key bar
        terminalView.focusEffect = nil   // no blue focus ring over the text on Mac and iPad keyboards
        applyAppearance()
    }

    /// The text size while two fingers change it. nil: the size from Settings.
    var zoomSize: Double?
    private var fontSize: CGFloat?
    func zoom(to size: Double) {
        guard size != zoomSize else { return }
        zoomSize = size
        applyAppearance()
    }

    func applyAppearance() {
        let s = Vault.shared.settings
        let size = CGFloat(zoomSize ?? s.fontSize)
        // Only when it changes: a new font makes the terminal measure everything again and drops the selection.
        if fontSize != size { fontSize = size; terminalView.font = UIFont.monospacedSystemFont(ofSize: size, weight: .regular) }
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

    /// "Ask for Face ID to open" as the host form saved it.
    func mark(_ on: Bool) { host.askToOpen = on }

    func start() {
        guard !running, !closed else { return }
        running = true
        Task { await run() }
    }

    /// Connects again in the same terminal, with the host as it is saved now. The text on screen stays.
    /// Not while it is locked: it would sign in with a password that only the owner typed, and run what the host starts with now.
    func reconnect() {
        guard !running, !closed, !needsUnlock else { return }
        let marked = host.askToOpen == true
        host = Vault.shared.host(host.id) ?? host
        if marked { host.askToOpen = true }   // only the owner takes it off, see mark(_:)
        charset = HostCharset(host.charset)
        lastEnd = end; end = nil; keyRefused = false; stoppedAnswering = false; log = []; title = ""; dismissSignInLink()
        cancelled = false; mayCopy = nil
        // A full-screen program that was cut off can't put the terminal back to normal itself. Leaving its screen also puts the
        // cursor back to where it was last saved, so it is saved first, or the new text lands on top of the old.
        terminalView.feed(text: "\u{1b}7\u{1b}[?1049l\u{1b}[?1000l\u{1b}[?1002l\u{1b}[?1003l\u{1b}[?1006l\u{1b}[?2004l\u{1b}[?1l\u{1b}>\u{1b}[?25h\u{1b}7\u{1b}[r\u{1b}8\u{1b}[0m\u{1b}[2 q\r\n")
        start()
    }

    /// The user is back in the app. iOS pauses NET SSH soon after they leave it, and the connection may be gone by now.
    /// `paused`: the app or the Mac was asleep, so an open connection is checked too.
    func returned(paused: Bool) async {
        guard !returning else { return }
        returning = true; defer { returning = false }
        if connected {
            guard paused else { return }
            // Long enough for Wi-Fi to come back. A connection that is already closed says so at once.
            if await keepAlive?.answers(within: .seconds(10)) ?? true { await reopenForwards(); return }
            if connected { stoppedAnswering = true; closeClients() }
            for _ in 0..<50 where running { try? await Task.sleep(for: .milliseconds(100)) }
        }
        // Not when it would have to ask for a password: then the Reconnect button stays. The network may need a moment, so it tries three times.
        for wait in [0, 2, 5] {
            try? await Task.sleep(for: .seconds(wait))
            guard end?.kind == .lost, !cancelled, !needsUnlock, signIn.hasLogin(for: Vault.shared.host(host.id) ?? host) else { return }
            automatic = true; defer { automatic = false }
            reconnect()
            while running, !connected { try? await Task.sleep(for: .milliseconds(200)) }
        }
    }

    private func say(_ s: String) { log.append(s); status = s }

    private func run() async {
        await stopping?.value   // the ports of the last connection
        refused = false
        do {
            say("Resolving \(host.hostname)")
            let (client, jump) = try await signIn.connect(to: host)
            self.client = client; jumpClient = jump
            if let i = Vault.shared.hosts.firstIndex(where: { $0.id == host.id }) { Vault.shared.hosts[i].lastConnected = Date() }
            say("Authenticated")
            applyAppearance()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.applyAppearance() }
            connected = true
            started = Date()
            startKeepAlive(client)
            startForwards()
            shellEnded = false
            var problem: Error?
            do { try await shell(client) } catch { problem = error }
            finish(.after(Date().timeIntervalSince(started), ended: shellEnded, silent: stoppedAnswering, up: client.isConnected, error: problem))
        } catch is SignIn.Cancelled {
            running = false; cancelled = true
            // Back to what was there before the question: the last connection's text, or nothing.
            if closed { return }
            if let lastEnd { end = lastEnd; status = lastEnd.title } else { Sessions.shared.close(self) }
        } catch {
            if case SSHError.keyRefused = error { keyRefused = true }
            switch error { case SSHError.keyRefused, SSHError.hostKeyChanged, SSHError.rejected, SSHError.jump, SSHError.badKey, SSHError.jumpHostGone: refused = true; default: break }
            // It was connected before, so for the user it is still a lost connection.
            finish(automatic && !refused ? SessionEnd(kind: .lost, message: SSHError.friendly(error)) : .failed(error))
        }
    }

    /// Opens the shell and shows its output until it ends.
    private func shell(_ client: SSHClient) async throws {
        let term = terminalView.terminalDimensions
        let pty = SSHChannelRequestEvent.PseudoTerminalRequest(
            wantReply: true, term: Vault.shared.settings.emulation,
            terminalCharacterWidth: term.cols, terminalRowHeight: term.rows,
            terminalPixelWidth: 0, terminalPixelHeight: 0, terminalModes: .init([:]))
        let env = host.env.map { SSHChannelRequestEvent.EnvironmentRequest(wantReply: false, name: $0.key, value: $0.value) }
        let startupCommand = self.startupCommand
        try await client.withPTY(pty, environment: env) { inbound, outbound in
            let now = await MainActor.run { self.writer = outbound; return self.terminalView.terminalDimensions }
            // The window may have changed while the shell was opening.
            if now.cols != term.cols || now.rows != term.rows { try? await outbound.changeSize(cols: now.cols, rows: now.rows, pixelWidth: 0, pixelHeight: 0) }
            if let snip = Vault.shared.snippet(self.host.startupSnippetID), snip.variables.isEmpty {
                let line = Array((snip.script + "\n").utf8)
                try await outbound.write(ByteBuffer(bytes: self.charset?.encode(line) ?? line))
            }
            if let cmd = startupCommand {
                let line = Array((cmd + "\n").utf8)
                try await outbound.write(ByteBuffer(bytes: self.charset?.encode(line) ?? line))
            }
            try await inbound.untilShellEnds { buf in
                let bytes = Array(buf.readableBytesView)
                await MainActor.run {
                    let text = self.charset?.decode(bytes) ?? bytes
                    self.terminalView.feed(byteArray: text[...])
                    self.scanForSignIn(text)
                }
            }
            await MainActor.run { self.shellEnded = true }
        }
    }

    private func startKeepAlive(_ client: SSHClient) {
        keepAliveTask = Task { [weak self] in
            do {
                let k = try await KeepAlive.on(client)
                self?.keepAlive = k
                try await k.run { await MainActor.run { Duration.seconds(Vault.shared.settings.keepAlive) } }
            } catch { return }
            guard let self, self.client === client, connected else { return }
            stoppedAnswering = true
            closeClients()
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
        guard let client else { return }
        forwardIDs.insert(rule.id)
        Task {
            /// Still the connection this rule was started for.
            var live: Bool { self.live && self.client === client }
            do {
                forwards.append(try await RunningForward.start(rule, over: client))
                if live, announce { note("Forwarding \(rule.summary(host: host.title))") }
            } catch {
                if live {
                    forwardIDs.remove(rule.id)
                    note("Port forwarding \(rule.label.isEmpty ? rule.summary(host: host.title) : rule.label): \(error.localizedDescription)", color: 31)
                } else { handOver(rule) }
            }
            if live { return }
            stopForwards()   // the session ended while the port was being opened
            await stopping?.value
            if self.live, rule.isOn { startForward(rule, announce: false) }   // and is connected again by now
        }
    }

    private func stopForwards() {
        let old = forwards, before = stopping
        forwards = []
        stopping = Task { await before?.value; for f in old { await f.stop(); handOver(f.rule) } }
    }

    /// Lets go of a rule. Another open session to this host takes it over, so closing one of two doesn't end it.
    private func handOver(_ ran: PortForward) {
        let id = ran.id
        forwardIDs.remove(id)
        guard let other = Sessions.shared.open.first(where: { $0 !== self && $0.live && $0.host.id == host.id }),
              let rule = Vault.shared.forwards.first(where: { $0.id == id && $0.hostID == host.id && $0.isOn }),
              rule == ran || !other.needsUnlock else { return }   // a locked session starts nothing that was changed meanwhile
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

    private func finish(_ e: SessionEnd) {
        if connected {
            Vault.shared.logs.insert(SessionLog(hostTitle: host.title, user: host.username, duration: Date().timeIntervalSince(started)), at: 0)
            if Vault.shared.logs.count > 500 { Vault.shared.logs.removeLast(Vault.shared.logs.count - 500) }   // they are saved with every change
        }
        connected = false
        writer = nil
        closeClients()
        end = e
        running = false
        status = e.kind == .failed ? e.message : e.title
        if automatic { return }
        terminalView.feed(text: "\r\n\u{1b}[33m[\(e.title). \(e.message)]\u{1b}[0m\r\n")
    }

    /// Keeps the last few KB of output and looks for an AI tool's sign-in link in it.
    private func scanForSignIn(_ bytes: [UInt8]) {
        outputTail += bytes.suffix(8000)
        if outputTail.count > 16_000 { outputTail.removeFirst(outputTail.count - 8000) }
        // A few times a second is enough. Looking at every piece made a lot of output slow.
        guard !scanWaiting else { return }
        scanWaiting = true
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            self?.scanWaiting = false
            self?.lookForSignIn()
        }
    }

    private func lookForSignIn() {
        let text = String(decoding: outputTail, as: UTF8.self)
        guard text.contains("https://") else { return }
        let link = SignInLinkScanner.find(in: text, columns: terminalView.terminalDimensions.cols)
        if let link, link != signInLink, !dismissedLinks.contains(link.absoluteString) { signInLink = link }
    }

    func dismissSignInLink() {
        if let l = signInLink { dismissedLinks.insert(l.absoluteString) }
        signInLink = nil
        outputTail = []
    }

    func disconnect() {
        closed = true
        signIn.cancel()
        questions.close()   // a question nobody can see any more would wait forever
        closeClients()
    }

    /// Closes the connection first, then the jump host it runs through.
    private func closeClients() {
        keepAliveTask?.cancel()
        keepAlive = nil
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
    nonisolated func requestOpenLink(source: SwiftTerm.TerminalView, request: TerminalLinkRequest) {
        guard let u = ServerText.link(request.link) else { return }
        let hidden = request.isExplicit   // the address is behind other text, so it is shown first
        Task { @MainActor in if hidden { self.linkToOpen = u } else { UIApplication.shared.open(u) } }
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
        guard let s = String(data: content, encoding: .utf8), !s.isEmpty else { return }
        Task { @MainActor in
            switch self.mayCopy {
            case true?: UIPasteboard.general.string = s
            case false?: break
            case nil: self.textToCopy = s   // asks once; the newest text counts
            }
        }
    }
    nonisolated func iTermContent(source: SwiftTerm.TerminalView, content: ArraySlice<UInt8>) {}
    nonisolated func rangeChanged(source: SwiftTerm.TerminalView, startY: Int, endY: Int) {}
}

// MARK: - What a server asks for

/// Decides about text that comes from a server or goes to it.
enum ServerText {
    /// The address behind a link in the terminal, or nil when NET SSH doesn't open that kind.
    static func link(_ text: String) -> URL? {
        guard let u = URL(string: text), let kind = u.scheme?.lowercased() else { return nil }
        switch kind {
        case "https", "http": return u.host?.isEmpty == false ? u : nil
        case "mailto": return u
        default: return nil
        }
    }
    static func runsRightAway(_ text: String) -> Bool { text.contains(where: \.isNewline) }
    /// The start of a long text, for a question about it.
    static func preview(_ text: String) -> String {
        guard text.count > 300 else { return text }
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count
        return text.prefix(300) + "…\n(\(text.count) characters, \(counted(lines, "line", "lines")) in total)"
    }
}

/// The questions before a server's link is opened, its text is copied, or several lines are pasted.
struct ServerRequests: ViewModifier {
    @ObservedObject var session: TerminalSession
    /// Nothing is asked over a locked session.
    private func shown<T>(_ value: ReferenceWritableKeyPath<TerminalSession, T?>) -> Binding<Bool> {
        Binding(get: { !session.locked && session[keyPath: value] != nil }, set: { if !$0, !session.locked { session[keyPath: value] = nil } })
    }
    func body(content: Content) -> some View {
        content
            .alert("Open this link?", isPresented: shown(\.linkToOpen), presenting: session.linkToOpen) { u in
                Button("Open") { UIApplication.shared.open(u) }
                Button("Cancel", role: .cancel) {}
            } message: { u in Text(ServerText.preview(u.absoluteString)) }
            .alert("Let \(session.host.title) copy to your clipboard?", isPresented: shown(\.textToCopy), presenting: session.textToCopy) { t in
                Button("Allow in This Session") { session.answerCopy(t, allow: true) }
                // Return means no: the question can come while the user is typing.
                Button("Don't Allow", role: .cancel) { session.answerCopy(t, allow: false) }.keyboardShortcut(.defaultAction)
            } message: { t in Text("It wants to copy:\n\(ServerText.preview(t))") }
            .alert("Paste several lines?", isPresented: shown(\.textToPaste), presenting: session.textToPaste) { t in
                Button("Paste") { session.terminalView.pasteText(t) }
                Button("Cancel", role: .cancel) {}
            } message: { t in Text("The server may run each line right away.\n\(ServerText.preview(t))") }
    }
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
        let center = NotificationCenter.default   // UIKit posts these on the main thread
        if Platform.isMac {
            // A Mac app keeps running in the background, but the Mac may have slept.
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil) { [weak self] _ in MainActor.assumeIsolated { self?.macBecameActive() } }
            return
        }
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { [weak self] _ in MainActor.assumeIsolated { self?.enteredBackground() } }
        center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { [weak self] _ in MainActor.assumeIsolated { self?.enteringForeground() } }
    }

    /// iOS suspends the app soon after the user leaves it. This asks for a little more time (usually about 30 seconds),
    /// so a short look at another app doesn't cost the connection, and a forwarded port can be used there for a moment.
    private func enteredBackground() {
        guard extraTime == .invalid, open.contains(where: \.connected) else { return }
        extraTime = UIApplication.shared.beginBackgroundTask(withName: "Open sessions") { [weak self] in MainActor.assumeIsolated { self?.endExtraTime() } }
    }
    private func endExtraTime() {
        guard extraTime != .invalid else { return }
        UIApplication.shared.endBackgroundTask(extraTime)
        extraTime = .invalid
    }
    private func enteringForeground() {
        endExtraTime()
        for s in open { Task { await s.returned(paused: true) } }
    }
    private var lastActive = (date: Date(), awake: ProcessInfo.processInfo.systemUptime)
    private func macBecameActive() {
        // systemUptime stands still while the Mac sleeps.
        let now = (date: Date(), awake: ProcessInfo.processInfo.systemUptime)
        let slept = now.date.timeIntervalSince(lastActive.date) - (now.awake - lastActive.awake)
        lastActive = now
        for s in open { Task { await s.returned(paused: slept > 30) } }
    }

    func connect(_ host: Host, run command: String? = nil) {
        // A session to this host that has ended is used again, so dead ones don't pile up.
        if command == nil, let old = open.first(where: { $0.host.id == host.id && $0.end != nil && $0.startupCommand == nil }) { active = old; old.reconnect(); return }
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

    /// false while the session is locked, so a hardware keyboard can't reach it either.
    var takesTyping = true
    override var canBecomeFirstResponder: Bool { takesTyping && super.canBecomeFirstResponder }

    // MARK: Paste

    /// Asks about text that would run right away.
    var askToPaste: ((String) -> Void)?

    /// With bracketed paste the shell knows that it is a paste and waits. Without it, each line runs as it arrives.
    override func paste(_ sender: Any?) {
        if terminalStateSnapshot().bracketedPasteMode { return super.paste(sender) }
        guard let text = UIPasteboard.general.string else { return }
        if let askToPaste, ServerText.runsRightAway(text) { askToPaste(text) } else { pasteText(text) }
    }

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
