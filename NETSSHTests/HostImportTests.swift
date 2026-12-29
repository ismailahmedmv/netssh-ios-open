import XCTest
@testable import NET_SSH

/// "Import hosts from a file", and what it says afterwards.
@MainActor
final class HostImportTests: XCTestCase {
    private let file = """
        Host web www
          HostName web.example.com
          User deploy
        Host pi
          HostName=192.0.2.44
          Port 2222
        Host *
          User nobody
        """

    override func setUp() async throws { Vault.shared.hosts = [] }

    func testNewHosts() {
        let v = Vault.shared
        XCTAssertEqual(v.importHosts(file), ImportResult(title: "Added 2 hosts", message: nil))
        XCTAssertEqual(v.hosts.map(\.label), ["web", "pi"])
        XCTAssertEqual(v.hosts.map(\.port), [22, 2222])
        XCTAssertEqual(v.hosts.map(\.username), ["deploy", ""])
    }

    func testHostsThatAreThereStayAsTheyAre() {
        let v = Vault.shared
        _ = v.importHosts(file)
        v.hosts[0].tags = ["mine"]
        XCTAssertEqual(v.importHosts(file), ImportResult(title: "Nothing new to add", message: "All 2 hosts in this file are already in your list."))
        XCTAssertEqual(v.importHosts(file + "\nHost new\n HostName 192.0.2.9\n"), ImportResult(title: "Added 1 host", message: "2 were already in your list, so they were left as they are."))
        XCTAssertEqual(v.hosts.count, 3)
        XCTAssertEqual(v.hosts[0].tags, ["mine"])
    }

    func testOtherFiles() {
        let nothing = ImportResult(title: "No hosts were found in this file", message: "Choose an SSH config file. On a computer it is usually ~/.ssh/config.")
        XCTAssertEqual(Vault.shared.importHosts("just some text"), nothing)
        XCTAssertEqual(Vault.shared.importHosts(nil), nothing)
        XCTAssertTrue(Vault.shared.hosts.isEmpty)
    }

    func testGroups() {
        let v = Vault.shared, g = UUID()
        v.hosts = [Host(label: "a", groupID: g), Host(label: "b"), Host(label: "c", groupID: g)]
        XCTAssertEqual(v.hosts(in: g).map(\.label), ["a", "c"])
    }
}
