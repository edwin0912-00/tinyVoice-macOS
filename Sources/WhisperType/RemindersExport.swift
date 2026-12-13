import EventKit
import Foundation

/// F3 (31 October): the tasks a meeting produced go to Reminders when the
/// owner switches it on. Every meeting already ends with its tasks - a
/// source segment, an owner only when the voice is known, a due date only
/// when a date was actually said (`TaskExtraction`, stored by
/// `KnowledgeIngestion`) - and they live in the Library. This carries the
/// new open ones over, once each, into a "tinyVoice" list; the task id in
/// the reminder's notes is what keeps a re-ingested meeting from doubling
/// them. Off by default: Reminders asks the owner for access the first
/// time, and that is his call.
enum MeetingRemindersSettings {
    static let key = "meeting.tasksToReminders.v1"

    static func isOn(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: key) as? Bool ?? false
    }

    static func setOn(_ on: Bool, defaults: UserDefaults = .standard) {
        defaults.set(on, forKey: key)
    }
}

protocol RemindersWriting: Sendable {
    /// Asks once; false when the owner declined.
    func requestAccess() async -> Bool
    /// The task ids already in the list, read from the reminders' notes.
    func existingTaskIDs() async throws -> Set<String>
    func add(title: String, notes: String, due: Date?) async throws
}

struct RemindersExportError: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum RemindersExport {
    struct Report: Equatable {
        var exported = 0
        var skipped = 0
        var denied = false
        var failure: String?
    }

    static let noteMarker = "tinyVoice task "

    static func notes(for task: KnowledgeTask, meetingID: String) -> String {
        "\(noteMarker)\(task.id)\nmeeting \(meetingID)"
    }

    static func taskID(fromNotes notes: String?) -> String? {
        guard let notes, let range = notes.range(of: noteMarker) else { return nil }
        let id = notes[range.upperBound...].prefix { !$0.isNewline }
        return id.isEmpty ? nil : String(id)
    }

    static func export(tasks: [KnowledgeTask], meetingID: String, writer: RemindersWriting) async -> Report {
        var report = Report()
        let open = tasks.filter { $0.status == .open }
        guard !open.isEmpty else { return report }
        guard await writer.requestAccess() else {
            report.denied = true
            return report
        }
        do {
            let existing = try await writer.existingTaskIDs()
            for task in open {
                if existing.contains(task.id) {
                    report.skipped += 1
                    continue
                }
                try await writer.add(title: task.text, notes: notes(for: task, meetingID: meetingID), due: task.dueAt)
                report.exported += 1
            }
        } catch {
            report.failure = error.localizedDescription
        }
        return report
    }
}

/// The real list in Reminders, named "tinyVoice", created on first use.
final class EventKitRemindersWriter: RemindersWriting, @unchecked Sendable {
    static let listName = "tinyVoice"
    private let store = EKEventStore()

    func requestAccess() async -> Bool {
        (try? await store.requestFullAccessToReminders()) ?? false
    }

    private func list() throws -> EKCalendar {
        if let found = store.calendars(for: .reminder).first(where: { $0.title == Self.listName }) {
            return found
        }
        let calendar = EKCalendar(for: .reminder, eventStore: store)
        calendar.title = Self.listName
        guard let source = store.defaultCalendarForNewReminders()?.source
                ?? store.sources.first(where: { $0.sourceType == .local }) else {
            throw RemindersExportError(message: "Reminders has no list to write into")
        }
        calendar.source = source
        try store.saveCalendar(calendar, commit: true)
        return calendar
    }

    func existingTaskIDs() async throws -> Set<String> {
        let calendar = try list()
        let predicate = store.predicateForReminders(in: [calendar])
        let reminders: [EKReminder] = await withCheckedContinuation { continuation in
            store.fetchReminders(matching: predicate) { continuation.resume(returning: $0 ?? []) }
        }
        return Set(reminders.compactMap { RemindersExport.taskID(fromNotes: $0.notes) })
    }

    func add(title: String, notes: String, due: Date?) async throws {
        let reminder = EKReminder(eventStore: store)
        reminder.title = title
        reminder.notes = notes
        reminder.calendar = try list()
        if let due {
            reminder.dueDateComponents = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: due)
        }
        try store.save(reminder, commit: true)
    }
}
