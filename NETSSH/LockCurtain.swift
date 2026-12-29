import SwiftUI
import UIKit
import SwiftTerm

// MARK: - Lock curtain
//
// Shows the app lock and the privacy blur in a window of their own, above everything else.
// On iPhone the terminal is a full-screen cover, and the editors, SFTP and snippets are sheets.
// Those are shown above the app's root view, so a lock drawn inside the root view was hidden
// behind them and the terminal stayed readable and usable.
//
// The window exists only while there is something to show, so it can't block touches otherwise.

@MainActor
final class LockCurtain {
    static let shared = LockCurtain()

    private enum Cover { case off, blur, lock }
    private var cover = Cover.off
    private var window: UIWindow?
    private var active = true
    private var terminalHadKeyboard = false
    private var tries = 0

    private init() {
        // Safety net: if SwiftUI ever misses the change back to active, the blur must not stay up.
        // It waits a moment so the auto-lock check runs first and nothing shows for an instant.
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(500))
                if UIApplication.shared.applicationState == .active { LockCurtain.shared.update(active: true) }
            }
        }
    }

    /// Call when the app becomes active or inactive.
    func update(active: Bool) {
        self.active = active; tries = 0
        refresh()
    }

    /// Makes the window match the lock. `AppLock.locked` calls this each time it is set, so unlocking
    /// always takes the lock screen away.
    func refresh() {
        let wanted: Cover = AppLock.shared.locked ? .lock : (active ? .off : .blur)
        // On iPad and Mac the app's window can be closed and opened again; the old curtain is gone with it.
        let attached = window?.windowScene.map { UIApplication.shared.connectedScenes.contains($0) } ?? false
        guard wanted != cover || (wanted != .off && !attached) else { return }

        let old = window
        let wasLock = cover == .lock
        let scene = currentScene
        window = nil
        cover = .off
        if wanted != .off {
            if let scene {
                window = makeWindow(wanted, in: scene)
                cover = wanted
            } else if tries < 50 {
                // Cold start: the scene isn't connected yet. Try again in a moment. On a Mac the window may be closed: the next one calls update().
                tries += 1
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(100))
                    self.refresh()
                }
            }
        }
        if wasLock && cover != .lock {
            // Typing goes to the key window, so hand that back to the app.
            scene?.windows.first(where: { $0.windowLevel == .normal && !$0.isHidden })?.makeKey()
        }
        old?.isHidden = true
        Task { @MainActor in
            // A moment later, so SwiftUI has finished the update that led here (typing the PIN, say).
            old?.rootViewController = nil
            if self.cover == .off { self.giveKeyboardBack() }
        }
    }

    private var currentScene: UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .filter { $0.session.role == .windowApplication }
        return scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
    }

    /// Each lock gets a new window and a new LockView, so it starts clean and asks for Face ID once.
    private func makeWindow(_ kind: Cover, in scene: UIWindowScene) -> UIWindow {
        let w = UIWindow(windowScene: scene)
        w.windowLevel = .alert + 1
        if kind == .lock {
            w.rootViewController = UIHostingController(rootView: LockCurtainView())
            w.accessibilityViewIsModal = true   // VoiceOver must not read what is behind the lock
            // The keyboard floats above every window, so put it away or people could keep typing in the terminal.
            if Sessions.shared.active?.terminalView.isFirstResponder == true { terminalHadKeyboard = true }
            for other in scene.windows { other.endEditing(true) }
            w.makeKeyAndVisible()               // key, so the PIN field gets the keyboard
        } else {
            let blur = UIHostingController(rootView: Rectangle().fill(.ultraThinMaterial).ignoresSafeArea())
            blur.view.backgroundColor = .clear
            w.rootViewController = blur
            w.isHidden = false                  // visible, but the app's window stays key
        }
        return w
    }

    private func giveKeyboardBack() {
        guard terminalHadKeyboard else { return }
        terminalHadKeyboard = false
        // A session with its own lock takes the keyboard back itself when it unlocks (TerminalScreen).
        if let s = Sessions.shared.active, !s.locked { _ = s.terminalView.becomeFirstResponder() }
    }
}

/// The lock screen as shown in the curtain window, which doesn't inherit the app's environment.
private struct LockCurtainView: View {
    @ObservedObject var appLock = AppLock.shared
    @ObservedObject var vault = Vault.shared
    var body: some View {
        LockView(locked: $appLock.locked)
            .environmentObject(vault)
            .environmentObject(Sessions.shared)
            .preferredColorScheme(preferredScheme(vault.settings))
    }
}
