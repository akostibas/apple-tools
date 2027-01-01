import EventKit
import Foundation

/// Shared Apple Reminders (EventKit) integration. All EventKit access for
/// reminders lives here.
///
/// Consumers: RemindersTool (LLM tool wrapper) and any future reminders
/// integration point.
///
/// Design: stateless enum with static methods. A single shared EKEventStore
/// is retained internally because EventKit expects a long-lived store.
public enum RemindersIntegration {

    private static let store = EKEventStore()

    // MARK: - Types

    public enum RemindersError: Error, CustomStringConvertible {
        case accessDenied
        case listNotFound(String)
        case reminderNotFound(String)
        case invalidDate(String)
        case saveFailed(String)
        case completeFailed(String)
        case duplicateList(String)
        case accountNotFound(String, available: [String])
        case noWritableSource
        case saveListFailed(String)

        public var description: String {
            switch self {
            case .accessDenied:
                return "Reminders access denied. Grant permission in System Settings → Privacy & Security → Reminders."
            case .listNotFound(let name):
                return "no reminder list found with name: \(name)"
            case .reminderNotFound(let id):
                return "reminder not found with id: \(id)"
            case .invalidDate(let field):
                return "invalid \(field) format (use ISO 8601, e.g. 2026-04-15T09:00:00Z)"
            case .saveFailed(let reason):
                return "failed to save reminder: \(reason)"
            case .completeFailed(let reason):
                return "failed to complete reminder: \(reason)"
            case .duplicateList(let name):
                return "a reminder list named '\(name)' already exists"
            case .accountNotFound(let name, let available):
                let list = available.isEmpty ? "none" : available.joined(separator: ", ")
                return "no account (source) found matching '\(name)'. Available accounts: \(list)"
            case .noWritableSource:
                return "no account available to hold a new reminder list"
            case .saveListFailed(let reason):
                return "failed to create reminder list: \(reason)"
            }
        }
    }

    // MARK: - Access

    public static func requestAccess() -> Bool { Permissions.allows(.reminders) && askForAccess() }

    static func askForAccess() -> Bool {
        let semaphore = DispatchSemaphore(value: 0)
        var granted = false

        if #available(macOS 14.0, *) {
            store.requestFullAccessToReminders { result, _ in
                granted = result
                semaphore.signal()
            }
        } else {
            store.requestAccess(to: .reminder) { result, _ in
                granted = result
                semaphore.signal()
            }
        }

