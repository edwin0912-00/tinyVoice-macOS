import Foundation
import FluidAudio
import NaturalLanguage
import WhisperKit

struct ElevenLabsStreamPlan {
    static let bytesPerSecond = 16_000 * MemoryLayout<Int16>.size
    static let commitIntervalSeconds = 30
    static let chunkSize = bytesPerSecond / 2
    static let sendIntervalNanoseconds: UInt64 = 500_000_000

    let pcmByteCount: Int

    var audioDuration: TimeInterval {
        Double(pcmByteCount) / Double(Self.bytesPerSecond)
    }

    var commitAfterByteOffsets: [Int] {
        guard pcmByteCount > 0 else { return [] }
        let preferredSegmentBytes = Self.bytesPerSecond * Self.commitIntervalSeconds
        let segmentCount = pcmByteCount <= Self.bytesPerSecond * 35
            ? 1
            : max(2, Int(ceil(Double(pcmByteCount) / Double(preferredSegmentBytes))))
        return (1...segmentCount).map { segment in
            Int(
                (Double(pcmByteCount) * Double(segment) / Double(segmentCount))
                    .rounded()
            )
        }
    }

    func commitAfterByteOffsets(in pcm: Data) -> [Int] {
        let balancedOffsets = commitAfterByteOffsets
        guard balancedOffsets.count > 1 else { return balancedOffsets }

        let minimumSegmentBytes = Self.bytesPerSecond * 18
        let searchRadiusBytes = Self.bytesPerSecond * 5
        var alignedOffsets: [Int] = []
        var previousOffset = 0

        for (index, idealOffset) in balancedOffsets.dropLast().enumerated() {
            let remainingSegments = balancedOffsets.count - index - 1
            let minimumOffset = previousOffset + minimumSegmentBytes
            let maximumOffset = min(
                previousOffset + Self.bytesPerSecond * Self.commitIntervalSeconds,
                pcm.count - remainingSegments * minimumSegmentBytes
            )
            let searchStart = max(minimumOffset, idealOffset - searchRadiusBytes)
            let searchEnd = min(maximumOffset, idealOffset + searchRadiusBytes)
            let aligned = Self.quietestChunkBoundary(
                in: pcm,
                from: searchStart,
                through: searchEnd
            ) ?? idealOffset
            alignedOffsets.append(aligned)
            previousOffset = aligned
        }

        alignedOffsets.append(pcm.count)
        return alignedOffsets
    }

    private static func quietestChunkBoundary(
        in pcm: Data,
        from lowerBound: Int,
        through upperBound: Int
    ) -> Int? {
        let firstBoundary = max(
            chunkSize,
            ((lowerBound + chunkSize - 1) / chunkSize) * chunkSize
        )
        let lastBoundary = min(pcm.count, (upperBound / chunkSize) * chunkSize)
        guard firstBoundary <= lastBoundary else { return nil }

        return pcm.withUnsafeBytes { bytes in
            var quietestOffset: Int?
            var quietestEnergy = UInt64.max
            for boundary in stride(from: firstBoundary, through: lastBoundary, by: chunkSize) {
                var energy: UInt64 = 0
                for byteOffset in stride(from: boundary - chunkSize, to: boundary, by: 2) {
                    let sample = Int16(littleEndian: bytes.loadUnaligned(
                        fromByteOffset: byteOffset,
                        as: Int16.self
                    ))
                    energy += UInt64(abs(Int(sample)))
                }
                if energy < quietestEnergy {
                    quietestEnergy = energy
                    quietestOffset = boundary
                }
            }
            return quietestOffset
        }
    }

    var expectedCommitCount: Int { commitAfterByteOffsets.count }

    var timeout: TimeInterval {
        max(30, audioDuration + 20)
    }
}

private enum ElevenLabsOperation {
    case senderFinished
    case transcript(String)
    case timedOut
}

enum TranscriptionModel: String, CaseIterable {
    case parakeetTDTv3 = "parakeet_tdt_v3"
    case whisperTiny = "whisper_tiny"
    case whisperBase = "whisper_base"
    case whisperTurbo = "whisper_turbo"
    case whisperMedium = "whisper_medium"
    case whisperLargeV3 = "whisper_large_v3"
    case whisperLargeV3Optimized = "whisper_large_v3_optimized"
    case distilLargeV3 = "distil_large_v3"
    case distilLargeV3Turbo = "distil_large_v3_turbo"
    case elevenLabsScribeRealtime = "elevenlabs_scribe_v2_realtime"

    /// What each choice means for the person picking it, not the model
    /// catalogue's own name for itself - a menu of ten raw identifiers like
    /// `whisper_large_v3_optimized` tells a dictation app's owner nothing
    /// about which one to pick. The technical name stays in parentheses
    /// because it is still the thing that identifies the choice (and lets
    /// anyone matching this menu against release notes or a bug report find
    /// the right line), it just no longer stands in for the whole sentence.
    /// Grounded in `PROJECT.md`'s own one-line description of each model,
    /// not invented here.
    var label: String {
        switch self {
        case .parakeetTDTv3: return "Fast, on this Mac (Parakeet)"
        case .whisperTiny: return "Smallest and fastest, least accurate (Whisper Tiny)"
        case .whisperBase: return "Fast, a lighter fallback (Whisper Base)"
        case .whisperTurbo: return "Fast and accurate (Whisper Turbo)"
        case .whisperMedium: return "A steady fallback (Whisper Medium)"
        case .whisperLargeV3: return "Highest accuracy, slower (Whisper Large v3)"
        case .whisperLargeV3Optimized: return "Highest accuracy, a newer version (Whisper Large v3, optimized)"
        case .distilLargeV3: return "Almost as accurate as Large, much faster (Distil Whisper Large v3)"
        case .distilLargeV3Turbo: return "Almost as accurate as Large, the fastest of these (Distil Whisper Turbo)"
        case .elevenLabsScribeRealtime: return "Online and real time, opt-in (ElevenLabs Scribe)"
        }
    }

