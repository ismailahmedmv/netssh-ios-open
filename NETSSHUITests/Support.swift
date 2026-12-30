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
    var container: URL? { Self.found }
    /// Looked up once per run, after a first start: Xcode installs the app again before a run, and the folder of the earlier one can still be there.
    private static var found: URL?
    private func findContainer() -> URL? {
        #if targetEnvironment(macCatalyst)
        // Only on a machine that is thrown away afterwards: this is where a real user's data would be.
        return env["NETSSH_THROWAWAY_MAC"] == "yes" ? URL(fileURLWithPath: NSHomeDirectory()) : nil
        #else
        let all = URL(fileURLWithPath: NSHomeDirectory()).deletingLastPathComponent()
        func made(_ u: URL) -> Date { (try? u.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast }
        return (try? FileManager.default.contentsOfDirectory(at: all, includingPropertiesForKeys: [.creationDateKey]))?.filter {
            NSDictionary(contentsOf: $0.appendingPathComponent(".com.apple.mobile_container_manager.metadata.plist"))?["MCMMetadataIdentifier"] as? String == "com.picad.netssh"
        }.max { made($0) < made($1) }
        #endif
    }
    var vaultFile: URL { container!.appendingPathComponent("Library/Application Support/vault.json") }

    /// Starts the app. `vault` replaces its data, `secrets` are what the Keychain would hold (account name: value).
    func start(_ vault: TestVault? = nil, secrets: [String: String] = [:], textSize: String? = nil) throws {
        app.terminate()
        if let vault {
            if container == nil { if !isMac { app.launch(); app.terminate() }; Self.found = findContainer() }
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

    /// On an iPad, the test system calls everything in the terminal page unreachable, though a touch there works (Dec 30, 2026).
    /// CoreTests therefore goes by the position, and what the touch did is checked by the steps after it.
    static var byPosition = false
    func inSight(_ e: XCUIElement) -> Bool {
        guard Self.byPosition else { return false }
        let f = e.frame, keys = app.keyboards.firstMatch
        return f.width > 1 && app.frame.contains(CGPoint(x: f.midX, y: f.midY)) && (!keys.exists || f.midY < keys.frame.minY)
    }
    /// The first element of these that is on screen, waiting for it.
    @discardableResult
    func find(_ query: XCUIElementQuery, _ what: String, timeout: TimeInterval = 10, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let end = Date() + timeout, strict = Date() + 3
        repeat {
            for e in query.allElementsBoundByIndex where e.exists && (e.isHittable || Date() > strict && inSight(e)) { return e }
            RunLoop.current.run(until: Date() + 0.2)
        } while Date() < end
        keep("missing: \(what)"); keep(text: app.debugDescription, "screen without \(what)")
        XCTFail("“\(what)” isn't on the screen", file: file, line: line)
        return query.firstMatch
    }
    func button(_ label: String, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        // On a Mac a choice in a menu, a tick box or a menu button isn't a "button", and some have a title instead of a label.
        if isMac {
            let p = NSPredicate(format: "label == %@ OR title == %@", label, label), end = Date() + 9
            while Date() < end {
                for q in [app.menuItems, any(Self.macButtons)] {
                    if let b = q.matching(p).allElementsBoundByIndex.first(where: { $0.exists && $0.isHittable }) { return b }
                }
                RunLoop.current.run(until: Date() + 0.2)
            }
            return find(any(Self.macButtons).matching(p), label, timeout: 1, file: file, line: line)
        }
        return find(app.buttons.matching(NSPredicate(format: "label == %@", label)), label, file: file, line: line)
    }
    static let macButtons: [XCUIElement.ElementType] = [.button, .menuItem, .menuButton, .popUpButton, .radioButton, .checkBox, .switch, .toggle, .disclosureTriangle]
    func any(_ types: [XCUIElement.ElementType]) -> XCUIElementQuery {
        let p = NSPredicate(format: "elementType IN %@", types.map(\.rawValue))
        // Only in windows on a Mac: its Touch Bar shows the buttons of a question a second time, and those can't be clicked.
        return isMac ? app.windows.descendants(matching: .any).matching(p) : app.descendants(matching: .any).matching(p)
    }
    /// Questions of the app. A Mac shows them as a sheet of the window.
    var alerts: XCUIElementQuery { isMac ? any([.alert, .sheet, .dialog]) : app.alerts }
    func asks(_ title: String) -> Bool { isMac ? has(title, timeout: 5) : app.alerts[title].waitForExistence(timeout: 5) }
    /// Whether this page or form is open: the title of the window on a Mac, or else of the bar at the top.
    func isOpen(_ title: String, timeout: TimeInterval = 10) -> Bool {
        let end = Date() + timeout
        repeat {
            if app.navigationBars[title].exists || isMac && app.windows.matching(NSPredicate(format: "title == %@", title)).firstMatch.exists { return true }
            RunLoop.current.run(until: Date() + 0.2)
        } while Date() < end
        return false
    }
    /// Delete, by swiping the row, or in its menu on a Mac.
    func chooseDelete(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        let r = row(text, file: file, line: line)
        if isMac { r.openMenu(); find(app.menuItems.matching(NSPredicate(format: "title BEGINSWITH 'Delete' OR label BEGINSWITH 'Delete'")), "Delete", file: file, line: line).hit() }
        else { r.swipeLeft(); button("Delete", file: file, line: line).hit() }
    }
    /// A choice in an open menu. With large text a menu shows only a part, so it is scrolled.
    func item(_ label: String, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        for _ in 0..<(isMac ? 0 : 5) {
            RunLoop.current.run(until: Date() + 0.4)
            let b = app.buttons.matching(NSPredicate(format: "label == %@", label)).allElementsBoundByIndex
            if let e = b.first(where: { $0.exists && $0.isHittable }) { return e }
            let seen = app.buttons.matching(NSPredicate(format: "label IN %@", ["Keychain", "Files", "Edit", "Add SSH Key to Server", "Install AI Tools…", "Port Forwarding", "Snippets", "Known Hosts"]))
                .allElementsBoundByIndex.filter { $0.exists && $0.isHittable }
            // Not the last one: its middle can be below the menu's edge, and a touch there closes the menu.
            guard let start = seen.dropLast().last ?? seen.last else { continue }
            let from = start.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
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
        guard isMac else { return app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch.waitForExistence(timeout: timeout) }
        // The Mac's own texts, in alerts and at the top of the window, have a value instead of a label.
        let end = Date() + timeout
        repeat {
            if app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch.exists { return true }
            if app.staticTexts.allElementsBoundByIndex.contains(where: { ($0.value as? String)?.contains(text) == true }) { return true }
            RunLoop.current.run(until: Date() + 0.2)
        } while Date() < end
        return false
    }
    func field(_ name: String, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let p = NSPredicate(format: "placeholderValue == %@ OR label == %@", name, name)
        for _ in 0..<5 {
            let keyboard = app.keyboards.firstMatch.exists, end = bottom
            var hidden = false
            for q in [app.textFields.matching(p), app.secureTextFields.matching(p)] {
                for e in q.allElementsBoundByIndex where e.exists {
                    if e.isHittable || inSight(e), e.frame.maxY < end { return e }
                    hidden = true
                }
            }
            if !keyboard, !hidden { break }
            swipeUpInForm()
        }
        return find(app.descendants(matching: .any).matching(p), name, file: file, line: line)
    }
    func type(_ text: String, into name: String, file: StaticString = #filePath, line: UInt = #line) {
        let f = field(name, file: file, line: line)
        f.hit(); f.typeText(text)
    }
    /// Where the visible part of a page ends: at the bottom of the screen, the keyboard, or the buttons fixed above them. What is
    /// behind those buttons counts as "hittable", but a tap there presses the button.
    private var bottom: CGFloat {
        let screen = isMac ? app.windows.firstMatch.frame : app.frame
        var y = screen.maxY - (isMac ? 5 : 40)
        // On iPad the suggestions above the keys aren't part of the keyboard's frame.
        if app.keyboards.firstMatch.exists { y = min(y, app.keyboards.firstMatch.frame.minY - (split ? app.frame.height * 0.09 : 0)) }
        let tabs = app.tabBars.firstMatch
        if tabs.exists, tabs.isHittable, tabs.frame.minY > app.frame.height / 2 { y = min(y, tabs.frame.minY) }
        for b in ["Save and Connect", "Save"].map({ app.buttons[$0].firstMatch }) where b.exists && b.frame.minY > screen.height * 0.3 { y = min(y, b.frame.minY) }
        return y
    }
    /// Scrolls down until the element can be tapped.
    @discardableResult
    func scroll(to make: () -> XCUIElement, _ what: String, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        for _ in 0..<14 {
            let e = make()
            if e.exists, e.isHittable, e.frame.maxY < bottom { return e }
            swipeUpInForm()
        }
        keep("missing: \(what)")
        XCTFail("“\(what)” wasn't found by scrolling", file: file, line: line)
        return make()
    }
    /// A short swipe in the part right of the sidebar, starting where no slider is.
    func swipeUpInForm() {
        if isMac { app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.55)).scroll(byDeltaX: 0, deltaY: -250); return }
        // On iPad a form is a sheet in the middle, and a drag beside it does nothing.
        let sheet = split && app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'PopoverDismissRegion'")).firstMatch.exists
        let x = sheet ? 0.74 : split ? 0.97 : 0.02
        let from = min(0.7, bottom / app.frame.height - 0.06), to = max(0.17, from - (app.keyboards.firstMatch.exists ? 0.2 : 0.35))   // not on the keyboard or the buttons above it
        app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: from)).press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: to)))
    }
    /// Puts the keyboard away, as a person would.
    private func swipeDownFromTop() {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.3)).press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.45)))
        RunLoop.current.run(until: Date() + 1)
    }
    func flip(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
        if isMac {
            // "Use Touch ID" goes on with "or Password" on a Mac without the sensor.
            let p = NSPredicate(format: "label == %@ OR title == %@ OR label == %@ OR title == %@", name, name, name + " or Password", name + " or Password")
            scroll(to: { any([.checkBox, .switch, .toggle]).matching(p).firstMatch }, name, file: file, line: line).hit()
            return
        }
        let s = scroll(to: { app.switches[name].firstMatch }, name, file: file, line: line)
        let inner = s.switches.firstMatch
        if inner.exists { inner.hit() } else { s.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap() }
    }
    /// Opens a picker that is shown as a menu, and picks a value.
    func pick(_ value: String, in name: String, file: StaticString = #filePath, line: UInt = #line) {
        let p = NSPredicate(format: "label BEGINSWITH %@", name)
        scroll(to: {   // not a button of the page behind the form, such as the tab "Hosts"
            let q = (isMac ? any(Self.macButtons) : app.buttons).matching(p)
            return q.allElementsBoundByIndex.first { $0.exists && $0.isHittable } ?? q.firstMatch
        }, name, file: file, line: line).hit()
        button(value, file: file, line: line).hit()
    }

    // MARK: Moving around

    static let pages = ["Hosts", "Keychain", "Port Forwarding", "Snippets", "Known Hosts", "Logs"]

    /// Goes to a page of the sidebar (iPad, Mac), or to a tab and its row (iPhone).
    func open(_ page: String, file: StaticString = #filePath, line: UInt = #line) {
        if split {
            if isMac, page == "Hosts" { open("Logs", file: file, line: line) }   // leaves a group
            if !isMac, app.keyboards.firstMatch.exists { hideKeyboard() }   // it covers the lower half of the sidebar
            let name = page == "Connections" ? "Quick Connect" : page
            let end = Date() + (isMac ? 10 : 60)
            var misses = 0
            while Date() < end {
                let side = app.staticTexts.matching(NSPredicate(format: "label == %@", name)).allElementsBoundByIndex
                    .filter { $0.exists && $0.frame.minX < 200 && $0.isHittable }.max { $0.frame.minY < $1.frame.minY }
                if let side {
                    side.hit()
                    // Inside a group, the sidebar row is chosen already and does nothing.
                    if isMac {   // the page comes a moment later, and until then the buttons of the old one are still there
                        XCTAssertTrue(isOpen(["Logs": "Session logs", "Quick Connect": "Connections"][name] ?? name), "\(page) didn't open", file: file, line: line)
                        RunLoop.current.run(until: Date() + 0.4); return
                    }
                    let back = app.navigationBars.buttons["Hosts"]
                    if page == "Hosts", back.waitForExistence(timeout: 0.5), back.isHittable { back.hit() }
                    return
                }
                RunLoop.current.run(until: Date() + 0.3)
                // With large text the sidebar is longer than the screen: look further down, then back up.
                misses += 1
                if !isMac, misses > 3 {
                    let down = (misses - 4) % 14 < 6
                    app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: down ? 0.75 : 0.35))
                        .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: down ? 0.35 : 0.75)))
                }
            }
            keep("missing: \(page)"); XCTFail("“\(page)” isn't in the sidebar", file: file, line: line)
            return
        }
        if app.keyboards.firstMatch.exists { swipeDownFromTop() }   // it covers the tabs
        let tab = page == "Connections" ? "Connections" : ["Settings", "Sync", "Profile"].contains(page) ? "Profile" : "Hosts"
        find(app.tabBars.buttons.matching(NSPredicate(format: "label == %@", tab)), tab, file: file, line: line).hit()
        for _ in 0..<3 where !app.navigationBars[tab].exists { app.navigationBars.buttons.element(boundBy: 0).hit(); _ = app.navigationBars[tab].waitForExistence(timeout: 2) }
        guard page != tab else { return }
        if tab == "Hosts" { button("Other pages", file: file, line: line).hit(); item(page, file: file, line: line).hit() }
        else { find(app.staticTexts.matching(NSPredicate(format: "label == %@", page)), page, file: file, line: line).hit() }
        XCTAssertTrue(isOpen(page == "Logs" ? "Session logs" : page), "\(page) didn't open", file: file, line: line)
    }
    /// The key at the bottom right of the iPad's keyboard.
    private func hideKeyboard() {
        let key = app.keyboards.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'hide keyboard' OR label CONTAINS[c] 'dismiss' OR identifier CONTAINS[c] 'dismiss'")).firstMatch
        if key.exists, key.isHittable { key.tap() }
        let end = Date() + 3
        while app.keyboards.firstMatch.exists, Date() < end { RunLoop.current.run(until: Date() + 0.2) }
    }
    /// Opens a group of the Hosts page.
    func openGroup(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
        open("Hosts", file: file, line: line)
        // With large text the list may still be scrolled down.
        if split, !isMac { for _ in 0..<6 where !(app.staticTexts[name].firstMatch.exists && app.staticTexts[name].firstMatch.isHittable) { app.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.35)).press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.8))) } }
        row(name, file: file, line: line).hit()
        XCTAssertTrue(isOpen(name), "The group \(name) didn't open", file: file, line: line)
    }
    /// Unfolds "More options" in New Host.
    func moreOptions() { scroll(to: { app.buttons["More options"].firstMatch }, "More options").hit() }
    /// The + button of the page.
    func plus() -> XCUIElement {
        guard isMac else { return find(app.navigationBars.buttons.matching(NSPredicate(format: "label IN %@ OR identifier == 'plus'", ["Add", "plus", "New Host"])), "+") }
        let top = app.windows.firstMatch.frame.minY + 60, p = NSPredicate(format: "label IN %@ OR identifier == 'plus'", ["Add", "add", "plus", "New Host"])
        let end = Date() + 10
        while Date() < end {
            if let b = any([.button, .menuButton, .popUpButton]).matching(p).allElementsBoundByIndex.first(where: { $0.exists && $0.isHittable && $0.frame.minY < top }) { return b }
            RunLoop.current.run(until: Date() + 0.2)
        }
        keep("missing: +"); keep(text: app.debugDescription, "screen without +"); XCTFail("“+” isn't in the window's toolbar")
        return app.buttons["+"]
    }
    private var formButtons: XCUIElementQuery { isMac ? app.windows.buttons : app.navigationBars.buttons }
    /// The ✓ and ✕ of a form.
    func check() -> XCUIElement { find(formButtons.matching(NSPredicate(format: "label IN %@ OR identifier == 'checkmark'", ["checkmark", "Selected", "Done"])), "✓") }
    func close() -> XCUIElement { find(formButtons.matching(NSPredicate(format: "label IN %@ OR identifier == 'xmark'", ["xmark", "Close", "Cancel", "Done"])), "✕") }

    /// iOS may offer to save a typed password.
    func noSavedPassword() {
        for a in isMac ? [app] : [app, XCUIApplication(bundleIdentifier: "com.apple.springboard")] {
            let b = a.buttons["Not Now"]
            if b.waitForExistence(timeout: 1) { b.hit() }
        }
    }

    // MARK: Results

    /// Keeps a picture. The script takes them out of the result file.
    func keep(_ name: String) {
        let shot = XCUIScreen.main.screenshot()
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

extension XCUIElement {
    /// A tap, or a click on a Mac, where a tap does nothing. Nothing if the element is gone: its test has failed already.
    func hit() {
        #if targetEnvironment(macCatalyst)
        if waitForExistence(timeout: 5) { click() }   // a form that is just opening may not be there yet
        #else
        if ScreenTestCase.byPosition, exists, !isHittable { coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() } else { tap() }
        #endif
    }
    /// Opens the menu of a row: a long press, or a right click.
    func openMenu() {
        #if targetEnvironment(macCatalyst)
        if exists { rightClick() }
        #else
        press(forDuration: 1.2)
        #endif
    }
}

extension XCUICoordinate {
    func moveMouse() {
        #if targetEnvironment(macCatalyst)
        hover()
        #endif
    }
    func tapOrClick() {
        #if targetEnvironment(macCatalyst)
        click()
        #else
        tap()
        #endif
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
    /// The same ID in every run, because the color of a host's tile comes from it.
    private static func sameID(_ text: String) -> String {
        var n: UInt64 = 14_695_981_039_346_656_037
        for b in text.utf8 { n = (n ^ UInt64(b)) &* 1_099_511_628_211 }
        return "00000000-0000-4000-8000-" + String(format: "%012llx", n & 0xffff_ffff_ffff)
    }
    static func host(_ label: String, _ address: String, port: Int = 22, user: String = "admin", id: String? = nil, _ more: [String: Any] = [:]) -> [String: Any] {
        ["id": id ?? sameID(label + "\n" + address), "label": label, "hostname": address, "port": port, "username": user, "tags": [String](), "backspaceCtrlH": false, "agentForwarding": false,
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
