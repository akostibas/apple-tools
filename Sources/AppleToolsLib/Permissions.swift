import AppKit
import Contacts
import EventKit
import Foundation
import Photos

/// A macOS permission the tools rely on.
public enum Permission: String, Codable, CaseIterable, Sendable {
    case calendar, reminders, contacts, photos, files, downloads
    case fullDiskAccess = "full_disk_access"
    case controlNotes = "control_notes"
    case controlMail = "control_mail"
    case controlMessages = "control_messages"
    case controlMusic = "control_music"
    case controlReminders = "control_reminders"
    case screenRecording = "screen_recording"

    /// The app this lets us control by AppleScript, if that's what it's for.
    public var controlledApp: String? {
        switch self {
        case .controlNotes: return "com.apple.Notes"
        case .controlMail: return "com.apple.mail"
        case .controlMessages: return "com.apple.MobileSMS"
        case .controlMusic: return "com.apple.Music"
        case .controlReminders: return "com.apple.reminders"
        default: return nil
        }
    }

    /// Where the user changes it in System Settings.
    public var settingsURL: URL {
        let pane: String
        switch self {
        case .calendar: pane = "Calendars"
        case .reminders: pane = "Reminders"
        case .contacts: pane = "Contacts"
        case .photos: pane = "Photos"
        case .files, .downloads: pane = "FilesAndFolders"
        case .fullDiskAccess: pane = "AllFiles"
        case .screenRecording: pane = "ScreenCapture"
        case .controlNotes, .controlMail, .controlMessages, .controlMusic, .controlReminders: pane = "Automation"
        }
        return URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_\(pane)")!
    }
}

public enum PermissionStatus: String, Codable, Sendable {
    case allowed
    /// macOS will show its prompt when asked.
    case notAsked = "not_asked"
    /// Only System Settings can change it now.
    case off
    /// macOS can't say, usually because the app to control isn't open.
    case unknown
}

/// Every tool checks here before it touches something macOS protects, so a host can
/// promise that no prompt appears unless it called `request`.
public enum Permissions {
    public enum Mode: Sendable {
        /// Go ahead and let macOS ask, as a person at a terminal expects.
        case ask
        /// Refuse, and record what was missing.
        case neverAsk
    }

    public static var mode: Mode = .ask

    /// Folders covered by `.files`. macOS decides per folder, and has no way to ask without prompting.
    public static var fileRoots: [String] = [NSHomeDirectory() + "/Documents"]

    static var system: PermissionSystem = MacPermissionSystem()

    /// Collects what a tool call was refused. Bound per call, like `AppleScriptRunner.ambientInvocationID`.
    public final class Refusals: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [Permission] = []
        public init() {}
        func add(_ p: Permission) {
            lock.lock(); defer { lock.unlock() }
            if !items.contains(p) { items.append(p) }
        }
        public var all: [Permission] { lock.lock(); defer { lock.unlock() }; return items }
    }
    @TaskLocal public static var refusals: Refusals?

    /// Never prompts, and never opens an app to find out.
    public static func status(_ p: Permission) -> PermissionStatus { system.status(p) }

    /// Shows the macOS prompt if it hasn't been answered. Blocks until it is, so never call on main.
    public static func request(_ p: Permission) -> PermissionStatus { system.request(p) }

    static func allows(_ p: Permission) -> Bool {
        guard mode == .neverAsk else { return true }
        var status = system.status(p)
        // The script about to run would open the app anyway.
        if status == .unknown, p.controlledApp != nil { status = system.openAndCheck(p) }
        if status == .allowed { return true }
        refusals?.add(p)
        return false
    }

    /// Opening a file in another app's folder, or in the user's own, can prompt by itself.
    public static func allowsReading(_ path: String) -> Bool {
        guard mode == .neverAsk else { return true }
        func isInside(_ dir: String) -> Bool { path == dir || path.hasPrefix(dir + "/") }
        if fileRoots.contains(where: isInside) { return allows(.files) }
        let home = NSHomeDirectory()
        if isInside("\(home)/Downloads") { return allows(.downloads) }
        let guarded = ["Library", "Desktop", "Documents"].map { "\(home)/\($0)" }
        return guarded.contains(where: isInside) ? allows(.fullDiskAccess) : true
    }

    /// Nil when the script may run; otherwise the error to return in its place.
    static func controlError(_ p: Permission) -> String? {
        allows(p) ? nil : "not allowed to control this app yet (\(p.rawValue))"
    }
}

/// The questions put to macOS, apart from the policy so tests can answer them.
protocol PermissionSystem {
    func status(_ p: Permission) -> PermissionStatus
    func openAndCheck(_ p: Permission) -> PermissionStatus
    func request(_ p: Permission) -> PermissionStatus
}

struct MacPermissionSystem: PermissionSystem {
    /// What macOS last said about things it can't always be asked about.
    var memory: UserDefaults = .standard
    var home = NSHomeDirectory()

