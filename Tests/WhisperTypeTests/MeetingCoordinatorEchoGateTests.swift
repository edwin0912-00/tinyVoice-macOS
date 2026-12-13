import XCTest
import AVFoundation
@testable import AEDWhisper

/// D-3/D-13: `EchoGate` was written, tested and wired to nothing - the
/// speakerphone guest's own sentence landed in the mic lane, labelled
/// "You", because nothing ever checked the mic lane against the system
/// lane at all (measured at 58.9s in meeting-2026-08-31-133530: the same
/// sentence in both lanes). These tests drive the two independent halves
/// of the fix `MeetingCoordinator.buildMicSegments` now runs - text overlap
/// (always available) and `EchoGate`'s own audio correlation (only when
/// both lanes have audio for the same chunk) - and then the wiring itself,
/// proving a genuinely different mic line survives both checks unharmed.
///
/// Neither check diarizes the mic lane or mixes the two lanes' audio
/// together - see CLAUDE.md, "The two lanes are never mixed" and "The
/// microphone is the user, by definition" - `audioEchoCorrelates` runs
/// `EchoGate` exactly the way a realtime caller would, one lane pushed as
/// the far end and the other swept against it, never summed.
@MainActor
final class MeetingCoordinatorEchoGateTests: XCTestCase {

    // MARK: - Text overlap (pure, no audio)

    private func makeSystemSegment(
        meetingID: String, ordinal: Int, startMs: Int, endMs: Int, text: String
    ) -> MeetingSegment {
        MeetingSegment(
            segmentID: MeetingSegment.id(meetingID: meetingID, lane: .system, ordinal: ordinal),
            meetingID: meetingID, speakerID: "Speaker 1", profileID: nil,
            startMs: startMs, endMs: endMs, text: text, textEdited: nil,
            language: nil, sttConfidence: nil, diarizationConfidence: nil,
            isPartial: false, lane: .system, chunkIndex: 0
        )
    }

    /// The load-bearing case: a mic line whose text is (near) identical to a
    /// system-lane line whose window overlaps it - the guest's sentence,
    /// leaked through the speakers - is called an echo.
    func testIdenticalTextInTheSameWindowIsCalledAnEcho() {
        let system = [
            makeSystemSegment(
                meetingID: "m1", ordinal: 0, startMs: 58_000, endMs: 60_500,
                text: "Ти у вас ребегати будеш?"
            )
        ]
        XCTAssertTrue(
            MeetingCoordinator.isTextEcho(
                micText: "Ти у вас ребегати будеш?",
                micStartMs: 58_200, micEndMs: 60_700,
                systemSegments: system
            ),
            "the same sentence in the same window must be flagged as an echo"
        )
    }

    /// A genuinely different mic line, spoken in the same window as a
    /// system-lane line that says something else entirely, must never be
    /// treated as an echo of it.
    func testGenuinelyDifferentTextInTheSameWindowIsKept() {
        let system = [
            makeSystemSegment(
                meetingID: "m1", ordinal: 0, startMs: 58_000, endMs: 60_500,
                text: "let's ship it Friday then"
            )
        ]
        XCTAssertFalse(
            MeetingCoordinator.isTextEcho(
                micText: "actually I have a dentist appointment that morning",
                micStartMs: 58_200, micEndMs: 60_700,
                systemSegments: system
            ),
            "an unrelated sentence in the same window must not be dropped as an echo"
        )
    }

    /// The same identical sentence, but far outside the time window, is not
    /// an echo of this mic line - it is a coincidence (or the same phrase
    /// said twice, minutes apart), and only a leak arriving in the same
    /// window is what this check exists to catch.
    func testIdenticalTextFarOutsideTheWindowIsNotAnEcho() {
        let system = [
            makeSystemSegment(
                meetingID: "m1", ordinal: 0, startMs: 5_000, endMs: 7_000,
                text: "let's meet again next week"
            )
        ]
        XCTAssertFalse(
            MeetingCoordinator.isTextEcho(
                micText: "let's meet again next week",
                micStartMs: 120_000, micEndMs: 122_000,
                systemSegments: system
            )
        )
    }

    /// A short mic line fully contained in a longer system line - the
    /// recogniser catching only part of a longer leaked sentence - still
    /// scores against the smaller side, so it is still caught.
    func testShortMicLineContainedInALongerSystemLineIsStillAnEcho() {
        let system = [
            makeSystemSegment(
                meetingID: "m1", ordinal: 0, startMs: 10_000, endMs: 14_000,
                text: "so I was thinking we should just ship it on Friday"
            )
        ]
        XCTAssertTrue(
            MeetingCoordinator.isTextEcho(
                micText: "ship it on Friday",
                micStartMs: 12_500, micEndMs: 13_500,
                systemSegments: system
            )
        )
    }

