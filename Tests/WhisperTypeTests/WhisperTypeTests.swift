import XCTest
import AVFoundation
@testable import AEDWhisper

final class WhisperTypeTests: XCTestCase {

    override func setUp() {
        super.setUp()
        UserDefaults.standard.removeObject(forKey: "transcription.model")
        UserDefaults.standard.removeObject(forKey: "whisper.language")
        UserDefaults.standard.removeObject(forKey: "elevenlabs.apiKey")
        UserDefaults.standard.removeObject(forKey: "autocorrect.endpoint")
        UserDefaults.standard.removeObject(forKey: "autocorrect.enabled")
        UserDefaults.standard.set("gemma4:e2b", forKey: "autocorrect.model")
    }

    func testDefaultModelIsParakeetTDTv3() {
        XCTAssertEqual(WhisperEngine().selectedModel, .parakeetTDTv3)
    }

    func testNewDefaultKeepsEveryExistingModelSelectable() {
        let models = Set(TranscriptionModel.allCases.map(\.rawValue))
        XCTAssertTrue(models.isSuperset(of: [
            "parakeet_tdt_v3",
            "whisper_tiny",
            "whisper_base",
            "whisper_turbo",
            "whisper_medium",
            "whisper_large_v3",
            "whisper_large_v3_optimized",
            "distil_large_v3",
            "distil_large_v3_turbo",
            "elevenlabs_scribe_v2_realtime",
        ]))
        XCTAssertTrue(TranscriptionModel.allCases.contains(.elevenLabsScribeRealtime))
        // The label is what a person reads, and it was rewritten on 4 September
        // to say what the choice means rather than name the model catalogue's
        // own entry. What this case is really pinning is that the choice still
        // exists, is still selectable and is still marked remote - so it checks
        // the identity, not the wording, and `HumanFacingCopyTests` owns the
        // wording rule.
        XCTAssertEqual(TranscriptionModel.elevenLabsScribeRealtime.rawValue, "elevenlabs_scribe_v2_realtime")
        XCTAssertTrue(TranscriptionModel.elevenLabsScribeRealtime.label.contains("ElevenLabs Scribe"))
        XCTAssertTrue(TranscriptionModel.elevenLabsScribeRealtime.isRemoteAPI)
        XCTAssertFalse(WhisperEngine().selectedModel.isRemoteAPI)
    }

    func testRepeatedTranscriptIsDeduplicatedInsteadOfDeleted() {
        XCTAssertEqual(
            WhisperEngine.cleanText(["Довгий український текст. Довгий український текст."]),
            "Довгий український текст."
        )
        XCTAssertEqual(
            WhisperEngine.cleanText(["Перший сегмент.", "Перший сегмент.", "Другий сегмент."]),
            "Перший сегмент. Другий сегмент."
        )
    }

    func testElevenLabsLongAudioPlanBalancesCommitSegments() {
        let bytesPerSecond = 16_000 * MemoryLayout<Int16>.size
        let plan = ElevenLabsStreamPlan(pcmByteCount: bytesPerSecond * 45)

        XCTAssertEqual(plan.expectedCommitCount, 2)
        XCTAssertEqual(plan.commitAfterByteOffsets, [bytesPerSecond * 45 / 2, bytesPerSecond * 45])
        XCTAssertEqual(ElevenLabsStreamPlan.chunkSize, bytesPerSecond / 2)
        XCTAssertEqual(ElevenLabsStreamPlan.sendIntervalNanoseconds, 500_000_000)
        XCTAssertGreaterThan(plan.timeout, 30)
    }

    func testElevenLabsOmitsCommitFieldFromOrdinaryChunks() {
        let audio = Data(repeating: 7, count: 16)
        let ordinary = WhisperEngine.elevenLabsChunkPayload(chunk: audio, commit: false)
        let committed = WhisperEngine.elevenLabsChunkPayload(chunk: Data(), commit: true)

        XCTAssertNil(ordinary["commit"])
        XCTAssertEqual(committed["commit"] as? Bool, true)
        XCTAssertEqual(committed["audio_base_64"] as? String, Data().base64EncodedString())
    }

