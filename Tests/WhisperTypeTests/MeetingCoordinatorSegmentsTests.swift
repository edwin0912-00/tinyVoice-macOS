import XCTest
import AVFoundation
@testable import AEDWhisper

/// The two-lane split: the mic lane is the user, by definition, and is never
/// handed to the diarizer; the system lane is everyone else, and is the only
/// source of both speaker turns and voice prints. These tests drive
/// `MeetingCoordinator.buildMicSegments` / `buildSystemSegments` directly with
/// a fake recogniser and a fake (spy) diarizer, against a real `MeetingStore`
/// rooted in a scratch directory - never the real
/// `~/Library/Application Support/AED Whisper`, and never
/// `SpeakerDirectory`/`registerSpeakers`, which this suite deliberately never
/// exercises for the same reason `SpeakerDirectoryTests` never calls
/// `.load()`/`.save()`.
@MainActor
final class MeetingCoordinatorSegmentsTests: XCTestCase {

    // MARK: - Fakes

    /// Records every audio URL it was asked to diarize, so a test can assert
    /// not just "was it called" but "was it ever called with mic audio".
    private final class SpyDiarizer: MeetingDiarizing {
        private(set) var callCount = 0
        private(set) var requestedURLs: [URL] = []
        var turnsToReturn: [MeetingDiarizer.Turn]?

        func turns(in audioURL: URL) async -> [MeetingDiarizer.Turn]? {
            callCount += 1
            requestedURLs.append(audioURL)
            return turnsToReturn
        }
    }

    /// Returns canned text keyed by the audio file's own name, which is
    /// deterministic for both lanes: mic chunks keep the store's own
    /// `NNNN.wav` naming, and system-lane turns are sliced by
    /// `buildSystemSegments` into `system-turn-<index>.wav` in turn order.
    private final class FakeTranscriber: MeetingTranscribing {
        private(set) var requestedURLs: [URL] = []
        var textByFilename: [String: String] = [:]

        func transcribeMeeting(audioURL: URL) async throws -> String {
            requestedURLs.append(audioURL)
            return textByFilename[audioURL.lastPathComponent] ?? ""
        }
    }

    // MARK: - Fixtures

