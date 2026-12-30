import SwiftUI
import Citadel

// The questions while connecting: "Trust this server?" and the password. SignIn asks them; the terminal, Files and AI Tools show them.

extension Vault: SignInStore {
    func savedHostKey(_ id: String) -> String? { knownHosts.first { $0.host == id }?.fingerprint }
    func saveHostKey(_ id: String, type: String, fingerprint: String) { knownHosts.append(KnownHost(host: id, keyType: type, fingerprint: fingerprint)) }
    func jumpHost(of host: Host) throws -> Host? {
        guard let id = host.jumpHostID else { return nil }
        guard let jump = self.host(id) else { throw SSHError.jumpHostGone }
        return jump
    }
    func userName(for host: Host) -> String {
        if !host.username.isEmpty { return host.username }
        let name = identity(host.identityID)?.username ?? ""
        return name.isEmpty ? "root" : name
    }
    func login(for host: Host) throws -> Login? {
        let identity = identity(host.identityID)
        if let key = key(host.keyID ?? identity?.keyID), let pem = Secrets.get(key.secretAccount) {
            do { return .key(try KeyTools.read(pem, passphrase: Secrets.get(key.passphraseAccount))) } catch { throw SSHError.badKey(error.localizedDescription) }
        }
        let saved = Secrets.get(host.passwordAccount) ?? identity.flatMap { Secrets.get($0.passwordAccount) }
        return saved.flatMap { $0.isEmpty ? nil : .password($0) }
    }
    func remember(_ password: String, for host: Host) {
        if self.host(host.id) != nil { Secrets.set(password, for: host.passwordAccount) }   // not for a host that was deleted meanwhile
    }
}

/// The question that is on screen, and who waits for the answer.
@MainActor final class ConnectQuestions: ObservableObject {
    @Published private(set) var hostKey: HostKeyQuestion?
    @Published private(set) var password: PasswordQuestion?
    private var hostKeyAnswer: CheckedContinuation<Bool, Never>?
    private var passwordAnswer: CheckedContinuation<PasswordAnswer?, Never>?
    private var closed = false
    /// "Remember password" as last set, so it isn't lost when the password was wrong.
    var remember = false
    var asking: Bool { hostKey != nil || password != nil }

    func asker(say: @escaping @MainActor (String) -> Void) -> SignIn.Asker {
        SignIn.Asker(say: say, trust: { [weak self] in await self?.ask($0) ?? false }, password: { [weak self] in await self?.ask($0) ?? nil })
    }
    private func ask(_ q: HostKeyQuestion) async -> Bool {
        if closed { return false }
        cancel()   // only one question at a time, so none is left waiting forever
        return await withCheckedContinuation { hostKeyAnswer = $0; hostKey = q }
    }
    private func ask(_ q: PasswordQuestion) async -> PasswordAnswer? {
        if closed { return nil }
        cancel()
        return await withCheckedContinuation { passwordAnswer = $0; password = q }
    }
    func answer(trust: Bool) { hostKey = nil; hostKeyAnswer?.resume(returning: trust); hostKeyAnswer = nil }
    func answer(_ a: PasswordAnswer?) { if let a { remember = a.remember }; password = nil; passwordAnswer?.resume(returning: a); passwordAnswer = nil }
    func cancel() { answer(trust: false); answer(nil) }
    /// Nobody can answer any more.
    func close() { closed = true; cancel() }
}

/// A connection for something other than a terminal (Files, AI Tools): an open terminal's when there is one, or its own.
@MainActor final class SideConnection {
    let host: Host
    let questions = ConnectQuestions()
    private lazy var signIn = SignIn(store: Vault.shared, asker: questions.asker { _ in })
    private var client: SSHClient?
    private var owned: [SSHClient] = []

    init(host: Host) { self.host = host }

    func open() async throws -> SSHClient {
        if let client, client.isConnected, borrowedIsFine { return client }
        close()
        // Not one that is locked or may lock: it would open the server without asking.
        if let s = Sessions.shared.open.first(where: { $0.host.id == host.id && $0.canShare }), let c = s.client { client = c; return c }
        let (c, jump) = try await signIn.connect(to: Vault.shared.host(host.id) ?? host)
        client = c; owned = [c] + [jump].compactMap { $0 }
        return c
    }
    private var borrowedIsFine: Bool { !owned.isEmpty || Sessions.shared.open.contains { $0.client === client && $0.canShare } }
    func close() {
        let old = owned
        owned = []; client = nil
        Task { for c in old { try? await c.close() } }
    }
    /// Closes the connection and any question. It can't be used after this.
    func end() { signIn.cancel(); questions.close(); close() }
}

// MARK: - Screens

extension View {
    /// Shows the questions of a connection on top of this view.
    func connectQuestions(_ q: ConnectQuestions, onCancel: @escaping () -> Void = {}) -> some View { modifier(ConnectQuestionCards(questions: q, onCancel: onCancel)) }
}

