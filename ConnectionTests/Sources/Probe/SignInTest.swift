import Citadel
import Foundation

/// Runs SignIn, with the answers a user would give. Reads "name=value" lines from stdin until "go", then prints every question and
/// the result, one per line. Values: port, user, key (a file), saved (password), jump (port), jumpsaved, known (fingerprint),
/// thenuser and thenkey (the host is edited to these after the first connection), trust (yes or no), type (what the user types for the password; more than one, or "cancel"), remember (yes), twice (connects again).
@MainActor func signInTest() async {
    var options: [String: String] = [:], typed: [String] = []
    while let line = readLine(), line != "go" {
        let p = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        if p[0] == "type" { typed.append(p[1]) } else { options[p[0]] = p[1] }
    }
    let store = TestStore(options), host = store.host
    var signIn: SignIn?
    let asker = SignIn.Asker(
        say: { _ in },
        trust: { q in print("trust? \(q.address) \(q.fingerprint)"); return options["trust"] != "no" },
        password: { q in
            print("password? \(q.user)@\(q.address)\(q.refused ? " refused" : "")")
            let answer = typed.isEmpty ? "cancel" : typed.removeFirst()
            if answer == "close" { signIn?.cancel(); return PasswordAnswer(password: "x", remember: true) }
            return answer == "cancel" ? nil : PasswordAnswer(password: answer, remember: options["remember"] == "yes")
        })
    let s = SignIn(store: store, asker: asker); signIn = s
    print("has login: \(s.hasLogin(for: host))")
    for round in 0..<(options["twice"] == "yes" ? 2 : 1) {
        if round == 1, let user = options["thenuser"] { store.host.username = user; store.options["key"] = options["thenkey"] }
        do {
            let (client, jump) = try await s.connect(to: store.host)
            let out = String(buffer: try await client.executeCommand("whoami", mergeStreams: true))   // the test server's debug lines come first
            print("in: \(out.split(whereSeparator: \.isNewline).last ?? "")")
            try? await client.close(); try? await jump?.close()
        } catch is SignIn.Cancelled { print("cancelled") } catch { print("failed: \(SSHError.friendly(error))") }
    }
    print("has login: \(s.hasLogin(for: host))")
}

@MainActor private final class TestStore: SignInStore {
    var options: [String: String]
    var host = Host(), jump: Host?
    var keys: [String: String] = [:]
    init(_ o: [String: String]) {
        options = o
        host.port = Int(o["port"] ?? "") ?? 0; host.username = o["user"] ?? ""
        if let p = o["jump"].flatMap(Int.init) { var j = Host(); j.label = "gate"; j.port = p; j.username = host.username; jump = j; keys[SignIn.id(j)] = o["jumpknown"] }
        keys[SignIn.id(host)] = o["known"]
    }
    func savedHostKey(_ id: String) -> String? { keys[id] }
    func saveHostKey(_ id: String, type: String, fingerprint: String) { keys[id] = fingerprint; print("saved host key") }
    func jumpHost(of h: Host) throws -> Host? { if options["jumpgone"] != nil { throw SSHError.jumpHostGone }; return jump }
    func userName(for h: Host) -> String { h.username.isEmpty ? "root" : h.username }
    func login(for h: Host) throws -> Login? {
        if h.id == jump?.id { return options["jumpsaved"].map(Login.password) }
        if let k = options["key"] { return .key(try KeyTools.read(try String(contentsOfFile: k, encoding: .utf8), passphrase: nil)) }
        return options["saved"].map(Login.password)
    }
    func remember(_ password: String, for h: Host) { print("remember \(password) for \(h.id == jump?.id ? "the jump host" : "the host")") }
}
