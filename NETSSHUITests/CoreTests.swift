import XCTest

/// The app's own job, against the throwaway SSH server that scripts/ui-tests.sh starts on this machine: signing in with a
/// password and with a key, a long session, a lot of output, files, port forwarding, and a connection that drops.
final class CoreTests: ScreenTestCase {
    private var user: String { env["NETSSH_SSH_USER"] ?? "" }
    private var password: String { env["NETSSH_SSH_PASS"] ?? "" }
    private var port: Int { Int(env["NETSSH_SSH_PORT"] ?? "") ?? 0 }
    /// A folder that the server's user and the test can both use.
    private var work: String { env["NETSSH_WORK"] ?? "" }
    private let id = TestVault.hostID

    override func setUp() {
        super.setUp()
        XCTAssertFalse(password.isEmpty, "Run this with scripts/ui-tests.sh core")
    }

    private func vault(_ more: [String: Any] = [:], settings: [String: Any] = [:]) -> TestVault {
        var v = TestVault()
        v.hosts = [TestVault.host("Test server", "127.0.0.1", port: port, user: user, id: id, more)]
        v.snippets = [["id": UUID().uuidString, "name": "Say it", "script": "echo {{word}} > \(work)/snippet", "package": ""]]
        v.settings.merge(settings) { $1 }
        return v
    }
    private func connect(trust: Bool = true) {
        open("Hosts"); row("Test server").tap()
        if trust {
            XCTAssertTrue(asksToTrust(20), "The app didn't ask about the new server"); XCTAssertTrue(has("SHA256:", timeout: 1), "The question doesn't show the fingerprint"); keep("First connection")
            let b = app.buttons["Trust"].firstMatch, end = Date() + 10
            while !b.isHittable, Date() < end { RunLoop.current.run(until: Date() + 0.3) }
            if !b.isHittable {   // says whether a finger can press it anyway
                b.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap(); RunLoop.current.run(until: Date() + 3)
                keep(text: "A touch on Trust: \(b.exists ? "nothing happened" : "worked")\n", "Trust not reachable"); keep("Trust touched")
                XCTFail("Trust can't be reached"); return
            }
            b.tap()
        }
        XCTAssertTrue(app.buttons["Close session"].waitForExistence(timeout: 10))
    }
    private func asksToTrust(_ timeout: TimeInterval) -> Bool { has("First time connecting to this server", timeout: timeout) }
    private func text(_ file: String) -> String? { try? String(contentsOfFile: "\(work)/\(file)", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) }
    /// Waits for the connection: what is typed before it goes nowhere.
    private func ready() {
        // A busy test machine can miss the time limit of a login or a new shell once. The card then offers Try Again.
        if !app.images["terminal.fill"].firstMatch.waitForExistence(timeout: 20), app.buttons["Try Again"].exists {
            keep("Terminal: no answer"); button("Try Again").tap(); _ = app.images["terminal.fill"].firstMatch.waitForExistence(timeout: 20)
        }
        RunLoop.current.run(until: Date() + 0.4)
    }
    /// Types a command that writes a file on the server, which proves that typing arrives and the shell answers.
    private func run(_ command: String, writes file: String, _ expected: String, timeout: TimeInterval = 25, line: UInt = #line) {
        ready()
        app.typeText(command + " > \(work)/\(file)\n")
        eventually("“\(command)” ran on the server", timeout: timeout, line: line) { text(file) == expected }
    }

    func testPasswordSignInAndTyping() throws {
        try start(vault(), secrets: ["host-pw-\(id)": password])
        connect()
        run("whoami", writes: "who", user)
        run("echo $TERM ünïcödé", writes: "unicode", "xterm-256color ünïcödé")
        // The key row.
        app.typeText("sleep 60"); app.typeText("\n"); button("^C").tap(); run("echo after", writes: "ctrlc", "after")
        // On a narrow phone the arrows are at the end of the row, behind the keyboard button.
        let up = app.buttons["↑"].firstMatch, narrow = up.frame.maxX > app.frame.maxX - 60
        if narrow { app.buttons["^C"].firstMatch.press(forDuration: 0.05, thenDragTo: app.buttons["Paste"].firstMatch, withVelocity: .slow, thenHoldForDuration: 0.5) }   // held, or the row goes on past the arrows
        button("↑").tap(); button("↑").tap()
        if narrow { up.swipeRight() }
        app.buttons["tab"].firstMatch.tap(); button("^C").tap()
        keep("Terminal")
        // Snippet with a value.
        button("Add").tap(); button("Snippets").tap(); button("Run").tap(); field("word").tap(); app.typeText("banana"); keep("Snippet value")
        app.buttons.matching(NSPredicate(format: "label == 'Run'")).allElementsBoundByIndex.last { $0.isHittable }?.tap()
        eventually("The snippet ran with its value") { text("snippet") == "banana" }
        // Known now, so it doesn't ask again.
        button("Close session").tap(); open("Hosts"); row("Test server").tap()
        XCTAssertFalse(asksToTrust(4), "Asked about a server that is known")
        run("echo again", writes: "again", "again")
        XCTAssertEqual(try savedList("knownHosts").count, 1)
    }

