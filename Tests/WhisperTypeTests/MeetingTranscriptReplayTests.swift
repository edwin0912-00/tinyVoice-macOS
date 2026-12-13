import XCTest
@testable import AEDWhisper

/// Phase 5: the stored segment timeline is the thing everything else reads,
/// not a by-product of the live run that wrote it. These tests prove three
/// things work from `segments.jsonl` alone, with no audio, no recogniser and
/// no live diarizer in the picture:
///
/// 1. `MeetingStore.transcript(for:)` + `MeetingCoordinator.dialogue(forStoredSegments:startedAt:)`
///    reproduce exactly the dialogue text a live meeting would have produced.
/// 2. `MeetingCoordinator.regenerateSummary` rebuilds a summary from those
///    same segments, with the model call injected so nothing here reaches a
///    real one.
/// 3. `MeetingStore.assignSpeaker` rewrites `profileID` for one speaker's
///    segments only, is reversible via the "Unknown" placeholder, and never
///    touches `text` or `segmentID`.
///
/// A fourth group covers the meetings that predate all of this: no
/// `segments.jsonl` at all.
@MainActor
final class MeetingTranscriptReplayTests: XCTestCase {

    // MARK: - Fakes

    /// Answers every prompt with a fixed, recorded string - never a real
    /// model, never the network. Also lets a test assert the prompt it was
    /// actually asked, so "regenerated from segments" is a checked claim,
    /// not an assumption.
    private final class FakeSummarizer: MeetingSummarizing {
        private(set) var prompts: [String] = []
        var answer = "canned analysis"

        func ask(_ prompt: String, timeout: TimeInterval) async throws -> String {
            prompts.append(prompt)
            return answer
        }
    }

    /// Never asked to transcribe anything in these tests - segments are
    /// written directly, and both APIs under test read stored segments, not
    /// audio.
    private final class UnusedTranscriber: MeetingTranscribing {
        func transcribeMeeting(audioURL: URL) async throws -> String {
            XCTFail("no audio should be read while replaying from stored segments")
            return ""
        }
    }

    private final class UnusedDiarizer: MeetingDiarizing {
        func turns(in audioURL: URL) async -> [MeetingDiarizer.Turn]? {
            XCTFail("no diarizer should run while replaying from stored segments")
            return nil
        }
    }

    // MARK: - Fixtures

    private func makeStore() -> (MeetingStore, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("meeting-replay-\(UUID().uuidString)", isDirectory: true)
        return (MeetingStore(rootDirectory: root), root)
    }

    private func makeCoordinator(store: MeetingStore, corrector: MeetingSummarizing) -> MeetingCoordinator {
        MeetingCoordinator(
            engine: UnusedTranscriber(),
            corrector: corrector,
            store: store,
            diarizer: UnusedDiarizer()
        )
    }