    private func makeStore() -> (MeetingStore, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("meeting-coordinator-\(UUID().uuidString)", isDirectory: true)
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
            .appendingPathComponent("meeting-coordinator-workspace-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A valid 16 kHz mono PCM16 WAV. The default sample is silence; a small
    /// nonzero sample builds the measured below-floor regression fixture.
    @discardableResult
    private func writeConstantWav(to url: URL, seconds: Double, sample: Int16 = 0) throws -> URL {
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

    @discardableResult
    private func writeToneWav(to url: URL, seconds: Double, amplitude: Float) throws -> URL {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true
        ))
        let frames = AVAudioFrameCount(16_000 * seconds)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let samples = try XCTUnwrap(buffer.int16ChannelData?[0])
        for index in 0..<Int(frames) {
            samples[index] = Int16(
                amplitude * sin(2 * .pi * 440 * Float(index) / 16_000) * Float(Int16.max)
            )
        }
        let file = try AVAudioFile(
            forWriting: url, settings: format.settings,
            commonFormat: .pcmFormatInt16, interleaved: true
        )
        try file.write(from: buffer)
        return url
    }

    /// Starts a session and appends `count` chunks, each `chunkSeconds` long
    /// back to back from `startedAt`. Every chunk gets a mic file (junk bytes
    /// - the fake engine never reads it); `withSystemLane` additionally
    /// writes a real silent WAV to the system-lane path and records it in
    /// the manifest, mirroring exactly what `MeetingRecorder` does for a
    /// chunk whose system tap was available.
    private func makeSession(
        store: MeetingStore,
        startedAt: Date,
        chunkCount: Int,
        chunkSeconds: Double,
        withSystemLane: Bool
    ) throws -> MeetingSession {
        let session = try store.startSession(now: startedAt)
        for index in 0..<chunkCount {
            let chunkStart = startedAt.addingTimeInterval(Double(index) * chunkSeconds)
            let chunkEnd = chunkStart.addingTimeInterval(chunkSeconds)
            let micURL = try store.makeChunkURL(session: session, index: index)
            try Data(repeating: 0, count: 64).write(to: micURL)

            var systemURL: URL?
            if withSystemLane {
                let url = try store.makeSystemChunkURL(session: session, index: index)
                try writeConstantWav(to: url, seconds: chunkSeconds)
                systemURL = url
            }
            _ = try store.appendChunk(
                session: session,
                fileURL: micURL,
                startedAt: chunkStart,
                endedAt: chunkEnd,
                systemFileURL: systemURL
            )
        }
        return session
    }

    // MARK: - Mic lane

    func testMicSilenceFloorIsCheckedBeforeNormalizationCanAmplifyIt() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let session = try store.startSession(now: start)
        let micURL = try store.makeChunkURL(session: session, index: 0)
        try writeConstantWav(to: micURL, seconds: 1, sample: 50)
        _ = try store.appendChunk(
            session: session,
            fileURL: micURL,
            startedAt: start,
            endedAt: start.addingTimeInterval(1),
            systemFileURL: nil
        )

        XCTAssertTrue(WhisperEngine.isAudioSilent(url: micURL), "fixture must sit below the existing silence floor")
        let engine = FakeTranscriber()
        engine.textByFilename = [micURL.lastPathComponent: "quiet noise"]
        let coordinator = makeCoordinator(store: store, engine: engine, diarizer: SpyDiarizer())
        let workspace = makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        _ = await coordinator.buildMicSegments(
            chunks: store.chunks(session: session),
            meetingID: session.id,
            sessionStartedAt: session.startedAt,
            workspace: workspace
        )

        let requestedURL = try XCTUnwrap(engine.requestedURLs.first)
        XCTAssertTrue(
            WhisperEngine.isAudioSilent(url: requestedURL),
            "audio below the existing silence floor must not be amplified before recognition"
        )
    }

    func testMicLaneUsesOneLaneWideGainAndScratchFilesForRecognition() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let session = try store.startSession(now: start)

        for index in 0..<2 {
            let url = try store.makeChunkURL(session: session, index: index)
            try writeToneWav(to: url, seconds: 1, amplitude: index == 0 ? 0.03 : 0.06)
            _ = try store.appendChunk(
                session: session,
                fileURL: url,
                startedAt: start.addingTimeInterval(Double(index)),
                endedAt: start.addingTimeInterval(Double(index + 1)),
                systemFileURL: nil
            )
        }

        let chunks = store.chunks(session: session)
        let rawBytes = try chunks.map {
            try Data(contentsOf: store.directory(forMeetingID: session.id).appendingPathComponent($0.fileName))
        }
        let engine = FakeTranscriber()
        engine.textByFilename = Dictionary(uniqueKeysWithValues: chunks.enumerated().map {
            ("mic-normalized-\($0.element.index).wav", "line \($0.offset)")
        })
        let coordinator = makeCoordinator(store: store, engine: engine, diarizer: SpyDiarizer())

        let segments = await coordinator.buildMicSegments(
            chunks: chunks,
            meetingID: session.id,
            sessionStartedAt: session.startedAt,
            workspace: workspace
        )

