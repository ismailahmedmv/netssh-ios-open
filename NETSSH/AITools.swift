import SwiftUI
import Citadel
import NIOCore

// MARK: - Install AI coding tools on a server
//
// From a host's menu (or the terminal's + menu / AI key) NET SSH checks the server, lets the user
// tick AI coding CLIs, then installs each one over an exec channel, streams the output, and proves the
// install with `<tool> --version`. Everything installs into the user's home folder; nothing runs with sudo.
//
// Built to last with little care:
// - Each tool installs a SET version that was tested with this app, using the tool's own documented
//   way to choose a version. Those versions stay downloadable (vendor release servers, npm, PyPI,
//   GitHub releases), so an install never changes under us.
// - After install, the tools keep themselves up to date (Claude Code, Codex, OpenCode and Antigravity
//   update themselves; Aider and Gemini CLI tell the user). So the set versions only need a bump now
//   and then, never urgently. "Update" is only offered when the server has an older version than ours,
//   so the app never downgrades a tool that already updated itself.
// - If a vendor's install script stops working and the server has Node.js, the same version is
//   installed from npm instead.
// - The catalogue is built in, not downloaded: commands that run on people's servers only change with
//   an app update.

struct AITool: Identifiable, Hashable {
    enum Method: Hashable {
        /// A vendor install script; `args` picks the version (see each tool's docs).
        case script(url: String, shell: String, args: String)
        /// An npm package installed into ~/.npm-global (no sudo needed).
        case npm(String)
        /// A Python tool installed with uv (uv itself comes from its versioned installer if missing).
        case uv(package: String, python: String, uvVersion: String)
    }

    let id: String            // also the command name on the server
    let name: String
    let maker: String
    let needs: String
    let method: Method
    /// The version this app installs, or nil when the maker offers no way to choose one.
    var version: String? = nil
    /// The same version on npm, tried when the script fails and the server has Node.js.
    var npmFallback: String? = nil
    var minNode = 0
    var more = false          // listed under "More"
    var minMemoryMB = 0

    var needsBash: Bool { if case .script(_, "bash", _) = method { return true }; return false }
    var needsNode: Bool { if case .npm = method { return true }; return false }

    private static func fetch(_ url: String, curl: Bool) -> String { curl ? "curl -fsSL \(url)" : "wget -qO- \(url)" }
    static func npmInstall(_ pkg: String) -> String { "npm install -g --prefix \"$HOME/.npm-global\" \(pkg)" }

    /// The command shown to the user and run on the server.
    func command(curl: Bool) -> String {
        switch method {
        case .script(let url, let shell, let args):
            return Self.fetch(url, curl: curl) + " | " + shell + (args.isEmpty ? "" : " -s -- " + args)
        case .npm(let pkg):
            return Self.npmInstall(pkg)
        case .uv(let pkg, let python, let uvVersion):
            return "command -v uv >/dev/null 2>&1 || " + Self.fetch("https://astral.sh/uv/\(uvVersion)/install.sh", curl: curl) +
                " | env UV_NO_MODIFY_PATH=1 sh; uv tool install --force --python \(python) --with pip \(pkg)"
        }
    }

    // Set versions and methods, checked 2026-12-26 against each tool's install docs and package registry.
    // To move to newer versions later, change the numbers here (one place) and test once.
    static let all: [AITool] = [
        AITool(id: "claude", name: "Claude Code", maker: "Anthropic", needs: "Needs a Claude Pro or Max plan, or an API key",
               method: .script(url: "https://claude.ai/install.sh", shell: "bash", args: "2.1.352"),
               version: "2.1.352", npmFallback: "@anthropic-ai/claude-code@2.1.352", minMemoryMB: 3500),
        AITool(id: "codex", name: "Codex CLI", maker: "OpenAI", needs: "Needs a ChatGPT plan or an API key",
               method: .script(url: "https://chatgpt.com/codex/install.sh", shell: "sh", args: "--release 0.180.0"),
               version: "0.180.0", npmFallback: "@openai/codex@0.180.0"),
        // Google's installer has no way to pick a version; it always installs the latest and then updates itself.
        AITool(id: "agy", name: "Antigravity CLI", maker: "Google", needs: "Replaces Gemini CLI. Needs a Google account",
               method: .script(url: "https://antigravity.google/install.sh", shell: "bash", args: "")),
        AITool(id: "opencode", name: "OpenCode", maker: "Open source", needs: "Works with many AI providers",
               method: .script(url: "https://opencode.ai/v2/install", shell: "bash", args: "--version 1.19.6"),
               version: "1.19.6", npmFallback: "opencode-ai@1.19.6"),
        // Aider's own installer always takes the latest; this is its documented uv command with a set version.
        AITool(id: "aider", name: "Aider", maker: "Open source", needs: "Needs your own API key",
               method: .uv(package: "aider-chat==0.86.2", python: "python3.12", uvVersion: "0.14.0"), version: "0.86.2"),
        AITool(id: "gemini", name: "Gemini CLI", maker: "Google", needs: "Older tool. Needs Node.js 20 or newer",
               method: .npm("@google/gemini-cli@0.74.1"), version: "0.74.1", minNode: 20, more: true),
    ]
    static func named(_ id: String) -> AITool? { all.first { $0.id == id } }