    var whisperKitModel: String {
        switch self {
        case .parakeetTDTv3: return ""
        case .whisperTiny: return "openai_whisper-tiny"
        case .whisperBase: return "openai_whisper-base"
        case .whisperTurbo: return "openai_whisper-large-v3_turbo"
        case .whisperMedium: return "openai_whisper-medium"
        case .whisperLargeV3: return "openai_whisper-large-v3"
        case .whisperLargeV3Optimized: return "openai_whisper-large-v3-v20240930"
        case .distilLargeV3: return "distil-whisper_distil-large-v3"
        case .distilLargeV3Turbo: return "distil-whisper_distil-large-v3_turbo"
        case .elevenLabsScribeRealtime: return ""
        }
    }

    var isRemoteAPI: Bool {
        switch self {
        case .elevenLabsScribeRealtime: return true
        default: return false
        }
    }

    var usesWhisperKit: Bool {
        self != .parakeetTDTv3 && !isRemoteAPI
    }
}

final class WhisperEngine {

    private var whisper: WhisperKit?
    private var loadedWhisperModel: TranscriptionModel?
    private var parakeet: AsrManager?
    private var liveParakeet: AsrManager?
    private var loadedParakeetModels: AsrModels?
    private let liveManagerLock = NSLock()
    private let preloadedParakeetModels: AsrModels?
    private var initTask: Task<Void, Never>?
    /// 2 November: the Whisper Medium fallback, loading in the background
    /// after launch so a fallback never pays the cold start again.
    private var fallbackWarmUpTask: Task<Void, Never>?
    /// Test seams: a model choice that does not touch the owner's defaults,
    /// and a loader that does not touch the real weights.
    var selectedModelOverrideForTesting: TranscriptionModel?
    var whisperLoaderForTesting: ((TranscriptionModel) async throws -> Void)?
    var isFallbackWarmForTesting: Bool { loadedWhisperModel == .whisperMedium }

    init(preloadedParakeetModels: AsrModels? = nil) {
        self.preloadedParakeetModels = preloadedParakeetModels
        self.loadedParakeetModels = preloadedParakeetModels
    }

    var hasLivePhraseManager: Bool { liveManagerLock.withLock { liveParakeet != nil } }

    private func liveManagerIfModelsLoaded() -> AsrManager? {
        liveManagerLock.withLock {
            if let liveParakeet { return liveParakeet }
            guard let models = loadedParakeetModels else { return nil }
            let manager = AsrManager(config: ASRConfig(parallelChunkConcurrency: 1,
                streamingEnabled: true, streamingThreshold: 480_000, melChunkContext: false), models: models)
            liveParakeet = manager
            return manager
        }
    }

    /// Timing of the last Parakeet run. Auto-detection can trigger a second full
    /// pass with the Ukrainian filter, which doubles the wait — these let the log
    /// show that instead of leaving it to guesswork.
    /// The scripts of the last few auto-detected takes, newest last. A
    /// one-word take carries no evidence of its own language - measured
    /// 3 September: "майже", spoken alone, came back as "Major." with
    /// `detected=en` three times in a row, while the sentences around it
    /// were Ukrainian. The takes before it are the evidence the take
    /// itself lacks.
    private(set) var recentScripts: [Bool] = []   // true = Cyrillic
    static let recentScriptsRemembered = 10
    /// Up to this many words, a Latin result on auto is re-run as Ukrainian
    /// when the recent takes were Cyrillic (or there are none yet).
    static let shortTakeWordLimit = 3

    private(set) var lastFirstPassDuration: TimeInterval?
    private(set) var lastSecondPassDuration: TimeInterval?

    /// Which engine produced the last transcript, as opposed to which one the
    /// menu has selected.
    private(set) var activeEngine: String = "-"
    private static let ukrainianWhisperMisclassifications: Set<String> = [
        "uk", "ru", "pl", "cs", "sk", "bg", "sr", "hr", "sl", "mk", "be", "nn", "no",
        "kk", "ky", "tt", "tr"
    ]
    private static let slavicLatinMisclassifications: Set<String> = [
        "pl", "cs", "sk", "sl", "hr", "bs", "nn", "no",
        "kk", "ky", "tt"
    ]

    enum Status { case idle, downloading, ready, failed(String) }
    private(set) var status: Status = .idle
    var onStatusChange: ((Status) -> Void)?

    var isReady: Bool { if case .ready = status { return true }; return false }

