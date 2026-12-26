import Foundation
import Sentry

/// Crash and error reporting (Sentry), built so that no personal data leaves the device.
///
/// What is sent: the stack trace, exception type, app and OS version, device model, locale and the device's state
/// (such as free memory, battery level and Wi-Fi or cellular). At each start, a session with a random install ID.
/// What is never sent: hostnames, IPs, usernames, labels, keys, passwords, terminal text, the user's file paths,
/// email addresses, the device name, breadcrumbs, screenshots or view hierarchies.
///
/// - Off when there is no key (`SentryDSN` in Info.plist, from Support/Sentry.xcconfig), in Debug builds, in the simulator,
///   and when the user turns off Settings → Security & Privacy → Send Crash Reports.
/// - Every event passes through `scrub(_:)`, which also replaces every hostname, username and label
///   that is saved in the user's vault, so even an error message that quotes a host is cleaned.
enum CrashReporting {
    private static let lock = NSLock()
    private static var vaultStrings: [String] = []
    private static var started = false

    static var dsn: String {
        (Bundle.main.object(forInfoDictionaryKey: "SentryDSN") as? String ?? "").trimmingCharacters(in: .whitespaces)
    }

    /// The app was built with a key. Without one nothing is ever sent, and Settings doesn't show the switch.
    static var hasKey: Bool { !dsn.isEmpty && !dsn.hasPrefix("$(") }

    /// Call once at launch, after the vault is loaded, and again whenever the setting changes.
    @MainActor static func apply(_ vault: Vault) {
        rememberVaultStrings(vault)
        let wanted = vault.settings.sendCrashReports ?? true
        #if targetEnvironment(simulator)
        let allowed = false
        #else
        let allowed = hasKey
        #endif
        if wanted && allowed && !started {
            start()
        } else if (!wanted || !allowed) && started {
            SentrySDK.close()
            started = false
        }
    }

    /// Keeps a copy of the strings that must never appear in a report. Cheap; called on each vault save.
    @MainActor static func rememberVaultStrings(_ vault: Vault) {
        var s = Set<String>()
        for h in vault.hosts { s.insert(h.hostname); s.insert(h.username); s.insert(h.label) }
        for k in vault.keys { s.insert(k.label) }
        for i in vault.identities { s.insert(i.label); s.insert(i.username) }
        for g in vault.groups { s.insert(g.name) }
        for kh in vault.knownHosts { s.insert(kh.host) }
        for f in vault.forwards { s.insert(f.label); s.insert(f.destination) }
        let list = s.filter { $0.count >= 2 }.sorted { $0.count > $1.count }   // longest first
        lock.lock(); vaultStrings = list; lock.unlock()
    }

    private static func start() {
        SentrySDK.start { o in
            o.dsn = dsn
            o.environment = isTestFlight ? "testflight" : "production"
            o.sendDefaultPii = false

            // Only crashes, errors and app hangs. No tracing, profiling, replay, logs or metrics.
            o.tracesSampleRate = nil
            o.enableAutoPerformanceTracing = false
            o.enableUIViewControllerTracing = false
            o.enableUserInteractionTracing = false
            o.enableNetworkTracking = false
            o.enableFileIOTracing = false
            o.enableCoreDataTracing = false
            o.enableLogs = false
            o.enableMetrics = false
            o.sessionReplay.sessionSampleRate = 0
            o.sessionReplay.onErrorSampleRate = 0

            // No breadcrumbs at all: touch, navigation and network breadcrumbs can carry host names.
            o.maxBreadcrumbs = 0
            o.enableAutoBreadcrumbTracking = false
            o.enableNetworkBreadcrumbs = false
            o.enableCaptureFailedRequests = false
            o.beforeBreadcrumb = { _ in nil }

            o.attachScreenshot = false
            o.attachViewHierarchy = false
            o.reportAccessibilityIdentifier = false

            o.beforeSend = { scrub($0) }
        }
        started = true
    }

    private static var isTestFlight: Bool {
        Bundle.main.appStoreReceiptURL?.lastPathComponent == "sandboxReceipt"
    }

