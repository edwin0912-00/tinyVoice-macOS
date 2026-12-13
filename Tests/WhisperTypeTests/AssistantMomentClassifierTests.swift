import XCTest
@testable import AEDWhisper

final class AssistantMomentClassifierTests: XCTestCase {

    func testOlderScopeCannotReplaceNewerCandidate() async {
        let fake = FakeAssistantModelTransport()
        fake.cannedResponse = #"{"show":true,"kind":"open_question","callout":"Current question","propose":false}"#
        let classifier = AssistantMomentClassifier(transport: fake, debounce: 0)
        let current = await classifier.classify(.init(id: "current", transcriptWindow: "Where is the file?"), scopeSequence: 2)
        let old = await classifier.classify(.init(id: "old", transcriptWindow: "Where was it?"), scopeSequence: 1)
        XCTAssertEqual(current?.candidateID, "current")
        XCTAssertNil(old)
        XCTAssertEqual(fake.requests.count, 1)
    }

    func testDeniedCandidateCannotSupersedeAuthorizedCandidate() async throws {
        let fake = FakeAssistantModelTransport()
        fake.cannedResponse = #"{"show":true,"kind":"open_question","callout":"Current question","propose":false}"#
        let classifier = AssistantMomentClassifier(transport: fake, debounce: 0.1)
        let valid = Task { await classifier.classify(.init(id: "current", transcriptWindow: "Where is the file?")) }
        try await Task.sleep(nanoseconds: 20_000_000)
        let denied = await classifier.classify(.init(id: "revoked", transcriptWindow: "Old question?"), shouldRun: { false })
        let result = await valid.value
        XCTAssertNil(denied)
        XCTAssertEqual(result?.candidateID, "current")
        XCTAssertEqual(fake.requests.count, 1)
    }

    // MARK: - Helper

    private func classify(
        _ candidate: AssistantMomentCandidate,
        with classifier: AssistantMomentClassifier,
        sleeper: TestSleeper
    ) async -> AssistantMomentVerdict? {
        let task = Task { await classifier.classify(candidate) }
        await sleeper.waitUntilSleeping(count: 1)
        sleeper.release()
        return await task.value
    }

    // MARK: - 1. Show: true parses to verdict

    func testShowTrueProducesVerdictWithKindCalloutAndPropose() async {
        let fake = FakeAssistantModelTransport()
        fake.cannedResponse = """
        {
          "show": true,
          "kind": "clarification",
          "callout": "Meeting rescheduled to Monday 3 PM",
          "propose": true
        }
        """

        let sleeper = TestSleeper()
        let classifier = AssistantMomentClassifier(
            transport: fake,
            debounce: 3,
            timeout: 2,
            sleep: { await sleeper.sleep($0) }
        )

        let candidate = AssistantMomentCandidate(
            id: "moment-1",
            transcriptWindow: "So we are moving the meeting to Monday right?",
            kindHints: ["question", "date"],
            snippets: [
                AssistantMomentSnippet(source: "meetings", text: "Meeting was planned for Friday 2 PM", segmentID: "seg-1")
            ],
            segmentIDs: ["seg-1"]
        )

        let verdict = await classify(candidate, with: classifier, sleeper: sleeper)
        XCTAssertNotNil(verdict)
        XCTAssertEqual(verdict?.candidateID, "moment-1")
        XCTAssertEqual(verdict?.kind, .clarification)
        XCTAssertEqual(verdict?.callout, "Meeting rescheduled to Monday 3 PM")
        XCTAssertEqual(verdict?.propose, true)

        // Also test contradiction and open_question
        fake.cannedResponse = """
        {"show": true, "kind": "contradiction", "callout": "Earlier decision set budget to 50k", "propose": true}
        """
        let contradictionVerdict = await classify(candidate, with: classifier, sleeper: sleeper)
        XCTAssertEqual(contradictionVerdict?.kind, .contradiction)

        fake.cannedResponse = """
        {"show": true, "kind": "open_question", "callout": "Who owns the migration pipeline?", "propose": false}
        """
        let openQuestionVerdict = await classify(candidate, with: classifier, sleeper: sleeper)
        XCTAssertEqual(openQuestionVerdict?.kind, .openQuestion)
        XCTAssertEqual(openQuestionVerdict?.propose, false)
    }

    // MARK: - 2. Show: false, malformed, fenced, missing propose

