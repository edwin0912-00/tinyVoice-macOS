import AVFoundation
import CoreML
import CryptoKit
import FluidAudio
import XCTest
@testable import AEDWhisper

/// Opt-in replay of hash-manifested public speech, never the owner's microphone.
@MainActor
final class LivePhrasePublicReplayTests: XCTestCase {
    private static let liveChunkConcurrency = 1
    private var noiseState: UInt64 = 0x74696e79566f6963
    private final class ProbabilityTrace: @unchecked Sendable {
        let detector: TurnDetector
        private let lock = NSLock()
        private var values: [[String: Double]] = []
        init(_ detector: TurnDetector) { self.detector = detector }
        func probability(_ samples: [Float]) -> Float {
            let probability = (try? detector.endOfTurnProbability(samples)) ?? -1
            lock.lock()
            values.append(["samples":Double(samples.count), "probability":Double(probability)])
            lock.unlock()
            return probability
        }
        func take() -> [[String: Double]] {
            lock.lock(); defer { lock.unlock() }
            let result = values; values.removeAll(); return result
        }
    }

    private actor Recognizer: LivePartialRecognizing {
        let engine: WhisperEngine
        private var transcripts: [String] = []
        private var elapsedTimes: [Double] = []
        private var languages: [String] = []
        private var audioCopies: [String] = []
        private var preparationSeconds: [Double] = []
        private var preparationErrors: [String] = []
        func takePreparationErrors() -> [String] {
            defer { preparationErrors.removeAll() }
            return preparationErrors
        }
        func takePreparationSeconds() -> [Double] {
            defer { preparationSeconds.removeAll() }
            return preparationSeconds
        }
        func prepareForLiveMeeting() async {
            let started = Date()
            await LiveTranscribingBridge(engine: engine, phraseEndEnabled: true).prepareForLiveMeeting()
            preparationSeconds.append(Date().timeIntervalSince(started))
        }
        func takeLanguages() -> [String] {
            defer { languages.removeAll() }
            return languages
        }
        func takeAudioCopies() -> [String] {
            defer { audioCopies.removeAll() }
            return audioCopies
        }
        func takeElapsedTimes() -> [Double] {
            defer { elapsedTimes.removeAll() }
            return elapsedTimes
        }
        func takeTranscripts() -> [String] {
            defer { transcripts.removeAll() }
            return transcripts
        }
        init(models: AsrModels) { engine = WhisperEngine(preloadedParakeetModels: models) }
        func transcribePartial(audioURL: URL, language: String?) async throws -> String {
            let started = Date()
            languages.append(language ?? "auto")
            if let path = ProcessInfo.processInfo.environment["PHRASE_ASR_SNAPSHOT_DIR"] {
                let folder = URL(fileURLWithPath: path, isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let copy = folder.appendingPathComponent("\(UUID().uuidString).wav")
                try FileManager.default.copyItem(at: audioURL, to: copy)
                audioCopies.append(copy.path)
            }
            let text = try await LiveTranscribingBridge(engine: engine, phraseEndEnabled: true)
                .transcribePartial(audioURL: audioURL, language: language)
            elapsedTimes.append(Date().timeIntervalSince(started))
            transcripts.append(text)
            return text
        }
    }

    private actor ReplayCLIRunner: ProcessRunning {
        private var calls: [[String: Any]] = []
        func run(executable: String, arguments: [String], stdin: String?, timeout: TimeInterval) async throws -> String {
            let started = Date()
            do {
                let output = try await SystemProcessRunner().run(executable: executable, arguments: arguments,
                                                                stdin: stdin, timeout: timeout)
                let json = (try? JSONSerialization.jsonObject(with: Data(output.utf8))) as? [String: Any]
                calls.append(["seconds": Date().timeIntervalSince(started), "timeout": timeout,
                              "models": (json?["modelUsage"] as? [String: Any]).map { Array($0.keys).sorted() } ?? [],
                              "apiMilliseconds": json?["duration_api_ms"] ?? NSNull(),
                              "isError": json?["is_error"] ?? NSNull()])
                return output
            } catch {
                calls.append(["seconds": Date().timeIntervalSince(started), "timeout": timeout,
                              "error": error.localizedDescription])
                throw error
            }
        }
        func take() -> [[String: Any]] {
            defer { calls.removeAll() }
            return calls
        }
    }

    private struct UnavailableBrain: PromptAnswering {
        let brainName = "disabled-replay-backend"
        func isAvailable() async -> Bool { false }
        func ask(_ prompt: String, timeout: TimeInterval) async throws -> String {
            throw MeetingBrainError(message: "Replay must use the explicitly selected Claude backend")
        }
    }

    private struct SyntheticQueueMemory: AssistantRetrieving {
        func retrieve(_ query: String, limit: Int) async -> [UnifiedSearch.UnifiedHit] {
            [.init(source: .meetingSegment,
                   text: "Синтетична тестова довідка: статус черги означає, що завдання очікує вільного виконавця і ще не обробляється.",
                   when: Date(timeIntervalSince1970: 0),
                   citation: .init(meetingID: "synthetic-queue", claimID: nil,
                                   segmentIDs: ["synthetic-queue-1"], speaker: "Test fixture", startMs: 0,
                                   documentTitle: nil, chunkOrdinal: nil), score: 1)]
        }
    }

    private final class AssistantTrace: @unchecked Sendable {
        private let lock = NSLock()
        private var rows: [[String: Any]] = []
        func record(_ observations: AssistantObservations) {
            lock.lock(); defer { lock.unlock() }
            for callout in observations.brainCallouts {
                rows.append(["at": Date().timeIntervalSince1970, "text": callout.text,
                             "isProposal": callout.isProposal, "citations": callout.citations])
            }
        }
        func snapshot() -> [[String: Any]] { lock.lock(); defer { lock.unlock() }; return rows }
    }

    private final class ReplayStreamEvents: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [[String: Any]] = []
        func record(_ output: String) {
            let json = (try? JSONSerialization.jsonObject(with: Data(output.utf8))) as? [String: Any]
            lock.lock(); defer { lock.unlock() }
            calls.append(["models": (json?["modelUsage"] as? [String: Any]).map { Array($0.keys).sorted() } ?? [],
                          "apiMillisecondsCumulative": json?["duration_api_ms"] ?? NSNull(),
                          "isError": json?["is_error"] ?? NSNull()])
        }
        func take() -> [[String: Any]] {
            lock.lock(); defer { lock.unlock() }
            defer { calls.removeAll() }
            return calls
        }
    }

