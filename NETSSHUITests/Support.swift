import XCTest

/// What the screen tests share: starting the app with made-up data, finding rows and buttons on iPhone, iPad and Mac,
/// and keeping pictures. `scripts/ui-tests.sh` runs them. All hosts, names and keys here are made up.
class ScreenTestCase: XCTestCase {
    let app = XCUIApplication(bundleIdentifier: "com.picad.netssh")
    let env = ProcessInfo.processInfo.environment
    /// iPad and Mac show a sidebar instead of tabs.
    var split: Bool { UIDevice.current.userInterfaceIdiom != .phone }
    var isMac: Bool {
        #if targetEnvironment(macCatalyst)
        return true
        #else
        return false
        #endif
    }
    static let largest = "UICTContentSizeCategoryAccessibilityXXXL"

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
        #if !targetEnvironment(macCatalyst)
        if split { XCUIDevice.shared.orientation = .landscapeLeft }
        #endif
    }
    override func tearDown() { app.terminate(); super.tearDown() }

    // MARK: Data

    /// The app's own folder in the simulator. A simulator's folders are plain folders on the Mac, so the test can fill them.
    lazy var container: URL? = findContainer()
    private func findContainer() -> URL? {
        #if targetEnvironment(macCatalyst)
        // Only on a machine that is thrown away afterwards: this is where a real user's data would be.
        return env["NETSSH_THROWAWAY_MAC"] == "yes" ? URL(fileURLWithPath: NSHomeDirectory()) : nil
        #else
        let all = URL(fileURLWithPath: NSHomeDirectory()).deletingLastPathComponent()
        return (try? FileManager.default.contentsOfDirectory(at: all, includingPropertiesForKeys: nil))?.first {
            NSDictionary(contentsOf: $0.appendingPathComponent(".com.apple.mobile_container_manager.metadata.plist"))?["MCMMetadataIdentifier"] as? String == "com.picad.netssh"
        }
        #endif
    }
    var vaultFile: URL { container!.appendingPathComponent("Library/Application Support/vault.json") }

    /// Starts the app. `vault` replaces its data, `secrets` are what the Keychain would hold (account name: value).
    func start(_ vault: TestVault? = nil, secrets: [String: String] = [:], textSize: String? = nil) throws {
        app.terminate()
        if let vault {
            if container == nil, !isMac { app.launch(); app.terminate(); container = findContainer() }
            _ = try XCTUnwrap(container, "The app's folder wasn't found")
            try FileManager.default.createDirectory(at: vaultFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try vault.json().write(to: vaultFile)
        }
        app.launchArguments = []
        // Read before the stored value. The quotes and \n are the property list form, which these arguments may have.
        for (k, v) in secrets { app.launchArguments += ["-sim-" + k, "\"" + v.replacingOccurrences(of: "\n", with: "\\n") + "\""] }
        if let textSize { app.launchArguments += ["-UIPreferredContentSizeCategoryName", textSize] }
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30))
    }

    /// The data as the app saved it.
    func saved() throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: vaultFile)) as? [String: Any])
    }
    func savedList(_ name: String) throws -> [[String: Any]] { try XCTUnwrap(try saved()[name] as? [[String: Any]]) }
    func savedSetting(_ name: String) throws -> Any? { (try saved()["settings"] as? [String: Any])?[name] }

    func eventually(_ what: String, timeout: TimeInterval = 10, file: StaticString = #filePath, line: UInt = #line, _ ok: () throws -> Bool) {
        let end = Date() + timeout
        while Date() < end {
            if (try? ok()) == true { return }
            RunLoop.current.run(until: Date() + 0.25)
        }
        keep("failed: \(what)")
        XCTFail(what, file: file, line: line)
    }

    // MARK: Finding things

    /// The first element of these that is on screen, waiting for it.
    @discardableResult
    func find(_ query: XCUIElementQuery, _ what: String, timeout: TimeInterval = 10, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let end = Date() + timeout
        repeat {
            for e in query.allElementsBoundByIndex where e.exists && e.isHittable { return e }
            RunLoop.current.run(until: Date() + 0.2)
        } while Date() < end
        keep("missing: \(what)"); keep(text: app.debugDescription, "screen without \(what)")
        XCTFail("“\(what)” isn't on the screen", file: file, line: line)
        return query.firstMatch
    }
    func button(_ label: String, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        find(app.buttons.matching(NSPredicate(format: "label == %@", label)), label, file: file, line: line)
    }
    /// A choice in an open menu. With large text a menu shows only a part, so it is scrolled.
    func item(_ label: String, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        for _ in 0..<5 {
            RunLoop.current.run(until: Date() + 0.4)
            let b = app.buttons.matching(NSPredicate(format: "label == %@", label)).allElementsBoundByIndex
            if let e = b.first(where: { $0.exists && $0.isHittable }) { return e }
            guard let seen = app.buttons.matching(NSPredicate(format: "label IN %@", ["Files", "Edit", "Add SSH Key to Server", "Install AI Tools…", "Port Forwarding", "Snippets", "Known Hosts"]))
                .allElementsBoundByIndex.last(where: { $0.exists && $0.isHittable }) else { continue }
            let from = seen.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: -220)))
        }
        return button(label, file: file, line: line)
    }
    /// A row, button or text whose label contains this.
    func row(_ text: String, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let p = NSPredicate(format: "label CONTAINS %@", text)
        if let b = app.buttons.matching(p).allElementsBoundByIndex.first(where: { $0.exists && $0.isHittable }) { return b }
        return find(app.descendants(matching: .any).matching(p).matching(NSPredicate(format: "elementType IN %@", [XCUIElement.ElementType.button, .staticText, .cell, .switch, .other].map(\.rawValue))), text, file: file, line: line)
    }
    func has(_ text: String, timeout: TimeInterval = 10) -> Bool {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch.waitForExistence(timeout: timeout)
    }
    func field(_ name: String, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let p = NSPredicate(format: "placeholderValue == %@ OR label == %@", name, name)
        for _ in 0..<5 {
            let keyboard = app.keyboards.firstMatch.exists ? app.keyboards.firstMatch.frame.minY : .infinity
            var hidden = false
            for q in [app.textFields.matching(p), app.secureTextFields.matching(p)] {
                for e in q.allElementsBoundByIndex where e.exists {
                    if e.isHittable, e.frame.midY < keyboard - 50 { return e }
                    hidden = true
                }
            }
            if keyboard == .infinity, !hidden { break }
            swipeUpInForm()
        }
        return find(app.descendants(matching: .any).matching(p), name, file: file, line: line)
    }
    func type(_ text: String, into name: String, file: StaticString = #filePath, line: UInt = #line) {
        let f = field(name, file: file, line: line)
        f.tap(); f.typeText(text)
    }
    /// Scrolls down until the element can be tapped.
    @discardableResult
    func scroll(to make: () -> XCUIElement, _ what: String, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        for _ in 0..<14 {
            let e = make()
            if e.exists, e.isHittable, e.frame.maxY < app.frame.maxY - 40 { return e }
            swipeUpInForm()
        }
        keep("missing: \(what)")
        XCTFail("“\(what)” wasn't found by scrolling", file: file, line: line)
        return make()
    }
    /// A short swipe in the part right of the sidebar, starting where no slider is.
    func swipeUpInForm() {
        let x = split ? 0.97 : 0.02
        let (from, to) = app.keyboards.firstMatch.exists ? (0.5, 0.3) : (0.7, 0.35)   // not on the keyboard
        app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: from)).press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: to)))
    }
    func flip(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
        let s = scroll(to: { app.switches[name].firstMatch }, name, file: file, line: line)
        let inner = s.switches.firstMatch
        if inner.exists { inner.tap() } else { s.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap() }
    }
    /// Opens a picker that is shown as a menu, and picks a value.
    func pick(_ value: String, in name: String, file: StaticString = #filePath, line: UInt = #line) {
        let p = NSPredicate(format: "label BEGINSWITH %@", name)
        scroll(to: { app.buttons.matching(p).firstMatch }, name, file: file, line: line).tap()
        button(value, file: file, line: line).tap()
    }

    // MARK: Moving around

    static let pages = ["Hosts", "Keychain", "Port Forwarding", "Snippets", "Known Hosts", "Logs"]

    /// Goes to a page of the sidebar (iPad, Mac), or to a tab and its row (iPhone).
    func open(_ page: String, file: StaticString = #filePath, line: UInt = #line) {
        if split {
            let name = page == "Connections" ? "Quick Connect" : page
            let end = Date() + 10
            while Date() < end {
                let side = app.staticTexts.matching(NSPredicate(format: "label == %@", name)).allElementsBoundByIndex
                    .filter { $0.exists && $0.frame.minX < 300 && $0.isHittable }.max { $0.frame.minY < $1.frame.minY }
                if let side {
                    side.tap()
                    // Inside a group, the sidebar row is chosen already and does nothing.
                    let back = app.navigationBars.buttons["Hosts"]
                    if page == "Hosts", back.waitForExistence(timeout: 0.5), back.isHittable { back.tap() }
                    return
                }
                RunLoop.current.run(until: Date() + 0.3)
            }
            keep("missing: \(page)"); XCTFail("“\(page)” isn't in the sidebar", file: file, line: line)
            return
        }
        let tab = page == "Connections" ? "Connections" : ["Settings", "Sync", "Profile"].contains(page) ? "Profile" : "Hosts"
        find(app.tabBars.buttons.matching(NSPredicate(format: "label == %@", tab)), tab, file: file, line: line).tap()
        for _ in 0..<3 where !app.navigationBars[tab].exists { app.navigationBars.buttons.element(boundBy: 0).tap(); _ = app.navigationBars[tab].waitForExistence(timeout: 2) }
        guard page != tab else { return }
        if tab == "Hosts" { button("Other pages", file: file, line: line).tap(); button(page, file: file, line: line).tap() }
        else { find(app.staticTexts.matching(NSPredicate(format: "label == %@", page)), page, file: file, line: line).tap() }
        XCTAssertTrue(app.navigationBars[page == "Logs" ? "Session logs" : page].waitForExistence(timeout: 10), "\(page) didn't open", file: file, line: line)
    }
    /// Opens a group of the Hosts page.
    func openGroup(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
        open("Hosts", file: file, line: line); row(name, file: file, line: line).tap()
        XCTAssertTrue(app.navigationBars[name].waitForExistence(timeout: 10), "The group \(name) didn't open", file: file, line: line)
    }
    /// Unfolds "More options" in New Host.
    func moreOptions() { scroll(to: { app.buttons["More options"].firstMatch }, "More options").tap() }
    /// The + button of the page.
    func plus() -> XCUIElement { find(app.navigationBars.buttons.matching(NSPredicate(format: "label IN %@ OR identifier == 'plus'", ["Add", "plus", "New Host"])), "+") }
    /// The ✓ and ✕ of a form.
    func check() -> XCUIElement { find(app.navigationBars.buttons.matching(NSPredicate(format: "label IN %@ OR identifier == 'checkmark'", ["checkmark", "Selected", "Done"])), "✓") }
    func close() -> XCUIElement { find(app.navigationBars.buttons.matching(NSPredicate(format: "label IN %@ OR identifier == 'xmark'", ["xmark", "Close", "Cancel", "Done"])), "✕") }

    /// iOS may offer to save a typed password.
    func noSavedPassword() {
        for a in [app, XCUIApplication(bundleIdentifier: "com.apple.springboard")] {
            let b = a.buttons["Not Now"]
            if b.waitForExistence(timeout: 1) { b.tap() }
        }
    }

    // MARK: Results

    /// Keeps a picture. The script takes them out of the result file.
    func keep(_ name: String) {
        let shot = isMac ? app.windows.firstMatch.screenshot() : XCUIScreen.main.screenshot()
        let a = XCTAttachment(screenshot: shot, quality: .medium)
        a.name = name; a.lifetime = .keepAlways
        add(a)
    }
    func keep(text: String, _ name: String) {
        let a = XCTAttachment(string: text)
        a.name = name; a.lifetime = .keepAlways
        add(a)
    }
}

