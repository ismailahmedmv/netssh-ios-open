import XCTest

/// Apple's automated accessibility audit (the same checks as "Run Audit" in Accessibility Inspector) on every page, with
/// something on it: missing labels, small buttons, poor contrast, cut text, text that doesn't grow, wrong element types.
/// Every issue is listed. A button without a name fails the test, because VoiceOver can't use it.
final class AccessibilityAuditTests: ScreenTestCase {
    private var issues: [String] = []
    private var serious: [String] = []

    func testNormalText() throws { try auditAll(nil) }
    #if !targetEnvironment(macCatalyst)
    func testLargestText() throws { try auditAll(Self.largest) }
    #endif

    private func auditAll(_ textSize: String?) throws {
        continueAfterFailure = true
        try start(.filled(), textSize: textSize)
        for page in Self.pages + ["Connections"] + (split ? [] : ["Profile"]) + ["Sync", "Settings"] { open(page); try audit(page) }
        openGroup("Production"); try audit("Group"); plus().hit(); try audit("New Host"); moreOptions(); try audit("New Host more options"); close().hit()
        open("Keychain"); plus().hit(); button("Paste Key").hit(); try audit("Paste Key"); close().hit()
        open("Port Forwarding"); plus().hit(); try audit("Port forward"); close().hit()
        open("Snippets"); plus().hit(); try audit("Snippet"); close().hit()
        keep(text: issues.joined(separator: "\n") + "\n", "accessibility \(textSize == nil ? "normal" : "largest") text")
        XCTAssertEqual(serious, [])
    }

    /// On a Mac the audit also reports windows, groups, list rows, the Touch Bar and the parts that menus are made of, which are
    /// the Mac's own. What counts there is a control without a name.
    private func isNamelessControl(_ e: XCUIElement) -> Bool {
        let controls: [XCUIElement.ElementType] = [.button, .radioButton, .checkBox, .switch, .toggle, .popUpButton, .textField, .secureTextField, .textView, .slider, .link]
        return controls.contains(e.elementType) && e.label.isEmpty && e.title.isEmpty && e.frame.height > 6
    }

    private func audit(_ screen: String) throws {
        RunLoop.current.run(until: Date() + 0.5)
        try app.performAccessibilityAudit(for: .all) { issue in
            let e = issue.element
            let line = "\(screen): \(issue.compactDescription) [\(e?.label ?? "") \(e.map { "\($0.elementType.rawValue) \($0.frame.integral)" } ?? "")]"
            self.issues.append(line)
            if issue.auditType == .sufficientElementDescription, e?.label.contains(".example.com") != true,   // a server address is read as it is
               !self.isMac || e.map(self.isNamelessControl) == true {
                self.serious.append(line) }
            return true
        }
    }
}