    var selectedModel: TranscriptionModel {
        get {
            if let selectedModelOverrideForTesting { return selectedModelOverrideForTesting }
            let raw = UserDefaults.standard.string(forKey: "transcription.model")
                ?? TranscriptionModel.parakeetTDTv3.rawValue
            return TranscriptionModel(rawValue: raw) ?? .parakeetTDTv3
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: "transcription.model")
            initTask?.cancel()
            initTask = nil
            setStatus(.idle)
        }
    }

    // Stored language: default Auto. Explicit language selection pins transcription to that language.
    var language: String? {
        get {
            guard let stored = UserDefaults.standard.string(forKey: "whisper.language"), !stored.isEmpty else {
                return nil
            }
            return stored == "auto" ? nil : stored
        }
        set {
            if let v = newValue { UserDefaults.standard.set(v, forKey: "whisper.language") }
            else { UserDefaults.standard.set("auto", forKey: "whisper.language") }
        }
    }

    func initialize() async {
        let model = selectedModel

        if model.isRemoteAPI {
            if elevenLabsAPIKey != nil {
                setStatus(.ready)
            } else {
                setStatus(.downloading)
                do {
                    _ = try await loadParakeet()
                    setStatus(.ready)
                } catch {
                    setStatus(.failed("API key missing; local fallback failed: \(error.localizedDescription)"))
                }
            }
            return
        }

        if model == .parakeetTDTv3, parakeet != nil {
            setStatus(.ready)
            return
        }

        if model.usesWhisperKit, loadedWhisperModel == model, whisper != nil {
            setStatus(.ready)
            return
        }

        if case .failed = status { initTask = nil }
        guard initTask == nil else { await initTask?.value; return }

        initTask = Task {
            setStatus(.downloading)
            do {
                if model == .parakeetTDTv3 {
                    _ = try await loadParakeet()
                } else {
                    _ = try await loadWhisper(model)
                }
                guard selectedModel == model else { return }
                setStatus(.ready)
                print("WhisperEngine ready, model=\(model.rawValue), language=\(language ?? "auto")")
            } catch {
                initTask = nil
                setStatus(.failed(error.localizedDescription))
                print("WhisperEngine error: \(error)")
            }
        }
        await initTask?.value
    }

    func transcribe(audioURL: URL) async throws -> String {
        let model = selectedModel
        switch model {
        case .elevenLabsScribeRealtime:
            do {
                return try await transcribeElevenLabsRealtime(audioURL: audioURL)
            } catch {
                print("ElevenLabs failed, falling back locally: \(error)")
                return try await transcribeWithLocalFallback(
                    audioURL: audioURL,
                    skipParakeet: false,
                    originalError: error
                )
            }
        case .parakeetTDTv3:
            do {
                return try await transcribeParakeet(audioURL: audioURL)
            } catch {
                // Nothing was said: no other engine can do better, and asking one
                // to try invites a hallucination that gets pasted for real.
                if Self.isNothingToTranscribeError(error) { throw error }
                // Never silent: a fallback to Whisper Medium costs the user
                // several seconds per dictation and must be visible in the log.
                DebugLogger.shared.log(
                    "Parakeet unavailable, falling back to Whisper Medium: \(error.localizedDescription)",
                    source: "WhisperEngine"
                )
                return try await transcribeWithLocalFallback(
                    audioURL: audioURL,
                    skipParakeet: true,
                    originalError: error
                )
            }
        default:
            return try await transcribeWhisper(audioURL: audioURL, model: model)
        }
    }

    /// Primes loaded local graphs without changing transcription history or model selection.
    /// Loads Whisper Medium once, in the background, while Parakeet is the
    /// selected engine. Measured 2 November: Parakeet answered "no speech"
    /// on a real 6.4 s take and the cold fallback cost 25.1 s; with the
    /// model already loaded the fallback costs the transcription alone.
    func warmUpFallback() async {
        guard selectedModel == .parakeetTDTv3, loadedWhisperModel != .whisperMedium else { return }
        if let fallbackWarmUpTask {
            await fallbackWarmUpTask.value
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            let started = Date()
            do {
                if let loader = self.whisperLoaderForTesting {
                    try await loader(.whisperMedium)
                    self.loadedWhisperModel = .whisperMedium
                } else {
                    _ = try await self.loadWhisper(.whisperMedium)
                }
                DebugLogger.shared.log(
                    "fallback warm-up: Whisper Medium loaded in \(Int(Date().timeIntervalSince(started) * 1000)) ms",
                    source: "WhisperEngine"
                )
            } catch {
                DebugLogger.shared.log("fallback warm-up failed: \(error.localizedDescription)", source: "WhisperEngine")
            }
        }
        fallbackWarmUpTask = task
        await task.value
        fallbackWarmUpTask = nil
    }

    func prepareForLiveMeeting() async {
        // Prime only an already loaded local model; do not download or learn from synthetic audio.
        guard !Task.isCancelled, let manager = liveManagerIfModelsLoaded() else { return }
        do {
            let layers = await manager.decoderLayerCount
            try Task.checkCancellation()
            var state = TdtDecoderState.make(decoderLayers: layers)
            _ = try await manager.transcribe([Float](repeating: 0, count: 16_000), decoderState: &state)
        } catch {
            // Opportunistic warm-up never blocks or replaces real recognition.
        }
    }

    /// Meetings remain local even when the regular dictation model is set to Scribe.
    func transcribeMeeting(audioURL: URL) async throws -> String {
        try await transcribeParakeet(audioURL: audioURL)
    }

    /// The live lane's call: `language` is the meeting's lock and, when set,
    /// replaces the dictation setting and the auto-detect retries entirely.
    /// A pinned second of audio is recognised as that language and nothing
    /// else - the whole point of the lock.
    func transcribeMeeting(audioURL: URL, language: String?) async throws -> String {
        try await transcribeParakeet(audioURL: audioURL, languageOverride: language)
    }

    func transcribeMeetingPhrase(audioURL: URL, language: String?) async throws -> String {
        try await transcribeParakeet(audioURL: audioURL, languageOverride: language, useLiveManager: true)
    }

    private func transcribeWithLocalFallback(
        audioURL: URL,
        skipParakeet: Bool,
        originalError: Error
    ) async throws -> String {
        if !skipParakeet {
            do {
                return try await transcribeParakeet(audioURL: audioURL)
            } catch {
                if Self.isNothingToTranscribeError(error) { throw error }
                DebugLogger.shared.log(
                    "Parakeet fallback failed: \(error.localizedDescription)",
                    source: "WhisperEngine"
                )
            }
        }

        do {
            return try await transcribeWhisper(audioURL: audioURL, model: .whisperMedium)
        } catch {
            throw NSError(
                domain: "WhisperEngine",
                code: 40,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Transcription failed; the recording was saved for Retry. "
                        + "Primary: \(originalError.localizedDescription). "
                        + "Local fallback: \(error.localizedDescription)"
                ]
            )
        }
    }

    private func loadParakeet() async throws -> AsrManager {
        if let parakeet { return parakeet }

        let config = ASRConfig(
            parallelChunkConcurrency: 4,
            streamingEnabled: true,
            streamingThreshold: 480_000,
            melChunkContext: false
        )
        let models: AsrModels
        if let preloadedParakeetModels { models = preloadedParakeetModels }
        else { models = try await AsrModels.downloadAndLoad(version: .v3) }
        let manager = AsrManager(config: config)
        try await manager.loadModels(models)
        // Retain references only. The experimental manager is created only on its selected route.
        liveManagerLock.withLock { loadedParakeetModels = models }
        parakeet = manager
        return manager
    }

    private func loadWhisper(_ model: TranscriptionModel) async throws -> WhisperKit {
        guard model.usesWhisperKit else {
            throw NSError(
                domain: "WhisperEngine",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "The selected model is not a WhisperKit model"]
            )
        }
        if loadedWhisperModel == model, let whisper { return whisper }

        let kit = try await WhisperKit(model: model.whisperKitModel, verbose: true)
        whisper = kit
        loadedWhisperModel = model
        return kit
    }

    private func transcribeParakeet(audioURL: URL, languageOverride: String? = nil,
                                    useLiveManager: Bool = false) async throws -> String {
        if selectedModel == .parakeetTDTv3, parakeet == nil, let initTask {
            await initTask.value
        }
        // Refuse before the engine does, so the refusal is not mistaken for the
        // engine being unavailable and answered with a fallback.
        lastTakeSeconds = Self.audioDurationSeconds(url: audioURL)
        if let seconds = lastTakeSeconds,
           seconds < Self.minimumDecodableSeconds
        {
            throw Self.tooShortRecordingError()
        }
        // Skip expensive inference if the recording is effectively silent.
        if Self.isAudioSilent(url: audioURL) {
            throw Self.silentRecordingError()
        }
        let loadedManager = try await loadParakeet()
        let manager = useLiveManager ? (liveManagerIfModelsLoaded() ?? loadedManager) : loadedManager
        activeEngine = "parakeet_tdt_v3"
        let explicitLanguageCode = languageOverride ?? language
        let explicitLanguage = explicitLanguageCode.flatMap(Language.init(rawValue:))
        let firstPassStart = Date()
        var rawText = try await runParakeet(
            manager: manager,
            audioURL: audioURL,
            language: explicitLanguage
        )
        lastFirstPassDuration = Date().timeIntervalSince(firstPassStart)
        lastSecondPassDuration = nil
        var detectedLanguage = explicitLanguageCode

        if explicitLanguageCode == nil {
            detectedLanguage = NLLanguageRecognizer.dominantLanguage(for: rawText)?.rawValue
            let primaryText = Self.cleanText([rawText])
            let shortLatinTake = Self.isShortLatinTake(primaryText)
                && Self.recentTakesFavourCyrillic(recentScripts)
            if primaryText.isEmpty
                || Self.shouldRetryParakeetAsUkrainian(detectedLanguage: detectedLanguage)
                || Self.isSuspiciousAutoTranscript(rawText)
                || shortLatinTake
            {
                let secondPassStart = Date()
                let ukrainianAttempt = try? await runParakeet(
                    manager: manager,
                    audioURL: audioURL,
                    language: .ukrainian
                )
                lastSecondPassDuration = Date().timeIntervalSince(secondPassStart)
                if let ukrainianText = ukrainianAttempt,
                   !Self.cleanText([ukrainianText]).isEmpty,
                   primaryText.isEmpty
                    || Self.isSuspiciousAutoTranscript(rawText)
                    || shortLatinTake
                    || Self.cyrillicLetterCount(in: ukrainianText) > Self.cyrillicLetterCount(in: rawText)
                {
                    rawText = ukrainianText
                    detectedLanguage = "uk"
                }
            }
        }

        let text = Self.cleanText([rawText])
        if explicitLanguageCode == nil, !text.isEmpty {
            recentScripts.append(Self.cyrillicLetterCount(in: text) > 0)
            if recentScripts.count > Self.recentScriptsRemembered { recentScripts.removeFirst() }
        }
        if explicitLanguageCode == nil, Self.isSuspiciousAutoTranscript(text) {
            throw NSError(
                domain: "WhisperEngine",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: "Automatic transcription returned invalid language tokens"]
            )
        }
        let requestedLanguage = explicitLanguageCode ?? "auto"
        writeDebugLog(
            texts: [rawText],
            requestedLanguage: requestedLanguage,
            languages: detectedLanguage.map { [$0] } ?? []
        )
        guard !text.isEmpty else {
            throw NSError(
                domain: "WhisperEngine",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Parakeet returned no speech"]
            )
        }
        return text
    }

    /// A single fast pass for the live preview: Parakeet only, no second pass,
    /// no fallback to Whisper. If it cannot answer quickly it answers nothing,
    /// because a preview that stalls is worse than a preview that skips a tick.
    func transcribePreview(audioURL: URL) async throws -> String {
        let manager: AsrManager
        if let existing = parakeet {
            manager = existing
        } else if let loaded = try? await loadParakeet() {
            manager = loaded
        } else {
            return ""
        }
        if let seconds = Self.audioDurationSeconds(url: audioURL),
           seconds < Self.minimumDecodableSeconds {
            return ""
        }
        let explicitLanguage = language.flatMap(Language.init(rawValue:))
        return try await runParakeet(manager: manager, audioURL: audioURL, language: explicitLanguage)
    }

    private func runParakeet(
        manager: AsrManager,
        audioURL: URL,
        language: Language?
    ) async throws -> String {
        let decoderLayers = await manager.decoderLayerCount
        var decoderState = TdtDecoderState.make(decoderLayers: decoderLayers)
        let result = try await manager.transcribe(
            audioURL,
            decoderState: &decoderState,
            language: language
        )
        return result.text
    }

    private static let elevenLabsSecretKey = "elevenlabs.apiKey"
    private static let elevenLabsSecretStore: SecretStoring = KeychainSecretStore()

    private var elevenLabsAPIKey: String? {
        // Safe on every call: a no-op once the key has moved, or when there
        // was never a UserDefaults copy to move.
        SecretMigration.migrate(
            key: Self.elevenLabsSecretKey,
            store: Self.elevenLabsSecretStore,
            defaults: .standard
        )
        if let stored = Self.elevenLabsSecretStore.read(Self.elevenLabsSecretKey, fallingBackTo: .standard) {
            return stored
        }

        let env = ProcessInfo.processInfo.environment["ELEVENLABS_API_KEY"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let env, !env.isEmpty { return env }
        return nil
    }

    func transcribeElevenLabsRealtime(audioURL: URL) async throws -> String {
        var lastError: Error?
        for attempt in 0..<2 {
            do {
                return try await transcribeElevenLabsAttempt(audioURL: audioURL)
            } catch {
                lastError = error
                guard attempt == 0, Self.shouldRetryElevenLabs(error) else { throw error }
                print("ElevenLabs connection interrupted; retrying once: \(error.localizedDescription)")
                try await Task.sleep(nanoseconds: 500_000_000)
            }
        }
        throw lastError ?? NSError(
            domain: "WhisperEngine",
            code: 27,
            userInfo: [NSLocalizedDescriptionKey: "ElevenLabs transcription failed"]
        )
    }

    private func transcribeElevenLabsAttempt(audioURL: URL) async throws -> String {
        guard let apiKey = elevenLabsAPIKey else {
            throw NSError(domain: "WhisperEngine", code: 20,
                          userInfo: [NSLocalizedDescriptionKey: "ElevenLabs API key missing"])
        }

        let pcm = try Self.extractPCM16MonoData(fromWav: audioURL)
        var components = URLComponents(string: "wss://api.elevenlabs.io/v1/speech-to-text/realtime")!
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "model_id", value: "scribe_v2_realtime"),
            URLQueryItem(name: "include_timestamps", value: "true"),
            URLQueryItem(name: "include_language_detection", value: "true"),
            URLQueryItem(name: "audio_format", value: "pcm_16000"),
            URLQueryItem(name: "commit_strategy", value: "manual"),
            URLQueryItem(name: "no_verbatim", value: "false"),
        ]
        if let language {
            queryItems.append(URLQueryItem(name: "language_code", value: language))
        }
        components.queryItems = queryItems

        var request = URLRequest(url: components.url!)
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")

        let session = URLSession(configuration: .ephemeral)
        let task = session.webSocketTask(with: request)
        task.resume()
        defer {
            task.cancel(with: .goingAway, reason: nil)
            session.invalidateAndCancel()
        }

        let text: String
        do {
            text = try await receiveElevenLabsTranscript(task: task, pcm: pcm)
        } catch {
            let reason = task.closeReason.map { String(decoding: $0, as: UTF8.self) } ?? "none"
            print("ElevenLabs socket closed code=\(task.closeCode.rawValue) reason=\(reason)")
            if reason != "none", !reason.isEmpty {
                throw NSError(
                    domain: "WhisperEngine",
                    code: 28,
                    userInfo: [
                        NSLocalizedDescriptionKey: "ElevenLabs: \(reason)",
                        NSUnderlyingErrorKey: error,
                    ]
                )
            }
            throw error
        }
        writeDebugLog(texts: [text], requestedLanguage: language ?? "auto", languages: [])
        return Self.cleanText([text])
    }

    private func receiveElevenLabsTranscript(task: URLSessionWebSocketTask, pcm: Data) async throws -> String {
        let plan = ElevenLabsStreamPlan(pcmByteCount: pcm.count)
        let commitOffsets = plan.commitAfterByteOffsets(in: pcm)
        guard !commitOffsets.isEmpty else {
            throw NSError(domain: "WhisperEngine", code: 25,
                          userInfo: [NSLocalizedDescriptionKey: "Recorded audio is empty"])
        }

        try await waitForElevenLabsSession(task: task)
        let (commitAcknowledgements, acknowledgementContinuation) = AsyncStream<Void>.makeStream(
            bufferingPolicy: .bufferingOldest(commitOffsets.count)
        )

        return try await withThrowingTaskGroup(of: ElevenLabsOperation.self) { group in
            group.addTask {
                try await self.sendElevenLabsAudio(
                    task: task,
                    pcm: pcm,
                    commitOffsets: commitOffsets,
                    commitAcknowledgements: commitAcknowledgements
                )
                return .senderFinished
            }
            group.addTask {
                defer { acknowledgementContinuation.finish() }
                let text = try await self.collectElevenLabsTranscripts(
                    task: task,
                    expectedCommitCount: commitOffsets.count,
                    onCommit: { acknowledgementContinuation.yield(()) }
                )
                return .transcript(text)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(plan.timeout * 1_000_000_000))
                return .timedOut
            }

            while let operation = try await group.next() {
                switch operation {
                case .senderFinished:
                    continue
                case .transcript(let text):
                    group.cancelAll()
                    return text
                case .timedOut:
                    task.cancel(with: .goingAway, reason: nil)
                    group.cancelAll()
                    throw NSError(
                        domain: "WhisperEngine",
                        code: 22,
                        userInfo: [NSLocalizedDescriptionKey: "ElevenLabs transcription timed out"]
                    )
                }
            }

            throw NSError(domain: "WhisperEngine", code: 22,
                          userInfo: [NSLocalizedDescriptionKey: "ElevenLabs transcription ended early"])
        }
    }

    private func waitForElevenLabsSession(task: URLSessionWebSocketTask) async throws {
        while true {
            let object = try await receiveElevenLabsObject(task: task)
            guard let type = object["message_type"] as? String else { continue }
            if let error = elevenLabsErrorMessage(from: object, type: type) {
                throw NSError(domain: "WhisperEngine", code: 21,
                              userInfo: [NSLocalizedDescriptionKey: error])
            }
            if type == "session_started" {
                return
            }
        }
    }

    private func collectElevenLabsTranscripts(
        task: URLSessionWebSocketTask,
        expectedCommitCount: Int,
        onCommit: @escaping @Sendable () -> Void
    ) async throws -> String {
        var receivedCommitCount = 0
        var committedSegments: [String] = []
        var pendingCommittedText = ""

        while receivedCommitCount < expectedCommitCount {
            let object = try await receiveElevenLabsObject(task: task)
            guard let type = object["message_type"] as? String else { continue }

            if let error = elevenLabsErrorMessage(from: object, type: type) {
                throw NSError(domain: "WhisperEngine", code: 21,
                              userInfo: [NSLocalizedDescriptionKey: error])
            }

            let eventText = (object["text"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if type == "committed_transcript" {
                pendingCommittedText = eventText
            } else if type == "committed_transcript_with_timestamps" {
                receivedCommitCount += 1
                let segment = Self.preferredCommittedText(
                    plain: pendingCommittedText,
                    timestamped: eventText
                )
                if !segment.isEmpty {
                    committedSegments.append(segment)
                }
                pendingCommittedText = ""
                onCommit()
            }
        }

        let text = Self.assembleCommittedSegments(committedSegments)
        guard !text.isEmpty else {
            throw NSError(domain: "WhisperEngine", code: 26,
                          userInfo: [NSLocalizedDescriptionKey: "ElevenLabs returned no speech"])
        }
        return text
    }

    private func receiveElevenLabsObject(task: URLSessionWebSocketTask) async throws -> [String: Any] {
        while true {
            let message = try await task.receive()
            let data: Data
            switch message {
            case .data(let payload):
                data = payload
            case .string(let payload):
                data = Data(payload.utf8)
            @unknown default:
                continue
            }
            if let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return object
            }
        }
    }

    private func sendElevenLabsAudio(
        task: URLSessionWebSocketTask,
        pcm: Data,
        commitOffsets: [Int],
        commitAcknowledgements: AsyncStream<Void>
    ) async throws {
        var acknowledgementIterator = commitAcknowledgements.makeAsyncIterator()
        var nextCommitIndex = 0
        var offset = 0
        while offset < pcm.count {
            try Task.checkCancellation()
            let end = min(offset + ElevenLabsStreamPlan.chunkSize, pcm.count)
            let chunk = pcm.subdata(in: offset..<end)
            let shouldCommit = nextCommitIndex < commitOffsets.count
                && end >= commitOffsets[nextCommitIndex]
            try await sendElevenLabsChunk(task: task, chunk: chunk)
            if shouldCommit {
                try await flushElevenLabsSegment(task: task)
                try await sendElevenLabsCommit(task: task)
                guard await acknowledgementIterator.next() != nil else {
                    throw NSError(
                        domain: "WhisperEngine",
                        code: 29,
                        userInfo: [NSLocalizedDescriptionKey: "ElevenLabs commit was not acknowledged"]
                    )
                }
                nextCommitIndex += 1
            }
            offset = end
            if offset < pcm.count {
                try await Task.sleep(nanoseconds: ElevenLabsStreamPlan.sendIntervalNanoseconds)
            }
        }
    }

    private func flushElevenLabsSegment(task: URLSessionWebSocketTask) async throws {
        let silence = Data(repeating: 0, count: ElevenLabsStreamPlan.chunkSize)
        for _ in 0..<6 {
            try await sendElevenLabsChunk(task: task, chunk: silence)
            try await Task.sleep(nanoseconds: ElevenLabsStreamPlan.sendIntervalNanoseconds)
        }
    }

    private func sendElevenLabsChunk(task: URLSessionWebSocketTask, chunk: Data) async throws {
        let payload = Self.elevenLabsChunkPayload(chunk: chunk, commit: false)
        try await sendElevenLabsPayload(task: task, payload: payload)
    }

    private func sendElevenLabsCommit(task: URLSessionWebSocketTask) async throws {
        let payload = Self.elevenLabsChunkPayload(chunk: Data(), commit: true)
        try await sendElevenLabsPayload(task: task, payload: payload)
    }

    private func sendElevenLabsPayload(
        task: URLSessionWebSocketTask,
        payload: [String: Any]
    ) async throws {
        let data = try JSONSerialization.data(withJSONObject: payload)
        let text = String(decoding: data, as: UTF8.self)
        try await task.send(.string(text))
    }

    static func elevenLabsChunkPayload(chunk: Data, commit: Bool) -> [String: Any] {
        var payload: [String: Any] = [
            "message_type": "input_audio_chunk",
            "audio_base_64": chunk.base64EncodedString(),
            "sample_rate": 16_000,
        ]
        if commit {
            payload["commit"] = true
        }
        return payload
    }

    private func elevenLabsErrorMessage(from object: [String: Any], type: String) -> String? {
        guard type.lowercased().contains("error") else { return nil }
        let detail = object["error"] as? String
            ?? object["message"] as? String
            ?? object["detail"] as? String
            ?? type
        return "ElevenLabs: \(detail)"
    }

    private static func shouldRetryElevenLabs(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain { return true }
        if nsError.domain == NSURLErrorDomain {
            return [
                NSURLErrorTimedOut,
                NSURLErrorCannotConnectToHost,
                NSURLErrorNetworkConnectionLost,
                NSURLErrorNotConnectedToInternet,
            ].contains(nsError.code)
        }
        let message = error.localizedDescription.lowercased()
        return message.contains("socket")
            || message.contains("connection")
            || message.contains("rate_limited")
            || message.contains("queue_overflow")
    }

    private func transcribeWhisper(audioURL: URL, model: TranscriptionModel) async throws -> String {
        if selectedModel == model, loadedWhisperModel != model, let initTask {
            await initTask.value
        }
        if model == .whisperMedium, let fallbackWarmUpTask {
            await fallbackWarmUpTask.value
        }
        let w = try await loadWhisper(model)

        var opts = DecodingOptions()
        opts.task = .transcribe
        opts.noSpeechThreshold = nil
        opts.compressionRatioThreshold = 2.0
        opts.usePrefillPrompt = true
        opts.chunkingStrategy = .vad

        let resolvedLanguage: String
        if let explicitLanguage = language {
            resolvedLanguage = explicitLanguage
            opts.language = explicitLanguage
            opts.detectLanguage = false
            print("WhisperEngine: explicit language=\(explicitLanguage)")
        } else {
            let detected = try await w.detectLanguage(audioPath: audioURL.path)
            resolvedLanguage = Self.resolveAutoLanguage(
                detected: detected.language,
                langProbs: detected.langProbs
            )
            opts.language = resolvedLanguage
            opts.detectLanguage = false
            let top = detected.langProbs.sorted { $0.value > $1.value }.prefix(5)
            print("WhisperEngine: auto detected=\(detected.language) resolved=\(resolvedLanguage) probs=\(Array(top))")
        }

        activeEngine = model.rawValue
        let results = try await w.transcribe(audioPath: audioURL.path, decodeOptions: opts)
        let text = Self.cleanText(results.map(\.text))
        writeDebugLog(texts: results.map(\.text), requestedLanguage: resolvedLanguage, languages: results.map(\.language))
        return text
    }

    static func resolveAutoLanguage(detected: String, langProbs: [String: Float]) -> String {
        let normalized = detected.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return "uk" }
        if ukrainianWhisperMisclassifications.contains(normalized) { return "uk" }

        // Keep real auto-detection for clear English, while protecting short
        // Ukrainian clips that Whisper weakly labels as English.
        if normalized == "en", let logProbability = langProbs[normalized], logProbability < -0.35 {
            return "uk"
        }
        return normalized
    }

    static func shouldRetryParakeetAsUkrainian(detectedLanguage: String?) -> Bool {
        guard let code = detectedLanguage?.lowercased() else { return false }
        return slavicLatinMisclassifications.contains(code)
    }

    /// A Latin-only result of at most `shortTakeWordLimit` words.
    static func isShortLatinTake(_ text: String) -> Bool {
        guard !text.isEmpty, cyrillicLetterCount(in: text) == 0 else { return false }
        let words = text.split(whereSeparator: { !$0.isLetter && $0 != "'" })
        return !words.isEmpty && words.count <= shortTakeWordLimit
    }

    /// No history counts as Cyrillic: a fresh session on this machine
    /// starts from what the owner dictates, and the first Latin take of a
    /// Cyrillic user costs one extra pass, not a wrong word.
    static func recentTakesFavourCyrillic(_ scripts: [Bool]) -> Bool {
        guard !scripts.isEmpty else { return true }
        let cyrillic = scripts.filter { $0 }.count
        return cyrillic * 2 >= scripts.count
    }

    static func isSuspiciousAutoTranscript(_ text: String) -> Bool {
        if text.localizedCaseInsensitiveContains("<unk>") { return true }
        return text.unicodeScalars.contains { scalar in
            (0x1100...0x11FF).contains(scalar.value)
                || (0x3130...0x318F).contains(scalar.value)
                || (0xAC00...0xD7AF).contains(scalar.value)
        }
    }

    private static func cyrillicLetterCount(in text: String) -> Int {
        text.unicodeScalars.reduce(into: 0) { count, scalar in
            if (0x0400...0x052F).contains(scalar.value) {
                count += 1
            }
        }
    }

    /// Returns true if the audio file is effectively silent (RMS below threshold).
    /// Used to skip expensive inference on recordings that contain only background noise.
    static let silentRecordingCode = 5
    static let tooShortRecordingCode = 6

    /// Parakeet's own floor: it refuses anything under 300 ms of 16 kHz audio.
    static let minimumDecodableSeconds: TimeInterval = 0.3

    static func silentRecordingError() -> NSError {
        NSError(
            domain: "WhisperEngine",
            code: silentRecordingCode,
            userInfo: [NSLocalizedDescriptionKey: "Recording is silent"]
        )
    }

    static func tooShortRecordingError() -> NSError {
        NSError(
            domain: "WhisperEngine",
            code: tooShortRecordingCode,
            userInfo: [NSLocalizedDescriptionKey: "Recording is too short to transcribe"]
        )
    }

    /// Duration of a 16-bit mono WAV, read from the data chunk header.
    static func audioDurationSeconds(url: URL, sampleRate: Int = 16_000) -> TimeInterval? {
        guard let data = try? Data(contentsOf: url),
              let marker = data.range(of: Data("data".utf8)) else { return nil }
        let payloadStart = marker.upperBound + 4
        guard data.count > payloadStart else { return nil }
        let byteCount = data.count - payloadStart
        return Double(byteCount) / Double(sampleRate * MemoryLayout<Int16>.size)
    }

    /// Silence is a property of the take, not a failure of an engine. Handing the
    /// same silent audio to another recogniser only invites a hallucination:
    /// Whisper answered one such take with "MBC 뉴스 김수근입니다" and the app
    /// pasted that Korean news sign-off into the user's document.
    static func isSilentRecordingError(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == "WhisperEngine" && nsError.code == silentRecordingCode
    }

    /// Silence and a fragment too short to decode are the same situation: there
    /// is nothing to transcribe, and no second engine should be asked to try.
    static func isNothingToTranscribeError(_ error: Error) -> Bool {
        let nsError = error as NSError
        guard nsError.domain == "WhisperEngine" else { return false }
        return nsError.code == silentRecordingCode || nsError.code == tooShortRecordingCode
    }

    /// True when the take contains no speech anywhere.
    ///
    /// Measured on the loudest 100 ms frame, not on the average of the whole
    /// file. Averaging punishes exactly the takes that matter most: a 26-second
    /// dictation with normal pauses averaged -44 dB — under the old -42 dB
    /// threshold — while its loudest frame was -34 dB, plainly speech. Those
    /// takes silently skipped Parakeet and fell back to Whisper Medium, which is
    /// several times slower.
    static func isAudioSilent(
        url: URL,
        peakThresholdDB: Float = -45,
        frameMilliseconds: Int = 100,
        sampleRate: Int = 16_000
    ) -> Bool {
        guard let data = try? Data(contentsOf: url) else { return true }
        guard let marker = data.range(of: Data("data".utf8)) else { return true }
        let payloadStart = marker.upperBound + 4
        guard data.count > payloadStart + 64 else { return true }

        let frameSamples = max(1, sampleRate * frameMilliseconds / 1000)
        var loudestFrameDB = -Double.infinity

        data.withUnsafeBytes { bytes in
            var sumSquares: Double = 0
            var samplesInFrame = 0
            for offset in stride(from: payloadStart, to: data.count - 1, by: 2) {
                let sample = Int16(littleEndian: bytes.loadUnaligned(
                    fromByteOffset: offset, as: Int16.self
                ))
                sumSquares += Double(sample) * Double(sample)
                samplesInFrame += 1
                if samplesInFrame == frameSamples {
                    let rms = sqrt(sumSquares / Double(samplesInFrame))
                    loudestFrameDB = Swift.max(loudestFrameDB, 20 * log10(Swift.max(rms, 1) / 32768.0))
                    sumSquares = 0
                    samplesInFrame = 0
                }
            }
            // Trailing partial frame — matters for very short takes.
            if samplesInFrame > 0 {
                let rms = sqrt(sumSquares / Double(samplesInFrame))
                loudestFrameDB = Swift.max(loudestFrameDB, 20 * log10(Swift.max(rms, 1) / 32768.0))
            }
        }

        guard loudestFrameDB > -.infinity else { return true }
        return loudestFrameDB < Double(peakThresholdDB)
    }

    func setStatus(_ s: Status) {
        status = s
        DispatchQueue.main.async { self.onStatusChange?(s) }
    }

    static func assembleCommittedSegments(_ segments: [String]) -> String {
        cleanText(segments)
    }

    static func preferredCommittedText(plain: String, timestamped: String) -> String {
        let plain = plain.trimmingCharacters(in: .whitespacesAndNewlines)
        if !plain.isEmpty { return plain }
        return timestamped.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A segment that is nothing but a bracketed annotation — `[музика]`,
    /// `(applause)`, `*sighs*` — is the recogniser describing the audio, not
    /// transcribing speech. Matching a list of known markers by name kept losing
    /// this race: `[музика]` was not on the list and got pasted as dictation.
    static func isNoiseAnnotation(_ segment: String) -> Bool {
        let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        // Music notes alone, however many: checked before the length guard so a
        // lone "♪" is caught too.
        if trimmed.allSatisfy({ $0 == "♪" || $0.isWhitespace }) { return true }
        guard trimmed.count >= 2 else { return false }
        let pairs: [(Character, Character)] = [("[", "]"), ("(", ")"), ("*", "*"), ("<", ">")]
        for (open, close) in pairs where trimmed.first == open && trimmed.last == close {
            // Only when the whole segment is the annotation: real speech that
            // merely contains a parenthesis must survive.
            let inner = trimmed.dropFirst().dropLast()
            if !inner.contains(where: { $0 == open || $0 == close }) { return true }
        }
        return false
    }

    static func cleanText(_ texts: [String]) -> String {
        let noiseMarkers = Set(["[blank_audio]", "[music]", "[noise]", "[silence]",
                                "субтитри виконали", "(тиша)", "(музика)", "(мовчання)"])
        var segments: [String] = []
        for text in texts {
            let seg = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !seg.isEmpty else { continue }
            guard !noiseMarkers.contains(seg.lowercased()) else { continue }
            guard !Self.isNoiseAnnotation(seg) else { continue }
            if let prev = segments.last, prev == seg { continue }
            segments.append(seg)
        }
        let trimmed = segments.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        let words = trimmed.split(whereSeparator: \.isWhitespace)
        if words.count >= 4, words.count.isMultiple(of: 2) {
            let half = words.count / 2
            if words[..<half].elementsEqual(words[half...]) {
                return words[..<half].joined(separator: " ")
            }
        }
        return trimmed
    }

    /// Seconds of audio in the take being logged, set by the Parakeet path.
    private var lastTakeSeconds: TimeInterval?

    private func writeDebugLog(texts: [String], requestedLanguage: String, languages: [String]) {
        let ms: (TimeInterval?) -> String = { value in
            guard let value else { return "-" }
            return "\(Int(value * 1000))ms"
        }
        let passes = "pass1=\(ms(lastFirstPassDuration)) pass2=\(ms(lastSecondPassDuration))"
        // `selected` is the menu choice; `engine` is what actually did the work.
        // They differ whenever a fallback fires, and conflating them hid a
        // multi-second regression for days.
        let take = lastTakeSeconds.map { String(format: "take=%.2fs", $0) } ?? "take=-"
        let logLine = "results=\(texts.count) engine=\(activeEngine) selected=\(selectedModel.rawValue)"
            + " lang=\(language ?? "auto") requested=\(requestedLanguage) detected=\(languages) \(take) \(passes)\n"
            + texts.enumerated().map { "  [\($0.offset)] \($0.element)" }.joined(separator: "\n")
            + "\n---"
        DebugLogger.shared.log(logLine, source: "WhisperEngine")
    }

    private static func extractPCM16MonoData(fromWav url: URL) throws -> Data {
        let data = try Data(contentsOf: url)
        guard let marker = data.range(of: Data("data".utf8)) else {
            throw NSError(domain: "WhisperEngine", code: 23,
                          userInfo: [NSLocalizedDescriptionKey: "Recorded WAV has no PCM data chunk"])
        }

        let lengthStart = marker.upperBound
        let payloadStart = lengthStart + 4
        guard data.count >= payloadStart else {
            throw NSError(domain: "WhisperEngine", code: 24,
                          userInfo: [NSLocalizedDescriptionKey: "Recorded WAV data chunk is invalid"])
        }

        let lengthBytes = data[lengthStart..<payloadStart]
        let payloadLength = lengthBytes.enumerated().reduce(0) { result, item in
            result | (Int(item.element) << (8 * item.offset))
        }
        let payloadEnd = min(payloadStart + payloadLength, data.count)
        guard payloadEnd > payloadStart else {
            throw NSError(domain: "WhisperEngine", code: 25,
                          userInfo: [NSLocalizedDescriptionKey: "Recorded WAV data chunk is empty"])
        }
        return Data(data[payloadStart..<payloadEnd])
    }

}

private extension String {
    func appendToFile(at url: URL) throws {
        if let data = self.data(using: .utf8) {
            if FileManager.default.fileExists(atPath: url.path),
               let fh = try? FileHandle(forWritingTo: url) {
                fh.seekToEndOfFile()
                fh.write(data)
                fh.closeFile()
            } else {
                try data.write(to: url)
            }
        }
    }
}
