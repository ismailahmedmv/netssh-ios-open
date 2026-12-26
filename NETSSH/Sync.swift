import SwiftUI
import CryptoKit
import CommonCrypto
import AuthenticationServices

/// Backend settings (Supabase). Empty = sync not configured in this build. Same values as the Android app.
enum SyncConfig {
    static let url = "https://eodluarkjqjraknqukmq.supabase.co"        // e.g. https://xxxx.supabase.co
    static let anonKey = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6ImVvZGx1YXJranFqcmFrbnF1a21xIiwicm9sZSI6ImFub24iLCJpYXQiOjE3OTYyMDk4MzgsImV4cCI6MjExMTc4NTgzOH0.iCCRhZ89qWwDX_HLpfrX0Gi8vzU6Hi8CfTdYa_na4y8"    // public anon key (row-level security protects data)
    static let redirect = "netssh://auth-callback"
    static var configured: Bool { !url.isEmpty && !anonKey.isEmpty }
}

/// Deleted item ids, so deletions propagate between devices.
enum Tomb {
    static var ids: Set<String> { get { Set(UserDefaults.standard.stringArray(forKey: "netssh-deleted") ?? []) } set { UserDefaults.standard.set(Array(newValue), forKey: "netssh-deleted") } }
    static func track(_ old: [UUID], _ new: [UUID]) { let gone = Set(old).subtracting(new).map { $0.uuidString.lowercased() }; if !gone.isEmpty { ids.formUnion(gone); restored.subtract(gone) } }
    /// Ids of items a backup file brought back. An earlier deletion, also the one saved in the synced vault, must not remove them again.
    static var restored: Set<String> { get { Set(UserDefaults.standard.stringArray(forKey: "netssh-restored") ?? []) } set { UserDefaults.standard.set(Array(newValue), forKey: "netssh-restored") } }
    static func restore(_ s: Vault.Snapshot) {
        let back = (s.hosts.map(\.id) + s.keys.map(\.id) + s.snippets.map(\.id)).map { $0.uuidString.lowercased() }
        if !back.isEmpty { ids.subtract(back); restored.formUnion(back) }
    }
}

// Cross-platform end-to-end encrypted payload (identical JSON on iOS and Android).
struct SyncHost: Codable { var id, label, hostname: String; var port: Int; var username: String; var group: String = ""; var keyId, jumpHostId, password: String? }
struct SyncKey: Codable { var id, label, type, publicKey, privateKey: String; var passphrase: String? }
struct SyncSnippet: Codable { var id, name, script: String }
struct SyncKnown: Codable { var host, type, fingerprint: String }
struct SyncPayload: Codable { var v = 1; var updatedAt: Int64; var hosts: [SyncHost]; var keys: [SyncKey]; var snippets: [SyncSnippet]; var knownHosts: [SyncKnown]; var deleted: [String] = [] }
struct AuthSession: Codable { var accessToken, refreshToken: String; var expiresAt: Int64; var userId: String; var email: String = "" }

