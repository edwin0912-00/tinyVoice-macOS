import CoreML
import CryptoKit
import FluidAudio
import Foundation
import XCTest
import WhisperKit
@testable import AEDWhisper

final class PublicSpeechTranscriptionExperimentTests: XCTestCase {
    func testCompareCachedWhisperOnUnclearHistory() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["PHRASE_WHISPER_AUDIT"] == "1", let audio = env["WHISPER_AUDIT_AUDIO"],
              let folder = env["WHISPER_AUDIT_MODEL"], let tokenizer = env["WHISPER_AUDIT_TOKENIZER"],
              let output = env["WHISPER_AUDIT_OUTPUT"] else { throw XCTSkip("Opt-in cached Whisper comparison") }
        for name in ["tokenizer.json", "tokenizer_config.json"] {
            let bytes = try Data(contentsOf: URL(fileURLWithPath: tokenizer).appendingPathComponent(name))
            _ = try JSONSerialization.jsonObject(with: bytes)
        }
        let started = Date()
        let kit = try await WhisperKit(modelFolder: folder, tokenizerFolder: URL(fileURLWithPath: tokenizer),
                                      computeOptions: ModelComputeOptions(melCompute: .cpuOnly, audioEncoderCompute: .cpuOnly,
                                                                          textDecoderCompute: .cpuOnly, prefillCompute: .cpuOnly),
                                      verbose: true, prewarm: false, load: true, download: false)
        let loaded = Date()
        let result: [TranscriptionResult] = try await kit.transcribe(audioPath: audio,
            decodeOptions: DecodingOptions(language: "uk", temperatureFallbackCount: 0, skipSpecialTokens: true))
        let text = result.map(\.text).joined(separator: " ")
        XCTAssertFalse(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        let report: [String: Any] = ["text": text, "loadSeconds": loaded.timeIntervalSince(started),
                                     "ASRSeconds": Date().timeIntervalSince(loaded), "download": false]
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            .write(to: URL(fileURLWithPath: output))
        await kit.unloadModels()
    }

    func testMeetingEngineSharesPreloadedModelsAndWarmupDoesNotLearnSyntheticSpeech() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let modelPath = env["PUBLIC_ASR_MODEL_PATH"], let wavPath = env["PUBLIC_MEETING_ENGINE_WAV"],
              let outputPath = env["PUBLIC_MEETING_ENGINE_OUTPUT"] else {
            throw XCTSkip("Opt-in meeting engine check requires cached models and public WAV")
        }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        let models = try await AsrModels.load(from: URL(fileURLWithPath: modelPath),
                                             configuration: configuration, version: .v3,
                                             encoderComputeUnits: .cpuOnly)
        let engine = WhisperEngine(preloadedParakeetModels: models)
        _ = try await engine.transcribeMeeting(audioURL: URL(fileURLWithPath: wavPath), language: "en")
        XCTAssertFalse(engine.hasLivePhraseManager, "The beta path must not create an experimental manager")
        let first = try await engine.transcribeMeetingPhrase(audioURL: URL(fileURLWithPath: wavPath), language: "en")
        XCTAssertTrue(engine.hasLivePhraseManager)
        let firstDuration = engine.lastFirstPassDuration
        let scripts = engine.recentScripts
        let activeEngine = engine.activeEngine
        await engine.prepareForLiveMeeting()
        let warmupPreservedLanguageVotes = engine.recentScripts == scripts
        XCTAssertEqual(engine.recentScripts, scripts, "Synthetic warm-up must not cast language votes")
        XCTAssertEqual(engine.activeEngine, activeEngine)
        XCTAssertEqual(engine.lastFirstPassDuration, firstDuration)
        let second = try await engine.transcribeMeetingPhrase(audioURL: URL(fileURLWithPath: wavPath), language: "en")
        for text in [first, second] {
            XCTAssertTrue(text.lowercased().contains("recipe"))
            XCTAssertTrue(text.lowercased().contains("rating"))
            XCTAssertTrue(text.lowercased().contains("thank you"))
        }
        let receipt: [String: Any] = ["firstText": first, "secondText": second,
                                     "firstASRSeconds": firstDuration ?? -1,
                                     "secondASRSeconds": engine.lastFirstPassDuration ?? -1,
                                     "warmupPreservedLanguageVotes": warmupPreservedLanguageVotes]
        try JSONSerialization.data(withJSONObject: receipt, options: [.prettyPrinted, .sortedKeys])
            .write(to: URL(fileURLWithPath: outputPath))
    }

    func testExistingLocalASRReadsPublicFixtureWords() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let modelPath = env["PUBLIC_ASR_MODEL_PATH"], let manifestPath = env["PUBLIC_ASR_MANIFEST"],
              let outputPath = env["PUBLIC_ASR_OUTPUT"] else {
            throw XCTSkip("Public ASR experiment needs isolated cached models and fixture manifest")
        }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        let models = try await AsrModels.load(from: URL(fileURLWithPath: modelPath),
                                             configuration: configuration, version: .v3,
                                             encoderComputeUnits: .cpuOnly)
        let manager = AsrManager(config: ASRConfig(parallelChunkConcurrency: 4,
                                                  streamingEnabled: true,
                                                  streamingThreshold: 480_000,
                                                  melChunkContext: false), models: models)
        let verifier = OllamaLivePhraseSemanticVerifier()
        let verifySemantics = env["PUBLIC_ASR_VERIFY_SEMANTICS"] == "1"
        if verifySemantics { await verifier.prepare() }
        let decoderLayers = await manager.decoderLayerCount
        let rows = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: manifestPath))) as! [[String: Any]]
        var result: [[String: Any]] = []
        for row in rows {
            let data = try Data(contentsOf: URL(fileURLWithPath: row["path"] as! String))
            if let checksum = row["sha256"] as? String {
                XCTAssertEqual(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(), checksum)
            }
            let samples = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            var state = TdtDecoderState.make(decoderLayers: decoderLayers)
            let recognition: ASRResult
            if let wavPath = row["wavPath"] as? String {
                recognition = try await manager.transcribe(URL(fileURLWithPath: wavPath), decoderState: &state,
                                                           language: (row["language"] as? String).flatMap(Language.init(rawValue:)))
            } else {
                recognition = try await manager.transcribe(samples, decoderState: &state)
            }
            let text = recognition.text
            XCTAssertTrue(recognition.confidence.isFinite)
            let timings = recognition.tokenTimings ?? []
            XCTAssertTrue(timings.allSatisfy {
                $0.confidence.isFinite && $0.startTime.isFinite && $0.endTime.isFinite && $0.endTime >= $0.startTime
            })
            var receipt: [String: Any] = ["index":row["index"]!, "language":row["language"]!,
                                         "complete":row["complete"]!, "text":text,
                                         "asrConfidence": recognition.confidence,
                                         "tokenTimings": timings.map {
                                             ["token": $0.token, "start": $0.startTime,
                                              "end": $0.endTime, "confidence": $0.confidence] as [String: Any]
                                         }]
            if verifySemantics { receipt["verdict"] = await verifier.verify(text: text).rawValue }
            result.append(receipt)
        }
        try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
            .write(to: URL(fileURLWithPath: outputPath))
    }
}
