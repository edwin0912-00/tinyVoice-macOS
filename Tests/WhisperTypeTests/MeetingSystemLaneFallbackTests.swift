import XCTest
@testable import AEDWhisper

/// The other party's transcript could vanish from a finished meeting with
/// no trace, in two different ways, both inside `MeetingCoordinator
/// .buildSystemSegments`:
///
/// 1. Whole-lane loss: when the diarizer committed to no turns - it failed,
///    or the audio was too short or too quiet for it to commit - the whole
///    guest lane was discarded outright, even when the joined system audio
///    plainly carries a real voice. `buildUndiarizedSystemSegment` is the
///    fallback: transcribe the whole joined stream as one undifferentiated
///    segment labelled `LiveTranscript.systemLaneLabel` ("Speaker", no
///    number), but only when the audio clears `systemLaneSignalFloorDB` -
///    a genuinely silent lane still produces nothing.
/// 2. Silent per-turn loss: inside the per-turn loop, a turn dropped by
///    `try?` + `continue` (slice failure, transcription failure, or empty
///    polished text) was neither counted nor logged. It now is, in one
///    line naming the count and the reason breakdown - logged *before* the
///    `guard !segments.isEmpty else { return nil }` that follows the loop,
///    so a lane where every turn failed still says so on its way out.
///
/// These tests drive `buildSystemSegments` directly with a fake recogniser
/// and a fake (spy) diarizer against a real `MeetingStore` rooted in a
/// scratch directory - the same pattern `MeetingCoordinatorSegmentsTests`
/// uses, recreated locally here since its fakes are private to that file.
/// Never touches the real `~/Library/Application Support/AED Whisper` or
/// `SpeakerDirectory`/`registerSpeakers`, for the same reason that suite
/// does not.
@MainActor
final class MeetingSystemLaneFallbackTests: XCTestCase {

    // MARK: - Fakes

    /// Returns whatever `turnsToReturn` says - `nil` (the default) for
    /// "diarizer unavailable", `[]` for "ran and committed to no turns",
    /// matching `MeetingDiarizer.turns(in:)`'s own two empty-handed cases.
    private final class SpyDiarizer: MeetingDiarizing {
        var turnsToReturn: [MeetingDiarizer.Turn]?

        func turns(in audioURL: URL) async -> [MeetingDiarizer.Turn]? {
            turnsToReturn
        }
    }

    /// Returns canned text keyed by the audio file's own name, mirroring
    /// `MeetingCoordinatorSegmentsTests.FakeTranscriber`, plus a set of
    /// filenames to throw for - proving "transcription failed" (one of the
    /// three reasons a turn is dropped) needs a fake that can actually
    /// fail rather than one that only ever answers empty.
    private final class FakeTranscriber: MeetingTranscribing {
        private(set) var requestedURLs: [URL] = []
        var textByFilename: [String: String] = [:]
        var throwingFilenames: Set<String> = []

        struct Failure: Error {}

        func transcribeMeeting(audioURL: URL) async throws -> String {
            requestedURLs.append(audioURL)
            if throwingFilenames.contains(audioURL.lastPathComponent) {
                throw Failure()
            }
            return textByFilename[audioURL.lastPathComponent] ?? ""
        }
    }

    // MARK: - Fixtures

    private func makeStore() -> (MeetingStore, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("meeting-system-fallback-\(UUID().uuidString)", isDirectory: true)
        return (MeetingStore(rootDirectory: root), root)
    }

    private func makeCoordinator(
        store: MeetingStore,
        engine: FakeTranscriber,
        diarizer: SpyDiarizer
    ) -> MeetingCoordinator {
        MeetingCoordinator(engine: engine, corrector: TextCorrector(), store: store, diarizer: diarizer)
    }