@MainActor
final class Account: NSObject, ObservableObject, ASWebAuthenticationPresentationContextProviding,
                     ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
    static let shared = Account()
    @Published var session: AuthSession?
    @Published var status = ""
    @Published var busy = false
    @Published var lastSync: Date?
    /// Sign-in methods linked to this account (provider -> email shown for it), loaded from /auth/v1/user.
    @Published var identities: [String: String] = [:]
    private var web: ASWebAuthenticationSession?

    override init() {
        super.init()
        session = Secrets.get("sync-session").flatMap { try? JSONDecoder().decode(AuthSession.self, from: Data($0.utf8)) }
        lastSync = UserDefaults.standard.object(forKey: "netssh-last-sync") as? Date
    }
    nonisolated func presentationAnchor(for s: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated { UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first ?? ASPresentationAnchor() }
    }
    private func store(_ s: AuthSession?) { session = s; Secrets.set(s.flatMap { (try? JSONEncoder().encode($0)).flatMap { String(data: $0, encoding: .utf8) } }, for: "sync-session") }
    var hasSyncPassword: Bool { !(Secrets.get("sync-pass") ?? "").isEmpty }
    func setSyncPassword(_ p: String) { Secrets.set(p, for: "sync-pass"); objectWillChange.send() }

    struct Failure: LocalizedError { let msg: String; var errorDescription: String? { msg } }

    // MARK: HTTP
    private func http(_ method: String, _ path: String, _ body: [String: Any]? = nil, token: String? = nil, prefer: String? = nil) async throws -> Any {
        var r = URLRequest(url: URL(string: SyncConfig.url + path)!); r.httpMethod = method; r.timeoutInterval = 20
        r.setValue(SyncConfig.anonKey, forHTTPHeaderField: "apikey"); r.setValue("Bearer \(token ?? SyncConfig.anonKey)", forHTTPHeaderField: "Authorization")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type"); if let prefer { r.setValue(prefer, forHTTPHeaderField: "Prefer") }
        if let body { r.httpBody = try JSONSerialization.data(withJSONObject: body) }
        let (d, resp) = try await URLSession.shared.data(for: r)
        let obj = (try? JSONSerialization.jsonObject(with: d)) ?? [:]
        if let h = resp as? HTTPURLResponse, h.statusCode >= 400 {
            let o = obj as? [String: Any]
            throw Failure(msg: (o?["msg"] ?? o?["error_description"] ?? o?["message"] ?? o?["error"]) as? String ?? "Server error \(h.statusCode)")
        }
        return obj
    }
    private func run(_ work: @escaping () async throws -> String) { busy = true; status = ""
        Task { do { status = try await work() } catch { status = error.localizedDescription }; busy = false; NSLog("NETSSHSYNC status: %@", status) } }

    // MARK: Auth
    func sendEmailCode(_ email: String, done: @escaping () -> Void) {
        expectLink(for: email)
        run { _ = try await self.http("POST", "/auth/v1/otp?redirect_to=netssh%3A%2F%2Fauth-callback", ["email": email, "create_user": true]); done(); return "Check \(email) and open the sign-in link on this device." }
    }
    func verifyEmailCode(_ email: String, _ code: String) { run { try self.accept(try await self.http("POST", "/auth/v1/verify", ["type": "email", "email": email, "token": code.trimmingCharacters(in: .whitespaces)])); return "Signed in as \(email)" } }
    /// Email + password sign-in (used by App Review's demo account; the email link still works without a password).
    func signInWithPassword(_ email: String, _ password: String) {
        run { try self.accept(try await self.http("POST", "/auth/v1/token?grant_type=password", ["email": email, "password": password])); return "Signed in as \(email)" }
    }

    // MARK: Sign in with Apple (native sheet; Supabase verifies the identity token, no client secret needed)
    private var appleNonce: String?
    private var appleController: ASAuthorizationController?
    private var appleLinking = false
    func linkApple() { appleLinking = true; signInWithApple(); if appleController == nil { appleLinking = false } }
    func signInWithApple() {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { status = "Could not start Apple sign-in."; return }
        let raw = bytes.map { String(format: "%02x", $0) }.joined()
        appleNonce = raw
        let req = ASAuthorizationAppleIDProvider().createRequest()
        req.requestedScopes = [.email]
        req.nonce = SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()   // Apple gets the hash, Supabase the raw value
        let c = ASAuthorizationController(authorizationRequests: [req])
        c.delegate = self; c.presentationContextProvider = self
        appleController = c; c.performRequests()
    }
    nonisolated func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        MainActor.assumeIsolated { UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first ?? ASPresentationAnchor() }
    }
    nonisolated func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
        let token = (authorization.credential as? ASAuthorizationAppleIDCredential)?.identityToken.flatMap { String(data: $0, encoding: .utf8) }
        Task { @MainActor in
            let nonce = self.appleNonce; self.appleNonce = nil; self.appleController = nil
            guard let token, let nonce else { self.status = "Apple sign-in failed. Please try again."; return }
            let linking = self.appleLinking; self.appleLinking = false
            self.run {
                var body: [String: Any] = ["provider": "apple", "id_token": token, "nonce": nonce]
                // Linking: send the current user's token so Supabase adds Apple to this account instead of signing in.
                let bearer: String? = linking ? try await self.token() : nil
                if linking { body["link_identity"] = true }
                try self.accept(try await self.http("POST", "/auth/v1/token?grant_type=id_token", body, token: bearer))
                try await self.fetchIdentities()
                return linking ? "Apple is now linked to this account." : "Signed in with Apple"
            }
        }
    }
    nonisolated func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: Error) {
        let cancelled = (error as? ASAuthorizationError)?.code == .canceled
        let msg = error.localizedDescription
        Task { @MainActor in
            self.appleNonce = nil; self.appleController = nil; self.appleLinking = false
            if !cancelled { self.status = msg }
        }
    }

    func oauth(_ provider: String) {
        var c = URLComponents(string: SyncConfig.url + "/auth/v1/authorize")!
        c.queryItems = [.init(name: "provider", value: provider), .init(name: "redirect_to", value: SyncConfig.redirect)]
        openWeb(c.url!)
    }
    /// Link Google (or another web provider) to the signed-in account. Supabase returns the provider URL; the callback carries a fresh session.
    func linkWeb(_ provider: String) {
        run {
            var c = URLComponents(string: "/auth/v1/user/identities/authorize")!
            c.queryItems = [.init(name: "provider", value: provider), .init(name: "redirect_to", value: SyncConfig.redirect), .init(name: "skip_http_redirect", value: "true")]
            let o = try await self.http("GET", c.string!, token: try await self.token()) as? [String: Any]
            guard let s = o?["url"] as? String, let url = URL(string: s) else { throw Failure(msg: "Could not start linking.") }
            self.openWeb(url)
            return ""
        }
    }
    private func openWeb(_ url: URL) {
        web = ASWebAuthenticationSession(url: url, callbackURLScheme: "netssh") { [weak self] url, err in
            Task { @MainActor in
                guard let self else { return }
                if let url { self.adoptLink(url) } else if let err, (err as? ASWebAuthenticationSessionError)?.code != .canceledLogin { self.status = err.localizedDescription }
            }
        }
        web?.presentationContextProvider = self; web?.prefersEphemeralWebBrowserSession = true; web?.start()
    }

    // MARK: Sign-in links (netssh://auth-callback#access_token=…)
    //
    // Any app, email or web page can open such a link, and the token in it may belong to someone else's account.
    // So the app signs in without asking only with a link it requested itself (the email link). Google and Apple
    // sign-in don't come back this way: their results go straight to the web and Apple sheets' own callbacks above.
    private static let linkEmailKey = "netssh-link-email", linkDateKey = "netssh-link-date"
    /// A link waiting for the app to be unlocked.
    private var heldLink: URL?
    /// The app is in the background, or just back and the auto-lock check hasn't run yet. Set by NETSSHApp.
    var away = false

    /// Remembers which address asked for a link. Saved, because iOS may quit the app while the user is reading the email.
    private func expectLink(for email: String) {
        UserDefaults.standard.set(email, forKey: Self.linkEmailKey)
        UserDefaults.standard.set(Date(), forKey: Self.linkDateKey)
    }
    private func isExpected(_ email: String) -> Bool {
        guard let asked = UserDefaults.standard.string(forKey: Self.linkEmailKey),
              let date = UserDefaults.standard.object(forKey: Self.linkDateKey) as? Date else { return false }
        let age = Date().timeIntervalSince(date)
        return age >= 0 && age < 3600 && asked.caseInsensitiveCompare(email) == .orderedSame
    }

    /// A link opened from outside the app.
    func handleCallback(_ url: URL) { heldLink = url; openHeldLink() }

    /// Handles the waiting link, if there is one and the app isn't locked. NETSSHApp calls this after an unlock and when the app comes back.
    func openHeldLink() {
        guard let url = heldLink, !away, !AppLock.shared.locked else { return }
        let f = Self.linkFields(url)
        // An error from the server or no token: nobody to sign in, only a message to show.
        guard let at = f["access_token"], f["error_description"] == nil else { heldLink = nil; adoptLink(url); return }
        let claims = Self.claims(at)
        let email = claims["email"] as? String ?? ""
        let otherAccount = session != nil && session?.userId != claims["sub"] as? String
        if isExpected(email) && !otherAccount {
            heldLink = nil
            UserDefaults.standard.removeObject(forKey: Self.linkEmailKey)
            UserDefaults.standard.removeObject(forKey: Self.linkDateKey)
            adoptLink(url)
        } else if confirmLink(url, email: email) {
            heldLink = nil
        } else {
            // No screen to ask on yet: the app is starting, or a sheet is opening or closing. Try again in a moment.
            Task {
                try? await Task.sleep(for: .milliseconds(300))
                self.openHeldLink()
            }
        }
    }
    /// Asks before signing in with a link. Returns false if there is no screen ready to show the question.
    private func confirmLink(_ url: URL, email: String) -> Bool {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap { $0.windows }
        // From the topmost screen: on iPhone the terminal is a full-screen cover, and an alert from behind it wouldn't show.
        var top = windows.first(where: { $0.windowLevel == .normal && !$0.isHidden })?.rootViewController
        while let next = top?.presentedViewController { top = next }
        guard let screen = top, screen.viewIfLoaded?.window != nil, !screen.isBeingPresented, !screen.isBeingDismissed else { return false }
        let ask = UIAlertController(title: "Sign in to NET SSH as \(email.isEmpty ? "this account" : email)?",
                                    message: "Only continue if this is your account.", preferredStyle: .alert)
        ask.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        ask.addAction(UIAlertAction(title: "Sign In", style: .default) { _ in self.adoptLink(url) })
        screen.present(ask, animated: true)
        return true
    }
    private static func linkFields(_ url: URL) -> [String: String] {
        let frag = url.fragment ?? url.query ?? ""
        var f: [String: String] = [:]
        for p in frag.split(separator: "&") { let kv = p.split(separator: "=", maxSplits: 1); if kv.count == 2 { f[String(kv[0])] = String(kv[1]).removingPercentEncoding } }
        return f
    }
    /// What an access token says about its account. Not checked here, so only for showing and comparing:
    /// the server refuses a changed token when adoptLink uses it.
    private static func claims(_ token: String) -> [String: Any] {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return [:] }
        var s = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        guard let d = Data(base64Encoded: s), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return [:] }
        return o
    }
    /// Signs in with the link's token. Only for links this device asked for or the user confirmed.
    func adoptLink(_ url: URL) {
        run {
            let f = Self.linkFields(url)
            if let e = f["error_description"] { throw Failure(msg: e.replacingOccurrences(of: "+", with: " ")) }
            guard let at = f["access_token"] else { throw Failure(msg: "Sign-in was cancelled.") }
            let u = try await self.http("GET", "/auth/v1/user", token: at) as? [String: Any] ?? [:]
            // Any app or web page can open this link, so a missing, odd or huge expires_in must not crash the app.
            let lifetime = min(max(Int64(f["expires_in"] ?? "") ?? 3600, 0), 31_536_000)
            self.store(AuthSession(accessToken: at, refreshToken: f["refresh_token"] ?? "", expiresAt: Int64(Date().timeIntervalSince1970) + lifetime,
                                   userId: u["id"] as? String ?? "", email: u["email"] as? String ?? ""))
            self.setIdentities(u)
            return "Signed in"
        }
    }
    func loadIdentities() { guard session != nil else { return }; Task { try? await fetchIdentities() } }
    private func fetchIdentities() async throws {
        setIdentities(try await http("GET", "/auth/v1/user", token: try await token()) as? [String: Any] ?? [:])
    }
    private func setIdentities(_ u: [String: Any]) {
        var m: [String: String] = [:]
        for i in u["identities"] as? [[String: Any]] ?? [] {
            guard let p = i["provider"] as? String else { continue }
            m[p] = ((i["identity_data"] as? [String: Any])?["email"] as? String) ?? (i["email"] as? String) ?? ""
        }
        identities = m
    }
    private func accept(_ any: Any) throws {
        guard let o = any as? [String: Any], let at = o["access_token"] as? String, let u = o["user"] as? [String: Any] else { throw Failure(msg: "Unexpected server response.") }
        store(AuthSession(accessToken: at, refreshToken: o["refresh_token"] as? String ?? "", expiresAt: Int64(Date().timeIntervalSince1970) + Int64(o["expires_in"] as? Int ?? 3600),
                          userId: u["id"] as? String ?? "", email: u["email"] as? String ?? ""))
        setIdentities(u)
    }
    private func token() async throws -> String {
        guard let s = session else { throw Failure(msg: "Not signed in.") }
        if Int64(Date().timeIntervalSince1970) < s.expiresAt - 60 { return s.accessToken }
        do { try accept(try await http("POST", "/auth/v1/token?grant_type=refresh_token", ["refresh_token": s.refreshToken])) }
        catch { store(nil); throw Failure(msg: "Your session expired. Please sign in again.") }
        return session!.accessToken
    }
    func signOut() { store(nil); identities = [:]; lastSync = nil; UserDefaults.standard.removeObject(forKey: "netssh-last-sync"); status = "Signed out. Your data stays on this device." }
    func deleteAccount() { run { _ = try await self.http("POST", "/rest/v1/rpc/delete_me", [:], token: try await self.token()); self.store(nil); Secrets.set(nil, for: "sync-pass"); return "Your account and synced data were deleted." } }

    // MARK: Crypto (PBKDF2-SHA256 210k → AES-256-GCM), format "v1.<iv b64>.<ciphertext+tag b64>"
    private func key(_ pass: String, _ uid: String) -> SymmetricKey {
        var out = [UInt8](repeating: 0, count: 32); let salt = Array("netssh-sync:\(uid)".utf8)
        _ = CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), pass, pass.utf8.count, salt, salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 210_000, &out, 32)
        return SymmetricKey(data: out)
    }
    private func encrypt(_ d: Data, _ pass: String, _ uid: String) throws -> String {
        let box = try AES.GCM.seal(d, using: key(pass, uid))
        return "v1." + Data(box.nonce).base64EncodedString() + "." + (box.ciphertext + box.tag).base64EncodedString()
    }
    private func decrypt(_ s: String, _ pass: String, _ uid: String) throws -> Data {
        let p = s.split(separator: "."); guard p.count == 3, p[0] == "v1", let iv = Data(base64Encoded: String(p[1])), let ct = Data(base64Encoded: String(p[2])), ct.count >= 16 else { throw Failure(msg: "Unknown sync format.") }
        do { return try AES.GCM.open(AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: iv), ciphertext: ct.dropLast(16), tag: ct.suffix(16)), using: key(pass, uid)) }
        catch { throw Failure(msg: "Wrong sync password.") }
    }

    // MARK: Payload <-> vault
    private func localPayload() -> SyncPayload {
        let v = Vault.shared
        func gname(_ id: UUID?) -> String { v.groups.first { $0.id == id }?.name ?? "" }
        return SyncPayload(updatedAt: Int64(Date().timeIntervalSince1970 * 1000),
            hosts: v.hosts.map { SyncHost(id: $0.id.uuidString.lowercased(), label: $0.label, hostname: $0.hostname, port: $0.port, username: $0.username, group: gname($0.groupID),
                                          keyId: $0.keyID?.uuidString.lowercased(), jumpHostId: $0.jumpHostID?.uuidString.lowercased(), password: Secrets.get($0.passwordAccount)) },
            keys: v.keys.compactMap { k in Secrets.get(k.secretAccount).map { SyncKey(id: k.id.uuidString.lowercased(), label: k.label, type: k.type, publicKey: k.publicKey, privateKey: $0, passphrase: Secrets.get(k.passphraseAccount)) } },
            snippets: v.snippets.map { SyncSnippet(id: $0.id.uuidString.lowercased(), name: $0.name, script: $0.script) },
            knownHosts: v.knownHosts.map { SyncKnown(host: $0.host, type: $0.keyType, fingerprint: $0.fingerprint) },
            deleted: Array(Tomb.ids))
    }
    private func merge(_ r: SyncPayload) {
        let v = Vault.shared, back = Tomb.restored; Tomb.ids.formUnion(Set(r.deleted).subtracting(back)); let gone = Tomb.ids
        for k in r.keys where !gone.contains(k.id) {
            guard let id = UUID(uuidString: k.id) else { continue }
            let key = SSHKey(id: id, label: k.label, type: k.type, publicKey: k.publicKey), have = v.keys.contains { $0.id == id }
            // A backup file brings a key back without its private key. Then only that is still needed from here.
            if have && !Secrets.isMissing(key.secretAccount) { continue }
            Secrets.set(k.privateKey, for: key.secretAccount); Secrets.set(k.passphrase, for: key.passphraseAccount)
            if !have { v.keys.append(key) }
        }
        // The same for the saved password of a host that a backup file brought back.
        for h in r.hosts where back.contains(h.id.lowercased()) {
            if let pw = h.password, let mine = v.host(UUID(uuidString: h.id)), Secrets.isMissing(mine.passwordAccount) { Secrets.set(pw, for: mine.passwordAccount) }
        }
        for h in r.hosts where !gone.contains(h.id) && !v.hosts.contains(where: { $0.id.uuidString.lowercased() == h.id.lowercased() }) {
            guard let id = UUID(uuidString: h.id) else { continue }
            var gid: UUID? = nil
            if !h.group.isEmpty { if let g = v.groups.first(where: { $0.name == h.group }) { gid = g.id } else { let g = HostGroup(name: h.group); v.groups.append(g); gid = g.id } }
            var host = Host(); host.id = id; host.label = h.label; host.hostname = h.hostname; host.port = h.port; host.username = h.username
            host.groupID = gid; host.keyID = h.keyId.flatMap(UUID.init); host.jumpHostID = h.jumpHostId.flatMap(UUID.init)
            if let pw = h.password { Secrets.set(pw, for: host.passwordAccount) }
            v.hosts.append(host)
        }
        for s in r.snippets where !gone.contains(s.id) && !v.snippets.contains(where: { $0.id.uuidString.lowercased() == s.id.lowercased() }) {
            guard let id = UUID(uuidString: s.id) else { continue }; var n = Snippet(name: s.name, script: s.script); n.id = id; v.snippets.append(n)
        }
        for k in r.knownHosts where !v.knownHosts.contains(where: { $0.host == k.host }) { v.knownHosts.append(KnownHost(host: k.host, keyType: k.type, fingerprint: k.fingerprint)) }
        v.hosts.removeAll { gone.contains($0.id.uuidString.lowercased()) }; v.keys.removeAll { gone.contains($0.id.uuidString.lowercased()) }; v.snippets.removeAll { gone.contains($0.id.uuidString.lowercased()) }
    }
    func syncNow() {
        run {
            await RemoteSwitches.refreshIfOld()
            if let off = RemoteSwitches.offMessage(.sync) { throw Failure(msg: off) }
            guard let pass = Secrets.get("sync-pass"), !pass.isEmpty else { throw Failure(msg: "Set a sync password first.") }
            let tk = try await self.token(); let uid = self.session!.userId
            if let rows = try await self.http("GET", "/rest/v1/vaults?select=blob&user_id=eq.\(uid)", token: tk) as? [[String: Any]], let blob = rows.first?["blob"] as? String {
                self.merge(try JSONDecoder().decode(SyncPayload.self, from: try self.decrypt(blob, pass, uid)))
            }
            let blob = try self.encrypt(try JSONEncoder().encode(self.localPayload()), pass, uid)
            _ = try await self.http("POST", "/rest/v1/vaults", ["user_id": uid, "blob": blob], token: tk, prefer: "resolution=merge-duplicates,return=minimal")
            self.lastSync = Date(); UserDefaults.standard.set(self.lastSync, forKey: "netssh-last-sync")
            let v = Vault.shared; return "Synced ✓ \(v.hosts.count) hosts, \(v.keys.count) keys, \(v.snippets.count) snippets"
        }
    }
}

