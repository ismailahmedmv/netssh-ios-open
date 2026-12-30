import XCTest

/// Uses every page as a person would: adds, changes and deletes one of everything, changes every setting, and checks that it
/// is still there after the app was closed.
final class WalkTests: ScreenTestCase {
    func testHosts() throws {
        try start(TestVault())
        open("Hosts")
        button("New Host").hit()
        XCTAssertFalse(button("Save and Connect").isEnabled || button("Save only").isEnabled, "An empty host can be saved")
        type("box.example.com", into: "Address"); type("sam", into: "Username"); type("made-up-pass", into: "Password (optional)"); keep("New Host")
        moreOptions(); type("Test box", into: "Name"); type("one, two", into: "Tags"); keep("New Host more options")
        if app.keyboards.firstMatch.exists {   // Done puts the keyboard away, and Save only works with and without it
            button("Done").hit(); eventually("The keyboard is gone") { !app.keyboards.firstMatch.exists }
            field("Name").hit()
        }
        button("Save only").hit(); noSavedPassword()
        eventually("The host is saved") { try savedList("hosts").count == 1 }
        let h = try savedList("hosts")[0]
        XCTAssertEqual(h["hostname"] as? String, "box.example.com"); XCTAssertEqual(h["username"] as? String, "sam")
        XCTAssertEqual(h["tags"] as? [String], ["one", "two"]); XCTAssertEqual(h["port"] as? Int, 22)

        // A port that doesn't exist is refused with a reason.
        menu("Test box", "Edit")
        let port = scroll(to: { field("Port") }, "Port"); port.hit()
        port.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 5) + "70000")
        button("Save").hit()
        XCTAssertTrue(asks("Check this host"), "Port 70000 was accepted"); button("OK").hit()
        close().hit()

        menu("Test box", "Duplicate")
        eventually("The host is copied") { try savedList("hosts").count == 2 }
        menu("Test box copy", "Delete"); alerts.buttons["Delete"].hit()
        eventually("The copy is deleted") { try savedList("hosts").count == 1 }

        // A group: add, use, delete. Its host stays.
        // On a Mac, + makes a new host and the arrow beside it has the rest.
        if isMac { plus().coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5)).withOffset(CGVector(dx: 18, dy: 0)).tapOrClick() } else { plus().hit() }
        button("New Group").hit(); alerts.textFields.firstMatch.hit(); alerts.textFields.firstMatch.typeText("Lab"); button("Save").hit()
        eventually("The group is saved") { try savedList("groups").count == 1 }
        menu("Test box", "Edit"); pick("Lab", in: "Group"); button("Save").hit()
        eventually("The host is in the group") { try savedList("hosts")[0]["groupID"] != nil }
        XCTAssertTrue(has("1 host"), "The group doesn't say how many hosts it has")
        openGroup("Lab"); XCTAssertTrue(has("Test box"), "The host isn't in its group"); keep("Group")
        // A new host made here goes into the group, and the three-dot button shows the same menu as a long press.
        plus().hit(); type("two.example.com", into: "Address"); button("Save only").hit(); noSavedPassword()
        eventually("The second host is in the group too") { try savedList("hosts").allSatisfy { $0["groupID"] != nil } && savedList("hosts").count == 2 }
        button("More for two.example.com").hit(); keep("Host menu"); button("Delete").hit(); alerts.buttons["Delete"].hit()
        eventually("The second host is deleted") { try savedList("hosts").count == 1 }
        open("Hosts"); chooseDelete("Lab"); alerts.buttons["Delete"].hit()
        eventually("The group is deleted and its host stays") { try savedList("groups").isEmpty && savedList("hosts").count == 1 && savedList("hosts")[0]["groupID"] == nil }

        // Search and sort.
        let search = app.searchFields.firstMatch
        if !search.isHittable, !isMac { app.swipeDown() }
        search.hit(); search.typeText("nothing"); XCTAssertFalse(has("Test box", timeout: 1))
    }

    func testKeychain() throws {
        try start(TestVault())
        open("Keychain")
        plus().hit(); button("Generate Key").hit(); button("Generate").hit()
        XCTAssertTrue(has("ssh-ed25519 "), "The public key isn't shown"); button("Done").hit()
        eventually("The key is saved") { try savedList("keys").count == 1 }
        plus().hit(); button("New Identity").hit(); type("Deploy", into: "Label"); type("deploy", into: "Username"); type("made-up", into: "Password"); button("Save").hit(); noSavedPassword()
        eventually("The identity is saved") { try savedList("identities").count == 1 }
        plus().hit(); button("Paste Key").hit(); app.textViews.firstMatch.hit(); app.textViews.firstMatch.typeText("this is not a key"); button("Save").hit()
        keep("Paste Key problem"); XCTAssertEqual(try savedList("keys").count, 1, "Text that isn't a key was saved")
        close().hit()
        chooseDelete("Deploy"); alerts.buttons["Delete"].hit()
        chooseDelete("key"); alerts.buttons["Delete"].hit()
        eventually("Both are deleted") { try savedList("keys").isEmpty && savedList("identities").isEmpty }
    }

    func testSnippetsForwardsKnownHosts() throws {
        try start(.filled())
        open("Snippets"); plus().hit(); type("Uptime", into: "Name"); app.textViews.firstMatch.hit(); app.textViews.firstMatch.typeText("uptime"); button("Save").hit()
        eventually("The snippet is saved") { try savedList("snippets").contains { $0["name"] as? String == "Uptime" && $0["script"] as? String == "uptime" } }
        chooseDelete("Uptime"); alerts.buttons["Delete"].hit()
        eventually("The snippet is deleted") { try savedList("snippets").count == 2 }

        open("Port Forwarding"); plus().hit(); app.buttons["Remote"].firstMatch.hit(); type("Preview", into: "Label"); pick("Web Server", in: "Host"); check().hit()
        eventually("The rule is saved") { try savedList("forwards").contains { $0["label"] as? String == "Preview" && $0["kind"] as? String == "Remote" } }
        chooseDelete("Preview"); alerts.buttons["Delete"].hit()
        eventually("The rule is deleted") { try savedList("forwards").count == 2 }

        open("Known Hosts"); button("Edit").hit(); button("Delete web.example.com:22").hit(); alerts.buttons["Delete"].hit()
        eventually("The known host is deleted") { try savedList("knownHosts").isEmpty }
    }

    func testEverySettingIsKept() throws {
        try start(.filled())
        open("Settings")
        button("Glass").hit(); button("Dark").hit()
        pick("Dracula", in: "Theme"); pick("vt100", in: "Emulation Type")
        flip("Use Bright Colors for Bold Text")
        if isMac {   // its arrows have no name, and the row is one text
            let t = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Back Buffer'")).firstMatch, w = app.windows.firstMatch
            for _ in 0..<6 where !(t.exists && t.frame.midY > 100 && t.frame.maxY < w.frame.maxY - 20) { swipeUpInForm() }
            XCTAssertTrue(t.exists, "Back Buffer isn't in Settings")
            w.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0)).withOffset(CGVector(dx: w.frame.width - 50, dy: t.frame.midY - 5 - w.frame.minY)).tapOrClick()
        } else { scroll(to: { app.buttons["Increment"].firstMatch }, "Back Buffer").hit() }
        pick("Sound", in: "Bell")
        flip("Pinch to Zoom"); flip("Prevent Sleeping")
        pick("After 5 min", in: "Automatically lock")
        flip("Ask before opening a session")
        let want: [String: AnyHashable] = ["uiStyle": "Liquid Glass", "appearance": "Dark", "themeName": "Dracula", "emulation": "vt100", "boldBright": true, "scrollback": 1500,
                                           "bell": "Sound", "pinchToZoom": false, "preventSleep": false, "autoLockMinutes": 5, "sessionLock": true]
        for (k, v) in want { eventually("\(k) is saved as \(v)", timeout: 4) { try savedSetting(k) as? AnyHashable == v } }
        try start()
        open("Settings"); keep("Settings after restart")
        for (k, v) in want { XCTAssertEqual(try savedSetting(k) as? AnyHashable, v, k) }
    }

    func testPIN() throws {
        try start(.filled())
        open("Settings"); flip("Use PIN Code")
        func fill(_ a: String, _ b: String) {
            let f = alerts.secureTextFields
            XCTAssertTrue(f.firstMatch.waitForExistence(timeout: 5))
            f.element(boundBy: 0).hit(); f.element(boundBy: 0).typeText(a); f.element(boundBy: 1).hit(); f.element(boundBy: 1).typeText(b); alerts.buttons["Save"].hit()
        }
        fill("2468", "2469")
        XCTAssertTrue(asks("PIN not set"), "Two different PINs were accepted"); button("OK").hit()
        if isMac { return }   // this unsigned app can't use the Mac's Keychain, where the PIN is kept
        flip("Use PIN Code"); fill("2468", "2468"); noSavedPassword()
        eventually("The PIN is on") { try savedSetting("usePIN") as? Bool == true }
        try start()
        XCTAssertTrue(has("NET SSH is locked")); keep("Locked")
        let pin = app.secureTextFields.firstMatch
        pin.hit(); pin.typeText("1111"); XCTAssertTrue(has("Wrong PIN. 4 attempts left.")); keep("Wrong PIN")
        pin.hit(); pin.typeText("2468")
        eventually("The right PIN opens the app") { !app.staticTexts["NET SSH is locked"].exists }
        openGroup("Production"); XCTAssertTrue(has("Web Server"))
    }

    /// A click in the sidebar shows its page at once. On the Mac the old page sometimes stayed. Notes what brought the new page up.
    func testMacPages() throws {
        guard isMac else { throw XCTSkip("Only on a Mac") }
        try start(.filled())
        RunLoop.current.run(until: Date() + 45)   // shows in busy.txt what the app does when nobody asks it anything
        var late: [String] = []
        let pages = [("Logs", "Session logs"), ("Hosts", "Hosts"), ("Settings", "Settings"), ("Hosts", "Hosts"), ("Snippets", "Snippets"), ("Keychain", "Keychain")]
        for i in 1...4 {
            for (page, title) in pages {
                app.staticTexts.matching(NSPredicate(format: "label == %@", page)).firstMatch.hit()
                RunLoop.current.run(until: Date() + 1.5)
                if isOpen(title, timeout: 0) { continue }
                var how = "after 5 more seconds without a question"
                RunLoop.current.run(until: Date() + 5)
                if !isOpen(title, timeout: 0) {
                    how = "when the mouse moved"; app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.9)).moveMouse(); RunLoop.current.run(until: Date() + 1)
                    if !isOpen(title, timeout: 0) { how = isOpen(title, timeout: 20) ? "after the mouse moved and up to 20 seconds" : "never" }
                }
                late.append("round \(i), \(page): \(how)")
            }
        }
        // Two clicks in a row: the second page is what must be left on screen.
        for i in 1...4 {
            // The row in the sidebar: the Hosts page also has a heading "Hosts".
            func row(_ name: String) -> XCUIElement { app.staticTexts.matching(NSPredicate(format: "label == %@", name)).allElementsBoundByIndex.first { $0.frame.minX < 200 } ?? app.staticTexts[name].firstMatch }
            let a = row("Logs"), b = row("Hosts")
            let f = [a.frame, b.frame], w = app.windows.firstMatch, o = w.frame.origin
            let points = f.map { w.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0)).withOffset(CGVector(dx: $0.midX - o.x, dy: $0.midY - o.y)) }
            for p in points { p.tapOrClick() }
            RunLoop.current.run(until: Date() + 5)
            if !isOpen("Hosts", timeout: 0) {
                points[1].withOffset(CGVector(dx: 400, dy: 300)).moveMouse(); RunLoop.current.run(until: Date() + 1)
                late.append("two clicks \(i): " + (isOpen("Hosts", timeout: 0) ? "when the mouse moved" : isOpen("Hosts", timeout: 20) ? "up to 20 seconds later" : "never"))
                late.append("the app says: " + (app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'sidebar, '")).firstMatch.identifier))
                keep("two clicks \(i)"); app.staticTexts["Snippets"].firstMatch.hit(); _ = isOpen("Snippets")
            }
        }
        keep(text: late.joined(separator: "\n") + "\n", "late pages")
        XCTAssertEqual(late, [])
    }

    /// Both locks start when the user goes to another app, hides NET SSH or closes its window. Only on a Mac, where the app may never
    /// be told that it is in the background. Not here: sleep, and an unlock with Touch ID or the password.
    func testMacLocks() throws {
        guard isMac else { throw XCTSkip("Only on a Mac") }
        let finder = XCUIApplication(bundleIdentifier: "com.apple.finder")
        func back() {
            app.activate(); XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
            if !app.windows.firstMatch.waitForExistence(timeout: 3) { XCUIApplication(bundleIdentifier: "com.apple.dock").icons["NET SSH"].click() }
        }
        /// Goes away for so many seconds and comes back. The picture shows what others can read meanwhile.
        func away(_ keys: String? = nil, seconds: TimeInterval = 3, picture: String? = nil, locks: String? = nil) {
            if let keys { app.typeKey(keys, modifierFlags: .command) }
            if keys == "w" { XCTAssertTrue(app.windows.firstMatch.waitForNonExistence(timeout: 5), "The window didn't close") }
            finder.activate(); RunLoop.current.run(until: Date() + seconds)
            if let picture { keep(picture) }
            if let locks { XCTAssertTrue(has(locks, timeout: 2), "Doesn't lock while another app is in front") }
            back()
        }
        // No PIN: this unsigned app can't use the Mac's Keychain. The lock asks for the Mac's password, and the next start takes that away.
        func startWithLock(minutes: Int) throws {
            var v = TestVault.filled(); v.settings["autoLockMinutes"] = minutes
            try start(v); open("Settings"); flip("Use Touch ID"); XCTAssertFalse(has("NET SSH is locked", timeout: 1))
        }
        for (keys, what) in [(nil, "another app in front"), ("h", "hiding the app"), ("w", "closing the window")] as [(String?, String)] {
            try startWithLock(minutes: 0); away(keys); XCTAssertTrue(has("NET SSH is locked"), "Not locked after \(what)"); keep("Mac locked - \(what)")
        }
        try startWithLock(minutes: 1)
        away(seconds: 5); XCTAssertFalse(has("NET SSH is locked", timeout: 2), "Locked too early")
        away(seconds: 62); XCTAssertTrue(has("NET SSH is locked"), "Not locked after a minute")

        // A session: this address answers with "refused", and the session stays open.
        var v = TestVault(); v.settings["sessionLock"] = true; v.settings["sessionLockMinutes"] = 0
        v.hosts = [TestVault.host("Nobody home", "127.0.0.1", port: 9)]
        for keys in [nil, "h"] as [String?] {
            try start(v); open("Hosts"); row("Nobody home").hit()
            XCTAssertTrue(has("Try Again", timeout: 20)); XCTAssertFalse(has("Session locked", timeout: 1))
            away(keys, picture: keys == nil ? "Mac session behind another app" : nil, locks: keys == nil ? "Session locked" : nil); XCTAssertTrue(has("Session locked"), "The session isn't locked")
        }
        keep("Mac session locked")
    }

    /// Everything the app saved in 1.0 is still there after the update.
    func testUpdateFromVersion10() throws {
        let old = VaultFrom10.json
        try start(TestVault())   // makes the folder
        app.terminate(); try Data(old.utf8).write(to: vaultFile)
        try start()
        open("Hosts"); XCTAssertTrue(has("pi.local") && has("Servers"), "A host or group is missing"); keep("After the update - Hosts")
        openGroup("Servers"); XCTAssertTrue(has("Cloud Server"), "The host isn't in its group")
        open("Keychain"); XCTAssertTrue(has("laptop") && has("Deploy"))
        open("Snippets"); XCTAssertTrue(has("Restart"))
        open("Port Forwarding"); XCTAssertTrue(has("DB"))
        open("Known Hosts"); XCTAssertTrue(has("203.0.113.10:22"))
        openGroup("Servers"); menu("Cloud Server", "Duplicate")   // makes the new version write the file
        eventually("The copy is saved") { try savedList("hosts").count == 3 }
        let before = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(old.utf8)) as? [String: Any]), after = try saved()
        for list in ["hosts", "groups", "keys", "identities", "snippets", "forwards", "knownHosts", "logs"] {
            let new = try XCTUnwrap(after[list] as? [NSDictionary])
            for item in try XCTUnwrap(before[list] as? [NSDictionary]) {
                XCTAssertTrue(new.contains { n in item.allKeys.allSatisfy { n[$0] as? NSObject == item[$0] as? NSObject } }, "\(list) changed")
            }
        }
        let settings = try XCTUnwrap(after["settings"] as? [String: NSObject])
        for (k, v) in try XCTUnwrap(before["settings"] as? [String: NSObject]) { XCTAssertEqual(settings[k], v, k) }
    }

    private func menu(_ host: String, _ item: String) { row(host).openMenu(); button(item).hit() }
}