    private func makeWorkspace() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("meeting-system-fallback-workspace-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A valid 16 kHz mono PCM16 WAV holding one constant sample value
    /// throughout - mirrors `MeetingCoordinatorSegmentsTests
    /// .writeConstantWav`. `sample: 0` is pure digital silence; any value
    /// past roughly 184 clears the -45 dB `systemLaneSignalFloorDB` peak
    /// floor these tests exercise.
    @discardableResult
    private func writeConstantWav(to url: URL, seconds: Double, sample: Int16) throws -> URL {
        let rate = 16_000
        let sampleCount = Int(Double(rate) * seconds)
        let byteCount = sampleCount * 2
        var data = Data()
        data.append(contentsOf: Array("RIFF".utf8))
        data.append(contentsOf: withUnsafeBytes(of: UInt32(36 + byteCount).littleEndian, Array.init))
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        data.append(contentsOf: withUnsafeBytes(of: UInt32(16).littleEndian, Array.init))
        data.append(contentsOf: withUnsafeBytes(of: UInt16(1).littleEndian, Array.init))
        data.append(contentsOf: withUnsafeBytes(of: UInt16(1).littleEndian, Array.init))
        data.append(contentsOf: withUnsafeBytes(of: UInt32(rate).littleEndian, Array.init))
        data.append(contentsOf: withUnsafeBytes(of: UInt32(rate * 2).littleEndian, Array.init))
        data.append(contentsOf: withUnsafeBytes(of: UInt16(2).littleEndian, Array.init))
        data.append(contentsOf: withUnsafeBytes(of: UInt16(16).littleEndian, Array.init))
        data.append(contentsOf: Array("data".utf8))
        data.append(contentsOf: withUnsafeBytes(of: UInt32(byteCount).littleEndian, Array.init))
        for _ in 0..<sampleCount {
            data.append(contentsOf: withUnsafeBytes(of: sample.littleEndian, Array.init))
        }
        try data.write(to: url)
        return url
    }

    /// One meeting session holding exactly one chunk with both lanes: a
    /// junk mic file (the fake engine never reads it) and a real system-lane
    /// WAV at the given constant `systemSample`, mirroring exactly what
    /// `MeetingRecorder` writes for a chunk whose system tap was available.
    private func makeSingleChunkSession(
        store: MeetingStore, startedAt: Date, seconds: Double, systemSample: Int16
    ) throws -> (MeetingSession, [MeetingChunk]) {
        let session = try store.startSession(now: startedAt)
        let micURL = try store.makeChunkURL(session: session, index: 0)
        try Data(repeating: 0, count: 64).write(to: micURL)
        let systemURL = try store.makeSystemChunkURL(session: session, index: 0)
        try writeConstantWav(to: systemURL, seconds: seconds, sample: systemSample)
        _ = try store.appendChunk(
            session: session,
            fileURL: micURL,
            startedAt: startedAt,
            endedAt: startedAt.addingTimeInterval(seconds),
            systemFileURL: systemURL
        )
        return (session, store.chunks(session: session))
    }

    /// Polls `/tmp/whisper_debug.log` - the same file
    /// `TermFixerTests.testCorpusHasNoFalsePositives` already reads - for a
    /// line written after `sinceOffset`, since `DebugLogger.log` writes on
    /// its own background queue rather than synchronously. Real production
    /// code and every other test process on this machine append to the same
    /// file, so this only ever inspects bytes written after the call under
    /// test started, and matches on the exact, distinctive message this fix
    /// produces rather than merely "the file changed".
    private func waitForDebugLogLine(
        containing needle: String, sinceOffset: UInt64, timeout: TimeInterval = 2
    ) async -> Bool {
        // The logger writes a test-process file when XCTest is the host
        // (7 September); read the file it actually writes.
        let path = DebugLogger.shared.fileURL.path
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let handle = FileHandle(forReadingAtPath: path) {
                handle.seek(toFileOffset: sinceOffset)
                let tail = String(data: handle.readDataToEndOfFile(), encoding: .utf8) ?? ""
                try? handle.close()
                if tail.contains(needle) { return true }
            }
            if Date() >= deadline { return false }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private func currentDebugLogSize() -> UInt64 {
        let attributes = try? FileManager.default.attributesOfItem(atPath: DebugLogger.shared.fileURL.path)
        return (attributes?[.size] as? UInt64) ?? 0
    }

    // MARK: - 1. Whole-lane loss: diarizer finds nothing, audio has signal

    /// The load-bearing case for the fallback: the diarizer commits to zero
    /// turns, but the joined system audio is plainly not silence, so the
    /// lane must not vanish - it must come back as one undifferentiated
    /// "Speaker" segment rather than nil, with no turn or order data
    /// invented behind it.
    func testDiarizerFindsNoTurnsButAudioHasSignalStillProducesASegment() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        // Comfortably above the -45 dB floor: 20*log10(3000/32768) ~= -20.8 dB.
        let (session, chunks) = try makeSingleChunkSession(
            store: store, startedAt: start, seconds: 2, systemSample: 3_000
        )

        let engine = FakeTranscriber()
        engine.textByFilename = ["system-session.wav": "the guest said something real"]
        let diarizer = SpyDiarizer()
        diarizer.turnsToReturn = []   // ran, committed to no turns
        let coordinator = makeCoordinator(store: store, engine: engine, diarizer: diarizer)
        let workspace = makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let result = await coordinator.buildSystemSegments(
            chunks: chunks, meetingID: session.id, sessionStartedAt: session.startedAt, workspace: workspace
        )

        let unwrapped = try XCTUnwrap(result, "signal above the floor must not be thrown away with the empty turn list")
        XCTAssertEqual(unwrapped.segments.count, 1)
        let segment = try XCTUnwrap(unwrapped.segments.first)
        XCTAssertEqual(segment.text, "the guest said something real")
        XCTAssertEqual(segment.lane, .system)
        XCTAssertEqual(
            segment.speakerID, LiveTranscript.systemLaneLabel,
            "no diarizer turn means no invented speaker number"
        )
        XCTAssertNotEqual(segment.speakerID, "Speaker 1", "a number here would be invented, not diarized")
        XCTAssertNil(segment.profileID)
        XCTAssertNil(segment.diarizationConfidence, "no turn and no embedding to measure a margin from")
        XCTAssertTrue(unwrapped.turns.isEmpty)
        XCTAssertTrue(unwrapped.order.isEmpty)
    }

    // MARK: - Same lane, but silent: still produces nothing

    /// The other side of the same fix: a lane that is genuinely silent must
    /// keep producing nothing, not a hallucinated "Speaker" segment out of
    /// room tone. The engine is never even asked to transcribe it.
    func testSameLaneWithSilentAudioStillProducesNone() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_700_000_100)
        let (session, chunks) = try makeSingleChunkSession(
            store: store, startedAt: start, seconds: 2, systemSample: 0
        )

