import AVFoundation
import XCTest
@testable import AEDWhisper

/// The streaming half of `LiveTranscript` - `beginStreaming`/`tick`/
/// `drainAndEmit` - reached through the exact realtime-safe surface a real
/// meeting feeds it: a `LiveAudioSink` fed directly with synthetic
/// `AVAudioPCMBuffer`s, the same call `SystemAudioTap.onBuffer` and
/// `MeetingRecorder`'s mic engine tap make in the real app. No real audio
/// hardware is touched here - these tests are unconditional, unlike the
/// hardware-dependent tests in `SystemAudioTapTests`/`MeetingRecorderTests`.
@MainActor
final class LiveTranscriptStreamingTests: XCTestCase {

    // MARK: - Fake recognizer

    /// Returns a fixed line of text for every non-empty request and
    /// records, for each call, the sample rate and channel count of the
    /// WAV it was actually handed - so a test can prove the mic lane's
    /// native-rate audio really was resampled to the streaming target
    /// before reaching the recogniser, not just that *something* arrived.
    private actor RecordingRecognizer: LivePartialRecognizing {
        struct Call {
            let sampleRate: Double
            let channelCount: AVAudioChannelCount
            let frameCount: AVAudioFramePosition
        }
        private(set) var calls: [Call] = []
        var textToReturn = "hello there"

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

    // MARK: - Synthetic buffers

    /// A buffer of a plain sine tone at `amplitude` (peak, -1...1) - loud
    /// enough (well above `LiveTranscript.silenceRMSThreshold`) to read as
    /// speech when `amplitude` is anything but near-zero.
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
        MeetingSession(id: "streaming-test", startedAt: start, endedAt: nil)
    }

    // MARK: - Speech produces partials