    /// The first "x.y.z" in a `--version` line, as numbers.
    static func parse(_ text: String) -> [Int]? {
        guard let r = text.range(of: #"\d+(\.\d+)+"#, options: .regularExpression) else { return nil }
        return text[r].split(separator: ".").compactMap { Int($0) }
    }
    /// True when the server's version is older than the one this app installs.
    func isNewer(than installed: String) -> Bool {
        guard let mine = version.flatMap(Self.parse), let theirs = Self.parse(installed) else { return false }
        for i in 0..<max(mine.count, theirs.count) {
            let a = i < mine.count ? mine[i] : 0, b = i < theirs.count ? theirs[i] : 0
            if a != b { return a > b }
        }
        return false
    }
}

enum AIShell {
    /// Folders the installers use, added so the checks find tools even when the exec channel's PATH is short.
    static let extraPath = "export PATH=\"$HOME/.local/bin:$HOME/.opencode/bin:$HOME/.codex/bin:$HOME/.npm-global/bin:$PATH\""

    static func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// Run with `sh -c` so the script works whatever the user's login shell is (bash, zsh, fish…).
    static func wrap(_ script: String) -> String { "sh -c " + quote(script) }

    static let checkScript = """
    \(extraPath)
    echo "OS=$(uname -s)"
    echo "ARCH=$(uname -m)"
    if [ -r /etc/os-release ]; then . /etc/os-release; echo "DISTRO=$PRETTY_NAME"; elif [ "$(uname -s)" = Darwin ]; then echo "DISTRO=macOS $(sw_vers -productVersion 2>/dev/null)"; fi
    if [ -r /proc/meminfo ]; then echo "MEM=$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo)"; else echo "MEM=$(( $(sysctl -n hw.memsize 2>/dev/null || echo 0) / 1048576 ))"; fi
    command -v curl >/dev/null 2>&1 && echo CURL=1
    command -v wget >/dev/null 2>&1 && echo WGET=1
    command -v bash >/dev/null 2>&1 && echo BASH=1
    command -v node >/dev/null 2>&1 && echo "NODE=$(node -v 2>/dev/null)"
    T=""; command -v timeout >/dev/null 2>&1 && T="timeout 15"
    for t in \(AITool.all.map { $0.id }.joined(separator: " ")); do
      if command -v "$t" >/dev/null 2>&1; then v=$($T "$t" --version 2>/dev/null </dev/null | head -n 1); echo "HAVE_$t=${v:-installed}"; fi
    done
    exit 0
    """

    /// If the vendor script left no command behind and the server has npm, install the same version from npm.
    static func npmFallback(_ tool: AITool) -> String {
        guard let pkg = tool.npmFallback else { return "" }
        return "if ! command -v \(tool.id) >/dev/null 2>&1 && command -v npm >/dev/null 2>&1; then " +
            "echo 'The install script did not work. Installing the same version from npm.'; \(AITool.npmInstall(pkg)) 2>&1; fi"
    }

