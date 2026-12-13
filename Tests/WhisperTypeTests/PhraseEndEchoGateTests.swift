import XCTest
import AVFoundation
@testable import AEDWhisper

/// The guest coming back out of the speakers must not be labelled "You"
/// while the meeting is still running.
///
/// `EchoGate` was written, tested and then wired into the final pass only.
/// During a call every microphone window was stamped "You" regardless, so a
/// person watching the live transcript without headphones saw their own name
/// against the other side's words, and the correction arrived minutes later
/// with the finished meeting. These tests cover the gate decision and the
/// production streaming path that filters mic PCM before recognition.
final class PhraseEndEchoGateTests: XCTestCase {

    private struct CompleteSemanticVerifier: LivePhraseSemanticVerifying {
        func verify(text: String) async -> LivePhraseSemanticVerdict { .complete }
    }

    private actor PCMRecordingRecognizer: LivePartialRecognizing {
        private(set) var calls: [[Int16]] = []

        func transcribePartial(audioURL: URL, language: String?) async throws -> String {
            let file = try AVAudioFile(forReading: audioURL, commonFormat: .pcmFormatInt16, interleaved: true)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                frameCapacity: AVAudioFrameCount(file.length)),
                  let channel = buffer.int16ChannelData else {
                throw LiveTranscriptStreamingError.bufferCreationFailed
            }
            try file.read(into: buffer)
            calls.append(Array(UnsafeBufferPointer(start: channel[0], count: Int(buffer.frameLength))))
            return "owner phrase"
        }
    }

    private final class SegmentCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [MeetingSegment] = []

        func append(_ segment: MeetingSegment) {
            lock.lock()
            defer { lock.unlock() }
            values.append(segment)
        }

        var segments: [MeetingSegment] {
            lock.lock()
            defer { lock.unlock() }
            return values
        }
    }

    /// A tone, as the system lane would carry it.
    private func tone(count: Int, amplitude: Int16, phase: Double = 0) -> [Int16] {
        (0..<count).map { Int16(Double(amplitude) * sin(Double($0) * 0.15 + phase)) }
    }

    /// Noise that shares nothing with the far end.
    private func unrelated(count: Int, amplitude: Int16) -> [Int16] {
        (0..<count).map { i in
            let value = sin(Double(i) * 0.037) * cos(Double(i) * 0.011)
            return Int16(Double(amplitude) * value)
        }
    }

    private func floatBuffer(from samples: [Int16]) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                   channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = AVAudioFrameCount(samples.count)
        let channel = buffer.floatChannelData![0]
        for (index, sample) in samples.enumerated() {
            channel[index] = Float(sample) / 32_768
        }
        return buffer
    }

    private func int16Buffer(from samples: [Int16]) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                   channels: 1, interleaved: true)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = AVAudioFrameCount(samples.count)
        let channel = buffer.int16ChannelData![0]
        for (index, sample) in samples.enumerated() { channel[index] = sample }
        return buffer
    }

    func testAMicWindowThatRepeatsTheSystemLaneIsCalledALeak() {
        let gate = EchoGate(sampleRate: 16_000)
        let played = tone(count: 16_000, amplitude: 6_000)
        gate.pushFarEnd(played)
        XCTAssertTrue(
            PhraseEndLiveTranscript.windowIsLeak(gate: gate, samples: played),
            "the same audio the speakers just played is exactly what a leak sounds like"
        )
    }

    func testTheOwnersOwnVoiceIsNotCalledALeak() {
        let gate = EchoGate(sampleRate: 16_000)
        gate.pushFarEnd(tone(count: 16_000, amplitude: 6_000))
        XCTAssertFalse(
            PhraseEndLiveTranscript.windowIsLeak(gate: gate, samples: unrelated(count: 16_000, amplitude: 6_000)),
            "speech that does not correlate with the far end must reach the transcript"
        )
    }

    func testWithNothingPlayingNothingIsALeak() {
        let gate = EchoGate(sampleRate: 16_000)
        XCTAssertFalse(
            PhraseEndLiveTranscript.windowIsLeak(gate: gate, samples: tone(count: 16_000, amplitude: 6_000)),
            "an empty far end cannot explain anything the microphone heard"
        )
    }

    /// The whole window is judged, not just its first tenth of a second.
    /// `EchoGate.pushMic` answers one correlation window at a time and keeps
    /// the rest, so a caller handing it three seconds in one call would get a
    /// verdict about the first 100 ms and silently discard the question about
    /// the other 2.9 s.
    func testALeakLateInTheWindowIsStillFound() {
        let gate = EchoGate(sampleRate: 16_000)
        let played = tone(count: 16_000, amplitude: 6_000)
        gate.pushFarEnd(played)
        var micWindow = unrelated(count: 8_000, amplitude: 6_000)
        micWindow.append(contentsOf: Array(played.suffix(8_000)))
        XCTAssertTrue(
            PhraseEndLiveTranscript.windowIsLeak(gate: gate, samples: micWindow),
            "a leak in the second half of the window counts as a leak"
        )
    }

    func testMixedEchoAndOwnerVoiceSuppressesOnlyCorrelatedSlice() {
        let gate = EchoGate(sampleRate: 16_000)
        let played = tone(count: 16_000, amplitude: 6_000)
        gate.pushFarEnd(played)

        let echoSlice = Array(played.prefix(1_600))
        let ownerVoiceSlice = unrelated(count: 1_600, amplitude: 6_000)
        let filtered = PhraseEndLiveTranscript.filterEchoSlices(
            gate: gate,
            samples: echoSlice + ownerVoiceSlice
        )

        XCTAssertEqual(filtered.suppressedSliceCount, 1)
        XCTAssertEqual(filtered.audioSamples, [Int16](repeating: 0, count: 1_600) + ownerVoiceSlice,
                       "the leaked 100 ms keeps its place as silence while the owner's PCM survives exactly")
    }

    @MainActor
    func testSustainedGuestEchoCompletesPriorOwnerPhraseAndKeepsFilteredAudio() async throws {
        let recognizer = PCMRecordingRecognizer()
        let live = PhraseEndLiveTranscript(recognizer: recognizer, pollInterval: 0.05,
                                  languageSetting: { "en" }, endOfTurn: { _ in true },
                                  semanticVerifier: CompleteSemanticVerifier())
        let received = SegmentCollector()
        await live.setOnCompletedPhrase { received.append($0) }
        let sink = LiveAudioSink()
        sink.setMicSampleRate(16_000)
        await live.beginStreaming(
            session: MeetingSession(id: "echo-endpoint-test", startedAt: Date(timeIntervalSince1970: 1_700_000_000), endedAt: nil),
            sink: sink
        )

        let ownerVoice = unrelated(count: 1_600, amplitude: 6_000)
        for _ in 0..<2 {
            sink.appendMic(floatBuffer(from: ownerVoice))
            sink.appendSystem(int16Buffer(from: [Int16](repeating: 0, count: 1_600)))
            try await Task.sleep(nanoseconds: 80_000_000)
        }

        // Sustained correlated echo supplies silence after the genuine owner speech.
        for _ in 0..<8 {
            let guestEcho = tone(count: 1_600, amplitude: 6_000)
            sink.appendSystem(int16Buffer(from: guestEcho))
            sink.appendMic(floatBuffer(from: guestEcho))
            try await Task.sleep(nanoseconds: 80_000_000)
        }

        await live.settleStreamingForTesting()
        for _ in 0..<50 where received.segments.isEmpty {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let segments = received.segments
        let calls = await recognizer.calls
        await live.endStreaming()

        XCTAssertEqual(segments.count, 1, "sustained echo silence must let the prior owner's phrase complete")
        XCTAssertEqual(segments.first?.lane, .mic)
        XCTAssertEqual(segments.first?.speakerID, "You")
        XCTAssertEqual(calls.count, 1)
        let samples = try XCTUnwrap(calls.first)
        XCTAssertEqual(Array(samples.prefix(3_200)), ownerVoice + ownerVoice,
                       "the owner's original samples must reach recognition unchanged")
        XCTAssertGreaterThanOrEqual(samples.count, 3_200 + 4_800,
                                    "the frozen candidate must include the 300 ms acoustic confirmation gap")
        XCTAssertTrue(samples.dropFirst(3_200).allSatisfy { $0 == 0 },
                      "correlated guest echo must be zeroed throughout the owner's completed phrase")
    }
}
