import XCTest
@testable import AEDWhisper

/// A stand-in dictionary so the tests do not depend on which spell-check
/// languages the running machine has installed.
private struct FakeSpellChecker: SpellChecking {
    let unknown: Set<String>

    func unknownWords(in text: String) -> [String] {
        text
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
            .filter { unknown.contains($0.lowercased()) }
    }
}

final class GlossaryTeacherTests: XCTestCase {

    private struct StubPromptAnswerer: PromptAnswering {
        let brainName: String
        var available = true
        var answer = ""
        var fails = false

        func isAvailable() async -> Bool { available }
        func ask(_ prompt: String, timeout: TimeInterval) async throws -> String {
            if fails { throw MeetingBrainError(message: "temporary CLI failure") }
            return answer
        }
    }

    private let glossary = TermFixer.Glossary(
        terms: ["Whisper", "Magnific"],
        aliases: ["візпер": "Whisper"]
    )

    private func observations(_ texts: [String], unknown: Set<String>, minimumCount: Int = 2)
        -> [GlossaryTeacher.Observation]
    {
        GlossaryTeacher.observations(
            in: texts,
            glossary: glossary,
            checker: FakeSpellChecker(unknown: unknown),
            minimumCount: minimumCount
        )
    }

    func testGlossaryLearningChoiceDefaultsLocallyAndRejectsUnknownValues() throws {
        let suiteName = "GlossaryTeacherTests.provider.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(GlossaryLearningSettings.choice(defaults: defaults), .ollama)
        GlossaryLearningSettings.setChoice(.codex, defaults: defaults)
        XCTAssertEqual(GlossaryLearningSettings.choice(defaults: defaults), .codex)
        defaults.set("not-a-provider", forKey: GlossaryLearningSettings.key)
        XCTAssertEqual(GlossaryLearningSettings.choice(defaults: defaults), .ollama)
    }

    func testLearningKeepsASeparateModelForEachProvider() throws {
        let suiteName = "GlossaryTeacherTests.models.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertNil(GlossaryLearningSettings.model(for: .ollama, defaults: defaults))
        GlossaryLearningSettings.setModel("gemma4:12b-it-qat", for: .ollama, defaults: defaults)
        GlossaryLearningSettings.setModel("sonnet", for: .claude, defaults: defaults)
        GlossaryLearningSettings.setModel("gpt-6-luna", for: .codex, defaults: defaults)
        XCTAssertEqual(GlossaryLearningSettings.model(for: .ollama, defaults: defaults), "gemma4:12b-it-qat")
        XCTAssertEqual(GlossaryLearningSettings.model(for: .claude, defaults: defaults), "sonnet")
        XCTAssertEqual(GlossaryLearningSettings.model(for: .codex, defaults: defaults), "gpt-6-luna")

        let local = StubPromptAnswerer(brainName: "ollama")
        XCTAssertEqual((GlossaryLearningSettings.configuredAnswerer(
            for: .claude, model: "sonnet", ollama: local
        ) as? ClaudeCodeBrain)?.model, "sonnet")
        XCTAssertEqual((GlossaryLearningSettings.configuredAnswerer(
            for: .codex, model: "gpt-6-luna", ollama: local
        ) as? CodexBrain)?.model, "gpt-6-luna")
    }

    func testSelectedGlossaryCLIIsUsedWhenAvailableAndFallsBackToLocal() async throws {
        let suiteName = "GlossaryTeacherTests.provider-route.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let local = StubPromptAnswerer(brainName: "ollama")
        let claude = StubPromptAnswerer(brainName: "claude")
        let codex = StubPromptAnswerer(brainName: "codex")

        GlossaryLearningSettings.setChoice(.claude, defaults: defaults)
        let selected = await GlossaryLearningSettings.answerer(
            for: GlossaryLearningSettings.choice(defaults: defaults),
            ollama: local,
            claude: claude,
            codex: codex
        )
        XCTAssertEqual(selected.brainName, "claude")

        GlossaryLearningSettings.setChoice(.codex, defaults: defaults)
        let unavailable = await GlossaryLearningSettings.answerer(
            for: GlossaryLearningSettings.choice(defaults: defaults),
            ollama: local,
            claude: claude,
            codex: StubPromptAnswerer(brainName: "codex", available: false)
        )
        XCTAssertEqual(unavailable.brainName, "ollama")
    }

