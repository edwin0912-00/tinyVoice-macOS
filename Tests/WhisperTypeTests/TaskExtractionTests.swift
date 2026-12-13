import XCTest
@testable import AEDWhisper

/// A model that never talks to Ollama or any network - it hands back
/// pre-scripted answers in order, one per call, and remembers the prompts it
/// was asked so a test can assert what `TaskExtraction` sent it. Mirrors
/// `ClaimExtractionTests.FakeClaimModel` exactly.
private final class FakeTaskModel: TaskProposing {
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

final class TaskExtractionTests: XCTestCase {

    // MARK: - Fixtures

    private func segment(
        id: String,
        meetingID: String = "meeting-1",
        speakerID: String = "Speaker 1",
        profileID: String? = nil,
        startMs: Int,
        text: String
    ) -> MeetingSegment {
        MeetingSegment(
            segmentID: id,
            meetingID: meetingID,
            speakerID: speakerID,
            profileID: profileID,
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

    /// 2026-08-28 is a Friday - fixed so weekday-resolution tests do not
    /// depend on whatever day the suite happens to run.
    private let meetingDate = ISO8601DateFormatter().date(from: "2026-08-28T10:00:00Z")!

    // MARK: - Proposals arrive as .open, never anything else

    func testExtractedTasksArriveAsOpenNeverAnythingElse() async throws {
        let segments = [segment(id: "seg-1", startMs: 0, text: "Надішлю звіт до кінця тижня")]
        let model = FakeTaskModel(responses: [
            #"[{"text": "Надіслати звіт", "segment_ids": ["seg-1"]}]"#
        ])
        let extraction = TaskExtraction(model: model)

        let tasks = try await extraction.extractTasks(
            meetingID: "meeting-1", meetingDate: meetingDate, segments: segments, people: []
        )

        XCTAssertEqual(tasks.count, 1)
        XCTAssertEqual(tasks.first?.status, .open)
    }

    // MARK: - A proposal with no citable segment ids is discarded

    func testProposalWithNoCitableSegmentIDsIsDiscarded() async throws {
        let segments = [segment(id: "seg-1", startMs: 0, text: "Підготую презентацію")]
        let model = FakeTaskModel(responses: [
            """
            [
                {"text": "A task with a hallucinated segment id", "segment_ids": ["seg-does-not-exist"]},
                {"text": "A task with no segment ids at all", "segment_ids": []},
                {"text": "Підготую презентацію", "segment_ids": ["seg-1"]}
            ]
            """
        ])
        let extraction = TaskExtraction(model: model)

        let tasks = try await extraction.extractTasks(
            meetingID: "meeting-1", meetingDate: meetingDate, segments: segments, people: []
        )

        XCTAssertEqual(tasks.count, 1, "only the proposal citing a real segment id should survive, got \(tasks)")
        XCTAssertEqual(tasks.first?.text, "Підготую презентацію")
        XCTAssertEqual(tasks.first?.sourceSegmentIDs, ["seg-1"])
    }

    // MARK: - Owner resolution

    func testTaskSaidByAnUnnamedSpeakerGetsNoOwner() async throws {
        // "Speaker 2" never got a linked voice (profileID nil) - there is
        // no person this could possibly be, so the task must name nobody
        // rather than guess.
        let segments = [segment(id: "seg-1", speakerID: "Speaker 2", profileID: nil, startMs: 0, text: "Зроблю це завтра")]
        let model = FakeTaskModel(responses: [
            #"[{"text": "Зробити це", "segment_ids": ["seg-1"]}]"#
        ])
        let extraction = TaskExtraction(model: model)

        let tasks = try await extraction.extractTasks(
            meetingID: "meeting-1", meetingDate: meetingDate, segments: segments, people: []
        )

        XCTAssertEqual(tasks.count, 1)
        XCTAssertNil(tasks.first?.ownerPersonID, "a voice nobody has linked must never produce a guessed owner")
    }

    func testOwnerIsSetOnlyWhenThePersonIsActuallyInTheMeeting() async throws {
        let segments = [segment(id: "seg-1", speakerID: "Speaker 1", profileID: "voice-1", startMs: 0, text: "Надішлю контракт")]
        let model = FakeTaskModel(responses: [
            #"[{"text": "Надіслати контракт", "segment_ids": ["seg-1"]}]"#
        ])
        let extraction = TaskExtraction(model: model)

        // First: the voice is not linked to anyone in `people` at all -
        // no owner.
        let withoutRoster = try await extraction.extractTasks(
            meetingID: "meeting-1", meetingDate: meetingDate, segments: segments, people: []
        )
        XCTAssertNil(withoutRoster.first?.ownerPersonID)

        // Second: `people` names someone else entirely (a different voice)
        // - still no owner, because the cited voice is not theirs.
        let strangerModel = FakeTaskModel(responses: [
            #"[{"text": "Надіслати контракт", "segment_ids": ["seg-1"]}]"#
        ])
        let strangerExtraction = TaskExtraction(model: strangerModel)
        let stranger = Person(id: "p-stranger", name: "Хтось Інший", speakerIDs: ["voice-999"])
        let withWrongPerson = try await strangerExtraction.extractTasks(
            meetingID: "meeting-1", meetingDate: meetingDate, segments: segments, people: [stranger]
        )
        XCTAssertNil(withWrongPerson.first?.ownerPersonID)

        // Third: `people` includes the actual person behind "voice-1" -
        // now, and only now, the task is theirs.
        let realModel = FakeTaskModel(responses: [
            #"[{"text": "Надіслати контракт", "segment_ids": ["seg-1"]}]"#
        ])
        let realExtraction = TaskExtraction(model: realModel)
        let nadia = Person(id: "p-nadia", name: "Надія", speakerIDs: ["voice-1"])
        let withRightPerson = try await realExtraction.extractTasks(
            meetingID: "meeting-1", meetingDate: meetingDate, segments: segments, people: [nadia]
        )
        XCTAssertEqual(withRightPerson.first?.ownerPersonID, "p-nadia")
    }

    func testTaskCitingTwoDifferentVoicesGetsNoOwner() async throws {
        let segments = [
            segment(id: "seg-1", speakerID: "Speaker 1", profileID: "voice-1", startMs: 0, text: "Ми зробимо це разом"),
            segment(id: "seg-2", speakerID: "Speaker 2", profileID: "voice-2", startMs: 1_000, text: "Так, домовились")
        ]
        let model = FakeTaskModel(responses: [
            #"[{"text": "Зробити це разом", "segment_ids": ["seg-1", "seg-2"]}]"#
        ])
        let extraction = TaskExtraction(model: model)
        let nadia = Person(id: "p-nadia", name: "Надія", speakerIDs: ["voice-1"])
        let oleh = Person(id: "p-oleh", name: "Олег", speakerIDs: ["voice-2"])

        let tasks = try await extraction.extractTasks(
            meetingID: "meeting-1", meetingDate: meetingDate, segments: segments, people: [nadia, oleh]
        )

        XCTAssertNil(tasks.first?.ownerPersonID, "a task citing two different voices names neither")
    }

    // MARK: - dueAt

    func testDueAtStaysNilWhenNoDateWasSaid() async throws {
        let segments = [segment(id: "seg-1", startMs: 0, text: "Зроблю це коли-небудь")]
        let model = FakeTaskModel(responses: [
            #"[{"text": "Зробити це", "segment_ids": ["seg-1"]}]"#
        ])
        let extraction = TaskExtraction(model: model)

        let tasks = try await extraction.extractTasks(
            meetingID: "meeting-1", meetingDate: meetingDate, segments: segments, people: []
        )

        XCTAssertNil(tasks.first?.dueAt, "no date field from the model must stay nil, never a default")
    }

    func testDueAtResolvesASpokenWeekdayAgainstTheMeetingDate() async throws {
        // meetingDate is Friday 2026-08-28; "четвер" (Thursday) is the next
        // Thursday, 2026-09-03.
        let segments = [segment(id: "seg-1", startMs: 0, text: "Надішлю до четверга")]
        let model = FakeTaskModel(responses: [
            #"[{"text": "Надіслати звіт", "segment_ids": ["seg-1"], "due": "четвер"}]"#
        ])
        let extraction = TaskExtraction(model: model)

        let tasks = try await extraction.extractTasks(
            meetingID: "meeting-1", meetingDate: meetingDate, segments: segments, people: []
        )

        let dueAt = try XCTUnwrap(tasks.first?.dueAt)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let expected = ISO8601DateFormatter().date(from: "2026-09-03T00:00:00Z")!
        XCTAssertEqual(calendar.component(.day, from: dueAt), calendar.component(.day, from: expected))
        XCTAssertEqual(calendar.component(.weekday, from: dueAt), 5, "resolved date must actually be a Thursday")
    }

    func testUnrecognisedDuePhraseStaysNilRatherThanGuessed() async throws {
        let segments = [segment(id: "seg-1", startMs: 0, text: "Зроблю це якнайшвидше")]
        let model = FakeTaskModel(responses: [
            #"[{"text": "Зробити це", "segment_ids": ["seg-1"], "due": "якнайшвидше"}]"#
        ])
        let extraction = TaskExtraction(model: model)

        let tasks = try await extraction.extractTasks(
            meetingID: "meeting-1", meetingDate: meetingDate, segments: segments, people: []
        )

        XCTAssertNil(tasks.first?.dueAt, "an unrecognised phrase must never be turned into a guessed date")
    }

    // MARK: - Deduplication across extraction passes

    func testRerunningExtractionOnTheSameMeetingDoesNotDuplicate() async throws {
        let segments = [segment(id: "seg-1", startMs: 0, text: "Надішлю фінальну версію")]
        let response = #"[{"text": "Надіслати фінальну версію", "segment_ids": ["seg-1"]}]"#

        let firstModel = FakeTaskModel(responses: [response])
        let firstExtraction = TaskExtraction(model: firstModel)
        let firstPass = try await firstExtraction.extractTasks(
            meetingID: "meeting-1", meetingDate: meetingDate, segments: segments, people: []
        )
        XCTAssertEqual(firstPass.count, 1)

        let secondModel = FakeTaskModel(responses: [response])
        let secondExtraction = TaskExtraction(model: secondModel)
        let secondPass = try await secondExtraction.extractTasks(
            meetingID: "meeting-1", meetingDate: meetingDate, segments: segments, people: [], existingTasks: firstPass
        )
        XCTAssertEqual(secondPass.count, 0, "re-running extraction must not double the tasks, got \(secondPass)")
    }

    // MARK: - Empty transcript never reaches the model

    func testEmptySegmentsNeverCallsTheModel() async throws {
        let model = FakeTaskModel(responses: ["[]"])
        let extraction = TaskExtraction(model: model)

        let tasks = try await extraction.extractTasks(
            meetingID: "meeting-1", meetingDate: meetingDate, segments: [], people: []
        )

        XCTAssertEqual(tasks, [])
        XCTAssertEqual(model.promptsSeen.count, 0, "there is nothing to extract from and nothing to cite, so the model must never be asked")
    }

    // MARK: - An unparsable answer proposes nothing, it does not throw

    func testUnparsableModelAnswerProposesNothing() async throws {
        let segments = [segment(id: "seg-1", startMs: 0, text: "Щось сказали")]
        let model = FakeTaskModel(responses: ["I refuse to produce JSON today."])
        let extraction = TaskExtraction(model: model)

        let tasks = try await extraction.extractTasks(
            meetingID: "meeting-1", meetingDate: meetingDate, segments: segments, people: []
        )
        XCTAssertEqual(tasks, [])
    }

    // MARK: - Deriving a task from a claim

    func testProposeTaskFromClaimCarriesTheClaimIDAndItsCitations() throws {
        guard let claim = Claim(text: "Іван обіцяв надіслати звіт", meetingID: "meeting-1", segmentIDs: ["seg-1"], personID: "p-ivan") else {
            return XCTFail("claim should have been constructible")
        }

        let task = try XCTUnwrap(TaskExtraction.proposeTask(fromClaim: claim))

        XCTAssertEqual(task.sourceClaimID, claim.id)
        XCTAssertEqual(task.sourceSegmentIDs, ["seg-1"])
        XCTAssertEqual(task.ownerPersonID, "p-ivan")
        XCTAssertEqual(task.status, .open)
    }

    func testProposeTaskFromClaimWithNoSegmentsIsRefused() throws {
        guard let claim = Claim(text: "Документ каже дедлайн у вересні", chunkIDs: ["chunk-1"]) else {
            return XCTFail("claim should have been constructible")
        }

        XCTAssertNil(TaskExtraction.proposeTask(fromClaim: claim), "a claim with no segment citations has nothing sourceSegmentIDs could hold")
    }
}
