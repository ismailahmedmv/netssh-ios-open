import XCTest

/// A picture of every screen, in both styles, light and dark, with normal and with the largest text.
final class PictureTests: ScreenTestCase {
    func testSolidLight() throws { try walk("iOS 27", "Light") }
    func testSolidDark() throws { try walk("iOS 27", "Dark") }
    func testGlassLight() throws { try walk("Liquid Glass", "Light") }
    func testGlassDark() throws { try walk("Liquid Glass", "Dark") }
    #if !targetEnvironment(macCatalyst)   // a Mac has no text size setting for these apps
    func testSolidLightLargeText() throws { try walk("iOS 27", "Light", Self.largest) }
    func testGlassDarkLargeText() throws { try walk("Liquid Glass", "Dark", Self.largest) }
    #endif

    /// Every page while there is nothing in the app yet.
    func testEmpty() throws {
        try start(TestVault())
        for page in Self.pages + ["Connections"] { open(page); keep("empty \(page)") }
    }

    #if !targetEnvironment(macCatalyst)
    /// iPad held upright, and iPhone on its side.
    func testTurned() throws {
        try start(.filled())
        XCUIDevice.shared.orientation = split ? .portrait : .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        for page in ["Hosts", "Keychain", "Settings"] { open(page); keep("turned \(page)") }
        editFirstHost(); keep("turned Edit Host")
    }
    #endif

    private func walk(_ style: String, _ appearance: String, _ textSize: String? = nil) throws {
        continueAfterFailure = true   // one screen that doesn't open must not cost the pictures of the rest
        try start(.filled(style: style, appearance: appearance), textSize: textSize)
        let set = "\(style == "iOS 27" ? "Solid" : "Glass") \(appearance)\(textSize == nil ? "" : " large")"
        func shot(_ name: String) { RunLoop.current.run(until: Date() + (isMac ? 2 : 0.4)); keep("\(set) - \(name)") }
        func shots(_ name: String, _ n: Int) { for i in 1...n { shot("\(name) \(i)"); if i < n { swipeUpInForm() } } }
        let long = textSize == nil ? 1 : 2

        if !split { open("Hosts"); button("Other pages").hit(); shot("Other pages"); item("Logs").hit() }
        open("Hosts"); shots("Hosts", long); openGroup("Production"); shot("Group")
        plus().hit(); _ = isOpen("New Host", timeout: 10); shots("New Host", long); moreOptions(); shots("New Host more", 2 * long); close().hit()
        editFirstHost(); shots("Edit Host", 2 * long); close().hit()
        open("Hosts"); scroll(to: { app.buttons.matching(NSPredicate(format: "label CONTAINS '192.0.2.44' AND NOT label BEGINSWITH 'More for'")).firstMatch }, "192.0.2.44").openMenu(); shot("Host menu"); item("Delete").hit(); shot("Delete question"); button("Cancel").hit()
        openGroup("Production"); button("More for Web Server").hit(); item("Add SSH Key to Server").hit(); _ = isOpen("Add Key to Server", timeout: 10); shots("Add Key to Server", long); close().hit()
        open("Keychain"); shots("Keychain", long)
        for (item, name) in [("Generate Key", "Generate Key"), ("Paste Key", "Paste Key"), ("New Identity", "New Identity")] {
            plus().hit(); button(item).hit(); shot(name); close().hit()
        }
        open("Port Forwarding"); shot("Port Forwarding"); row("Database").hit(); shots("Port forward", long); close().hit(); row("Database").hit()
        app.buttons["Dynamic"].firstMatch.hit(); shot("Port forward dynamic"); close().hit()
        open("Snippets"); shot("Snippets"); row("Disk usage").hit(); shot("Snippet"); close().hit()
        open("Known Hosts"); button("Edit").hit(); shot("Known Hosts")
        open("Logs"); shot("Logs")
        open("Connections"); shot("Connections")
        type("bad!name", into: "ssh user@hostname -p port")
        eventually("The address is typed") { app.textFields.matching(NSPredicate(format: "value == 'bad!name'")).firstMatch.exists }
        button("CONNECT").hit(); shot("Quick Connect problem"); button("OK").hit()
        if !split { open("Profile"); shots("Profile", long) }
        open("Sync"); shots("Sync", long)
        open("Settings"); shots("Settings", 3 * long)
    }

    private func editFirstHost() { openGroup("Production"); button("More for Web Server").hit(); item("Edit").hit(); _ = isOpen("Edit Host", timeout: 5) }
}
