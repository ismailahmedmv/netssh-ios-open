import XCTest
@testable import NET_SSH

/// A broken or unexpected switch file must never turn features off by accident.
final class RemoteSwitchesTests: XCTestCase {
    func testOffListWithMessage() {
        let json = #"{"apple":{"off":{"sync":"Sync is paused."}},"android":{"off":{"installKey":""}}}"#
        XCTAssertEqual(RemoteSwitches.parse(Data(json.utf8)), ["sync": "Sync is paused."])
    }

    func testEmptyMessageGetsDefault() throws {
        let off = try XCTUnwrap(RemoteSwitches.parse(Data(#"{"apple":{"off":{"installKey":""}}}"#.utf8)))
        XCTAssertFalse(off["installKey", default: ""].isEmpty)
    }

    func testUnknownNamesAreIgnored() {
        XCTAssertEqual(RemoteSwitches.parse(Data(#"{"apple":{"off":{"everything":"x"}}}"#.utf8)), [:])
    }

    func testBrokenFileChangesNothing() {
        XCTAssertNil(RemoteSwitches.parse(Data("<html>not json</html>".utf8)))
        XCTAssertEqual(RemoteSwitches.parse(Data("{}".utf8)), [:])
    }
}
