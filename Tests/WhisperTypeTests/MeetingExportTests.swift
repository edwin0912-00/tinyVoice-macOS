import XCTest
@testable import AEDWhisper

/// `MeetingExport` renders one stored meeting into Markdown, JSON, SRT, and
/// VTT. Every test here uses a real `MeetingStore` rooted in a scratch
/// directory, never `~/Library/Application Support/AED Whisper`, and a
/// `SpeakerDirectory` built in memory rather than loaded from disk, so
/// nothing here ever touches the real speakers file either.
final class MeetingExportTests: XCTestCase {

    // MARK: - Fixtures

    private func makeStore() -> (MeetingStore, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("meeting-export-\(UUID().uuidString)", isDirectory: true)
        return (MeetingStore(rootDirectory: root), root)
    }

    private func makeSegment(
        meetingID: String,
        lane: Lane,
        speakerID: String,
        profileID: String? = nil,
        startMs: Int,
        endMs: Int,
        text: String,
        textEdited: String? = nil,
        ordinal: Int = 0
    ) -> MeetingSegment {
        MeetingSegment(
            segmentID: MeetingSegment.id(meetingID: meetingID, lane: lane, ordinal: ordinal),
            meetingID: meetingID,
            speakerID: speakerID,
            profileID: profileID,
            startMs: startMs,
            endMs: endMs,
            text: text,
            textEdited: textEdited,
            language: "en",
            sttConfidence: nil,
            diarizationConfidence: nil,
            isPartial: false,
            lane: lane,
            chunkIndex: 0
        )
    }

    private func namedDirectory(id: String, name: String) -> SpeakerDirectory {
        var directory = SpeakerDirectory()
        directory.speakers = [
            SpeakerDirectory.Speaker(
                id: id,
                name: name,
                embedding: [],
                firstHeard: Date(timeIntervalSince1970: 0),
                lastHeard: Date(timeIntervalSince1970: 0),
                totalSeconds: 0,
                sampleFile: nil
            )
        ]
        return directory
    }

    // MARK: - meetingNotFound

    func testExportThrowsForUnknownMeeting() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let export = MeetingExport(store: store, directory: SpeakerDirectory())