        semaphore.wait()
        return granted
    }

    public static func preflight() -> (ok: Bool, message: String) {
        let granted = requestAccess()
        return (granted, granted ? "reminders access granted" : "reminders access denied")
    }

    // MARK: - Lists

    public static func allLists() -> [EKCalendar] {
        store.calendars(for: .reminder)
    }

    public static func defaultListForNewReminders() -> EKCalendar? {
        store.defaultCalendarForNewReminders()
    }

    /// Resolve reminder lists by case-insensitive name match.
    public static func resolveLists(name: String) -> [EKCalendar]? {
        let matching = store.calendars(for: .reminder).filter { $0.title.lowercased() == name.lowercased() }
        return matching.isEmpty ? nil : matching
    }

    /// Sources (accounts) that can hold reminder lists — i.e. that already
    /// expose at least one reminder calendar, or are the local ("On My Mac")
    /// source. We deliberately do not include every CalDAV source: many are
    /// event-only (Holidays, subscribed calendars) and can't hold reminders.
    /// Titles are what the user sees as "accounts" (e.g. "iCloud", "On My Mac").
    public static func reminderSources() -> [EKSource] {
        store.sources.filter { source in
            !source.calendars(for: .reminder).isEmpty || source.sourceType == .local
        }
    }

    // MARK: - List creation

    /// Create a new reminder list. Rejects a duplicate name (case-insensitive)
    /// even though EventKit would otherwise allow it. When `account` is given,
    /// the list is created under the matching source; otherwise it inherits the
    /// source of the default list for new reminders, falling back to the first
    /// writable source.
    public static func createList(name: String, account: String?) throws -> EKCalendar {
        if resolveLists(name: name) != nil {
            throw RemindersError.duplicateList(name)
        }

        let sources = reminderSources()
        let source: EKSource
        if let account = account {
            guard let matched = sources.first(where: { $0.title.lowercased() == account.lowercased() }) else {
                // Dedupe titles (e.g. two sources both named "iCloud") for a clean hint.
                var seen = Set<String>()
                let available = sources.map { $0.title }.filter { seen.insert($0).inserted }
                throw RemindersError.accountNotFound(account, available: available)
            }
            source = matched
        } else if let defaultSource = store.defaultCalendarForNewReminders()?.source {
            source = defaultSource
        } else if let first = sources.first {
            source = first
        } else {
            throw RemindersError.noWritableSource
        }

        let calendar = EKCalendar(for: .reminder, eventStore: store)
        calendar.title = name
        calendar.source = source

        do {
            try store.saveCalendar(calendar, commit: true)
        } catch {
            throw RemindersError.saveListFailed(error.localizedDescription)
        }
        return calendar
    }

    /// Live-test cleanup only; the tool deliberately has no list delete.
    static func removeList(_ list: EKCalendar) throws {
        try store.removeCalendar(list, commit: true)
    }

    // MARK: - Fetch

    /// Synchronously fetch reminders matching a predicate.
    public static func fetchReminders(predicate: NSPredicate) -> [EKReminder] {
        let semaphore = DispatchSemaphore(value: 0)
        var result: [EKReminder] = []
        store.fetchReminders(matching: predicate) { reminders in
            result = reminders ?? []
            semaphore.signal()
        }
        semaphore.wait()
        return result
    }

    /// Predicate matching all reminders (complete + incomplete) in the given lists.
    public static func predicateForAllReminders(in calendars: [EKCalendar]?) -> NSPredicate {
        store.predicateForReminders(in: calendars)
    }

    /// Predicate matching incomplete reminders in the given lists.
    public static func predicateForIncompleteReminders(in calendars: [EKCalendar]?) -> NSPredicate {
        store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: calendars)
    }

    /// Find a reminder by its calendarItemExternalIdentifier or calendarItemIdentifier.
    public static func findReminder(id: String) -> EKReminder? {
        let predicate = predicateForAllReminders(in: nil)
        let all = fetchReminders(predicate: predicate)
        return all.first { $0.calendarItemExternalIdentifier == id || $0.calendarItemIdentifier == id }
    }

    // MARK: - Mutations

    public static func createReminder(
        title: String,
        list: EKCalendar?,
        dueDate: Date?,
        notes: String?
    ) throws -> EKReminder {
        let reminder = EKReminder(eventStore: store)
        reminder.title = title
        reminder.calendar = list ?? store.defaultCalendarForNewReminders()

        if let dueDate = dueDate {
            reminder.dueDateComponents = Calendar.current.dateComponents(
                [.year, .month, .day, .hour, .minute, .second], from: dueDate
            )
        }
        if let notes = notes {
            reminder.notes = notes
        }

        do {
            try store.save(reminder, commit: true)
        } catch {
            throw RemindersError.saveFailed(error.localizedDescription)
        }
        return reminder
    }

    public static func complete(_ reminder: EKReminder) throws {
        reminder.isCompleted = true
        reminder.completionDate = Date()
        do {
            try store.save(reminder, commit: true)
        } catch {
            throw RemindersError.completeFailed(error.localizedDescription)
        }
    }

    public static func newReminder() -> EKReminder {
        let reminder = EKReminder(eventStore: store)
        reminder.calendar = store.defaultCalendarForNewReminders()
        return reminder
    }

    public static func save(_ reminder: EKReminder) throws {
        do {
            try store.save(reminder, commit: true)
        } catch where isSharedListMoveRefusal(error) {
            throw error
        } catch {
            throw RemindersError.saveFailed(error.localizedDescription)
        }
    }

    /// ReminderKit refuses to re-parent a reminder into or out of a shared list (-3002).
    public static func isSharedListMoveRefusal(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == "com.apple.reminderkit" && ns.code == -3002
    }

    /// Saves `edited` as a new reminder on `list`, then removes the original. A refused
    /// save resets `edited.calendar`, hence the explicit list. Rule out subtasks first.
    public static func moveByCopy(_ edited: EKReminder, to list: EKCalendar) throws -> EKReminder {
        let copy = EKReminder(eventStore: store)
        copy.calendar = list
        copy.title = edited.title
        copy.notes = edited.notes
        copy.url = edited.url
        copy.priority = edited.priority
        copy.timeZone = edited.timeZone
        copy.startDateComponents = edited.startDateComponents
        copy.dueDateComponents = edited.dueDateComponents
        copy.recurrenceRules = edited.recurrenceRules?.map { $0.copy() as! EKRecurrenceRule }
        copy.alarms = edited.alarms?.map { $0.copy() as! EKAlarm }
        copy.isCompleted = edited.isCompleted
        copy.completionDate = edited.completionDate
        edited.rollback()
        do {
            try store.save(copy, commit: true)
        } catch {
            throw RemindersError.saveFailed("couldn't copy it to the new list (\(error.localizedDescription)); the original is unchanged")
        }
        do {
            try store.remove(edited, commit: true)
        } catch {
            throw RemindersError.saveFailed("copied it to '\(copy.calendar.title)' as \(copy.calendarItemExternalIdentifier ?? "?"), but couldn't remove the original from '\(edited.calendar.title)' (\(error.localizedDescription)); delete it by hand")
        }
        return copy
    }

    public static func delete(_ reminder: EKReminder) throws {
        do {
            try store.remove(reminder, commit: true)
        } catch {
            throw RemindersError.saveFailed(error.localizedDescription)
        }
    }

    /// EventKit has no flag property; Reminders.app's scripting does, keyed by
    /// "x-apple-reminder://" + the external identifier.
    public static func setFlagged(_ reminder: EKReminder, _ flagged: Bool) throws {
        guard let id = reminder.calendarItemExternalIdentifier, !id.isEmpty else {
            throw RemindersError.saveFailed("reminder has no id yet, so the flag can't be set")
        }
        let source = """
        set rid to do shell script "printenv REMINDER_ID"
        tell application "Reminders" to set flagged of reminder id ("x-apple-reminder://" & rid) to \(flagged)
        """
        if let refusal = Permissions.controlError(.controlReminders) { throw RemindersError.saveFailed("couldn't set flag: \(refusal)") }
        let (_, err) = AppleScriptRunner.runLegacy(source: source, tool: "reminders", environment: ["REMINDER_ID": id])
        if let err = err { throw RemindersError.saveFailed("couldn't set flag: \(err)") }
    }

    // MARK: - Date parsing

    /// Parse ISO 8601 with optional fractional seconds. Matches the behavior
    /// the Reminders tool relied on before the integration extraction.
    public static func parseDate(_ str: String) -> Date? {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = fmt.date(from: str) { return d }
        let fmtBasic = ISO8601DateFormatter()
        return fmtBasic.date(from: str)
    }
}