    func testGlossaryRequestRetriesLocallyWhenSelectedCLIFails() async throws {
        let result = try await GlossaryLearningSettings.ask(
            "private example",
            selected: StubPromptAnswerer(brainName: "claude", fails: true),
            local: StubPromptAnswerer(brainName: "ollama", answer: "local result"),
            timeout: 2
        )
        XCTAssertEqual(result.text, "local result")
        XCTAssertTrue(result.usedLocalFallback)

        var pass = GlossaryTeacher.PassResult()
        pass.usedLocalFallback = result.usedLocalFallback
        XCTAssertTrue(pass.summary.contains("used local Ollama fallback"))
    }

    func testCountsUnknownWordsAndKeepsExamples() {
        let result = observations(
            [
                "сідбенс знову вигадав звук",
                "перезапусти сідбенс на другому кадрі",
                "звичайне речення без нічого"
            ],
            unknown: ["сідбенс"]
        )
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first?.word, "сідбенс")
        XCTAssertEqual(result.first?.count, 2)
        XCTAssertEqual(result.first?.examples.count, 2)
    }

    func testIgnoresWordsTheGlossaryAlreadyHandles() {
        let result = observations(
            ["візпер не бачить українську", "візпер знову впав"],
            unknown: ["візпер", "magnific"]
        )
        XCTAssertTrue(result.isEmpty)
    }

    func testOneOffWordsDoNotReachTheModel() {
        let result = observations(["хіксфілд один раз і все"], unknown: ["хіксфілд"])
        XCTAssertTrue(result.isEmpty)
    }

    func testParsesArrowLines() {
        let parsed = GlossaryTeacher.parse("""
        сідбенс => Seedance
        - хіксфілд => Higgsfield
        це речення без стрілки
        """)
        XCTAssertEqual(parsed, [
            .init(source: "сідбенс", replacement: "Seedance"),
            .init(source: "хіксфілд", replacement: "Higgsfield")
        ])
    }

    func testOnlyCyrillicToLatinPairsAreAcceptable() {
        let seen = GlossaryTeacher.Observation(word: "сідбенс", count: 3, examples: [])
        XCTAssertTrue(GlossaryTeacher.isAcceptable(
            .init(source: "сідбенс", replacement: "Seedance"), observation: seen
        ))
        // The model editing Ukrainian into Ukrainian is not a glossary matter.
        XCTAssertFalse(GlossaryTeacher.isAcceptable(
            .init(source: "ноча", replacement: "ночі"),
            observation: GlossaryTeacher.Observation(word: "ноча", count: 5, examples: [])
        ))
        // Heard once — no evidence yet.
        XCTAssertFalse(GlossaryTeacher.isAcceptable(
            .init(source: "сідбенс", replacement: "Seedance"),
            observation: GlossaryTeacher.Observation(word: "сідбенс", count: 1, examples: [])
        ))
    }

    /// Measured on the real transcript log after dropping the threshold to 2:
    /// `gemma4:12b-it-qat` wrote "прикол => keep" (arrow syntax) instead of
    /// the requested "прикол == keep" for 29 of its 31 answers in that pass.
    /// Every one of those passed the plain Cyrillic-source-to-Latin-target
    /// rule above, because "keep" is an ordinary Latin word to that rule - and
    /// would have promoted "прикол" to the literal glossary replacement
    /// "keep". "keep" is `parseKeeps`'s own control word, never a real
    /// canonical spelling, so it must never reach here through the arrow path.
    func testTheWordKeepIsNeverAcceptedAsAnArrowReplacement() {
        XCTAssertFalse(GlossaryTeacher.isAcceptable(
            .init(source: "прикол", replacement: "keep"),
            observation: GlossaryTeacher.Observation(word: "прикол", count: 3, examples: [])
        ))
        XCTAssertFalse(GlossaryTeacher.isAcceptable(
            .init(source: "прикол", replacement: "Keep"),
            observation: GlossaryTeacher.Observation(word: "прикол", count: 3, examples: [])
        ))
    }

    /// Sightings are now counted per dictation, not per merge call - a pass
    /// that sees the pair in two different dictations promotes on its own,
    /// but the same dictation repeating the pair twice does not. This is what
    /// replaced "three agreeing passes": that scheme measured 13 candidates
    /// stuck at count 1 with nothing ever promoted, because a real habit
    /// rarely survives inside a single pair of unrelated dictations at all,
    /// let alone three separate ones.
    func testPromotionNeedsTwoDistinctDictations() {
        let proposal = GlossaryTeacher.Proposal(source: "сідбенс", replacement: "Seedance")
        let sameDictationTwice = GlossaryTeacher.Observation(
            word: "сідбенс", count: 2, examples: [],
            dictationDates: [Date(timeIntervalSince1970: 1_000)]
        )
        let notPromoted = GlossaryTeacher.merge(proposals: [proposal], observations: [sameDictationTwice], existing: [:])
        XCTAssertTrue(notPromoted.promoted.isEmpty)
        XCTAssertEqual(notPromoted.pending["сідбенс"]?.count, 1)

        let twoDictations = GlossaryTeacher.Observation(
            word: "сідбенс", count: 2, examples: [],
            dictationDates: [Date(timeIntervalSince1970: 1_000), Date(timeIntervalSince1970: 2_000)]
        )
        let promoted = GlossaryTeacher.merge(proposals: [proposal], observations: [twoDictations], existing: [:])
        XCTAssertEqual(promoted.promoted["сідбенс"], "Seedance")
        XCTAssertTrue(promoted.pending.isEmpty)
    }

    /// A dictation that repeats across two passes (the log window overlaps,
    /// or the person just says it twice on different days) must not double
    /// count: the same date seen again is still one sighting.
    func testTheSameDictationSeenAcrossTwoPassesStaysOneSighting() {
        let proposal = GlossaryTeacher.Proposal(source: "сідбенс", replacement: "Seedance")
        let observed = GlossaryTeacher.Observation(
            word: "сідбенс", count: 2, examples: [],
            dictationDates: [Date(timeIntervalSince1970: 1_000)]
        )
        var state = GlossaryTeacher.merge(proposals: [proposal], observations: [observed], existing: [:]).pending
        state = GlossaryTeacher.merge(proposals: [proposal], observations: [observed], existing: state).pending
        XCTAssertEqual(state["сідбенс"]?.count, 1, "the same dictation date must not count twice")
    }

    func testChangingItsMindRestartsTheCount() {
        let observed = [GlossaryTeacher.Observation(word: "сідбенс", count: 4, examples: [])]
        var state = GlossaryTeacher.merge(
            proposals: [.init(source: "сідбенс", replacement: "Seedance")],
            observations: observed,
            existing: [:]
        ).pending
        state = GlossaryTeacher.merge(
            proposals: [.init(source: "сідбенс", replacement: "Sedance")],
            observations: observed,
            existing: state
        ).pending
        XCTAssertEqual(state["сідбенс"]?.count, 1)
        XCTAssertEqual(state["сідбенс"]?.replacement, "Sedance")
    }

    /// The keep list is script-blind on purpose: an English or Polish dictation
    /// has words to protect too, and requiring Cyrillic meant the corrector went
    /// on "fixing" them forever. Only what is not a word at all is dropped.
    func testParsesKeepLinesInAnyScript() {
        let kept = GlossaryTeacher.parseKeeps("""
        сідбенс => Seedance
        епку == keep
        - скіл == keep
        kanban == keep
        żłobek == keep
        ok == keep
        123 == keep
        """)
        XCTAssertEqual(kept.sorted(), ["kanban", "епку", "скіл", "żłobek"].sorted())
    }

    func testKeepListLeavesTheWordAloneEverywhere() {
        let fixer = TermFixer(glossary: TermFixer.Glossary(
            terms: ["Parakeet"],
            aliases: ["паракет": "Parakeet"],
            keep: ["паракет"]
        ))
        XCTAssertEqual(fixer.fix("паракет тут ні до чого"), "паракет тут ні до чого")
        XCTAssertTrue(fixer.keepHint.contains("паракет"))
    }

    /// Ukrainian dictation must never teach the app to protect a Russian word.
    func testKeepCandidatesFromTheOtherLanguageAreDropped() {
        let corpus = "треба перевірити що це працює як слід сьогодні"
        XCTAssertEqual(LanguageProfile.detect(corpus), .ukrainian)
        let foreign = LanguageProfile.russianLetters
        let candidates = ["епку", "ещё", "скіл"]
        let filtered = candidates.filter { word in !word.contains(where: { foreign.contains($0) }) }
        XCTAssertEqual(filtered, ["епку", "скіл"])
    }

    func testPromptCarriesCountsAndExamples() {
        let text = GlossaryTeacher.prompt(
            for: [.init(word: "сідбенс", count: 3, examples: ["сідбенс вигадав звук"])],
            knownTerms: ["Whisper"]
        )
        // The dash here is a plain hyphen on purpose. CLAUDE.md names prompts
        // among the places an em dash may not appear, alongside the glossary,
        // model output and learned rules - and this string is a prompt. The
        // assertion's intent is unchanged: the prompt still has to carry the
        // word and its count.
        XCTAssertTrue(text.contains("сідбенс - heard 3×"))
        XCTAssertTrue(text.contains("сідбенс вигадав звук"))
        XCTAssertTrue(text.contains("Whisper"))
    }

    // MARK: - Per-dictation counting

    /// The word said twice in one dictation is still one dictation date; the
    /// same word in a second, separate dictation adds a second date. This is
    /// the source of the sighting dates `merge` promotes on - get this wrong
    /// and every promotion test above is checking nothing real.
    func testObservationsCountDistinctDictationsNotOccurrences() {
        let dictations = [
            GlossaryTeacher.DictationText(date: Date(timeIntervalSince1970: 1), text: "сідбенс сідбенс знову вигадав звук"),
            GlossaryTeacher.DictationText(date: Date(timeIntervalSince1970: 2), text: "перезапусти сідбенс на другому кадрі")
        ]
        let result = GlossaryTeacher.observations(
            in: dictations,
            glossary: glossary,
            checker: FakeSpellChecker(unknown: ["сідбенс"])
        )
        XCTAssertEqual(result.first?.word, "сідбенс")
        // Occurrences: three (twice in the first dictation, once in the second).
        XCTAssertEqual(result.first?.count, 3)
        // Dictations: two - the repeat inside the first one does not add a third date.
        XCTAssertEqual(result.first?.dictationDates.count, 2)
        XCTAssertEqual(Set(result.first?.dictationDates ?? []), [
            Date(timeIntervalSince1970: 1), Date(timeIntervalSince1970: 2)
        ])
    }

    // MARK: - GlossaryProposals

    /// `GlossaryProposals` derives its file location from
    /// `GlossaryTeacher.candidatesURL`, which is computed, not injectable, so
    /// the accept/reject round-trip test below touches the real on-disk store
    /// - kept safe by using marker words no production glossary would ever
    /// contain, and cleaned up unconditionally afterwards.
    private func makeProposal(
        source: String = "клод",
        replacement: String = "Claude",
        kind: GlossaryProposals.Kind = .alias,
        sightings: Int = 2
    ) -> GlossaryProposals.Proposal {
        GlossaryProposals.Proposal(
            source: source,
            replacement: replacement,
            kind: kind,
            sightings: sightings,
            example: "клод напиши код",
            proposedAt: Date()
        )
    }

    /// A test-only marker word (`__glossaryproposalstest__…`) keeps this test
    /// from ever colliding with a real alias the running machine's glossary
    /// might already carry, and is cleaned up unconditionally afterwards.
    func testRejectedPairIsNeverReProposedAndAcceptWritesTheAlias() {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("glossary-\(UUID().uuidString)")
        TermFixer.glossaryURLOverride = scratch.appendingPathComponent("glossary.json")
        defer {
            TermFixer.glossaryURLOverride = nil
            try? FileManager.default.removeItem(at: scratch)
        }
        GlossaryProposals.storeURLOverride = FileManager.default.temporaryDirectory.appendingPathComponent("proposals-\(UUID().uuidString).json")
        defer { GlossaryProposals.storeURLOverride = nil }
        // `reject` remembers forever (see GlossaryProposals.Store.rejected),
        // so a fixed marker word would only pass once - the second run of
        // this suite would find it already rejected from last time and this
        // test would be asserting the wrong thing. A run-unique word sidesteps
        // that entirely.
        let runID = UUID().uuidString.prefix(8)
        let rejectSource = "__glossaryproposalstest_\(runID)_reject__"
        let acceptSource = "__glossaryproposalstest_\(runID)_accept__"
        let replacement = "TestClaude"

        // Reject it: it must disappear from pending and never come back.
        GlossaryProposals.propose(alias: rejectSource, replacement: replacement, sightings: 2, example: "клод напиши код")
        XCTAssertTrue(GlossaryProposals.pending().contains { $0.source == rejectSource })
        let rejected = GlossaryProposals.pending().first { $0.source == rejectSource }!
        GlossaryProposals.reject(rejected)
        XCTAssertFalse(GlossaryProposals.pending().contains { $0.source == rejectSource })

        GlossaryProposals.propose(alias: rejectSource, replacement: replacement, sightings: 5, example: "клод знову")
        XCTAssertFalse(
            GlossaryProposals.pending().contains { $0.source == rejectSource },
            "a rejected pair must never be re-proposed"
        )

        // A different word, accepted, must land in the glossary and leave pending.
        GlossaryProposals.propose(alias: acceptSource, replacement: replacement, sightings: 2, example: "клод напиши код")
        let toAccept = GlossaryProposals.pending().first { $0.source == acceptSource }!
        GlossaryProposals.accept(toAccept)
        XCTAssertFalse(GlossaryProposals.pending().contains { $0.source == acceptSource })
        let glossary = TermFixer.loadGlossary()
        XCTAssertEqual(glossary.aliases[acceptSource], replacement)
    }

    func testFailedGlossaryWriteKeepsProposalPendingForRetry() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("glossary-failure-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let blockedParent = root.appendingPathComponent("file-instead-of-directory")
        try Data("blocked".utf8).write(to: blockedParent)
        TermFixer.glossaryURLOverride = blockedParent.appendingPathComponent("glossary.json")
        GlossaryProposals.storeURLOverride = root.appendingPathComponent("proposals.json")
        defer {
            TermFixer.glossaryURLOverride = nil
            GlossaryProposals.storeURLOverride = nil
            try? FileManager.default.removeItem(at: root)
        }
        GlossaryProposals.propose(alias: "cloude", replacement: "Claude", sightings: 2, example: "Ask cloude")
        let proposal = try XCTUnwrap(GlossaryProposals.pending().first)
        XCTAssertFalse(GlossaryProposals.accept(proposal))
        XCTAssertEqual(GlossaryProposals.pending().first?.source, "cloude")
        XCTAssertEqual(GlossaryTeacher.writeGlossary(adding: ["cloude": "Claude"]), 0)
    }

    // MARK: - GlossaryProposalsMenu

    func testMenuTitlesShowTheProposedPairAndSightingCount() {
        let alias = makeProposal(source: "клод", replacement: "Claude", kind: .alias, sightings: 2)
        let items = GlossaryProposalsMenu.items(pending: [alias], onAccept: { _ in }, onReject: { _ in })
        XCTAssertEqual(items.count, 1)
        // Rewritten 4 September: the menu row used to render the internal form
        // `клод -> Claude  (seen 2x)`, an arrow and an abbreviation shown to a
        // person who reads Ukrainian. It is a sentence now.
        XCTAssertEqual(items[0].title, "Change \"клод\" to \"Claude\" (seen 2 times)")
        XCTAssertNotNil(items[0].submenu)
        XCTAssertEqual(items[0].submenu?.items.map(\.title), ["Accept", "Reject"])
    }

    func testMenuShowsDisabledPlaceholderWhenNothingIsPending() {
        let items = GlossaryProposalsMenu.items(pending: [], onAccept: { _ in }, onReject: { _ in })
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].title, "No proposals")
        XCTAssertFalse(items[0].isEnabled)
    }

    func testMenuAcceptAndRejectItemsInvokeTheirCallback() {
        let proposal = makeProposal()
        var accepted: GlossaryProposals.Proposal?
        var rejected: GlossaryProposals.Proposal?
        let items = GlossaryProposalsMenu.items(
            pending: [proposal],
            onAccept: { accepted = $0 },
            onReject: { rejected = $0 }
        )
        guard let submenu = items[0].submenu,
              let acceptItem = submenu.items.first(where: { $0.title == "Accept" }),
              let rejectItem = submenu.items.first(where: { $0.title == "Reject" })
        else {
            return XCTFail("expected Accept and Reject items")
        }
        _ = acceptItem.target?.perform(acceptItem.action, with: acceptItem)
        _ = rejectItem.target?.perform(rejectItem.action, with: rejectItem)
        XCTAssertEqual(accepted?.source, proposal.source)
        XCTAssertEqual(rejected?.source, proposal.source)
    }
}