    /// The mic chunk can contain the leaked guest and the user's reply. Echo
    /// removal may discard the chunk only when most of the mic's own words
    /// are explained by the system lane; otherwise it destroys real speech.
    func testMicLineContainingEchoAndUniqueUserSpeechIsKept() {
        let system = [
            makeSystemSegment(
                meetingID: "m1", ordinal: 0, startMs: 10_000, endMs: 14_000,
                text: "we should ship it Friday"
            )
        ]
        XCTAssertFalse(
            MeetingCoordinator.isTextEcho(
                micText: "we should ship it Friday but I need to ask legal first",
                micStartMs: 10_000, micEndMs: 16_000,
                systemSegments: system
            ),
            "a chunk with a real user reply must not be deleted with the echo it also contains"
        )
    }

    /// No system lane at all (a mic-only meeting): every mic line is kept,
    /// unconditionally - there is nothing to compare against.
    func testNoSystemSegmentsMeansNothingIsEverAnEcho() {
        XCTAssertFalse(
            MeetingCoordinator.isTextEcho(
                micText: "anything at all", micStartMs: 0, micEndMs: 2_000, systemSegments: []
            )
        )
    }

    // MARK: - Audio correlation (EchoGate wired for real)

    /// A deterministic pseudo-random Int16 sequence - same generator shape
    /// `EchoGateTests` itself uses noise for, and for the same reason: a
    /// pure tone is periodic within one correlation window and can
    /// correlate at the wrong lag by accident, where noise only truly
    /// correlates with a copy of itself.
    private func noise(count: Int, seed: UInt64) -> [Int16] {
        var state = seed == 0 ? 0xdeadbeef : seed
        var out = [Int16]()
        out.reserveCapacity(count)
        for _ in 0..<count {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let bits = UInt16(truncatingIfNeeded: state >> 48)
            out.append(Int16(bitPattern: bits))
        }
        return out
    }

