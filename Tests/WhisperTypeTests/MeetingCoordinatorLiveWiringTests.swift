import AVFoundation
import XCTest
@testable import AEDWhisper

/// The wiring `MeetingCoordinator` adds on top of `MeetingRecorder`'s
/// chunk-based recording: starting/stopping the live streaming lane
/// (`start()`/`stop()` -> `LiveTranscript.beginStreaming`/`.stop()`),
/// forwarding what it emits (`onLivePartial`), and the bridge
/// (`LiveTranscribingBridge`) that lets `LiveTranscript` reuse the
/// coordinator's own recogniser.
///
/// A meaningful positive test of "streaming produces a partial" cannot go
/// through a real, automated `MeetingCoordinator.start()`: real ambient
/// audio in a test run is silent, and `LiveTranscript.drainAndEmit` gates
/// on RMS level *before* it ever calls the recogniser (see
/// `LiveTranscriptStreamingTests.testSilenceProducesNoStreamedPartials`) -
/// no fake recogniser can make a silent room speak. So the tests below
/// split the same way the file itself does: the actor mechanics
/// (`beginStreaming`/`stop`/the generation-based drop) are exercised here
/// through the exact bridge `MeetingCoordinator` builds internally, fed
/// loud synthetic audio through a bare `LiveAudioSink` - proving the
/// wiring's *logic* without needing real, audible speech - and only the
/// real start/stop lifecycle itself (mic permission, `AVAudioRecorder`,
/// clean teardown) is exercised through a real `MeetingCoordinator`,
/// gated exactly like `MeetingRecorderTests` gates its own real-hardware
/// tests, since `AVAudioRecorder.record()` hangs indefinitely without mic
/// permission (see that file's own doc comment).
@MainActor
final class MeetingCoordinatorLiveWiringTests: XCTestCase {

    private static var microphoneAvailable: Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    // MARK: - Fakes

    private actor AlwaysRespondingTranscriber: MeetingTranscribing {
        private(set) var callCount = 0
        var textToReturn = "hello from live"
        func transcribeMeeting(audioURL: URL) async throws -> String {
            callCount += 1
            return textToReturn
        }
    }

    /// Returns canned text keyed by the audio file's own name, mirroring
    /// `MeetingCoordinatorSegmentsTests.FakeTranscriber` - used only for
    /// the "final" half of a meeting in these tests, never for the
    /// streaming half.
    private final class FinalTranscriber: MeetingTranscribing {
        var textByFilename: [String: String] = [:]
        var preparationCount = 0
        var phraseCallCount = 0
        func transcribeMeetingPhrase(audioURL: URL, language: String?) async throws -> String {
            phraseCallCount += 1
            return "phrase text"
        }
        func prepareForLiveMeeting() async { preparationCount += 1 }
        func transcribeMeeting(audioURL: URL) async throws -> String {
            textByFilename[audioURL.lastPathComponent] ?? ""
        }
    }

    /// Never talks to a real model - returns instantly, so
    /// `finishIfReady()`'s summary step never blocks a test on Ollama.
    private final class FakeSummarizer: MeetingSummarizing {
        func ask(_ prompt: String, timeout: TimeInterval) async throws -> String {
            "summary"
        }
    }

    /// Every call to `transcribeMeeting` suspends until `release()` is
    /// called, mirroring `LiveTranscriptTests`' own `FakeRecognizer` - used
    /// here through `LiveTranscribingBridge` rather than directly against
    /// `LivePartialRecognizing`, to prove the drop-on-stop guarantee holds
    /// through the actual bridge type the coordinator wires in.
    private actor HoldableTranscriber: MeetingTranscribing {
        private var gate: CheckedContinuation<Void, Never>?
        private var shouldGate = false

        func holdUntilReleased() {
            shouldGate = true
        }

        func release() {
            gate?.resume()
            gate = nil
        }

        func transcribeMeeting(audioURL: URL) async throws -> String {
            if shouldGate {
                await withCheckedContinuation { continuation in
                    gate = continuation
                }
            }
            return "late text"
        }
    }

    // MARK: - Fixtures

    private func makeStore() -> (MeetingStore, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("meeting-coordinator-live-wiring-\(UUID().uuidString)", isDirectory: true)
        return (MeetingStore(rootDirectory: root), root)
    }

