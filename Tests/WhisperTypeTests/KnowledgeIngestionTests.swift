import XCTest
@testable import AEDWhisper

/// The seam that did not exist. Seven tasks built the knowledge layer and the
/// only thing that opened a store was the browser that reads one, so the window
/// would have said "you're up to date" forever and been telling the truth about
/// an empty database.
final class KnowledgeIngestionTests: XCTestCase {

    private final class FakeModel: ClaimProposing, TaskProposing {
        var answer = "[]"
        private(set) var prompts: [String] = []
        func ask(_ prompt: String, timeout: TimeInterval) async throws -> String {
            prompts.append(prompt)
            return answer
        }
    }

    private func makeMeetingStore() -> (MeetingStore, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ingest-\(UUID().uuidString)", isDirectory: true)
        return (MeetingStore(rootDirectory: root), root)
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

    @MainActor
    func testAFinishedMeetingReachesTheKnowledgeBase() async throws {
        let (meetings, root) = makeMeetingStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try meetings.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))
        try meetings.writeSegments([segment(session.id, 0, "we ship on friday")], for: session.id)

        let dbURL = root.deletingLastPathComponent()
            .appendingPathComponent("knowledge-\(UUID().uuidString).sqlite")
        let ingestion = KnowledgeIngestion(meetings: meetings, databaseURL: dbURL)
        let report = await ingestion.ingest(meetingID: session.id, model: nil)

        XCTAssertNil(report.failure)
        XCTAssertEqual(report.meetingsImported, 1)
        XCTAssertEqual(report.segmentsImported, 1)

        // And it is genuinely readable afterwards, not merely reported.
        let store = try KnowledgeStore(databaseURL: dbURL)
        XCTAssertEqual(try store.segments(meetingID: session.id).count, 1)
    }

    /// Everything the model offers arrives as a proposal. There is no path from
    /// this seam to confirmed, and that is the point of the whole layer.
    @MainActor
    func testWhatTheModelOffersArrivesOnlyAsProposed() async throws {
        let (meetings, root) = makeMeetingStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try meetings.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))
        let seg = segment(session.id, 0, "we ship on friday")
        try meetings.writeSegments([seg], for: session.id)

        let model = FakeModel()
        model.answer = """
        [{"text": "The team ships on Friday.", "segment_ids": ["\(seg.segmentID)"]}]
        """
        let dbURL = root.deletingLastPathComponent()
            .appendingPathComponent("knowledge-\(UUID().uuidString).sqlite")
        let report = await KnowledgeIngestion(meetings: meetings, databaseURL: dbURL)
            .ingest(meetingID: session.id, model: model)

        XCTAssertGreaterThan(report.claimsProposed, 0, "a cited proposal must land")
        let store = try KnowledgeStore(databaseURL: dbURL)
        let claims = try store.allClaims()
        XCTAssertFalse(claims.isEmpty)
        for claim in claims {
            XCTAssertEqual(claim.status, .proposed, "nothing may arrive already believed")
        }
    }

    /// Running it twice must not double a meeting's inbox.
    @MainActor
    func testRunningTwiceDoesNotDoubleTheInbox() async throws {
        let (meetings, root) = makeMeetingStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try meetings.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))
        let seg = segment(session.id, 0, "we ship on friday")
        try meetings.writeSegments([seg], for: session.id)

        let model = FakeModel()
        model.answer = """
        [{"text": "The team ships on Friday.", "segment_ids": ["\(seg.segmentID)"]}]
        """
        let dbURL = root.deletingLastPathComponent()
            .appendingPathComponent("knowledge-\(UUID().uuidString).sqlite")
        let ingestion = KnowledgeIngestion(meetings: meetings, databaseURL: dbURL)
        _ = await ingestion.ingest(meetingID: session.id, model: model)
        _ = await ingestion.ingest(meetingID: session.id, model: model)

        let store = try KnowledgeStore(databaseURL: dbURL)
        XCTAssertEqual(try store.allClaims().count, 1, "the second pass duplicated the claim")
    }

    /// The window and the seam must name the same file, or the window is empty
    /// and nothing anywhere says why.
    func testTheWindowAndTheSeamUseTheSameDatabase() {
        XCTAssertEqual(
            KnowledgeIngestion.defaultDatabaseURL().path,
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("AED Whisper/knowledge.sqlite").path
        )
    }
}