    private actor TimedVerifier: LivePhraseSemanticVerifying {
        private let base: any LivePhraseSemanticVerifying
        private let cliRunner: ReplayCLIRunner?
        private let streamEvents: ReplayStreamEvents?
        init() throws {
            let provider = ProcessInfo.processInfo.environment["PHRASE_SEMANTIC_PROVIDER"] ?? "ollama"
            switch provider {
            case "ollama":
                streamEvents = nil
                base = OllamaLivePhraseSemanticVerifier()
                cliRunner = nil
            case "claude":
                streamEvents = nil
                let runner = ReplayCLIRunner()
                cliRunner = runner
                base = CLILivePhraseSemanticVerifier(answerer: ClaudeCodeBrain(model: nil, runner: runner))
            case "claude-stream":
                cliRunner = nil
                let events = ReplayStreamEvents()
                streamEvents = events
                base = ClaudePhraseSession(observer: { events.record($0) },
                    model: ProcessInfo.processInfo.environment["PHRASE_CLAUDE_MODEL"])
            default:
                throw MeetingBrainError(message: "Unknown replay semantic provider: \(provider)")
            }
        }
        func takeCLICalls() async -> [[String: Any]] {
            if let streamEvents { return streamEvents.take() }
            return await cliRunner?.take() ?? []
        }
        func stop() async { await base.stop() }
        private var warmTimes: [Double] = []
        private var verificationTimes: [Double] = []
        private var verdicts: [String] = []
        private let acousticControl = ProcessInfo.processInfo.environment["PHRASE_SEMANTIC_CONTROL"] == "1"
        func takeVerdicts() -> [String] {
            defer { verdicts.removeAll() }
            return verdicts
        }
        func prepare() async {
            guard !acousticControl else { return }
            let started = Date()
            await base.prepare()
            warmTimes.append(Date().timeIntervalSince(started))
        }
        func verify(text: String) async -> LivePhraseSemanticVerdict {
            await verify(text: text, previousCompletedThought: nil)
        }
        func verify(text: String, previousCompletedThought: String?) async -> LivePhraseSemanticVerdict {
            let started = Date()
            let verdict: LivePhraseSemanticVerdict
            if acousticControl { verdict = .complete }
            else { verdict = await base.verify(text: text, previousCompletedThought: previousCompletedThought) }
            verificationTimes.append(Date().timeIntervalSince(started))
            verdicts.append(verdict.rawValue)
            return verdict
        }
        func takeTimings() -> [String: [Double]] {
            defer { warmTimes.removeAll(); verificationTimes.removeAll() }
            return ["warmSeconds": warmTimes, "verificationSeconds": verificationTimes]
        }
    }

