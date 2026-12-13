import XCTest
@testable import AEDWhisper

/// `MeetingBrowser` is a read-only view over `MeetingStore`: the meeting
/// list, one meeting's transcript, and - the interesting part - mapping a
/// segment's meeting-relative `startMs` back to the actual per-chunk audio
/// file and offset it lives at. Every test here uses a real `MeetingStore`
/// rooted in a scratch directory, never `~/Library/Application Support/AED
/// Whisper`.
final class MeetingBrowserTests: XCTestCase {

    // MARK: - Fixtures

    private func makeStore() -> (MeetingStore, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("meeting-browser-\(UUID().uuidString)", isDirectory: true)
        return (MeetingStore(rootDirectory: root), root)
    }

    /// Writes a mic chunk (and, if `systemLane` is true, its paired
    /// system-lane file) covering `[offsetSeconds, offsetSeconds + duration)`
    /// of the meeting, and records it in the manifest. Content is never read
    /// by anything under test - `audioLocation` only checks the file exists -
    /// so a single dummy byte is enough.
    @discardableResult
    private func appendChunk(
        store: MeetingStore,
        session: MeetingSession,
        index: Int,
        offsetSeconds: TimeInterval,
        duration: TimeInterval,
        systemLane: Bool
    ) throws -> MeetingChunk {
        let micURL = try store.makeChunkURL(session: session, index: index)
        try Data([0]).write(to: micURL)
        var systemURL: URL?
        if systemLane {
            let url = try store.makeSystemChunkURL(session: session, index: index)
            try Data([0]).write(to: url)
            systemURL = url
        }
        return try store.appendChunk(
            session: session,
            fileURL: micURL,
            startedAt: session.startedAt.addingTimeInterval(offsetSeconds),
            endedAt: session.startedAt.addingTimeInterval(offsetSeconds + duration),
            systemFileURL: systemURL
        )
    }

    private func makeSegment(
        meetingID: String,
        lane: Lane,
        speakerID: String = "You",
        startMs: Int,
        endMs: Int? = nil,
        chunkIndex: Int = 0,
        ordinal: Int = 0
    ) -> MeetingSegment {
        MeetingSegment(
            segmentID: MeetingSegment.id(meetingID: meetingID, lane: lane, ordinal: ordinal),
            meetingID: meetingID,
            speakerID: speakerID,
            profileID: nil,
            startMs: startMs,
            endMs: endMs ?? startMs + 1000,
            text: "hello",
            textEdited: nil,
            language: "en",
            sttConfidence: nil,
            diarizationConfidence: nil,
            isPartial: false,
            lane: lane,
            chunkIndex: chunkIndex
        )
    }

    // MARK: - meetings()

