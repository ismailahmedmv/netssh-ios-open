import Citadel
import Foundation
import NIOCore
import NIOSSH

// Signing in to a server: the jump host, the question about a server that isn't known yet, and the question for a password
// when none is saved or the saved one is refused. No screens here, so ConnectionTests can run it against a real server.

/// How to sign in, as saved in the vault or as typed.
enum Login {
    case password(String), key(KeyTools.Private)
    var isPassword: Bool { if case .password = self { true } else { false } }
}

/// "First time connecting to this server. Trust it?"
struct HostKeyQuestion: Equatable { let address: String, type: String, fingerprint: String }
/// `refused`: the server didn't take the last password. It is wrong, or this server takes no passwords; the library can't tell which.
struct PasswordQuestion: Equatable { let user: String, address: String, refused: Bool }
struct PasswordAnswer { let password: String, remember: Bool }

/// What signing in needs from the vault.
@MainActor protocol SignInStore: AnyObject {
    /// The fingerprint saved for "address:port", or nil if the server isn't known yet.
    func savedHostKey(_ id: String) -> String?
    func saveHostKey(_ id: String, type: String, fingerprint: String)
    /// The host this one is reached through. Throws when it has been deleted, because connecting around it would be wrong.
    func jumpHost(of host: Host) throws -> Host?
    func userName(for host: Host) -> String
    /// nil when no password and no key is saved.
    func login(for host: Host) throws -> Login?
    /// Saves a password the user asked to remember.
    func remember(_ password: String, for host: Host)
}

@MainActor final class SignIn {
    /// Where the questions go. They wait for the user, so they are asked before a connection is opened: a login gets 10 seconds.
    struct Asker {
        var say: @MainActor (String) -> Void
        var trust: @MainActor (HostKeyQuestion) async -> Bool
        /// nil: the user cancelled.
        var password: @MainActor (PasswordQuestion) async -> PasswordAnswer?
    }
    private let store: SignInStore
    private let asker: Asker
    /// Typed passwords that worked, so connecting again doesn't ask again. They are only in memory and go with `cancel()`.
    /// `made`: what the host looked like then. A host that was edited since starts with what is saved now.
    private var typed: [UUID: (password: String, made: String)] = [:]
    private func look(_ h: Host) -> String {
        let saved: String
        switch try? store.login(for: h) {
        case .password(let p): saved = "password " + p
        case .key(let k): saved = k.publicLine
        case nil: saved = ""
        }
        // Also the way to it and the known keys: a typed password only goes where it went before.
        let way = [h] + [(try? store.jumpHost(of: h)) ?? nil].compactMap { $0 }
        return "\(store.userName(for: h)) \(saved) " + way.map { "\(Self.id($0)) \(store.savedHostKey(Self.id($0)) ?? "")" }.joined(separator: " via ")
    }
    private func typedPassword(_ h: Host) -> String? {
        guard let t = typed[h.id] else { return nil }
        if t.made == look(h) { return t.password }
        typed[h.id] = nil
        return nil
    }
    private var closed = false

    init(store: SignInStore, asker: Asker) { self.store = store; self.asker = asker }

    /// Whether signing in would work without asking for a password. False also when the saved key can't be read.
    func hasLogin(for host: Host) -> Bool {
        guard let jump = try? store.jumpHost(of: host) else { return has(host) }
        return has(jump) && has(host)
    }
    private func has(_ h: Host) -> Bool { typedPassword(h) != nil || (try? store.login(for: h)) != nil }

    /// Stops the work as soon as possible and forgets the typed passwords.
    func cancel() { closed = true; typed = [:] }

    /// The connection to `host`, and the one to its jump host if it has one. The caller closes both.
    func connect(to host: Host) async throws -> (client: SSHClient, jump: SSHClient?) {
        let via = try await reach(host)
        do { return (try await logIn(to: host, through: via), via) } catch {
            if let via { Task { try? await via.close() } }
            throw error
        }
    }