/// Made-up data in the form the app saves it.
struct TestVault {
    var hosts: [[String: Any]] = [], groups: [[String: Any]] = [], keys: [[String: Any]] = [], identities: [[String: Any]] = []
    var snippets: [[String: Any]] = [], forwards: [[String: Any]] = [], knownHosts: [[String: Any]] = [], logs: [[String: Any]] = []
    var settings: [String: Any] = ["fontSize": 13, "themeName": "Default", "scrollback": 1000, "keepAlive": 60, "pinchToZoom": true,
                                   "preventSleep": true, "useFaceID": false, "usePIN": false, "pin": "", "autoLockMinutes": 1,
                                   "emulation": "xterm-256color", "boldBright": false, "bell": "None"]

    func json() throws -> Data {
        try JSONSerialization.data(withJSONObject: ["hosts": hosts, "groups": groups, "keys": keys, "identities": identities, "snippets": snippets,
                                                    "forwards": forwards, "knownHosts": knownHosts, "logs": logs, "settings": settings])
    }
    static func host(_ label: String, _ address: String, port: Int = 22, user: String = "admin", id: String = UUID().uuidString, _ more: [String: Any] = [:]) -> [String: Any] {
        ["id": id, "label": label, "hostname": address, "port": port, "username": user, "tags": [String](), "backspaceCtrlH": false, "agentForwarding": false,
         "useMosh": false, "useTelnet": false, "charset": "utf-8", "env": [String: String]()].merging(more) { $1 }
    }
    static let hostID = "6F1C2B8E-1D2A-4C55-9E0B-1A2B3C4D5E60", keyID = "9D8C7B6A-5F4E-4D3C-2B1A-222222222222", groupID = "0B6E9A3C-2F7D-4E1A-8B5C-111111111111"
    static let identityID = "3C4D5E6F-7081-4293-A4B5-333333333333"

