import XCTest
@testable import AppleToolsLib

final class OpenURIToolTests: XCTestCase {
    var tool: OpenURITool!

    override func setUp() {
        super.setUp()
        tool = OpenURITool(host: .test())
    }

    // MARK: - Tool definition

    func testToolDefinitionName() {
        XCTAssertEqual(tool.definition.name, "open_uri")
    }

    func testToolDefinitionDescription() {
        XCTAssertTrue(tool.definition.description.contains("URI"))
    }

    func testToolDefinitionRequiresURI() {
        XCTAssertEqual(tool.definition.parameters?.required, ["uri"])
    }

    // MARK: - Parameter validation

    func testMissingURIParameter() {
        let (result, isError) = tool.handle(params: [:])
        XCTAssertTrue(isError)
        XCTAssertEqual(result, "missing required parameter: uri")
    }

    func testNilParams() {
        let (result, isError) = tool.handle(params: nil)
        XCTAssertTrue(isError)
        XCTAssertEqual(result, "missing required parameter: uri")
    }

    func testEmptyURIParameter() {
        let (result, isError) = tool.handle(params: ["uri": AnyCodable("")])
        XCTAssertTrue(isError)
        XCTAssertEqual(result, "missing required parameter: uri")
    }

    func testInvalidURI() {
        // URL(string:) rejects strings with certain invalid characters.
        let (result, isError) = tool.handle(params: ["uri": AnyCodable("ht tp://bad url with spaces")])
        XCTAssertTrue(isError)
        XCTAssertTrue(result.contains("invalid URI"))
    }

    // MARK: - Refused kinds

    /// Records whether the user would have been asked, and says no.
    private final class DenyingConfirmer: Confirmer {
        var asked: [String] = []
        func confirm(title: String, message: String) -> Bool {
            asked.append(message)
            return false
        }
    }

    private func open(_ uri: String) -> (result: String, asked: Bool) {
        let confirmer = DenyingConfirmer()
        let tool = OpenURITool(host: ToolHost(fileSink: LocalFileSink(), confirmer: confirmer, appName: "test"))
        let (result, isError) = tool.handle(params: ["uri": AnyCodable(uri)])
        XCTAssertTrue(isError, "\(uri) must not open in a unit test")
        return (result, !confirmer.asked.isEmpty)
    }

    func testRiskyKindsAreRefusedWithoutAsking() {
        for uri in [
            "file:///Applications/Calculator.app", "FILE:///etc/hosts", "File:/tmp/x.command",
            "smb://server/share", "SmB://server/share", "afp://server", "nfs://server/x", "cifs://server/x",
            "ftp://server/x", "shannon://connect?token=x", "SHANNON://connect",
        ] {
            let (result, asked) = open(uri)
            XCTAssertFalse(asked, "\(uri) reached the dialog")
            XCTAssertTrue(result.contains("can't be opened"), "\(uri): \(result)")
        }
    }

    // A bare path names a file just as file: does.
    func testAURIWithoutASchemeIsRefusedWithoutAsking() {
        for uri in ["/Applications/Calculator.app", "example.com", "//server/share", " file:///etc/hosts"] {
            let (result, asked) = open(uri)
            XCTAssertFalse(asked, "\(uri) reached the dialog")
            XCTAssertTrue(result.contains("invalid URI") || result.contains("can't be opened"), "\(uri): \(result)")
        }
    }

    func testEverythingElseStillAsksTheUser() {
        for uri in [
            "https://example.com", "http://example.com", "mailto:user@example.com", "tel:+15551234567",
            "shortcuts://run-shortcut?name=x", "maps://?q=coffee", "music://", "x-apple.systempreferences:",
            "https://example.com/file://x",
        ] {
            let (result, asked) = open(uri)
            XCTAssertTrue(asked, "\(uri) should reach the dialog, got: \(result)")
            XCTAssertTrue(result.contains("User denied"), "\(uri): \(result)")
        }
    }

    // MARK: - Approval dialog

    func testReturnCannotApproveTheDialogAndEscapeDenies() {
        let saved = UserConfirmation.runAppleScript
        defer { UserConfirmation.runAppleScript = saved }
        var script = ""
        var reply = (stdout: "", ok: true)
        UserConfirmation.runAppleScript = { source, _ in script = source; return reply }

        reply = ("button returned:Allow, gave up:false", true)
        XCTAssertTrue(UserConfirmation.presentDialog(title: "t", message: "m"))
        XCTAssertFalse(script.contains("default button"), script)
        XCTAssertTrue(script.contains("cancel button \"Deny\""), script)

        // What AppleScript returns for Escape or Deny, for no answer in time, and for no button.
        for denied in [("", false), ("button returned:, gave up:true", true), ("", true)] {
            reply = denied
            XCTAssertFalse(UserConfirmation.presentDialog(title: "t", message: "m"), "\(denied)")
        }
    }

    // MARK: - Preflight

    func testPreflightNoPermissionsRequired() {
        let (ok, message) = tool.preflight()
        XCTAssertTrue(ok)
        XCTAssertEqual(message, "no permissions required")
    }
}