        XCTAssertThrowsError(try export.exportText(meetingID: "meeting-does-not-exist", as: .markdown)) { error in
            XCTAssertEqual(error as? MeetingExportError, .meetingNotFound("meeting-does-not-exist"))
        }
    }

    // MARK: - Empty meeting

    func testEmptyMeetingExportsValidButEmptyFilesForEveryFormat() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try store.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))
        _ = try store.finish(session: session, now: session.startedAt.addingTimeInterval(42))
        let export = MeetingExport(store: store, directory: SpeakerDirectory())

        let markdown = try export.exportText(meetingID: session.id, as: .markdown)
        XCTAssertTrue(markdown.contains("# Meeting"))
        XCTAssertTrue(markdown.contains("Duration: 00:00:42"))
        XCTAssertTrue(markdown.contains("_No dialogue recorded._"))

        let json = try export.exportText(meetingID: session.id, as: .json)
        let envelope = try JSONDecoder.meetingExport.decode(MeetingExport.Envelope.self, from: Data(json.utf8))
        XCTAssertEqual(envelope.segments, [])
        XCTAssertEqual(envelope.speakers, [])
        XCTAssertEqual(envelope.meetingID, session.id)

        let srt = try export.exportText(meetingID: session.id, as: .srt)
        XCTAssertEqual(srt, "")

        let vtt = try export.exportText(meetingID: session.id, as: .vtt)
        XCTAssertEqual(vtt, "WEBVTT\n")
    }

    // MARK: - Markdown

    func testMarkdownResolvesProfileNameAndFallsBackToNeutralLabel() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try store.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))
        _ = try store.finish(session: session, now: session.startedAt.addingTimeInterval(120))

        let segments = [
            makeSegment(meetingID: session.id, lane: .mic, speakerID: "You", startMs: 0, endMs: 2_000, text: "hi there", ordinal: 0),
            makeSegment(
                meetingID: session.id, lane: .system, speakerID: "Speaker 1", profileID: "p1",
                startMs: 65_000, endMs: 68_000, text: "raw", textEdited: "edited reply", ordinal: 0
            ),
            makeSegment(meetingID: session.id, lane: .system, speakerID: "Speaker 2", startMs: 70_000, endMs: 72_000, text: "unnamed voice", ordinal: 1)
        ]
        try store.writeSegments(segments, for: session.id)

        let export = MeetingExport(store: store, directory: namedDirectory(id: "p1", name: "Nadia"))
        let markdown = try export.exportText(meetingID: session.id, as: .markdown)

        XCTAssertTrue(markdown.contains("Duration: 00:02:00"))
        XCTAssertTrue(markdown.contains("[00:00] You: hi there"))
        // Resolved via profileID -> name.
        XCTAssertTrue(markdown.contains("[01:05] Nadia: edited reply"))
        // Uses displayText: the raw "raw" text must not appear on its own line.
        XCTAssertFalse(markdown.contains("Nadia: raw"))
        // No profileID resolves -> neutral speakerID label.
        XCTAssertTrue(markdown.contains("[01:10] Speaker 2: unnamed voice"))
    }

    // MARK: - JSON round-trip

    func testJSONRoundTripsSegmentsExactly() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try store.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))
        _ = try store.finish(session: session, now: session.startedAt.addingTimeInterval(10))

        let segments = [
            makeSegment(meetingID: session.id, lane: .mic, speakerID: "You", startMs: 0, endMs: 1_000, text: "one", ordinal: 0),
            makeSegment(
                meetingID: session.id, lane: .system, speakerID: "Speaker 1", profileID: "p1",
                startMs: 1_500, endMs: 3_000, text: "two", textEdited: "two edited", ordinal: 0
            )
        ]
        try store.writeSegments(segments, for: session.id)

        let export = MeetingExport(store: store, directory: namedDirectory(id: "p1", name: "Nadia"))
        let json = try export.exportText(meetingID: session.id, as: .json)

        let decoded = try JSONDecoder.meetingExport.decode(MeetingExport.Envelope.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.segments, store.transcript(for: session.id))
        XCTAssertEqual(decoded.meetingID, session.id)
        XCTAssertEqual(decoded.startedAt, session.startedAt)
        XCTAssertEqual(decoded.durationSeconds, 10, accuracy: 0.001)
        XCTAssertEqual(decoded.speakers.map(\.speakerID), ["You", "Speaker 1"])
        XCTAssertEqual(decoded.speakers.map(\.displayName), ["You", "Nadia"])

        // Also prove the raw `[MeetingSegment]` array decodes on its own,
        // exactly as the objective's API contract requires.
        struct SegmentsOnly: Decodable { let segments: [MeetingSegment] }
        let segmentsOnly = try JSONDecoder.meetingExport.decode(SegmentsOnly.self, from: Data(json.utf8))
        XCTAssertEqual(segmentsOnly.segments, store.transcript(for: session.id))
    }

    // MARK: - SRT / VTT structure and the duration check

    func testSRTLastCueEndEqualsMeetingDuration() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try store.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))
        // Duration is exactly 90.5s -> 90_500 ms, deliberately not aligned to
        // any chunk boundary, so a wrong time base (e.g. one derived from
        // chunk index instead of the segment's own startMs/endMs) would show
        // up as a mismatch here.
        _ = try store.finish(session: session, now: session.startedAt.addingTimeInterval(90.5))

        let segments = [
            makeSegment(meetingID: session.id, lane: .mic, speakerID: "You", startMs: 0, endMs: 2_000, text: "first", ordinal: 0),
            makeSegment(meetingID: session.id, lane: .mic, speakerID: "You", startMs: 88_000, endMs: 90_500, text: "last word", ordinal: 1)
        ]
        try store.writeSegments(segments, for: session.id)

        let export = MeetingExport(store: store, directory: SpeakerDirectory())
        let srt = try export.exportText(meetingID: session.id, as: .srt)
        let cues = parseSRT(srt)
        XCTAssertEqual(cues.count, 2)
        XCTAssertEqual(cues.last?.endMs, 90_500)
        XCTAssertEqual(cues.last?.endTimestamp, "00:01:30,500")
    }

    func testVTTLastCueEndEqualsMeetingDuration() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try store.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))
        _ = try store.finish(session: session, now: session.startedAt.addingTimeInterval(90.5))

        let segments = [
            makeSegment(meetingID: session.id, lane: .mic, speakerID: "You", startMs: 0, endMs: 2_000, text: "first", ordinal: 0),
            makeSegment(meetingID: session.id, lane: .mic, speakerID: "You", startMs: 88_000, endMs: 90_500, text: "last word", ordinal: 1)
        ]
        try store.writeSegments(segments, for: session.id)

        let export = MeetingExport(store: store, directory: SpeakerDirectory())
        let vtt = try export.exportText(meetingID: session.id, as: .vtt)
        XCTAssertTrue(vtt.hasPrefix("WEBVTT\n"))
        let cues = parseVTT(vtt)
        XCTAssertEqual(cues.count, 2)
        XCTAssertEqual(cues.last?.endMs, 90_500)
        XCTAssertEqual(cues.last?.endTimestamp, "00:01:30.500")
    }

    func testSRTUsesCommaAndVTTUsesPeriodForTheSameTimestamp() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try store.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))
        _ = try store.finish(session: session, now: session.startedAt.addingTimeInterval(5))
        try store.writeSegments(
            [makeSegment(meetingID: session.id, lane: .mic, speakerID: "You", startMs: 1_234, endMs: 4_321, text: "hello")],
            for: session.id
        )

        let export = MeetingExport(store: store, directory: SpeakerDirectory())
        let srt = try export.exportText(meetingID: session.id, as: .srt)
        let vtt = try export.exportText(meetingID: session.id, as: .vtt)

        XCTAssertTrue(srt.contains("00:00:01,234 --> 00:00:04,321"))
        XCTAssertTrue(vtt.contains("00:00:01.234 --> 00:00:04.321"))
        XCTAssertFalse(srt.contains("."), "SRT must use a comma, never a period, in its timestamps")
    }

    func testSRTCuesAreNumberedAndBlankLineSeparated() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try store.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))
        _ = try store.finish(session: session, now: session.startedAt.addingTimeInterval(10))
        try store.writeSegments(
            [
                makeSegment(meetingID: session.id, lane: .mic, speakerID: "You", startMs: 0, endMs: 1_000, text: "a", ordinal: 0),
                makeSegment(meetingID: session.id, lane: .mic, speakerID: "You", startMs: 1_000, endMs: 2_000, text: "b", ordinal: 1)
            ],
            for: session.id
        )

        let export = MeetingExport(store: store, directory: SpeakerDirectory())
        let srt = try export.exportText(meetingID: session.id, as: .srt)
        let blocks = srt.components(separatedBy: "\n\n")
        XCTAssertEqual(blocks.count, 2)
        XCTAssertTrue(blocks[0].hasPrefix("1\n"))
        XCTAssertTrue(blocks[1].hasPrefix("2\n"))
    }

    // MARK: - Zero-length and overlapping segments

    /// Decision: a zero-length (or negative-length) segment is **clamped**
    /// to a minimal 1 ms cue rather than dropped or merged, so the words it
    /// carries still show up as their own cue with a valid, positive
    /// duration.
    func testZeroLengthSegmentIsClampedNotDropped() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try store.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))
        _ = try store.finish(session: session, now: session.startedAt.addingTimeInterval(5))
        try store.writeSegments(
            [makeSegment(meetingID: session.id, lane: .mic, speakerID: "You", startMs: 2_000, endMs: 2_000, text: "blip")],
            for: session.id
        )

        let export = MeetingExport(store: store, directory: SpeakerDirectory())
        let srt = try export.exportText(meetingID: session.id, as: .srt)
        let cues = parseSRT(srt)
        XCTAssertEqual(cues.count, 1)
        XCTAssertEqual(cues[0].startMs, 2_000)
        XCTAssertEqual(cues[0].endMs, 2_001) // clamped to a minimal, valid duration
        XCTAssertGreaterThan(cues[0].endMs, cues[0].startMs)

        let vtt = try export.exportText(meetingID: session.id, as: .vtt)
        let vttCues = parseVTT(vtt)
        XCTAssertEqual(vttCues.count, 1)
        XCTAssertEqual(vttCues[0].endMs, 2_001)
    }

    /// Decision: overlapping segments are left overlapping, each its own
    /// cue - not merged, not dropped - because SRT/VTT allow simultaneous
    /// cues and collapsing them would lose the fact that two lanes spoke at
    /// the same time.
    func testOverlappingSegmentsProduceTwoDistinctValidCues() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try store.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))
        _ = try store.finish(session: session, now: session.startedAt.addingTimeInterval(10))
        try store.writeSegments(
            [
                makeSegment(meetingID: session.id, lane: .mic, speakerID: "You", startMs: 1_000, endMs: 4_000, text: "mic talking", ordinal: 0),
                makeSegment(meetingID: session.id, lane: .system, speakerID: "Speaker 1", startMs: 2_000, endMs: 3_000, text: "system talking", ordinal: 0)
            ],
            for: session.id
        )

        let export = MeetingExport(store: store, directory: SpeakerDirectory())
        let srt = try export.exportText(meetingID: session.id, as: .srt)
        let cues = parseSRT(srt)
        XCTAssertEqual(cues.count, 2)
        XCTAssertEqual(cues[0].startMs, 1_000)
        XCTAssertEqual(cues[0].endMs, 4_000)
        XCTAssertEqual(cues[1].startMs, 2_000)
        XCTAssertEqual(cues[1].endMs, 3_000)
        for cue in cues {
            XCTAssertGreaterThan(cue.endMs, cue.startMs)
        }
    }

    // MARK: - Non-ASCII text

    func testCyrillicTextSurvivesAllFourFormats() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try store.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))
        _ = try store.finish(session: session, now: session.startedAt.addingTimeInterval(5))

        let ukrainian = "Привіт, як справи?"
        let russian = "Спасибо большое за помощь"
        try store.writeSegments(
            [
                makeSegment(meetingID: session.id, lane: .mic, speakerID: "You", startMs: 0, endMs: 1_000, text: ukrainian, ordinal: 0),
                makeSegment(meetingID: session.id, lane: .system, speakerID: "Speaker 1", startMs: 1_000, endMs: 2_000, text: russian, ordinal: 0)
            ],
            for: session.id
        )

        let export = MeetingExport(store: store, directory: SpeakerDirectory())

        let markdown = try export.exportText(meetingID: session.id, as: .markdown)
        XCTAssertTrue(markdown.contains(ukrainian))
        XCTAssertTrue(markdown.contains(russian))

        let json = try export.exportText(meetingID: session.id, as: .json)
        XCTAssertTrue(json.contains(ukrainian))
        XCTAssertTrue(json.contains(russian))
        let decoded = try JSONDecoder.meetingExport.decode(MeetingExport.Envelope.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.segments.map(\.text), [ukrainian, russian])

        let srt = try export.exportText(meetingID: session.id, as: .srt)
        XCTAssertTrue(srt.contains(ukrainian))
        XCTAssertTrue(srt.contains(russian))

        let vtt = try export.exportText(meetingID: session.id, as: .vtt)
        XCTAssertTrue(vtt.contains(ukrainian))
        XCTAssertTrue(vtt.contains(russian))
    }

    // MARK: - export(to:) writes the file

    func testExportWritesFileToDisk() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try store.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))
        _ = try store.finish(session: session, now: session.startedAt.addingTimeInterval(5))
        try store.writeSegments(
            [makeSegment(meetingID: session.id, lane: .mic, speakerID: "You", startMs: 0, endMs: 1_000, text: "hello")],
            for: session.id
        )

        let export = MeetingExport(store: store, directory: SpeakerDirectory())
        let destination = root.appendingPathComponent("out.md")
        try export.export(meetingID: session.id, as: .markdown, to: destination)

        let written = try String(contentsOf: destination, encoding: .utf8)
        XCTAssertEqual(written, try export.exportText(meetingID: session.id, as: .markdown))
    }

    // MARK: - Minimal SRT/VTT parsers, for the round-trip and duration checks

    private struct ParsedCue: Equatable {
        let startMs: Int
        let endMs: Int
        let endTimestamp: String
    }

    /// Parses just enough of SRT back out to check cue count and times - not
    /// a general-purpose parser, only what these tests need to prove the
    /// exporter's own output is well-formed and round-trips its own times.
    private func parseSRT(_ text: String) -> [ParsedCue] {
        guard !text.isEmpty else { return [] }
        return text
            .trimmingCharacters(in: .newlines)
            .components(separatedBy: "\n\n")
            .compactMap { block in
                let lines = block.components(separatedBy: "\n")
                guard lines.count >= 2 else { return nil }
                return parseTimeLine(lines[1], fraction: ",")
            }
    }

    private func parseVTT(_ text: String) -> [ParsedCue] {
        guard text.hasPrefix("WEBVTT") else { return [] }
        let body = String(text.dropFirst("WEBVTT".count)).trimmingCharacters(in: .newlines)
        guard !body.isEmpty else { return [] }
        return body
            .components(separatedBy: "\n\n")
            .compactMap { block in
                let lines = block.components(separatedBy: "\n")
                guard let first = lines.first else { return nil }
                return parseTimeLine(first, fraction: ".")
            }
    }

    private func parseTimeLine(_ line: String, fraction: String) -> ParsedCue? {
        let parts = line.components(separatedBy: " --> ")
        guard parts.count == 2 else { return nil }
        guard let start = parseTimestamp(parts[0], fraction: fraction),
              let end = parseTimestamp(parts[1], fraction: fraction) else { return nil }
        return ParsedCue(startMs: start, endMs: end, endTimestamp: parts[1])
    }

    private func parseTimestamp(_ text: String, fraction: String) -> Int? {
        let cleaned = text.replacingOccurrences(of: fraction, with: ":")
        let fields = cleaned.components(separatedBy: ":")
        guard fields.count == 4,
              let hours = Int(fields[0]), let minutes = Int(fields[1]),
              let seconds = Int(fields[2]), let millis = Int(fields[3]) else { return nil }
        return hours * 3_600_000 + minutes * 60_000 + seconds * 1000 + millis
    }
}

private extension JSONDecoder {
    static var meetingExport: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
