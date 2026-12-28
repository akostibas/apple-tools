import XCTest
@testable import AppleToolsLib

/// Opens a real URI, so a window appears in front of the user: attended only.
/// Run with `make test-attended TOOL=open_uri`.
final class OpenURILiveTests: XCTestCase {
    override func setUpWithError() throws {
        try LiveTest.attended("open_uri")
    }

    func testOpensSystemSettingsAndRefusesAMalformedURI() {
        let tool = OpenURITool(host: .test())
        // System Settings opens, and nothing leaves the Mac.
        let (out, isError) = tool.handle(params: ["uri": AnyCodable("x-apple.systempreferences:")])
        XCTAssertFalse(isError, out)
        let (bad, badIsError) = tool.handle(params: ["uri": AnyCodable("")])
        XCTAssertTrue(badIsError, "an empty URI must be refused, got: \(bad)")
    }
}
