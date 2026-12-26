import Foundation

/// Remote switches: turn a feature off for everyone without a new release, if it turns out to be broken.
///
/// The app reads one small public file, `switches.json` on the NET SSH website (GitHub Pages), at launch and then at most
/// once an hour, before it syncs or adds a key to a server.
/// It sends nothing: no account, device ID, host or key. It's a plain GET with no cookies and no cache.
/// If the file is missing, unreadable or the phone is offline, every feature stays on (last saved state is used).
///
/// File format (one list per platform; Android and Windows read their own key):
///
///     { "apple": { "off": { "sync": "Sync is paused while we fix a problem. Your hosts are safe on this device." } },
///       "android": { "off": {} }, "windows": { "off": {} } }
///
/// To turn a feature off: add its name to `apple.off` with a short message for users, and push the website repo.
/// To turn it back on: remove it. Names in use are listed in `RemoteSwitches.Name`.
enum RemoteSwitches {
    enum Name: String, CaseIterable {
        case sync          // iCloud and Google Drive sync, and the old account's sync
        case installKey    // "Add SSH key to server"
    }

    static let url = URL(string: "https://ismailahmedmv.github.io/netssh/switches.json")
    private static let storeKey = "netssh-remote-switches-off"

    /// True unless the switch file turns this feature off.
    static func isOn(_ name: Name) -> Bool { offMessage(name) == nil }

    /// The message to show when a feature is off, or nil when it's on.
    static func offMessage(_ name: Name) -> String? {
        (UserDefaults.standard.dictionary(forKey: storeKey) as? [String: String])?[name.rawValue]
    }

    @MainActor private static var lastCheck: Date?
    @MainActor private static var check: Task<Void, Never>?

    /// Reads the switches again if the last check is an hour old, and waits for a check that is running. Call it before
    /// using a feature that has a switch, so a feature that was turned off doesn't run once more.
    @MainActor static func refreshIfOld() async {
        if check == nil, lastCheck.map({ Date().timeIntervalSince($0) > 3600 }) ?? true {
            lastCheck = Date()
            check = Task { await refresh(); check = nil }
        }
        await check?.value
    }

    /// Fetch the switch file and save which features are off. Failures keep the last state.
    private static func refresh() async {
        guard let url else { return }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 10
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil
        config.httpAdditionalHeaders = ["User-Agent": "NETSSH"]
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, response) = try? await session.data(from: url),
              let http = response as? HTTPURLResponse else { return }
        if http.statusCode == 404 { save([:]); return }   // no file means nothing is switched off
        guard http.statusCode == 200, let off = parse(data) else { return }
        save(off)
    }

    /// Parses the file; nil if it isn't valid, so a broken file never switches features off.
    static func parse(_ data: Data) -> [String: String]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        guard let apple = root["apple"] as? [String: Any] else { return [:] }
        guard let off = apple["off"] as? [String: Any] else { return [:] }
        var result: [String: String] = [:]
        for (key, value) in off where Name(rawValue: key) != nil {
            let message = (value as? String).flatMap { $0.isEmpty ? nil : $0 }
            result[key] = message ?? "This feature is turned off for now. Please check for an app update."
        }
        return result
    }

    private static func save(_ off: [String: String]) { UserDefaults.standard.set(off, forKey: storeKey) }
}