    func testElevenLabsMovesIntermediateCommitToNearbySilence() {
        let bytesPerSecond = ElevenLabsStreamPlan.bytesPerSecond
        let plan = ElevenLabsStreamPlan(pcmByteCount: bytesPerSecond * 45)
        var pcm = Data(repeating: 1, count: bytesPerSecond * 45)
        let silentEnd = bytesPerSecond * 24
        let silentStart = silentEnd - ElevenLabsStreamPlan.chunkSize
        pcm.replaceSubrange(
            silentStart..<silentEnd,
            with: Data(repeating: 0, count: ElevenLabsStreamPlan.chunkSize)
        )

        XCTAssertEqual(
            plan.commitAfterByteOffsets(in: pcm),
            [silentEnd, bytesPerSecond * 45]
        )
    }

    func testCommittedSegmentsAreJoinedOnceInOrder() {
        XCTAssertEqual(
            WhisperEngine.assembleCommittedSegments([
                "Перший довгий фрагмент.",
                "Другий фрагмент.",
                "Другий фрагмент.",
                "Фінальний фрагмент.",
            ]),
            "Перший довгий фрагмент. Другий фрагмент. Фінальний фрагмент."
        )
    }

    func testElevenLabsPrefersFullCommittedTextOverTimestampPreview() {
        XCTAssertEqual(
            WhisperEngine.preferredCommittedText(
                plain: "Повний фінальний текст із завершенням.",
                timestamped: "Повний фінальний тек"
            ),
            "Повний фінальний текст із завершенням."
        )
        XCTAssertEqual(
            WhisperEngine.preferredCommittedText(plain: "", timestamped: "Резервний текст."),
            "Резервний текст."
        )
    }

