import XCTest
import AppKit
@testable import AEDWhisper

/// D-5 taught `KnowledgeIngestion` to tell a failing model apart from a
/// quiet meeting, but nothing durable came of it: `Report` and
/// `DebugLogger` both die with the process, so the Library's Knowledge
/// section could not read any of it back, and "the model never answered"
/// looked exactly like "this meeting had no decisions in it" - measured 4
/// September against the real database, 26 meetings and 605 segments had
/// produced 5 claims and 9 tasks between them with no way to tell a broken
/// pipeline from 26 quiet meetings.
///
/// These tests pin the two things that closed that gap:
/// `MeetingOutcomeStore` (a sibling table in the same `knowledge.sqlite`
/// file) makes the outcome durable, and
/// `LibraryWindowController.knowledgeRecentOutcomeLines()` reads it back as
/// one plain sentence per recent meeting - never a raw error, never "JSON
/// parse error".
final class KnowledgeOutcomeVisibilityTests: XCTestCase {

    // MARK: - Fixtures (mirrors KnowledgeIngestionExtractionOutcomeTests)

    private enum FakeModelError: Error, LocalizedError {
        case boom
        var errorDescription: String? { "boom from the fake model" }
    }

    private final class FailingModel: ClaimProposing, TaskProposing {
        func ask(_ prompt: String, timeout: TimeInterval) async throws -> String {
            throw FakeModelError.boom
        }
    }

    private final class EmptyAnswerModel: ClaimProposing, TaskProposing {
        func ask(_ prompt: String, timeout: TimeInterval) async throws -> String { "[]" }
    }

    private final class UnparsableAnswerModel: ClaimProposing, TaskProposing {
        func ask(_ prompt: String, timeout: TimeInterval) async throws -> String {
            "Sure - here are my thoughts on the meeting, no structured list though."
        }
    }

    /// Answers differently for the claims prompt and the tasks prompt, so a
    /// test can pin distinct, non-symmetric counts (2 claims, 1 task)
    /// rather than a count that would still look right if claims and tasks
    /// were swapped. `ClaimExtraction.prompt`/`TaskExtraction.prompt` open
    /// with "propose factual claims" and "propose action items"
    /// respectively - the two words this checks for.
    private final class CountingModel: ClaimProposing, TaskProposing {
        let claimsJSON: String
        let tasksJSON: String
        init(claimsJSON: String, tasksJSON: String) {
            self.claimsJSON = claimsJSON
            self.tasksJSON = tasksJSON
        }
        func ask(_ prompt: String, timeout: TimeInterval) async throws -> String {
            prompt.contains("factual claims") ? claimsJSON : tasksJSON
        }
    }

    @MainActor
    private final class FakeSection: LibrarySection {
        let view = NSView()
        func libraryContentView() -> NSView { view }
    }

