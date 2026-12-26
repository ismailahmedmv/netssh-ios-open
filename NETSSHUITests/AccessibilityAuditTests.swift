import XCTest

/// Apple's automated accessibility audit (the same checks as Xcode's Accessibility Inspector "Run Audit") on every
/// main screen of the iPhone layout: missing labels, small hit areas, poor contrast, clipped text, Dynamic Type
/// support and element traits. Run with `scripts/a11y-audit.sh` before every major release.
///
/// It opens no servers and uses a fresh, empty vault (the simulator app is reinstalled by the script), so no host,
/// key or terminal text is involved.
final class AccessibilityAuditTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true   // report every screen's issues in one run
    }

    /// Default text size.
    func testMainScreensDefaultTextSize() throws {
        try auditAllScreens(textSize: nil)
    }

    /// The largest accessibility text size, where clipped and overlapping text usually shows up.
    func testMainScreensLargestTextSize() throws {
        try auditAllScreens(textSize: "UICTContentSizeCategoryAccessibilityXXXL")
    }

    private func auditAllScreens(textSize: String?) throws {
        let app = XCUIApplication()
        if let textSize { app.launchArguments += ["-UIPreferredContentSizeCategoryName", textSize] }
        app.launch()

        // Vaults tab and each list it opens.
        try audit(app, "Vaults")
        for screen in ["Hosts", "Keychain", "Port Forwarding", "Snippets", "Known Hosts", "Logs"] {
            let row = app.staticTexts[screen].firstMatch
            guard row.waitForExistence(timeout: 5) else { XCTFail("Row \(screen) not found"); continue }
            row.tap()
            try audit(app, screen)
            goBack(app)
        }

        // Connections tab.
        app.tabBars.buttons["Connections"].tap()
        try audit(app, "Connections")

        // Profile tab, Settings and Sync.
        app.tabBars.buttons["Profile"].tap()
        try audit(app, "Profile")
        for screen in ["Settings", "Sync"] {
            let row = app.staticTexts[screen].firstMatch
            guard row.waitForExistence(timeout: 5) else { XCTFail("Row \(screen) not found"); continue }
            row.tap()
            try audit(app, screen)
            goBack(app)
        }
    }

    private func audit(_ app: XCUIApplication, _ screen: String) throws {
        try XCTContext.runActivity(named: "Accessibility audit: \(screen)") { _ in
            try app.performAccessibilityAudit(for: .all) { issue in
                // Returning false records the issue as a test failure, with the element and a description.
                // Only ignore an issue here with a comment saying why it can't be fixed.
                XCTContext.runActivity(named: "\(screen): \(issue.compactDescription)") { _ in }
                return false
            }
        }
    }

    private func goBack(_ app: XCUIApplication) {
        let back = app.navigationBars.buttons.element(boundBy: 0)
        if back.exists { back.tap() }
    }
}
