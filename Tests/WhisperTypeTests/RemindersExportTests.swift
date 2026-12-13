import XCTest
@testable import AEDWhisper

/// F3 (31 October): a meeting's new open tasks go to a "tinyVoice" list in
/// Reminders once each, only when the owner switched it on.
final class RemindersExportTests: XCTestCase {
    private actor FakeWriter: RemindersWriting {
        var granted: Bool
        var existing: Set<String>
        var added: [(title: String, notes: String, due: Date?)] = []
        var failOnAdd = false

        init(granted: Bool = true, existing: Set<String> = []) {
            self.granted = granted
            self.existing = existing
        }

        func requestAccess() async -> Bool { granted }
        func existingTaskIDs() async throws -> Set<String> { existing }
        func add(title: String, notes: String, due: Date?) async throws {
            if failOnAdd { throw RemindersExportError(message: "disk full") }
            added.append((title, notes, due))
        }
        func setFailOnAdd(_ fail: Bool) { failOnAdd = fail }
        func titles() -> [String] { added.map(\.title) }
        func notes() -> [String] { added.map(\.notes) }
    }

    private func task(_ id: String, _ text: String, status: KnowledgeTaskStatus = .open, due: Date? = nil) -> KnowledgeTask {
        KnowledgeTask(id: id, text: text, status: status, dueAt: due)
    }

    func testTheSettingIsOffByDefault() {
        let defaults = UserDefaults(suiteName: "RemindersExportTests-\(UUID().uuidString)")!
        XCTAssertFalse(MeetingRemindersSettings.isOn(defaults: defaults))
        MeetingRemindersSettings.setOn(true, defaults: defaults)
        XCTAssertTrue(MeetingRemindersSettings.isOn(defaults: defaults))
    }

    func testNewOpenTasksAreAddedOnceWithTheirIDInTheNotes() async {
        let due = ISO8601DateFormatter().date(from: "2026-11-06T09:00:00Z")
        let writer = FakeWriter(existing: ["t1"])
        let report = await RemindersExport.export(
            tasks: [task("t1", "надіслати кошторис"), task("t2", "шрифти до середи", due: due), task("t3", "зроблено", status: .done)],
            meetingID: "meeting-2026-10-31-010203", writer: writer
        )
        XCTAssertEqual(report, RemindersExport.Report(exported: 1, skipped: 1, denied: false, failure: nil))
        let titles = await writer.titles()
        XCTAssertEqual(titles, ["шрифти до середи"])
        let notes = await writer.notes()
        XCTAssertEqual(notes, ["tinyVoice task t2\nmeeting meeting-2026-10-31-010203"])
        XCTAssertEqual(RemindersExport.taskID(fromNotes: notes[0]), "t2")
        XCTAssertNil(RemindersExport.taskID(fromNotes: "a reminder the owner wrote"))
        XCTAssertNil(RemindersExport.taskID(fromNotes: nil))
    }

    func testDeclinedAccessExportsNothing() async {
        let writer = FakeWriter(granted: false)
        let report = await RemindersExport.export(tasks: [task("t1", "x")], meetingID: "m", writer: writer)
        XCTAssertTrue(report.denied)
        XCTAssertEqual(report.exported, 0)
        let titles = await writer.titles()
        XCTAssertEqual(titles, [])
    }

    func testNothingOpenAsksForNothing() async {
        let writer = FakeWriter(granted: false)
        let report = await RemindersExport.export(tasks: [task("t1", "x", status: .dropped)], meetingID: "m", writer: writer)
        XCTAssertEqual(report, RemindersExport.Report())
    }

    func testAFailureIsReportedNotSwallowed() async {
        let writer = FakeWriter()
        await writer.setFailOnAdd(true)
        let report = await RemindersExport.export(tasks: [task("t1", "x")], meetingID: "m", writer: writer)
        XCTAssertEqual(report.failure, "disk full")
        XCTAssertEqual(report.exported, 0)
    }
}