    static func installScript(_ tool: AITool, curl: Bool) -> String {
        """
        \(extraPath)
        cd "$HOME"
        { \(tool.command(curl: curl)); } 2>&1
        echo "NETSSH_RC=$?"
        \(npmFallback(tool))
        T=""; command -v timeout >/dev/null 2>&1 && T="timeout 20"
        v=$($T \(tool.id) --version 2>/dev/null </dev/null | head -n 1)
        echo "NETSSH_VERSION=$v"
        p=$(command -v \(tool.id) 2>/dev/null)
        if [ -n "$p" ]; then
          d=$(dirname "$p")
          case "$d" in
            "$HOME"/*)
              rel="${d#$HOME}"
              # Add the folder to PATH in the start-up file of the user's own login shell, unless it is already there.
              case "$(basename "${SHELL:-sh}")" in
                bash) files=".bashrc .profile .bash_profile .bash_login"; rc=".bashrc"; line='export PATH="$HOME%s:$PATH"' ;;
                zsh) files=".zshrc .zprofile .zshenv"; rc=".zshrc"; line='export PATH="$HOME%s:$PATH"' ;;
                fish) files=".config/fish/config.fish"; rc=".config/fish/config.fish"; line='set -gx PATH $HOME%s $PATH'; mkdir -p "$HOME/.config/fish" ;;
                *) files=".profile"; rc=".profile"; line='export PATH="$HOME%s:$PATH"' ;;
              esac
              found=""
              for f in $files; do grep -qsF "$rel" "$HOME/$f" && found=1; done
              if [ -z "$found" ]; then
                printf "\\n# Added by NET SSH (AI tools)\\n$line\\n" "$rel" >> "$HOME/$rc"
                echo "NETSSH_PATH_ADDED=~$rel|~/$rc"
              fi;;
          esac
        fi
        exit 0
        """
    }

    // swiftlint:disable:next force_try - a constant pattern
    private static let ansi = try! NSRegularExpression(pattern: "\u{1b}\\[[0-9;?]*[ -/]*[@-~]|\u{1b}\\][^\u{07}\u{1b}]*(\u{07}|\u{1b}\\\\)|\u{1b}[()][0-9A-Za-z]|\u{1b}[=>]")
    static func stripANSI(_ s: String) -> String {
        ansi.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "")
    }
}

struct AIServerInfo {
    var os = "", arch = "", distro = "", memoryMB = 0, nodeMajor = 0, node = ""
    var curl = false, wget = false, bash = false
    var installed: [String: String] = [:]

    init(parsing text: String) {
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = String(raw)
            guard let eq = line.firstIndex(of: "=") else { continue }
            let k = String(line[..<eq]), v = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            switch k {
            case "OS": os = v
            case "ARCH": arch = v
            case "DISTRO": distro = v
            case "MEM": memoryMB = Int(v) ?? 0
            case "CURL": curl = true
            case "WGET": wget = true
            case "BASH": bash = true
            case "NODE": node = v; nodeMajor = Int(v.drop(while: { !$0.isNumber }).prefix(while: \.isNumber)) ?? 0
            default: if k.hasPrefix("HAVE_") { installed[String(k.dropFirst(5))] = v }
            }
        }
    }

    var supported: Bool { os == "Linux" || os == "Darwin" }
    var summary: String {
        var parts = [distro.isEmpty ? os : distro, arch]
        if memoryMB > 0 { parts.append(memoryMB >= 1024 ? "\(Int((Double(memoryMB) / 1024).rounded())) GB RAM" : "\(memoryMB) MB RAM") }
        parts.append(curl ? "curl found" : wget ? "wget found" : "no curl or wget")
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// Why a tool can't be installed here, or nil if it can.
    func blocker(_ t: AITool) -> String? {
        if t.needsNode {
            if node.isEmpty { return "Needs Node.js \(t.minNode) or newer (not found)" }
            if nodeMajor < t.minNode { return "Needs Node.js \(t.minNode) or newer (found \(node))" }
            return nil
        }
        if !curl && !wget { return "Needs curl or wget on the server" }
        if t.needsBash && !bash { return "Needs bash on the server (for example: apk add bash)" }
        return nil
    }
    /// An installed tool is only offered again when this app's version is newer, so nothing is downgraded.
    func canInstall(_ t: AITool) -> Bool {
        guard blocker(t) == nil else { return false }
        guard let have = installed[t.id] else { return true }
        return t.isNewer(than: have)
    }
    func warning(_ t: AITool) -> String? {
        if t.minMemoryMB > 0, memoryMB > 0, memoryMB < t.minMemoryMB { return "This server has \(memoryMB) MB RAM; \(t.name) asks for 4 GB" }
        return nil
    }
}