    /// Everything before the login: signs in to the jump host if there is one, and asks about a server that isn't known yet.
    func reach(_ host: Host) async throws -> SSHClient? {
        var via: SSHClient?
        do {
            if let jump = try store.jumpHost(of: host) {
                do {
                    try await confirmHostKey(jump, through: nil)
                    via = try await logIn(to: jump, through: nil)
                } catch let e where !(e is Cancelled) { throw SSHError.jump(jump.title, SSHError.friendly(e)) }
            }
            try await confirmHostKey(host, through: via)
            return via
        } catch {
            if let via { Task { try? await via.close() } }
            throw error
        }
    }

    /// The user closed the session or cancelled a question.
    struct Cancelled: LocalizedError { var errorDescription: String? { "You cancelled the sign-in." } }
    private func check() throws { if closed { throw Cancelled() } }

    private func logIn(to host: Host, through jump: SSHClient?) async throws -> SSHClient {
        let user = store.userName(for: host)
        var next = try typedPassword(host).map(Login.password) ?? store.login(for: host)
        var refused = false
        while true {
            var answer: PasswordAnswer?
            if next == nil {
                answer = await asker.password(PasswordQuestion(user: user, address: host.hostname, refused: refused))
                guard let answer else { throw Cancelled() }
                next = .password(answer.password)
            }
            try check()
            guard let login = next else { throw SSHError.noCredentials }
            asker.say("Connecting to \(host.hostname):\(host.port)")
            let client: SSHClient
            do { client = try await open(host, user, login, through: jump) } catch SSHError.passwordRefused {
                // Asks again instead of giving up. The refused password stays in the vault until a new one is remembered.
                // The one typed earlier may be old by now, so the saved one gets a try first.
                next = answer == nil && typed.removeValue(forKey: host.id) != nil ? try store.login(for: host) : nil
                refused = next == nil
                try check()
                continue
            }
            if closed { try? await client.close(); throw Cancelled() }
            if let answer {
                if answer.remember { store.remember(answer.password, for: host) }
                typed[host.id] = (answer.password, look(host))
            }
            return client
        }
    }

    /// Asks about a server that isn't known yet, before anything secret is sent to it.
    private func confirmHostKey(_ host: Host, through jump: SSHClient?) async throws {
        let id = Self.id(host)
        if store.savedHostKey(id) != nil { return }
        asker.say("Checking host key of \(host.hostname)")
        let (type, fingerprint) = try await HostKeyProbe.fetch(host: host.hostname, port: host.port, through: jump)
        try check()
        guard await asker.trust(HostKeyQuestion(address: host.hostname, type: type, fingerprint: fingerprint)) else { try check(); throw SSHError.rejected }
        store.saveHostKey(id, type: type, fingerprint: fingerprint)
        asker.say("Host key saved (\(fingerprint))")
    }

    /// One login, without questions.
    func open(_ host: Host, _ user: String, _ login: Login, through jump: SSHClient?) async throws -> SSHClient {
        let auth: SSHAuthenticationMethod
        switch login {
        case .password(let p): auth = .passwordBased(username: user, password: p)
        case .key(let k): auth = k.auth(user)
        }
        let check = SSHHostKeyValidator.custom(HostKeyCheck(saved: store.savedHostKey(Self.id(host))))
        do {
            if let jump { return try await jump.jump(to: SSHClientSettings(host: host.hostname, port: host.port, authenticationMethod: { auth }, hostKeyValidator: check)) }
            return try await SSHClient.connect(host: host.hostname, port: host.port, authenticationMethod: auth, hostKeyValidator: check, reconnect: .never)
        } catch SSHClientError.allAuthenticationOptionsFailed { throw login.isPassword ? SSHError.passwordRefused : SSHError.keyRefused }
    }

    static func id(_ host: Host) -> String { "\(host.hostname):\(host.port)" }
}