        XCTAssertEqual(segments.map(\.text), ["line 0", "line 1"])
        XCTAssertEqual(
            engine.requestedURLs.map(\.lastPathComponent),
            chunks.map { "mic-normalized-\($0.index).wav" }
        )
        for (index, chunk) in chunks.enumerated() {
            let rawURL = store.directory(forMeetingID: session.id).appendingPathComponent(chunk.fileName)
            XCTAssertEqual(try Data(contentsOf: rawURL), rawBytes[index])
        }
    }

    /// Mic segments are all "You", all `lane == .mic`, and the diarizer is
    /// never touched building them - not called-and-ignored, never called.
    func testMicSegmentsAreAllYouAndDiarizerIsNeverCalled() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let session = try makeSession(store: store, startedAt: start, chunkCount: 3, chunkSeconds: 2, withSystemLane: false)

        let engine = FakeTranscriber()
        engine.textByFilename = ["0001.wav": "one", "0002.wav": "two", "0003.wav": "three"]
        let diarizer = SpyDiarizer()
        let coordinator = makeCoordinator(store: store, engine: engine, diarizer: diarizer)

        let chunks = store.chunks(session: session)
        let segments = await coordinator.buildMicSegments(
            chunks: chunks, meetingID: session.id, sessionStartedAt: session.startedAt
        )

        XCTAssertEqual(segments.count, 3)
        XCTAssertTrue(segments.allSatisfy { $0.speakerID == "You" })
        XCTAssertTrue(segments.allSatisfy { $0.lane == .mic })
        XCTAssertTrue(segments.allSatisfy { $0.profileID == nil })
        XCTAssertEqual(segments.map(\.text), ["one", "two", "three"])

        // The load-bearing assertion: building the mic lane never invokes the
        // diarizer at all, regardless of what it would have returned.
        XCTAssertEqual(diarizer.callCount, 0, "the diarizer must never be called for mic audio")
        XCTAssertTrue(diarizer.requestedURLs.isEmpty)
    }

    /// Even when the same meeting *does* have a system lane elsewhere, the
    /// mic-lane builder specifically still never reaches for the diarizer -
    /// proving the omission is structural to `buildMicSegments`, not an
    /// accident of this meeting having nothing to diarize.
    func testDiarizerStillNeverCalledForMicLaneWhenSystemLaneExists() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let session = try makeSession(store: store, startedAt: start, chunkCount: 2, chunkSeconds: 2, withSystemLane: true)

        let engine = FakeTranscriber()
        engine.textByFilename = ["0001.wav": "hello", "0002.wav": "world"]
        let diarizer = SpyDiarizer()
        diarizer.turnsToReturn = [MeetingDiarizer.Turn(speaker: "spk_a", start: 0, end: 1.5)]
        let coordinator = makeCoordinator(store: store, engine: engine, diarizer: diarizer)

        let chunks = store.chunks(session: session)
        _ = await coordinator.buildMicSegments(chunks: chunks, meetingID: session.id, sessionStartedAt: session.startedAt)

        XCTAssertEqual(diarizer.callCount, 0, "buildMicSegments must not call the diarizer even when system audio exists")
    }

    // MARK: - System lane

    /// System segments get neutral `Speaker N` labels, `lane == .system`, a
    /// nil `profileID`, and the diarizer is called exactly once, with the
    /// joined *system* audio - never a mic file.
    func testSystemSegmentsGetSpeakerLabelsAndDiarizerSeesOnlySystemAudio() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let session = try makeSession(store: store, startedAt: start, chunkCount: 2, chunkSeconds: 2, withSystemLane: true)

        let engine = FakeTranscriber()
        engine.textByFilename = ["system-turn-0.wav": "hi there", "system-turn-1.wav": "how are you"]
        let diarizer = SpyDiarizer()
        diarizer.turnsToReturn = [
            MeetingDiarizer.Turn(speaker: "spk_a", start: 0.5, end: 1.5),
            MeetingDiarizer.Turn(speaker: "spk_b", start: 2.5, end: 3.5)
        ]
        let coordinator = makeCoordinator(store: store, engine: engine, diarizer: diarizer)
        let workspace = makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let chunks = store.chunks(session: session)
        let result = await coordinator.buildSystemSegments(
            chunks: chunks, meetingID: session.id, sessionStartedAt: session.startedAt, workspace: workspace
        )
        let result2 = try XCTUnwrap(result)

        XCTAssertEqual(result2.segments.count, 2)
        XCTAssertEqual(result2.segments.map(\.speakerID), ["Speaker 1", "Speaker 2"])
        XCTAssertTrue(result2.segments.allSatisfy { $0.lane == .system })
        XCTAssertTrue(result2.segments.allSatisfy { $0.profileID == nil })
        XCTAssertEqual(result2.segments.map(\.text), ["hi there", "how are you"])

        XCTAssertEqual(diarizer.callCount, 1)
        let requested = try XCTUnwrap(diarizer.requestedURLs.first)
        XCTAssertEqual(requested.lastPathComponent, "system-session.wav")
        XCTAssertFalse(requested.lastPathComponent.contains("000"), "diarizer must never see a raw mic chunk file")
    }

    /// `sttConfidence` stays nil because no engine produces one today.
    /// `diarizationConfidence` stays nil here for two separate, still-honest
    /// reasons: the mic segment was never diarized at all, and the one
    /// system turn has no embedding and is the only speaker in the meeting
    /// besides - either alone is enough to leave no margin to compute (see
    /// `SpeakerConfidenceTests` for the two-speaker case where a real number
    /// comes out).
    func testConfidenceFieldsAreNilWhenTheEnginesGiveNothing() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let session = try makeSession(store: store, startedAt: start, chunkCount: 1, chunkSeconds: 2, withSystemLane: true)

        let engine = FakeTranscriber()
        engine.textByFilename = ["0001.wav": "solo", "system-turn-0.wav": "reply"]
        let diarizer = SpyDiarizer()
        diarizer.turnsToReturn = [MeetingDiarizer.Turn(speaker: "spk_a", start: 0, end: 1.5)]
        let coordinator = makeCoordinator(store: store, engine: engine, diarizer: diarizer)
        let workspace = makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let chunks = store.chunks(session: session)
        let micSegments = await coordinator.buildMicSegments(chunks: chunks, meetingID: session.id, sessionStartedAt: session.startedAt)
        let systemResult = await coordinator.buildSystemSegments(
            chunks: chunks, meetingID: session.id, sessionStartedAt: session.startedAt, workspace: workspace
        )

        for segment in micSegments + (systemResult?.segments ?? []) {
            XCTAssertNil(segment.sttConfidence)
            XCTAssertNil(segment.diarizationConfidence)
        }
    }

    /// One speaker, even with a real embedding attached, still leaves
    /// `diarizationConfidence` nil - there is no *other* speaker in this
    /// meeting to measure a margin against, so nil is the honest answer, not
    /// the absence of data.
    func testSystemSegmentDiarizationConfidenceStaysNilWithOnlyOneSpeaker() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let session = try makeSession(store: store, startedAt: start, chunkCount: 1, chunkSeconds: 2, withSystemLane: true)

        let engine = FakeTranscriber()
        engine.textByFilename = ["0001.wav": "solo", "system-turn-0.wav": "reply"]
        let diarizer = SpyDiarizer()
        diarizer.turnsToReturn = [
            MeetingDiarizer.Turn(speaker: "spk_a", start: 0, end: 1.5, embedding: [1, 0, 0])
        ]
        let coordinator = makeCoordinator(store: store, engine: engine, diarizer: diarizer)
        let workspace = makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let chunks = store.chunks(session: session)
        let systemResult = await coordinator.buildSystemSegments(
            chunks: chunks, meetingID: session.id, sessionStartedAt: session.startedAt, workspace: workspace
        )

        let segment = try XCTUnwrap(systemResult?.segments.first)
        XCTAssertNil(segment.diarizationConfidence, "one speaker has no nearest other to measure a margin against")
    }

    /// Two speakers with real embeddings: `diarizationConfidence` is carried
    /// through onto the system segments the coordinator actually writes, and
    /// the turn that defines a speaker's own voice print
    /// (`MeetingDiarizer.voicePrints(from:)` picks the longest turn) scores
    /// at the confident end against itself, exactly as `SpeakerConfidenceTests`
    /// proves in isolation. The mic segment from the same meeting still gets
    /// no value at all - it was never handed to the diarizer.
    func testSystemSegmentsCarryDiarizationConfidenceThroughForTwoSpeakers() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let session = try makeSession(store: store, startedAt: start, chunkCount: 2, chunkSeconds: 3, withSystemLane: true)

        let engine = FakeTranscriber()
        engine.textByFilename = [
            "0001.wav": "mic line",
            "system-turn-0.wav": "a short one",
            "system-turn-1.wav": "b speaks",
            "system-turn-2.wav": "a again, longer"
        ]
        let diarizer = SpyDiarizer()
        // spk_a's second turn is both longer and a different point in space
        // than its first, so it - not the first - becomes spk_a's voice
        // print, and the first turn is scored against a genuinely different
        // vector rather than against itself.
        diarizer.turnsToReturn = [
            MeetingDiarizer.Turn(speaker: "spk_a", start: 0.2, end: 1.0, embedding: [1, 0, 0]),
            MeetingDiarizer.Turn(speaker: "spk_b", start: 1.5, end: 2.3, embedding: [0, 1, 0]),
            MeetingDiarizer.Turn(speaker: "spk_a", start: 3.0, end: 4.5, embedding: [0.6, 0.8, 0])
        ]
        let coordinator = makeCoordinator(store: store, engine: engine, diarizer: diarizer)
        let workspace = makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let chunks = store.chunks(session: session)
        let micSegments = await coordinator.buildMicSegments(chunks: chunks, meetingID: session.id, sessionStartedAt: session.startedAt)
        let systemResultRaw = await coordinator.buildSystemSegments(
            chunks: chunks, meetingID: session.id, sessionStartedAt: session.startedAt, workspace: workspace
        )
        let systemResult = try XCTUnwrap(systemResultRaw)
        XCTAssertEqual(systemResult.segments.count, 3)

        XCTAssertTrue(micSegments.allSatisfy { $0.diarizationConfidence == nil })

        let voicePrints = MeetingDiarizer.voicePrints(from: systemResult.turns)
        let expected = systemResult.turns.map {
            SpeakerConfidence.margin(embedding: $0.embedding, ownSpeaker: $0.speaker, voicePrints: voicePrints)
        }
        XCTAssertEqual(systemResult.segments.map(\.diarizationConfidence), expected)
        XCTAssertTrue(expected.allSatisfy { $0 != nil }, "two speakers with real embeddings must produce a value, not nil")

        // spk_a's second (longer) turn defines its own voice print, so
        // comparing it to itself lands at the confident end of the range.
        XCTAssertEqual(systemResult.segments[2].diarizationConfidence, 1.0)
    }

    // MARK: - One timeline

    /// Both lanes' `startMs`/`endMs` are relative to the meeting start, and
    /// merging the two lanes by `startMs` produces the actual chronological
    /// order the conversation happened in.
    func testBothLanesAreRelativeToMeetingStartAndInterleaveCorrectly() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        // Two 2-second chunks back to back: [0,2) and [2,4).
        let session = try makeSession(store: store, startedAt: start, chunkCount: 2, chunkSeconds: 2, withSystemLane: true)

        let engine = FakeTranscriber()
        engine.textByFilename = [
            "0001.wav": "mic one", "0002.wav": "mic two",
            "system-turn-0.wav": "sys one", "system-turn-1.wav": "sys two"
        ]
        let diarizer = SpyDiarizer()
        // One turn inside each chunk's window: [0.5,1.5) inside chunk 0,
        // [2.5,3.5) inside chunk 1.
        diarizer.turnsToReturn = [
            MeetingDiarizer.Turn(speaker: "spk_a", start: 0.5, end: 1.5),
            MeetingDiarizer.Turn(speaker: "spk_b", start: 2.5, end: 3.5)
        ]
        let coordinator = makeCoordinator(store: store, engine: engine, diarizer: diarizer)
        let workspace = makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let chunks = store.chunks(session: session)
        let micSegments = await coordinator.buildMicSegments(chunks: chunks, meetingID: session.id, sessionStartedAt: session.startedAt)
        let systemResultRaw = await coordinator.buildSystemSegments(
            chunks: chunks, meetingID: session.id, sessionStartedAt: session.startedAt, workspace: workspace
        )
        let systemResult = try XCTUnwrap(systemResultRaw)

        XCTAssertEqual(micSegments.map(\.startMs), [0, 2_000])
        XCTAssertEqual(micSegments.map(\.endMs), [2_000, 4_000])
        XCTAssertEqual(systemResult.segments.map(\.startMs), [500, 2_500])
        XCTAssertEqual(systemResult.segments.map(\.endMs), [1_500, 3_500])

        let merged = (micSegments + systemResult.segments).sorted { $0.startMs < $1.startMs }
        XCTAssertEqual(
            merged.map { "\($0.lane.rawValue):\($0.displayText)" },
            ["mic:mic one", "system:sys one", "mic:mic two", "system:sys two"],
            "sorted by startMs, the two lanes must interleave in the order they actually happened"
        )
    }

    // MARK: - Missing system lane

    /// No system chunks at all (the tap was unavailable): the meeting still
    /// produces mic-only segments, with no error and no placeholder speaker.
    func testMicOnlyMeetingProducesMicOnlySegmentsWithoutError() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let session = try makeSession(store: store, startedAt: start, chunkCount: 2, chunkSeconds: 2, withSystemLane: false)

        let engine = FakeTranscriber()
        engine.textByFilename = ["0001.wav": "just me", "0002.wav": "still just me"]
        let diarizer = SpyDiarizer()
        diarizer.turnsToReturn = [MeetingDiarizer.Turn(speaker: "spk_a", start: 0, end: 1)]
        let coordinator = makeCoordinator(store: store, engine: engine, diarizer: diarizer)
        let workspace = makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let chunks = store.chunks(session: session)
        let micSegments = await coordinator.buildMicSegments(chunks: chunks, meetingID: session.id, sessionStartedAt: session.startedAt)
        let systemResult = await coordinator.buildSystemSegments(
            chunks: chunks, meetingID: session.id, sessionStartedAt: session.startedAt, workspace: workspace
        )

        XCTAssertEqual(micSegments.count, 2)
        XCTAssertNil(systemResult, "no system chunks must produce no system-lane result, not an empty placeholder")
        // The diarizer must never even be reached: buildSystemSegments bails
        // out on the empty system-chunk list before touching it.
        XCTAssertEqual(diarizer.callCount, 0)

        try store.writeSegments(micSegments, for: session.id)
        let read = store.readSegments(for: session.id)
        XCTAssertEqual(read.count, 2)
        XCTAssertTrue(read.allSatisfy { $0.lane == .mic })
    }

    // MARK: - Ordinals and ids

    /// Ordinals (and therefore ids) are assigned per lane, starting at 0, and
    /// stay unique and stable within that lane.
    func testOrdinalsAndIdsAreUniqueAndStablePerLane() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let session = try makeSession(store: store, startedAt: start, chunkCount: 3, chunkSeconds: 2, withSystemLane: true)

        let engine = FakeTranscriber()
        engine.textByFilename = [
            "0001.wav": "a", "0002.wav": "b", "0003.wav": "c",
            "system-turn-0.wav": "x", "system-turn-1.wav": "y"
        ]
        let diarizer = SpyDiarizer()
        diarizer.turnsToReturn = [
            MeetingDiarizer.Turn(speaker: "spk_a", start: 0.2, end: 1),
            MeetingDiarizer.Turn(speaker: "spk_b", start: 2.2, end: 3)
        ]
        let coordinator = makeCoordinator(store: store, engine: engine, diarizer: diarizer)
        let workspace = makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let chunks = store.chunks(session: session)
        let micSegments = await coordinator.buildMicSegments(chunks: chunks, meetingID: session.id, sessionStartedAt: session.startedAt)
        let systemResultRaw = await coordinator.buildSystemSegments(
            chunks: chunks, meetingID: session.id, sessionStartedAt: session.startedAt, workspace: workspace
        )
        let systemResult = try XCTUnwrap(systemResultRaw)

        XCTAssertEqual(
            micSegments.map(\.segmentID),
            (0..<3).map { MeetingSegment.id(meetingID: session.id, lane: .mic, ordinal: $0) }
        )
        XCTAssertEqual(
            systemResult.segments.map(\.segmentID),
            (0..<2).map { MeetingSegment.id(meetingID: session.id, lane: .system, ordinal: $0) }
        )

        let allIDs = micSegments.map(\.segmentID) + systemResult.segments.map(\.segmentID)
        XCTAssertEqual(Set(allIDs).count, allIDs.count, "ids must be unique across both lanes")

        // Writing and reading back must not disturb the ids.
        try store.writeSegments(micSegments, for: session.id)
        try store.writeSegments(systemResult.segments, for: session.id)
        let read = store.readSegments(for: session.id)
        XCTAssertEqual(Set(read.map(\.segmentID)).count, read.count)
        XCTAssertEqual(read.map(\.segmentID).sorted(), allIDs.sorted())
    }

    // MARK: - Language

    /// Language comes from the same `NLLanguageRecognizer` call the engine's
    /// own auto-detect path already uses - no bespoke detection added here.
    func testLanguageIsDetectedFromTheTranscribedText() {
        XCTAssertEqual(MeetingCoordinator.detectedLanguage(for: "Це тестове речення українською мовою."), "uk")
        XCTAssertEqual(MeetingCoordinator.detectedLanguage(for: "This is a test sentence written in English."), "en")
    }

    // MARK: - Timeline mapping (pure, no audio)

    func testChunkBoundariesAccumulateChunkDurations() {
        let start = Date(timeIntervalSince1970: 0)
        let chunks = [
            MeetingChunk(index: 0, fileName: "audio/0001.wav", startedAt: start, endedAt: start.addingTimeInterval(2), systemFileName: "audio/0001-system.wav"),
            MeetingChunk(index: 1, fileName: "audio/0002.wav", startedAt: start.addingTimeInterval(2), endedAt: start.addingTimeInterval(5), systemFileName: "audio/0002-system.wav")
        ]
        let boundaries = MeetingCoordinator.chunkBoundaries(systemChunks: chunks)
        XCTAssertEqual(boundaries.map(\.offsetStart), [0, 2])
        XCTAssertEqual(boundaries.map(\.offsetEnd), [2, 5])
        XCTAssertEqual(boundaries.map(\.chunkIndex), [0, 1])
    }

    func testAbsoluteMsAnchorsOnTheContainingChunksOwnStartedAt() {
        let sessionStart = Date(timeIntervalSince1970: 1_000)
        // Chunk 0 starts 10s after the session; chunk 1 starts 12s after.
        let chunks = [
            MeetingChunk(index: 0, fileName: "a", startedAt: sessionStart.addingTimeInterval(10), endedAt: sessionStart.addingTimeInterval(12), systemFileName: "a-system"),
            MeetingChunk(index: 1, fileName: "b", startedAt: sessionStart.addingTimeInterval(12), endedAt: sessionStart.addingTimeInterval(14), systemFileName: "b-system")
        ]
        let boundaries = MeetingCoordinator.chunkBoundaries(systemChunks: chunks)

        // 0.5s into the joined stream is 0.5s into chunk 0: 10.5s after session start.
        XCTAssertEqual(
            MeetingCoordinator.absoluteMs(forJoinedOffset: 0.5, boundaries: boundaries, sessionStartedAt: sessionStart),
            10_500
        )
        // 2.5s into the joined stream is 0.5s into chunk 1: 12.5s after session start.
        XCTAssertEqual(
            MeetingCoordinator.absoluteMs(forJoinedOffset: 2.5, boundaries: boundaries, sessionStartedAt: sessionStart),
            12_500
        )
    }

    /// A dialogue built from the system lane alone is a meeting with the user
    /// edited out: you read the answers and never the questions. Both lanes
    /// were given the same clock precisely so they could be interleaved.
    @MainActor
    func testDialogueInterleavesBothLanesInTimeOrder() {
        let meetingID = "meeting_merged"
        let startedAt = Date(timeIntervalSince1970: 1_000_000)
        func make(_ lane: Lane, _ speaker: String, _ ordinal: Int, _ startMs: Int, _ text: String) -> MeetingSegment {
            MeetingSegment(
                segmentID: MeetingSegment.id(meetingID: meetingID, lane: lane, ordinal: ordinal),
                meetingID: meetingID, speakerID: speaker, profileID: nil,
                startMs: startMs, endMs: startMs + 900, text: text, textEdited: nil,
                language: "uk", sttConfidence: nil, diarizationConfidence: nil,
                isPartial: false, lane: lane, chunkIndex: 0
            )
        }
        let mic = [make(.mic, "You", 0, 0, "ready?"), make(.mic, "You", 1, 4_000, "agreed")]
        let system = [make(.system, "Speaker 1", 0, 2_000, "yes"),
                      make(.system, "Speaker 2", 1, 6_000, "friday then")]

        let dialogue = MeetingCoordinator.dialogue(
            micSegments: mic, systemSegments: system, speakerCount: 3, startedAt: startedAt
        )
        let lines = try! XCTUnwrap(dialogue).text.split(separator: "\n").map(String.init)

        XCTAssertEqual(lines.count, 4)
        XCTAssertTrue(lines[0].contains("You: ready?"), lines[0])
        XCTAssertTrue(lines[1].contains("Speaker 1: yes"), lines[1])
        XCTAssertTrue(lines[2].contains("You: agreed"), lines[2])
        XCTAssertTrue(lines[3].contains("Speaker 2: friday then"), lines[3])
    }

    /// A meeting with no system lane is still a readable transcript.
    @MainActor
    func testDialogueSurvivesAMicOnlyMeeting() {
        let meetingID = "meeting_mic_only"
        let segment = MeetingSegment(
            segmentID: MeetingSegment.id(meetingID: meetingID, lane: .mic, ordinal: 0),
            meetingID: meetingID, speakerID: "You", profileID: nil,
            startMs: 0, endMs: 500, text: "just me", textEdited: nil,
            language: "en", sttConfidence: nil, diarizationConfidence: nil,
            isPartial: false, lane: .mic, chunkIndex: 0
        )
        let dialogue = MeetingCoordinator.dialogue(
            micSegments: [segment], systemSegments: [], speakerCount: 1,
            startedAt: Date(timeIntervalSince1970: 1_000_000)
        )
        XCTAssertTrue(try XCTUnwrap(dialogue).text.contains("You: just me"))
    }

    /// An edit is what a person meant; the dialogue must show it.
    @MainActor
    func testDialogueShowsAnEditRatherThanTheOriginal() {
        let meetingID = "meeting_edited"
        var segment = MeetingSegment(
            segmentID: MeetingSegment.id(meetingID: meetingID, lane: .mic, ordinal: 0),
            meetingID: meetingID, speakerID: "You", profileID: nil,
            startMs: 0, endMs: 500, text: "wisper", textEdited: nil,
            language: "en", sttConfidence: nil, diarizationConfidence: nil,
            isPartial: false, lane: .mic, chunkIndex: 0
        )
        segment.textEdited = "Whisper"
        let dialogue = MeetingCoordinator.dialogue(
            micSegments: [segment], systemSegments: [], speakerCount: 1,
            startedAt: Date(timeIntervalSince1970: 1_000_000)
        )
        let text = try! XCTUnwrap(dialogue).text
        XCTAssertTrue(text.contains("Whisper"))
        XCTAssertFalse(text.contains("wisper"))
    }
}
