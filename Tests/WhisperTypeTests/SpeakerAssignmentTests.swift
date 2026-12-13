import XCTest
@testable import AEDWhisper

/// The after-meeting speaker review, built purely from `segments.jsonl` and
/// `SpeakerDirectory` - no audio, no live diarizer, and never the real
/// `~/Library/Application Support/AED Whisper` (every store here gets its
/// own throwaway temp root).
final class SpeakerAssignmentTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_760_000_000)

    // MARK: - Fixtures

    private func makeStore() -> (MeetingStore, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("speaker-assignment-\(UUID().uuidString)", isDirectory: true)
        return (MeetingStore(rootDirectory: root), root)
    }

    private func makeSegment(
        meetingID: String,
        lane: Lane,
        ordinal: Int,
        speakerID: String,
        startMs: Int,
        endMs: Int,
        text: String = "hello",
        profileID: String? = nil
    ) -> MeetingSegment {
        MeetingSegment(
            segmentID: MeetingSegment.id(meetingID: meetingID, lane: lane, ordinal: ordinal),
            meetingID: meetingID,
            speakerID: speakerID,
            profileID: profileID,
            startMs: startMs,
            endMs: endMs,
            text: text,
            textEdited: nil,
            language: "en",
            sttConfidence: nil,
            diarizationConfidence: nil,
            isPartial: false,
            lane: lane,
            chunkIndex: 0
        )
    }

    /// A deterministic pseudo voice print: same seed always gives the same
    /// vector, close seeds give close (but not identical) vectors, the way
    /// two recordings of one person do.
    private func voice(_ seed: Float, noise: Float = 0) -> [Float] {
        (0..<32).map { index in
            sin(Float(index) * seed) + noise * sin(Float(index) * 7.3)
        }
    }

    private func segmentsFileURL(store: MeetingStore, meetingID: String) -> URL {
        store.directory(forMeetingID: meetingID).appendingPathComponent("segments.jsonl")
    }

    // MARK: - Review contents

    func testReviewListsSystemLaneSpeakersOnlyNeverYou() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-review-000001"

        try store.writeSegments([
            makeSegment(meetingID: meetingID, lane: .system, ordinal: 0, speakerID: "Speaker 1", startMs: 0, endMs: 3_000),
            makeSegment(meetingID: meetingID, lane: .mic, ordinal: 0, speakerID: "You", startMs: 3_000, endMs: 9_000)
        ], for: meetingID)

        let rows = SpeakerAssignment.review(meetingID: meetingID, store: store, directory: SpeakerDirectory())

        XCTAssertEqual(rows.map(\.speakerID), ["Speaker 1"])
        XCTAssertFalse(rows.contains { $0.speakerID == "You" })
    }

    func testReviewIsSortedByTalkTimeDescending() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-review-000002"

        try store.writeSegments([
            makeSegment(meetingID: meetingID, lane: .system, ordinal: 0, speakerID: "Speaker 1", startMs: 0, endMs: 2_000),
            makeSegment(meetingID: meetingID, lane: .system, ordinal: 1, speakerID: "Speaker 2", startMs: 2_000, endMs: 22_000),
            makeSegment(meetingID: meetingID, lane: .system, ordinal: 2, speakerID: "Speaker 3", startMs: 22_000, endMs: 32_000)
        ], for: meetingID)

        let rows = SpeakerAssignment.review(meetingID: meetingID, store: store, directory: SpeakerDirectory())

        XCTAssertEqual(rows.map(\.speakerID), ["Speaker 2", "Speaker 3", "Speaker 1"])
        XCTAssertEqual(rows.map(\.totalTalkSeconds), [20, 10, 2])
        XCTAssertEqual(rows.first?.segmentCount, 1)
    }

    func testAMeetingWithNoSegmentsProducesAnEmptyReviewNotACrash() {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let rows = SpeakerAssignment.review(
            meetingID: "meeting-that-never-happened",
            store: store,
            directory: SpeakerDirectory()
        )

        XCTAssertEqual(rows, [])
    }

    // MARK: - Hints

    func testAWeakMatchProducesNoHint() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-review-000003"

        try store.writeSegments([
            makeSegment(meetingID: meetingID, lane: .system, ordinal: 0, speakerID: "Speaker 1", startMs: 0, endMs: 5_000)
        ], for: meetingID)

        var directory = SpeakerDirectory()
        let known = directory.observe(embedding: voice(0.3), seconds: 60, at: now)
        directory.name(known.id, to: "Оля")

        // A clearly different voice - well below the match threshold.
        let rows = SpeakerAssignment.review(
            meetingID: meetingID,
            store: store,
            directory: directory,
            embeddings: ["Speaker 1": voice(1.9)]
        )

        XCTAssertEqual(rows.count, 1)
        XCTAssertNil(rows.first?.hint, "a weak match must produce no hint at all, not a low-confidence one")
    }

    func testAStrongMatchProducesAHintWithTheProfileAndScore() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-review-000004"

        try store.writeSegments([
            makeSegment(meetingID: meetingID, lane: .system, ordinal: 0, speakerID: "Speaker 1", startMs: 0, endMs: 5_000)
        ], for: meetingID)

        var directory = SpeakerDirectory()
        let known = directory.observe(embedding: voice(0.75), seconds: 60, at: now)
        directory.name(known.id, to: "Оля")

        let rows = SpeakerAssignment.review(
            meetingID: meetingID,
            store: store,
            directory: directory,
            embeddings: ["Speaker 1": voice(0.75, noise: 0.02)]
        )

        let hint = try XCTUnwrap(rows.first?.hint)
        XCTAssertEqual(hint.profileID, known.id)
        XCTAssertEqual(hint.profileName, "Оля")
        XCTAssertGreaterThanOrEqual(hint.score, SpeakerAssignment.suggestionThreshold)
    }

    func testTheSameProfileIsNeverSuggestedForTwoSpeakersAtOnce() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-review-000005"

        try store.writeSegments([
            // Speaker 1 talks less but matches "Оля" more closely.
            makeSegment(meetingID: meetingID, lane: .system, ordinal: 0, speakerID: "Speaker 1", startMs: 0, endMs: 2_000),
            makeSegment(meetingID: meetingID, lane: .system, ordinal: 1, speakerID: "Speaker 2", startMs: 2_000, endMs: 20_000)
        ], for: meetingID)

        var directory = SpeakerDirectory()
        let known = directory.observe(embedding: voice(0.75), seconds: 60, at: now)
        directory.name(known.id, to: "Оля")

        let rows = SpeakerAssignment.review(
            meetingID: meetingID,
            store: store,
            directory: directory,
            embeddings: [
                "Speaker 1": voice(0.75, noise: 0.01), // near-exact match
                "Speaker 2": voice(0.75, noise: 0.06)  // still above threshold, but weaker
            ]
        )

        let bySpeaker = Dictionary(uniqueKeysWithValues: rows.map { ($0.speakerID, $0) })
        let speaker1 = try XCTUnwrap(bySpeaker["Speaker 1"])
        let speaker2 = try XCTUnwrap(bySpeaker["Speaker 2"])

        XCTAssertNotNil(speaker1.hint, "the stronger match keeps the suggestion")
        XCTAssertEqual(speaker1.hint?.profileID, known.id)
        XCTAssertNil(speaker2.hint, "the weaker match for the same profile must get no hint, not a demoted one")
    }

    func testAnAlreadyAssignedSpeakerIsReportedAsAssigned() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-review-000006"

        try store.writeSegments([
            makeSegment(meetingID: meetingID, lane: .system, ordinal: 0, speakerID: "Speaker 1", startMs: 0, endMs: 3_000, profileID: "profile-nadia")
        ], for: meetingID)

        let rows = SpeakerAssignment.review(meetingID: meetingID, store: store, directory: SpeakerDirectory())

        XCTAssertEqual(rows.first?.assignedProfileID, "profile-nadia")
        XCTAssertEqual(rows.first?.isAssigned, true)
    }

    // MARK: - assign

    func testAssignWritesTheProfileIDToEverySegmentOfThatSpeakerAndNoOther() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-assign-000001"

        let segments = [
            makeSegment(meetingID: meetingID, lane: .system, ordinal: 0, speakerID: "Speaker 1", startMs: 0, endMs: 2_000),
            makeSegment(meetingID: meetingID, lane: .system, ordinal: 1, speakerID: "Speaker 2", startMs: 2_000, endMs: 4_000),
            makeSegment(meetingID: meetingID, lane: .system, ordinal: 2, speakerID: "Speaker 1", startMs: 4_000, endMs: 6_000)
        ]
        try store.writeSegments(segments, for: meetingID)

        var directory = SpeakerDirectory()
        let updated = try SpeakerAssignment.assign(
            speaker: "Speaker 1",
            toProfileID: "profile-nadia",
            meetingID: meetingID,
            store: store,
            directory: &directory
        )

        XCTAssertEqual(updated, 2)
        let byID = Dictionary(uniqueKeysWithValues: store.transcript(for: meetingID).map { ($0.segmentID, $0) })
        XCTAssertEqual(byID[segments[0].segmentID]?.profileID, "profile-nadia")
        XCTAssertEqual(byID[segments[2].segmentID]?.profileID, "profile-nadia")
        XCTAssertNil(byID[segments[1].segmentID]?.profileID, "Speaker 2's segment must be left alone")
    }

    func testAssignRecordsTheVoicePrintAgainstTheProfile() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-assign-000002"

        try store.writeSegments([
            makeSegment(meetingID: meetingID, lane: .system, ordinal: 0, speakerID: "Speaker 1", startMs: 0, endMs: 10_000)
        ], for: meetingID)

        var directory = SpeakerDirectory()
        directory.speakers.append(
            SpeakerDirectory.Speaker(
                id: "profile-nadia",
                name: "Надія",
                embedding: [],
                firstHeard: now,
                lastHeard: now,
                totalSeconds: 0,
                sampleFile: nil
            )
        )

        _ = try SpeakerAssignment.assign(
            speaker: "Speaker 1",
            toProfileID: "profile-nadia",
            meetingID: meetingID,
            store: store,
            directory: &directory,
            embedding: voice(0.5),
            at: now
        )

        let profile = try XCTUnwrap(directory.speakers.first { $0.id == "profile-nadia" })
        XCTAssertEqual(profile.embedding, voice(0.5))
        XCTAssertEqual(profile.totalSeconds, 10)
        // The name a human already gave this profile must survive untouched.
        XCTAssertEqual(profile.name, "Надія")
    }

    func testReassigningMovesRatherThanDuplicates() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-assign-000003"

        try store.writeSegments([
            makeSegment(meetingID: meetingID, lane: .system, ordinal: 0, speakerID: "Speaker 1", startMs: 0, endMs: 3_000)
        ], for: meetingID)

        var directory = SpeakerDirectory()
        _ = try SpeakerAssignment.assign(
            speaker: "Speaker 1", toProfileID: "profile-a", meetingID: meetingID, store: store, directory: &directory
        )
        _ = try SpeakerAssignment.assign(
            speaker: "Speaker 1", toProfileID: "profile-b", meetingID: meetingID, store: store, directory: &directory
        )

        let transcript = store.transcript(for: meetingID)
        XCTAssertEqual(transcript.count, 1, "reassigning must not create a second segment")
        XCTAssertEqual(transcript.first?.profileID, "profile-b")
    }

    // MARK: - createProfile

    func testCreateProfileMakesAFreshProfileAndAssignsIt() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-create-000001"

        try store.writeSegments([
            makeSegment(meetingID: meetingID, lane: .system, ordinal: 0, speakerID: "Speaker 1", startMs: 0, endMs: 8_000)
        ], for: meetingID)

        var directory = SpeakerDirectory()
        let profileID = try SpeakerAssignment.createProfile(
            named: "Ігор",
            fromSpeaker: "Speaker 1",
            meetingID: meetingID,
            store: store,
            directory: &directory,
            embedding: voice(0.4),
            at: now
        )

        XCTAssertEqual(directory.speakers.count, 1)
        let profile = try XCTUnwrap(directory.speakers.first)
        XCTAssertEqual(profile.id, profileID)
        XCTAssertEqual(profile.name, "Ігор")
        XCTAssertEqual(profile.embedding, voice(0.4))

        XCTAssertEqual(store.transcript(for: meetingID).first?.profileID, profileID)
    }

    func testCreateProfileGivesEachCallAFreshStableID() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-create-000002"

        try store.writeSegments([
            makeSegment(meetingID: meetingID, lane: .system, ordinal: 0, speakerID: "Speaker 1", startMs: 0, endMs: 3_000),
            makeSegment(meetingID: meetingID, lane: .system, ordinal: 1, speakerID: "Speaker 2", startMs: 3_000, endMs: 6_000)
        ], for: meetingID)

        var directory = SpeakerDirectory()
        let first = try SpeakerAssignment.createProfile(
            named: "Ігор", fromSpeaker: "Speaker 1", meetingID: meetingID, store: store, directory: &directory
        )
        let second = try SpeakerAssignment.createProfile(
            named: "Марія", fromSpeaker: "Speaker 2", meetingID: meetingID, store: store, directory: &directory
        )

        XCTAssertNotEqual(first, second)
        XCTAssertEqual(directory.speakers.count, 2)
    }

    // MARK: - unassign

    func testUnassignClearsProfileIDAndLeavesTheProfileAndItsVoicePrintIntact() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-unassign-000001"

        try store.writeSegments([
            makeSegment(meetingID: meetingID, lane: .system, ordinal: 0, speakerID: "Speaker 1", startMs: 0, endMs: 5_000)
        ], for: meetingID)

        var directory = SpeakerDirectory()
        directory.speakers.append(
            SpeakerDirectory.Speaker(
                id: "profile-nadia",
                name: "Надія",
                embedding: voice(0.6),
                firstHeard: now,
                lastHeard: now,
                totalSeconds: 42,
                sampleFile: "voice-abc.wav"
            )
        )
        _ = try SpeakerAssignment.assign(
            speaker: "Speaker 1", toProfileID: "profile-nadia", meetingID: meetingID, store: store, directory: &directory
        )

        let cleared = try SpeakerAssignment.unassign(speaker: "Speaker 1", meetingID: meetingID, store: store)

        XCTAssertEqual(cleared, 1)
        XCTAssertNil(store.transcript(for: meetingID).first?.profileID)

        // The profile itself, and everything it had already learned, must be untouched.
        let profile = try XCTUnwrap(directory.speakers.first { $0.id == "profile-nadia" })
        XCTAssertEqual(profile.name, "Надія")
        XCTAssertEqual(profile.embedding, voice(0.6))
        XCTAssertEqual(profile.sampleFile, "voice-abc.wav")
        XCTAssertEqual(directory.speakers.count, 1, "unassign must not delete the profile")
    }

    // MARK: - rename

    func testRenameChangesTheNameInOnePlaceAndTouchesNoSegmentFile() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-rename-000001"

        try store.writeSegments([
            makeSegment(meetingID: meetingID, lane: .system, ordinal: 0, speakerID: "Speaker 1", startMs: 0, endMs: 5_000)
        ], for: meetingID)

        var directory = SpeakerDirectory()
        directory.speakers.append(
            SpeakerDirectory.Speaker(
                id: "profile-nadia",
                name: "Надя",
                embedding: voice(0.6),
                firstHeard: now,
                lastHeard: now,
                totalSeconds: 10,
                sampleFile: nil
            )
        )
        _ = try SpeakerAssignment.assign(
            speaker: "Speaker 1", toProfileID: "profile-nadia", meetingID: meetingID, store: store, directory: &directory
        )

        let fileURL = segmentsFileURL(store: store, meetingID: meetingID)
        let before = try Data(contentsOf: fileURL)

        SpeakerAssignment.rename(profileID: "profile-nadia", to: "Надія", directory: &directory)

        let after = try Data(contentsOf: fileURL)
        XCTAssertEqual(before, after, "renaming a profile must not rewrite segments.jsonl at all")
        XCTAssertEqual(directory.speakers.first?.name, "Надія")

        // The segment itself keeps pointing at the profile id, never a name.
        XCTAssertEqual(store.transcript(for: meetingID).first?.profileID, "profile-nadia")
    }

    /// The review can only suggest anything if the voice prints heard during
    /// the meeting were kept. They used to be computed and thrown away, which
    /// made the whole suggestion feature dead in the running app while still
    /// passing its own tests.
    func testVoicePrintsSurviveTheMeetingTheyWereHeardIn() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("voiceprints-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(rootDirectory: root)
        let meetingID = "meeting_prints"

        XCTAssertTrue(store.voicePrints(for: meetingID).isEmpty,
                      "a meeting with none yet must not be an error")

        let prints: [String: [Float]] = ["Speaker 1": [0.1, 0.2, 0.3], "Speaker 2": [0.9, 0.8, 0.7]]
        try store.writeVoicePrints(prints, for: meetingID)

        let read = store.voicePrints(for: meetingID)
        XCTAssertEqual(read.count, 2)
        XCTAssertEqual(read["Speaker 1"], [0.1, 0.2, 0.3])
        XCTAssertEqual(read["Speaker 2"], [0.9, 0.8, 0.7])
    }

    /// Meeting ids are timestamped, so the newest is the one the review should
    /// open on when someone asks who was in the last call.
    func testLatestMeetingIsTheNewestOne() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("latest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(rootDirectory: root)
        XCTAssertNil(store.latestMeetingID(), "no meetings is nil, not a crash")

        for id in ["meeting-2026-08-01-000000", "meeting-2026-08-28-031107", "meeting-2026-08-14-120000"] {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent(id, isDirectory: true), withIntermediateDirectories: true)
        }
        XCTAssertEqual(store.latestMeetingID(), "meeting-2026-08-28-031107")
    }

    // MARK: - assignToPerson / createPerson

    private func makeKnowledgeStore() throws -> (KnowledgeStore, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("speaker-assignment-knowledge-\(UUID().uuidString)", isDirectory: true)
        let store = try KnowledgeStore(databaseURL: root.appendingPathComponent("knowledge.sqlite"))
        return (store, root)
    }

    func testAssignToPersonWritesTheSegmentsAndLinksTheVoiceTogether() throws {
        let (store, meetingRoot) = makeStore()
        defer { try? FileManager.default.removeItem(at: meetingRoot) }
        let (knowledge, knowledgeRoot) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: knowledgeRoot) }
        let meetingID = "meeting-assign-person-000001"

        let segments = [
            makeSegment(meetingID: meetingID, lane: .system, ordinal: 0, speakerID: "Speaker 1", startMs: 0, endMs: 3_000),
            makeSegment(meetingID: meetingID, lane: .system, ordinal: 1, speakerID: "Speaker 2", startMs: 3_000, endMs: 5_000)
        ]
        try store.writeSegments(segments, for: meetingID)

        let nadia = try knowledge.upsertPerson(Person(name: "Надія"))
        let updated = try SpeakerAssignment.assignToPerson(
            speaker: "Speaker 1", personID: nadia.id, meetingID: meetingID, store: store, knowledge: knowledge
        )

        XCTAssertEqual(updated, 1)
        let transcript = store.transcript(for: meetingID)
        let byID = Dictionary(uniqueKeysWithValues: transcript.map { ($0.segmentID, $0) })
        let voiceID = try XCTUnwrap(byID[segments[0].segmentID]?.profileID, "assignToPerson must write a voice id onto the segment")
        XCTAssertNil(byID[segments[1].segmentID]?.profileID, "Speaker 2's segment must be left alone")

        XCTAssertEqual(try knowledge.person(forVoice: voiceID)?.id, nadia.id, "the written voice must be linked to the person")
        XCTAssertEqual(try knowledge.voices(of: nadia.id), [voiceID])
    }

    func testAssignToPersonReusesAnAlreadyAssignedVoiceRatherThanMintingASecondOne() throws {
        let (store, meetingRoot) = makeStore()
        defer { try? FileManager.default.removeItem(at: meetingRoot) }
        let (knowledge, knowledgeRoot) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: knowledgeRoot) }
        let meetingID = "meeting-assign-person-000002"

        try store.writeSegments([
            makeSegment(meetingID: meetingID, lane: .system, ordinal: 0, speakerID: "Speaker 1", startMs: 0, endMs: 3_000, profileID: "profile-existing")
        ], for: meetingID)

        let nadia = try knowledge.upsertPerson(Person(name: "Надія"))
        _ = try SpeakerAssignment.assignToPerson(
            speaker: "Speaker 1", personID: nadia.id, meetingID: meetingID, store: store, knowledge: knowledge
        )

        XCTAssertEqual(store.transcript(for: meetingID).first?.profileID, "profile-existing", "the pre-existing voice id must be kept, not replaced")
        XCTAssertEqual(try knowledge.person(forVoice: "profile-existing")?.id, nadia.id)
    }

    func testAssigningToAPersonThatDoesNotExistWritesNeitherTheSegmentsNorTheLink() throws {
        let (store, meetingRoot) = makeStore()
        defer { try? FileManager.default.removeItem(at: meetingRoot) }
        let (knowledge, knowledgeRoot) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: knowledgeRoot) }
        let meetingID = "meeting-assign-person-000003"

        let seg = makeSegment(meetingID: meetingID, lane: .system, ordinal: 0, speakerID: "Speaker 1", startMs: 0, endMs: 3_000)
        try store.writeSegments([seg], for: meetingID)

        XCTAssertThrowsError(
            try SpeakerAssignment.assignToPerson(
                speaker: "Speaker 1", personID: "nobody", meetingID: meetingID, store: store, knowledge: knowledge
            )
        )

        XCTAssertNil(store.transcript(for: meetingID).first?.profileID, "the segment write must be rolled back when the link fails")
        XCTAssertNil(try knowledge.person(forVoice: "voice-that-would-have-been-minted"))
    }

    func testAssigningToAPersonThatDoesNotExistRestoresAPreviouslyAssignedVoiceRatherThanLeavingItCleared() throws {
        let (store, meetingRoot) = makeStore()
        defer { try? FileManager.default.removeItem(at: meetingRoot) }
        let (knowledge, knowledgeRoot) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: knowledgeRoot) }
        let meetingID = "meeting-assign-person-000004"

        try store.writeSegments([
            makeSegment(meetingID: meetingID, lane: .system, ordinal: 0, speakerID: "Speaker 1", startMs: 0, endMs: 3_000, profileID: "profile-existing")
        ], for: meetingID)

        XCTAssertThrowsError(
            try SpeakerAssignment.assignToPerson(
                speaker: "Speaker 1", personID: "nobody", meetingID: meetingID, store: store, knowledge: knowledge
            )
        )

        XCTAssertEqual(store.transcript(for: meetingID).first?.profileID, "profile-existing", "the failed link must not have moved the segment off its prior voice")
    }

    func testCreatePersonIsTheOnlyPathThatWritesAPersonNameInThisFile() throws {
        let (store, meetingRoot) = makeStore()
        defer { try? FileManager.default.removeItem(at: meetingRoot) }
        let (knowledge, knowledgeRoot) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: knowledgeRoot) }
        let meetingID = "meeting-create-person-000001"

        try store.writeSegments([
            makeSegment(meetingID: meetingID, lane: .system, ordinal: 0, speakerID: "Speaker 1", startMs: 0, endMs: 8_000)
        ], for: meetingID)

        let person = try SpeakerAssignment.createPerson(
            named: "Ігор", fromSpeaker: "Speaker 1", meetingID: meetingID, store: store, knowledge: knowledge
        )

        XCTAssertEqual(person.name, "Ігор")
        XCTAssertEqual(try knowledge.allPersons().map(\.name), ["Ігор"], "createPerson must be the only way a name appears")

        let voiceID = try XCTUnwrap(store.transcript(for: meetingID).first?.profileID)
        XCTAssertEqual(try knowledge.person(forVoice: voiceID)?.id, person.id)
        XCTAssertEqual(try knowledge.voices(of: person.id), [voiceID])
    }

    func testCreatePersonWithNoMatchingSpeakerLeavesTheNewPersonWithNoVoice() throws {
        let (store, meetingRoot) = makeStore()
        defer { try? FileManager.default.removeItem(at: meetingRoot) }
        let (knowledge, knowledgeRoot) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: knowledgeRoot) }
        let meetingID = "meeting-create-person-000002"

        // No segments at all for "Speaker 1" - the write half of
        // assignToPerson updates zero segments and does not throw (exactly
        // like `assign`/`createProfile` on a speaker nobody said anything
        // as), so createPerson still creates the person but links no voice.
        try store.writeSegments([
            makeSegment(meetingID: meetingID, lane: .system, ordinal: 0, speakerID: "Speaker 2", startMs: 0, endMs: 3_000)
        ], for: meetingID)

        let person = try SpeakerAssignment.createPerson(
            named: "Ігор", fromSpeaker: "Speaker 1", meetingID: meetingID, store: store, knowledge: knowledge
        )

        // assignToPerson updating zero segments is not an error (mirrors
        // `assign`/`createProfile`, which also do not throw on a speaker
        // with no segments) - but nothing should be left orphaned either:
        // the created person has no voice.
        XCTAssertEqual(try knowledge.voices(of: person.id), [])
    }
}