    private func makeSegment(
        meetingID: String,
        lane: Lane,
        ordinal: Int,
        speakerID: String,
        startMs: Int,
        text: String,
        profileID: String? = nil
    ) -> MeetingSegment {
        MeetingSegment(
            segmentID: MeetingSegment.id(meetingID: meetingID, lane: lane, ordinal: ordinal),
            meetingID: meetingID,
            speakerID: speakerID,
            profileID: profileID,
            startMs: startMs,
            endMs: startMs + 500,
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

    // MARK: - 1. Re-rendering a meeting from disk alone

    /// Write segments through the store, read them back through
    /// `transcript(for:)`, render them, and the result must equal exactly
    /// what `MeetingCoordinator.dialogue(micSegments:systemSegments:...)`
    /// produces from the same segments split by lane - the live path a
    /// meeting actually takes at the end of `finishIfReady`.
    func testTranscriptReadBackAndRenderedMatchesLiveDialogue() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-replay-000001"
        let startedAt = Date(timeIntervalSince1970: 1_700_000_000)

        let mic = [
            makeSegment(meetingID: meetingID, lane: .mic, ordinal: 0, speakerID: "You", startMs: 0, text: "ready?"),
            makeSegment(meetingID: meetingID, lane: .mic, ordinal: 1, speakerID: "You", startMs: 4_000, text: "agreed")
        ]
        let system = [
            makeSegment(meetingID: meetingID, lane: .system, ordinal: 0, speakerID: "Speaker 1", startMs: 2_000, text: "yes"),
            makeSegment(meetingID: meetingID, lane: .system, ordinal: 1, speakerID: "Speaker 2", startMs: 6_000, text: "friday then")
        ]
        try store.writeSegments(mic, for: meetingID)
        try store.writeSegments(system, for: meetingID)

        // Read back through the API under test.
        let transcript = store.transcript(for: meetingID)
        XCTAssertEqual(transcript.count, 4)
        XCTAssertEqual(transcript.map(\.startMs), transcript.map(\.startMs).sorted(), "must come back sorted by startMs")

        let rendered = MeetingCoordinator.dialogue(forStoredSegments: transcript, startedAt: startedAt)

        // What the live path would have produced from the very same segments.
        let expected = MeetingCoordinator.dialogue(
            micSegments: mic, systemSegments: system, speakerCount: 3, startedAt: startedAt
        )

        XCTAssertEqual(rendered?.text, expected?.text)
        XCTAssertNotNil(rendered)
    }

    /// A full round trip through a real meeting directory: start a session
    /// (which writes the manifest), write segments, then reconstruct the
    /// dialogue using only `MeetingStore.session(forMeetingID:)` and
    /// `transcript(for:)` - the meeting's own `startedAt` is read off disk,
    /// not supplied by the test.
    func testFullRoundTripFromMeetingDirectoryAloneReproducesDialogue() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let startedAt = Date(timeIntervalSince1970: 1_700_000_500)
        let session = try store.startSession(now: startedAt)

        let mic = [makeSegment(meetingID: session.id, lane: .mic, ordinal: 0, speakerID: "You", startMs: 0, text: "hello")]
        let system = [makeSegment(meetingID: session.id, lane: .system, ordinal: 0, speakerID: "Speaker 1", startMs: 1_000, text: "hi")]
        try store.writeSegments(mic, for: session.id)
        try store.writeSegments(system, for: session.id)

        let liveDialogue = MeetingCoordinator.dialogue(
            micSegments: mic, systemSegments: system, speakerCount: 2, startedAt: startedAt
        )

        let readBackSession = try XCTUnwrap(store.session(forMeetingID: session.id))
        XCTAssertEqual(readBackSession.startedAt, startedAt)
        let replayed = MeetingCoordinator.dialogue(
            forStoredSegments: store.transcript(for: session.id), startedAt: readBackSession.startedAt
        )

        XCTAssertEqual(replayed?.text, liveDialogue?.text)
    }

    // MARK: - 2. The summary is regenerable

    /// Regenerating the summary must use only what is on disk (segments +
    /// manifest), call the injected fake rather than a real model, and write a
    /// `summary.md` with the same plain-text shape `finishIfReady` produces.
    func testRegenerateSummaryUsesStoredSegmentsAndInjectedSummarizer() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let startedAt = Date(timeIntervalSince1970: 1_700_001_000)
        let session = try store.startSession(now: startedAt)

        let mic = [makeSegment(meetingID: session.id, lane: .mic, ordinal: 0, speakerID: "You", startMs: 0, text: "let's ship it")]
        let system = [makeSegment(meetingID: session.id, lane: .system, ordinal: 0, speakerID: "Speaker 1", startMs: 1_000, text: "agreed")]
        try store.writeSegments(mic, for: session.id)
        try store.writeSegments(system, for: session.id)

        let fake = FakeSummarizer()
        fake.answer = "What this was about\nShipping.\n"
        let coordinator = makeCoordinator(store: store, corrector: fake)

        let summary = await coordinator.regenerateSummary(forMeetingID: session.id, using: fake)

        XCTAssertEqual(fake.prompts.count, 1, "the summariser must be asked exactly once")
        XCTAssertTrue(fake.prompts[0].contains("let's ship it"), "the prompt must be built from the stored transcript")
        let text = try XCTUnwrap(summary)
        // Plain text, no markdown: asking the model to drop hash marks and then
        // writing them into the wrapper ourselves would be a joke.
        XCTAssertTrue(text.contains("Dialogue"))
        XCTAssertTrue(text.contains("Raw transcript"))
        XCTAssertFalse(text.contains("##"), "our own wrapper must not add markdown either")
        XCTAssertTrue(text.contains("Shipping."))

