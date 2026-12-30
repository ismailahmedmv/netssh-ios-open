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
    /// Set when Face ID, Touch ID or the device passcode took the lock away. The app's own PIN doesn't count for locked
    /// sessions, because anyone holding the unlocked device can set a new one.
    var openedByOwner = false
    @Published var locked = Vault.shared.settings.useFaceID || Vault.shared.settings.usePIN {
        didSet { if locked { openedByOwner = false }; LockCurtain.shared.refresh() }   // the lock screen has its own window (LockCurtain.swift)
    }
}

/// Starts both locks on a Mac, when another app is in front, NET SSH is hidden, or the Mac or its screen sleeps. A Mac app may
/// never be told that it is in the background, and its window can be closed, so no view is part of this. Does nothing on iPhone and iPad.
@MainActor
final class MacAway: ObservableObject {
    static let shared = MacAway()
    /// The user is somewhere else, so nothing may ask for Touch ID or the password now.
    @Published private(set) var away = false
    private var clock = AwayClock()
    private var timer: Task<Void, Never>?
    /// The sessions that were on screen when the user left. The others stay hidden on return.
    private var shown: [TerminalSession] = []

    /// Called once as the app starts.
    func start() {
        guard Platform.isMac, timer == nil else { return }
        timer = Task {}
        // UIKit has no names for these. AppKit is always loaded in a Mac app made with Catalyst.
        listen(.default, "NSApplicationDidResignActiveNotification", .otherApp, leaves: true)
        listen(.default, "NSApplicationDidBecomeActiveNotification", .otherApp, leaves: false)
        #if targetEnvironment(macCatalyst)
        guard let center = NSClassFromString("NSWorkspace")?.value(forKeyPath: "sharedWorkspace.notificationCenter") as? NotificationCenter else {
            NSLog("NET SSH: the locks don't notice sleep"); return
        }
        for (name, reason, leaves) in [("WillSleep", .sleep, true), ("DidWake", .sleep, false), ("ScreensDidSleep", .screenOff, true), ("ScreensDidWake", .screenOff, false),
                                       ("SessionDidResignActive", .otherUser, true), ("SessionDidBecomeActive", .otherUser, false)] as [(String, AwayClock.Reason, Bool)] {
            listen(center, "NSWorkspace\(name)Notification", reason, leaves: leaves)
        }
        #endif
    }
    private func listen(_ center: NotificationCenter, _ name: String, _ reason: AwayClock.Reason, leaves: Bool) {
        // No queue: the work is done before macOS goes on, for example to sleep. AppKit posts these on the main thread.
        center.addObserver(forName: Notification.Name(name), object: nil, queue: nil) { _ in
            MainActor.assumeIsolated {
                if leaves { MacAway.shared.clock.leave(reason, now: .now) } else { MacAway.shared.clock.comeBack(reason) }
                MacAway.shared.check()
            }
        }
    }

    func questionOpens() { clock.questionOpens() }
    func questionClosed(ok: Bool) { clock.questionClosed(ok: ok, now: .now); check() }

    /// Locks what is due, and looks again when the next lock is.
    private func check() {
        let now = ContinuousClock.now, settings = Vault.shared.settings
        guard let left = clock.leftAt else { return }
        let app = Duration.seconds(settings.autoLockMinutes * 60), session = Duration.seconds(SessionLockPolicy.graceMinutes * 60)
        let isAway = clock.isAway(now: now)
        // Before the locks: a lock that appears asks at once, unless the user is away.
        if away != isAway { away = isAway }
        Account.shared.away = isAway
        if isAway { for s in Sessions.shared.open where s.hiddenSince == nil { shown.append(s); s.noteHidden(since: left) } }
        if settings.useFaceID || settings.usePIN, !AppLock.shared.locked, clock.isDue(after: app, now: now) { AppLock.shared.locked = true }
        if clock.isDue(after: session, now: now) { Sessions.shared.open.forEach { if SessionLockPolicy.applies(to: $0.host) { $0.locked = true } } }
        if clock.isBack { clock.settle(); shown.forEach { $0.checkLock() }; shown = [] }
        if !isAway { Account.shared.openHeldLink() }
        timer?.cancel()
        guard let next = clock.nextCheck(graces: [app, session], now: now) else { return }
        timer = Task { try? await Task.sleep(until: next, clock: .continuous); if !Task.isCancelled { self.check() } }
    }
}

enum SessionLockPolicy {
    /// true when opening this host's sessions should ask first.
    @MainActor static func applies(to host: Host) -> Bool {
        let s = Vault.shared.settings
        guard s.sessionLock == true else { return false }
        if s.sessionLockAllHosts ?? true { return true }
        // One yes is enough. The saved host can lose its mark without the owner: deleted and back by sync or from a backup.
        // When the owner takes the mark off, the host form takes it off the open sessions too.
        return host.askToOpen == true || Vault.shared.host(host.id)?.askToOpen == true
    }

