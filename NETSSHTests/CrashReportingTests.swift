import XCTest
@testable import NET_SSH

/// A crash report must not carry anything that identifies the user or their servers.
final class CrashReportingTests: XCTestCase {
    func testServersAndPeopleAreRemoved() {
        for (text, secret) in [
            ("connect 203.0.113.10:22 failed", "203.0.113.10"),
            ("connect 2001:db8:85a3::8a2e:370:7334 failed", "370"),
            ("no route to db-1.prod.example.com", "example"),
            ("no route to pi.local", "pi"),
            ("sign-in as admin@web-server refused", "admin"),
            ("open sftp://files.example.com/secret", "secret"),
            ("no such file /Users/sam/keys/id_ed25519", "sam"),
            ("bad key ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKtpR", "AAAAC3"),
            ("-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXk\n-----END OPENSSH PRIVATE KEY-----", "b3Blbn"),
        ] {
            let clean = CrashReporting.clean(text)
            XCTAssertFalse(clean.contains(secret), clean)
            XCTAssertTrue(clean.contains("[redacted]"), clean)
        }
    }

    func testATwoLetterNameGoesOnlyAsAWholeWord() {
        XCTAssertEqual(CrashReporting.redact("ping pi failed, PI: no route", "pi"), "ping [redacted] failed, [redacted]: no route")
    }

    func testWhatFixesABugStays() {
        let text = "Fatal error: Index out of range: file Swift/ContiguousArrayBuffer.swift, line 600"
        XCTAssertEqual(CrashReporting.clean(text), text)
    }

    func testLibraryPathsLoseTheUserAndTheInstallation() {
        XCTAssertEqual(CrashReporting.cleanPath("/Users/sam/Applications/NET SSH.app/Contents/MacOS/NET SSH"),
                       "/Users/[redacted]/Applications/NET SSH.app/Contents/MacOS/NET SSH")
        XCTAssertEqual(CrashReporting.cleanPath("/private/var/containers/Bundle/Application/6F1C2B8E-1D2A-4C55-9E0B-1A2B3C4D5E60/NET SSH.app/NET SSH"),
                       "/private/var/containers/Bundle/Application/[redacted]/NET SSH.app/NET SSH")
        XCTAssertEqual(CrashReporting.cleanPath("/usr/lib/swift/libswiftCore.dylib"), "/usr/lib/swift/libswiftCore.dylib")
    }
}