/// Which AI tools were found on each host, kept on this device only (not synced), so "Open With" can list them.
@MainActor
final class AIToolsMemory: ObservableObject {
    static let shared = AIToolsMemory()
    @Published private(set) var byHost: [String: [String: String]]
    private let key = "ai-tools-by-host"
    init() { byHost = UserDefaults.standard.dictionary(forKey: "ai-tools-by-host") as? [String: [String: String]] ?? [:] }

    func installed(_ host: Host) -> [AITool] {
        let have = byHost[host.id.uuidString.lowercased()] ?? [:]
        return AITool.all.filter { have[$0.id] != nil }
    }
    func set(_ host: Host, _ installed: [String: String]) {
        byHost[host.id.uuidString.lowercased()] = installed
        UserDefaults.standard.set(byHost, forKey: key)
    }
}

// MARK: - Installer (one per host, so it keeps running when the sheet is closed)

@MainActor
final class AIInstaller: ObservableObject {
    enum Phase: Equatable { case idle, checking, ready, installing, done, failed(String) }
    enum RowState: Equatable { case waiting, running, ok(String), failed(String) }

    private static var byHost: [UUID: AIInstaller] = [:]
    /// A running install is kept; otherwise each open starts fresh with a new server check.
    static func get(_ host: Host) -> AIInstaller {
        if let m = byHost[host.id], m.phase == .installing || m.phase == .checking { return m }
        let m = AIInstaller(host: host); byHost[host.id] = m; return m
    }

    let host: Host
    @Published var phase: Phase = .idle
    @Published var info: AIServerInfo?
    @Published var selected: Set<String> = []
    @Published var rows: [String: RowState] = [:]
    @Published var log: [String] = []
    @Published var notes: [String] = []

    private var client: SSHClient?
    private var owned: [SSHClient] = []
    private var partial = ""
    private var markers: [String: String] = [:]

    init(host: Host) { self.host = host }

    var busy: Bool { phase == .checking || phase == .installing }

    struct Failure: LocalizedError { let msg: String; var errorDescription: String? { msg } }

    /// Reuses the open terminal's connection when there is one; otherwise opens a new one.
    /// The host key must already be trusted, so this never needs a host key prompt.
    private func connect() async throws -> SSHClient {
        if let c = client { return c }
        if let s = Sessions.shared.open.first(where: { $0.host.id == host.id && $0.connected }), let c = s.client { client = c; return c }
        let hid = "\(host.hostname):\(host.port)"
        guard Vault.shared.knownHosts.contains(where: { $0.host == hid }) else {
            throw Failure(msg: "Connect to \(host.title) once first, so you can check and trust its host key.")
        }
        let auth = try TerminalSession.authMethod(for: host)
        let validator = TOFUValidator(hostID: hid) { _, _ in false }
        let c: SSHClient
        if let jump = Vault.shared.host(host.jumpHostID) {
            let jid = "\(jump.hostname):\(jump.port)"
            let jc = try await SSHClient.connect(host: jump.hostname, port: jump.port, authenticationMethod: try TerminalSession.authMethod(for: jump),
                                                 hostKeyValidator: .custom(TOFUValidator(hostID: jid) { _, _ in false }), reconnect: .never)
            owned.append(jc)
            c = try await jc.jump(to: SSHClientSettings(host: host.hostname, port: host.port, authenticationMethod: { auth }, hostKeyValidator: .custom(validator)))
        } else {
            c = try await SSHClient.connect(host: host.hostname, port: host.port, authenticationMethod: auth,
                                            hostKeyValidator: .custom(validator), reconnect: .never)
        }
        owned.append(c); client = c
        return c
    }

    private func disconnect() {
        let cs = owned; owned = []; client = nil
        Task { for c in cs.reversed() { try? await c.close() } }
    }

    /// Closes our own connection when the sheet goes away, unless an install is still running.
    func release() { if !busy { disconnect() } }