    func testShowFalseMalformedFencedAndMissingPropose() async {
        let fake = FakeAssistantModelTransport()
        let sleeper = TestSleeper()
        let classifier = AssistantMomentClassifier(
            transport: fake,
            debounce: 3,
            timeout: 2,
            sleep: { await sleeper.sleep($0) }
        )

        let candidate = AssistantMomentCandidate(
            id: "moment-2",
            transcriptWindow: "Just an ordinary conversation snippet.",
            kindHints: [],
            snippets: [],
            segmentIDs: []
        )

        // "show": false -> nil
        fake.cannedResponse = "{\"show\": false, \"kind\": \"clarification\", \"callout\": \"Irrelevant\"}"
        let nilVerdict = await classify(candidate, with: classifier, sleeper: sleeper)
        XCTAssertNil(nilVerdict)

        // Malformed JSON -> nil
        fake.cannedResponse = "This is not valid JSON at all."
        let malformedVerdict = await classify(candidate, with: classifier, sleeper: sleeper)
        XCTAssertNil(malformedVerdict)

        fake.cannedResponse = "{\"show\": true, \"kind\": \"invalid_kind_name\", \"callout\": \"test\"}"
        let invalidKindVerdict = await classify(candidate, with: classifier, sleeper: sleeper)
        XCTAssertNil(invalidKindVerdict)

        // Fenced JSON parses
        fake.cannedResponse = """
        ```json
        {
          "show": true,
          "kind": "open_question",
          "callout": "Who is leading the design review?"
        }
        ```
        """
        let fencedVerdict = await classify(candidate, with: classifier, sleeper: sleeper)
        XCTAssertNotNil(fencedVerdict)
        XCTAssertEqual(fencedVerdict?.kind, .openQuestion)
        XCTAssertEqual(fencedVerdict?.callout, "Who is leading the design review?")
        // Missing "propose" defaults to false
        XCTAssertEqual(fencedVerdict?.propose, false)
    }

    // MARK: - 3. Word count cut to 12 and surrounding quotes stripped

    func testCalloutWordCountCapAndQuoteStripping() async {
        let fake = FakeAssistantModelTransport()
        let sleeper = TestSleeper()
        let classifier = AssistantMomentClassifier(
            transport: fake,
            debounce: 3,
            timeout: 2,
            sleep: { await sleeper.sleep($0) }
        )

        let candidate = AssistantMomentCandidate(
            id: "moment-3",
            transcriptWindow: "Checking the word length limit.",
            kindHints: [],
            snippets: [],
            segmentIDs: []
        )

        // 20 words cut to 12
        fake.cannedResponse = """
        {
          "show": true,
          "kind": "clarification",
          "callout": "one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen twenty"
        }
        """
        let lengthVerdict = await classify(candidate, with: classifier, sleeper: sleeper)
        XCTAssertNotNil(lengthVerdict)
        XCTAssertEqual(lengthVerdict?.callout, "one two three four five six seven eight nine ten eleven twelve")
        XCTAssertEqual(lengthVerdict?.callout.split(whereSeparator: { $0.isWhitespace }).count, 12)

        // Double quotes stripped
        fake.cannedResponse = """
        {
          "show": true,
          "kind": "clarification",
          "callout": "\\"Quoted callout text\\""
        }
        """
        let quotedVerdict = await classify(candidate, with: classifier, sleeper: sleeper)
        XCTAssertEqual(quotedVerdict?.callout, "Quoted callout text")

        // Curly quotes stripped
        fake.cannedResponse = """
        {
          "show": true,
          "kind": "clarification",
          "callout": "“Curly quoted callout text”"
        }
        """
        let curlyVerdict = await classify(candidate, with: classifier, sleeper: sleeper)
        XCTAssertEqual(curlyVerdict?.callout, "Curly quoted callout text")

        // Single quotes stripped
        fake.cannedResponse = """
        {
          "show": true,
          "kind": "clarification",
          "callout": "'Single quoted callout text'"
        }
        """
        let singleQuotedVerdict = await classify(candidate, with: classifier, sleeper: sleeper)
        XCTAssertEqual(singleQuotedVerdict?.callout, "Single quoted callout text")

        // Empty callout after quote stripping and trimming -> nil
        fake.cannedResponse = """
        {
          "show": true,
          "kind": "clarification",
          "callout": "   \\"\\"   "
        }
        """
        let emptyVerdict = await classify(candidate, with: classifier, sleeper: sleeper)
        XCTAssertNil(emptyVerdict)
    }

    // MARK: - 4. Debounce coalescing

