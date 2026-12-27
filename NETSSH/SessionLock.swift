import SwiftUI
import LocalAuthentication

// MARK: - Session lock
//
// Asks for Face ID / Touch ID / the device passcode before showing an SSH session that is
// already connected. The SSH connection keeps running while the session is locked; only
// showing it and typing in it wait for the unlock.
//
// Settings (Security & Privacy › Open sessions) and the per-host "Ask for Face ID to open"
// switch are local to this device: they are not part of the sync payload.

/// The whole-app lock (Face ID / PIN when NET SSH opens). Kept here so session locks can
/// wait for it and so one unlock covers both.
@MainActor
final class AppLock: ObservableObject {
    static let shared = AppLock()
    @Published var locked = Vault.shared.settings.useFaceID || Vault.shared.settings.usePIN {
        didSet { LockCurtain.shared.refresh() }   // the lock screen has its own window (LockCurtain.swift)
    }
}

enum SessionLockPolicy {
    /// true when opening this host's sessions should ask first.
    @MainActor static func applies(to host: Host) -> Bool {
        let s = Vault.shared.settings
        guard s.sessionLock == true else { return false }
        if s.sessionLockAllHosts ?? true { return true }
        // Read the saved host, so a switch changed after connecting still counts.
        return (Vault.shared.hosts.first { $0.id == host.id } ?? host).askToOpen == true
    }

    /// Minutes a session may stay out of view before it asks again. 0 = every time.
    @MainActor static var graceMinutes: Int { Vault.shared.settings.sessionLockMinutes ?? 1 }

    /// Face ID / Touch ID only, or also the passcode. A Mac without Touch ID always allows its password.
    @MainActor static var policy: LAPolicy {
        if Platform.isMac { return .deviceOwnerAuthentication }
        return Vault.shared.settings.sessionLockBiometricOnly == true ? .deviceOwnerAuthenticationWithBiometrics : .deviceOwnerAuthentication
    }

    /// Whether this device can ask at all (a passcode is set, or biometrics are enrolled).
    static var available: Bool { LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) }
}

extension TerminalSession {
    /// Call when the session goes out of view (another session picked, terminal hidden, app in background).
    @MainActor func noteHidden() {
        if hiddenSince == nil { hiddenSince = Date() }
    }

    /// Call when the session comes into view. Locks it if it has been out of view for too long.
    @MainActor func checkLock() {
        defer { hiddenSince = nil }
        guard !locked, let since = hiddenSince, SessionLockPolicy.applies(to: host) else { return }
        let grace = Double(SessionLockPolicy.graceMinutes * 60)
        if grace == 0 || Date().timeIntervalSince(since) >= grace { locked = true }
    }

    @MainActor func unlock() { locked = false; hiddenSince = nil }
}

/// Covers a locked session: the terminal behind it is blurred and takes no input.
struct SessionLockView: View {
    @ObservedObject var session: TerminalSession
    @EnvironmentObject var sessions: Sessions
    @ObservedObject var appLock = AppLock.shared
    @Environment(\.scenePhase) var phase
    @State var error: String?
    @State var asking = false
    @State var autoAsked = false

