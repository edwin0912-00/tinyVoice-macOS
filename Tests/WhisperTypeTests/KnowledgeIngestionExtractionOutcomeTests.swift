import XCTest
@testable import AEDWhisper

/// Before this, both extraction calls in `KnowledgeIngestion.ingest` were
/// wrapped in `try?`: a model that threw and a model that answered "propose
/// nothing" produced the exact same `claimsProposed == 0` / `tasksProposed == 0`
/// with no way to tell them apart. These tests pin the fix -
/// `Report.claimExtractionOutcome` / `taskExtractionOutcome` name which one
/// happened, and the meeting import itself must survive either way.
final class KnowledgeIngestionExtractionOutcomeTests: XCTestCase {

    private enum FakeModelError: Error, LocalizedError {
        case boom
        var errorDescription: String? { "boom from the fake model" }
    }

    /// Throws on every call - stands in for Ollama being unreachable, or any
    /// other failure that stops the model from answering at all.
    private final class FailingModel: ClaimProposing, TaskProposing {
        func ask(_ prompt: String, timeout: TimeInterval) async throws -> String {
            throw FakeModelError.boom
        }
    }

    /// Answers, but with an empty list - stands in for a model that read the
    /// transcript and genuinely found nothing worth proposing.
    private final class EmptyAnswerModel: ClaimProposing, TaskProposing {
        func ask(_ prompt: String, timeout: TimeInterval) async throws -> String { "[]" }
    }

    /// Answers - `ask` does not throw - with text that is not JSON at all.
    /// `ClaimExtraction`/`TaskExtraction` treat this exactly like
    /// `EmptyAnswerModel`'s `"[]"` internally (both parse to `[]`), which
    /// used to make them indistinguishable from `KnowledgeIngestion`'s point
    /// of view too. `.couldNotBeUsed` is what tells them apart now.
    private final class UnparsableAnswerModel: ClaimProposing, TaskProposing {
        func ask(_ prompt: String, timeout: TimeInterval) async throws -> String {
            "Sure - here are my thoughts on the meeting, no structured list though."
        }
    }

    private func makeMeetingStore() -> (MeetingStore, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ingest-outcome-\(UUID().uuidString)", isDirectory: true)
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

    /// A model that throws must record *why* it produced nothing - the model
    /// name and the error text - and must not lose the meeting that was
    /// already imported before extraction ran.
    @MainActor
    func testAFailingModelRecordsTheReasonAndDoesNotLoseTheMeeting() async throws {
        let (meetings, root) = makeMeetingStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try meetings.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))
        try meetings.writeSegments([segment(session.id, 0, "we ship on friday")], for: session.id)

        let dbURL = root.deletingLastPathComponent()
            .appendingPathComponent("knowledge-\(UUID().uuidString).sqlite")
        let report = await KnowledgeIngestion(meetings: meetings, databaseURL: dbURL)
            .ingest(meetingID: session.id, model: FailingModel())

        XCTAssertEqual(report.claimsProposed, 0)
        XCTAssertEqual(report.tasksProposed, 0)
        guard case .failed(let claimModel, let claimError) = report.claimExtractionOutcome else {
            return XCTFail("expected claim extraction to record .failed, got \(String(describing: report.claimExtractionOutcome))")
        }
        XCTAssertTrue(claimModel.contains("FailingModel"), "expected the model's own type name, got \(claimModel)")
        XCTAssertTrue(claimError.contains("boom"), "expected the model's error text, got \(claimError)")

        guard case .failed(let taskModel, let taskError) = report.taskExtractionOutcome else {
            return XCTFail("expected task extraction to record .failed, got \(String(describing: report.taskExtractionOutcome))")
        }
        XCTAssertTrue(taskModel.contains("FailingModel"))
        XCTAssertTrue(taskError.contains("boom"))