    private func scratchRoot() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("outcome-visibility-\(UUID().uuidString)", isDirectory: true)
    }

    private func segment(_ meetingID: String, _ ordinal: Int, _ text: String) -> MeetingSegment {
        MeetingSegment(
            segmentID: MeetingSegment.id(meetingID: meetingID, lane: .mic, ordinal: ordinal),
            meetingID: meetingID, speakerID: "You", profileID: nil,
            startMs: ordinal * 1_000, endMs: ordinal * 1_000 + 800,
            text: text, textEdited: nil, language: "en",
            sttConfidence: nil, diarizationConfidence: nil,
            isPartial: false, lane: .mic, chunkIndex: 0
        )
    }

    // MARK: - 1. A failing model persists as .failed, model named

    @MainActor
    func testAFailingModelPersistsTheFailedOutcomeWithTheModelNamed() async throws {
        let root = scratchRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetings = MeetingStore(rootDirectory: root.appendingPathComponent("meetings"))
        let session = try meetings.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))
        try meetings.writeSegments([segment(session.id, 0, "we ship on friday")], for: session.id)
        let dbURL = root.appendingPathComponent("knowledge.sqlite")

        _ = await KnowledgeIngestion(meetings: meetings, databaseURL: dbURL)
            .ingest(meetingID: session.id, model: FailingModel())

        // A fresh connection, as a later launch of the app (or the Library
        // window) would open - proving this survives past the process that
        // ran the ingest, not just within the same `Report`.
        let outcomes = try MeetingOutcomeStore(databaseURL: dbURL)
        let record = try XCTUnwrap(outcomes.outcome(meetingID: session.id))
        XCTAssertEqual(record.state, .failed)
        XCTAssertTrue((record.model ?? "").contains("FailingModel"), "expected the model's name, got \(record.model ?? "nil")")
        XCTAssertTrue(record.plainLanguageLine.contains("did not answer"))
        XCTAssertTrue(record.plainLanguageLine.contains("kept"))
        XCTAssertTrue(record.plainLanguageLine.contains("retried"))
    }

    // MARK: - 2. A model that finds nothing persists as .ok / 0, 0 - distinct from failure

    @MainActor
    func testAnEmptyAnswerPersistsAsOkWithZeroCountsNotAsFailed() async throws {
        let root = scratchRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetings = MeetingStore(rootDirectory: root.appendingPathComponent("meetings"))
        let session = try meetings.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))
        try meetings.writeSegments([segment(session.id, 0, "we ship on friday")], for: session.id)
        let dbURL = root.appendingPathComponent("knowledge.sqlite")

        _ = await KnowledgeIngestion(meetings: meetings, databaseURL: dbURL)
            .ingest(meetingID: session.id, model: EmptyAnswerModel())

        let outcomes = try MeetingOutcomeStore(databaseURL: dbURL)
        let record = try XCTUnwrap(outcomes.outcome(meetingID: session.id))
        XCTAssertEqual(record.state, .ok)
        XCTAssertEqual(record.claimsProposed, 0)
        XCTAssertEqual(record.tasksProposed, 0)
        XCTAssertEqual(record.plainLanguageLine, "No claims or tasks found.")
    }

    // MARK: - 3. An unparsable answer persists as .couldNotBeUsed - distinct from both

    @MainActor
    func testAnUnparsableAnswerPersistsAsCouldNotBeUsedNotOkNotFailed() async throws {
        let root = scratchRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetings = MeetingStore(rootDirectory: root.appendingPathComponent("meetings"))
        let session = try meetings.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))
        try meetings.writeSegments([segment(session.id, 0, "we ship on friday")], for: session.id)
        let dbURL = root.appendingPathComponent("knowledge.sqlite")

        _ = await KnowledgeIngestion(meetings: meetings, databaseURL: dbURL)
            .ingest(meetingID: session.id, model: UnparsableAnswerModel())

        let outcomes = try MeetingOutcomeStore(databaseURL: dbURL)
        let record = try XCTUnwrap(outcomes.outcome(meetingID: session.id))
        XCTAssertEqual(record.state, .couldNotBeUsed)
        XCTAssertNotEqual(record.state, .ok)
        XCTAssertNotEqual(record.state, .failed)
        XCTAssertTrue(record.plainLanguageLine.contains("could not be used"))
        XCTAssertTrue(record.plainLanguageLine.contains("kept"))
        XCTAssertTrue(record.plainLanguageLine.contains("retried"))
        XCTAssertFalse(record.plainLanguageLine.lowercased().contains("json"), "never surface parser jargon to a person")
        XCTAssertFalse(record.plainLanguageLine.lowercased().contains("parse"), "never surface parser jargon to a person")
    }

    // MARK: - 4. A real pass persists the actual counts

    @MainActor
    func testASuccessfulPassPersistsTheActualClaimAndTaskCounts() async throws {
        let root = scratchRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetings = MeetingStore(rootDirectory: root.appendingPathComponent("meetings"))
        let session = try meetings.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))
        let seg = segment(session.id, 0, "we ship on friday and send the report monday")
        try meetings.writeSegments([seg], for: session.id)
        let dbURL = root.appendingPathComponent("knowledge.sqlite")

        let model = CountingModel(
            claimsJSON: #"[{"text": "The team ships on Friday.", "segment_ids": ["\#(seg.segmentID)"]}, {"text": "The budget is approved.", "segment_ids": ["\#(seg.segmentID)"]}]"#,
            tasksJSON: #"[{"text": "Send the report Monday.", "segment_ids": ["\#(seg.segmentID)"]}]"#
        )
        _ = await KnowledgeIngestion(meetings: meetings, databaseURL: dbURL)
            .ingest(meetingID: session.id, model: model)

        let outcomes = try MeetingOutcomeStore(databaseURL: dbURL)
        let record = try XCTUnwrap(outcomes.outcome(meetingID: session.id))
        XCTAssertEqual(record.state, .ok)
        XCTAssertEqual(record.claimsProposed, 2)
        XCTAssertEqual(record.tasksProposed, 1)
        XCTAssertEqual(record.plainLanguageLine, "Found 2 claims and 1 task.")
    }

    // MARK: - 5. The four sentences are pairwise distinct

    @MainActor
    func testTheFourOutcomeSentencesAreAllDistinct() {
        let failed = KnowledgeIngestion.MeetingOutcomeRecord(
            state: .failed, model: "gemma3:12b", detail: "connection refused", claimsProposed: 0, tasksProposed: 0
        )
        let unusable = KnowledgeIngestion.MeetingOutcomeRecord(
            state: .couldNotBeUsed, model: "gemma3:12b", detail: nil, claimsProposed: 0, tasksProposed: 0
        )
        let empty = KnowledgeIngestion.MeetingOutcomeRecord(
            state: .ok, model: nil, detail: nil, claimsProposed: 0, tasksProposed: 0
        )
        let success = KnowledgeIngestion.MeetingOutcomeRecord(
            state: .ok, model: nil, detail: nil, claimsProposed: 2, tasksProposed: 1
        )
        let lines = [
            failed.plainLanguageLine,
            unusable.plainLanguageLine,
            empty.plainLanguageLine,
            success.plainLanguageLine,
            KnowledgeIngestion.MeetingOutcomeRecord.unknownLine
        ]
        XCTAssertEqual(Set(lines).count, lines.count, "every outcome must read as its own sentence: \(lines)")
        XCTAssertFalse(failed.plainLanguageLine.contains("connection refused"), "never a raw error dump")
    }

    // MARK: - 6. Migration: an old database with no outcome row reads as unknown

    /// Mirrors the real database this work was measured against: meetings
    /// recorded and imported before `MeetingOutcomeStore`'s table existed.
    /// Opening it must not fail and must not invent a value - absent means
    /// unknown, not "found nothing".
    func testAMeetingWithNoOutcomeRowReadsAsUnknownNotFoundNothing() throws {
        let root = scratchRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetings = MeetingStore(rootDirectory: root.appendingPathComponent("meetings"))
        let session = try meetings.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))
        try meetings.writeSegments([segment(session.id, 0, "an old meeting")], for: session.id)

        let dbURL = root.appendingPathComponent("knowledge.sqlite")
        let store = try KnowledgeStore(databaseURL: dbURL)
        // The meeting lands in `meeting`/`segment` exactly as it would have
        // on 3 September, before this table existed; nothing here ever
        // calls `MeetingOutcomeStore.record` for it.
        _ = try store.importMeetings(from: meetings)

        let outcomes = try MeetingOutcomeStore(databaseURL: dbURL)
        XCTAssertNil(
            try outcomes.outcome(meetingID: session.id),
            "a meeting with no recorded outcome must read as unknown (nil), not throw and not default to a value"
        )
    }

    // MARK: - 7. The Library section renders a distinct line per recent meeting

    @MainActor
    func testLibraryKnowledgeSectionShowsADistinctLineForEachRecentMeeting() async throws {
        let root = scratchRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetings = MeetingStore(rootDirectory: root.appendingPathComponent("meetings"))

        func makeMeeting(_ label: String, secondsOffset: TimeInterval) throws -> (id: String, segmentID: String) {
            let session = try meetings.startSession(now: Date(timeIntervalSince1970: 1_700_000_000 + secondsOffset))
            let seg = segment(session.id, 0, "we discussed \(label)")
            try meetings.writeSegments([seg], for: session.id)
            return (session.id, seg.segmentID)
        }

        let failed = try makeMeeting("a failure", secondsOffset: 0)
        let empty = try makeMeeting("nothing at all", secondsOffset: 100)
        let unusable = try makeMeeting("garbled output", secondsOffset: 200)
        let good = try makeMeeting("real progress", secondsOffset: 300)
        // Never passed to `ingest` with a model below - its `meeting` row
        // still lands via the other calls' `importMeetings`, but no
        // extraction ever runs for it, so it keeps no outcome row. This is
        // the "26 meetings recorded before this existed" case.
        let untouched = try makeMeeting("old data", secondsOffset: 400)

        let dbURL = root.appendingPathComponent("knowledge.sqlite")
        let ingestion = KnowledgeIngestion(meetings: meetings, databaseURL: dbURL)
        _ = await ingestion.ingest(meetingID: failed.id, model: FailingModel())
        _ = await ingestion.ingest(meetingID: empty.id, model: EmptyAnswerModel())
        _ = await ingestion.ingest(meetingID: unusable.id, model: UnparsableAnswerModel())
        _ = await ingestion.ingest(
            meetingID: good.id,
            model: CountingModel(
                claimsJSON: #"[{"text": "Claim one", "segment_ids": ["\#(good.segmentID)"]}, {"text": "Claim two", "segment_ids": ["\#(good.segmentID)"]}]"#,
                tasksJSON: #"[{"text": "Task one", "segment_ids": ["\#(good.segmentID)"]}]"#
            )
        )
        _ = untouched

        let defaults = UserDefaults(suiteName: "AEDWhisper.KnowledgeOutcomeVisibilityTests.\(UUID().uuidString)")!
        let controller = LibraryWindowController(
            sections: [
                .meetings: FakeSection(),
                .knowledge: FakeSection(),
                .memory: FakeSection(),
                .voices: FakeSection()
            ],
            defaults: defaults,
            knowledgeDatabaseURL: dbURL
        )
        controller.select(.knowledge)

        let lines = controller.knowledgeRecentOutcomeLines()
        XCTAssertEqual(lines.count, 5, "all five meetings must be represented")
        XCTAssertEqual(Set(lines).count, 5, "each meeting's outcome must read as its own distinct sentence: \(lines)")
        XCTAssertTrue(lines.contains { $0.contains("did not answer") }, "missing the failed line: \(lines)")
        XCTAssertTrue(lines.contains { $0.contains("No claims or tasks found") }, "missing the empty line: \(lines)")
        XCTAssertTrue(lines.contains { $0.contains("could not be used") }, "missing the could-not-be-used line: \(lines)")
        XCTAssertTrue(lines.contains { $0.contains("Found 2 claims and 1 task") }, "missing the success line: \(lines)")
        XCTAssertTrue(lines.contains { $0.contains("Not yet processed") }, "missing the unknown line for the untouched meeting: \(lines)")
    }
}