    func check() {
        guard !busy else { return }
        phase = .checking
        Task {
            do {
                let c = try await connect()
                let out = String(buffer: try await c.executeCommand(AIShell.wrap(AIShell.checkScript), maxResponseSize: 64 * 1024, mergeStreams: false))
                let i = AIServerInfo(parsing: out)
                info = i
                AIToolsMemory.shared.set(host, i.installed)
                // Pre-tick nothing: the user picks. Keep earlier picks that are still possible.
                selected = selected.filter { id in AITool.named(id).map { i.canInstall($0) } ?? false }
                phase = i.supported ? .ready : .failed("This server runs \(i.os.isEmpty ? "an unknown system" : i.os). AI tool install works on Linux and macOS servers.")
            } catch {
                phase = .failed(SSHError.friendly(error))
            }
            if phase != .ready { disconnect() }
        }
    }

    func toggle(_ t: AITool) {
        guard phase == .ready, info?.canInstall(t) == true else { return }
        if selected.contains(t.id) { selected.remove(t.id) } else { selected.insert(t.id) }
    }

    func install() {
        guard phase == .ready, let info, !selected.isEmpty else { return }
        let tools = AITool.all.filter { selected.contains($0.id) }
        phase = .installing; log = []; notes = []
        for t in tools { rows[t.id] = .waiting }
        Task {
            var installed = info.installed
            do {
                let c = try await connect()
                for t in tools {
                    rows[t.id] = .running
                    markers = [:]; partial = ""
                    log.append("$ " + t.command(curl: info.curl))
                    do {
                        let stream = try await c.executeCommandStream(AIShell.wrap(AIShell.installScript(t, curl: info.curl)))
                        for try await chunk in stream {
                            switch chunk { case .stdout(let b), .stderr(let b): feed(String(buffer: b)) }
                        }
                    } catch {
                        log.append("Error: \(SSHError.friendly(error))")
                    }
                    flush()
                    let v = (markers["NETSSH_VERSION"] ?? "").trimmingCharacters(in: .whitespaces)
                    if v.isEmpty {
                        rows[t.id] = .failed("Install did not finish. See the output below.")
                    } else {
                        rows[t.id] = .ok(v); installed[t.id] = v
                        log.append("$ \(t.id) --version"); log.append(v)
                    }
                    if let p = markers["NETSSH_PATH_ADDED"] {
                        let parts = p.split(separator: "|").map(String.init)
                        let file = parts.count > 1 ? parts[1] : "your shell start-up file"
                        notes.append("\(parts[0]) was not on your PATH. NET SSH added it to \(file) so `\(t.id)` works in new sessions.")
                    }
                }
                self.info?.installed = installed
                AIToolsMemory.shared.set(host, installed)
                selected = []
                phase = .done
            } catch {
                phase = .failed(SSHError.friendly(error))
            }
            disconnect()
        }
    }

    // Output arrives in chunks: split it into lines, keep only the last redraw of "\r" progress lines,
    // and pull out the NETSSH_ markers the script prints.
    private func feed(_ s: String) {
        partial += s
        while let r = partial.firstIndex(where: { $0 == "\n" || $0 == "\r\n" }) {
            let line = String(partial[..<r]); partial = String(partial[partial.index(after: r)...])
            take(line)
        }
    }
    private func flush() { if !partial.isEmpty { take(partial); partial = "" } }
    private func take(_ raw: String) {
        var line = AIShell.stripANSI(raw)
        if let cr = line.lastIndex(of: "\r") { line = String(line[line.index(after: cr)...]) }
        if line.hasPrefix("NETSSH_"), let eq = line.firstIndex(of: "=") {
            markers[String(line[..<eq])] = String(line[line.index(after: eq)...]); return
        }
        if line.trimmingCharacters(in: .whitespaces).isEmpty { return }
        log.append(line)
        if log.count > 500 { log.removeFirst(log.count - 500) }
    }
}

// MARK: - Sheet

struct AIToolsView: View {
    @EnvironmentObject var sessions: Sessions
    @Environment(\.dismiss) var dismiss
    @StateObject var model: AIInstaller
    @State var showCommand: Set<String> = []

    init(host: Host) { _model = StateObject(wrappedValue: AIInstaller.get(host)) }

