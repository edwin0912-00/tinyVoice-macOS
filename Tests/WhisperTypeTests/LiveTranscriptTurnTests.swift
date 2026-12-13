import AVFoundation
import XCTest
@testable import AEDWhisper

/// Tests the end-of-turn detection wiring in LiveTranscript (decision 84, decision 9x).
/// Partials are flushed when a person finishes speaking (Smart Turn v3.2 condition:
/// >= 300 ms silence after speech AND detector says turn is complete), rather than
/// waiting for the 3 s window timer alone. When turn detection is not injected or disabled,
/// the 3 s timer cadence stands unchanged.
@MainActor
final class LiveTranscriptTurnTests: XCTestCase {

    private actor RecordingRecognizer: LivePartialRecognizing {
        struct Call {
            let sampleRate: Double
            let channelCount: AVAudioChannelCount
            let frameCount: AVAudioFramePosition
        }
        private(set) var calls: [Call] = []
        var textToReturn = "finished sentence"

        func transcribePartial(audioURL: URL, language: String?) async throws -> String {
            let file = try AVAudioFile(forReading: audioURL)
            calls.append(Call(
                sampleRate: file.fileFormat.sampleRate,
                channelCount: file.fileFormat.channelCount,
                frameCount: file.length
            ))
            return textToReturn
        }
    }

    private final class TurnDetectorStub: @unchecked Sendable {
        let returnDecision: Bool
        private let lock = NSLock()
        private(set) var callCounts = 0
        private(set) var recordedSampleCounts: [Int] = []

        init(returnDecision: Bool) {
            self.returnDecision = returnDecision
        }