    func testMeetingsListedNewestFirst() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let older = try store.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))
        let newer = try store.startSession(now: Date(timeIntervalSince1970: 1_700_100_000))

        let browser = MeetingBrowser(store: store)
        let ids = browser.meetings().map(\.meetingID)

        XCTAssertEqual(ids, [newer.id, older.id])
    }

    func testMeetingRowReportsSegmentAndSpeakerCountsAndFlags() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let session = try store.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))
        try appendChunk(store: store, session: session, index: 0, offsetSeconds: 0, duration: 30, systemLane: true)
        _ = try store.finish(session: session, now: session.startedAt.addingTimeInterval(90))

        let segments = [
            makeSegment(meetingID: session.id, lane: .mic, speakerID: "You", startMs: 1_000, ordinal: 0),
            makeSegment(meetingID: session.id, lane: .system, speakerID: "Speaker 1", startMs: 2_000, ordinal: 0),
            makeSegment(meetingID: session.id, lane: .system, speakerID: "Speaker 2", startMs: 3_000, ordinal: 1)
        ]
        try store.writeSegments(segments, for: session.id)
        _ = try store.writeSummary("notes", session: session)

        let browser = MeetingBrowser(store: store)
        let rows = browser.meetings()
        XCTAssertEqual(rows.count, 1)
        let row = try XCTUnwrap(rows.first)

        XCTAssertEqual(row.meetingID, session.id)
        XCTAssertEqual(row.startedAt, session.startedAt)
        XCTAssertEqual(row.duration, 90, accuracy: 0.001)
        XCTAssertEqual(row.segmentCount, 3)
        XCTAssertEqual(row.speakerCount, 3) // You, Speaker 1, Speaker 2
        XCTAssertTrue(row.hasSummary)
        XCTAssertTrue(row.hasSystemLane)
    }

    func testEmptyMeetingIsEmptyNotCrash() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let session = try store.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))
        let browser = MeetingBrowser(store: store)

        XCTAssertEqual(browser.transcript(for: session.id), [])

        let rows = browser.meetings()
        XCTAssertEqual(rows.count, 1)
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row.segmentCount, 0)
        XCTAssertEqual(row.speakerCount, 0)
        XCTAssertFalse(row.hasSummary)
        XCTAssertFalse(row.hasSystemLane)
    }

    // MARK: - audioLocation(for:meetingID:)

    func testAudioLocationInFirstChunk() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let session = try store.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))
        let chunk0 = try appendChunk(store: store, session: session, index: 0, offsetSeconds: 0, duration: 30, systemLane: false)

        let segment = makeSegment(meetingID: session.id, lane: .mic, startMs: 5_000)
        let browser = MeetingBrowser(store: store)
        let location = try XCTUnwrap(browser.audioLocation(for: segment, meetingID: session.id))

        XCTAssertEqual(location.url.lastPathComponent, URL(fileURLWithPath: chunk0.fileName).lastPathComponent)
        XCTAssertEqual(location.offsetSeconds, 5.0, accuracy: 0.001)
    }

    func testAudioLocationInLaterChunk() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let session = try store.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))
        for index in 0..<5 {
            try appendChunk(
                store: store, session: session, index: index,
                offsetSeconds: Double(index) * 30, duration: 30, systemLane: false
            )
        }
        // A sixth chunk after it, so chunk index 3 is a genuine middle chunk,
        // not just "whichever one happens to be last".
        try appendChunk(
            store: store, session: session, index: 5,
            offsetSeconds: 150, duration: 30, systemLane: false
        )
        // Segment lands 5s into chunk index 3 (window [90_000, 120_000)).
        let segment = makeSegment(meetingID: session.id, lane: .mic, startMs: 95_000)
        let browser = MeetingBrowser(store: store)
        let location = try XCTUnwrap(browser.audioLocation(for: segment, meetingID: session.id))

        XCTAssertEqual(location.url.lastPathComponent, "0004.wav") // index 3 -> "%04d" with +1
        XCTAssertEqual(location.offsetSeconds, 5.0, accuracy: 0.001)
    }

    func testAudioLocationExactlyOnChunkBoundaryResolvesToLaterChunk() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let session = try store.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))
        try appendChunk(store: store, session: session, index: 0, offsetSeconds: 0, duration: 30, systemLane: false)
        let chunk1 = try appendChunk(store: store, session: session, index: 1, offsetSeconds: 30, duration: 30, systemLane: false)

        // startMs sits exactly at chunk 0's end / chunk 1's start.
        let segment = makeSegment(meetingID: session.id, lane: .mic, startMs: 30_000)
        let browser = MeetingBrowser(store: store)
        let location = try XCTUnwrap(browser.audioLocation(for: segment, meetingID: session.id))

        XCTAssertEqual(location.url.lastPathComponent, URL(fileURLWithPath: chunk1.fileName).lastPathComponent)
        XCTAssertEqual(location.offsetSeconds, 0.0, accuracy: 0.001)
    }

    func testAudioLocationResolvesMicLaneToMicFileAndSystemLaneToSystemFile() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let session = try store.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))
        let chunk = try appendChunk(store: store, session: session, index: 0, offsetSeconds: 0, duration: 30, systemLane: true)

        let micSegment = makeSegment(meetingID: session.id, lane: .mic, startMs: 10_000)
        let systemSegment = makeSegment(meetingID: session.id, lane: .system, speakerID: "Speaker 1", startMs: 12_000)

        let browser = MeetingBrowser(store: store)
        let micLocation = try XCTUnwrap(browser.audioLocation(for: micSegment, meetingID: session.id))
        let systemLocation = try XCTUnwrap(browser.audioLocation(for: systemSegment, meetingID: session.id))

        let systemFileName = try XCTUnwrap(chunk.systemFileName)
        XCTAssertEqual(micLocation.url.lastPathComponent, URL(fileURLWithPath: chunk.fileName).lastPathComponent)
        XCTAssertEqual(systemLocation.url.lastPathComponent, URL(fileURLWithPath: systemFileName).lastPathComponent)
        XCTAssertNotEqual(micLocation.url.lastPathComponent, systemLocation.url.lastPathComponent)
        XCTAssertEqual(micLocation.offsetSeconds, 10.0, accuracy: 0.001)
        XCTAssertEqual(systemLocation.offsetSeconds, 12.0, accuracy: 0.001)
    }

    func testAudioLocationReturnsNilWhenChunkFileIsMissing() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let session = try store.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))
        let chunk = try appendChunk(store: store, session: session, index: 0, offsetSeconds: 0, duration: 30, systemLane: false)

        // The manifest still lists the chunk, but its audio file is gone -
        // pruned, or never survived a crash.
        let fileURL = store.directory(forMeetingID: session.id).appendingPathComponent(chunk.fileName)
        try FileManager.default.removeItem(at: fileURL)

        let segment = makeSegment(meetingID: session.id, lane: .mic, startMs: 5_000)
        let browser = MeetingBrowser(store: store)

        XCTAssertNil(browser.audioLocation(for: segment, meetingID: session.id))
    }

    func testAudioLocationReturnsNilForUnknownMeeting() {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let browser = MeetingBrowser(store: store)
        let segment = makeSegment(meetingID: "meeting-does-not-exist", lane: .mic, startMs: 0)
        XCTAssertNil(browser.audioLocation(for: segment, meetingID: "meeting-does-not-exist"))
    }
}
