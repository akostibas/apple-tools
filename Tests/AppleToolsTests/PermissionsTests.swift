import XCTest
@testable import AppleToolsLib

final class PermissionsTests: XCTestCase {

    private final class FakeSystem: PermissionSystem {
        var statuses: [Permission: PermissionStatus] = [:]
        var fallback: PermissionStatus = .notAsked
        var afterOpening: PermissionStatus = .allowed
        private(set) var requested: [Permission] = []
        private(set) var opened: [Permission] = []

        func status(_ p: Permission) -> PermissionStatus { statuses[p] ?? fallback }
        func openAndCheck(_ p: Permission) -> PermissionStatus { opened.append(p); return afterOpening }
        func request(_ p: Permission) -> PermissionStatus { requested.append(p); return .allowed }
    }

    private let fake = FakeSystem()
    private let musicRunning = MusicIntegration.isMusicRunning

    override func setUp() {
        Permissions.system = fake
        Permissions.mode = .neverAsk
        MusicIntegration.isMusicRunning = { true }
        // If a guard is ever missing, nothing real may happen on the machine running this.
        AppleScriptRunner.osascript = URL(fileURLWithPath: "/usr/bin/false")
    }

    override func tearDown() {
        Permissions.system = MacPermissionSystem()
        Permissions.mode = .ask
        MusicIntegration.isMusicRunning = musicRunning
        AppleScriptRunner.osascript = URL(fileURLWithPath: "/usr/bin/osascript")
    }

    private func call(_ tool: ProbeTool, _ params: [String: Any]) -> (isError: Bool, result: String, refused: [Permission]) {
        let refusals = Permissions.Refusals()
        let (result, isError) = Permissions.$refusals.withValue(refusals) {
            tool.handle(params: params.mapValues { AnyCodable($0) })
        }
        return (isError, result, refusals.all)
    }

    /// Enough to get any action past its own parameter checks.
    private let params: [String: Any] = [
        "id": "x-coredata://none/ICNote/p999999999", "title": "No such thing", "query": "nosuchthing", "text": "x", "body": "x",
        "to": "nobody@example.invalid", "subject": "x", "chat": "nobody@example.invalid", "message_id": 999_999_999,
        "folder": "No such folder", "name": "No such name", "mailbox": "No such mailbox", "start": "2020-01-01", "end": "2020-01-02",
        "start_date": "2020-01-01T10:00:00", "end_date": "2020-01-01T11:00:00", "first_name": "No", "last_name": "Body",
        "path": "documents", "level": 1, "value": "off", "mode": "off", "state": "off", "position": 1, "rating": 1,
        "playlist": "No such playlist", "device": "No such device", "track": "No such track", "due_date": "2020-01-01",
        "loved": true, "on": "off", "seconds": 1, "stars": 1, "volume": 1,
    ]

    private let special: [String: [String: Any]] = [
        "email discard": ["id": "00000000-0000-0000-0000-000000000000"],
        "music stats": ["by": "most-played"], "music mix": ["by": "fresh"],
    ]

    private let needNothing: Set<String> = ["echo", "clipboard", "open_uri"]

    func testWithNothingAllowedEveryActionIsRefusedWithoutAPrompt() {
        for tool in allAppleTools(host: .test()) where !needNothing.contains(tool.definition.name) {
            var actions = [""]
            if case .perAction(let map) = tool.accessPolicy { actions = map.keys.sorted() }
            for action in actions {
                let label = "\(tool.definition.name) \(action)"
                let r = call(tool, params.merging(special[label] ?? [:]) { $1 }.merging(["action": action]) { $1 })
                XCTAssertTrue(r.isError, "\(label) should fail: \(r.result.prefix(200))")
                XCTAssertFalse(r.refused.isEmpty, "\(label) should say what it was missing: \(r.result.prefix(200))")
            }
        }
        XCTAssertEqual(fake.requested, [], "only a deliberate request may prompt")
    }

    func testAtATerminalNothingChanges() {
        Permissions.mode = .ask
        XCTAssertTrue(Permissions.allows(.calendar))
        XCTAssertTrue(Permissions.allowsReading(NSHomeDirectory() + "/Library/Messages/chat.db"))
    }

    func testAnAppThatIsClosedIsOpenedToFindOut() {
        fake.statuses[.controlMusic] = .unknown
        XCTAssertTrue(Permissions.allows(.controlMusic))
        XCTAssertEqual(fake.opened, [.controlMusic])

        fake.afterOpening = .notAsked
        XCTAssertFalse(Permissions.allows(.controlMusic))
    }

    /// Shannon looks this up unasked, so it must not open Music or ask for anything.
    func testWithMusicClosedNothingIsPlaying() {
        MusicIntegration.isMusicRunning = { false }
        fake.statuses[.controlMusic] = .unknown
        let r = call(MusicTool(), ["action": "now-playing"])
        XCTAssertFalse(r.isError)
        XCTAssertTrue(r.result.contains("stopped"), r.result)
        XCTAssertEqual(r.refused, [])
        XCTAssertEqual(fake.opened, [])
    }

    func testAnAppKnownToBeRefusedIsNotOpened() {
        fake.statuses[.controlMusic] = .off
        XCTAssertFalse(Permissions.allows(.controlMusic))
        XCTAssertEqual(fake.opened, [])
    }

    func testWhichPermissionCoversAPath() {
        let home = NSHomeDirectory()
        func refused(_ path: String) -> [Permission] {
            let r = Permissions.Refusals()
            Permissions.$refusals.withValue(r) { _ = Permissions.allowsReading(path) }
            return r.all
        }
        XCTAssertEqual(refused("\(home)/Documents/a.pdf"), [.files])
        XCTAssertEqual(refused("\(home)/Downloads/a.pdf"), [.downloads])
        XCTAssertEqual(refused("\(home)/Desktop/a.pdf"), [.fullDiskAccess])
        XCTAssertEqual(refused("\(home)/Library/Mail"), [.fullDiskAccess])
        XCTAssertEqual(refused("\(home)/Documents Backup/a.pdf"), [])
        XCTAssertEqual(refused("/tmp/a.pdf"), [])
    }

    func testWhatMacOSSaysAboutControllingAnApp() {
        XCTAssertEqual(MacPermissionSystem.control(0), .allowed)
        XCTAssertEqual(MacPermissionSystem.control(-1743), .off)
        XCTAssertEqual(MacPermissionSystem.control(-1744), .notAsked)
        XCTAssertNil(MacPermissionSystem.control(-600), "the app isn't open, so this says nothing")
    }

    /// Reads the real answers: this must come back quickly and raise nothing.
    func testRealStatusesAnswerQuickly() {
        let suite = "apple-tools-permission-tests"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let system = MacPermissionSystem(memory: UserDefaults(suiteName: suite)!)
        let start = Date()
        for p in Permission.allCases { _ = system.status(p) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
    }
}