        // The meeting import itself is not affected by the model blowing up
        // afterwards - a failed extraction must not lose the meeting.
        XCTAssertEqual(report.meetingsImported, 1)
        XCTAssertEqual(report.segmentsImported, 1)
        let store = try KnowledgeStore(databaseURL: dbURL)
        XCTAssertEqual(try store.segments(meetingID: session.id).count, 1)
    }

    /// A model that answers with nothing to propose is a different, calmer
    /// outcome than a model that failed, and must be recorded as such.
    @MainActor
    func testAModelThatFindsNothingRecordsFoundNothingNotFailure() async throws {
        let (meetings, root) = makeMeetingStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try meetings.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))
        try meetings.writeSegments([segment(session.id, 0, "we ship on friday")], for: session.id)

        let dbURL = root.deletingLastPathComponent()
            .appendingPathComponent("knowledge-\(UUID().uuidString).sqlite")
        let report = await KnowledgeIngestion(meetings: meetings, databaseURL: dbURL)
            .ingest(meetingID: session.id, model: EmptyAnswerModel())

        XCTAssertEqual(report.claimsProposed, 0)
        XCTAssertEqual(report.tasksProposed, 0)
        XCTAssertEqual(report.claimExtractionOutcome, .foundNothing)
        XCTAssertEqual(report.taskExtractionOutcome, .foundNothing)
        XCTAssertNil(report.failure, "found-nothing is not a failure of the ingestion pass")
    }

    /// The production proposer is `TextCorrector`, but that type name does
    /// not identify which configured Ollama model failed. Extraction always
    /// uses its full tier, so the outcome must name that exact model.
    @MainActor
    func testTextCorrectorFailureNamesTheConfiguredFullModel() async throws {
        let suiteName = "KnowledgeIngestionExtractionOutcomeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let modelKey = TextCorrector.ModelTier.full.defaultsKey
        let endpointKey = "autocorrect.endpoint"
        let oldModel = defaults.object(forKey: modelKey)
        let oldEndpoint = defaults.object(forKey: endpointKey)
        defer {
            if let oldModel { defaults.set(oldModel, forKey: modelKey) }
            else { defaults.removeObject(forKey: modelKey) }
            if let oldEndpoint { defaults.set(oldEndpoint, forKey: endpointKey) }
            else { defaults.removeObject(forKey: endpointKey) }
        }
        defaults.set("d5-full-model", forKey: modelKey)
        defaults.set("http://127.0.0.1:1", forKey: endpointKey)

        let (meetings, root) = makeMeetingStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try meetings.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))
        try meetings.writeSegments([segment(session.id, 0, "we ship on friday")], for: session.id)
        let dbURL = root.deletingLastPathComponent()
            .appendingPathComponent("knowledge-\(UUID().uuidString).sqlite")

        let report = await KnowledgeIngestion(meetings: meetings, databaseURL: dbURL)
            .ingest(meetingID: session.id, model: TextCorrector(defaults: defaults, transport: UnavailableModelTransport()))

        guard case .failed(let model, _) = report.claimExtractionOutcome else {
            return XCTFail("expected the unavailable local model to be recorded as failed")
        }
        XCTAssertEqual(model, "d5-full-model")
    }

    /// A model that answers with text this file cannot read at all is a
    /// third, distinct outcome from both a throwing model and a model that
    /// genuinely found nothing - before `.couldNotBeUsed` existed, this case
    /// and `testAModelThatFindsNothingRecordsFoundNothingNotFailure` above
    /// produced the exact same `.foundNothing`, because `ClaimExtraction`/
    /// `TaskExtraction` already parse an unparsable answer to `[]` -
    /// identical to a real empty array - before `KnowledgeIngestion` ever
    /// sees it.
    @MainActor
    func testAnUnparsableAnswerRecordsCouldNotBeUsedNotFoundNothingNotFailed() async throws {
        let (meetings, root) = makeMeetingStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try meetings.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))
        try meetings.writeSegments([segment(session.id, 0, "we ship on friday")], for: session.id)

        let dbURL = root.deletingLastPathComponent()
            .appendingPathComponent("knowledge-\(UUID().uuidString).sqlite")
        let report = await KnowledgeIngestion(meetings: meetings, databaseURL: dbURL)
            .ingest(meetingID: session.id, model: UnparsableAnswerModel())

        XCTAssertEqual(report.claimsProposed, 0)
        XCTAssertEqual(report.tasksProposed, 0)
        guard case .couldNotBeUsed(let claimModel) = report.claimExtractionOutcome else {
            return XCTFail("expected claim extraction to record .couldNotBeUsed, got \(String(describing: report.claimExtractionOutcome))")
        }
        XCTAssertTrue(claimModel.contains("UnparsableAnswerModel"))
        guard case .couldNotBeUsed(let taskModel) = report.taskExtractionOutcome else {
            return XCTFail("expected task extraction to record .couldNotBeUsed, got \(String(describing: report.taskExtractionOutcome))")
        }
        XCTAssertTrue(taskModel.contains("UnparsableAnswerModel"))

        // Distinct from both other outcomes, not just differently spelled.
        XCTAssertNotEqual(report.claimExtractionOutcome, .foundNothing)
        XCTAssertNotEqual(report.taskExtractionOutcome, .foundNothing)
        XCTAssertNil(report.failure, "an unusable answer is not a failure of the ingestion pass")
    }
}

private struct UnavailableModelTransport: TextCorrectorTransport {
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        throw URLError(.cannotConnectToHost)
    }
}