    private actor ActivityTrace: LiveSpeechActivityDetecting {
        let base: any LiveSpeechActivityDetecting
        private var values: [[String: Double]] = []
        init(_ base: any LiveSpeechActivityDetecting) { self.base = base }
        func append(_ samples: [Int16], lane: Lane) async throws -> LiveSpeechActivitySnapshot {
            let result = try await base.append(samples, lane: lane)
            if !samples.isEmpty {
                values.append(["sampleMs": Double(result.sampleCount) / 16,
                               "energyMs": Double(result.lastEnergySpeechSample ?? -16) / 16,
                               "vadMs": Double(result.lastVADSpeechSample ?? -16) / 16,
                               "noisePower": Double(result.noisePower ?? -1)])
            }
            return result
        }
        func take() -> [[String: Double]] { values }
    }

    func testPublicSpeechDoesNotReachAgentBeforeItsEndpoint() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let manifestPath = environment["PHRASE_FIXTURE_MANIFEST"],
              let modelPath = environment["PUBLIC_ASR_MODEL_PATH"] else {
            throw XCTSkip("Set public fixture manifest and isolated local ASR path for real pipeline replay")
        }
        let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: manifestPath))) as! [[String: Any]]
        let configuration = MLModelConfiguration()
        configuration.computeUnits = ProcessInfo.processInfo.environment["PUBLIC_ASR_COMPUTE_UNITS"] == "production"
            ? .cpuAndNeuralEngine : .cpuOnly
        let models = try await AsrModels.load(from: URL(fileURLWithPath: modelPath),
                                             configuration: configuration, version: .v3,
                                             encoderComputeUnits: configuration.computeUnits)
        let recognizer = Recognizer(models: models)
        let detector = TurnDetector(computeUnits: .cpuOnly)
        try detector.prepare()
        var report: [[String: Any]] = []
        let paddingChunks = Int(environment["PHRASE_PADDING_CHUNKS"] ?? "16") ?? 16
        let continuous = environment["PHRASE_CONTINUOUS_REPLAY"] == "1"
        let observeOnly = environment["PHRASE_REPLAY_OBSERVE_ONLY"] == "1"
        let replayLane = environment["PHRASE_REPLAY_LANE"] ?? "system"
        let micRate = replayLane == "mic48" ? 48_000 : (replayLane == "mic16" ? 16_000 : 0)
        let trace = ProbabilityTrace(detector)
        var verifier = try TimedVerifier()
        let activityFactory: (@Sendable () -> any LiveSpeechActivityDetecting)?
        if let vadPath = environment["PHRASE_VAD_MODEL_PATH"] {
            activityFactory = LiveSpeechActivityDetector.localFactory(modelURL: URL(fileURLWithPath: vadPath))
        } else {
            activityFactory = nil
        }
        var live = PhraseEndLiveTranscript(recognizer: recognizer, languageSetting: { nil },
                                  semanticVerifier: verifier, turnProbability: { trace.probability($0) },
                                  speechActivityFactory: activityFactory)
        let sharedSink = LiveAudioSink()
        if micRate > 0 { sharedSink.setMicSampleRate(Double(micRate)) }
        let speed = Double(environment["PHRASE_REPLAY_SPEED"] ?? "1") ?? 1
        let delay = UInt64(100_000_000 / max(speed, 1))
        let session = MeetingSession(id: "public-chain", startedAt: Date(), endedAt: nil)
        var audioOffsetSamples = 0
        if continuous { await live.beginStreaming(session: session, sink: sharedSink) }
        for fixture in manifest {
            if !continuous {
                await verifier.stop()
                verifier = try TimedVerifier()
                live = PhraseEndLiveTranscript(recognizer: recognizer, languageSetting: { nil },
                                      semanticVerifier: verifier, turnProbability: { trace.probability($0) },
                                      speechActivityFactory: activityFactory)
            }
            let sink = continuous ? sharedSink : LiveAudioSink()
            if micRate > 0 { sink.setMicSampleRate(Double(micRate)) }
            let dropsBefore = micRate > 0 ? sink.droppedSampleCounts.mic : sink.droppedSampleCounts.system
            let pcm = try Data(contentsOf: URL(fileURLWithPath: fixture["path"] as! String))
            let digest = SHA256.hash(data: pcm).map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(digest, fixture["sha256"] as? String, "Public fixture bytes changed")
            let floats = pcm.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            let samples = floats.map { Int16(max(-32768, min(32767, Int($0 * 32768)))) }
            var completed: [MeetingSegment] = []
            var emissionWallSeconds: [Double] = []
            var emissionInputMs: [Double] = []
            var suppliedSamples = 0
            var replayStarted = Date()
            let assistantEnabled = environment["PHRASE_ASSISTANT_REPLAY"] == "1"
            let assistantDomain = "phrase-assistant-replay-\(UUID())"
            let assistantDefaults = UserDefaults(suiteName: assistantDomain)!
            defer { assistantDefaults.removePersistentDomain(forName: assistantDomain) }
            let assistantRunner = ReplayCLIRunner()
            let assistantTrace = AssistantTrace()
            var assistant: AssistantSession?
            if assistantEnabled {
                MeetingBrainSettings.setChoice(.claude, defaults: assistantDefaults)
                let brain = MeetingBrain(ollama: UnavailableBrain(),
                    claude: ClaudeCodeBrain(runner: assistantRunner), codex: UnavailableBrain(),
                    defaults: assistantDefaults, onOutcome: nil)
                let transport = MeetingBrainAssistantTransport(brain: brain, choice: { .claude })
                assistant = AssistantSession(modes: AssistantModePolicy(defaults: assistantDefaults),
                    retriever: SyntheticQueueMemory(),
                    classifier: AssistantMomentClassifier(transport: transport),
                    proposer: AssistantProposer(transport: transport))
                await assistant?.setOnObservationsChange { assistantTrace.record($0) }
                await assistant?.setLevel(.answering)
            }
            let receivingAssistant = assistant
            await live.setOnCompletedPhrase {
                completed.append($0)
                emissionWallSeconds.append(Date().timeIntervalSince(replayStarted))
                emissionInputMs.append(Double(suppliedSamples) / 16)
                let segment = $0
                Task { await receivingAssistant?.addPartial(segment, completionVerified: true) }
            }
            if !continuous { await live.beginStreaming(session: session, sink: sink) }
            replayStarted = Date()
            var lastSpeechSample = 0
            for offset in stride(from: 0, to: samples.count, by: 1600) {
                let slice = Array(samples[offset..<min(offset + 1600, samples.count)])
                let rms = sqrt(slice.reduce(0.0) { $0 + pow(Double($1) / 32768, 2) } / Double(slice.count))
                if rms >= Double(PhraseEndLiveTranscript.endpointSpeechRMSThreshold) { lastSpeechSample = offset + slice.count }
                suppliedSamples += slice.count
                try append(slice, to: sink, micRate: micRate)
                try await Task.sleep(nanoseconds: delay)
            }
            let sourceFinishedWallSeconds = Date().timeIntervalSince(replayStarted)
            // The capture device continues delivering room silence after speech.
            for _ in 0..<paddingChunks {
                suppliedSamples += 1600
                try append([Int16](repeating: 0, count: 1600), to: sink, micRate: micRate)
                try await Task.sleep(nanoseconds: delay)
            }
            await live.settleStreamingForTesting()
            if !continuous { await live.endStreaming(); await verifier.stop() }
            let expectedComplete = fixture["complete"] as? Bool ?? false
            let speechEndMs = Double(audioOffsetSamples + lastSpeechSample) / 16
            let premature = completed.contains { Double($0.endMs) < speechEndMs - 300 }
            let dropsAfter = micRate > 0 ? sink.droppedSampleCounts.mic : sink.droppedSampleCounts.system
            if assistantEnabled, expectedComplete {
                let deadline = Date().addingTimeInterval(45)
                while Date() < deadline, !assistantTrace.snapshot().contains(where: { $0["isProposal"] as? Bool == true }) {
                    try await Task.sleep(nanoseconds: 50_000_000)
                }
            }
            let assistantRows = assistantTrace.snapshot().map { row -> [String: Any] in
                var row = row
                row["wallSeconds"] = (row.removeValue(forKey: "at") as! Double) - replayStarted.timeIntervalSince1970
                return row
            }
            await assistant?.setLevel(.off)
            let assistantCalls = await assistantRunner.take()
            if assistantEnabled {
                XCTAssertEqual(assistantRows.isEmpty, !expectedComplete, "Only completed speech may produce a callout")
                XCTAssertEqual(assistantCalls.isEmpty, !expectedComplete, "Incomplete speech must not reach assistant models")
                if expectedComplete {
                    XCTAssertTrue(assistantRows.contains { $0["isProposal"] as? Bool == true }, "Expected a grounded proposal from synthetic queue memory")
                    XCTAssertTrue(assistantRows.contains { ($0["citations"] as? [String])?.contains("synthetic-queue-1") == true })
                }
            }
            report.append(["observeOnly": observeOnly, "oracleProvided": fixture["complete"] != nil, "noiseRMS": Double(environment["PHRASE_NOISE_RMS"] ?? "0") ?? 0, "replayLane": replayLane, "index": fixture["index"]!, "expectedComplete": expectedComplete,
                           "assistantEnabled": assistantEnabled, "assistantMemory": assistantEnabled ? "synthetic queue fixture; no user knowledge store" : "none",
                           "assistantEvents": assistantRows, "assistantCLICalls": assistantCalls,
                           "emissions": completed.count, "premature": premature,
                           "speechEndMs": speechEndMs, "endpointsMs": completed.map(\.endMs),
                           "sourceDurationSeconds": Double(samples.count) / 16_000,
                           "asrChunkConcurrency": Self.liveChunkConcurrency,
                           "sourceFinishedWallSeconds": sourceFinishedWallSeconds,
                           "emissionWallSeconds": emissionWallSeconds,
                           "emissionInputMs": emissionInputMs,
                           "probabilities": trace.take(),
                           "candidateTranscripts": await recognizer.takeTranscripts(),
                           "asrSeconds": await recognizer.takeElapsedTimes(),
                           "asrLanguages": await recognizer.takeLanguages(),
                           "asrAudioCopies": await recognizer.takeAudioCopies(),
                           "asrPreparationSeconds": await recognizer.takePreparationSeconds(),
                           "asrPreparationErrors": await recognizer.takePreparationErrors(),
                           "verifierTimings": await verifier.takeTimings(),
                           "semanticVerdicts": await verifier.takeVerdicts(),
                           "semanticControl": environment["PHRASE_SEMANTIC_CONTROL"] == "1",
                           "semanticProvider": environment["PHRASE_SEMANTIC_PROVIDER"] ?? "ollama",
                           "cliCalls": await verifier.takeCLICalls(),
                           "committedTexts": completed.map(\.text),
                           "droppedSamples": dropsAfter - dropsBefore])
            XCTAssertEqual(dropsAfter, dropsBefore, "Replay must not drop audio")
            if !observeOnly {
                XCTAssertNotNil(fixture["complete"], "Accuracy replay requires an explicit oracle")
                XCTAssertFalse(premature, "Agent fired before remaining speech in fixture \(fixture["index"]!)")
                XCTAssertEqual(completed.count, expectedComplete ? 1 : 0,
                               "Wrong phrase endpoint count in fixture \(fixture["index"]!)")
            }
            if continuous { audioOffsetSamples += samples.count + paddingChunks * 1600 }
        }
        await live.endStreaming()
        await verifier.stop()
        if let path = environment["PHRASE_REPLAY_REPORT"] {
            try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
                .write(to: URL(fileURLWithPath: path))
        }
    }

    func testCompletedPhrasesStaySeparateAtNaturalConversationCadence() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["PHRASE_CONTINUOUS_REALTIME"] == "1",
              let manifestPath = env["PHRASE_FIXTURE_MANIFEST"],
              let modelPath = env["PUBLIC_ASR_MODEL_PATH"] else {
            throw XCTSkip("Opt-in real conversation cadence replay requires public fixtures and isolated ASR")
        }
        let rows = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: manifestPath))) as! [[String: Any]]
        let fixtures = rows.filter { $0["complete"] as? Bool == true }
        XCTAssertGreaterThan(fixtures.count, 1)
        let configuration = MLModelConfiguration()
        configuration.computeUnits = ProcessInfo.processInfo.environment["PUBLIC_ASR_COMPUTE_UNITS"] == "production"
            ? .cpuAndNeuralEngine : .cpuOnly
        let models = try await AsrModels.load(from: URL(fileURLWithPath: modelPath),
                                             configuration: configuration, version: .v3,
                                             encoderComputeUnits: configuration.computeUnits)
        let recognizer = Recognizer(models: models)
        let detector = TurnDetector(computeUnits: .cpuOnly)
        try detector.prepare()
        let trace = ProbabilityTrace(detector)
        let verifier = try TimedVerifier()
        let activity = env["PHRASE_VAD_MODEL_PATH"].map {
            ActivityTrace(LiveSpeechActivityDetector.localFactory(modelURL: URL(fileURLWithPath: $0))())
        }
        let activityFactory: (@Sendable () -> any LiveSpeechActivityDetecting)? = activity.map { trace in { trace } }
        let live = PhraseEndLiveTranscript(recognizer: recognizer, languageSetting: { nil },
                                  semanticVerifier: verifier, turnProbability: { trace.probability($0) },
                                  speechActivityFactory: activityFactory)
        let sink = LiveAudioSink()
        var completed: [MeetingSegment] = []
        let playbackStarted = Date()
        var callbackElapsed: [Double] = []
        var playbackEnds: [Double] = []
        await live.setOnCompletedPhrase {
            completed.append($0)
            callbackElapsed.append(Date().timeIntervalSince(playbackStarted))
        }
        await live.beginStreaming(session: MeetingSession(id: "natural-cadence", startedAt: Date(), endedAt: nil), sink: sink)
        let gapChunks = Int(env["PHRASE_CHAIN_GAP_CHUNKS"] ?? "8") ?? 8
        for fixture in fixtures {
            let bytes = try Data(contentsOf: URL(fileURLWithPath: fixture["path"] as! String))
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(digest, fixture["sha256"] as? String)
            let floats = bytes.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            let samples = floats.map { Int16(max(-32768, min(32767, Int($0 * 32768)))) }
            for offset in stride(from: 0, to: samples.count, by: 1600) {
                try append(Array(samples[offset..<min(offset + 1600, samples.count)]), to: sink, micRate: 0)
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            playbackEnds.append(Date().timeIntervalSince(playbackStarted))
            for _ in 0..<max(0, gapChunks) {
                try append([Int16](repeating: 0, count: 1600), to: sink, micRate: 0)
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            // Never wait for ASR here: a real device keeps capturing the next phrase.
        }
        for _ in 0..<60 {
            try append([Int16](repeating: 0, count: 1600), to: sink, micRate: 0)
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        await live.settleStreamingForTesting()
        await live.endStreaming()
        await verifier.stop()
        let report: [String: Any] = [
            "asrChunkConcurrency": Self.liveChunkConcurrency,
            "activity": (await activity?.take()) ?? [],
            "expectedCount": fixtures.count, "actualCount": completed.count,
            "noiseRMS": Double(env["PHRASE_NOISE_RMS"] ?? "0") ?? 0,
            "callbackElapsedSeconds": callbackElapsed, "playbackEndsSeconds": playbackEnds,
            "gapMs": gapChunks * 100, "droppedSamples": sink.droppedSampleCounts.system,
            "segments": completed.map { segment -> [String: Any] in
                ["startMs": segment.startMs, "endMs": segment.endMs, "text": segment.text]
            },
            "candidateTranscripts": await recognizer.takeTranscripts(),
            "asrPreparationSeconds": await recognizer.takePreparationSeconds(),
            "asrPreparationErrors": await recognizer.takePreparationErrors(),
                           "asrSeconds": await recognizer.takeElapsedTimes(),
                           "verifierTimings": await verifier.takeTimings(),
            "semanticVerdicts": await verifier.takeVerdicts(),
            "semanticControl": env["PHRASE_SEMANTIC_CONTROL"] == "1",
            "semanticProvider": env["PHRASE_SEMANTIC_PROVIDER"] ?? "ollama",
            "cliCalls": await verifier.takeCLICalls(), "probabilities": trace.take()
        ]
        if let path = env["PHRASE_CHAIN_REPORT"] {
            try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
                .write(to: URL(fileURLWithPath: path))
        }
        XCTAssertEqual(sink.droppedSampleCounts.system, 0)
        XCTAssertEqual(completed.count, fixtures.count,
                       "Each completed phrase must reach the agent separately while capture continues")
    }

    /// Replay source PCM through the actual mic conversion route, without opening a device.
    private func append(_ sourceSamples: [Int16], to sink: LiveAudioSink, micRate: Int) throws {
        let noiseRMS = Double(ProcessInfo.processInfo.environment["PHRASE_NOISE_RMS"] ?? "0") ?? 0
        var samples = sourceSamples
        if noiseRMS.isFinite, noiseRMS > 0 {
            let amplitude = min(noiseRMS, 1) * sqrt(3) * 32768
            for index in samples.indices {
                noiseState = noiseState &* 6364136223846793005 &+ 1442695040888963407
                let uniform = Double(noiseState >> 11) / 9007199254740992
                let value = Double(samples[index]) + (uniform * 2 - 1) * amplitude
                samples[index] = Int16(max(-32768, min(32767, Int(value.rounded()))))
            }
        }
        guard micRate > 0 else {
            sink.appendSystem(try buffer(samples))
            return
        }
        let repetitions = micRate / 16_000
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                                sampleRate: Double(micRate), channels: 1, interleaved: false))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format,
                                                frameCapacity: AVAudioFrameCount(samples.count * repetitions)))
        pcm.frameLength = AVAudioFrameCount(samples.count * repetitions)
        let channel = try XCTUnwrap(pcm.floatChannelData)[0]
        for (index, sample) in samples.enumerated() {
            for offset in 0..<repetitions { channel[index * repetitions + offset] = Float(sample) / 32768 }
        }
        sink.appendMic(pcm)
    }

    private func buffer(_ samples: [Int16]) throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000,
                                                channels: 1, interleaved: true))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)))
        buffer.frameLength = AVAudioFrameCount(samples.count)
        let data = try XCTUnwrap(buffer.int16ChannelData)
        samples.withUnsafeBufferPointer { if let base = $0.baseAddress { data[0].update(from: base, count: $0.count) } }
        return buffer
    }
}