    func testRecordingStoreRetainsFailureAndKeepsAudioAfterSuccess() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("whisper_recording_store_\(UUID().uuidString)", isDirectory: true)
        let suiteName = "WhisperTypeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let store = RecordingStore(directory: directory, defaults: defaults)
        defer {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suiteName)
        }

        let url = try store.makeRecordingURL()
        try Data(repeating: 1, count: 128).write(to: url)
        store.markFailed(url)

        XCTAssertEqual(store.lastFailedRecordingURL, url)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

        store.markSucceeded(url)
        XCTAssertNil(store.lastFailedRecordingURL)
        // Success clears the Retry pointer but keeps the audio: a transcript can
        // be wrong without failing, and re-running it needs the file to survive.
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(store.lastRecordingURL?.lastPathComponent, url.lastPathComponent)

        store.discard(url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testDefaultLanguageIsAuto() {
        XCTAssertNil(WhisperEngine().language)
    }

    func testAutoLanguageResolutionCorrectsCommonUkrainianMisclassifications() {
        XCTAssertEqual(
            WhisperEngine.resolveAutoLanguage(detected: "ru", langProbs: ["ru": -0.1, "uk": -0.4]),
            "uk"
        )
        XCTAssertEqual(
            WhisperEngine.resolveAutoLanguage(detected: "pl", langProbs: ["pl": -0.2]),
            "uk"
        )
        XCTAssertEqual(
            WhisperEngine.resolveAutoLanguage(detected: "cs", langProbs: ["cs": -0.2]),
            "uk"
        )
    }

    func testAutoLanguageResolutionTrustsClearEnglishAndOtherLanguages() {
        XCTAssertEqual(
            WhisperEngine.resolveAutoLanguage(detected: "en", langProbs: ["en": -0.1]),
            "en"
        )
        XCTAssertEqual(
            WhisperEngine.resolveAutoLanguage(detected: "fr", langProbs: ["fr": -0.1]),
            "fr"
        )
    }

    func testAutoLanguageResolutionFallsBackToUkrainianWhenEnglishIsUncertain() {
        XCTAssertEqual(
            WhisperEngine.resolveAutoLanguage(detected: "en", langProbs: ["en": -0.8]),
            "uk"
        )
    }

    func testParakeetAutoRetryTargetsOnlySlavicLatinMisclassifications() {
        XCTAssertTrue(WhisperEngine.shouldRetryParakeetAsUkrainian(detectedLanguage: "pl"))
        XCTAssertTrue(WhisperEngine.shouldRetryParakeetAsUkrainian(detectedLanguage: "cs"))
        XCTAssertFalse(WhisperEngine.shouldRetryParakeetAsUkrainian(detectedLanguage: "en"))
        XCTAssertFalse(WhisperEngine.shouldRetryParakeetAsUkrainian(detectedLanguage: "uk"))
        XCTAssertFalse(WhisperEngine.shouldRetryParakeetAsUkrainian(detectedLanguage: nil))
    }

    func testParakeetAutoRejectsUnknownAndHangulTokens() {
        XCTAssertTrue(WhisperEngine.isSuspiciousAutoTranscript("Що це за д<unk>ргана хуйня?"))
        XCTAssertTrue(WhisperEngine.isSuspiciousAutoTranscript("[감사합니다] Що це?"))
        XCTAssertFalse(WhisperEngine.isSuspiciousAutoTranscript("Це нормальна українська фраза."))
        XCTAssertFalse(WhisperEngine.isSuspiciousAutoTranscript("This is clear English."))
    }

    func testOverlayStyleMenuContainsOnlyApprovedNotchSet() {
        XCTAssertEqual(
            OverlayStyle.allCases.map(\.rawValue),
            [
                "liquid_shadow",
                "tide_mark",
                "elements",
            ]
        )
        XCTAssertEqual(OverlayStyle.allCases.first, .liquidShadow)
    }

    func testGemmaAutocorrectPreservesUkrainianScript() async throws {
        let corrector = TextCorrector()
        corrector.isEnabled = true

        guard (try? await corrector.isModelAvailable()) == true else {
            throw XCTSkip("gemma4:e2b is not installed in local Ollama")
        }

        let input = "привит це тест автокорекциї не перекладай на англійську"
        let output = await corrector.correct(input, language: nil)

        XCTAssertTrue(output.contains("Привіт") || output.contains("привіт"))
        XCTAssertTrue(output.contains("автокорекції"))
        XCTAssertFalse(output.localizedCaseInsensitiveContains("hello"))
        XCTAssertFalse(output.localizedCaseInsensitiveContains("translation"))
    }

    func testGemmaAutocorrectCanBeDisabledWithoutChangingText() async {
        let corrector = TextCorrector()
        corrector.isEnabled = true
        XCTAssertTrue(corrector.isEnabled)
        corrector.isEnabled = false
        XCTAssertFalse(corrector.isEnabled)

        let input = "цей текст повинен повернутися без мережевого запиту"
        let output = await corrector.correct(input, language: "uk")
        XCTAssertEqual(output, input)
    }

    func testGemmaLongDictationGetsDynamicOutputBudget() {
        let longText = Array(repeating: "українське", count: 240).joined(separator: " ")
        let budget = TextCorrector.outputTokenBudget(for: longText)

        XCTAssertGreaterThan(budget, 180)
        XCTAssertLessThanOrEqual(budget, 1_536)
    }

    func testGemmaRejectsTruncatedOrHeavilyShortenedCorrection() {
        let input = Array(repeating: "важливе слово", count: 40).joined(separator: " ")
        let shortened = Array(repeating: "важливе", count: 10).joined(separator: " ")

        XCTAssertTrue(TextCorrector.responseWasTruncated(doneReason: "length"))
        XCTAssertFalse(TextCorrector.responseWasTruncated(doneReason: "stop"))
        XCTAssertFalse(TextCorrector.preservesContentScale(input: input, output: shortened))
        XCTAssertTrue(TextCorrector.preservesContentScale(input: input, output: input))
    }

    func testGemmaAutocorrectKeepsBeginningAndEndOfLongText() async throws {
        let corrector = TextCorrector()
        corrector.isEnabled = true

        guard (try? await corrector.isModelAvailable()) == true else {
            throw XCTSkip("gemma4:e2b is not installed in local Ollama")
        }

        let body = (1...20).map {
            "Речення номер \($0) містить окрему важливу думку яку не можна видаляти під час корекції."
        }.joined(separator: " ")
        let input = "Початкова контрольна фраза залишається тут. \(body) Фінальна контрольна фраза калина залишається тут."
        let output = await corrector.correct(input, language: "uk").lowercased()

        XCTAssertTrue(output.contains("початков"), output)
        XCTAssertTrue(output.contains("калина"), output)
        XCTAssertTrue(TextCorrector.preservesContentScale(input: input, output: output), output)
    }

    func testWhisperMediumAutoTranscribesUkrainianSample() async throws {
        guard ProcessInfo.processInfo.environment["RUN_SLOW_TRANSCRIPTION_TESTS"] == "1" else {
            throw XCTSkip("Set RUN_SLOW_TRANSCRIPTION_TESTS=1 to run local Whisper integration")
        }

        let audioURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("whisper_ukrainian_auto_test.wav")
        try? FileManager.default.removeItem(at: audioURL)
        try run("/usr/bin/say", arguments: [
            "-v", "Lesya",
            "--data-format=LEI16@16000",
            "-o", audioURL.path,
            "привіт це тест української мови сьогодні ми перевіряємо автоматичне розпізнавання"
        ])

        UserDefaults.standard.set(TranscriptionModel.whisperMedium.rawValue, forKey: "transcription.model")
        UserDefaults.standard.set("auto", forKey: "whisper.language")

        let engine = WhisperEngine()
        await engine.initialize()
        XCTAssertTrue(engine.isReady)

        let output = try await engine.transcribe(audioURL: audioURL).lowercased()
        XCTAssertFalse(output.isEmpty)
        XCTAssertTrue(output.contains("прив") || output.contains("тест") || output.contains("укра"))
        XCTAssertFalse(output.localizedCaseInsensitiveContains("hello"))
    }

    func testParakeetDefaultTranscribesLongUkrainianSample() async throws {
        guard ProcessInfo.processInfo.environment["RUN_PARAKEET_TRANSCRIPTION_TESTS"] == "1" else {
            throw XCTSkip("Set RUN_PARAKEET_TRANSCRIPTION_TESTS=1 to run local Parakeet integration")
        }

        UserDefaults.standard.set(TranscriptionModel.parakeetTDTv3.rawValue, forKey: "transcription.model")
        UserDefaults.standard.set("auto", forKey: "whisper.language")

        let engine = WhisperEngine()
        await engine.initialize()
        XCTAssertTrue(engine.isReady)

        for seconds in [21, 45, 90] {
            let audioURL = try makeLongUkrainianAudio(
                approximately: seconds,
                name: "parakeet_ukrainian_\(seconds)s_test"
            )
            defer { try? FileManager.default.removeItem(at: audioURL) }

            let output = try await engine.transcribe(audioURL: audioURL).lowercased()
            XCTAssertTrue(output.contains("почат"), "\(seconds)s output lost its beginning: \(output)")
            XCTAssertTrue(output.contains("кали"), "\(seconds)s output lost its ending: \(output)")
        }
    }

    func testParakeetAutoKeepsClearEnglishInEnglish() async throws {
        guard ProcessInfo.processInfo.environment["RUN_PARAKEET_TRANSCRIPTION_TESTS"] == "1" else {
            throw XCTSkip("Set RUN_PARAKEET_TRANSCRIPTION_TESTS=1 to run local Parakeet integration")
        }

        let audioURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("parakeet_english_auto_test.wav")
        try? FileManager.default.removeItem(at: audioURL)
        try run("/usr/bin/say", arguments: [
            "-v", "Samantha",
            "--data-format=LEI16@16000",
            "-o", audioURL.path,
            "Hello, this is a clear English automatic language detection test."
        ])
        defer { try? FileManager.default.removeItem(at: audioURL) }

        UserDefaults.standard.set(TranscriptionModel.parakeetTDTv3.rawValue, forKey: "transcription.model")
        UserDefaults.standard.set("auto", forKey: "whisper.language")

        let engine = WhisperEngine()
        await engine.initialize()
        XCTAssertTrue(engine.isReady)

        let output = try await engine.transcribe(audioURL: audioURL).lowercased()
        XCTAssertTrue(output.contains("hello") || output.contains("english"), output)
        XCTAssertFalse(output.unicodeScalars.contains { (0x0400...0x052F).contains($0.value) }, output)
    }

    func testElevenLabsScribeRealtimeTranscribesUkrainianSample() async throws {
        guard ProcessInfo.processInfo.environment["RUN_ELEVENLABS_TRANSCRIPTION_TESTS"] == "1" else {
            throw XCTSkip("Set RUN_ELEVENLABS_TRANSCRIPTION_TESTS=1 to run ElevenLabs integration")
        }
        guard let apiKey = ProcessInfo.processInfo.environment["ELEVENLABS_API_KEY"], !apiKey.isEmpty else {
            throw XCTSkip("Set ELEVENLABS_API_KEY to run ElevenLabs integration")
        }

        let audioURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("elevenlabs_ukrainian_test.wav")
        try? FileManager.default.removeItem(at: audioURL)
        try run("/usr/bin/say", arguments: [
            "-v", "Lesya",
            "--data-format=LEI16@16000",
            "-o", audioURL.path,
            "привіт це тест української диктовки"
        ])
        defer { try? FileManager.default.removeItem(at: audioURL) }

        UserDefaults.standard.set(apiKey, forKey: "elevenlabs.apiKey")
        UserDefaults.standard.set(TranscriptionModel.elevenLabsScribeRealtime.rawValue, forKey: "transcription.model")
        UserDefaults.standard.set("auto", forKey: "whisper.language")

        let engine = WhisperEngine()
        await engine.initialize()
        XCTAssertTrue(engine.isReady)

        let output = try await engine.transcribeElevenLabsRealtime(audioURL: audioURL).lowercased()
        XCTAssertTrue(output.contains("прив"))
        XCTAssertTrue(output.contains("укра"))
    }

    func testElevenLabsKeepsBeginningAndEndForLongRecordings() async throws {
        guard ProcessInfo.processInfo.environment["RUN_ELEVENLABS_LONG_TESTS"] == "1" else {
            throw XCTSkip("Set RUN_ELEVENLABS_LONG_TESTS=1 to run long ElevenLabs integration")
        }
        guard let apiKey = ProcessInfo.processInfo.environment["ELEVENLABS_API_KEY"], !apiKey.isEmpty else {
            throw XCTSkip("Set ELEVENLABS_API_KEY to run ElevenLabs integration")
        }

        UserDefaults.standard.set(apiKey, forKey: "elevenlabs.apiKey")
        UserDefaults.standard.set(TranscriptionModel.elevenLabsScribeRealtime.rawValue, forKey: "transcription.model")
        UserDefaults.standard.set("auto", forKey: "whisper.language")

        let requestedDurations = ProcessInfo.processInfo.environment["ELEVENLABS_LONG_TEST_DURATIONS"]?
            .split(separator: ",")
            .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        let durations = requestedDurations?.isEmpty == false ? requestedDurations! : [21, 45, 90]
        for seconds in durations {
            let audioURL = try makeLongUkrainianAudio(
                approximately: seconds,
                name: "elevenlabs_ukrainian_\(seconds)s_test"
            )
            defer { try? FileManager.default.removeItem(at: audioURL) }

            let engine = WhisperEngine()
            await engine.initialize()
            XCTAssertTrue(engine.isReady)

            let output = try await engine.transcribeElevenLabsRealtime(audioURL: audioURL).lowercased()
            XCTAssertTrue(output.contains("почат"), "\(seconds)s output lost its beginning: \(output)")
            XCTAssertTrue(output.contains("фіналь"), "\(seconds)s output lost its ending: \(output)")
        }
    }

    private func makeLongUkrainianAudio(approximately seconds: Int, name: String) throws -> URL {
        let audioURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(name).wav")
        try? FileManager.default.removeItem(at: audioURL)

        let fillerSentences = [
            "Сьогодні ми перевіряємо надійне розпізнавання довгого українського мовлення без втрати змісту.",
            "Кожне наступне речення містить інші слова для перевірки живої диктовки без повторів.",
            "Програма повинна зберегти початок середину та завершення запису після тривалої розмови.",
            "Українська вимова має залишатися українською без перекладу тексту на англійську мову.",
            "Ми говоримо спокійно й послідовно та перевіряємо правильний порядок усіх фрагментів.",
            "Швидка локальна модель обробляє голос на комп'ютері та не надсилає його в мережу.",
            "Довгі повідомлення часто містять уточнення приклади назви проєктів і важливі деталі.",
            "Система не повинна видаляти запис коли зовнішній сервіс тимчасово повертає помилку.",
            "Після невдалої спроби користувач може повторити обробку збереженого звукового файла.",
            "Автоматичне визначення письма допомагає уникнути польських чеських та російських варіантів.",
            "Наступна частина перевіряє стабільність моделі під час безперервного природного мовлення.",
            "Перед завершенням ми ще раз контролюємо що жодна важлива думка не зникла.",
            "Останній довгий фрагмент готує модель до чіткої унікальної фрази наприкінці запису.",
        ]
        let repetitions = max(2, Int(round((Double(seconds) - 6.5) / 6.6)))
        let body = (0..<repetitions).map { fillerSentences[$0 % fillerSentences.count] }
        let text = (["На початку запису звучить контрольна фраза.", "Ми продовжуємо контрольний тест."]
            + body
            + ["Наприкінці запису фінальне контрольне слово калина."])
            .joined(separator: " ")

        try run("/usr/bin/say", arguments: [
            "-v", "Lesya",
            "-r", "165",
            "--data-format=LEI16@16000",
            "-o", audioURL.path,
            text,
        ])

        let file = try AVAudioFile(forReading: audioURL)
        let duration = Double(file.length) / file.processingFormat.sampleRate
        XCTAssertGreaterThan(duration, Double(seconds) * 0.8)
        XCTAssertLessThan(duration, Double(seconds) * 1.25)
        return audioURL
    }

    private func run(_ executable: String, arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }
}
