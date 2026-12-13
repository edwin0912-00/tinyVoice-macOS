import AVFoundation
import XCTest
@testable import AEDWhisper

/// Tests frozen, voice-aligned endpoint evidence and candidate commits in PhraseEndLiveTranscript.
@MainActor
final class PhraseEndTranscriptTurnTests: XCTestCase {

    private actor RecordingRecognizer: LivePartialRecognizing {
        struct Call {
            let sampleRate: Double
            let channelCount: AVAudioChannelCount
            let frameCount: AVAudioFramePosition
        }
        private(set) var calls: [Call] = []
        var textToReturn = "finished sentence"

        func setTextToReturn(_ text: String) { textToReturn = text }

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

    private actor PreparingRecognizer: LivePartialRecognizing {
        private(set) var preparationCount = 0
        private(set) var cancellationCount = 0
        func prepareForLiveMeeting() async {
            preparationCount += 1
            while !Task.isCancelled { try? await Task.sleep(nanoseconds: 10_000_000) }
            cancellationCount += 1
        }
        func transcribePartial(audioURL: URL, language: String?) async throws -> String {
            "a completed thought"
        }
    }

    private struct FixedSemanticVerifier: LivePhraseSemanticVerifying {
        let verdict: LivePhraseSemanticVerdict
        func verify(text: String) async -> LivePhraseSemanticVerdict { verdict }
    }

    private actor ContextVerifier: LivePhraseSemanticVerifying {
        private(set) var contexts: [String?] = []
        func verify(text: String) async -> LivePhraseSemanticVerdict { .complete }
        func verify(text: String, previousCompletedThought: String?) async -> LivePhraseSemanticVerdict {
            contexts.append(previousCompletedThought)
            return .complete
        }
    }

    private actor SuspendedActivity: LiveSpeechActivityDetecting {
        private var started = false
        private var startWaiter: CheckedContinuation<Void, Never>?
        private var releaseWaiter: CheckedContinuation<Void, Never>?

        func append(_ samples: [Int16], lane: Lane) async throws -> LiveSpeechActivitySnapshot {
            started = true
            startWaiter?.resume()
            startWaiter = nil
            await withCheckedContinuation { releaseWaiter = $0 }
            return LiveSpeechActivitySnapshot(sampleCount: samples.count, lastEnergySpeechSample: 19_200,
                                              lastVADSpeechSample: 19_200, noisePower: 0,
                                              analyzedSampleCount: samples.count)
        }

        func waitForStart() async {
            if started { return }
            await withCheckedContinuation { startWaiter = $0 }
        }

        func release() {
            releaseWaiter?.resume()
            releaseWaiter = nil
        }
    }

    private actor QuietVoicedActivity: LiveSpeechActivityDetecting {
        private var count = 0
        private var voiceEnd: Int?
        func finishSpeech() { voiceEnd = count }
        func append(_ samples: [Int16], lane: Lane) async throws -> LiveSpeechActivitySnapshot {
            count += samples.count
            return LiveSpeechActivitySnapshot(sampleCount: count, lastEnergySpeechSample: min(count, 19_200),
                                              lastVADSpeechSample: voiceEnd ?? count, noisePower: 0.0001,
                                              analyzedSampleCount: count)
        }
    }

    private actor DelayedVoiceConfirmation: LiveSpeechActivityDetecting {
        private var count = 0
        func append(_ samples: [Int16], lane: Lane) async throws -> LiveSpeechActivitySnapshot {
            count += samples.count
            return LiveSpeechActivitySnapshot(sampleCount: count, lastEnergySpeechSample: min(count, 19_200),
                                              lastVADSpeechSample: count >= 16_000 ? 19_200 : nil,
                                              noisePower: 0.0001, analyzedSampleCount: count)
        }
    }

    private actor SecondEvidenceAwaitingConfirmation: LiveSpeechActivityDetecting {
        private let withholdEnergy: Bool
        private var count = 0
        private var energyEnd = 0
        private var allowSecond = false
        init(withholdEnergy: Bool) { self.withholdEnergy = withholdEnergy }
        func confirmSecondEvidence() { allowSecond = true }
        func append(_ samples: [Int16], lane: Lane) async throws -> LiveSpeechActivitySnapshot {
            if let last = samples.lastIndex(where: { $0 != 0 }) { energyEnd = count + last + 1 }
            count += samples.count
            return LiveSpeechActivitySnapshot(sampleCount: count,
                                              lastEnergySpeechSample: withholdEnergy && !allowSecond ? min(energyEnd, 19_200) : energyEnd,
                                              lastVADSpeechSample: !withholdEnergy && !allowSecond ? min(energyEnd, 19_200) : energyEnd,
                                              noisePower: 0, analyzedSampleCount: count)
        }
    }

    private final class ActivityFactorySequence: @unchecked Sendable {
        private let lock = NSLock()
        private let first: any LiveSpeechActivityDetecting
        private let subsequent: any LiveSpeechActivityDetecting
        private var usedFirst = false

        init(first: any LiveSpeechActivityDetecting, subsequent: any LiveSpeechActivityDetecting) {
            self.first = first
            self.subsequent = subsequent
        }

        func make() -> any LiveSpeechActivityDetecting {
            lock.lock(); defer { lock.unlock() }
            if usedFirst { return subsequent }
            usedFirst = true
            return first
        }
    }

    private actor ScriptedSemanticVerifier: LivePhraseSemanticVerifying {
        private var verdicts: [LivePhraseSemanticVerdict]
        private(set) var requests: [String] = []

        init(_ verdicts: [LivePhraseSemanticVerdict]) { self.verdicts = verdicts }

        func verify(text: String) async -> LivePhraseSemanticVerdict {
            requests.append(text)
            return verdicts.isEmpty ? .uncertain : verdicts.removeFirst()
        }
    }

    private actor SuspendedSemanticVerifier: LivePhraseSemanticVerifying {
        private var continuation: CheckedContinuation<LivePhraseSemanticVerdict, Never>?
        private var releasedVerdict: LivePhraseSemanticVerdict?
        private(set) var requestCount = 0
        var isWaiting: Bool { continuation != nil }

        func verify(text: String) async -> LivePhraseSemanticVerdict {
            requestCount += 1
            if let releasedVerdict { return releasedVerdict }
            return await withCheckedContinuation { continuation = $0 }
        }

        func finish(_ verdict: LivePhraseSemanticVerdict) {
            releasedVerdict = verdict
            continuation?.resume(returning: verdict)
            continuation = nil
        }
    }

    private actor FailingRecognizer: LivePartialRecognizing {
        private enum Failure: Error { case unavailable }

        func transcribePartial(audioURL: URL, language: String?) async throws -> String {
            throw Failure.unavailable
        }
    }

    private actor ControlledPreparationVerifier: LivePhraseSemanticVerifying {
        private var releasedPreparations: Set<Int> = []
        private(set) var preparationStartCount = 0
        private(set) var cancelledPreparationIDs: [Int] = []
        private(set) var verificationCount = 0

        func prepare() async {
            let id = preparationStartCount
            preparationStartCount += 1
            while !releasedPreparations.contains(id) {
                if Task.isCancelled {
                    cancelledPreparationIDs.append(id)
                    return
                }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
        }

        func releasePreparation(_ id: Int) { releasedPreparations.insert(id) }

        func verify(text: String) async -> LivePhraseSemanticVerdict {
            verificationCount += 1
            return .complete
        }
    }

    private actor FailedPreparationVerifier: LivePhraseSemanticVerifying {
        private enum Failure: Error { case unavailable }
        private(set) var preparationCount = 0
        private(set) var verificationCount = 0

        func prepare() async {
            preparationCount += 1
            do { try failWarmup() } catch { return }
        }

        func verify(text: String) async -> LivePhraseSemanticVerdict {
            verificationCount += 1
            return .uncertain
        }

        private func failWarmup() throws { throw Failure.unavailable }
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

    private final class TurnProbabilityStub: @unchecked Sendable {
        private let lock = NSLock()
        private var probabilities: [Float]
        private var recordedInputs: [[Float]] = []

        init(_ probabilities: [Float]) { self.probabilities = probabilities }

        func score(_ samples: [Float]) -> Float {
            lock.lock()
            defer { lock.unlock() }
            recordedInputs.append(samples)
            return probabilities.isEmpty ? 0 : probabilities.removeFirst()
        }

        var inputs: [[Float]] {
            lock.lock()
            defer { lock.unlock() }
            return recordedInputs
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

    private func rms(_ samples: ArraySlice<Float>) -> Float {
        guard !samples.isEmpty else { return 0 }
        let energy = samples.reduce(Float.zero) { $0 + $1 * $1 }
        return (energy / Float(samples.count)).squareRoot()
    }

    private func feedSystemCandidate(_ sink: LiveAudioSink, speechSamples: Int = 19_200) async throws {
        sink.appendSystem(makeInt16Buffer(frameCount: speechSamples, amplitude: 12_000))
        try await Task.sleep(nanoseconds: 80_000_000)
        for _ in 0..<2 {
            sink.appendSystem(makeInt16Buffer(frameCount: 4_800, amplitude: 0))
            try await Task.sleep(nanoseconds: 80_000_000)
        }
    }

    private func feedSystemContinuation(_ sink: LiveAudioSink, speechSamples: Int = 8_000) async throws {
        sink.appendSystem(makeInt16Buffer(frameCount: speechSamples, amplitude: 12_000))
        try await Task.sleep(nanoseconds: 80_000_000)
        for _ in 0..<2 {
            sink.appendSystem(makeInt16Buffer(frameCount: 4_800, amplitude: 0))
            try await Task.sleep(nanoseconds: 80_000_000)
        }
    }

    func testClarificationKeepsAcousticContextButASROwnsOnlyItsNewPCM() async throws {
        let recognizer = RecordingRecognizer()
        let verifier = ContextVerifier()
        let probabilities = TurnProbabilityStub(Array(repeating: 0.9, count: 20))
        let live = PhraseEndLiveTranscript(recognizer: recognizer, pollInterval: 0.05,
            languageSetting: { "en" }, semanticVerifier: verifier,
            turnProbability: { probabilities.score($0) })
        var completed: [MeetingSegment] = []
        await live.setOnCompletedPhrase { completed.append($0) }
        let sink = LiveAudioSink()
        await live.beginStreaming(session: makeSession(), sink: sink)
        await recognizer.setTextToReturn("Find a cake recipe")
        try await feedSystemCandidate(sink)
        await live.settleStreamingForTesting()
        await recognizer.setTextToReturn("With high ratings")
        sink.appendSystem(makeInt16Buffer(frameCount: 8_000, amplitude: 6_000))
        await live.settleStreamingForTesting()
        sink.appendSystem(makeInt16Buffer(frameCount: 9_600, amplitude: 0))
        await live.settleStreamingForTesting()
        XCTAssertEqual(completed.count, 2)
        let contexts = await verifier.contexts
        XCTAssertEqual(contexts.count, 2)
        XCTAssertNil(contexts.first ?? nil)
        XCTAssertTrue(contexts.last??.contains("Find a cake recipe") == true)
        let calls = await recognizer.calls
        let secondInput = try XCTUnwrap(probabilities.inputs.last)
        XCTAssertGreaterThan(secondInput.map(abs).max() ?? 0, 0.3,
                             "Acoustic context keeps the preceding stronger voice")
        XCTAssertLessThan(Int(try XCTUnwrap(calls.last?.frameCount)), secondInput.count,
                          "ASR gets only new PCM, not the already accepted thought")
        let freshSink = LiveAudioSink()
        await live.beginStreaming(session: makeSession(), sink: freshSink)
        try await feedSystemCandidate(freshSink)
        await live.settleStreamingForTesting()
        let freshContexts = await verifier.contexts
        XCTAssertNil(freshContexts.last ?? nil, "Another meeting must not inherit accepted context")
        await live.stop()
    }

    func testScratchFailureCannotTurnAContinuationIntoANewRequest() async throws {
        for failDuringAppend in [false, true] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("phrase-storage-failure-\(UUID())")
            defer { try? FileManager.default.removeItem(at: directory) }
            let recognizer = RecordingRecognizer()
            let live = PhraseEndLiveTranscript(recognizer: recognizer, pollInterval: 0.05, languageSetting: { "en" },
                endOfTurn: { _ in true }, semanticVerifier: FixedSemanticVerifier(verdict: .complete),
                audioDirectory: directory)
            var completed: [MeetingSegment] = []
            await live.setOnCompletedPhrase { completed.append($0) }
            let sink = LiveAudioSink()
            await live.beginStreaming(session: makeSession(), sink: sink)
            if failDuringAppend {
                for _ in 0..<9 {
                    sink.appendSystem(makeInt16Buffer(frameCount: 16_000, amplitude: 12_000))
                    try await Task.sleep(nanoseconds: 80_000_000)
                }
            } else { try await feedSystemCandidate(sink) }
            await live.settleStreamingForTesting()
            XCTAssertTrue(completed.isEmpty)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try await feedSystemContinuation(sink)
            await live.settleStreamingForTesting()
            XCTAssertTrue(completed.isEmpty, "Restoring storage must not certify a suffix after lost/untrusted PCM")
            let fresh = LiveAudioSink()
            await live.beginStreaming(session: makeSession(), sink: fresh)
            try await feedSystemCandidate(fresh)
            await live.settleStreamingForTesting()
            XCTAssertEqual(completed.count, 1, "A fresh meeting can recover after storage is available")
            await live.stop()
        }
    }

    func testPreviewRevisionsKeepOneIdentityAndTheNextThoughtGetsAnother() async throws {
        let recognizer = RecordingRecognizer()
        let live = PhraseEndLiveTranscript(recognizer: recognizer, pollInterval: 0.05,
            languageSetting: { "en" }, endOfTurn: { _ in true },
            semanticVerifier: ScriptedSemanticVerifier([.incomplete, .complete, .complete]))
        var previews: [MeetingSegment] = []
        var completed: [MeetingSegment] = []
        await live.setOnPartial { previews.append($0) }
        await live.setOnCompletedPhrase { completed.append($0) }
        let sink = LiveAudioSink()
        await live.beginStreaming(session: makeSession(), sink: sink)
        await recognizer.setTextToReturn("Find a")
        try await feedSystemCandidate(sink)
        await live.settleStreamingForTesting()
        await recognizer.setTextToReturn("Find a cake recipe")
        try await feedSystemContinuation(sink)
        await live.settleStreamingForTesting()
        await recognizer.setTextToReturn("A different thought")
        try await feedSystemContinuation(sink)
        await live.settleStreamingForTesting()
        XCTAssertEqual(previews.count, 3)
        XCTAssertEqual(completed.count, 2)
        if previews.count == 3 {
            XCTAssertEqual(previews[0].segmentID, previews[1].segmentID)
            XCTAssertNotEqual(previews[1].segmentID, previews[2].segmentID)
            XCTAssertEqual(completed.first?.segmentID, previews[1].segmentID)
        }
        await live.stop()
    }

    func testRecognizerPreparationDoesNotBlockRecognitionAndCancelsAtStop() async throws {
        let recognizer = PreparingRecognizer()
        let live = PhraseEndLiveTranscript(recognizer: recognizer, pollInterval: 0.05, languageSetting: { "en" },
                                  endOfTurn: { _ in true },
                                  semanticVerifier: FixedSemanticVerifier(verdict: .complete))
        var completed: [MeetingSegment] = []
        await live.setOnCompletedPhrase { completed.append($0) }
        let sink = LiveAudioSink()
        await live.beginStreaming(session: makeSession(), sink: sink)
        for _ in 0..<100 {
            if await recognizer.preparationCount > 0 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let preparations = await recognizer.preparationCount
        XCTAssertEqual(preparations, 1)
        XCTAssertTrue(completed.isEmpty, "Warm-up must never emit a thought")
        try await feedSystemCandidate(sink)
        await live.settleStreamingForTesting()
        XCTAssertEqual(completed.count, 1, "An unfinished warm-up cannot hold the real ASR queue")
        await live.endStreaming()
        for _ in 0..<100 {
            if await recognizer.cancellationCount > 0 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let cancellations = await recognizer.cancellationCount
        XCTAssertEqual(cancellations, 1)
    }

    // MARK: - 1. End of turn after 1.2 s speech + 300 ms silence emits before 3 s tick

    func testEndOfTurnAfterSpeechAndSilenceEmitsPartialBeforeTimerTick() async throws {
        let recognizer = RecordingRecognizer()
        let stub = TurnDetectorStub(returnDecision: true)
        let live = PhraseEndLiveTranscript(
            recognizer: recognizer,
            pollInterval: 3.0,
            endOfTurn: { samples in
                stub.recordCall(sampleCount: samples.count)
            },
            semanticVerifier: FixedSemanticVerifier(verdict: .complete)
        )
        var received: [MeetingSegment] = []
        var completed: [MeetingSegment] = []
        await live.setOnPartial { received.append($0) }
        await live.setOnCompletedPhrase { completed.append($0) }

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
        try await Task.sleep(nanoseconds: 80_000_000)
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
        XCTAssertEqual(completed, received, "One completed phrase must reach the agent once")
        XCTAssertGreaterThanOrEqual(stub.callCounts, 1, "Turn detector must have been called")
        XCTAssertGreaterThan(stub.recordedSampleCounts.first ?? 0, 0)
    }

    // MARK: - 2. Mid-sentence pause (detector says false) waits for the timer tick

    func testMidSentencePauseNeverEmitsOnTimerTick() async throws {
        let recognizer = RecordingRecognizer()
        let stub = TurnDetectorStub(returnDecision: false) // Mid-sentence pause: detector says false
        let live = PhraseEndLiveTranscript(
            recognizer: recognizer,
            pollInterval: 1.0, // 1.0 s timer
            endOfTurn: { samples in
                stub.recordCall(sampleCount: samples.count)
            },
            semanticVerifier: FixedSemanticVerifier(verdict: .uncertain)
        )
        var received: [MeetingSegment] = []
        var completed: [MeetingSegment] = []
        await live.setOnPartial { received.append($0) }
        await live.setOnCompletedPhrase { completed.append($0) }

        let sink = LiveAudioSink()
        sink.setMicSampleRate(16_000)
        await live.beginStreaming(session: makeSession(), sink: sink)

        // 0.5 s of speech = 8,000 samples at 16 kHz
        sink.appendMic(makeFloatBuffer(sampleRate: 16_000, frameCount: 8_000, amplitude: 0.4))
        try await Task.sleep(nanoseconds: 80_000_000)

        // 300 ms of silence = 4,800 samples at 16 kHz (total 0.8 s < 1.0 s pollInterval)
        sink.appendMic(makeFloatBuffer(sampleRate: 16_000, frameCount: 5_600, amplitude: 0.0005))
        for _ in 0..<100 {
            if stub.callCounts > 0 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        // Detector called and said false: mid-sentence pause must NOT emit early
        XCTAssertGreaterThanOrEqual(stub.callCounts, 1, "Turn detector must be consulted after 300 ms silence")
        XCTAssertTrue(received.isEmpty, "Mid-sentence pause where detector says false must not emit early")

        // Now append another 0.4 s (total 1.2 s >= 1.0 s pollInterval) to trigger timer tick
        sink.appendMic(makeFloatBuffer(sampleRate: 16_000, frameCount: 6_400, amplitude: 0.0005))
        try await Task.sleep(nanoseconds: 120_000_000)
        await live.endStreaming()

        let calls = await recognizer.calls
        XCTAssertEqual(calls.count, 0, "Timer must not even transcribe an unfinished phrase while turn completion is denied")
        XCTAssertEqual(received.count, 0, "Timer must not send an unfinished phrase to the live agent when the turn detector says incomplete")
    }

    // MARK: - 3. Acoustic evidence freezes once at the voice-aligned pause

    func testAcousticEvidenceUsesOneFrozenVoiceEndInput() async throws {
        let recognizer = RecordingRecognizer()
        let stub = TurnDetectorStub(returnDecision: false)
        let live = PhraseEndLiveTranscript(
            recognizer: recognizer,
            pollInterval: 3.0,
            endOfTurn: { samples in
                stub.recordCall(sampleCount: samples.count)
            },
            semanticVerifier: FixedSemanticVerifier(verdict: .uncertain)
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

        // The detector sees one frozen input at the voice end. Later silence
        // cannot change the model input or produce another score.
        XCTAssertEqual(stub.callCounts, 1)
        XCTAssertEqual(stub.recordedSampleCounts.first, 19_200)
    }

    // MARK: - 4. No detector injected -> behaviour identical to today's tests

    func testNoDetectorInjectedPreservesTimerCadence() async throws {
        let recognizer = RecordingRecognizer()
        // No endOfTurn injected
        let live = PhraseEndLiveTranscript(recognizer: recognizer, pollInterval: 0.2,
                                  semanticVerifier: FixedSemanticVerifier(verdict: .uncertain))
        var received: [MeetingSegment] = []
        var completed: [MeetingSegment] = []
        await live.setOnPartial { received.append($0) }
        await live.setOnCompletedPhrase { completed.append($0) }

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
        XCTAssertTrue(completed.isEmpty, "Without a detector, previews must never start agent processing")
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
        let live = PhraseEndLiveTranscript(
            recognizer: recognizer,
            pollInterval: 3.0,
            endOfTurn: { samples in
                stub.recordCall(sampleCount: samples.count)
            },
            semanticVerifier: FixedSemanticVerifier(verdict: .complete)
        )
        var received: [MeetingSegment] = []
        var completed: [MeetingSegment] = []
        await live.setOnPartial { received.append($0) }
        await live.setOnCompletedPhrase { completed.append($0) }

        let sink = LiveAudioSink()
        await live.beginStreaming(session: makeSession(), sink: sink)

        // 1.2 s of system speech (Int16, 16 kHz)
        sink.appendSystem(makeInt16Buffer(frameCount: 19_200, amplitude: 12_000))
        try await Task.sleep(nanoseconds: 60_000_000)

        // 300 ms of system silence (Int16, amplitude 5 < silenceRMSThreshold 0.01)
        sink.appendSystem(makeInt16Buffer(frameCount: 4_800, amplitude: 5))
        try await Task.sleep(nanoseconds: 80_000_000)
        sink.appendSystem(makeInt16Buffer(frameCount: 4_800, amplitude: 5))
        try await Task.sleep(nanoseconds: 120_000_000)

        await live.endStreaming()

        XCTAssertEqual(received.count, 1, "System lane must emit partial on turn complete before 3 s timer")
        XCTAssertEqual(completed, received, "System lane agent work must receive exactly the completed phrase")
        XCTAssertEqual(received.first?.lane, .system)
        XCTAssertEqual(received.first?.speakerID, "Speaker")
        XCTAssertTrue(received.first?.isPartial ?? false)
    }

    private actor SuspendedRecognizer: LivePartialRecognizing {
        private var continuation: CheckedContinuation<String, Never>?
        private(set) var callCount = 0
        private(set) var frameCounts: [AVAudioFramePosition] = []
        var isWaiting: Bool { continuation != nil }

        func transcribePartial(audioURL: URL, language: String?) async throws -> String {
            callCount += 1
            frameCounts.append(try AVAudioFile(forReading: audioURL).length)
            return await withCheckedContinuation { continuation = $0 }
        }

        func finish() {
            continuation?.resume(returning: "completed old phrase")
            continuation = nil
        }
    }

    func testEndingStreamDropsAnAlreadyRecognizingCompletedPhrase() async throws {
        let recognizer = SuspendedRecognizer()
        let live = PhraseEndLiveTranscript(recognizer: recognizer, languageSetting: { "en" }, endOfTurn: { _ in true },
                                  semanticVerifier: FixedSemanticVerifier(verdict: .complete))
        var completed: [MeetingSegment] = []
        await live.setOnCompletedPhrase { completed.append($0) }
        let sink = LiveAudioSink()
        await live.beginStreaming(session: makeSession(), sink: sink)
        sink.appendSystem(makeInt16Buffer(frameCount: 19_200, amplitude: 12_000))
        try await Task.sleep(nanoseconds: 80_000_000)
        sink.appendSystem(makeInt16Buffer(frameCount: 4_800, amplitude: 0))
        try await Task.sleep(nanoseconds: 80_000_000)
        sink.appendSystem(makeInt16Buffer(frameCount: 4_800, amplitude: 0))
        for _ in 0..<100 {
            if await recognizer.isWaiting { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let waiting = await recognizer.isWaiting
        XCTAssertTrue(waiting, "Recognizer must actually be in flight before stopping")
        await live.endStreaming()
        await recognizer.finish()
        try await Task.sleep(nanoseconds: 150_000_000)
        _ = await live.lockedLanguage
        XCTAssertTrue(completed.isEmpty, "An old phrase must never start agent work after streaming stops")
    }

    func testSlowVerifierPreparationDoesNotBlockCaptureAndRetainsConfirmedPrefix() async throws {
        let recognizer = RecordingRecognizer()
        let verifier = ControlledPreparationVerifier()
        let live = PhraseEndLiveTranscript(
            recognizer: recognizer,
            pollInterval: 0.05,
            languageSetting: { "en" },
            endOfTurn: { _ in true },
            semanticVerifier: verifier
        )
        var completed: [MeetingSegment] = []
        await live.setOnCompletedPhrase { completed.append($0) }
        let sink = LiveAudioSink()
        await live.beginStreaming(session: makeSession(), sink: sink)

        for _ in 0..<100 {
            let starts = await verifier.preparationStartCount
            if starts == 1 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try await feedSystemCandidate(sink)
        for _ in 0..<100 {
            let calls = await recognizer.calls
            if !calls.isEmpty { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let initialCalls = await recognizer.calls
        let asrStarted = !initialCalls.isEmpty
        XCTAssertTrue(asrStarted, "ASR proceeds while the detached verifier preparation is pending")

        sink.appendSystem(makeInt16Buffer(frameCount: 8_000, amplitude: 12_000))
        for _ in 0..<100 {
            if await live.bufferedAudioSampleCounts.system >= 8_000 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let bufferedCounts = await live.bufferedAudioSampleCounts
        XCTAssertGreaterThanOrEqual(bufferedCounts.system, 8_000,
                                    "The collector must keep draining while preparation is slow")
        XCTAssertTrue(sink.drainSystem().isEmpty)

        await verifier.releasePreparation(0)
        await live.settleStreamingForTesting()
        XCTAssertEqual(completed.count, 1, "A confirmed prefix may finish after the next speech begins")
        let verifyCount = await verifier.verificationCount
        XCTAssertEqual(verifyCount, 1)
        let remaining = await live.openPhraseSampleCountsForTesting
        XCTAssertGreaterThanOrEqual(remaining.system, 8_000,
                                    "Late confirmation consumes only the candidate prefix")
        await live.endStreaming()
    }

    func testVerifierPreparationFailureReturnsAnUncertainPreview() async throws {
        let recognizer = RecordingRecognizer()
        let verifier = FailedPreparationVerifier()
        let live = PhraseEndLiveTranscript(
            recognizer: recognizer,
            pollInterval: 0.05,
            languageSetting: { "en" },
            endOfTurn: { _ in true },
            semanticVerifier: verifier
        )
        var previews: [MeetingSegment] = []
        var completed: [MeetingSegment] = []
        await live.setOnPartial { previews.append($0) }
        await live.setOnCompletedPhrase { completed.append($0) }
        let sink = LiveAudioSink()
        await live.beginStreaming(session: makeSession(), sink: sink)

        try await feedSystemCandidate(sink)
        await live.settleStreamingForTesting()

        XCTAssertEqual(previews.count, 1)
        XCTAssertTrue(completed.isEmpty, "A verifier that failed to warm up still fails closed")
        let preparationCount = await verifier.preparationCount
        let verificationCount = await verifier.verificationCount
        XCTAssertEqual(preparationCount, 1)
        XCTAssertEqual(verificationCount, 1)
        await live.endStreaming()
    }

    func testRestartCancelsOldPreparationWithoutHoldingNewCandidate() async throws {
        let recognizer = RecordingRecognizer()
        let verifier = ControlledPreparationVerifier()
        let live = PhraseEndLiveTranscript(
            recognizer: recognizer,
            pollInterval: 0.05,
            languageSetting: { "en" },
            endOfTurn: { _ in true },
            semanticVerifier: verifier
        )
        var completed: [MeetingSegment] = []
        await live.setOnCompletedPhrase { completed.append($0) }
        let oldSink = LiveAudioSink()
        await live.beginStreaming(session: makeSession(), sink: oldSink)

        for _ in 0..<100 {
            let starts = await verifier.preparationStartCount
            if starts == 1 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try await feedSystemCandidate(oldSink)
        for _ in 0..<100 {
            let calls = await recognizer.calls
            if calls.count == 1 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let newSession = MeetingSession(id: "new-prepared-meeting", startedAt: Date(), endedAt: nil)
        let newSink = LiveAudioSink()
        await live.beginStreaming(session: newSession, sink: newSink)
        for _ in 0..<100 {
            let starts = await verifier.preparationStartCount
            if starts == 2 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        for _ in 0..<100 {
            let cancelled = await verifier.cancelledPreparationIDs
            if cancelled.contains(0) { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let cancelledIDs = await verifier.cancelledPreparationIDs
        XCTAssertTrue(cancelledIDs.contains(0), "Restart must cancel the old stream's preparation task")

        try await feedSystemCandidate(newSink)
        for _ in 0..<100 {
            let calls = await recognizer.calls
            if calls.count == 2 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let callsWhileNewPreparationWaits = await recognizer.calls
        XCTAssertEqual(callsWhileNewPreparationWaits.count, 2,
                       "The new phrase reaches ASR while its own preparation is pending")
        let verifiesBeforeWarmup = await verifier.verificationCount
        XCTAssertEqual(verifiesBeforeWarmup, 0)

        await verifier.releasePreparation(1)
        await live.settleStreamingForTesting()
        XCTAssertEqual(completed.map(\.meetingID), ["new-prepared-meeting"])
        await live.endStreaming()
    }

    func testCollectorKeepsDrainingWhilePreviousPhraseRecognitionIsSuspended() async throws {
        let recognizer = SuspendedRecognizer()
        let live = PhraseEndLiveTranscript(recognizer: recognizer, languageSetting: { "en" }, endOfTurn: { _ in true },
                                  semanticVerifier: FixedSemanticVerifier(verdict: .uncertain))
        let sink = LiveAudioSink()
        await live.beginStreaming(session: makeSession(), sink: sink)
        sink.appendSystem(makeInt16Buffer(frameCount: 19_200, amplitude: 12_000))
        try await Task.sleep(nanoseconds: 80_000_000)
        sink.appendSystem(makeInt16Buffer(frameCount: 4_800, amplitude: 0))
        try await Task.sleep(nanoseconds: 80_000_000)
        sink.appendSystem(makeInt16Buffer(frameCount: 4_800, amplitude: 0))
        for _ in 0..<100 {
            if await recognizer.isWaiting { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let waiting = await recognizer.isWaiting
        XCTAssertTrue(waiting)
        // More speech arrives while the old ASR request is deliberately blocked.
        sink.appendSystem(makeInt16Buffer(frameCount: 8_000, amplitude: 12_000))
        try await Task.sleep(nanoseconds: 150_000_000)
        let undrained = sink.drainSystem()
        await live.endStreaming()
        await recognizer.finish()
        XCTAssertTrue(undrained.isEmpty, "ASR latency must not stall capture and overflow its four-second buffer")
    }

    func testLongPhraseSpillsWithoutSplittingOrLosingAudio() async throws {
        let recognizer = RecordingRecognizer()
        let detector = TurnProbabilityStub([0.2, 0.8])
        let live = PhraseEndLiveTranscript(recognizer: recognizer, languageSetting: { "en" },
                                  semanticVerifier: FixedSemanticVerifier(verdict: .complete),
                                  turnProbability: { detector.score($0) })
        var completed: [MeetingSegment] = []
        await live.setOnCompletedPhrase { completed.append($0) }
        let sink = LiveAudioSink()
        await live.beginStreaming(session: makeSession(), sink: sink)
        for _ in 0..<125 {
            sink.appendSystem(makeInt16Buffer(frameCount: 3200, amplitude: 12_000))
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try await Task.sleep(nanoseconds: 80_000_000)
        let beforeEnd = await recognizer.calls
        XCTAssertTrue(beforeEnd.isEmpty, "25 seconds of continuous speech must not be split by a timer")
        let memory = await live.bufferedAudioSampleCounts
        XCTAssertLessThan(memory.system, 128_000, "Long phrase PCM must spill instead of growing indefinitely")
        sink.appendSystem(makeInt16Buffer(frameCount: 4800, amplitude: 0))
        try await Task.sleep(nanoseconds: 80_000_000)
        for _ in 0..<100 {
            if !completed.isEmpty { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let calls = await recognizer.calls
        await live.endStreaming()
        XCTAssertEqual(completed.count, 1)
        XCTAssertEqual(calls.count, 1)
        let candidateFrames = try XCTUnwrap(calls.first?.frameCount)
        XCTAssertGreaterThanOrEqual(candidateFrames, 404_800)
        XCTAssertLessThanOrEqual(candidateFrames, 409_600)
        XCTAssertEqual(detector.inputs.count, 2)
        XCTAssertGreaterThanOrEqual(detector.inputs[0].count, TurnDetector.windowSamples,
                                    "History must retain the full 8 seconds before the first pause")
    }

    func testNegativeFrozenAcousticEvidenceStaysNegativeDuringLongSilence() async throws {
        let recognizer = RecordingRecognizer()
        let detector = TurnProbabilityStub([0.2, 0.3])
        let live = PhraseEndLiveTranscript(
            recognizer: recognizer,
            pollInterval: 0.05,
            languageSetting: { "en" },
            semanticVerifier: FixedSemanticVerifier(verdict: .complete),
            turnProbability: { detector.score($0) }
        )
        var previews: [MeetingSegment] = []
        var completed: [MeetingSegment] = []
        await live.setOnPartial { previews.append($0) }
        await live.setOnCompletedPhrase { completed.append($0) }
        let sink = LiveAudioSink()
        await live.beginStreaming(session: makeSession(), sink: sink)
        sink.appendSystem(makeInt16Buffer(frameCount: 19_200, amplitude: 12_000))
        try await Task.sleep(nanoseconds: 80_000_000)
        for _ in 0..<8 {
            sink.appendSystem(makeInt16Buffer(frameCount: 4_800, amplitude: 0))
            try await Task.sleep(nanoseconds: 80_000_000)
        }
        await live.settleStreamingForTesting()

        XCTAssertEqual(detector.inputs.count, 2, "Only the frozen 0 ms and 100 ms inputs should be scored")
        XCTAssertTrue(detector.inputs[1].suffix(1_600).allSatisfy { $0 == 0 })
        XCTAssertGreaterThan(rms(detector.inputs[0].suffix(160)), 0.1,
                              "The 0 ms input must end at voiced audio, not the later zero padding")
        XCTAssertTrue(previews.contains { $0.text == "finished sentence" },
                      "Pause fallback may still show the ASR result as a preview")
        XCTAssertTrue(completed.isEmpty, "A semantic complete verdict cannot bypass negative frozen acoustic evidence")
        await live.endStreaming()
    }

    func testPositiveFrozenVoiceEndOr100msEvidenceAllowsCurrentCompleteCandidate() async throws {
        let recognizer = RecordingRecognizer()
        let detector = TurnProbabilityStub([0.2, 0.8])
        let live = PhraseEndLiveTranscript(
            recognizer: recognizer,
            pollInterval: 0.05,
            languageSetting: { "en" },
            semanticVerifier: FixedSemanticVerifier(verdict: .complete),
            turnProbability: { detector.score($0) }
        )
        var previews: [MeetingSegment] = []
        var completed: [MeetingSegment] = []
        await live.setOnPartial { previews.append($0) }
        await live.setOnCompletedPhrase { completed.append($0) }
        let sink = LiveAudioSink()
        await live.beginStreaming(session: makeSession(), sink: sink)

        try await feedSystemCandidate(sink)
        await live.settleStreamingForTesting()

        let inputs = detector.inputs
        XCTAssertEqual(inputs.count, 2)
        XCTAssertEqual(inputs[1].count, inputs[0].count + 1_600)
        XCTAssertTrue(inputs[1].suffix(1_600).allSatisfy { $0 == 0 })
        XCTAssertEqual(completed.count, 1, "Positive frozen acoustics plus semantic completion may commit once")
        await live.endStreaming()
    }

    func testQuietSpokenTailBelowLegacyFloorIsRetainedForEndpointEvidence() async throws {
        let detector = TurnProbabilityStub([0.2, 0.3])
        let live = PhraseEndLiveTranscript(
            recognizer: RecordingRecognizer(),
            pollInterval: 0.05,
            languageSetting: { "en" },
            semanticVerifier: FixedSemanticVerifier(verdict: .uncertain),
            turnProbability: { detector.score($0) }
        )
        let sink = LiveAudioSink()
        await live.beginStreaming(session: makeSession(), sink: sink)
        sink.appendSystem(makeInt16Buffer(frameCount: 19_200, amplitude: 12_000))
        try await Task.sleep(nanoseconds: 80_000_000)
        sink.appendSystem(makeInt16Buffer(frameCount: 4_800, amplitude: 240))
        try await Task.sleep(nanoseconds: 80_000_000)
        sink.appendSystem(makeInt16Buffer(frameCount: 4_800, amplitude: 0))
        try await Task.sleep(nanoseconds: 80_000_000)
        await live.settleStreamingForTesting()

        let inputs = detector.inputs
        XCTAssertEqual(inputs.count, 2)
        let quietTailRMS = rms(inputs[0].suffix(4_800))
        XCTAssertGreaterThan(quietTailRMS, PhraseEndLiveTranscript.endpointSpeechRMSThreshold)
        XCTAssertLessThan(quietTailRMS, PhraseEndLiveTranscript.silenceRMSThreshold,
                          "The weak spoken ending must survive endpoint alignment below the legacy floor")
        XCTAssertGreaterThan(rms(inputs[0].suffix(160)), PhraseEndLiveTranscript.endpointSpeechRMSThreshold)
        await live.endStreaming()
    }

    func testNoiseAwareActivityRequiresAcousticConsensusAndSemanticCompletion() async throws {
        let cases: [(String, [Float], LivePhraseSemanticVerdict, Int)] = [
            ("all evidence agrees", [0.9, 0.9, 0.9, 0.9, 0.9, 0.9, 0.9, 0.9], .complete, 1),
            ("zero padding alone", [0.2, 0.9], .complete, 0),
            ("VAD boundary disagrees", [0.9, 0.9, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1], .complete, 0),
            ("semantic fragment", [0.9, 0.9, 0.9, 0.9, 0.9, 0.9, 0.9, 0.9], .incomplete, 0)
        ]
        for (name, probabilities, verdict, expected) in cases {
            let detector = TurnProbabilityStub(probabilities)
            let live = PhraseEndLiveTranscript(
                recognizer: RecordingRecognizer(), pollInterval: 0.05,
                languageSetting: { "en" }, semanticVerifier: FixedSemanticVerifier(verdict: verdict),
                turnProbability: { detector.score($0) },
                speechActivityFactory: {
                    LiveSpeechActivityDetector(probability: { samples, _ in
                        samples.reduce(Float.zero) { $0 + $1 * $1 } / Float(samples.count) > 0.01 ? 0.9 : 0.01
                    })
                }
            )
            var completed: [MeetingSegment] = []
            await live.setOnCompletedPhrase { completed.append($0) }
            let sink = LiveAudioSink()
            await live.beginStreaming(session: makeSession(), sink: sink)
            sink.appendSystem(makeInt16Buffer(frameCount: 19_200, amplitude: 12_000))
            try await Task.sleep(nanoseconds: 80_000_000)
            for _ in 0..<6 {
                sink.appendSystem(makeInt16Buffer(frameCount: 4_800, amplitude: 280))
                try await Task.sleep(nanoseconds: 70_000_000)
            }
            await live.settleStreamingForTesting()
            XCTAssertEqual(completed.count, expected, name)
            await live.endStreaming()
        }
    }

    func testObservedNoisyPauseCanSupportBothAlignedViews() async throws {
        let detector = TurnProbabilityStub([0.2, 0.9, 0.2, 0.9])
        let live = PhraseEndLiveTranscript(recognizer: RecordingRecognizer(), pollInterval: 0.05,
                                  languageSetting: { "en" },
                                  semanticVerifier: FixedSemanticVerifier(verdict: .complete),
                                  turnProbability: { detector.score($0) }, speechActivityFactory: {
            LiveSpeechActivityDetector(probability: { samples, _ in
                samples.reduce(Float.zero) { $0 + $1 * $1 } / Float(samples.count) > 0.01 ? 0.9 : 0.01
            })
        })
        var completed: [MeetingSegment] = []
        await live.setOnCompletedPhrase { completed.append($0) }
        let sink = LiveAudioSink()
        await live.beginStreaming(session: makeSession(), sink: sink)
        sink.appendSystem(makeInt16Buffer(frameCount: 19_200, amplitude: 12_000))
        try await Task.sleep(nanoseconds: 80_000_000)
        for _ in 0..<6 {
            sink.appendSystem(makeInt16Buffer(frameCount: 4_800, amplitude: 280))
            try await Task.sleep(nanoseconds: 70_000_000)
        }
        await live.settleStreamingForTesting()
        let inputs = detector.inputs
        XCTAssertEqual(inputs.count, 4)
        if inputs.count >= 4 {
            XCTAssertTrue(inputs[1].suffix(1_600).contains { abs($0) > 0.003 }, "Energy view must preserve the observed hiss")
            XCTAssertTrue(inputs[3].suffix(1_600).contains { abs($0) > 0.003 }, "VAD view must preserve the observed hiss")
        }
        XCTAssertEqual(completed.count, 1, "Agreement after an observed short pause is valid even if the raw ends are uncertain")
        await live.endStreaming()
    }

    func testNoiseOnlyNeverReachesAgentOrRecognizer() async throws {
        let recognizer = RecordingRecognizer()
        let live = PhraseEndLiveTranscript(
            recognizer: recognizer, pollInterval: 0.05, languageSetting: { "en" },
            semanticVerifier: FixedSemanticVerifier(verdict: .complete), turnProbability: { _ in 0.9 },
            speechActivityFactory: { LiveSpeechActivityDetector(probability: { _, _ in 0.01 }) }
        )
        var completed: [MeetingSegment] = []
        await live.setOnCompletedPhrase { completed.append($0) }
        let sink = LiveAudioSink()
        await live.beginStreaming(session: makeSession(), sink: sink)
        for _ in 0..<6 {
            sink.appendSystem(makeInt16Buffer(frameCount: 4_800, amplitude: 280))
            try await Task.sleep(nanoseconds: 70_000_000)
        }
        await live.settleStreamingForTesting()
        let calls = await recognizer.calls
        XCTAssertTrue(calls.isEmpty)
        XCTAssertTrue(completed.isEmpty)
        await live.endStreaming()
    }

    func testProvisionalNoiseCannotDiscardAnUnconfirmedWordOnset() async throws {
        let recognizer = RecordingRecognizer()
        let live = PhraseEndLiveTranscript(recognizer: recognizer, pollInterval: 0.05,
                                  languageSetting: { "en" },
                                  semanticVerifier: FixedSemanticVerifier(verdict: .complete),
                                  turnProbability: { _ in 0.9 },
                                  speechActivityFactory: {
            LiveSpeechActivityDetector(probability: { samples, _ in
                samples.reduce(Float.zero) { $0 + $1 * $1 } / Float(samples.count) > 0.01 ? 0.9 : 0.2
            })
        })
        var completed: [MeetingSegment] = []
        await live.setOnCompletedPhrase { completed.append($0) }
        let sink = LiveAudioSink()
        await live.beginStreaming(session: makeSession(), sink: sink)
        sink.appendSystem(makeInt16Buffer(frameCount: 8_192, amplitude: 1_000))
        try await Task.sleep(nanoseconds: 80_000_000)
        sink.appendSystem(makeInt16Buffer(frameCount: 19_200, amplitude: 12_000))
        try await Task.sleep(nanoseconds: 80_000_000)
        sink.appendSystem(makeInt16Buffer(frameCount: 9_600, amplitude: 0))
        try await Task.sleep(nanoseconds: 80_000_000)
        await live.settleStreamingForTesting()
        let calls = await recognizer.calls
        XCTAssertEqual(completed.count, 1)
        XCTAssertEqual(calls.first?.frameCount, 36_992, "Uncalibrated estimates cannot authorize discarding the onset")
        XCTAssertEqual(completed.first?.startMs, 0)
        await live.endStreaming()
    }

    func testSpeechOnsetIsRetainedWhileVADConfirmationIsPending() async throws {
        let activity = DelayedVoiceConfirmation()
        let recognizer = RecordingRecognizer()
        let live = PhraseEndLiveTranscript(recognizer: recognizer, pollInterval: 0.05,
                                  languageSetting: { "en" },
                                  semanticVerifier: FixedSemanticVerifier(verdict: .complete),
                                  turnProbability: { _ in 0.9 }, speechActivityFactory: { activity })
        var completed: [MeetingSegment] = []
        await live.setOnCompletedPhrase { completed.append($0) }
        let sink = LiveAudioSink()
        await live.beginStreaming(session: makeSession(), sink: sink)
        sink.appendSystem(makeInt16Buffer(frameCount: 8_000, amplitude: 12_000))
        try await Task.sleep(nanoseconds: 80_000_000)
        sink.appendSystem(makeInt16Buffer(frameCount: 11_200, amplitude: 12_000))
        try await Task.sleep(nanoseconds: 80_000_000)
        sink.appendSystem(makeInt16Buffer(frameCount: 9_600, amplitude: 0))
        try await Task.sleep(nanoseconds: 80_000_000)
        await live.settleStreamingForTesting()
        let calls = await recognizer.calls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.frameCount, 28_800, "VAD startup cannot discard the beginning of a word")
        XCTAssertEqual(completed.first?.startMs, 0)
        await live.endStreaming()
    }

    func testVADConfirmedQuietSpeechCannotBeAnEnergyOnlyEndpoint() async throws {
        let activity = QuietVoicedActivity()
        let recognizer = RecordingRecognizer()
        let live = PhraseEndLiveTranscript(recognizer: recognizer, pollInterval: 0.05,
                                  languageSetting: { "en" },
                                  semanticVerifier: FixedSemanticVerifier(verdict: .complete),
                                  turnProbability: { _ in 0.9 }, speechActivityFactory: { activity })
        var completed: [MeetingSegment] = []
        await live.setOnCompletedPhrase { completed.append($0) }
        let sink = LiveAudioSink()
        await live.beginStreaming(session: makeSession(), sink: sink)
        sink.appendSystem(makeInt16Buffer(frameCount: 19_200, amplitude: 12_000))
        try await Task.sleep(nanoseconds: 80_000_000)
        for _ in 0..<2 {
            sink.appendSystem(makeInt16Buffer(frameCount: 4_800, amplitude: 100))
            try await Task.sleep(nanoseconds: 80_000_000)
        }
        await live.settleStreamingForTesting()
        let beforeQuiet = await recognizer.calls
        XCTAssertTrue(beforeQuiet.isEmpty, "VAD-confirmed speech must not be nominated as silence")
        XCTAssertTrue(completed.isEmpty)
        await activity.finishSpeech()
        sink.appendSystem(makeInt16Buffer(frameCount: 9_600, amplitude: 0))
        try await Task.sleep(nanoseconds: 80_000_000)
        await live.settleStreamingForTesting()
        let calls = await recognizer.calls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.frameCount, 38_400, "Quiet speech must remain in the recognized phrase")
        XCTAssertEqual(completed.count, 1)
        await live.endStreaming()
    }

    func testUnknownNoiseProfileCanCompleteWithFullAcousticConsensus() async throws {
        let recognizer = RecordingRecognizer()
        let detector = TurnProbabilityStub([0.9, 0.9, 0.9, 0.9])
        let live = PhraseEndLiveTranscript(
            recognizer: recognizer, pollInterval: 0.05, languageSetting: { "en" },
            semanticVerifier: FixedSemanticVerifier(verdict: .complete),
            turnProbability: { detector.score($0) },
            speechActivityFactory: {
                LiveSpeechActivityDetector(probability: { samples, _ in
                    samples.reduce(Float.zero) { $0 + $1 * $1 } / Float(samples.count) > 0.01 ? 0.9 : 0.2
                })
            }
        )
        var completed: [MeetingSegment] = []
        await live.setOnCompletedPhrase { completed.append($0) }
        let sink = LiveAudioSink()
        await live.beginStreaming(session: makeSession(), sink: sink)
        try await feedSystemCandidate(sink)
        await live.settleStreamingForTesting()
        XCTAssertEqual(detector.inputs.count, 4, "Unknown noise must use both energy and VAD-aligned evidence")
        XCTAssertEqual(completed.count, 1, "Unknown background must not block a fully confirmed thought forever")
        await live.endStreaming()
    }

    func testUnknownNoiseProfileCannotBeTreatedAsACleanRoom() async throws {
        let recognizer = RecordingRecognizer()
        let detector = TurnProbabilityStub([0.9, 0.9, 0.1, 0.1])
        let live = PhraseEndLiveTranscript(
            recognizer: recognizer, pollInterval: 0.05, languageSetting: { "en" },
            semanticVerifier: FixedSemanticVerifier(verdict: .complete),
            turnProbability: { detector.score($0) },
            speechActivityFactory: {
                LiveSpeechActivityDetector(probability: { samples, _ in
                    samples.reduce(Float.zero) { $0 + $1 * $1 } / Float(samples.count) > 0.01 ? 0.9 : 0.2
                })
            }
        )
        var completed: [MeetingSegment] = []
        await live.setOnCompletedPhrase { completed.append($0) }
        let sink = LiveAudioSink()
        await live.beginStreaming(session: makeSession(), sink: sink)
        try await feedSystemCandidate(sink)
        await live.settleStreamingForTesting()
        let calls = await recognizer.calls
        XCTAssertEqual(detector.inputs.count, 4, "Unknown background must check the VAD-aligned veto too")
        XCTAssertTrue(calls.isEmpty)
        XCTAssertTrue(completed.isEmpty)
        await live.endStreaming()
    }

    func testSpeechActivityFailureNeverFallsBackToAutomaticProcessing() async throws {
        enum Failure: Error { case unavailable }
        let recognizer = RecordingRecognizer()
        let live = PhraseEndLiveTranscript(
            recognizer: recognizer, pollInterval: 0.05, languageSetting: { "en" },
            semanticVerifier: FixedSemanticVerifier(verdict: .complete), turnProbability: { _ in 0.9 },
            speechActivityFactory: { LiveSpeechActivityDetector(probability: { _, _ in throw Failure.unavailable }) }
        )
        var completed: [MeetingSegment] = []
        await live.setOnCompletedPhrase { completed.append($0) }
        let sink = LiveAudioSink()
        await live.beginStreaming(session: makeSession(), sink: sink)
        try await feedSystemCandidate(sink)
        await live.settleStreamingForTesting()
        let calls = await recognizer.calls
        XCTAssertTrue(calls.isEmpty)
        XCTAssertTrue(completed.isEmpty)
        await live.endStreaming()
    }

    func testUncalibratedNonSpeechCannotGrowAnUnboundedTemporaryRecording() async throws {
        let recognizer = RecordingRecognizer()
        let live = PhraseEndLiveTranscript(
            recognizer: recognizer, pollInterval: 0.05, languageSetting: { "en" },
            semanticVerifier: FixedSemanticVerifier(verdict: .complete), turnProbability: { _ in 0.9 },
            speechActivityFactory: { LiveSpeechActivityDetector(probability: { _, _ in 0.3 }) }
        )
        var completed: [MeetingSegment] = []
        await live.setOnCompletedPhrase { completed.append($0) }
        let sink = LiveAudioSink()
        await live.beginStreaming(session: makeSession(), sink: sink)
        for _ in 0..<7 {
            sink.appendSystem(makeInt16Buffer(frameCount: 48_000, amplitude: 280))
            try await Task.sleep(nanoseconds: 80_000_000)
        }
        await live.settleStreamingForTesting()
        let retained = await live.openPhraseSampleCountsForTesting
        let calls = await recognizer.calls
        XCTAssertEqual(retained.system, 0, "Unclassified input must release its derivative file and remain held")
        XCTAssertEqual(sink.droppedSampleCounts.system, 0)
        XCTAssertTrue(calls.isEmpty)
        XCTAssertTrue(completed.isEmpty)
        await live.endStreaming()
    }

    func testUncalibratedHoldRecoversOnlyAfterQuietAndStartsANewPhrase() async throws {
        try await exerciseUncalibratedRecovery(lane: .system)
    }

    func testMicrophoneUncalibratedHoldRecoversOnlyAfterQuietAndStartsANewPhrase() async throws {
        try await exerciseUncalibratedRecovery(lane: .mic)
    }

    private func exerciseUncalibratedRecovery(lane: Lane) async throws {
        let recognizer = RecordingRecognizer()
        let live = PhraseEndLiveTranscript(
            recognizer: recognizer, pollInterval: 0.05, languageSetting: { "en" },
            semanticVerifier: FixedSemanticVerifier(verdict: .complete), turnProbability: { _ in 0.9 },
            speechActivityFactory: {
                LiveSpeechActivityDetector(probability: { samples, _ in
                    if samples.contains(where: { abs($0) >= 0.1 }) { return 0.9 }
                    return samples.allSatisfy { $0 == 0 } ? 0.1 : 0.3
                })
            }
        )
        var completed: [MeetingSegment] = []
        await live.setOnCompletedPhrase { completed.append($0) }
        let sink = LiveAudioSink()
        sink.setMicSampleRate(16_000)
        func append(_ count: Int, amplitude: Int16) {
            if lane == .mic {
                sink.appendMic(makeFloatBuffer(sampleRate: 16_000, frameCount: count,
                                               amplitude: Float(amplitude) / 32_768))
            } else {
                sink.appendSystem(makeInt16Buffer(frameCount: count, amplitude: amplitude))
            }
        }
        func feedCandidate(speechSamples: Int) async throws {
            append(speechSamples, amplitude: 12_000)
            try await Task.sleep(nanoseconds: 80_000_000)
            for _ in 0..<2 {
                append(4_800, amplitude: 0)
                try await Task.sleep(nanoseconds: 80_000_000)
            }
        }
        await live.beginStreaming(session: makeSession(), sink: sink)
        for _ in 0..<7 {
            append(48_000, amplitude: 280)
            try await Task.sleep(nanoseconds: 80_000_000)
        }
        // Speech captured before a trusted boundary must never be shortened into a request.
        try await feedCandidate(speechSamples: 8_000)
        await live.settleStreamingForTesting()
        let beforeQuiet = await recognizer.calls
        XCTAssertTrue(beforeQuiet.isEmpty)
        XCTAssertTrue(completed.isEmpty)

        append(32_000, amplitude: 0)
        try await Task.sleep(nanoseconds: 80_000_000)
        await live.settleStreamingForTesting()
        let afterQuiet = await recognizer.calls
        XCTAssertTrue(afterQuiet.isEmpty, "Recovery silence is not a completed phrase")
        let retained = await live.openPhraseSampleCountsForTesting
        XCTAssertEqual(lane == .mic ? retained.mic : retained.system, 0)

        try await feedCandidate(speechSamples: 19_200)
        await live.settleStreamingForTesting()
        let calls = await recognizer.calls
        XCTAssertEqual(calls.count, 1, "A calibrated quiet boundary must recover without restarting the meeting")
        XCTAssertEqual(completed.count, 1)
        XCTAssertTrue(calls.allSatisfy { $0.frameCount <= 28_800 }, "Discarded unknown audio must not reappear")
        XCTAssertTrue(completed.allSatisfy { $0.startMs >= 24_000 })
        XCTAssertEqual(lane == .mic ? sink.droppedSampleCounts.mic : sink.droppedSampleCounts.system, 0)
        await live.endStreaming()
    }

    func testRestartDropsSuspendedActivityBeforeScoringNewStream() async throws {
        let old = SuspendedActivity()
        let factory = ActivityFactorySequence(first: old,
            subsequent: LiveSpeechActivityDetector(probability: { _, _ in 0.9 }))
        let detector = TurnProbabilityStub([0.9, 0.9])
        let live = PhraseEndLiveTranscript(
            recognizer: RecordingRecognizer(), pollInterval: 0.05, languageSetting: { "en" },
            semanticVerifier: FixedSemanticVerifier(verdict: .complete),
            turnProbability: { detector.score($0) }, speechActivityFactory: { factory.make() }
        )
        var completed: [MeetingSegment] = []
        await live.setOnCompletedPhrase { completed.append($0) }
        let oldSink = LiveAudioSink()
        await live.beginStreaming(session: makeSession(), sink: oldSink)
        oldSink.appendSystem(makeInt16Buffer(frameCount: 24_000, amplitude: 12_000))
        await old.waitForStart()

        let newSink = LiveAudioSink()
        await live.beginStreaming(session: makeSession(), sink: newSink)
        newSink.appendSystem(makeInt16Buffer(frameCount: 24_000, amplitude: 12_000))
        try await Task.sleep(nanoseconds: 80_000_000)
        await old.release()
        try await Task.sleep(nanoseconds: 80_000_000)
        await live.settleStreamingForTesting()

        XCTAssertTrue(detector.inputs.isEmpty, "Old paused activity cannot score continuous speech in the new epoch")
        XCTAssertTrue(completed.isEmpty)
        let open = await live.openPhraseSampleCountsForTesting
        XCTAssertEqual(open.system, 24_000)
        await live.endStreaming()
    }

    func testResumedSpeechGetsFreshFrozenAcousticEvidence() async throws {
        let recognizer = RecordingRecognizer()
        let detector = TurnProbabilityStub([0.2, 0.3, 0.1, 0.8])
        let live = PhraseEndLiveTranscript(
            recognizer: recognizer,
            pollInterval: 0.05,
            languageSetting: { "en" },
            endOfTurn: nil,
            semanticVerifier: FixedSemanticVerifier(verdict: .complete),
            turnProbability: { detector.score($0) }
        )
        var completed: [MeetingSegment] = []
        await live.setOnCompletedPhrase { completed.append($0) }
        let sink = LiveAudioSink()
        await live.beginStreaming(session: makeSession(), sink: sink)

        try await feedSystemCandidate(sink)
        await live.settleStreamingForTesting()
        XCTAssertTrue(completed.isEmpty, "The first negative acoustic revision stays open")
        XCTAssertEqual(detector.inputs.count, 2)

        sink.appendSystem(makeInt16Buffer(frameCount: 8_000, amplitude: 12_000))
        try await Task.sleep(nanoseconds: 80_000_000)
        for _ in 0..<2 {
            sink.appendSystem(makeInt16Buffer(frameCount: 4_800, amplitude: 0))
            try await Task.sleep(nanoseconds: 80_000_000)
        }
        await live.settleStreamingForTesting()

        XCTAssertEqual(detector.inputs.count, 4, "Resumed speech must create one new frozen 0/100 ms pair")
        XCTAssertEqual(completed.count, 1, "The current revision may commit when its frozen evidence supports it")
        await live.endStreaming()
    }

    func testRestartDropsOldPhraseAndSerializesNewPhraseRecognition() async throws {
        let recognizer = SuspendedRecognizer()
        let live = PhraseEndLiveTranscript(recognizer: recognizer, languageSetting: { "en" }, endOfTurn: { _ in true },
                                  semanticVerifier: FixedSemanticVerifier(verdict: .complete))
        var completed: [MeetingSegment] = []
        await live.setOnCompletedPhrase { completed.append($0) }
        let oldSink = LiveAudioSink()
        await live.beginStreaming(session: makeSession(), sink: oldSink)
        try await feedCompletedSystemPhrase(oldSink)
        for _ in 0..<100 {
            if await recognizer.isWaiting { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let newSink = LiveAudioSink()
        let newSession = MeetingSession(id: "new-meeting", startedAt: Date(), endedAt: nil)
        await live.beginStreaming(session: newSession, sink: newSink)
        try await feedCompletedSystemPhrase(newSink)
        let beforeRelease = await recognizer.callCount
        XCTAssertEqual(beforeRelease, 1, "Restart must not run a second ASR request concurrently")
        await recognizer.finish()
        for _ in 0..<100 {
            if await recognizer.callCount == 2 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let afterRelease = await recognizer.callCount
        XCTAssertEqual(afterRelease, 2)
        await recognizer.finish()
        for _ in 0..<100 {
            if !completed.isEmpty { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        await live.endStreaming()
        XCTAssertEqual(completed.map(\.meetingID), ["new-meeting"])
    }

    func testConfirmedPrefixOwnsLaneSlotUntilSeparateContinuationCandidate() async throws {
        let recognizer = SuspendedRecognizer()
        let live = PhraseEndLiveTranscript(
            recognizer: recognizer,
            pollInterval: 0.05,
            languageSetting: { "en" },
            endOfTurn: { _ in true },
            semanticVerifier: FixedSemanticVerifier(verdict: .complete)
        )
        var completed: [MeetingSegment] = []
        await live.setOnCompletedPhrase { completed.append($0) }
        let sink = LiveAudioSink()
        await live.beginStreaming(session: makeSession(), sink: sink)

        try await feedSystemCandidate(sink)
        for _ in 0..<100 {
            if await recognizer.isWaiting { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let firstWaiting = await recognizer.isWaiting
        XCTAssertTrue(firstWaiting)

        try await feedSystemContinuation(sink)
        let queuedAfterSecondRevision = await live.queuedCandidateCountForTesting
        XCTAssertEqual(queuedAfterSecondRevision, 0,
                       "A confirmed prefix owns the lane slot while its semantic check is pending")
        let joinedAudio = await live.openPhraseSampleCountsForTesting

        await recognizer.finish()
        for _ in 0..<100 {
            let calls = await recognizer.callCount
            let isWaiting = await recognizer.isWaiting
            if calls == 2 && isWaiting { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let frameCounts = await recognizer.frameCounts
        XCTAssertEqual(frameCounts.count, 2, "The in-flight prefix and then the separate continuation reach ASR")
        XCTAssertGreaterThan(frameCounts.last ?? 0, 0)
        XCTAssertLessThan(frameCounts.last ?? Int64.max, AVAudioFramePosition(joinedAudio.system),
                          "The next candidate snapshot must exclude the committed prefix")
        await recognizer.finish()
        await live.settleStreamingForTesting()
        XCTAssertEqual(completed.count, 2)
        XCTAssertEqual(completed[1].startMs, completed[0].endMs)
        XCTAssertEqual(Set(completed.map(\.segmentID)).count, 2, "The confirmed prefix must emit once")
        await live.endStreaming()
    }

    private func feedCompletedSystemPhrase(_ sink: LiveAudioSink) async throws {
        sink.appendSystem(makeInt16Buffer(frameCount: 19_200, amplitude: 12_000))
        try await Task.sleep(nanoseconds: 80_000_000)
        for _ in 0..<2 {
            sink.appendSystem(makeInt16Buffer(frameCount: 4_800, amplitude: 0))
            try await Task.sleep(nanoseconds: 80_000_000)
        }
    }

    func testBothLanesDeliverOnlyTheirCompletedPhrase() async throws {
        let recognizer = RecordingRecognizer()
        let detector = TurnDetectorStub(returnDecision: true)
        let live = PhraseEndLiveTranscript(recognizer: recognizer, languageSetting: { "en" },
                                  endOfTurn: { detector.recordCall(sampleCount: $0.count) },
                                  semanticVerifier: FixedSemanticVerifier(verdict: .complete))
        var completed: [MeetingSegment] = []
        await live.setOnCompletedPhrase { completed.append($0) }
        let sink = LiveAudioSink()
        sink.setMicSampleRate(16_000)
        await live.beginStreaming(session: makeSession(), sink: sink)
        let mic = makeFloatBuffer(sampleRate: 16_000, frameCount: 19_200, amplitude: 0.4)
        for i in 0..<19_200 { mic.floatChannelData![0][i] = 0.4 * Float(sin(Double(i) * 0.037)) }
        sink.appendMic(mic)
        sink.appendSystem(makeInt16Buffer(frameCount: 19_200, amplitude: 12_000))
        for _ in 0..<100 {
            let stored = await live.bufferedAudioSampleCounts
            if stored.mic > 0 && stored.system > 0 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        for _ in 0..<1 {
            sink.appendMic(makeFloatBuffer(sampleRate: 16_000, frameCount: 4_800, amplitude: 0))
            sink.appendSystem(makeInt16Buffer(frameCount: 4_800, amplitude: 0))
            for _ in 0..<100 {
                _ = await live.lockedLanguage
                if detector.callCounts >= 2 { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        for _ in 0..<100 {
            if completed.count == 2 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        await live.endStreaming()
        XCTAssertEqual(completed.map(\.lane), [.system, .mic])
        XCTAssertEqual(Set(completed.map(\.segmentID)).count, 2)
    }

    func testRejectedCandidateThenResumedSpeechRetainsTheWholePhrasePCM() async throws {
        let recognizer = RecordingRecognizer()
        let verifier = ScriptedSemanticVerifier([.incomplete, .complete])
        let live = PhraseEndLiveTranscript(
            recognizer: recognizer,
            pollInterval: 0.05,
            languageSetting: { "en" },
            endOfTurn: { _ in true },
            semanticVerifier: verifier
        )
        var previews: [MeetingSegment] = []
        var completed: [MeetingSegment] = []
        await live.setOnPartial { previews.append($0) }
        await live.setOnCompletedPhrase { completed.append($0) }
        let sink = LiveAudioSink()
        await live.beginStreaming(session: makeSession(), sink: sink)

        try await feedSystemCandidate(sink)
        await live.settleStreamingForTesting()
        XCTAssertTrue(completed.isEmpty, "An incomplete semantic verdict must remain a preview")
        XCTAssertEqual(previews.count, 1)
        var requests = await verifier.requests
        XCTAssertEqual(requests.count, 1)

        // Resume the same speaker. The next snapshot must include the rejected
        // prefix plus this continuation, not a reset phrase containing only it.
        sink.appendSystem(makeInt16Buffer(frameCount: 8_000, amplitude: 12_000))
        try await Task.sleep(nanoseconds: 80_000_000)
        for _ in 0..<2 {
            sink.appendSystem(makeInt16Buffer(frameCount: 4_800, amplitude: 0))
            try await Task.sleep(nanoseconds: 80_000_000)
        }
        await live.settleStreamingForTesting()
        let calls = await recognizer.calls
        XCTAssertEqual(calls.count, 2)
        XCTAssertGreaterThanOrEqual(calls[0].frameCount, 24_000)
        XCTAssertLessThanOrEqual(calls[0].frameCount, 28_800)
        XCTAssertGreaterThanOrEqual(calls[1].frameCount, 41_600,
                                     "The continuation snapshot must retain the rejected prefix")
        XCTAssertEqual(completed.count, 1)
        requests = await verifier.requests
        XCTAssertEqual(requests.count, 2)

        // More silence cannot nominate or verify that already committed turn again.
        sink.appendSystem(makeInt16Buffer(frameCount: 9_600, amplitude: 0))
        await live.settleStreamingForTesting()
        XCTAssertEqual(completed.count, 1)
        requests = await verifier.requests
        XCTAssertEqual(requests.count, 2)
        await live.endStreaming()
    }

    func testConfirmedCandidateCommitsAfterResumeAndRetainsNextPhrasePCM() async throws {
        let recognizer = RecordingRecognizer()
        let verifier = SuspendedSemanticVerifier()
        let live = PhraseEndLiveTranscript(
            recognizer: recognizer,
            pollInterval: 0.05,
            languageSetting: { "en" },
            endOfTurn: { _ in true },
            semanticVerifier: verifier
        )
        var completed: [MeetingSegment] = []
        await live.setOnCompletedPhrase { completed.append($0) }
        let sink = LiveAudioSink()
        await live.beginStreaming(session: makeSession(), sink: sink)

        try await feedSystemCandidate(sink)
        for _ in 0..<100 {
            if await verifier.isWaiting { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let verifierIsWaiting = await verifier.isWaiting
        XCTAssertTrue(verifierIsWaiting, "Semantic verification must be in flight")

        sink.appendSystem(makeInt16Buffer(frameCount: 8_000, amplitude: 12_000))
        for _ in 0..<100 {
            if await live.bufferedAudioSampleCounts.system >= 8_000 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let callsAfterResume = await recognizer.calls
        let prefixFrames = try XCTUnwrap(callsAfterResume.first?.frameCount)
        let prefixSampleCount = Int(prefixFrames)
        let joinedFrames = await live.openPhraseSampleCountsForTesting
        XCTAssertGreaterThan(joinedFrames.system, prefixSampleCount,
                                    "The collector must drain resumed speech while the verifier is suspended")
        let queuedCandidates = await live.queuedCandidateCountForTesting
        XCTAssertEqual(queuedCandidates, 0,
                       "Later speech must not queue a duplicate whole-prefix candidate")

        await verifier.finish(.complete)
        await live.settleStreamingForTesting()

        XCTAssertEqual(completed.count, 1, "The acoustically confirmed prefix remains eligible for late completion")
        let remainingAfterPrefix = await live.openPhraseSampleCountsForTesting
        XCTAssertEqual(remainingAfterPrefix.system, joinedFrames.system - prefixSampleCount,
                       "Accepting the prefix must consume A while preserving exactly the post-snapshot suffix")

        sink.appendSystem(makeInt16Buffer(frameCount: 4_800, amplitude: 0))
        try await Task.sleep(nanoseconds: 80_000_000)
        sink.appendSystem(makeInt16Buffer(frameCount: 4_800, amplitude: 0))
        try await Task.sleep(nanoseconds: 80_000_000)
        await live.settleStreamingForTesting()

        XCTAssertEqual(completed.count, 2, "The buffered next phrase can complete independently")
        XCTAssertEqual(completed[1].startMs, completed[0].endMs,
                       "The next phrase starts at the accepted prefix boundary")
        let calls = await recognizer.calls
        XCTAssertEqual(calls.count, 2)
        XCTAssertLessThan(calls[1].frameCount, prefixFrames,
                          "The next ASR snapshot must exclude the committed prefix")
        XCTAssertEqual(Set(completed.map(\.segmentID)).count, 2, "The first candidate must be emitted once")
        await live.endStreaming()
    }

    func testAcceptedPrefixRetainsNextOnsetUntilItsVADBlockIsAnalyzed() async throws {
        try await assertPendingOnsetSurvivesPrefixCommit(calibrateNoise: false)
    }

    func testCalibratedQuietCannotDiscardTheNextPendingVADBlock() async throws {
        try await assertPendingOnsetSurvivesPrefixCommit(calibrateNoise: true)
    }

    private func assertPendingOnsetSurvivesPrefixCommit(calibrateNoise: Bool) async throws {
        let recognizer = RecordingRecognizer()
        let verifier = SuspendedSemanticVerifier()
        let activity = LiveSpeechActivityDetector(probability: { samples, _ in
            samples.contains { abs($0) > 0.01 } ? 0.9 : 0.1
        })
        let live = PhraseEndLiveTranscript(recognizer: recognizer, pollInterval: 0.05,
                                          languageSetting: { "en" }, semanticVerifier: verifier,
                                          turnProbability: { _ in 0.9 }, speechActivityFactory: { activity })
        var completed: [MeetingSegment] = []
        await live.setOnCompletedPhrase { completed.append($0) }
        let sink = LiveAudioSink()
        await live.beginStreaming(session: makeSession(), sink: sink)
        if calibrateNoise {
            sink.appendSystem(makeInt16Buffer(frameCount: 12_288, amplitude: 0))
            await live.settleStreamingForTesting()
        }
        try await feedSystemCandidate(sink)
        for _ in 0..<100 {
            if await verifier.isWaiting { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let waiting = await verifier.isWaiting
        XCTAssertTrue(waiting)
        let calls = await recognizer.calls
        let prefixCount = Int(try XCTUnwrap(calls.first?.frameCount))
        sink.appendSystem(makeInt16Buffer(frameCount: 1_280, amplitude: 100))
        for _ in 0..<100 {
            let frames = await live.openPhraseSampleCountsForTesting
            if frames.system >= 30_080 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let before = await live.openPhraseSampleCountsForTesting
        await verifier.finish(.complete)
        await live.settleStreamingForTesting()
        XCTAssertEqual(completed.count, 1)
        let after = await live.openPhraseSampleCountsForTesting
        XCTAssertEqual(after.system, before.system - prefixCount,
                       "A's commit must retain B's pending VAD block even before B has speech evidence")
        XCTAssertGreaterThanOrEqual(after.system, 1_280)
        // The real detector has not completed its 4,096-sample VAD block yet.
        // A quiet onset must survive until louder speech completes that block.
        sink.appendSystem(makeInt16Buffer(frameCount: 8_000, amplitude: 12_000))
        await live.settleStreamingForTesting()
        sink.appendSystem(makeInt16Buffer(frameCount: 9_600, amplitude: 0))
        await live.settleStreamingForTesting()
        XCTAssertEqual(completed.count, 2, "B can complete only after its own evidence arrives")
        let finalCalls = await recognizer.calls
        XCTAssertEqual(Int(finalCalls.last?.frameCount ?? 0), before.system - prefixCount + 17_600,
                       "B's ASR must include every sample of its retained onset")
        await live.endStreaming()
    }

    func testRejectedSpokenThoughtSurvivesBeyondEnergyHistoryAndNoiseCap() async throws {
        let recognizer = RecordingRecognizer()
        let live = PhraseEndLiveTranscript(recognizer: recognizer, pollInterval: 0.05,
                                  languageSetting: { "en" },
                                  semanticVerifier: ScriptedSemanticVerifier([.incomplete, .complete]),
                                  turnProbability: { _ in 0.9 }, speechActivityFactory: {
            LiveSpeechActivityDetector(probability: { samples, _ in
                samples.reduce(Float.zero) { $0 + $1 * $1 } / Float(samples.count) > 0.01 ? 0.9 : 0.1
            })
        })
        var completed: [MeetingSegment] = []
        await live.setOnCompletedPhrase { completed.append($0) }
        let sink = LiveAudioSink()
        await live.beginStreaming(session: makeSession(), sink: sink)
        try await feedSystemCandidate(sink)
        await live.settleStreamingForTesting()
        XCTAssertTrue(completed.isEmpty)
        for _ in 0..<6 {
            sink.appendSystem(makeInt16Buffer(frameCount: 48_000, amplitude: 0))
            try await Task.sleep(nanoseconds: 80_000_000)
        }
        await live.settleStreamingForTesting()
        let retained = await live.openPhraseSampleCountsForTesting
        XCTAssertEqual(retained.system, 316_800, "Confirmed speech is not uncalibrated noise when its energy history expires")
        try await feedSystemContinuation(sink)
        await live.settleStreamingForTesting()
        let calls = await recognizer.calls
        XCTAssertEqual(completed.count, 1)
        XCTAssertGreaterThanOrEqual(calls.last?.frameCount ?? 0, 324_800)
        XCTAssertEqual(completed.first?.startMs, 0)
        await live.endStreaming()
    }

    func testConsumedPrefixCannotLendItsEvidenceToTheNextThought() async throws {
        for withholdEnergy in [false, true] {
            let activity = SecondEvidenceAwaitingConfirmation(withholdEnergy: withholdEnergy)
            let verifier = SuspendedSemanticVerifier()
            let live = PhraseEndLiveTranscript(recognizer: RecordingRecognizer(), pollInterval: 0.05,
                                      languageSetting: { "en" }, semanticVerifier: verifier,
                                      turnProbability: { _ in 0.9 }, speechActivityFactory: { activity })
            var completed: [MeetingSegment] = []
            await live.setOnCompletedPhrase { completed.append($0) }
            let sink = LiveAudioSink()
            await live.beginStreaming(session: makeSession(), sink: sink)
            try await feedSystemCandidate(sink)
            for _ in 0..<100 {
                if await verifier.isWaiting { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            let waiting = await verifier.isWaiting
            XCTAssertTrue(waiting)
            try await feedSystemContinuation(sink)
            await verifier.finish(.complete)
            await live.settleStreamingForTesting()
            XCTAssertEqual(completed.count, 1, "Both detectors need evidence in the second thought's own window; withholdEnergy=\(withholdEnergy)")
            await activity.confirmSecondEvidence()
            await live.settleStreamingForTesting()
            XCTAssertEqual(completed.count, 2)
            await live.endStreaming()
        }
    }

    func testEmptyAndUncertainCandidatesNeverCommit() async throws {
        let recognizer = RecordingRecognizer()
        await recognizer.setTextToReturn("")
        let verifier = ScriptedSemanticVerifier([.uncertain])
        let live = PhraseEndLiveTranscript(
            recognizer: recognizer,
            pollInterval: 0.05,
            languageSetting: { "en" },
            endOfTurn: { _ in true },
            semanticVerifier: verifier
        )
        var previews: [MeetingSegment] = []
        var completed: [MeetingSegment] = []
        await live.setOnPartial { previews.append($0) }
        await live.setOnCompletedPhrase { completed.append($0) }
        let sink = LiveAudioSink()
        await live.beginStreaming(session: makeSession(), sink: sink)

        try await feedSystemCandidate(sink)
        await live.settleStreamingForTesting()
        XCTAssertTrue(previews.isEmpty)
        XCTAssertTrue(completed.isEmpty)
        var requests = await verifier.requests
        XCTAssertTrue(requests.isEmpty, "Empty ASR text must skip semantic verification")

        await recognizer.setTextToReturn("Звездочка Опшенс")
        sink.appendSystem(makeInt16Buffer(frameCount: 8_000, amplitude: 12_000))
        try await Task.sleep(nanoseconds: 80_000_000)
        for _ in 0..<2 {
            sink.appendSystem(makeInt16Buffer(frameCount: 4_800, amplitude: 0))
            try await Task.sleep(nanoseconds: 80_000_000)
        }
        await live.settleStreamingForTesting()

        XCTAssertEqual(previews.map(\.text), ["Звездочка Опшенс"])
        XCTAssertTrue(completed.isEmpty, "An uncertain transcript may appear as a preview only")
        requests = await verifier.requests
        XCTAssertEqual(requests.count, 1)
        await live.endStreaming()
    }

    func testASRErrorNeverCommitsCandidate() async throws {
        let verifier = FixedSemanticVerifier(verdict: .complete)
        let live = PhraseEndLiveTranscript(
            recognizer: FailingRecognizer(),
            pollInterval: 0.05,
            languageSetting: { "en" },
            endOfTurn: { _ in true },
            semanticVerifier: verifier
        )
        var completed: [MeetingSegment] = []
        await live.setOnCompletedPhrase { completed.append($0) }
        let sink = LiveAudioSink()
        await live.beginStreaming(session: makeSession(), sink: sink)

        try await feedSystemCandidate(sink)
        await live.settleStreamingForTesting()

        XCTAssertTrue(completed.isEmpty, "A recognition error cannot be accepted as a complete phrase")
        await live.endStreaming()
    }

    func testPauseFallbackCanNominateWhenSmartTurnMisses() async throws {
        let recognizer = RecordingRecognizer()
        let verifier = FixedSemanticVerifier(verdict: .complete)
        let detector = TurnDetectorStub(returnDecision: false)
        let live = PhraseEndLiveTranscript(
            recognizer: recognizer,
            pollInterval: 0.05,
            languageSetting: { "en" },
            endOfTurn: { samples in detector.recordCall(sampleCount: samples.count) },
            semanticVerifier: verifier
        )
        var previews: [MeetingSegment] = []
        var completed: [MeetingSegment] = []
        await live.setOnPartial { previews.append($0) }
        await live.setOnCompletedPhrase { completed.append($0) }
        let sink = LiveAudioSink()
        await live.beginStreaming(session: makeSession(), sink: sink)

        sink.appendSystem(makeInt16Buffer(frameCount: 19_200, amplitude: 12_000))
        try await Task.sleep(nanoseconds: 80_000_000)
        for _ in 0..<6 {
            sink.appendSystem(makeInt16Buffer(frameCount: 4_800, amplitude: 0))
            try await Task.sleep(nanoseconds: 80_000_000)
        }
        await live.settleStreamingForTesting()

        XCTAssertEqual(detector.callCounts, 1, "Acoustic evidence is checked once at the frozen voice end")
        XCTAssertEqual(previews.count, 1, "Pause fallback may expose the ASR result as a preview")
        XCTAssertTrue(completed.isEmpty, "Pause fallback cannot bypass negative acoustic evidence")
        await live.endStreaming()
    }

    // MARK: - 6. Flag default in tests

    func testTurnDetectionEnabledFlagDefaultFalseInTests() {
        XCTAssertFalse(PhraseEndLiveTranscript.turnDetectionEnabled, "turnDetectionEnabled must be false in tests unless injected")
    }
}