    func testDebounceCoalescesTwoCandidatesOneSecondApart() async {
        let fake = FakeAssistantModelTransport()
        fake.cannedResponse = """
        {
          "show": true,
          "kind": "clarification",
          "callout": "Second candidate won the debounce window",
          "propose": false
        }
        """

        let sleeper = TestSleeper()
        let classifier = AssistantMomentClassifier(
            transport: fake,
            debounce: 3,
            timeout: 2,
            sleep: { await sleeper.sleep($0) }
        )

        let candidateA = AssistantMomentCandidate(
            id: "cand-1",
            transcriptWindow: "First candidate transcript window text from t=0",
            kindHints: ["question"],
            snippets: [],
            segmentIDs: ["s1"]
        )

        let candidateB = AssistantMomentCandidate(
            id: "cand-2",
            transcriptWindow: "Second candidate transcript window text from t=1",
            kindHints: ["date"],
            snippets: [],
            segmentIDs: ["s2"]
        )

        // classify(A) starts and parks in sleep
        let taskA = Task { await classifier.classify(candidateA) }
        await sleeper.waitUntilSleeping(count: 1)

        // classify(B) starts and parks in sleep
        let taskB = Task { await classifier.classify(candidateB) }
        await sleeper.waitUntilSleeping(count: 2)

        // Release first sleep -> A returns nil
        sleeper.release()
        let verdictA = await taskA.value
        XCTAssertNil(verdictA, "First candidate must be coalesced away and return nil")

        // Release second sleep -> exactly one transport call, whose user message contains B's window, and B gets the verdict
        sleeper.release()
        let verdictB = await taskB.value
        XCTAssertNotNil(verdictB, "Second candidate must win and return the verdict")
        XCTAssertEqual(verdictB?.candidateID, "cand-2")
        XCTAssertEqual(verdictB?.callout, "Second candidate won the debounce window")

        XCTAssertEqual(fake.requests.count, 1, "Exactly one model call must be made")
        let request = fake.requests[0]
        XCTAssertTrue(request.user.contains("Second candidate transcript window text from t=1"))
        XCTAssertFalse(request.user.contains("First candidate transcript window text from t=0"))
    }

    // MARK: - 5. Timeout recovery

    func testTimeoutRecoversCleanlyAndLaterCandidateSucceeds() async {
        let fake = FakeAssistantModelTransport()
        fake.hangUntilReleased = true

        let sleeper = TestSleeper()
        let classifier = AssistantMomentClassifier(
            transport: fake,
            debounce: 3,
            timeout: 2,
            sleep: { await sleeper.sleep($0) }
        )

        let candidate1 = AssistantMomentCandidate(
            id: "cand-hang",
            transcriptWindow: "Hanging candidate window",
            kindHints: [],
            snippets: [],
            segmentIDs: []
        )

        // classify(1) starts and parks in debounce sleep
        let task1 = Task { await classifier.classify(candidate1) }
        await sleeper.waitUntilSleeping(count: 1)
        // Release debounce sleep -> proceeds to transport.chat which hangs
        sleeper.release()

        // Transport hangs, so withTimeout enters sleep(timeout)
        await sleeper.waitUntilSleeping(count: 1)
        // Release timeout sleep -> times out and returns nil
        sleeper.release()

        let verdict1 = await task1.value
        XCTAssertNil(verdict1, "Timed out call must return nil")

        // Then a later classify with a responding transport returns a verdict and transport saw exactly two calls
        fake.hangUntilReleased = false
        fake.cannedResponse = """
        {
          "show": true,
          "kind": "clarification",
          "callout": "Subsequent candidate succeeded",
          "propose": true
        }
        """

        let candidate2 = AssistantMomentCandidate(
            id: "cand-success",
            transcriptWindow: "Success candidate window",
            kindHints: [],
            snippets: [],
            segmentIDs: []
        )

        let task2 = Task { await classifier.classify(candidate2) }
        await sleeper.waitUntilSleeping(count: 1)
        sleeper.release()

        let verdict2 = await task2.value
        XCTAssertNotNil(verdict2, "Subsequent candidate must succeed without getting stuck")
        XCTAssertEqual(verdict2?.candidateID, "cand-success")
        XCTAssertEqual(verdict2?.callout, "Subsequent candidate succeeded")

        XCTAssertEqual(fake.requests.count, 2, "Transport must have seen exactly two calls")
        fake.releaseHanging()
    }

    // MARK: - 6. Transport request shape and contents

