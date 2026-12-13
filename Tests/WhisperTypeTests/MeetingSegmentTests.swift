import XCTest
@testable import AEDWhisper

final class MeetingSegmentTests: XCTestCase {
    private func makeSegment(
        meetingID: String,
        lane: Lane,
        ordinal: Int,
        speakerID: String,
        text: String,
        textEdited: String? = nil,
        language: String? = "uk",
        sttConfidence: Double? = 0.91,
        diarizationConfidence: Double? = 0.77
    ) -> MeetingSegment {
        MeetingSegment(
            segmentID: MeetingSegment.id(meetingID: meetingID, lane: lane, ordinal: ordinal),
            meetingID: meetingID,
            speakerID: speakerID,
            profileID: nil,
            startMs: ordinal * 1_000,
            endMs: ordinal * 1_000 + 500,
            text: text,
            textEdited: textEdited,
            language: language,
            sttConfidence: sttConfidence,
            diarizationConfidence: diarizationConfidence,
            isPartial: false,
            lane: lane,
            chunkIndex: ordinal
        )
    }

    private func makeStore() -> (MeetingStore, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-segments-\(UUID().uuidString)", isDirectory: true)
        return (MeetingStore(rootDirectory: root), root)
    }

    func testRoundTripPreservesAllFieldsIncludingNils() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-2026-08-28-000001"

        let segments = [
            makeSegment(meetingID: meetingID, lane: .mic, ordinal: 0, speakerID: "You", text: "Привіт"),
            makeSegment(
                meetingID: meetingID,
                lane: .system,
                ordinal: 0,
                speakerID: "Speaker 1",
                text: "Hello",
                language: nil,
                sttConfidence: nil,
                diarizationConfidence: nil
            )
        ]

        try store.writeSegments(segments, for: meetingID)
        let read = store.readSegments(for: meetingID)

        XCTAssertEqual(read.count, 2)
        XCTAssertEqual(read, segments)
        // Explicitly confirm nils survived the round trip rather than being
        // coerced into some default.
        XCTAssertNil(read[1].language)
        XCTAssertNil(read[1].sttConfidence)
        XCTAssertNil(read[1].diarizationConfidence)
        XCTAssertNil(read[1].profileID)
    }

    func testIdsAreStableAndUniqueAndUnaffectedByEditing() {
        let meetingID = "meeting-2026-08-28-000002"
        let idA = MeetingSegment.id(meetingID: meetingID, lane: .mic, ordinal: 3)
        let idB = MeetingSegment.id(meetingID: meetingID, lane: .mic, ordinal: 3)
        XCTAssertEqual(idA, idB, "same (meeting, lane, ordinal) must yield the same id")

        let idSystem = MeetingSegment.id(meetingID: meetingID, lane: .system, ordinal: 3)
        XCTAssertNotEqual(idA, idSystem, "different lanes must yield different ids")

        let idNextOrdinal = MeetingSegment.id(meetingID: meetingID, lane: .mic, ordinal: 4)
        XCTAssertNotEqual(idA, idNextOrdinal, "different ordinals must yield different ids")

        var segment = makeSegment(meetingID: meetingID, lane: .mic, ordinal: 3, speakerID: "You", text: "original")
        let idBeforeEdit = segment.segmentID
        segment.textEdited = "corrected text"
        XCTAssertEqual(segment.segmentID, idBeforeEdit, "editing text_edited must not change segment_id")
    }

    func testDisplayTextPrefersEditFallsBackToOriginal() {
        let meetingID = "meeting-2026-08-28-000003"
        var segment = makeSegment(meetingID: meetingID, lane: .mic, ordinal: 0, speakerID: "You", text: "raw text")
        XCTAssertEqual(segment.displayText, "raw text")

        segment.textEdited = "human corrected"
        XCTAssertEqual(segment.displayText, "human corrected")

        segment.textEdited = nil
        XCTAssertEqual(segment.displayText, "raw text")
    }

    func testReadingMeetingWithNoSegmentsFileReturnsEmptyWithoutThrowing() {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-2026-08-28-000004"
        // Note: no writeSegments call, no directory created at all.
        XCTAssertEqual(store.readSegments(for: meetingID), [])
    }

    func testOldFormatMeetingDirectoryStillReadsManifestAsBefore() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let session = try store.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))
        let file = try store.makeChunkURL(session: session, index: 0)
        try Data(repeating: 0, count: 32).write(to: file)
        let chunk = try store.appendChunk(session: session, fileURL: file, startedAt: session.startedAt, endedAt: session.startedAt.addingTimeInterval(10))
        try store.appendTranscript(
            MeetingTranscript(chunkIndex: chunk.index, startedAt: chunk.startedAt, endedAt: chunk.endedAt, text: "стара розшифровка"),
            session: session
        )

        // No segments.jsonl was ever written for this meeting.
        XCTAssertEqual(store.readSegments(for: session.id), [])
        // The old manifest/transcript path is completely unaffected.
        XCTAssertEqual(store.transcripts(session: session).map(\.text), ["стара розшифровка"])
        XCTAssertEqual(store.nextChunkIndex(session: session), 1)
    }

    func testAppendingTwiceResultsInUnionInOrder() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-2026-08-28-000005"

        let firstBatch = [
            makeSegment(meetingID: meetingID, lane: .mic, ordinal: 0, speakerID: "You", text: "one"),
            makeSegment(meetingID: meetingID, lane: .mic, ordinal: 1, speakerID: "You", text: "two")
        ]
        let secondBatch = [
            makeSegment(meetingID: meetingID, lane: .system, ordinal: 0, speakerID: "Speaker 1", text: "three"),
            makeSegment(meetingID: meetingID, lane: .mic, ordinal: 2, speakerID: "You", text: "four")
        ]

        try store.writeSegments(firstBatch, for: meetingID)
        try store.writeSegments(secondBatch, for: meetingID)

        let read = store.readSegments(for: meetingID)
        XCTAssertEqual(read.map(\.text), ["one", "two", "three", "four"])
        XCTAssertEqual(read, firstBatch + secondBatch)
    }

    /// A truncated write during a crash leaves a half-line behind. The good
    /// segments must still come back, and the bad one must not take them with
    /// it - silently losing speech is the one failure this store cannot have.
    func testATruncatedLineDoesNotTakeTheGoodSegmentsWithIt() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting_truncated"
        let good = [
            makeSegment(meetingID: meetingID, lane: .mic, ordinal: 0, speakerID: "You", text: "first"),
            makeSegment(meetingID: meetingID, lane: .mic, ordinal: 1, speakerID: "You", text: "second"),
        ]
        try store.writeSegments(good, for: meetingID)

        let url = store.directory(forMeetingID: meetingID)
            .appendingPathComponent("segments.jsonl")
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"segment_id":"meeting_trunc"#.utf8))
        try handle.close()

        let read = store.readSegments(for: meetingID)
        XCTAssertEqual(read.map(\.text), ["first", "second"])
    }
}