    func testWrongPassword() throws {
        try start(vault(), secrets: ["host-pw-\(id)": "not-the-password"])
        connect()
        XCTAssertTrue(has("The server didn't accept the password", timeout: 20)); keep("Wrong password")
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'error 1' OR label CONTAINS 'NIOSSH'")).firstMatch.exists, "The message isn't written for people")
        // The right one, remembered: the next connection doesn't ask.
        type(password, into: "Password"); row("Remember password").tap(); button("Connect").tap(); noSavedPassword()
        run("echo in", writes: "asked", "in")
        // Started again without the wrong one, which would hide what the app saved.
        try start(); connect(trust: false)
        run("echo remembered", writes: "remembered", "remembered")
    }

    /// Nothing is saved: the app asks, and forgets the password when it isn't told to remember it.
    func testAsksForPassword() throws {
        try start(vault())
        connect(); XCTAssertTrue(has("Password for \(user)@127.0.0.1", timeout: 20)); keep("Password question")
        type(password, into: "Password"); button("Connect").tap(); noSavedPassword()
        run("echo in", writes: "asked2", "in")
        app.typeText("stty size > \(work)/size1\n"); eventually("The shell knows its size") { text("size1")?.isEmpty == false }
        // The server may not touch the clipboard without a yes.
        app.typeText("printf '\\033]52;c;aGVsbG8=\\a'\n")
        XCTAssertTrue(has("copy to your clipboard?", timeout: 10), "The server's text was copied without asking"); keep("Clipboard question"); button("Don't Allow").tap()
        // Reconnect in the same session doesn't ask again.
        app.typeText("exit\n"); XCTAssertTrue(has("Session ended", timeout: 10)); keep("Session ended"); button("Reconnect").tap()
        run("echo again", writes: "again2", "again")
        app.typeText("stty size > \(work)/size2\n"); eventually("The size is the same after Reconnect") { try text("size2") == text("size1") }
        button("Close session").tap(); open("Hosts"); row("Test server").tap()
        XCTAssertTrue(has("Password for \(user)@127.0.0.1", timeout: 20), "The password was remembered without being asked to"); button("Cancel").tap()
        eventually("Cancel closes the session") { !app.buttons["Close session"].exists }
    }

    /// Files from the menu of a host, without a terminal.
    func testFilesFromHostMenu() throws {
        try start(vault(), secrets: ["host-pw-\(id)": password])
        open("Hosts"); button("More for Test server").tap(); button("Files").tap()
        XCTAssertTrue(asksToTrust(20)); button("Trust").tap()
        // A login gets 10 seconds, which a busy test machine can miss once. The page then offers this.
        if !has("Folder .ssh", timeout: 20), app.buttons["Try Again"].exists { keep("Files: no answer"); button("Try Again").tap() }
        XCTAssertTrue(has("Folder .ssh", timeout: 20), "The files don't show"); keep("Files from the host menu"); button("Done").tap()
        XCTAssertFalse(app.buttons["Close session"].exists, "A terminal opened too")
    }

    /// Makes a key in the app, puts it on the server with the password, and signs in with it.
    func testNewKeyOnServer() throws {
        try? FileManager.default.removeItem(atPath: "\(work)/key")
        try start(vault())
        open("Hosts"); row("Test server").press(forDuration: 1.2); button("Add SSH Key to Server").tap()
        button("Generate a new key first").tap(); button("Generate").tap(); button("Done").tap()
        app.secureTextFields.firstMatch.tap(); app.typeText(password)
        scroll(to: { app.buttons["Add Key to Server"].firstMatch }, "Add Key to Server").tap()   // the keyboard can cover it
        XCTAssertTrue(asksToTrust(20)); button("Trust").tap()
        XCTAssertTrue(has("Key login verified", timeout: 40), "The key wasn't added"); keep("Key added"); button("Done").tap(); noSavedPassword()
        XCTAssertNotNil(try savedList("hosts")[0]["keyID"])
        row("Test server").tap()
        run("echo $SSH_CONNECTION | cut -d' ' -f4", writes: "key", "\(port)")
    }

