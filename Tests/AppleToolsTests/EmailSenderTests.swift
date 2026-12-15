import XCTest
@testable import AppleToolsLib

/// `sender` on draft and reply: the draft must come from the asked-for address or not be made at all.
final class EmailSenderTests: XCTestCase {
    private var savedRunner: (
        (String, [String: String], (() -> AppleScriptRunner.VerifyResult)?) -> (String, String?)
    )!

    private let accountsOutput = """
        me@home.com\tAlexi K\tHome\ttrue
        me@work.com\tAlexi K\tWork\ttrue
        alias@work.com\t\tWork\ttrue
        old@gone.com\tAlexi K\tGone\tfalse

        """

    override func setUp() {
        super.setUp()
        savedRunner = EmailIntegration.runAppleScript
    }

    override func tearDown() {
        EmailIntegration.runAppleScript = savedRunner
        super.tearDown()
    }

    private var ids: [EmailIntegration.SenderIdentity] { EmailIntegration.parseSenderIdentities(accountsOutput) }

    func testParsesEveryAddressOfEveryAccount() {
        XCTAssertEqual(ids.map(\.address), ["me@home.com", "me@work.com", "alias@work.com", "old@gone.com"])
        XCTAssertEqual(ids[1], .init(address: "me@work.com", fullName: "Alexi K", account: "Work", enabled: true))
        XCTAssertFalse(ids[3].enabled)
    }

    func testMatchingAddressBecomesNamedSender() throws {
        XCTAssertEqual(try EmailIntegration.resolveSender("ME@Work.com", among: ids).get(), "Alexi K <me@work.com>")
        XCTAssertEqual(try EmailIntegration.resolveSender("Someone <me@work.com>", among: ids).get(), "Alexi K <me@work.com>")
        XCTAssertEqual(try EmailIntegration.resolveSender("alias@work.com", among: ids).get(), "alias@work.com")
    }

    func testUnknownAddressFailsAndListsUsableOnes() {
        guard case .failure(let e) = EmailIntegration.resolveSender("me@elsewhere.com", among: ids) else {
            return XCTFail("an unknown address must not resolve")
        }
        XCTAssertTrue(e.description.contains("no Mail account sends as 'me@elsewhere.com'"), e.description)
        XCTAssertTrue(e.description.contains("me@work.com"), e.description)
        XCTAssertFalse(e.description.contains("old@gone.com"), "switched-off accounts aren't usable: \(e.description)")
    }

    func testSwitchedOffAccountFails() {
        guard case .failure(let e) = EmailIntegration.resolveSender("old@gone.com", among: ids) else {
            return XCTFail("a switched-off account must not resolve")
        }
        XCTAssertTrue(e.description.contains("switched off"), e.description)
    }

    func testSenderIsSetOnTheOutgoingMessage() throws {
        var script = "", env: [String: String] = [:]
        EmailIntegration.runAppleScript = { s, e, _ in script = s; env = e; return ("1", nil) }
        try EmailIntegration.createDraft(to: "a@b.com", subject: "s", body: "b", cc: nil, sender: "Alexi K <me@work.com>")
        XCTAssertEqual(env["APPLE_TOOLS_EMAIL_SENDER"], "Alexi K <me@work.com>")
        XCTAssertTrue(script.contains("set sender of newMsg to theSender"), script)
        XCTAssertFalse(script.contains("me@work.com"), "the address travels in env, not script source")
    }

    func testNoSenderLeavesMailsDefault() throws {
        var script = "", env: [String: String] = [:]
        EmailIntegration.runAppleScript = { s, e, _ in script = s; env = e; return ("1", nil) }
        try EmailIntegration.createDraft(to: "a@b.com", subject: "s", body: "b", cc: nil)
        XCTAssertNil(env["APPLE_TOOLS_EMAIL_SENDER"])
        XCTAssertFalse(script.contains("sender"), script)
    }

    func testUnknownSenderMakesNoDraft() {
        var scripts: [String] = []
        EmailIntegration.runAppleScript = { [accountsOutput] s, _, _ in
            scripts.append(s)
            return (s.contains("email addresses of acct") ? accountsOutput : "1", nil)
        }
        for action in ["draft", "reply"] {
            let (result, isError) = EmailTool(host: .test()).handle(params: [
                "action": AnyCodable(action), "to": AnyCodable("a@b.com"), "id": AnyCodable("<x@y>"),
                "body": AnyCodable("hi"), "sender": AnyCodable("me@elsewhere.com"),
            ])
            XCTAssertTrue(isError, result)
            XCTAssertTrue(result.contains("no Mail account sends as"), result)
        }
        XCTAssertTrue(scripts.allSatisfy { $0.contains("email addresses of acct") },
                      "only the account lookup may run: \(scripts)")
    }

    func testSenderIsAdvertisedForDraftAndReply() {
        let prop = EmailTool(host: .test()).definition.parameters?.properties?["sender"]
        XCTAssertEqual(prop?.type_, "string")
    }
}

/// Drafts from each enabled account in turn and checks Mail kept that sender. Mail must be running:
///
///     make test-slow TOOL=email
final class EmailSenderLiveTests: XCTestCase {
    func testDraftKeepsTheAskedForSender() throws {
        try LiveTest.writes("email", "draft")
        try LiveTest.requireRunning("Mail")
        let tool = EmailTool(host: .test())
        // Two different accounts, so a pass can't be Mail's default account by luck.
        var seen = Set<String>()
        let picks = try EmailIntegration.senderIdentities().filter { $0.enabled && seen.insert($0.account).inserted }.prefix(2)
        guard !picks.isEmpty else { throw XCTSkip("Nothing to check for sender: Mail has no enabled account.") }

        for pick in picks {
            let subject = "\(LiveTest.label) \(UUID().uuidString)"
            let (drafted, failed) = tool.handle(params: [
                "action": AnyCodable("draft"), "to": AnyCodable("nobody@example.com"), "subject": AnyCodable(subject),
                "body": AnyCodable("Created by a test; safe to delete."), "sender": AnyCodable(pick.address),
            ])
            XCTAssertFalse(failed, drafted)
            let id = try XCTUnwrap(json(drafted)["id"] as? String,
                                   "TEST DRAFT MAY BE LEFT BEHIND, delete '\(subject)' in Mail: \(drafted)")
            defer { _ = tool.handle(params: ["action": AnyCodable("discard"), "id": AnyCodable(id)]) }

            let (found, _) = tool.handle(params: [
                "action": AnyCodable("search"), "query": AnyCodable(subject), "exclude_self": AnyCodable(false),
            ])
            let copy = try XCTUnwrap((json(found)["messages"] as? [[String: Any]])?
                .first { ($0["mailbox"] as? String)?.hasSuffix("Drafts") == true }, "search can't see the draft: \(found)")
            XCTAssertTrue((copy["from"] as? String ?? "").lowercased().contains(pick.address.lowercased()), "\(copy)")
            XCTAssertEqual(copy["account"] as? String, pick.account, "Mail saved the draft in another account")
        }
    }

    private func json(_ s: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] ?? [:]
    }
}