    var body: some View {
        NavigationStack {
            List {
                serverSection
                if let info = model.info, info.supported {
                    Section("Coding agents") { ForEach(AITool.all.filter { !$0.more }) { row($0, info) } }
                    Section {
                        ForEach(AITool.all.filter { $0.more }) { row($0, info) }
                    } header: { Text("More") } footer: {
                        Text("Installs to your home folder (usually ~/.local/bin). Nothing runs as root. Each tool's own official install script is used.")
                    }
                }
                if !model.notes.isEmpty {
                    Section { ForEach(model.notes, id: \.self) { Label($0, systemImage: "info.circle").font(.footnote) } }
                }
                if !model.log.isEmpty { outputSection }
                if model.phase == .done { startSection }
            }
            .netBG()
            .navigationTitle("AI Tools on \(model.host.title)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(model.phase == .installing ? "Hide" : model.phase == .done ? "Done" : "Cancel") { dismiss() }
                }
            }
            .safeAreaInset(edge: .bottom) { bottomBar }
        }
        .onAppear { if model.phase == .idle { model.check() } }
        .onDisappear { model.release() }
    }

    @ViewBuilder var serverSection: some View {
        Section {
            switch model.phase {
            case .idle, .checking:
                HStack(spacing: 10) { ProgressView(); Text("Checking the server…").foregroundStyle(.secondary) }
            case .failed(let msg):
                VStack(alignment: .leading, spacing: 8) {
                    Label(msg, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Button("Try Again") { model.check() }
                }
            default:
                if let info = model.info { Label(info.summary, systemImage: "checkmark.circle.fill").font(.footnote).foregroundStyle(.secondary) }
            }
        }
    }

    func row(_ t: AITool, _ info: AIServerInfo) -> some View {
        let blocker = info.blocker(t)
        let have = info.installed[t.id]
        let state = model.rows[t.id]
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 12) {
                statusIcon(t, have: have, state: state, blocked: blocker != nil).frame(width: 24, height: 24)
                VStack(alignment: .leading, spacing: 3) {
                    HStack { Text(t.name).font(.body.weight(.semibold)); Spacer(); Text(t.maker).font(.caption).foregroundStyle(.secondary) }
                    if case .ok(let v)? = state { Text("Installed · \(v)").font(.caption).foregroundStyle(.green) }
                    else if case .failed(let m)? = state { Text(m).font(.caption).foregroundStyle(.red) }
                    else if state == .running { Text("Installing…").font(.caption).foregroundStyle(.secondary) }
                    else if state == .waiting { Text("Waiting…").font(.caption).foregroundStyle(.secondary) }
                    else if let have { Text("Installed · \(have)").font(.caption).foregroundStyle(.green) }
                    Text(blocker ?? t.needs).font(.caption).foregroundStyle(blocker == nil ? SwiftUI.Color.secondary : SwiftUI.Color.orange)
                    if let w = info.warning(t) { Text(w).font(.caption).foregroundStyle(.orange) }
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { model.toggle(t) }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(model.selected.contains(t.id) ? [.isButton, .isSelected] : .isButton)
            .accessibilityHint(have == nil ? "Select to install" : "Select to update")
            HStack {
                Button(showCommand.contains(t.id) ? "Hide command" : "Show command") {
                    if showCommand.contains(t.id) { showCommand.remove(t.id) } else { showCommand.insert(t.id) }
                }
                .font(.caption).buttonStyle(.borderless)
                if have != nil, model.phase == .ready, info.canInstall(t) {
                    Spacer()
                    Button(model.selected.contains(t.id) ? "Will update" : "Update") { model.toggle(t) }.font(.caption.weight(.semibold)).buttonStyle(.borderless)
                }
            }.padding(.leading, 36)
            if showCommand.contains(t.id) {
                Text(t.command(curl: info.curl)).font(.caption.monospaced()).textSelection(.enabled)
                    .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                    .background(SwiftUI.Color(uiColor: .tertiarySystemFill), in: .rect(cornerRadius: 6)).padding(.leading, 36)
            }
        }
        .padding(.vertical, 2)
        .glassRow()
    }

    @ViewBuilder func statusIcon(_ t: AITool, have: String?, state: AIInstaller.RowState?, blocked: Bool) -> some View {
        switch state {
        case .running?: ProgressView()
        case .ok?: Image(systemName: "checkmark.circle.fill").font(.title3).foregroundStyle(.green)
        case .failed?: Image(systemName: "xmark.circle.fill").font(.title3).foregroundStyle(.red)
        case .waiting?: Image(systemName: "clock").font(.title3).foregroundStyle(.secondary)
        case nil:
            if model.selected.contains(t.id) { Image(systemName: "checkmark.circle.fill").font(.title3).foregroundStyle(.tint) }
            else if have != nil { Image(systemName: "checkmark.seal.fill").font(.title3).foregroundStyle(.green) }
            else { Image(systemName: "circle").font(.title3).foregroundStyle(blocked ? HierarchicalShapeStyle.tertiary : HierarchicalShapeStyle.secondary) }
        }
    }

    var outputSection: some View {
        Section {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 1) {
                        ForEach(Array(model.log.enumerated()), id: \.offset) { i, l in
                            Text(l).font(.caption2.monospaced()).foregroundStyle(l.hasPrefix("$ ") ? NetTheme.accent : SwiftUI.Color(white: 0.85)).id(i)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }
                .frame(height: 200)
                .onChange(of: model.log.count) { _, n in proxy.scrollTo(n - 1, anchor: .bottom) }
            }
            .padding(8)
            .background(SwiftUI.Color(red: 0.08, green: 0.09, blue: 0.12), in: .rect(cornerRadius: 8))
            .listRowInsets(EdgeInsets(top: 6, leading: 8, bottom: 6, trailing: 8))
        } header: {
            HStack { Text("Output"); Spacer(); Button("Copy") { UIPasteboard.general.string = model.log.joined(separator: "\n") }.font(.caption).textCase(nil) }
        }
    }

    @ViewBuilder var startSection: some View {
        let ready = AITool.all.filter { model.info?.installed[$0.id] != nil }
        if !ready.isEmpty {
            Section {
                ForEach(ready) { t in
                    Button { dismiss(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { sessions.connect(model.host, run: t.id) } } label: {
                        Label("Start \(t.name)", systemImage: "play.fill")
                    }
                }
            } footer: { Text("Opens a new terminal tab and runs the tool. If it shows a sign-in link, NET SSH offers to open it for you.") }
        }
    }

    @ViewBuilder var bottomBar: some View {
        if model.phase == .installing {
            Button { dismiss() } label: { Text("Keep Running in Background").frame(maxWidth: .infinity).frame(height: 30) }
                .buttonStyle(.bordered)
                .padding(.horizontal).padding(.vertical, 10).background(.bar)
        } else if model.phase == .ready {
            let n = model.selected.count
            Button { model.install() } label: {
                Text(n == 0 ? "Pick Tools to Install" : n == 1 ? "Install 1 Tool" : "Install \(n) Tools").font(.headline).frame(maxWidth: .infinity).frame(height: 34)
            }
            .buttonStyle(.borderedProminent).disabled(n == 0)
            .padding(.horizontal).padding(.vertical, 10).background(.bar)
        }
    }
}