        func recordCall(sampleCount: Int) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            callCounts += 1
            recordedSampleCounts.append(sampleCount)
            return returnDecision
        }
    }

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

    private func makeInt16Buffer(frameCount: Int, amplitude: Int16) -> AVAudioPCMBuffer {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)),
              let channelData = buffer.int16ChannelData else {
            fatalError("could not build a test int16 buffer")
        }
        buffer.frameLength = AVAudioFrameCount(frameCount)
        for i in 0..<frameCount {
            channelData[0][i] = Int16(Double(amplitude) * sin(Double(i) * 0.15))
        }
        return buffer
    }

    private func makeSession(start: Date = Date(timeIntervalSince1970: 1_700_000_000)) -> MeetingSession {
        MeetingSession(id: "turn-wiring-test", startedAt: start, endedAt: nil)
    }

    // MARK: - 1. End of turn after 1.2 s speech + 300 ms silence emits before 3 s tick

    func testEndOfTurnAfterSpeechAndSilenceEmitsPartialBeforeTimerTick() async throws {
        let recognizer = RecordingRecognizer()
        let stub = TurnDetectorStub(returnDecision: true)
        let live = LiveTranscript(
            recognizer: recognizer,
            pollInterval: 3.0,
            endOfTurn: { samples in
                stub.recordCall(sampleCount: samples.count)
            }
        )
        var received: [MeetingSegment] = []
        await live.setOnPartial { received.append($0) }

        let sink = LiveAudioSink()
        sink.setMicSampleRate(16_000)
        let session = makeSession()
        await live.beginStreaming(session: session, sink: sink)

        // 1.2 s of speech = 19,200 samples at 16 kHz
        sink.appendMic(makeFloatBuffer(sampleRate: 16_000, frameCount: 19_200, amplitude: 0.4))
        try await Task.sleep(nanoseconds: 60_000_000)

        // Still during speech: silence condition has not been met yet
        XCTAssertTrue(received.isEmpty, "No partial should be emitted during active speech before 3 s window")

        // 300 ms of silence = 4,800 samples at 16 kHz (amplitude 0.0005 < silenceRMSThreshold 0.01)
        sink.appendMic(makeFloatBuffer(sampleRate: 16_000, frameCount: 4_800, amplitude: 0.0005))
        try await Task.sleep(nanoseconds: 120_000_000)

        await live.endStreaming()

        // 3.0 s timer did not expire (elapsed wall-clock time < 0.3 s).
        // But end-of-turn was detected and emitted the partial now.
        XCTAssertEqual(received.count, 1, "Must emit partial when turn completes before 3 s timer")
        let first = try XCTUnwrap(received.first)
        XCTAssertEqual(first.lane, .mic)
        XCTAssertEqual(first.speakerID, "You")
        XCTAssertTrue(first.isPartial)
        XCTAssertEqual(first.text, "finished sentence")
        XCTAssertGreaterThanOrEqual(stub.callCounts, 1, "Turn detector must have been called")
        XCTAssertGreaterThan(stub.recordedSampleCounts.first ?? 0, 0)
    }

    // MARK: - 2. Mid-sentence pause (detector says false) waits for the timer tick

    func testMidSentencePauseWaitsForTimerTick() async throws {
        let recognizer = RecordingRecognizer()
        let stub = TurnDetectorStub(returnDecision: false) // Mid-sentence pause: detector says false
        let live = LiveTranscript(
            recognizer: recognizer,
            pollInterval: 1.0, // 1.0 s timer
            endOfTurn: { samples in
                stub.recordCall(sampleCount: samples.count)
            }
        )
        var received: [MeetingSegment] = []
        await live.setOnPartial { received.append($0) }

        let sink = LiveAudioSink()
        sink.setMicSampleRate(16_000)
        await live.beginStreaming(session: makeSession(), sink: sink)

        // 0.5 s of speech = 8,000 samples at 16 kHz
        sink.appendMic(makeFloatBuffer(sampleRate: 16_000, frameCount: 8_000, amplitude: 0.4))
        try await Task.sleep(nanoseconds: 80_000_000)

        // 300 ms of silence = 4,800 samples at 16 kHz (total 0.8 s < 1.0 s pollInterval)
        sink.appendMic(makeFloatBuffer(sampleRate: 16_000, frameCount: 4_800, amplitude: 0.0005))
        try await Task.sleep(nanoseconds: 120_000_000)

        // Detector called and said false: mid-sentence pause must NOT emit early
        XCTAssertGreaterThanOrEqual(stub.callCounts, 1, "Turn detector must be consulted after 300 ms silence")
        XCTAssertTrue(received.isEmpty, "Mid-sentence pause where detector says false must not emit early")

        // Now append another 0.4 s (total 1.2 s >= 1.0 s pollInterval) to trigger timer tick
        sink.appendMic(makeFloatBuffer(sampleRate: 16_000, frameCount: 6_400, amplitude: 0.0005))
        try await Task.sleep(nanoseconds: 120_000_000)
        await live.endStreaming()

        // Partial is emitted on timer tick as today
        XCTAssertEqual(received.count, 1, "Must emit on timer tick when mid-sentence pause does not complete turn")
        XCTAssertEqual(received.first?.lane, .mic)
        XCTAssertEqual(received.first?.speakerID, "You")
    }

    // MARK: - 3. Detector called at most once per 300 ms

    func testDetectorCalledAtMostOncePer300ms() async throws {
        let recognizer = RecordingRecognizer()
        let stub = TurnDetectorStub(returnDecision: false)
        let live = LiveTranscript(
            recognizer: recognizer,
            pollInterval: 3.0,
            endOfTurn: { samples in
                stub.recordCall(sampleCount: samples.count)
            }
        )
        let sink = LiveAudioSink()
        sink.setMicSampleRate(16_000)
        await live.beginStreaming(session: makeSession(), sink: sink)

        // 1.2 s of speech
        sink.appendMic(makeFloatBuffer(sampleRate: 16_000, frameCount: 19_200, amplitude: 0.4))
        try await Task.sleep(nanoseconds: 60_000_000)

        // 700 ms of silence delivered in 100 ms buffers
        for _ in 0..<7 {
            sink.appendMic(makeFloatBuffer(sampleRate: 16_000, frameCount: 1_600, amplitude: 0.0005))
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        await live.endStreaming()

        // Over 700 ms of silence after speech, detector can only fire at 300 ms and 600 ms (at most 2 times)
        XCTAssertEqual(stub.callCounts, 2, "Detector must be called at most once per 300 ms (expected 2 calls over 700 ms)")
    }

    // MARK: - 4. No detector injected -> behaviour identical to today's tests

    func testNoDetectorInjectedPreservesTimerCadence() async throws {
        let recognizer = RecordingRecognizer()
        // No endOfTurn injected
        let live = LiveTranscript(recognizer: recognizer, pollInterval: 0.2)
        var received: [MeetingSegment] = []
        await live.setOnPartial { received.append($0) }

        let sink = LiveAudioSink()
        sink.setMicSampleRate(16_000)
        await live.beginStreaming(session: makeSession(), sink: sink)

        // 1.2 s of speech + 300 ms silence
        sink.appendMic(makeFloatBuffer(sampleRate: 16_000, frameCount: 19_200, amplitude: 0.4))
        try await Task.sleep(nanoseconds: 100_000_000)
        sink.appendMic(makeFloatBuffer(sampleRate: 16_000, frameCount: 4_800, amplitude: 0.0005))
        try await Task.sleep(nanoseconds: 150_000_000)

        await live.endStreaming()

        // Without injected detector, behaves identically to today's timer-based streaming
        XCTAssertFalse(received.isEmpty, "Timer-based emission must produce partials as today")
        for segment in received {
            XCTAssertEqual(segment.lane, .mic)
            XCTAssertEqual(segment.speakerID, "You")
            XCTAssertTrue(segment.isPartial)
        }
    }

    // MARK: - 5. System lane gets the same rule

    func testSystemLaneEndOfTurnEmitsPartialBeforeTimerTick() async throws {
        let recognizer = RecordingRecognizer()
        let stub = TurnDetectorStub(returnDecision: true)
        let live = LiveTranscript(
            recognizer: recognizer,
            pollInterval: 3.0,
            endOfTurn: { samples in
                stub.recordCall(sampleCount: samples.count)
            }
        )
        var received: [MeetingSegment] = []
        await live.setOnPartial { received.append($0) }

        let sink = LiveAudioSink()
        await live.beginStreaming(session: makeSession(), sink: sink)

        // 1.2 s of system speech (Int16, 16 kHz)
        sink.appendSystem(makeInt16Buffer(frameCount: 19_200, amplitude: 12_000))
        try await Task.sleep(nanoseconds: 60_000_000)

        // 300 ms of system silence (Int16, amplitude 5 < silenceRMSThreshold 0.01)
        sink.appendSystem(makeInt16Buffer(frameCount: 4_800, amplitude: 5))
        try await Task.sleep(nanoseconds: 120_000_000)

        await live.endStreaming()

        XCTAssertEqual(received.count, 1, "System lane must emit partial on turn complete before 3 s timer")
        XCTAssertEqual(received.first?.lane, .system)
        XCTAssertEqual(received.first?.speakerID, "Speaker")
        XCTAssertTrue(received.first?.isPartial ?? false)
    }

    // MARK: - 6. Flag default in tests

    func testTurnDetectionEnabledFlagDefaultFalseInTests() {
        XCTAssertFalse(LiveTranscript.turnDetectionEnabled, "turnDetectionEnabled must be false in tests unless injected")
    }
}