    func testKeyFromFile() throws {
        let pem = try XCTUnwrap(env["NETSSH_SSH_KEYFILE"].flatMap { try? String(contentsOfFile: $0, encoding: .utf8) })
        var v = vault(["keyID": TestVault.keyID])
        v.keys = [["id": TestVault.keyID, "label": "test", "type": "ED25519", "publicKey": ""]]
        try start(v, secrets: ["key-\(TestVault.keyID)": pem])
        connect(); run("echo key", writes: "keyfile", "key")
    }

    /// A list only holds the rows near the visible ones, so it scrolls down. Never up: a swipe down at the top closes the sheet.
    private func inList(_ name: String) -> Bool {
        for _ in 0..<5 {
            let row = app.buttons[name].firstMatch
            if row.waitForExistence(timeout: 3), row.isHittable { return true }
            app.swipeUp()
        }
        return false
    }

    func testFiles() throws {
        try start(vault(), secrets: ["host-pw-\(id)": password])
        connect()
        run("echo hello | tee notes.txt", writes: "made", "hello")
        button("Add").tap(); button("SFTP Files").tap()
        XCTAssertTrue(has("Folder .ssh", timeout: 20)); keep("Files")
        button("Add").tap(); button("New folder").tap(); app.alerts.textFields.firstMatch.tap(); app.alerts.textFields.firstMatch.typeText("netssh made this"); button("Create").tap()
        XCTAssertTrue(inList("Folder netssh made this"), "The new folder isn't in the list")
        app.buttons["Folder netssh made this"].firstMatch.press(forDuration: 1.2); button("Rename").tap()
        let f = app.alerts.textFields.firstMatch; f.tap(); f.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 30) + "renamed"); app.alerts.buttons["Rename"].tap()
        XCTAssertTrue(inList("Folder renamed")); app.buttons["Folder renamed"].firstMatch.tap()
        XCTAssertFalse(has("File ", timeout: 2)); keep("Files empty folder"); row("..").tap()
        XCTAssertTrue(inList("Folder renamed")); app.buttons["Folder renamed"].firstMatch.press(forDuration: 1.2); button("Delete").tap(); app.alerts.buttons["Delete"].tap()
        eventually("The folder is deleted") { !app.buttons["Folder renamed"].exists }
        XCTAssertTrue(inList("File notes.txt"), "The new file isn't in the list"); keep("Files end")
        button("Done").tap()
        run("echo still", writes: "aftersftp", "still")
    }

    func testPortForwarding() throws {
        let web = Int(env["NETSSH_HTTP_PORT"] ?? "") ?? 0
        var v = vault()
        v.forwards = [["id": UUID().uuidString, "label": "Web", "kind": "Local", "hostID": id, "bindAddress": "127.0.0.1", "localPort": 18080, "destination": "127.0.0.1", "destinationPort": web]]
        try start(v, secrets: ["host-pw-\(id)": password])
        XCTAssertNil(get(18080), "Something else uses port 18080")
        connect(); run("echo up", writes: "fwd", "up")
        eventually("The page comes through the forwarded port") { get(18080)?.contains("netssh test page") == true }
        #if !targetEnvironment(macCatalyst)
        XCUIDevice.shared.press(.home); RunLoop.current.run(until: Date() + 5); app.activate()
        eventually("The port works after leaving the app") { get(18080)?.contains("netssh test page") == true }
        #endif
        button("Close session").tap()
        eventually("The port closes with the session") { get(18080) == nil }
    }

    /// A lot of output, and the app still answers.
    func testFlood() throws {
        try start(vault(), secrets: ["host-pw-\(id)": password])
        connect(); run("echo ready", writes: "ready", "ready")
        let began = Date()
        app.typeText("seq 1 2000000; echo done > \(work)/flood\n")
        eventually("2 million lines arrive", timeout: 240) { text("flood") == "done" }
        let took = Date().timeIntervalSince(began)
        app.typeText("yes\n"); RunLoop.current.run(until: Date() + 5)
        let stop = Date(); button("^C").tap(); app.typeText("echo stopped > \(work)/stopped\n")
        eventually("^C stops endless output", timeout: 60) { text("stopped") == "stopped" }
        keep(text: "2 million lines (15 MB): \(Int(took)) s\nendless output stopped after: \(String(format: "%.1f", Date().timeIntervalSince(stop))) s\n", "speed")
    }

    func testLongSession() throws {
        try start(vault(), secrets: ["host-pw-\(id)": password])
        connect(); run("echo start", writes: "long0", "start")
        for i in 1...4 { RunLoop.current.run(until: Date() + 60); run("echo \(i)", writes: "long\(i)", "\(i)") }
        #if !targetEnvironment(macCatalyst)
        XCUIDevice.shared.press(.home); RunLoop.current.run(until: Date() + 15); app.activate()
        run("echo back", writes: "back", "back")
        #endif
    }

    func testServerClosesConnection() throws {
        try start(vault(), secrets: ["host-pw-\(id)": password])
        connect(); run("echo up", writes: "drop", "up")
        app.typeText("kill -9 $PPID\n")
        RunLoop.current.run(until: Date() + 5); keep("Connection dropped")
        XCTAssertTrue(has("Connection lost", timeout: 10), "Nothing says that the connection is gone")
        button("Reconnect").tap()
        run("echo reconnected", writes: "reconnect", "reconnected")
        #if !targetEnvironment(macCatalyst)
        // Gone while the app was away: it connects again on its own.
        app.typeText("(sleep 3; kill -9 $PPID) &\n"); XCUIDevice.shared.press(.home); RunLoop.current.run(until: Date() + 8); app.activate()
        run("echo alone", writes: "alone", "alone", timeout: 40)
        #endif
    }

    /// A network that goes silent, as when a phone loses its signal: Keep Alive must notice it.
    func testSilentNetwork() throws {
        try start(vault(settings: ["keepAlive": 15]), secrets: ["host-pw-\(id)": password])
        connect(); run("echo up", writes: "silent", "up")
        app.typeText("kill -STOP $PPID\n")
        XCTAssertTrue(has("The server stopped answering after", timeout: 100), "The app doesn't notice that the server stopped answering"); keep("Server went silent")
    }

    func testEveryTerminalTheme() throws {
        for theme in ["Default", "Classic", "Termius Dark", "Light", "Solarized Dark", "Dracula", "Hacker"] {
            try start(vault(settings: ["themeName": theme]), secrets: ["host-pw-\(id)": password])
            connect(); ready()
            app.typeText("clear; for i in 0 1 2 3 4 5 6 7; do printf \"\\033[3${i}mcolor $i \\033[1mbold\\033[0m\\n\"; done; echo ok > \(work)/theme\n")
            eventually("The colors are printed") { text("theme") == "ok" }
            try? FileManager.default.removeItem(atPath: "\(work)/theme")
            RunLoop.current.run(until: Date() + 0.5); keep("Terminal theme \(theme)")
        }
    }

    /// Face ID for open sessions. The simulator's Face ID is switched on by the script, and the match is sent from here.
    func testSessionLock() throws {
        try start(vault(settings: ["sessionLock": true, "sessionLockMinutes": 0]), secrets: ["host-pw-\(id)": password])
        connect(); run("echo up", writes: "lock", "up")
        if split { open("Snippets"); find(app.staticTexts.matching(NSPredicate(format: "label == 'Test server'")), "Test server").tap() }
        else { button("Hide terminal").tap(); open("Hosts"); open("Connections"); row("Test server").tap() }
        let locked = app.staticTexts["Session locked"].waitForExistence(timeout: 5)
        keep("Session locked"); XCTAssertTrue(locked, "The session opened without Face ID")
        // The first time, iOS asks whether the app may use Face ID.
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons.matching(NSPredicate(format: "label IN %@", ["Allow", "OK"])).firstMatch
        if allow.waitForExistence(timeout: 4) { keep("May the app use Face ID"); allow.tap() }
        eventually("Face ID opens the session", timeout: 40) {
            // A match that comes before iOS looks for a face counts as a failed try, and then the app waits for a tap.
            let again = app.buttons["Unlock with Face ID"].firstMatch
            if again.exists, again.isEnabled, again.isHittable { again.tap() }
            RunLoop.current.run(until: Date() + 2)
            CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName("com.apple.BiometricKit_Sim.pearl.match" as CFString), nil, nil, true)
            RunLoop.current.run(until: Date() + 2)
            return !app.staticTexts["Session locked"].exists
        }
        run("echo open", writes: "unlocked", "open")
    }

    /// One request over plain sockets. nil if nothing listens on the port.
    private func get(_ port: Int) -> String? {
        let s = socket(AF_INET, SOCK_STREAM, 0); defer { Darwin.close(s) }
        var t = timeval(tv_sec: 3, tv_usec: 0); setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &t, socklen_t(MemoryLayout<timeval>.size))
        var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_port = in_port_t(port).bigEndian; a.sin_addr.s_addr = inet_addr("127.0.0.1")
        let ok = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard ok == 0 else { return nil }
        let q = "GET / HTTP/1.0\r\n\r\n"; _ = q.withCString { Darwin.send(s, $0, strlen($0), 0) }
        var out = [UInt8](), buf = [UInt8](repeating: 0, count: 4096)
        while case let n = recv(s, &buf, buf.count, 0), n > 0 { out += buf[0..<n] }
        return String(decoding: out, as: UTF8.self)
    }
}
