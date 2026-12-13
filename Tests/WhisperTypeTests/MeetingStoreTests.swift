import XCTest
@testable import AEDWhisper

final class MeetingStoreTests: XCTestCase {
    private func makeSegment(
        meetingID: String,
        lane: Lane = .system,
        ordinal: Int,
        chunkIndex: Int,
        startMs: Int,
        endMs: Int,
        text: String,
        profileID: String? = nil,
        textEdited: String? = nil
    ) -> MeetingSegment {
        MeetingSegment(
            segmentID: MeetingSegment.id(meetingID: meetingID, lane: lane, ordinal: ordinal),
            meetingID: meetingID,
            speakerID: lane == .mic ? "You" : "Speaker 1",
            profileID: profileID,
            startMs: startMs,
            endMs: endMs,
            text: text,
            textEdited: textEdited,
            language: "en",
            sttConfidence: 0.9,
            diarizationConfidence: 0.8,
            isPartial: false,
            lane: lane,
            chunkIndex: chunkIndex
        )
    }

    func testMeetingStoreWritesCrashSafeChunkAndTranscript() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(rootDirectory: root)
        let session = try store.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))
        let file = try store.makeChunkURL(session: session, index: 0)
        try Data(repeating: 0, count: 64).write(to: file)
        let chunk = try store.appendChunk(session: session, fileURL: file, startedAt: session.startedAt, endedAt: session.startedAt.addingTimeInterval(30))
        try store.appendTranscript(MeetingTranscript(chunkIndex: chunk.index, startedAt: chunk.startedAt, endedAt: chunk.endedAt, text: "Рішення"), session: session)
        XCTAssertEqual(store.transcripts(session: session).map(\.text), ["Рішення"])
        XCTAssertEqual(store.nextChunkIndex(session: session), 1)
    }

    // MARK: - Dual-lane capture (mic + system audio on one chunk clock)

    /// `MeetingChunk` carries exactly one `startedAt`/`endedAt` pair for both
    /// lanes of a chunk, not a pair per lane - so the two lanes sharing a
    /// clock is a structural fact of the manifest, not something that
    /// merely happens to hold today. This is the guarantee `MeetingRecorder`
    /// leans on: it starts the mic and the system tap from the same
    /// `startedAt` and records them under the same chunk index.
    func testAppendChunkSharesStartedAtAndEndedAtAcrossBothLanes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(rootDirectory: root)
        let session = try store.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))

        let micFile = try store.makeChunkURL(session: session, index: 0)
        try Data(repeating: 0, count: 64).write(to: micFile)
        let systemFile = try store.makeSystemChunkURL(session: session, index: 0)
        try Data(repeating: 0, count: 64).write(to: systemFile)

        let startedAt = session.startedAt.addingTimeInterval(60)
        let endedAt = startedAt.addingTimeInterval(30)
        let chunk = try store.appendChunk(
            session: session,
            fileURL: micFile,
            startedAt: startedAt,
            endedAt: endedAt,
            systemFileURL: systemFile
        )

        XCTAssertEqual(chunk.startedAt, startedAt)
        XCTAssertEqual(chunk.endedAt, endedAt)
        XCTAssertNotNil(chunk.systemFileName)
    }

    /// The two lanes of one chunk must live under distinct, obviously
    /// paired file names, and both must actually be recorded in the
    /// manifest.
    func testChunkFileNamesForTwoLanesAreDistinctAndBothRecorded() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(rootDirectory: root)
        let session = try store.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))

        let micURL = try store.makeChunkURL(session: session, index: 6)
        let systemURL = try store.makeSystemChunkURL(session: session, index: 6)
        XCTAssertNotEqual(micURL.lastPathComponent, systemURL.lastPathComponent)
        XCTAssertEqual(micURL.deletingLastPathComponent(), systemURL.deletingLastPathComponent())

        try Data(repeating: 1, count: 64).write(to: micURL)
        try Data(repeating: 2, count: 64).write(to: systemURL)

        let chunk = try store.appendChunk(
            session: session,
            fileURL: micURL,
            startedAt: session.startedAt,
            endedAt: session.startedAt.addingTimeInterval(30),
            systemFileURL: systemURL
        )

        XCTAssertNotEqual(chunk.fileName, chunk.systemFileName)
        XCTAssertEqual(chunk.fileName, "audio/\(micURL.lastPathComponent)")
        XCTAssertEqual(chunk.systemFileName, "audio/\(systemURL.lastPathComponent)")

        let root2 = store.directory(for: session)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root2.appendingPathComponent(chunk.fileName).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root2.appendingPathComponent(chunk.systemFileName!).path))
    }

    /// Mirrors exactly what `MeetingRecorder` does when
    /// `SystemAudioTap.probe()` is not `.available`: it still appends the
    /// mic chunk, just with no `systemFileURL`. The meeting must never fail
    /// to record because the second lane could not start, and the manifest
    /// must say plainly that this chunk is mic-only.
    func testAppendChunkWithoutSystemLaneReportsMicOnly() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(rootDirectory: root)
        let session = try store.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))

        let micURL = try store.makeChunkURL(session: session, index: 0)
        try Data(repeating: 0, count: 64).write(to: micURL)

        let chunk = try store.appendChunk(
            session: session,
            fileURL: micURL,
            startedAt: session.startedAt,
            endedAt: session.startedAt.addingTimeInterval(30)
        )

        XCTAssertNil(chunk.systemFileName)
        XCTAssertEqual(chunk.fileName, "audio/\(micURL.lastPathComponent)")
        XCTAssertEqual(store.nextChunkIndex(session: session), 1)
    }

    /// A manifest written before dual-lane capture existed has no
    /// `systemFileName` key anywhere in it. It must still decode cleanly -
    /// both through the actual `MeetingStore` read path used in production,
    /// and at the `MeetingManifest`/`MeetingChunk` model level - and every
    /// chunk in it must report as mic-only rather than throwing or
    /// crashing.
    func testOldManifestWithoutLaneFieldDecodesAndReportsMicOnly() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let legacyJSON = """
        {
          "channels" : 1,
          "chunks" : [
            {
              "endedAt" : "2026-01-01T00:00:30Z",
              "fileName" : "audio/0001.wav",
              "index" : 0,
              "startedAt" : "2026-01-01T00:00:00Z"
            }
          ],
          "sampleRate" : 16000,
          "session" : {
            "endedAt" : "2026-01-01T00:05:00Z",
            "id" : "meeting-legacy-fixture",
            "startedAt" : "2026-01-01T00:00:00Z"
          }
        }
        """

        // Model-level: decoding the real pre-existing JSON shape must not throw,
        // and the chunk it produces must report mic-only.
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest = try decoder.decode(MeetingManifest.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(manifest.chunks.count, 1)
        XCTAssertNil(manifest.chunks[0].systemFileName)
        XCTAssertEqual(manifest.chunks[0].fileName, "audio/0001.wav")

        // Integration-level: the same JSON, on disk, read through the real
        // MeetingStore that a running app would use.
        let store = MeetingStore(rootDirectory: root)
        let session = MeetingSession(id: "meeting-legacy-fixture", startedAt: Date(timeIntervalSince1970: 1_700_000_000), endedAt: nil)
        let meetingDirectory = store.directory(for: session)
        let audioDirectory = meetingDirectory.appendingPathComponent("audio", isDirectory: true)
        try FileManager.default.createDirectory(at: audioDirectory, withIntermediateDirectories: true)
        try Data(repeating: 0, count: 64).write(to: audioDirectory.appendingPathComponent("0001.wav"))
        try Data(legacyJSON.utf8).write(to: meetingDirectory.appendingPathComponent("manifest.json"))

        // If the decode threw, `nextChunkIndex` would silently fall back to 0 -
        // asserting 1 here only holds if the legacy manifest actually decoded.
        XCTAssertEqual(store.nextChunkIndex(session: session), 1)
        XCTAssertEqual(store.chunkURLs(session: session).map(\.lastPathComponent), ["0001.wav"])
    }

    // MARK: - Generated segment replacement keeps human fields source-safe

    func testReplaceSegmentsTransfersHumanFieldsByExactSourceAfterEarlierChunkDisappears() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(rootDirectory: root)
        let meetingID = "meeting-source-shift"

        let droppedEarlierChunk = makeSegment(
            meetingID: meetingID,
            ordinal: 0,
            chunkIndex: 0,
            startMs: 0,
            endMs: 1_000,
            text: "dropped"
        )
        let editedLaterChunk = makeSegment(
            meetingID: meetingID,
            ordinal: 1,
            chunkIndex: 1,
            startMs: 1_000,
            endMs: 2_000,
            text: "later raw",
            profileID: "profile-later",
            textEdited: "later human edit"
        )
        try store.writeSegments([droppedEarlierChunk, editedLaterChunk], for: meetingID)

        // The earlier chunk disappeared during regeneration, so the same
        // source now receives ordinal 0 instead of ordinal 1.
        let regeneratedLaterChunk = makeSegment(
            meetingID: meetingID,
            ordinal: 0,
            chunkIndex: 1,
            startMs: 1_000,
            endMs: 2_000,
            text: "later regenerated"
        )
        try store.replaceSegments([regeneratedLaterChunk], for: meetingID)

        let stored = try XCTUnwrap(store.readSegments(for: meetingID).first)
        XCTAssertEqual(stored.segmentID, regeneratedLaterChunk.segmentID)
        XCTAssertEqual(stored.profileID, "profile-later")
        XCTAssertEqual(stored.textEdited, "later human edit")
    }

    func testReplaceSegmentsRejectsLaterOrdinalCollisionAfterEarlierChunkDisappearsAndPreservesFileBytes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(rootDirectory: root)
        let meetingID = "meeting-ambiguous-collision"

        let sourceWithoutHumanFields = makeSegment(
            meetingID: meetingID,
            ordinal: 0,
            chunkIndex: 0,
            startMs: 0,
            endMs: 1_000,
            text: "first source"
        )
        let humanSource = makeSegment(
            meetingID: meetingID,
            ordinal: 1,
            chunkIndex: 1,
            startMs: 1_000,
            endMs: 2_000,
            text: "second source",
            profileID: "profile-second",
            textEdited: "second human edit"
        )
        let trailingSource = makeSegment(
            meetingID: meetingID,
            ordinal: 2,
            chunkIndex: 2,
            startMs: 2_000,
            endMs: 3_000,
            text: "third source"
        )
        try store.writeSegments([sourceWithoutHumanFields, humanSource, trailingSource], for: meetingID)

        let segmentsURL = store.directory(forMeetingID: meetingID).appendingPathComponent("segments.jsonl")
        let before = try Data(contentsOf: segmentsURL)

        // The first source disappeared during regeneration. The second source
        // shifts to ordinal 0, while the third source shifts to ordinal 1 and
        // collides with the old human-edited id. The latter is ambiguous even
        // though the former has an exact source match.
        let regeneratedHumanSource = makeSegment(
            meetingID: meetingID,
            ordinal: 0,
            chunkIndex: 1,
            startMs: 1_000,
            endMs: 2_000,
            text: "re-decoded second source"
        )
        let ambiguousTrailingSource = makeSegment(
            meetingID: meetingID,
            ordinal: 1,
            chunkIndex: 2,
            startMs: 2_000,
            endMs: 3_000,
            text: "re-decoded third source"
        )
        XCTAssertThrowsError(try store.replaceSegments([regeneratedHumanSource, ambiguousTrailingSource], for: meetingID))
        XCTAssertEqual(try Data(contentsOf: segmentsURL), before)
        XCTAssertEqual(store.readSegments(for: meetingID), [sourceWithoutHumanFields, humanSource, trailingSource])
    }

    func testOverwriteSegmentsRemainsAnIntentionalExactReplacement() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(rootDirectory: root)
        let meetingID = "meeting-intentional-overwrite"

        let original = makeSegment(
            meetingID: meetingID,
            ordinal: 0,
            chunkIndex: 0,
            startMs: 0,
            endMs: 1_000,
            text: "original",
            profileID: "profile-original",
            textEdited: "original human edit"
        )
        try store.writeSegments([original], for: meetingID)

        let replacement = makeSegment(
            meetingID: meetingID,
            ordinal: 0,
            chunkIndex: 0,
            startMs: 0,
            endMs: 1_000,
            text: "replacement"
        )
        try store.overwriteSegments([replacement], for: meetingID)

        let stored = try XCTUnwrap(store.readSegments(for: meetingID).first)
        XCTAssertEqual(stored.text, "replacement")
        XCTAssertNil(stored.profileID)
        XCTAssertNil(stored.textEdited)
    }

    // MARK: - Open-chunk placeholders (`beginChunk` / `discardOpenChunk`)

    /// `beginChunk` registers the chunk before it has real audio;
    /// `appendChunk` closing the same file must finalize that same
    /// placeholder in place, never append a second entry for it - the
    /// whole point being that a crash between the two still leaves exactly
    /// one manifest entry on record, not zero and not a duplicate once the
    /// meeting finishes normally.
    func testBeginChunkPlaceholderIsFinalizedInPlaceByAppendChunk() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(rootDirectory: root)
        let session = try store.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))

        let micURL = try store.makeChunkURL(session: session, index: 0)
        try Data(repeating: 0, count: 64).write(to: micURL)
        let startedAt = session.startedAt.addingTimeInterval(10)

        let opened = try store.beginChunk(session: session, fileURL: micURL, startedAt: startedAt)
        XCTAssertTrue(opened.isOpenPlaceholder)
        XCTAssertEqual(store.chunks(session: session).count, 1)

        let endedAt = startedAt.addingTimeInterval(30)
        let closed = try store.appendChunk(session: session, fileURL: micURL, startedAt: startedAt, endedAt: endedAt)
        XCTAssertFalse(closed.isOpenPlaceholder)
        XCTAssertEqual(closed.index, 0)
        XCTAssertEqual(closed.endedAt, endedAt)

        // Exactly one chunk on record - the placeholder was replaced, not
        // duplicated - and the next chunk still gets index 1.
        XCTAssertEqual(store.chunks(session: session).count, 1)
        XCTAssertEqual(store.nextChunkIndex(session: session), 1)
    }

    /// A chunk that opened (`beginChunk`) but turned out to hold no audio
    /// must not leave a manifest entry citing a file that no longer
    /// exists - `discardOpenChunk` is `MeetingRecorder.finishChunk()`'s own
    /// discard path removing exactly that placeholder.
    func testDiscardOpenChunkRemovesItsOwnPlaceholderOnly() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(rootDirectory: root)
        let session = try store.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))

        let emptyURL = try store.makeChunkURL(session: session, index: 0)
        try Data(repeating: 0, count: 64).write(to: emptyURL)
        try store.beginChunk(session: session, fileURL: emptyURL, startedAt: session.startedAt)
        try FileManager.default.removeItem(at: emptyURL)

        try store.discardOpenChunk(session: session, fileURL: emptyURL)
        XCTAssertEqual(store.chunks(session: session), [])
        XCTAssertEqual(store.nextChunkIndex(session: session), 0)

        // A no-op when the last chunk is not this file's own placeholder.
        let otherURL = try store.makeChunkURL(session: session, index: 0)
        try Data(repeating: 0, count: 64).write(to: otherURL)
        _ = try store.appendChunk(session: session, fileURL: otherURL, startedAt: session.startedAt, endedAt: session.startedAt.addingTimeInterval(30))
        try store.discardOpenChunk(session: session, fileURL: emptyURL)
        XCTAssertEqual(store.chunks(session: session).count, 1)
    }
}