    func status(_ p: Permission) -> PermissionStatus {
        switch p {
        case .calendar: return Self.eventKit(EKEventStore.authorizationStatus(for: .event))
        case .reminders: return Self.eventKit(EKEventStore.authorizationStatus(for: .reminder))
        case .contacts:
            switch CNContactStore.authorizationStatus(for: .contacts) {
            case .notDetermined: return .notAsked
            case .denied, .restricted: return .off
            default: return .allowed
            }
        case .photos:
            switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
            case .authorized, .limited: return .allowed
            case .notDetermined: return .notAsked
            default: return .off
            }
        case .fullDiskAccess: return fullDiskAccess()
        case .files, .downloads:
            if fullDiskAccess() == .allowed { return .allowed }
            // Looking is silent once the user has answered, and prompts before that.
            return remembered(p) == nil ? .notAsked : lookInside(p)
        case .screenRecording:
            if CGPreflightScreenCaptureAccess() { return .allowed }
            return remembered(p) == nil ? .notAsked : .off
        case .controlNotes, .controlMail, .controlMessages, .controlMusic, .controlReminders:
            return control(p, ask: false)
        }
    }

    func openAndCheck(_ p: Permission) -> PermissionStatus {
        open(p)
        return control(p, ask: false)
    }

    func request(_ p: Permission) -> PermissionStatus {
        switch p {
        case .calendar: _ = CalendarIntegration.askForAccess()
        case .reminders: _ = RemindersIntegration.askForAccess()
        case .contacts: _ = ContactsIntegration.askForAccess()
        case .photos: _ = PhotosIntegration.askForAccess()
        case .fullDiskAccess: break // has no prompt
        case .files, .downloads: return lookInside(p)
        case .screenRecording:
            remember(p, CGRequestScreenCaptureAccess() ? .allowed : .off)
        case .controlNotes, .controlMail, .controlMessages, .controlMusic, .controlReminders:
            open(p)
            return control(p, ask: true)
        }
        return status(p)
    }

    static func eventKit(_ s: EKAuthorizationStatus) -> PermissionStatus {
        switch s {
        case .notDetermined: return .notAsked
        case .fullAccess, .authorized: return .allowed
        default: return .off // writeOnly can't read events, which every action needs
        }
    }

    // MARK: Files

    private func fullDiskAccess() -> PermissionStatus {
        // The first exists on every Mac; the rest are for a macOS that moves it.
        let guarded = ["/Library/Application Support/com.apple.TCC/TCC.db",
                       "\(home)/Library/Messages/chat.db", "\(home)/Library/Safari/Bookmarks.plist"]
        for path in guarded {
            let fd = Darwin.open(path, O_RDONLY)
            if fd >= 0 { close(fd); return .allowed }
            if errno == EPERM || errno == EACCES { return .off }
        }
        return .unknown
    }

    private func lookInside(_ p: Permission) -> PermissionStatus {
        let folders = p == .downloads ? ["\(home)/Downloads"] : Permissions.fileRoots
        let refused = folders.contains { root in
            do { _ = try FileManager.default.contentsOfDirectory(atPath: root); return false } catch {
                return (error as NSError).code == NSFileReadNoPermissionError
            }
        }
        remember(p, refused ? .off : .allowed)
        return refused ? .off : .allowed
    }

    // MARK: Controlling apps

    private static let checks = DispatchQueue(label: "apple-tools.permissions", attributes: .concurrent)

    private func running(_ p: Permission) -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: p.controlledApp ?? "").first { !$0.isTerminated }
    }

    private func control(_ p: Permission, ask: Bool) -> PermissionStatus {
        guard let app = running(p) else { return remembered(p) ?? .unknown }
        // By process, not bundle ID: with two users logged in, the ID can reach the other
        // one's copy, and then macOS never answers.
        var pid = app.processIdentifier
        let answer = Answer()
        Self.checks.async {
            var target = AEAddressDesc()
            AECreateDesc(typeKernelProcessID, &pid, MemoryLayout<pid_t>.size, &target)
            defer { AEDisposeDesc(&target) }
            answer.set(AEDeterminePermissionToAutomateTarget(&target, typeWildCard, typeWildCard, ask))
        }
        // A prompt can wait for hours; a plain check that takes this long is stuck.
        guard let code = answer.wait(ask ? .distantFuture : .now() + 3) else { return remembered(p) ?? .unknown }
        guard let status = Self.control(code) else { return remembered(p) ?? .unknown }
        remember(p, status)
        return status
    }

    static func control(_ code: OSStatus) -> PermissionStatus? {
        switch code {
        case noErr: return .allowed
        case OSStatus(errAEEventNotPermitted): return .off
        case OSStatus(errAEEventWouldRequireUserConsent): return .notAsked
        default: return nil
        }
    }

    /// Opens the app out of sight, because macOS only answers about apps that are open.
    private func open(_ p: Permission) {
        guard running(p) == nil, let id = p.controlledApp,
              let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.hides = true
        config.addsToRecentItems = false
        let opened = DispatchSemaphore(value: 0)
        NSWorkspace.shared.openApplication(at: url, configuration: config) { _, _ in opened.signal() }
        _ = opened.wait(timeout: .now() + 8)
    }

    private final class Answer: @unchecked Sendable {
        private let done = DispatchSemaphore(value: 0)
        private var code: OSStatus = 0
        func set(_ c: OSStatus) { code = c; done.signal() }
        func wait(_ limit: DispatchTime) -> OSStatus? { done.wait(timeout: limit) == .success ? code : nil }
    }

    // MARK: Memory

    private func key(_ p: Permission) -> String { "permission.\(p.rawValue)" }
    private func remembered(_ p: Permission) -> PermissionStatus? {
        memory.string(forKey: key(p)).flatMap(PermissionStatus.init)
    }
    private func remember(_ p: Permission, _ s: PermissionStatus) { memory.set(s.rawValue, forKey: key(p)) }
}
