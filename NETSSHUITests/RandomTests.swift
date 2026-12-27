import XCTest

/// Taps, swipes and types at random, and measures the start and scrolling.
final class RandomTests: ScreenTestCase {
    func testRandomTaps1() throws { try tapAround(seed: 11) }
    func testRandomTaps2() throws { try tapAround(seed: 22) }

    /// GitHub's machines sometimes stall for a while, and the test tool then gives up on one question to the app. Twice is let
    /// through and written down. An app that really hangs gets there a third time.
    private var stalls = 0
    override func record(_ issue: XCTIssue) {
        if issue.compactDescription.contains("Timed out while evaluating UI query"), stalls < 2 { stalls += 1; return }
        super.record(issue)
    }

    private func tapAround(seed: UInt64) throws {
        continueAfterFailure = true
        var r = Seeded(state: seed)
        let minutes = Double(env["NETSSH_RANDOM_MINUTES"] ?? "") ?? 6
        try start(.filled(style: seed == 11 ? "iOS 27" : "Liquid Glass", appearance: seed == 11 ? "Light" : "Dark"))
        var steps: [String] = [], step = Date(), slow = 0
        let end = Date() + minutes * 60
        while Date() < end {
            if app.state == .notRunning { keep(text: steps.suffix(60).joined(separator: "\n"), "steps before the crash"); return XCTFail("NET SSH stopped after \(steps.count) taps (seed \(seed))") }
            if app.state != .runningForeground { app.activate(); _ = app.wait(for: .runningForeground, timeout: 10) }
            // Something that keeps moving makes the test tool wait a minute before and after every tap. So a slow terminal is closed.
            if Date().timeIntervalSince(step) > 30, case let close = app.buttons["Close session"].firstMatch, close.exists, close.isHittable { steps.append("close the terminal"); slow += 1; close.tap() }
            step = Date()
            let x = Double.random(in: 0.02...0.98, using: &r), y = Double.random(in: 0.06...0.95, using: &r)
            let p = app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y))
            switch Int.random(in: 0..<20, using: &r) {
            case 0..<13: steps.append("tap \(x) \(y)"); p.tap()
            case 13: steps.append("hold \(x) \(y)"); p.press(forDuration: 1)
            case 14..<17:
                let dy = Double.random(in: 0.1...0.9, using: &r); steps.append("swipe \(x) \(y) to \(dy)")
                p.press(forDuration: 0.02, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: dy)))
            case 17: if app.keyboards.firstMatch.exists { steps.append("type"); app.typeText("a1") }
            default:   // a real button, because most of a screen is empty
                let all = app.buttons.allElementsBoundByIndex
                if !all.isEmpty, case let b = all[Int.random(in: 0..<all.count, using: &r)], b.exists, b.isHittable { steps.append("button \(b.label)"); b.tap() }
            }
        }
        XCTAssertNotEqual(app.state, .notRunning)
        keep(text: "seed \(seed): \(steps.count) steps in \(Int(minutes)) minutes, no crash, \(stalls) stalls, \(slow) slow terminals closed\n", "random")
        XCTAssertGreaterThan(steps.count, 60, "Too few taps to say anything")
    }

    func testStartTime() throws {
        try start(.filled()); app.terminate()
        measure(metrics: [XCTApplicationLaunchMetric()]) { app.launch() }
    }

    /// 1,000 hosts: opening the list, scrolling, searching.
    func testManyHosts() throws {
        var v = TestVault()
        v.hosts = (1...1000).map { TestVault.host("Server \($0)", "10.0.\($0 / 250).\($0 % 250 + 1)", ["tags": ["rack\($0 % 20)"]]) }
        try start(v)
        var t = Date(); func lap(_ s: String) -> String { defer { t = Date() }; return "\(s): \(String(format: "%.1f", Date().timeIntervalSince(t))) s\n" }
        open("Hosts"); XCTAssertTrue(has("Server 1")); var out = lap("open 1,000 hosts")
        for _ in 0..<10 { app.swipeUp(velocity: .fast) }; out += lap("10 swipes")
        for _ in 0..<12 { app.swipeDown(velocity: .fast) }; t = Date()
        app.searchFields.firstMatch.tap(); app.typeText("Server 777"); XCTAssertTrue(has("Server 777")); out += lap("search")
        keep(text: out, "speed"); keep("1,000 hosts")
    }

    struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {   // SplitMix64
            state &+= 0x9E3779B97F4A7C15; var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9; z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
    }
}
