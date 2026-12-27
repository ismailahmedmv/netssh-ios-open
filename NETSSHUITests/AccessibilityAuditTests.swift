import XCTest

/// Apple's automated accessibility audit (the same checks as "Run Audit" in Accessibility Inspector) on every page, with
/// something on it: missing labels, small buttons, poor contrast, cut text, text that doesn't grow, wrong element types.
/// Every issue is listed. A button without a name fails the test, because VoiceOver can't use it.
final class AccessibilityAuditTests: ScreenTestCase {
    private var issues: [String] = []
    private var serious: [String] = []

    func testNormalText() throws { try auditAll(nil) }
    func testLargestText() throws { try auditAll(Self.largest) }

    private func auditAll(_ textSize: String?) throws {
        continueAfterFailure = true
        try start(.filled(), textSize: textSize)
        for page in Self.pages + ["Connections"] + (split ? [] : ["Profile"]) + ["Sync", "Settings"] { open(page); try audit(page) }
        openGroup("Production"); try audit("Group"); plus().tap(); try audit("New Host"); moreOptions(); try audit("New Host more options"); close().tap()
        open("Keychain"); plus().tap(); button("Paste Key").tap(); try audit("Paste Key"); close().tap()
        open("Port Forwarding"); plus().tap(); try audit("Port forward"); close().tap()
        open("Snippets"); plus().tap(); try audit("Snippet"); close().tap()
        keep(text: issues.joined(separator: "\n") + "\n", "accessibility \(textSize == nil ? "normal" : "largest") text")
        XCTAssertEqual(serious, [])
    }

    private func audit(_ screen: String) throws {
        RunLoop.current.run(until: Date() + 0.5)
        try app.performAccessibilityAudit(for: .all) { issue in
            let e = issue.element
            let line = "\(screen): \(issue.compactDescription) [\(e?.label ?? "") \(e.map { "\($0.elementType.rawValue) \($0.frame.integral)" } ?? "")]"
            self.issues.append(line)
            if issue.auditType == .sufficientElementDescription, e?.label.contains(".example.com") != true {   // a server address is read as it is
                self.serious.append(line) }
            return true
        }
    }
}