    /// Something on every page, with a long name on each to show cut text.
    static func filled(style: String = "iOS 27", appearance: String = "Light") -> TestVault {
        var v = TestVault()
        v.groups = [["id": groupID, "name": "Production"], ["id": UUID().uuidString, "name": "Customers in the northern islands"]]
        v.hosts = [host("Web Server", "web.example.com", id: hostID, ["groupID": groupID, "tags": ["prod", "web"], "keyID": keyID, "lastConnected": 787000000.5, "env": ["LANG": "en_US.UTF-8"]]),
                   host("Database for the accounting department", "db-primary.internal.example.com", port: 2222, user: "postgres-admin", ["tags": ["database", "backup"], "lastConnected": 786900000]),
                   host("", "192.0.2.44", user: "pi")]
        v.keys = [["id": keyID, "label": "laptop", "type": "ED25519", "publicKey": "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA test"],
                  ["id": UUID().uuidString, "label": "old workstation in the server room", "type": "RSA", "publicKey": "ssh-rsa AAAA test"]]
        v.identities = [["id": identityID, "label": "Deploy", "username": "deploy", "keyID": keyID]]
        v.snippets = [["id": UUID().uuidString, "name": "Disk usage", "script": "df -h", "package": ""],
                      ["id": UUID().uuidString, "name": "Restart a service and show its log", "script": "sudo systemctl restart {{SERVICE}} && journalctl -u {{SERVICE}} -n 50", "package": "Ops"]]
        v.forwards = [["id": UUID().uuidString, "label": "Database", "kind": "Local", "hostID": hostID, "bindAddress": "127.0.0.1", "localPort": 5433, "destination": "127.0.0.1", "destinationPort": 5432],
                      ["id": UUID().uuidString, "label": "", "kind": "Dynamic", "hostID": hostID, "bindAddress": "127.0.0.1", "localPort": 1080, "destination": "", "destinationPort": 0, "enabled": false]]
        v.knownHosts = [["id": UUID().uuidString, "host": "web.example.com:22", "keyType": "ssh-ed25519", "fingerprint": "SHA256:abcdefghijklmnopqrstuvwxyz0123456789ABCDEFG", "added": 786000000]]
        v.logs = [["id": UUID().uuidString, "date": 787000100, "hostTitle": "Web Server", "user": "admin", "device": "iPhone", "duration": 42.5],
                  ["id": UUID().uuidString, "date": 786900100, "hostTitle": "Database for the accounting department", "user": "postgres-admin", "device": "iPad", "duration": 4200]]
        v.settings["uiStyle"] = style; v.settings["appearance"] = appearance
        return v
    }
}