// MARK: - "Open With" for a host

/// Menu items that connect to a host and start an installed AI tool, optionally in a folder.
struct AIOpenWithMenu: View {
    let host: Host
    @Binding var folderFor: AIFolderRequest?
    @EnvironmentObject var sessions: Sessions
    @ObservedObject var memory = AIToolsMemory.shared

    var body: some View {
        let tools = memory.installed(host)
        if !tools.isEmpty {
            Menu {
                ForEach(tools) { t in Button(t.name) { sessions.connect(host, run: t.id) } }
                Divider()
                ForEach(tools) { t in Button("\(t.name) in Folder…") { folderFor = AIFolderRequest(host: host, tool: t) } }
            } label: { Label("Open With", systemImage: "apple.terminal") }
        }
    }
}

struct AIFolderRequest: Identifiable {
    let id = UUID()
    let host: Host
    let tool: AITool
    /// `cd` into the folder (keeping a leading ~ working), then start the tool.
    func command(_ folder: String) -> String {
        let f = folder.trimmingCharacters(in: .whitespaces)
        if f.isEmpty { return tool.id }
        if f == "~" { return "cd && \(tool.id)" }
        if f.hasPrefix("~/") { return "cd \"$HOME\"/\(AIShell.quote(String(f.dropFirst(2)))) && \(tool.id)" }
        return "cd \(AIShell.quote(f)) && \(tool.id)"
    }
}

/// Asks for the project folder, then connects and starts the tool there.
struct AIFolderPrompt: ViewModifier {
    @Binding var request: AIFolderRequest?
    @State var folder = "~/"
    @EnvironmentObject var sessions: Sessions
    func body(content: Content) -> some View {
        content.alert("Start \(request?.tool.name ?? "") in Folder", isPresented: Binding(get: { request != nil }, set: { if !$0 { request = nil } })) {
            TextField("~/my-project", text: $folder).textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("Start") { if let r = request { sessions.connect(r.host, run: r.command(folder)) }; request = nil }
            Button("Cancel", role: .cancel) { request = nil }
        } message: { Text("NET SSH connects to \(request?.host.title ?? "the server"), goes to this folder and starts the tool.") }
    }
}