    /// Feeding the sink real speech-level mic buffers at the sink's own
    /// native rate (no resampling ambiguity - rate is 16 kHz, matching the
    /// stream target 1:1) must, once `pollInterval` has elapsed, produce a
    /// partial through `onPartial` - stamped exactly like a chunk-based
    /// partial (`isPartial == true`, `speakerID == "You"`, `lane == .mic`).
    func testStreamingEmitsPartialsWhileSpeechIsPresent() async throws {
        let recognizer = RecordingRecognizer()
        let live = LiveTranscript(recognizer: recognizer, pollInterval: 0.15)
        var received: [MeetingSegment] = []
        await live.setOnPartial { received.append($0) }

        let sink = LiveAudioSink()
        sink.setMicSampleRate(16_000)
        await live.beginStreaming(session: makeSession(), sink: sink)

        // ~1.5 s of speech-level audio, fed in small buffers over real time,
        // the way a real tap would deliver it.
        for _ in 0..<15 {
            sink.appendMic(makeFloatBuffer(sampleRate: 16_000, frameCount: 1_600, amplitude: 0.4))
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        await live.endStreaming()

        XCTAssertFalse(received.isEmpty, "speech-level audio must produce at least one streamed partial")
        for segment in received {
            XCTAssertTrue(segment.isPartial)
            XCTAssertEqual(segment.lane, .mic)
            XCTAssertEqual(segment.speakerID, "You")
            XCTAssertTrue(segment.segmentID.hasPrefix("partial-"))
        }

        let calls = await recognizer.calls
        XCTAssertFalse(calls.isEmpty)
        for call in calls {
            XCTAssertEqual(call.sampleRate, 16_000, accuracy: 0.1)
            XCTAssertEqual(call.channelCount, 1)
            XCTAssertGreaterThan(call.frameCount, 0)
        }
    }

    /// The system lane streams too, labelled the bare `Speaker` with no
    /// number - same rule as the chunk-based path.
    func testSystemLaneStreamsAsBareSpeaker() async throws {
        let recognizer = RecordingRecognizer()
        let live = LiveTranscript(recognizer: recognizer, pollInterval: 0.15)
        var received: [MeetingSegment] = []
        await live.setOnPartial { received.append($0) }

        let sink = LiveAudioSink()
        await live.beginStreaming(session: makeSession(), sink: sink)

        for _ in 0..<15 {
            sink.appendSystem(makeInt16Buffer(frameCount: 1_600, amplitude: 12_000))
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        await live.endStreaming()

        XCTAssertFalse(received.isEmpty)
        for segment in received {
            XCTAssertEqual(segment.lane, .system)
            XCTAssertEqual(segment.speakerID, "Speaker")
            XCTAssertFalse(segment.speakerID.contains(where: \.isNumber))
        }
    }

    // MARK: - Silence

    /// Buffers at near-zero amplitude never clear `silenceRMSThreshold`, so
    /// no partial is ever produced for them - "nothing while silent",
    /// using the level already in the samples, no VAD model involved.
    func testSilenceProducesNoStreamedPartials() async throws {
        let recognizer = RecordingRecognizer()
        let live = LiveTranscript(recognizer: recognizer, pollInterval: 0.15)
        var received: [MeetingSegment] = []
        await live.setOnPartial { received.append($0) }

        let sink = LiveAudioSink()
        sink.setMicSampleRate(16_000)
        await live.beginStreaming(session: makeSession(), sink: sink)

        for _ in 0..<15 {
            sink.appendMic(makeFloatBuffer(sampleRate: 16_000, frameCount: 1_600, amplitude: 0.0005))
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        await live.endStreaming()

        XCTAssertTrue(received.isEmpty, "near-silent audio must never produce a streamed partial")
        let calls = await recognizer.calls
        XCTAssertTrue(calls.isEmpty, "the recogniser must never even be asked about a silent window")
    }

    // MARK: - Mic resampling

    /// The mic lane's native rate need not be 16 kHz - a real `AVAudioEngine`
    /// input node on this hardware reports 48 kHz. Feeding the sink 48 kHz
    /// buffers must still, after resampling inside `drainAndEmit`, hand the
    /// recogniser a 16 kHz mono file, never the native-rate audio raw.
    func testMicNativeRateIsResampledToStreamingTargetBeforeTranscribing() async throws {
        let recognizer = RecordingRecognizer()
        let live = LiveTranscript(recognizer: recognizer, pollInterval: 0.15)
        var received: [MeetingSegment] = []
        await live.setOnPartial { received.append($0) }

        let sink = LiveAudioSink()
        sink.setMicSampleRate(48_000)
        await live.beginStreaming(session: makeSession(), sink: sink)

        for _ in 0..<15 {
            sink.appendMic(makeFloatBuffer(sampleRate: 48_000, frameCount: 4_800, amplitude: 0.4))
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        await live.endStreaming()

        XCTAssertFalse(received.isEmpty)
        let calls = await recognizer.calls
        XCTAssertFalse(calls.isEmpty)
        for call in calls {
            XCTAssertEqual(call.sampleRate, 16_000, accuracy: 0.1, "the recogniser must always see the streaming target rate, never the mic's native 48 kHz")
        }
    }

    // MARK: - endStreaming

    /// Once `endStreaming()` has run, nothing more is ever delivered -
    /// buffers fed to the sink afterwards (a lagging producer that has not
    /// noticed the stop yet) must never surface as a partial.
    func testEndStreamingStopsFurtherPartials() async throws {
        let recognizer = RecordingRecognizer()
        let live = LiveTranscript(recognizer: recognizer, pollInterval: 0.1)
        var received: [MeetingSegment] = []
        await live.setOnPartial { received.append($0) }

        let sink = LiveAudioSink()
        sink.setMicSampleRate(16_000)
        await live.beginStreaming(session: makeSession(), sink: sink)
        sink.appendMic(makeFloatBuffer(sampleRate: 16_000, frameCount: 4_800, amplitude: 0.4))
        try await Task.sleep(nanoseconds: 400_000_000)
        await live.endStreaming()
        let countAtEnd = received.count

        // Feed more speech-level audio after streaming has ended, and wait
        // well past several poll intervals' worth of time.
        for _ in 0..<10 {
            sink.appendMic(makeFloatBuffer(sampleRate: 16_000, frameCount: 1_600, amplitude: 0.4))
            try await Task.sleep(nanoseconds: 100_000_000)
        }

        XCTAssertEqual(received.count, countAtEnd, "no partial may arrive once endStreaming() has run")
    }

    // MARK: - Measured cadence

    /// Not "should be about a second" - the actual, real-clock cadence
    /// this pipeline achieves. Continuous speech-level audio is fed in
    /// realistically small buffers over real wall-clock time (a
    /// `pollInterval` short enough to keep the suite fast, but the
    /// intervals measured are real `Date` deltas between real, separately
    /// scheduled `Task.sleep`-driven ticks - not simulated). The full set
    /// of measured deltas is asserted loosely (never near-zero, never
    /// wildly larger than the configured interval) and also reported to
    /// stderr so the real numbers are visible in the test log rather than
    /// only inside a passing assertion.
    func testMeasuredStreamingCadence() async throws {
        let pollInterval: TimeInterval = 0.2
        let recognizer = RecordingRecognizer()
        let live = LiveTranscript(recognizer: recognizer, pollInterval: pollInterval)
        var timestamps: [Date] = []
        await live.setOnPartial { _ in timestamps.append(Date()) }

        let sink = LiveAudioSink()
        sink.setMicSampleRate(16_000)
        let start = Date()
        await live.beginStreaming(session: makeSession(), sink: sink)

        // Continuous speech for ~2.4 s, delivered in ~50 ms buffers - a
        // realistic delivery rate for a real audio tap.
        for _ in 0..<48 {
            sink.appendMic(makeFloatBuffer(sampleRate: 16_000, frameCount: 800, amplitude: 0.4))
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        await live.endStreaming()

        XCTAssertGreaterThanOrEqual(timestamps.count, 3, "at least a few partials should have landed over ~2.7 s of continuous speech")

        var deltas: [TimeInterval] = []
        for i in 1..<timestamps.count {
            deltas.append(timestamps[i].timeIntervalSince(timestamps[i - 1]))
        }
        let firstDelay = timestamps.first.map { $0.timeIntervalSince(start) } ?? -1

        let cadenceReport = "MEASURED CADENCE: pollInterval=\(pollInterval)s firstPartialAfter=\(firstDelay)s "
            + "count=\(timestamps.count) deltas=\(deltas)\n"
        FileHandle.standardError.write(Data(cadenceReport.utf8))

        // Loose bounds: every gap between consecutive partials must be
        // clearly nonzero (real recognition + I/O work happened, this was
        // not a same-instant double-fire) and must not have silently
        // stalled to many multiples of the configured interval.
        for delta in deltas {
            XCTAssertGreaterThan(delta, pollInterval * 0.3, "partials arrived unrealistically close together: \(deltas)")
            XCTAssertLessThan(delta, pollInterval * 6, "cadence stalled far beyond the configured interval: \(deltas)")
        }
    }
}