struct AccountView: View {
    @ObservedObject var a = Account.shared
    @State var email = ""; @State var password = ""; @State var showEmail = false
    @State var p1 = ""; @State var p2 = ""; @State var showPass = false; @State var confirmDelete = false
    var body: some View {
        List {
            Section {
                VStack(spacing: 10) {
                    Text(">_").font(.system(size: 36, weight: .bold, design: .monospaced)).foregroundStyle(.cyan)
                        .frame(width: 84, height: 84).background(SwiftUI.Color(red: 0.08, green: 0.1, blue: 0.18), in: .rect(cornerRadius: 22))
                    if let s = a.session {
                        Text(s.email.isEmpty ? "Signed in" : s.email).font(.title3.bold())
                        Text(a.lastSync.map { "Last synced \($0.formatted())" } ?? "Not synced yet").foregroundStyle(.secondary)
                    } else {
                        Text("NET SSH").font(.largeTitle.bold())
                        Text("Sign in to sync hosts, keys and snippets across your devices — end-to-end encrypted.").multilineTextAlignment(.center).foregroundStyle(.secondary)
                        if !SyncConfig.configured { Text("Sync is not available in this build yet.").font(.footnote).foregroundStyle(.orange) }
                    }
                }.frame(maxWidth: .infinity).padding(.vertical, 8)
            }.listRowBackground(SwiftUI.Color.clear)
            if a.session == nil {
                Section {
                    Button { a.signInWithApple() } label: { Label("Continue with Apple", systemImage: "apple.logo") }
                    Button { a.oauth("google") } label: { Label("Continue with Google", systemImage: "g.circle") }
                    Button { showEmail = true } label: { Label("Continue with Email", systemImage: "envelope") }
                }.disabled(!SyncConfig.configured || a.busy).glassRow()
            } else {
                Section(footer: Text("Your sync password encrypts the vault before it leaves this device. Use the same one on all devices — it can't be recovered.")) {
                    Button(a.hasSyncPassword ? "Change Sync Password" : "Set Sync Password") { showPass = true }
                    Button { a.syncNow() } label: { Label("Sync Now", systemImage: "arrow.triangle.2.circlepath") }.disabled(!a.hasSyncPassword)
                    Button("Sign Out") { a.signOut() }
                    Button("Delete Account", role: .destructive) { confirmDelete = true }
                }.disabled(a.busy).glassRow()
                Section(header: Text("Sign-in methods"),
                        footer: Text("Link Google or Apple to sign in to this same account and vault either way. If you chose \"Hide My Email\" with Apple, link it here.")) {
                    if let e = a.identities["email"] { MethodRow(icon: "envelope", name: "Email", detail: e, linked: true, status: "Signed in") {} }
                    MethodRow(icon: "g.circle", name: "Google", detail: a.identities["google"], linked: a.identities["google"] != nil) { a.linkWeb("google") }
                    MethodRow(icon: "apple.logo", name: "Apple", detail: a.identities["apple"], linked: a.identities["apple"] != nil) { a.linkApple() }
                }.disabled(a.busy).glassRow()
            }
            if a.busy { HStack { Spacer(); ProgressView(); Spacer() }.listRowBackground(SwiftUI.Color.clear) }
            if !a.status.isEmpty { Text(a.status).foregroundStyle(.secondary).listRowBackground(SwiftUI.Color.clear) }
            Section { Label { VStack(alignment: .leading) { Text("End-to-end encrypted").bold(); Text("Only your devices can read your vault. We never see your hosts, keys or passwords.").font(.footnote).foregroundStyle(.secondary) } } icon: { Image(systemName: "lock.shield.fill").foregroundStyle(.green) } }.glassRow()
        }
        .onAppear { a.loadIdentities() }
        .netBG().navigationTitle("Account & Sync").navigationBarTitleDisplayMode(.inline)
        .alert("Continue with Email", isPresented: $showEmail) {
            TextField("Email", text: $email).keyboardType(.emailAddress).textInputAutocapitalization(.never).autocorrectionDisabled()
            SecureField("Password (optional)", text: $password)
            Button("Cancel", role: .cancel) { password = "" }
            Button("Continue") {
                let e = email.trimmingCharacters(in: .whitespaces)
                // With a password: sign in now (App Review's demo account uses this). Without: email a sign-in link.
                if password.isEmpty { a.sendEmailCode(e) {} } else { a.signInWithPassword(e, password) }
                password = ""
            }.disabled(email.trimmingCharacters(in: .whitespaces).isEmpty)
        } message: { Text("We'll email you a sign-in link. If your account has a password, enter it to sign in right away.") }
        .alert("Sync Password", isPresented: $showPass) {
            SecureField("Sync password (min 8)", text: $p1); SecureField("Repeat", text: $p2)
            Button("Save") { if p1.count >= 8 && p1 == p2 { a.setSyncPassword(p1); a.status = "Sync password saved on this device." } else { a.status = "Passwords must match and be at least 8 characters." }; p1 = ""; p2 = "" }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Delete account?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete Account", role: .destructive) { a.deleteAccount() }
        } message: { Text("This permanently deletes your account and the encrypted vault stored for sync. Hosts and keys on this device are kept.") }
    }
}

/// One row of "Sign-in methods": linked shows a check, otherwise a Link button.
private struct MethodRow: View {
    let icon: String, name: String, detail: String?, linked: Bool
    var status = "Linked"
    let link: () -> Void
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon).frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                Text(linked ? (detail?.isEmpty == false ? detail! : "Linked") : "Not linked").font(.footnote).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if linked { Label(status, systemImage: "checkmark").labelStyle(.titleAndIcon).font(.footnote).foregroundStyle(.green) }
            else { Button("Link \(name)", action: link).buttonStyle(.bordered).controlSize(.small) }
        }
    }
}