    /// Loud enough (well above `LiveTranscript.silenceRMSThreshold`) to
    /// read as speech - mirrors `LiveTranscriptStreamingTests`' own helper.
    private func makeFloatBuffer(sampleRate: Double, frameCount: Int, amplitude: Float) -> AVAudioPCMBuffer {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)),
              let channelData = buffer.floatChannelData else {
            fatalError("could not build a test float buffer")
        }
        buffer.frameLength = AVAudioFrameCount(frameCount)
        for i in 0..<frameCount {
            channelData[0][i] = amplitude * Float(sin(Double(i) * 0.15))
        }
        return buffer
    }

    // MARK: - The bridge

    /// `LiveTranscribingBridge` must forward `transcribePartial` straight
    /// to the wrapped `MeetingTranscribing.transcribeMeeting` - the same
    /// audio URL in, the same text (or error) back out.
    func testLiveTranscribingBridgeForwardsToTranscribeMeeting() async throws {
        let transcriber = FinalTranscriber()
        transcriber.textByFilename = ["clip.wav": "bridged text"]
        let bridge = LiveTranscribingBridge(engine: transcriber)
        await bridge.prepareForLiveMeeting()

        let url = URL(fileURLWithPath: "/tmp/clip.wav")
        let text = try await bridge.transcribePartial(audioURL: url, language: nil)

        XCTAssertEqual(text, "bridged text")
        XCTAssertEqual(transcriber.preparationCount, 0)
    }

    func testPhraseBridgePreparesAndUsesTheOptimizedLocalRoute() async throws {
        let transcriber = FinalTranscriber()
        let bridge = LiveTranscribingBridge(engine: transcriber, phraseEndEnabled: true)
        await bridge.prepareForLiveMeeting()
        let text = try await bridge.transcribePartial(audioURL: URL(fileURLWithPath: "/tmp/clip.wav"), language: "en")
        XCTAssertEqual(text, "phrase text")
        XCTAssertEqual(transcriber.preparationCount, 1)
        XCTAssertEqual(transcriber.phraseCallCount, 1)
    }

    // MARK: - Partials never reach the store

    /// Streamed partials, driven through the exact bridge
    /// `MeetingCoordinator` wires internally, fed loud synthetic audio so
    /// they actually have something to emit, are proven `isPartial == true`
    /// and never touch `MeetingStore`. The other half of the same
    /// invariant - what `MeetingCoordinator` actually writes - is checked
    /// against the real `buildMicSegments`/`writeSegments` path, unchanged
    /// by this wiring: together, a full meeting's worth of both streamed
    /// partials and a final segment, and only the final one is ever found
    /// in the store.
    func testStreamedPartialsNeverReachTheStoreWhileFinalSegmentsDo() async throws {
        let liveTranscriber = AlwaysRespondingTranscriber()
        let live = LiveTranscript(recognizer: LiveTranscribingBridge(engine: liveTranscriber), pollInterval: 0.15)
        var receivedPartials: [MeetingSegment] = []
        await live.setOnPartial { receivedPartials.append($0) }

        let sink = LiveAudioSink()
        sink.setMicSampleRate(16_000)
        let sessionStart = Date(timeIntervalSince1970: 1_700_000_000)
        let liveSession = MeetingSession(id: "wiring-live", startedAt: sessionStart, endedAt: nil)
        await live.beginStreaming(session: liveSession, sink: sink)

        for _ in 0..<15 {
            sink.appendMic(makeFloatBuffer(sampleRate: 16_000, frameCount: 1_600, amplitude: 0.4))
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        await live.stop()

        XCTAssertFalse(receivedPartials.isEmpty, "loud synthetic audio must produce at least one streamed partial through the bridge")
        XCTAssertTrue(receivedPartials.allSatisfy(\.isPartial), "everything the streaming lane emits must be marked partial")

        // The final half: a real chunk, transcribed and written the same
        // way `finishIfReady()` does, through `MeetingCoordinator` itself -
        // this wiring never touches that path.
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let finalSession = try store.startSession(now: sessionStart)
        let micURL = try store.makeChunkURL(session: finalSession, index: 0)
        try Data(repeating: 0, count: 64).write(to: micURL)
        _ = try store.appendChunk(
            session: finalSession,
            fileURL: micURL,
            startedAt: sessionStart,
            endedAt: sessionStart.addingTimeInterval(2),
            systemFileURL: nil
        )

        let finalEngine = FinalTranscriber()
        finalEngine.textByFilename = ["0001.wav": "the real line"]
        let coordinator = MeetingCoordinator(engine: finalEngine, corrector: FakeSummarizer(), store: store)
        let chunks = store.chunks(session: finalSession)
        let finalSegments = await coordinator.buildMicSegments(
            chunks: chunks, meetingID: finalSession.id, sessionStartedAt: finalSession.startedAt
        )
        try store.writeSegments(finalSegments, for: finalSession.id)

        let stored = store.transcript(for: finalSession.id)
        XCTAssertFalse(stored.isEmpty)
        XCTAssertTrue(stored.allSatisfy { !$0.isPartial }, "every segment actually persisted must be final, never a partial")

        let storedIDs = Set(stored.map(\.segmentID))
        for partial in receivedPartials {
            XCTAssertFalse(storedIDs.contains(partial.segmentID), "a partial's id must never appear among the segments actually persisted")
        }
    }

    // MARK: - Drop on stop

    /// A recognition already in flight through the bridge when `stop()`
    /// runs must never be delivered once it resolves - the same
    /// generation-based guarantee `LiveTranscriptTests
    /// .testStoppingMidStreamDropsAnInFlightResultRatherThanDeliveringItStale`
    /// proves directly against `LivePartialRecognizing`, reproduced here
    /// through the actual `LiveTranscribingBridge` this wiring uses.
    func testPartialResolvingAfterStopThroughTheBridgeIsDropped() async throws {
        let transcriber = HoldableTranscriber()
        await transcriber.holdUntilReleased()
        let live = LiveTranscript(recognizer: LiveTranscribingBridge(engine: transcriber), pollInterval: 0.1)
        var received: [MeetingSegment] = []
        await live.setOnPartial { received.append($0) }

        let sink = LiveAudioSink()
        sink.setMicSampleRate(16_000)
        let session = MeetingSession(id: "late-drop", startedAt: Date(), endedAt: nil)
        await live.beginStreaming(session: session, sink: sink)

        sink.appendMic(makeFloatBuffer(sampleRate: 16_000, frameCount: 4_800, amplitude: 0.4))
        // Long enough for a tick to drain the buffer and call into the
        // (now gated) recogniser, so the call is genuinely in flight.
        try await Task.sleep(nanoseconds: 300_000_000)

        await live.stop()
        await transcriber.release()
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertTrue(received.isEmpty, "a partial whose recognition resolves after stop() must never be delivered")
    }

    // MARK: - Real start/stop lifecycle

    /// Starting a real meeting begins the live lane alongside the
    /// chunk-based one, and stopping tears both down cleanly: no partial
    /// arrives once the meeting has stopped, however long afterward. Gated
    /// on microphone access exactly like `MeetingRecorderTests`, for the
    /// same reason - see this file's own top-of-file note for why a
    /// positive "a partial was emitted" assertion is not meaningful here.
    func testStartingMeetingBeginsStreamingAndStoppingEndsItWithNothingLeftRunning() throws {
        guard Self.microphoneAvailable else {
            throw XCTSkip("microphone access not granted in this environment")
        }

        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = FinalTranscriber()
        let coordinator = MeetingCoordinator(engine: engine, corrector: FakeSummarizer(), store: store)

        var partialCount = 0
        coordinator.onLivePartial = { _ in partialCount += 1 }

        // The recorder refuses honestly when Core Audio will not open the
        // device within `MeetingRecorder.halTimeout` (decision 94), and on a
        // host that reports the microphone authorised while refusing the
        // audio queue that is an environment limit, not a wiring bug.
        guard coordinator.start() else {
            throw XCTSkip("the meeting recorder could not open the microphone in this environment")
        }
        XCTAssertTrue(coordinator.isRecording)

        let ran = expectation(description: "meeting ran briefly with streaming active")
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.0) { ran.fulfill() }
        wait(for: [ran], timeout: 5.0)

        coordinator.stop()
        XCTAssertFalse(coordinator.isRecording)
        let countAtStop = partialCount

        // Nothing left running: well past several poll intervals after
        // stop, no further partial may arrive.
        let settled = expectation(description: "settled after stop")
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { settled.fulfill() }
        wait(for: [settled], timeout: 5.0)

        XCTAssertEqual(partialCount, countAtStop, "no partial may arrive once the meeting has stopped")
    }
}