// MARK: - Sign-in link banner (terminal)

/// Servers have no browser, so AI tools print a sign-in link. When one appears in the terminal,
/// this offers to open it on the device and to paste the code back.
struct SignInBanner: View {
    @ObservedObject var session: TerminalSession
    var body: some View {
        if let link = session.signInLink {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "person.badge.key.fill").font(.title3).foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Sign-in link found").font(.subheadline.weight(.semibold))
                        Text(link.host ?? link.absoluteString).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        Text("Open it and sign in. If the page shows a code, copy it and tap Paste Code.").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Button { session.dismissSignInLink() } label: { Image(systemName: "xmark").font(.caption.weight(.bold)).frame(width: 28, height: 28) }
                        .accessibilityLabel("Dismiss")
                }
                HStack(spacing: 8) {
                    Button { UIApplication.shared.open(link) } label: { Text("Open Link").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent)
                    Button {
                        if let code = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines), !code.isEmpty {
                            session.send(text: code + "\r"); session.dismissSignInLink()
                        }
                    } label: { Text("Paste Code").frame(maxWidth: .infinity) }.buttonStyle(.bordered)
                }
            }
            .padding(14)
            .background(.regularMaterial, in: .rect(cornerRadius: 16))
            .environment(\.colorScheme, .light)
            .padding(12)
            .frame(maxWidth: 480)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

enum SignInLinkScanner {
    /// Hosts that the AI tools use for sign-in pages.
    static let hosts = ["claude.ai", "claude.com", "anthropic.com", "auth.openai.com", "chatgpt.com", "openai.com",
                        "accounts.google.com", "antigravity.google", "opencode.ai", "github.com"]
    static let hints = ["oauth", "authorize", "device", "login", "signin", "sign-in", "auth"]
    // swiftlint:disable:next force_try - a constant pattern
    private static let osc8 = try! NSRegularExpression(pattern: "\u{1b}\\]8;[^;\u{07}\u{1b}]*;([^\u{07}\u{1b}]+)")
    // swiftlint:disable:next force_try - a constant pattern
    private static let url = try! NSRegularExpression(pattern: "https://[^\\s\"'<>\u{1b}]+")

    /// Finds the last sign-in URL in recent terminal output. Long URLs are often hard-wrapped by the
    /// tool at the terminal width, so a full-width line that ends inside a URL is joined to the next.
    static func find(in text: String, columns: Int) -> URL? {
        var found: [String] = []
        let ns = text as NSString
        for m in osc8.matches(in: text, range: NSRange(location: 0, length: ns.length)) { found.append(ns.substring(with: m.range(at: 1))) }
        let lines = AIShell.stripANSI(text).replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var joined: [String] = []
        var prevRaw = ""
        for l in lines {
            // Join when the previous screen line was full width and ended inside a URL (no space after "https://").
            let tail = prevRaw.split(separator: " ", omittingEmptySubsequences: false).last.map(String.init) ?? ""
            let wrapsURL = prevRaw.count >= max(columns - 2, 20) && (tail.contains("https://") || (!prevRaw.contains(" ") && joined.last?.contains("https://") == true))
            if wrapsURL, !joined.isEmpty, let first = l.first, !first.isWhitespace {
                joined[joined.count - 1] += l
            } else { joined.append(l) }
            prevRaw = l
        }
        let flat = joined.joined(separator: "\n")
        let fns = flat as NSString
        for m in url.matches(in: flat, range: NSRange(location: 0, length: fns.length)) { found.append(fns.substring(with: m.range)) }
        for s in found.reversed() {
            let trimmed = s.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:)]}"))
            guard let u = URL(string: trimmed), let h = u.host?.lowercased() else { continue }
            guard hosts.contains(where: { h == $0 || h.hasSuffix("." + $0) }) else { continue }
            let tail = (u.path + "?" + (u.query ?? "")).lowercased()
            if hints.contains(where: { tail.contains($0) }) { return u }
        }
        return nil
    }
}