        // And it must actually be written to summary.md, not just returned.
        let onDisk = try String(contentsOf: store.directory(for: session).appendingPathComponent("summary.md"), encoding: .utf8)
        XCTAssertEqual(onDisk, text)
    }

    /// Regenerating twice with two different fakes must fully overwrite
    /// `summary.md` with the second answer - a summary is a derived view,
    /// so a better model later replaces the old text outright.
    func testRegeneratingASecondTimeOverwritesThePreviousSummary() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try store.startSession(now: Date(timeIntervalSince1970: 1_700_002_000))
        try store.writeSegments(
            [makeSegment(meetingID: session.id, lane: .mic, ordinal: 0, speakerID: "You", startMs: 0, text: "one")],
            for: session.id
        )

        let coordinator = makeCoordinator(store: store, corrector: FakeSummarizer())

        let first = FakeSummarizer()
        first.answer = "first pass"
        _ = await coordinator.regenerateSummary(forMeetingID: session.id, using: first)

        let second = FakeSummarizer()
        second.answer = "second, better pass"
        let result = await coordinator.regenerateSummary(forMeetingID: session.id, using: second)

        let text = try XCTUnwrap(result)
        XCTAssertTrue(text.contains("second, better pass"))
        XCTAssertFalse(text.contains("first pass"))
    }

    // MARK: - 3. Speaker renaming rewrites the stored transcript

    /// Renaming must touch every segment of the named speaker, in every
    /// lane it appears in, and no segment of any other speaker.
    func testRenamingUpdatesOnlyTheNamedSpeakersSegments() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-rename-000001"

        let segments = [
            makeSegment(meetingID: meetingID, lane: .system, ordinal: 0, speakerID: "Speaker 1", startMs: 0, text: "hi"),
            makeSegment(meetingID: meetingID, lane: .system, ordinal: 1, speakerID: "Speaker 2", startMs: 1_000, text: "hey"),
            makeSegment(meetingID: meetingID, lane: .system, ordinal: 2, speakerID: "Speaker 1", startMs: 2_000, text: "how are you"),
            makeSegment(meetingID: meetingID, lane: .mic, ordinal: 0, speakerID: "You", startMs: 3_000, text: "good thanks")
        ]
        try store.writeSegments(segments, for: meetingID)

        let updated = try store.assignSpeaker("Speaker 1", toProfile: "profile-nadia", meetingID: meetingID)
        XCTAssertEqual(updated, 2, "exactly the two Speaker 1 segments must be updated")

        let read = store.transcript(for: meetingID)
        let byID = Dictionary(uniqueKeysWithValues: read.map { ($0.segmentID, $0) })

        XCTAssertEqual(byID[segments[0].segmentID]?.profileID, "profile-nadia")
        XCTAssertEqual(byID[segments[2].segmentID]?.profileID, "profile-nadia")
        // Every other speaker's segments must be left completely alone.
        XCTAssertNil(byID[segments[1].segmentID]?.profileID)
        XCTAssertNil(byID[segments[3].segmentID]?.profileID)
    }

    /// Assigning "Unknown" is how a rename is undone: it clears `profileID`
    /// back to nil for that speaker's segments, and nothing else changes.
    func testAssigningUnknownClearsProfileIDAgain() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-rename-000002"

        try store.writeSegments(
            [makeSegment(meetingID: meetingID, lane: .system, ordinal: 0, speakerID: "Speaker 1", startMs: 0, text: "hi")],
            for: meetingID
        )

        _ = try store.assignSpeaker("Speaker 1", toProfile: "profile-nadia", meetingID: meetingID)
        XCTAssertEqual(store.transcript(for: meetingID).first?.profileID, "profile-nadia")

        let cleared = try store.assignSpeaker("Speaker 1", toProfile: nil, meetingID: meetingID)
        XCTAssertEqual(cleared, 1)
        XCTAssertNil(store.transcript(for: meetingID).first?.profileID, "Unknown must clear profileID back to nil")
    }

    /// Renaming must never touch `text`, and must never change any
    /// `segmentID` - only `profileID` is rewritten.
    func testRenamingNeverTouchesTextOrSegmentIDs() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-rename-000003"

        let before = [
            makeSegment(meetingID: meetingID, lane: .system, ordinal: 0, speakerID: "Speaker 1", startMs: 0, text: "original words"),
            makeSegment(meetingID: meetingID, lane: .system, ordinal: 1, speakerID: "Speaker 2", startMs: 1_000, text: "other speaker")
        ]
        try store.writeSegments(before, for: meetingID)

        _ = try store.assignSpeaker("Speaker 1", toProfile: "profile-nadia", meetingID: meetingID)
        let after = store.transcript(for: meetingID)

        XCTAssertEqual(after.map(\.text).sorted(), before.map(\.text).sorted(), "text must never change")
        XCTAssertEqual(Set(after.map(\.segmentID)), Set(before.map(\.segmentID)), "segment ids must never change")
        // speakerID is deliberately left at its neutral diarizer label -
        // profileID carries the assigned identity, speakerID stays the
        // stable, content-independent provenance of which turn this was.
        XCTAssertEqual(after.first { $0.segmentID == before[0].segmentID }?.speakerID, "Speaker 1")
    }

    /// Renaming a speaker who has no segments in this meeting is a no-op:
    /// nothing is rewritten, and the count reported is 0.
    func testRenamingASpeakerWithNoSegmentsIsANoOp() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-rename-000004"
        try store.writeSegments(
            [makeSegment(meetingID: meetingID, lane: .system, ordinal: 0, speakerID: "Speaker 1", startMs: 0, text: "hi")],
            for: meetingID
        )

        let updated = try store.assignSpeaker("Speaker 9", toProfile: "profile-nobody", meetingID: meetingID)
        XCTAssertEqual(updated, 0)
        XCTAssertNil(store.transcript(for: meetingID).first?.profileID)
    }

    // MARK: - 4. Old meetings (recorded before segments existed)

    /// No `segments.jsonl` at all: `transcript(for:)` returns `[]`, and
    /// rendering from it returns nil rather than throwing or crashing.
    func testOldMeetingWithNoSegmentsFileReturnsEmptyTranscriptAndNilDialogue() {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-old-000001"

        XCTAssertEqual(store.transcript(for: meetingID), [])
        let dialogue = MeetingCoordinator.dialogue(
            forStoredSegments: store.transcript(for: meetingID), startedAt: Date(timeIntervalSince1970: 0)
        )
        XCTAssertNil(dialogue)
    }

    /// The defining case: a meeting recorded before segments existed has a
    /// manifest and an existing `summary.md`, but no `segments.jsonl`.
    /// Regenerating must return nil, must never call the summariser, and
    /// must leave the existing summary on disk byte-for-byte as it was.
    func testRegeneratingAnOldMeetingLeavesItsExistingSummaryUntouched() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try store.startSession(now: Date(timeIntervalSince1970: 1_600_000_000))
        let originalSummary = "# Meeting\n\nAn old summary from before segments existed.\n"
        _ = try store.writeSummary(originalSummary, session: session)
        // Deliberately: no writeSegments call for this meeting.

        let fake = FakeSummarizer()
        let coordinator = makeCoordinator(store: store, corrector: fake)

        let result = await coordinator.regenerateSummary(forMeetingID: session.id, using: fake)

        XCTAssertNil(result)
        XCTAssertTrue(fake.prompts.isEmpty, "an old meeting with no segments must never reach the summariser")
        let onDisk = try String(
            contentsOf: store.directory(for: session).appendingPathComponent("summary.md"), encoding: .utf8
        )
        XCTAssertEqual(onDisk, originalSummary, "the existing summary must be left exactly as it was")
    }

    /// Renaming a speaker in a meeting with no `segments.jsonl` at all must
    /// not throw and must report 0 segments updated.
    func testRenamingInAMeetingWithNoSegmentsFileIsSafeAndReportsZero() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let updated = try store.assignSpeaker("Speaker 1", toProfile: "profile-nadia", meetingID: "meeting-old-000002")
        XCTAssertEqual(updated, 0)
    }
}