    var biometricOnly: Bool { SessionLockPolicy.policy == .deviceOwnerAuthenticationWithBiometrics }

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: Biometry.symbol).font(.system(size: 52, weight: .light))
            Text("Session locked").font(.title2.bold())
            Text("\(session.host.title) is \(session.connected ? "still connected" : "still open"). Unlock to see and type in it.")
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 300)
            if let error { Text(error).font(.caption).foregroundStyle(.red).multilineTextAlignment(.center).frame(maxWidth: 300) }
            Button { ask(SessionLockPolicy.policy) } label: {
                Text("Unlock with \(Biometry.name)").font(.headline).frame(minWidth: 240, minHeight: 50)
            }
            .buttonStyle(.borderedProminent).buttonBorderShape(.roundedRectangle(radius: 14)).padding(.top, 10)
            .disabled(asking)
            if !biometricOnly && !Platform.isMac {
                Button("Use Passcode") { ask(.deviceOwnerAuthentication) }.frame(minWidth: 240, minHeight: 44).disabled(asking)
            }
            Button("Close Session", role: .destructive) { sessions.close(session) }.frame(minWidth: 240, minHeight: 44)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.ultraThinMaterial)
        .onAppear { autoAsk() }
        .onChange(of: appLock.locked) { _, _ in autoAsk() }
        .onChange(of: phase) { _, p in if p == .active { autoAsk() } }
    }

    /// Asks on its own once as the lock appears, but never on top of the app lock or while in the
    /// background. After a cancel it waits for a tap, so the prompt doesn't loop.
    func autoAsk() {
        guard !autoAsked, !appLock.locked, phase == .active, !asking else { return }
        autoAsked = true
        ask(SessionLockPolicy.policy)
    }

    func ask(_ policy: LAPolicy) {
        let ctx = LAContext()
        ctx.localizedCancelTitle = "Cancel"
        var e: NSError?
        guard ctx.canEvaluatePolicy(policy, error: &e) else {
            error = policy == .deviceOwnerAuthenticationWithBiometrics
                ? "\(Biometry.name) isn't set up on this device. Turn off \"\(Biometry.name) only\" in Settings › Security & Privacy, or close this session."
                : "Set a passcode in iOS Settings to unlock sessions, or close this session."
            return
        }
        asking = true
        ctx.evaluatePolicy(policy, localizedReason: "Open \(session.host.title)") { ok, err in
            DispatchQueue.main.async {
                asking = false
                if ok { error = nil; session.unlock() }
                else if let la = err as? LAError, la.code != .userCancel, la.code != .systemCancel, la.code != .appCancel {
                    error = la.localizedDescription
                }
            }
        }
    }
}

/// Settings › Security & Privacy › Open sessions.
struct SessionLockSettings: View {
    @EnvironmentObject var v: Vault
    @Environment(\.scenePhase) var phase
    /// Asked when the page opens and when the user comes back from iOS Settings, not each time the page is drawn.
    @State var available = SessionLockPolicy.available

    var body: some View {
        Section {
            Toggle("Ask before opening a session", isOn: Binding(get: { v.settings.sessionLock == true }, set: { v.settings.sessionLock = $0 }))
                .disabled(!available && v.settings.sessionLock != true)
            if v.settings.sessionLock == true {
                if !Platform.isMac {
                    Picker("Ask with", selection: Binding(get: { v.settings.sessionLockBiometricOnly == true }, set: { v.settings.sessionLockBiometricOnly = $0 })) {
                        Text("\(Biometry.name) or Passcode").tag(false)
                        Text("\(Biometry.name) only").tag(true)
                    }
                }
                Picker("Ask again", selection: Binding(get: { v.settings.sessionLockMinutes ?? 1 }, set: { v.settings.sessionLockMinutes = $0 })) {
                    Text("Every time").tag(0); Text("After 1 min").tag(1); Text("After 5 min").tag(5); Text("After 15 min").tag(15)
                }
                Picker("Applies to", selection: Binding(get: { v.settings.sessionLockAllHosts ?? true }, set: { v.settings.sessionLockAllHosts = $0 })) {
                    Text("All hosts").tag(true); Text("Only hosts I mark").tag(false)
                }
            }
        } header: {
            Text("Open sessions")
        } footer: {
            Text(available
                 ? "When you open a session that is already connected, NET SSH asks for \(Biometry.name) first\(Platform.isMac || v.settings.sessionLockBiometricOnly == true ? "" : ". If \(Biometry.name) fails, your passcode works"). The session stays connected while it is locked."
                 : "Set a passcode on this device to use this.")
        }
        .onChange(of: phase) { _, p in if p == .active { available = SessionLockPolicy.available } }
    }
}

extension Biometry {
    /// SF Symbol for this device's unlock method.
    static var symbol: String {
        switch type {
        case .faceID: return "faceid"
        case .touchID: return "touchid"
        case .opticID: return "opticid"
        default: return "lock.fill"
        }
    }
}
