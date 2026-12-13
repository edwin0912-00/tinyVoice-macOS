import XCTest
@testable import AEDWhisper

/// A model that never talks to Ollama or any network - it hands back
/// pre-scripted answers in order, one per call, and remembers the prompts it
/// was asked so a test can assert what `ClaimExtraction` sent it.
private final class FakeClaimModel: ClaimProposing {
    private var responses: [String]
    private(set) var promptsSeen: [String] = []

    init(responses: [String]) {
        self.responses = responses
    }

    func ask(_ prompt: String, timeout: TimeInterval) async throws -> String {
        promptsSeen.append(prompt)
        guard !responses.isEmpty else { return "[]" }
        return responses.removeFirst()
    }
}

final class ClaimExtractionTests: XCTestCase {

    // MARK: - Fixtures

    private func segment(
        id: String,
        meetingID: String = "meeting-1",
        speakerID: String = "Speaker 1",
        startMs: Int,
        text: String
    ) -> MeetingSegment {
        MeetingSegment(
            segmentID: id,
            meetingID: meetingID,
            speakerID: speakerID,
            profileID: nil,
            startMs: startMs,
            endMs: startMs + 1_000,
            text: text,
            textEdited: nil,
            language: "uk",
            sttConfidence: nil,
            diarizationConfidence: nil,
            isPartial: false,
            lane: .mic,
            chunkIndex: 0
        )
    }

    // MARK: - Proposals arrive as .proposed, never anything else

    func testExtractedClaimsArriveAsProposedNeverAnythingElse() async throws {
        let segments = [segment(id: "seg-1", startMs: 0, text: "Реліз призначено на вересень")]
        let model = FakeClaimModel(responses: [
            #"[{"text": "Реліз призначено на вересень", "segment_ids": ["seg-1"]}]"#
        ])
        let extraction = ClaimExtraction(model: model)

        let claims = try await extraction.extractClaims(meetingID: "meeting-1", segments: segments)

        XCTAssertEqual(claims.count, 1)
        XCTAssertEqual(claims.first?.status, .proposed)
        // There is no argument that could have produced anything else -
        // `Claim.init` always starts `.proposed`, and nothing in
        // `ClaimExtraction` ever calls `confirm()`.
    }

    // MARK: - A proposal with no citable segment ids is discarded

    func testProposalWithNoCitableSegmentIDsIsDiscarded() async throws {
        let segments = [segment(id: "seg-1", startMs: 0, text: "Ми зустрічаємось у вівторок")]
        let model = FakeClaimModel(responses: [
            """
            [
                {"text": "A claim with a hallucinated segment id", "segment_ids": ["seg-does-not-exist"]},
                {"text": "A claim with no segment ids at all", "segment_ids": []},
                {"text": "Ми зустрічаємось у вівторок", "segment_ids": ["seg-1"]}
            ]
            """
        ])
        let extraction = ClaimExtraction(model: model)

        let claims = try await extraction.extractClaims(meetingID: "meeting-1", segments: segments)

        XCTAssertEqual(claims.count, 1, "only the proposal citing a real segment id should survive, got \(claims)")
        XCTAssertEqual(claims.first?.text, "Ми зустрічаємось у вівторок")
        XCTAssertEqual(claims.first?.segmentIDs, ["seg-1"])
    }

    // MARK: - Confidence

    func testConfidenceAbsentFromTheModelStaysNilNeverADefault() async throws {
        let segments = [
            segment(id: "seg-1", startMs: 0, text: "Бюджет узгоджено"),
            segment(id: "seg-2", startMs: 1_000, text: "Можливо, дедлайн зміниться")
        ]
        let model = FakeClaimModel(responses: [
            """
            [
                {"text": "Бюджет узгоджено", "segment_ids": ["seg-1"]},
                {"text": "Можливо, дедлайн зміниться", "segment_ids": ["seg-2"], "confidence": 0.4}
            ]
            """
        ])
        let extraction = ClaimExtraction(model: model)

        let claims = try await extraction.extractClaims(meetingID: "meeting-1", segments: segments)
        XCTAssertEqual(claims.count, 2)

        let withoutConfidence = claims.first { $0.text == "Бюджет узгоджено" }
        let withConfidence = claims.first { $0.text == "Можливо, дедлайн зміниться" }
        XCTAssertNil(withoutConfidence?.confidence, "no confidence field from the model must stay nil, never a default")
        XCTAssertEqual(withConfidence?.confidence, 0.4)
    }

    // MARK: - Deduplication across extraction passes

    func testRerunningExtractionOnTheSameMeetingDoesNotDuplicate() async throws {
        let segments = [segment(id: "seg-1", startMs: 0, text: "Ми переносимо запуск на жовтень")]
        let firstResponse = #"[{"text": "Ми переносимо запуск на жовтень", "segment_ids": ["seg-1"]}]"#

        let firstModel = FakeClaimModel(responses: [firstResponse])
        let firstExtraction = ClaimExtraction(model: firstModel)
        let firstPass = try await firstExtraction.extractClaims(meetingID: "meeting-1", segments: segments)
        XCTAssertEqual(firstPass.count, 1)

        // Re-running extraction over the same segments, with the model
        // proposing the identical claim again, must not produce a second
        // claim once the caller (normally `KnowledgeStore.allClaims()`,
        // filtered to this meeting) is told what already exists.
        let secondModel = FakeClaimModel(responses: [firstResponse])
        let secondExtraction = ClaimExtraction(model: secondModel)
        let secondPass = try await secondExtraction.extractClaims(meetingID: "meeting-1", segments: segments, existingClaims: firstPass)
        XCTAssertEqual(secondPass.count, 0, "re-running extraction must not double the claims, got \(secondPass)")
    }

    func testTwoIdenticalProposalsInOnePassAreAlsoDeduplicated() async throws {
        let segments = [
            segment(id: "seg-1", startMs: 0, text: "Ми переносимо запуск на жовтень"),
            segment(id: "seg-2", startMs: 1_000, text: "запуск переноситься на жовтень")
        ]
        let model = FakeClaimModel(responses: [
            """
            [
                {"text": "Ми переносимо запуск на жовтень.", "segment_ids": ["seg-1"]},
                {"text": "ми переносимо запуск на жовтень", "segment_ids": ["seg-2"]}
            ]
            """
        ])
        let extraction = ClaimExtraction(model: model)

        let claims = try await extraction.extractClaims(meetingID: "meeting-1", segments: segments)
        XCTAssertEqual(claims.count, 1, "the same claim restated within one pass must not double either, got \(claims)")
    }

    // MARK: - Empty transcript never reaches the model

    func testEmptySegmentsNeverCallsTheModel() async throws {
        let model = FakeClaimModel(responses: ["[]"])
        let extraction = ClaimExtraction(model: model)

        let claims = try await extraction.extractClaims(meetingID: "meeting-1", segments: [])

        XCTAssertEqual(claims, [])
        XCTAssertEqual(model.promptsSeen.count, 0, "there is nothing to extract from and nothing to cite, so the model must never be asked")
    }

    // MARK: - An unparsable answer proposes nothing, it does not throw

    func testUnparsableModelAnswerProposesNothing() async throws {
        let segments = [segment(id: "seg-1", startMs: 0, text: "Щось сказали")]
        let model = FakeClaimModel(responses: ["I refuse to produce JSON today."])
        let extraction = ClaimExtraction(model: model)

        let claims = try await extraction.extractClaims(meetingID: "meeting-1", segments: segments)
        XCTAssertEqual(claims, [])
    }
}