private struct ConnectQuestionCards: ViewModifier {
    @ObservedObject var questions: ConnectQuestions
    /// After Cancel, on either question.
    let onCancel: () -> Void
    func body(content: Content) -> some View {
        // Hidden from VoiceOver while a question is open. With .isModal on the card instead, its buttons couldn't be reached beside an iPad's sidebar.
        content.accessibilityHidden(questions.hostKey != nil || questions.password != nil).overlay {
            if let q = questions.hostKey { Dimmed { HostKeyCard(question: q) { ok in questions.answer(trust: ok); if !ok { onCancel() } } } }
            else if let q = questions.password { Dimmed { PasswordCard(question: q, remember: questions.remember) { a in questions.answer(a); if a == nil { onCancel() } } } }
        }
    }
}

/// A card in the middle, with the rest dimmed and out of reach. It scrolls when large text or the keyboard leaves too little room.
struct Dimmed<Card: View>: View {
    @ViewBuilder let card: Card
    var body: some View {
        GeometryReader { g in
            let tight = g.size.height < 340   // above the keyboard of an iPad or iPhone on its side
            ScrollView {
                card.padding(tight ? 14 : 18).frame(maxWidth: tight ? 460 : 380)
                    .background(.regularMaterial, in: .rect(cornerRadius: 22))
                    .padding(tight ? 6 : 16).frame(maxWidth: .infinity, minHeight: g.size.height)
            }.scrollBounceBehavior(.basedOnSize)
        }
        .background(SwiftUI.Color.black.opacity(0.45).ignoresSafeArea())
        .accessibilityElement(children: .contain)
    }
}

/// Two buttons of the same width, or one above the other when large text needs it.
struct ButtonPair<A: View, B: View>: View {
    @ViewBuilder let first: A
    @ViewBuilder let second: B
    var body: some View {
        ViewThatFits(in: .horizontal) { HStack(spacing: 8) { first; second }; VStack(spacing: 8) { second; first } }
    }
}
extension View {
    /// The label of a button that fills its card.
    func wideLabel() -> some View { font(.body.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 32) }
}

/// "First time connecting to this server. Trust it?" A key that changed never gets here: that connection is refused with a warning.
struct HostKeyCard: View {
    let question: HostKeyQuestion
    let answer: (Bool) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("First time connecting to this server. Trust it?").font(.headline).fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 4) {
                Text(question.address).fontWeight(.semibold)
                Text("If you can, check that this fingerprint matches the one your server or provider shows:").foregroundStyle(.secondary)
            }.font(.subheadline).fixedSize(horizontal: false, vertical: true)   // whole texts, also above the keyboard
            Text("\(question.type)\n\(question.fingerprint)").font(.footnote.monospaced()).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(SwiftUI.Color(uiColor: .tertiarySystemFill), in: .rect(cornerRadius: 10))
            ButtonPair {
                Button(role: .cancel) { answer(false) } label: { Text("Cancel").wideLabel() }.buttonStyle(.bordered).keyboardShortcut(.cancelAction)
            } second: {
                Button { answer(true) } label: { Text("Trust").wideLabel() }.buttonStyle(.borderedProminent)
            }
        }
        // Nothing to type here, and on an iPad on its side the keyboard would cover the buttons. It comes back once connected.
        .onAppear { for case let scene as UIWindowScene in UIApplication.shared.connectedScenes { for w in scene.windows { w.endEditing(true) } } }
    }
}

/// Asks for a password that isn't saved. It is saved only when "Remember password" is on, in the Keychain, and only after it worked.
struct PasswordCard: View {
    let question: PasswordQuestion
    @State var remember: Bool
    let answer: (PasswordAnswer?) -> Void
    @State private var password = ""
    @FocusState private var focused: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Password for \(question.user)@\(question.address)").font(.headline).accessibilityAddTraits(.isHeader)
            if question.refused {
                Text("The server didn't accept the password. Try again, or use an SSH key if this server takes no passwords.").font(.subheadline).fixedSize(horizontal: false, vertical: true).foregroundStyle(.red)
            }
            SecureField("Password", text: $password).textContentType(.password).focused($focused).submitLabel(.go).onSubmit(connect)
                .padding(12).background(SwiftUI.Color(uiColor: .tertiarySystemFill), in: .rect(cornerRadius: 10))
            Button { remember.toggle() } label: {
                Label("Remember password", systemImage: remember ? "checkmark.square.fill" : "square").frame(maxWidth: .infinity, minHeight: 32, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).font(.subheadline).accessibilityAddTraits(remember ? .isSelected : [])
            ButtonPair {
                Button(role: .cancel) { answer(nil) } label: { Text("Cancel").wideLabel() }.buttonStyle(.bordered).keyboardShortcut(.cancelAction)
            } second: {
                Button(action: connect) { Text("Connect").wideLabel() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(password.isEmpty)
            }
        }
        .onAppear { focused = true }
    }
    private func connect() { if !password.isEmpty { answer(PasswordAnswer(password: password, remember: remember)) } }
}