        let engine = FakeTranscriber()
        // Deliberately non-empty, so the assertion below proves the floor
        // check itself short-circuits the call rather than the engine
        // happening to answer empty on its own.
        engine.textByFilename = ["system-session.wav": "this must never be reached"]
        let diarizer = SpyDiarizer()
        diarizer.turnsToReturn = []
        let coordinator = makeCoordinator(store: store, engine: engine, diarizer: diarizer)
        let workspace = makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let result = await coordinator.buildSystemSegments(
            chunks: chunks, meetingID: session.id, sessionStartedAt: session.startedAt, workspace: workspace
        )

        XCTAssertNil(result, "a genuinely silent lane must still produce nothing")
        XCTAssertTrue(
            engine.requestedURLs.isEmpty,
            "silence must be rejected before ever asking the engine to transcribe it"
        )
    }

    // MARK: - 2. Silent per-turn loss: every turn fails, but says so

    /// Three turns, three different ways to fail (slice, transcription,
    /// empty text after polish), and every one dropped - the case the
    /// ordering trap is about: `buildSystemSegments` still has to log the
    /// count and its reason breakdown before the empty-segments guard sends
    /// it back nil, or the drop happens with no trace at all.
    func testEveryTurnFailingLogsTheDroppedCountBeforeReturningNothing() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_700_000_200)
        let (session, chunks) = try makeSingleChunkSession(
            store: store, startedAt: start, seconds: 3, systemSample: 3_000
        )

        let engine = FakeTranscriber()
        // Turn 0 [0,1): transcription itself throws.
        engine.throwingFilenames = ["system-turn-0.wav"]
        // Turn 1 [1,2): transcribes fine but to nothing (no entry -> "").
        // Turn 2 [100,101) is never sliced at all - see below.
        let diarizer = SpyDiarizer()
        diarizer.turnsToReturn = [
            MeetingDiarizer.Turn(speaker: "spk_a", start: 0, end: 1),
            MeetingDiarizer.Turn(speaker: "spk_b", start: 1, end: 2),
            // Entirely outside the 3 s joined stream: MeetingAudio.slice
            // legitimately finds zero frames and returns nil for real - no
            // mocking involved in this one.
            MeetingDiarizer.Turn(speaker: "spk_c", start: 100, end: 101)
        ]
        let coordinator = makeCoordinator(store: store, engine: engine, diarizer: diarizer)
        let workspace = makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let sinceOffset = currentDebugLogSize()
        let result = await coordinator.buildSystemSegments(
            chunks: chunks, meetingID: session.id, sessionStartedAt: session.startedAt, workspace: workspace
        )

        XCTAssertNil(result, "every turn failed, so there is nothing to hand back")
        let logged = await waitForDebugLogLine(
            containing: "meeting system lane: dropped 3 turn(s) "
                + "(slice failed: 1, transcription failed: 1, empty after polish: 1)",
            sinceOffset: sinceOffset
        )
        XCTAssertTrue(
            logged,
            "a lane where every turn failed must still log the count and the reason breakdown before returning nil"
        )
    }
}