enum VaultFrom10 {
    /// The same file as in NETSSHTests/VaultCompatibilityTests.swift, without Face ID, which would ask in the test.
    static let json = #"""
    {"hosts": [
      {"id": "6F1C2B8E-1D2A-4C55-9E0B-1A2B3C4D5E60", "label": "Cloud Server", "hostname": "203.0.113.10", "port": 22, "username": "admin",
       "groupID": "0B6E9A3C-2F7D-4E1A-8B5C-111111111111", "tags": ["prod", "web"], "keyID": "9D8C7B6A-5F4E-4D3C-2B1A-222222222222", "backspaceCtrlH": false,
       "agentForwarding": true, "useMosh": false, "useTelnet": false, "charset": "utf-8", "env": {"LANG": "en_US.UTF-8"}, "lastConnected": 787000000.5},
      {"id": "7A2D3C9F-2E3B-4D66-8F1C-2B3C4D5E6F70", "label": "", "hostname": "pi.local", "port": 2222, "username": "pi", "tags": [], "backspaceCtrlH": true,
       "agentForwarding": false, "useMosh": false, "useTelnet": false, "charset": "utf-8", "env": {}}],
     "groups": [{"id": "0B6E9A3C-2F7D-4E1A-8B5C-111111111111", "name": "Servers"}],
     "keys": [{"id": "9D8C7B6A-5F4E-4D3C-2B1A-222222222222", "label": "laptop", "type": "ED25519",
               "publicKey": "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA test"}],
     "identities": [{"id": "3C4D5E6F-7081-4293-A4B5-333333333333", "label": "Deploy", "username": "deploy", "keyID": "9D8C7B6A-5F4E-4D3C-2B1A-222222222222"}],
     "snippets": [{"id": "4D5E6F70-8192-43A4-B5C6-444444444444", "name": "Restart", "script": "sudo systemctl restart {{SERVICE}}", "package": "Ops"}],
     "forwards": [{"id": "5E6F7081-92A3-44B5-C6D7-555555555555", "label": "DB", "kind": "Local", "hostID": "6F1C2B8E-1D2A-4C55-9E0B-1A2B3C4D5E60",
                   "bindAddress": "127.0.0.1", "localPort": 5433, "destination": "127.0.0.1", "destinationPort": 5432}],
     "knownHosts": [{"id": "6F708192-A3B4-45C6-D7E8-666666666666", "host": "203.0.113.10:22", "keyType": "ssh-ed25519",
                     "fingerprint": "SHA256:abcdefghijklmnopqrstuvwxyz0123456789ABCDEFG", "added": 786000000}],
     "logs": [{"id": "708192A3-B4C5-46D7-E8F9-777777777777", "date": 787000100, "hostTitle": "Cloud Server", "user": "admin", "device": "iPhone", "duration": 42.5}],
     "settings": {"fontSize": 15, "themeName": "Default", "scrollback": 1000, "keepAlive": 60, "pinchToZoom": true, "preventSleep": true, "useFaceID": false,
                  "usePIN": false, "pin": "", "autoLockMinutes": 1, "emulation": "xterm-256color", "boldBright": false, "bell": "Vibration",
                  "uiStyle": "Liquid Glass", "appearance": "Dark"}}
    """#
}