    func testTransportRequestShapeAndContents() async {
        let fake = FakeAssistantModelTransport()
        fake.cannedResponse = "{\"show\": false}"

        let sleeper = TestSleeper()
        let classifier = AssistantMomentClassifier(
            transport: fake,
            model: "gemma4:e2b-it-qat",
            debounce: 3,
            timeout: 2,
            sleep: { await sleeper.sleep($0) }
        )

        let candidate = AssistantMomentCandidate(
            id: "cand-request-test",
            transcriptWindow: "Live transcript text window mentioning release dates.",
            kindHints: ["question", "release"],
            snippets: [
                AssistantMomentSnippet(source: "meetings", text: "Snippet alpha about timeline", segmentID: "seg-a"),
                AssistantMomentSnippet(source: "docs", text: "Snippet beta about architecture", segmentID: "seg-b")
            ],
            segmentIDs: ["seg-a", "seg-b"]
        )

        _ = await classify(candidate, with: classifier, sleeper: sleeper)

        XCTAssertEqual(fake.requests.count, 1)
        let request = fake.requests[0]
        XCTAssertEqual(request.model, "gemma4:e2b-it-qat")
        XCTAssertEqual(request.jsonOutput, true)
        XCTAssertEqual(request.keepAlive, "30m")
        XCTAssertEqual(request.maxTokens, 80)
        XCTAssertEqual(request.timeout, 2)

        XCTAssertTrue(request.user.contains("Live transcript text window mentioning release dates."))
        XCTAssertTrue(request.user.contains("Snippet alpha about timeline"))
        XCTAssertTrue(request.user.contains("Snippet beta about architecture"))
        XCTAssertTrue(request.user.contains("question, release"))
        XCTAssertTrue(request.system.contains("Never use 0 or 1 for a boolean"))
        XCTAssertTrue(request.system.contains("Hide greetings, acknowledgements, praise, filler"))
        XCTAssertTrue(request.system.contains("including a very short question"))
        XCTAssertTrue(request.system.contains("warns against what a retrieved snippet says"))
        XCTAssertTrue(request.system.contains("Failed-outcome contradiction example"))
    }

    private static func makeCannedCandidates(count: Int) -> [AssistantMomentCandidate] {
        let samples: [(window: String, hints: [String], snippet: String)] = [
            ("Коли планується реліз нової версії застосунку?", ["question", "date"], "Реліз версії 1.2 заплановано на понеділок."),
            ("Хто відповідає за міграцію сховища на SQLite?", ["question"], "Олексій взяв задачу міграції на цьому тижні."),
            ("Ми вирішили залишити хмарний бекенд для всіх дзвінків.", ["contradiction"], "Рішення 100: жодних платних API і хмарних викликів за замовчуванням."),
            ("Бюджет проєкту було затверджено на рівні п'ятдесяти тисяч.", ["number"], "Попередня оцінка бюджету складала тридцять тисяч."),
            ("Чи сумісна нова схема бази даних зі старою?", ["question"], "Схема v2 підтримує міграцію без втрати попередніх сесій."),
            ("Давайте просто перейдемо до наступного питання порядку денного.", [], "Порядок денний узгоджено на початку зустрічі."),
            ("Чи варто перенести реліз на п'ятницю?", ["question", "date"], "П'ятничні релізи заборонені регламентом команди."),
            ("Всі звукові анімації мають використовувати лише звичайні дефіси.", ["rule"], "Правило: жодних довгих тире у згенерованому тексті."),
            ("Звук у навушниках знову перейшов у моно режим.", ["audio"], "Рішення 105: AirPods переходять у 24 кГц під час запису."),
            ("Яка затримка моделі третього рівня на теплому старті?", ["question", "number"], "Виміряно: gemma4:e2b відповідає за 0.85 с теплою."),
            ("Добре, тоді рухаємось далі за планом.", [], "План спринту затверджено вчора."),
            ("Ми використовуємо дебаунс три секунди для класифікатора.", ["number"], "Секція 4: дебаунс 3 с, таймаут 2 с для рівня 3."),
            ("Де зберігаються логи транскрипції зустрічей?", ["question"], "Файли зустрічей зберігаються у сегментах jsonl локально."),
            ("Чи потрібно підключати зовнішній трекер помилок?", ["question"], "Усі помилки записуються у DebugLogger локально."),
            ("Зрозуміло, дякую за роз'яснення.", [], "Команда завершила обговорення блоку."),
            ("Який тайм-аут виклику моделі вказано у контракті?", ["question", "number"], "Тайм-аут становить 2 секунди для рівня 3."),
            ("Залишилось перевірити два відкритих питання зі списку.", ["number"], "Два питання залишились без відповіді іншого мовця."),
            ("Ми завершили перший блок завдань у повному обсязі.", [], "Блок 0 і 1 закрито згідно з планом."),
            ("Чи потрібна додаткова перевірка підпису Sparkle?", ["question"], "Перевірка Sparkle виконується скриптом перед релізом."),
            ("Чудово, зустріч пройшла дуже продуктивно.", [], "Підсумок зустрічі формується автоматично.")
        ]

        return (0..<count).map { i in
            let sample = samples[i % samples.count]
            return AssistantMomentCandidate(
                id: "canned-moment-\(i)",
                transcriptWindow: sample.window,
                kindHints: sample.hints,
                snippets: [
                    AssistantMomentSnippet(source: "memory", text: sample.snippet, segmentID: "seg-\(i)")
                ],
                segmentIDs: ["seg-\(i)"]
            )
        }
    }
}