    // MARK: - Scrubbing

    /// Removes everything that could identify the user, their servers or their data.
    static func scrub(_ e: Event) -> Event? {
        e.user = nil
        e.serverName = nil
        e.request = nil
        e.extra = nil
        e.breadcrumbs = nil
        e.message = e.message.map { m in SentryMessage(formatted: clean(m.formatted)) }
        e.exceptions?.forEach {
            $0.value = $0.value.map(clean)
            // Repeats the reason of the crash as it was, and an error's details.
            $0.mechanism?.desc = nil
            $0.mechanism?.data = nil
        }
        e.threads?.forEach { $0.name = $0.name.map(redactKnown) }
        // Where the app and its libraries are on the device: on a Mac that can include the user's name.
        e.debugMeta?.forEach { $0.codeFile = $0.codeFile.map(cleanPath) }
        let stacks = [e.stacktrace] + (e.exceptions ?? []).map(\.stacktrace) + (e.threads ?? []).map(\.stacktrace)
        for stack in stacks { stack?.frames.forEach { $0.package = $0.package.map(cleanPath) } }
        if let ctx = e.context {
            var kept: [String: [String: Any]] = [:]
            for key in ["os", "device", "app", "runtime"] {
                guard var c = ctx[key] else { continue }
                if key == "device" { c["name"] = nil }   // the user's name for it, e.g. "Sam's iPhone"
                c["device_app_hash"] = nil
                kept[key] = c
            }
            e.context = kept
        }
        return e
    }

    private static let patterns: [NSRegularExpression] = [
        #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+"#,                                   // email, user@host
        #"\b\d{1,3}(?:\.\d{1,3}){3}(?::\d+)?\b"#,                               // IPv4[:port]
        #"(?:[0-9A-Fa-f]{0,4}:){2,7}[0-9A-Fa-f]{1,4}"#,                         // IPv6
        #"[a-zA-Z][a-zA-Z0-9+.-]*://\S+"#,                                       // URLs
        #"(?:/Users|/home|/root|/var/mobile|/private)/\S*"#,                     // file paths
        #"\b[a-z0-9-]+(?:\.[a-z0-9-]+)*\.(?:local|lan|home|internal|[a-z]{2,24})\b"#, // lowercase host names
        #"-----BEGIN[\s\S]*?(?:-----END[^-]*-----|$)"#,                         // PEM blocks
        #"\b(?:ssh-(?:rsa|ed25519|dss)|ecdsa-sha2-\S+)\s+\S+"#,                  // public keys
        #"[A-Za-z0-9+/=]{40,}"#,                                                 // long base64
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    private static let personalPaths = [#"(?<=/Users/)[^/]+"#, #"(?<=/Application/)[0-9A-Fa-f-]{36}"#]
        .compactMap { try? NSRegularExpression(pattern: $0) }

    /// Keeps where a library is, without the user's folder name or the ID of this installation.
    static func cleanPath(_ path: String) -> String { replace(personalPaths, in: path) }

    /// Replaces what is saved in the vault: hostnames, usernames and labels.
    static func redactKnown(_ text: String) -> String {
        lock.lock(); let known = vaultStrings; lock.unlock()
        return known.reduce(text, redact)
    }

    /// A two-letter name, such as a server called "pi", only counts as a whole word. Otherwise "ping" would go too.
    static func redact(_ text: String, _ name: String) -> String {
        if name.count > 2 { return text.replacingOccurrences(of: name, with: "[redacted]", options: .caseInsensitive) }
        let word = "(?<![A-Za-z0-9])" + NSRegularExpression.escapedPattern(for: name) + "(?![A-Za-z0-9])"
        return text.replacingOccurrences(of: word, with: "[redacted]", options: [.regularExpression, .caseInsensitive])
    }

    static func clean(_ text: String) -> String { replace(patterns, in: redactKnown(text)) }

    private static func replace(_ patterns: [NSRegularExpression], in text: String) -> String {
        var t = text
        for p in patterns {
            t = p.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: "[redacted]")
        }
        return t
    }
}