    /// true when the saved host or one of its open sessions has the mark.
    @MainActor static func isMarked(_ id: UUID) -> Bool {
        Vault.shared.host(id)?.askToOpen == true || Sessions.shared.open.contains { $0.host.id == id && $0.host.askToOpen == true }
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

    /// Unlocking the app counts for locked sessions too, so it doesn't ask twice in a row. Not when only Face ID may
    /// open them, because the app lock also takes the passcode.
    @MainActor static func appUnlocked() {
        let owner = AppLock.shared.openedByOwner
        AppLock.shared.openedByOwner = false
        if owner, policy == .deviceOwnerAuthentication { Sessions.shared.open.forEach { $0.unlock() } }
    }

    /// Asks before a change that makes the lock weaker. nil: go on. Otherwise what to tell the user, "" for nothing.
    @MainActor static func refusal(_ reason: String) async -> String? {
        let ctx = LAContext()
        var policy = policy, e: NSError?
        if policy == .deviceOwnerAuthenticationWithBiometrics, !ctx.canEvaluatePolicy(policy, error: &e) {
            // Locked after failed tries: the passcode must not get around "Face ID only".
            if e?.code == LAError.Code.biometryLockout.rawValue { return "\(Biometry.name) is locked after too many tries. Lock this \(Platform.deviceName), unlock it with the passcode and try again." }
            // Switched off for NET SSH in iOS Settings, which needs no passcode.
            if e?.code == LAError.Code.biometryNotAvailable.rawValue, ctx.biometryType != .none { return "Allow NET SSH to use \(Biometry.name) in iOS Settings, then try again." }
            // Not set up any more: only someone who knows the passcode can have done that.
            policy = .deviceOwnerAuthentication
        }
        guard ctx.canEvaluatePolicy(policy, error: nil) else { return nil }   // no passcode on this device, so there is nothing to ask for
        MacAway.shared.questionOpens()
        let ok = await withCheckedContinuation { c in ctx.evaluatePolicy(policy, localizedReason: reason) { ok, _ in c.resume(returning: ok) } }
        MacAway.shared.questionClosed(ok: ok)
        return ok ? nil : ""
    }
}

extension TerminalSession {
    /// Call when the session goes out of view (another session picked, terminal hidden, app in background).
    @MainActor func noteHidden(since: ContinuousClock.Instant = .now) {
        if hiddenSince == nil { hiddenSince = since }
    }

    /// Call when the session comes into view. Locks it if it has been out of view for too long.
    @MainActor func checkLock() {
        defer { hiddenSince = nil }
        if needsUnlock { locked = true }
    }

    /// true when showing the session now would ask first.
    @MainActor var needsUnlock: Bool {
        if locked { return true }
        guard let since = hiddenSince, SessionLockPolicy.applies(to: host) else { return false }
        let grace = SessionLockPolicy.graceMinutes
        return grace == 0 || since.duration(to: .now) >= .seconds(grace * 60)
    }

    /// true when Files and AI Tools may use this session's connection: it is on screen, or its host has no lock.
    /// Something that is out of view could be locked while they are still open.
    @MainActor var canShare: Bool { connected && !locked && (hiddenSince == nil || !SessionLockPolicy.applies(to: host)) }

    /// The owner unlocked this session or the app. Out of view its time starts again; on screen it has none.
    /// A connection that was lost while it was locked waited for this.
    @MainActor func unlock() {
        locked = false
        if hiddenSince != nil { hiddenSince = .now }
        if !connected { Task { await returned(paused: true) } }
    }
}

/// Covers a locked session: the terminal behind it is blurred and takes no input.
struct SessionLockView: View {
    @ObservedObject var session: TerminalSession
    @EnvironmentObject var sessions: Sessions
    @ObservedObject var appLock = AppLock.shared
    @ObservedObject var macAway = MacAway.shared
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
        .onChange(of: macAway.away) { _, away in if !away { autoAsk() } }
    }

    /// Asks on its own once as the lock appears, but never on top of the app lock or while in the
    /// background. After a cancel it waits for a tap, so the prompt doesn't loop.
    func autoAsk() {
        guard !autoAsked, !appLock.locked, !macAway.away, phase == .active, !asking else { return }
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
        MacAway.shared.questionOpens()
        ctx.evaluatePolicy(policy, localizedReason: "Open \(session.host.title)") { ok, err in
            DispatchQueue.main.async {
                asking = false
                MacAway.shared.questionClosed(ok: ok)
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
    @State var asking = false
    @State var problem: String?

    /// Changes a lock setting. When that makes the lock weaker, the owner has to show that it is them.
    func change(weaker: Bool, _ apply: @escaping () -> Void) {
        guard weaker, v.settings.sessionLock == true else { apply(); return }
        guard !asking else { return }
        asking = true
        Task {
            let refusal = await SessionLockPolicy.refusal("Change how open sessions are locked")
            asking = false
            if let refusal { problem = refusal.isEmpty ? nil : refusal } else { apply() }
        }
    }

    var body: some View {
        Section {
            Toggle("Ask before opening a session", isOn: Binding(get: { v.settings.sessionLock == true }, set: { on in change(weaker: !on) { v.settings.sessionLock = on } }))
                .disabled(!available && v.settings.sessionLock != true)
            if v.settings.sessionLock == true {
                if !Platform.isMac {
                    Picker("Ask with", selection: Binding(get: { v.settings.sessionLockBiometricOnly == true }, set: { only in change(weaker: !only) { v.settings.sessionLockBiometricOnly = only } })) {
                        Text("\(Biometry.name) or Passcode").tag(false)
                        Text("\(Biometry.name) only").tag(true)
                    }
                }
                Picker("Ask again", selection: Binding(get: { v.settings.sessionLockMinutes ?? 1 }, set: { m in change(weaker: m > (v.settings.sessionLockMinutes ?? 1)) { v.settings.sessionLockMinutes = m } })) {
                    Text("Every time").tag(0); Text("After 1 min").tag(1); Text("After 5 min").tag(5); Text("After 15 min").tag(15)
                }
                Picker("Applies to", selection: Binding(get: { v.settings.sessionLockAllHosts ?? true }, set: { all in change(weaker: !all) { v.settings.sessionLockAllHosts = all } })) {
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
        .disabled(asking)
        .onChange(of: phase) { _, p in if p == .active { available = SessionLockPolicy.available } }
        .alert("Nothing was changed", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) { Button("OK") {} } message: { Text(problem ?? "") }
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