    private func workspace() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("echo-gate-wiring-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    /// Writes `samples` as a 16 kHz mono PCM16 WAV, in its own function so
    /// the write handle is closed (falls out of scope) before the caller
    /// reads the file back - an in-process `AVAudioFile` write can still be
    /// buffered otherwise (see `MeetingAudioLevelTests`'s own note on this).
    private func writeWav(_ samples: [Int16], to url: URL) throws {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: MeetingAudio.sampleRate, channels: 1, interleaved: true
        ) else {
            XCTFail("could not build the wav's format"); return
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else {
            XCTFail("could not allocate the wav buffer"); return
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        guard let channel = buffer.int16ChannelData?[0] else {
            XCTFail("no int16 channel data"); return
        }
        for (i, sample) in samples.enumerated() { channel[i] = sample }
        let file = try AVAudioFile(
            forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true
        )
        try file.write(from: buffer)
    }

    /// The mic chunk's audio *is* the system chunk's audio (the leak, at
    /// full loudness) - `audioEchoCorrelates` must call this a leak even
    /// though no text is involved at all.
    func testAudioEchoCorrelatesWhenMicChunkIsTheSystemChunk() throws {
        let dir = try workspace()
        let samples = noise(count: 8_000, seed: 42)
        let micURL = dir.appendingPathComponent("mic.wav")
        let systemURL = dir.appendingPathComponent("system.wav")
        try writeWav(samples, to: micURL)
        try writeWav(samples, to: systemURL)

        XCTAssertTrue(
            MeetingCoordinator.audioEchoCorrelates(micURL: micURL, systemURL: systemURL),
            "identical waveforms in both lanes must correlate as a leak"
        )
    }

    /// Two independent noise sequences - a real, unrelated person talking
    /// into the mic while the speakers played something else - must not
    /// correlate.
    func testAudioDoesNotCorrelateForIndependentSignals() throws {
        let dir = try workspace()
        let micURL = dir.appendingPathComponent("mic.wav")
        let systemURL = dir.appendingPathComponent("system.wav")
        try writeWav(noise(count: 8_000, seed: 1), to: micURL)
        try writeWav(noise(count: 8_000, seed: 999_999), to: systemURL)

        XCTAssertFalse(
            MeetingCoordinator.audioEchoCorrelates(micURL: micURL, systemURL: systemURL),
            "two independent signals must not be reported as correlating"
        )
    }

    /// A chunk can begin with speaker leak and end with the user talking over
    /// it. Seeing one leak window is not enough to delete later barge-in.
    func testAudioEchoFollowedByUserSpeechKeepsTheChunk() throws {
        let dir = try workspace()
        let farEnd = noise(count: 6_400, seed: 42)
        let mic = farEnd + noise(count: 6_400, seed: 999_999)
        let micURL = dir.appendingPathComponent("mic.wav")
        let systemURL = dir.appendingPathComponent("system.wav")
        try writeWav(mic, to: micURL)
        try writeWav(farEnd, to: systemURL)

        XCTAssertFalse(
            MeetingCoordinator.audioEchoCorrelates(micURL: micURL, systemURL: systemURL),
            "later uncorrelated user speech must win over an earlier echo window"
        )
    }

    // MARK: - Wired into buildMicSegments

    private final class FakeTranscriber: MeetingTranscribing {
        var textByFilename: [String: String] = [:]
        func transcribeMeeting(audioURL: URL) async throws -> String {
            textByFilename[audioURL.lastPathComponent] ?? ""
        }
    }

    private final class SpyDiarizer: MeetingDiarizing {
        private(set) var callCount = 0
        func turns(in audioURL: URL) async -> [MeetingDiarizer.Turn]? {
            callCount += 1
            return nil
        }
    }

    private func makeStore() -> (MeetingStore, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("meeting-echo-\(UUID().uuidString)", isDirectory: true)
        return (MeetingStore(rootDirectory: root), root)
    }

    /// End to end: `buildMicSegments`, handed the system lane's own
    /// segments, drops the mic chunk whose text matches one of them in its
    /// own window and keeps a chunk that says something else - the actual
    /// wiring the D-13 board item asked for, not just the pure text-overlap
    /// function in isolation.
    func testBuildMicSegmentsDropsEchoedLineAndKeepsAGenuinelyDifferentOne() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let session = try store.startSession(now: start)

        // Chunk 0: the guest's sentence leaks into the mic - same text the
        // system lane already has for this window.
        let mic0 = try store.makeChunkURL(session: session, index: 0)
        try Data(repeating: 0, count: 64).write(to: mic0)
        _ = try store.appendChunk(
            session: session, fileURL: mic0,
            startedAt: start, endedAt: start.addingTimeInterval(2), systemFileURL: nil
        )

        // Chunk 1: the owner actually speaks - different text entirely,
        // must survive both checks.
        let mic1 = try store.makeChunkURL(session: session, index: 1)
        try Data(repeating: 0, count: 64).write(to: mic1)
        _ = try store.appendChunk(
            session: session, fileURL: mic1,
            startedAt: start.addingTimeInterval(2), endedAt: start.addingTimeInterval(4), systemFileURL: nil
        )

        let engine = FakeTranscriber()
        engine.textByFilename = [
            "0001.wav": "so are we shipping this on Friday then",
            "0002.wav": "I need to check with legal first"
        ]
        let coordinator = MeetingCoordinator(
            engine: engine, corrector: TextCorrector(), store: store, diarizer: SpyDiarizer()
        )

        let systemSegments = [
            makeSystemSegment(
                meetingID: session.id, ordinal: 0, startMs: 0, endMs: 2_000,
                text: "so are we shipping this on Friday then"
            )
        ]

        let chunks = store.chunks(session: session)
        let segments = await coordinator.buildMicSegments(
            chunks: chunks, meetingID: session.id, sessionStartedAt: session.startedAt,
            echoAgainst: systemSegments
        )

        XCTAssertEqual(segments.count, 1, "the echoed chunk must be dropped, the different one kept")
        XCTAssertEqual(segments.first?.text, "I need to check with legal first")
        XCTAssertTrue(segments.allSatisfy { $0.lane == .mic && $0.speakerID == "You" })
    }

    /// The default parameter: every existing caller of `buildMicSegments`
    /// that never passes `echoAgainst` gets exactly the old behaviour -
    /// nothing dropped, because there is nothing to compare against.
    func testBuildMicSegmentsWithNoEchoArgumentDropsNothing() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let session = try store.startSession(now: start)
        let mic0 = try store.makeChunkURL(session: session, index: 0)
        try Data(repeating: 0, count: 64).write(to: mic0)
        _ = try store.appendChunk(
            session: session, fileURL: mic0,
            startedAt: start, endedAt: start.addingTimeInterval(2), systemFileURL: nil
        )

        let engine = FakeTranscriber()
        engine.textByFilename = ["0001.wav": "hello there"]
        let coordinator = MeetingCoordinator(
            engine: engine, corrector: TextCorrector(), store: store, diarizer: SpyDiarizer()
        )

        let chunks = store.chunks(session: session)
        let segments = await coordinator.buildMicSegments(
            chunks: chunks, meetingID: session.id, sessionStartedAt: session.startedAt
        )
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments.first?.text, "hello there")
    }
}