// MARK: - Test Doubles

private final class FakeAssistantModelTransport: AssistantModelTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [AssistantChatRequest] = []
    var cannedResponse: String = "{\"show\": false}"
    var cannedError: Error?
    var hangUntilReleased: Bool = false
    private var hangingContinuations: [CheckedContinuation<String, Error>] = []

    var requests: [AssistantChatRequest] {
        lock.lock()
        defer { lock.unlock() }
        return _requests
    }

    func chat(_ request: AssistantChatRequest) async throws -> String {
        lock.lock()
        _requests.append(request)
        if hangUntilReleased {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { cont in
                    hangingContinuations.append(cont)
                    lock.unlock()
                }
            } onCancel: {
                self.releaseHanging(error: CancellationError())
            }
        }
        let response = cannedResponse
        let error = cannedError
        lock.unlock()
        if let error {
            throw error
        }
        return response
    }

    func releaseHanging(with response: String? = nil, error: Error? = nil) {
        lock.lock()
        let conts = hangingContinuations
        hangingContinuations.removeAll()
        lock.unlock()
        for cont in conts {
            if let error {
                cont.resume(throwing: error)
            } else {
                cont.resume(returning: response ?? cannedResponse)
            }
        }
    }
}

final class TestSleeper: @unchecked Sendable {
    private let lock = NSLock()
    private var nextID: Int = 0
    private var _durations: [TimeInterval] = []
    private var pending: [Int: CheckedContinuation<Void, Never>] = [:]
    private var pendingOrder: [Int] = []
    private var cancelled: Set<Int> = []
    private var waiters: [(count: Int, cont: CheckedContinuation<Void, Never>)] = []

    var durations: [TimeInterval] {
        lock.lock()
        defer { lock.unlock() }
        return _durations
    }

    var pendingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return pendingOrder.count
    }

    func sleep(_ duration: TimeInterval) async {
        let id: Int = {
            lock.lock()
            defer { lock.unlock() }
            let id = nextID
            nextID += 1
            _durations.append(duration)
            return id
        }()

        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                lock.lock()
                if cancelled.contains(id) {
                    cancelled.remove(id)
                    lock.unlock()
                    cont.resume()
                } else {
                    pending[id] = cont
                    pendingOrder.append(id)
                    checkWaiters()
                    lock.unlock()
                }
            }
        } onCancel: {
            lock.lock()
            if let cont = pending.removeValue(forKey: id) {
                pendingOrder.removeAll(where: { $0 == id })
                lock.unlock()
                cont.resume()
            } else {
                cancelled.insert(id)
                lock.unlock()
            }
        }
    }

    func waitUntilSleeping(count: Int = 1) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            lock.lock()
            if pendingOrder.count >= count {
                lock.unlock()
                cont.resume()
            } else {
                waiters.append((count: count, cont: cont))
                lock.unlock()
            }
        }
    }

    private func checkWaiters() {
        var remaining: [(count: Int, cont: CheckedContinuation<Void, Never>)] = []
        for waiter in waiters {
            if pendingOrder.count >= waiter.count {
                waiter.cont.resume()
            } else {
                remaining.append(waiter)
            }
        }
        waiters = remaining
    }

    func release(count: Int = 1) {
        lock.lock()
        let toRelease = min(count, pendingOrder.count)
        var conts: [CheckedContinuation<Void, Never>] = []
        for _ in 0..<toRelease {
            let id = pendingOrder.removeFirst()
            if let cont = pending.removeValue(forKey: id) {
                conts.append(cont)
            }
        }
        lock.unlock()
        for cont in conts {
            cont.resume()
        }
    }

    func releaseAll() {
        lock.lock()
        let ids = pendingOrder
        pendingOrder.removeAll()
        var conts: [CheckedContinuation<Void, Never>] = []
        for id in ids {
            if let cont = pending.removeValue(forKey: id) {
                conts.append(cont)
            }
        }
        lock.unlock()
        for cont in conts {
            cont.resume()
        }
    }
}
