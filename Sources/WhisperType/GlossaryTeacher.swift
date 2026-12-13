import AppKit
import Foundation

/// Grows the glossary from real dictation instead of from imagination.
///
/// Runs on a schedule, never on the dictation path. The order matters: the
/// system spell checker throws away everything that is ordinary Ukrainian for
/// free, so the model only ever sees the handful of words that are actually
/// unknown, together with how often each occurred and the sentences it occurred
/// in. That table is the whole request — the model decides which of them are
/// mangled product names and what they should be.
enum GlossaryTeacher {

    /// One unknown word with everything known about it.
    ///
    /// `dictationDates` is one entry per distinct dictation the word occurred
    /// in (not one per occurrence — a word said twice in the same sentence is
    /// still one sighting). It is what lets `merge` count sightings by
    /// dictation instead of by pass. It defaults to empty so call sites that
    /// only ever cared about the total `count` (mostly tests) keep compiling;
    /// `merge` falls back to treating those as a single sighting.
    struct Observation: Equatable {
        var word: String
        var count: Int
        var examples: [String]
        var dictationDates: [Date] = []
    }

    /// One raw dictation, paired with when it happened. `observations(in:)`
    /// needs the date to tell "the same pair twice in one dictation" apart
    /// from "the same pair in two different dictations" — a distinction the
    /// plain `[String]` overload cannot make.
    struct DictationText {
        var date: Date
        var text: String
    }

    struct Proposal: Equatable, Codable {
        var source: String
        var replacement: String
    }

    /// `sightings` holds one date per distinct dictation the pair was seen in
    /// — promotion counts its `count` (`Set(sightings).count`), never the
    /// number of merge calls. Old candidate files on disk only ever had a
    /// plain `count`; the custom `Decodable` below turns that into a single
    /// synthetic sighting so they keep loading.
    struct Candidate: Codable, Equatable {
        var replacement: String
        var sightings: [Date]
        var firstSeen: Date
        var lastSeen: Date

        /// Distinct dictations this pair has been seen in. Sightings are
        /// deduplicated on insert (see `merge`), so this is usually just
        /// `sightings.count`, but a defensive `Set` costs nothing here.
        var count: Int { Set(sightings).count }

        init(replacement: String, sightings: [Date], firstSeen: Date, lastSeen: Date) {
            self.replacement = replacement
            self.sightings = sightings
            self.firstSeen = firstSeen
            self.lastSeen = lastSeen
        }

        /// Back-compat convenience for the plain-`count` constructor this type
        /// used to have. Replays `count` as that many sightings on
        /// `firstSeen`, same as the legacy-file decode path above, so callers
        /// outside this file that only ever cared about a flat count (e.g.
        /// `LearningStatsTests`) do not need to know sightings exist.
        init(replacement: String, count: Int, firstSeen: Date, lastSeen: Date) {
            self.init(
                replacement: replacement,
                sightings: Array(repeating: firstSeen, count: max(count, 1)),
                firstSeen: firstSeen,
                lastSeen: lastSeen
            )
        }

        enum CodingKeys: String, CodingKey {
            case replacement, sightings, firstSeen, lastSeen
        }

        /// Decode-only: the legacy field this type used to have. Kept out of
        /// `CodingKeys` so the compiler's synthesized `encode(to:)` (which
        /// still applies - only `init(from:)` is overridden here) never tries
        /// to write a `count` key that no stored property backs.
        private enum LegacyCodingKeys: String, CodingKey {
            case count
        }

        init(from decoder: Decoder) throws {
            let box = try decoder.container(keyedBy: CodingKeys.self)
            replacement = try box.decode(String.self, forKey: .replacement)
            firstSeen = try box.decode(Date.self, forKey: .firstSeen)
            lastSeen = try box.decode(Date.self, forKey: .lastSeen)
            if let stored = try box.decodeIfPresent([Date].self, forKey: .sightings) {
                sightings = stored
            } else {
                // Pre-per-dictation file: only a count survives, so replay it
                // as that many sightings on firstSeen. It undercounts distinct
                // dictations (they were never recorded), which only means a
                // handful of old candidates need one more real sighting to
                // promote — never a false promotion.
                let legacyCount: Int
                if let legacyBox = try? decoder.container(keyedBy: LegacyCodingKeys.self),
                   let value = try? legacyBox.decode(Int.self, forKey: .count) {
                    legacyCount = value
                } else {
                    legacyCount = 1
                }
                sightings = Array(repeating: firstSeen, count: max(legacyCount, 1))
            }
        }
    }

    /// A pair is promoted on its second sighting, but the two sightings must
    /// come from two different dictations: one confused pass repeating the
    /// same sentence twice is not evidence, two separate dictations agreeing
    /// is. See `Candidate.count` and `merge`.
    static let promotionThreshold = 2

    static var candidatesURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AED Whisper", isDirectory: true)
        return base.appendingPathComponent("glossary-candidates.json")
    }

    // MARK: - Collecting

    /// Words the Ukrainian spell checker does not know, ranked by how often they
    /// were dictated. Anything already handled by the glossary is dropped: it is
    /// no longer a question.
    static func observations(
        in texts: [String],
        glossary: TermFixer.Glossary,
        checker: SpellChecking = SystemSpellChecker(),
        minimumCount: Int = 2
    ) -> [Observation] {
        // Each string has no date of its own, so it is given a synthetic one
        // distinct from every other element - that is enough for the dated
        // overload to treat each string as its own dictation, which is what
        // every existing caller of this overload already assumed.
        let dated = texts.enumerated().map { index, text in
            DictationText(date: Date(timeIntervalSince1970: TimeInterval(index)), text: text)
        }
        return observations(in: dated, glossary: glossary, checker: checker, minimumCount: minimumCount)
    }

    /// The dated form: what actually feeds `runPass`. Kept separate from the
    /// `[String]` overload above only so every existing test and call site
    /// that never cared about dictation boundaries keeps compiling.
    static func observations(
        in dictations: [DictationText],
        glossary: TermFixer.Glossary,
        checker: SpellChecking = SystemSpellChecker(),
        minimumCount: Int = 2
    ) -> [Observation] {
        let known = Set(glossary.aliases.keys.map { $0.lowercased() })
        let canonical = Set((glossary.terms + Array(glossary.aliases.values)).map { $0.lowercased() })

        var counts: [String: Int] = [:]
        var examples: [String: [String]] = [:]
        // One entry per distinct dictation a word occurred in - never one per
        // occurrence, so a word said twice in the same dictation is still a
        // single sighting for promotion purposes.
        var dictationDates: [String: [Date]] = [:]

        for dictation in dictations {
            var seenInThisDictation = Set<String>()
            for word in checker.unknownWords(in: dictation.text) {
                let lower = word.lowercased()
                guard lower.count >= 4, !known.contains(lower), !canonical.contains(lower) else { continue }
                // A word that already carries the canonical spelling inside it
                // ("Whisperом") is a spelling question, not a glossary one.
                guard !canonical.contains(where: { lower.contains($0) && $0.count >= 4 }) else { continue }
                counts[lower, default: 0] += 1
                if examples[lower, default: []].count < 3 {
                    examples[lower, default: []].append(dictation.text)
                }
                if seenInThisDictation.insert(lower).inserted {
                    dictationDates[lower, default: []].append(dictation.date)
                }
            }
        }

        return counts
            .filter { $0.value >= minimumCount }
            .map { word, count in
                Observation(
                    word: word,
                    count: count,
                    examples: examples[word] ?? [],
                    dictationDates: dictationDates[word] ?? []
                )
            }
            .sorted { ($0.count, $1.word) > ($1.count, $0.word) }
    }

    // MARK: - Asking the model

    /// The whole request is one table: word, how many times, and where it was
    /// used. Everything the model needs to judge is in front of it at once,
    /// which is exactly what a per-sentence correction never gets.
    static func prompt(for observations: [Observation], knownTerms: [String], language: String = "the user's") -> String {
        let rows = observations.map { observation -> String in
            let samples = observation.examples
                .map { "    · \($0)" }
                .joined(separator: "\n")
            return "- \(observation.word) - heard \(observation.count)×\n\(samples)"
        }.joined(separator: "\n")

        return """
        These words came out of \(language) dictation and the system dictionary does not know them.
        Some are mangled product, brand or technical names; the rest are ordinary speech, slang or typos.

        Already known names, spelled canonically: \(knownTerms.joined(separator: ", ")).

        \(rows)

        For every word that is a mangled name, output one line:
        word => CanonicalSpelling
        Use the canonical spelling the industry uses, in its own alphabet.

        For every word that is correct as dictated — ordinary speech, slang, profanity, jargon, a personal name — output one line:
        word == keep

        Skip a word entirely when you are not sure which of the two it is.
        Never invent a name you do not recognise. Output nothing else.
        """
    }

    /// Words the model vouched for as correct speech. They go on the keep list,
    /// which is what stops the next correction from "fixing" them.
    static func parseKeeps(_ response: String) -> [String] {
        response.split(separator: "\n").compactMap { line in
            let parts = line.components(separatedBy: "==")
            guard parts.count == 2,
                  parts[1].trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("keep")
            else {
                return nil
            }
            let word = parts[0]
                .trimmingCharacters(in: CharacterSet(charactersIn: " \t-·*"))
                .lowercased()
            // Any script. Requiring Cyrillic here meant an English or Polish
            // dictation could never protect one of its own words, so the
            // corrector went on "fixing" them forever.
            guard word.count >= 3, word.contains(where: { $0.isLetter }) else { return nil }
            return word
        }
    }

    static func parse(_ response: String) -> [Proposal] {
        response.split(separator: "\n").compactMap { line in
            let parts = line.components(separatedBy: "=>")
            guard parts.count == 2 else { return nil }
            let source = parts[0]
                .trimmingCharacters(in: CharacterSet(charactersIn: " \t-·*"))
                .lowercased()
            let replacement = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !source.isEmpty, !replacement.isEmpty else { return nil }
            return Proposal(source: source, replacement: replacement)
        }
    }

    // MARK: - Guards

    /// The model may only teach what it cannot get catastrophically wrong.
    ///
    /// Two shapes qualify, and nothing else. A Cyrillic word turning into a
    /// Latin name is a product name with near certainty - the script itself is
    /// the evidence. A Latin word turning into a Latin name has no such
    /// evidence, so it has to prove it is the *same* name respelled:
    /// "magnifik" and "Magnific" share a phonetic key, "installer" and
    /// "Whisper" do not. Without that second path an English or Polish
    /// dictation could never teach the glossary anything at all, which is
    /// exactly how it behaved.
    ///
    /// Cyrillic to Cyrillic stays refused either way: that is the model editing
    /// the language, and the glossary has no business doing that.
    static func isAcceptable(_ proposal: Proposal, observation: Observation?) -> Bool {
        // "keep" is the model's own control word for `word == keep` lines
        // (see `parseKeeps`), not a real canonical spelling. Measured on the
        // real transcript log: `gemma4:12b-it-qat` writes "прикол => keep"
        // for a good third of its answers instead of "прикол == keep", and
        // without this guard every one of those passed the Cyrillic-source
        // rule below and would have promoted "прикол" to the literal glossary
        // replacement "keep" - 29 of 31 promotions in that run were this, not
        // a real name.
        guard proposal.replacement.lowercased() != "keep" else { return false }
        guard proposal.source != proposal.replacement.lowercased() else { return false }
        guard proposal.source.count >= 4, proposal.replacement.count >= 2 else { return false }
        guard proposal.replacement.count <= proposal.source.count * 3 else { return false }
        guard !proposal.replacement.contains(" ") || proposal.replacement.split(separator: " ").count <= 3 else {
            return false
        }
        guard (observation?.count ?? 0) >= 2 else { return false }

        let sourceIsCyrillic = isCyrillic(proposal.source)
        let replacementIsCyrillic = isCyrillic(proposal.replacement)
        let replacementIsLatin = proposal.replacement.unicodeScalars.contains {
            (0x0041...0x005A).contains($0.value) || (0x0061...0x007A).contains($0.value)
        }
        guard replacementIsLatin, !replacementIsCyrillic else { return false }
        if sourceIsCyrillic { return true }

        // Same script, so the sound has to carry the proof.
        return soundsLikeTheSameName(proposal.source, proposal.replacement)
    }

    private static func isCyrillic(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x0400...0x04FF).contains($0.value) }
    }

    /// Same name, different spelling. Spaces are dropped first so "elevn labs"
    /// can reach "ElevenLabs", and the tolerance scales with length because a
    /// long name survives more mangling than a short one.
    static func soundsLikeTheSameName(_ source: String, _ replacement: String) -> Bool {
        let a = TermFixer.phoneticKey(source.replacingOccurrences(of: " ", with: ""))
        let b = TermFixer.phoneticKey(replacement.replacingOccurrences(of: " ", with: ""))
        guard a.count >= 4, b.count >= 4 else { return false }
        let limit = max(a.count, b.count) >= 8 ? 2 : 1
        return TermFixer.levenshtein(a, b) <= limit
    }

    // MARK: - Merging

    struct MergeResult: Equatable {
        var promoted: [String: String] = [:]
        /// The full candidate a promoted pair graduated from, kept alongside
        /// `promoted` so a caller that wants the sighting count or dates (to
        /// build a review proposal, say) does not have to reconstruct it.
        var promotedCandidates: [String: Candidate] = [:]
        var pending: [String: Candidate] = [:]
    }

    /// Counts sightings by distinct dictation, not by merge call, and promotes
    /// a pair once two different dictations agree on it. A single confused
    /// pass repeating the same sentence twice therefore still cannot promote
    /// on its own - that protection now lives in the sighting dates rather
    /// than in "call `merge` three times".
    static func merge(
        proposals: [Proposal],
        observations: [Observation],
        existing: [String: Candidate],
        now: Date = Date()
    ) -> MergeResult {
        var result = MergeResult()
        var candidates = existing
        let byWord = Dictionary(uniqueKeysWithValues: observations.map { ($0.word, $0) })

        for proposal in proposals {
            guard let observation = byWord[proposal.source],
                  isAcceptable(proposal, observation: observation)
            else { continue }
            // A caller that never populated `dictationDates` (mostly tests
            // written before per-dictation tracking existed) still needs a
            // sighting recorded, so it falls back to one dated `now`.
            let sightingDates = observation.dictationDates.isEmpty ? [now] : observation.dictationDates

            if var candidate = candidates[proposal.source], candidate.replacement == proposal.replacement {
                for date in sightingDates where !candidate.sightings.contains(date) {
                    candidate.sightings.append(date)
                }
                candidate.lastSeen = now
                candidates[proposal.source] = candidate
            } else {
                // A changed target restarts the count: the model disagreeing
                // with itself is the clearest sign it is guessing.
                candidates[proposal.source] = Candidate(
                    replacement: proposal.replacement,
                    sightings: sightingDates,
                    firstSeen: now,
                    lastSeen: now
                )
            }
        }

        for (source, candidate) in candidates {
            if candidate.count >= promotionThreshold {
                result.promoted[source] = candidate.replacement
                result.promotedCandidates[source] = candidate
            } else {
                result.pending[source] = candidate
            }
        }
        return result
    }

    // MARK: - Persistence

    static func loadCandidates() -> [String: Candidate] {
        guard let data = try? Data(contentsOf: candidatesURL),
              let stored = try? JSONDecoder().decode([String: Candidate].self, from: data)
        else {
            return [:]
        }
        return stored
    }

    static func saveCandidates(_ candidates: [String: Candidate]) {
        let url = candidatesURL
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(candidates) {
            try? data.write(to: url)
        }
    }

    static func writeGlossary(adding promoted: [String: String], keeping kept: [String] = []) -> Int {
        guard !promoted.isEmpty || !kept.isEmpty else { return 0 }
        var glossary = TermFixer.loadGlossary()
        var added = 0
        for (source, replacement) in promoted where glossary.aliases[source] == nil {
            glossary.aliases[source] = replacement
            added += 1
        }
        let existingKeep = Set(glossary.keep.map { $0.lowercased() })
        for word in kept where !existingKeep.contains(word) && glossary.aliases[word] == nil {
            glossary.keep.append(word)
            added += 1
        }
        guard added > 0 else { return 0 }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try encoder.encode(glossary)
            try data.write(to: TermFixer.glossaryURL, options: .atomic)
        } catch {
            DebugLogger.shared.log("glossary write failed: \(error.localizedDescription)", source: "Glossary")
            return 0
        }
        return added
    }
}

// MARK: - Running a pass

extension GlossaryTeacher {

    struct PassResult: Equatable {
        var unknownWords: Int = 0
        var proposed: Int = 0
        /// Reached the threshold and became a review proposal this pass - not
        /// written to the glossary yet. `AppDelegate.runGlossaryTeaching()`
        /// still reloads the glossary when this is nonzero, which is now a
        /// harmless no-op reload rather than picking up a real change; the
        /// glossary only actually changes on `GlossaryProposals.accept(_:)`.
        var promoted: Int = 0
        var kept: Int = 0
        var pending: Int = 0
        var styleRules: Int = 0
        var usedLocalFallback = false

        var summary: String {
            let counts = unknownWords == 0
                ? "nothing new to learn"
                : "\(unknownWords) unknown, \(proposed) named, \(promoted) proposed, \(kept) kept, \(pending) waiting, \(styleRules) rules"
            return usedLocalFallback ? "\(counts) - used local Ollama fallback" : counts
        }
    }

    /// One teaching pass: read the recent transcripts, sieve them through the
    /// system dictionary, ask the model about what is left, and merge the
    /// answers into the glossary. Returns a summary for the menu; never throws
    /// into the dictation path because it is never called from it.
    static func runPass(
        corrector: TextCorrector,
        since: Date,
        dictationLanguage: String? = nil,
        now: Date = Date(),
        providerChoice: GlossaryLearningSettings.Choice = .ollama
    ) async -> PassResult {
        var result = PassResult()
        TranscriptLog.prune(now: now)

        let entries = TranscriptLog.entries(since: since, now: now)
        guard !entries.isEmpty else { return result }

        let localProvider = OllamaBrain(
            corrector: corrector,
            model: GlossaryLearningSettings.model(for: .ollama)
        )
        let provider = await GlossaryLearningSettings.answerer(
            for: providerChoice,
            model: GlossaryLearningSettings.model(for: providerChoice),
            ollama: localProvider
        )
        result.usedLocalFallback = providerChoice != .ollama && provider.brainName == localProvider.brainName
        let style = await learnStyleRules(
            corrector: corrector,
            entries: entries,
            provider: provider,
            local: localProvider
        )
        result.styleRules = style.count
        result.usedLocalFallback = result.usedLocalFallback || style.usedLocalFallback

        let glossary = TermFixer.loadGlossary()
        let corpus = entries.map(\.raw).joined(separator: " ")
        let corpusLanguage = LanguageProfile.detect(corpus)
        // The raw side is what the recogniser heard, which is where mangled
        // names live — the corrected side may already have hidden them. Each
        // sentence meets the dictionary of its own language, so a log holding
        // Ukrainian and English together sieves both correctly.
        let observed = observations(
            in: entries.map { DictationText(date: $0.date, text: $0.raw) },
            glossary: glossary,
            checker: SystemSpellChecker(dictationLanguage: dictationLanguage)
        )
        result.unknownWords = observed.count
        guard !observed.isEmpty else { return result }

        let batch = Array(observed.prefix(40))
        let answer: String
        do {
            let response = try await GlossaryLearningSettings.ask(
                prompt(
                    for: batch,
                    knownTerms: glossary.terms,
                    language: LanguageProfile.promptName(for: corpusLanguage).map { "\($0)" } ?? "the user's"
                ),
                selected: provider,
                local: localProvider,
                timeout: 180
            )
            answer = response.text
            result.usedLocalFallback = result.usedLocalFallback || response.usedLocalFallback
        } catch {
            DebugLogger.shared.log("teaching pass failed: \(error.localizedDescription)", source: "Glossary")
            return result
        }

        let proposals = parse(answer)
        result.proposed = proposals.count
        var stored = loadCandidates()

        // Keep-list words are counted in the same file under a prefixed key, so
        // there is one place to look when wondering what the teacher believes.
        // The keep list must not enshrine the neighbouring language: a Russian
        // word heard inside Ukrainian dictation is a recognition slip, not a
        // word to protect forever.
        let foreignLetters: Set<Character>
        switch corpusLanguage {
        case .ukrainian: foreignLetters = LanguageProfile.russianLetters
        case .russian: foreignLetters = LanguageProfile.ukrainianLetters
        default: foreignLetters = []
        }
        let keepWords = Set(parseKeeps(answer))
            .intersection(batch.map(\.word))
            .filter { word in !word.contains(where: { foreignLetters.contains($0) }) }
        var promotedKeeps: [String] = []
        for word in keepWords {
            let key = "keep:\(word)"
            if var candidate = stored[key] {
                candidate.sightings.append(now)
                candidate.lastSeen = now
                stored[key] = candidate
            } else {
                stored[key] = Candidate(replacement: "keep", sightings: [now], firstSeen: now, lastSeen: now)
            }
            // Vouching for a word is far less dangerous than replacing it, so
            // two agreeing passes are enough. This path is unchanged by the
            // per-dictation rework below: the keep list is about the model
            // agreeing with itself across passes, not about how many
            // dictations used the word.
            if (stored[key]?.count ?? 0) >= 2 {
                promotedKeeps.append(word)
                stored.removeValue(forKey: key)
            }
        }
        result.kept = promotedKeeps.count

        let merged = merge(
            proposals: proposals,
            observations: batch,
            existing: stored.filter { !$0.key.hasPrefix("keep:") },
            now: now
        )
        // A candidate reaching the threshold used to be written straight into
        // the glossary here, silently. Measured over two weeks: 13 candidates
        // sat at count 1 and nothing was ever promoted or ever shown to
        // anyone, so nobody could tell the teacher was stuck. Now it becomes a
        // proposal instead - the person decides, and can see what there is to
        // decide on.
        let byWord = Dictionary(uniqueKeysWithValues: batch.map { ($0.word, $0) })
        for (source, replacement) in merged.promoted {
            let sightings = merged.promotedCandidates[source]?.count ?? 0
            let example = byWord[source]?.examples.first ?? ""
            GlossaryProposals.propose(
                alias: source,
                replacement: replacement,
                sightings: sightings,
                example: example,
                now: now
            )
        }
        result.promoted = merged.promoted.count
        result.pending = merged.pending.count
        saveCandidates(merged.pending.merging(
            stored.filter { $0.key.hasPrefix("keep:") },
            uniquingKeysWith: { current, _ in current }
        ))
        if !promotedKeeps.isEmpty {
            // The keep list stays silent on purpose (see the comment above the
            // loop that builds it): protecting a word from correction is a far
            // smaller decision than teaching a new spelling, and it does not
            // change what gets pasted, only what stops getting "fixed".
            _ = writeGlossary(adding: [:], keeping: promotedKeeps)
        }
        DebugLogger.shared.log("teaching pass: \(result.summary)", source: "Glossary")
        return result
    }
}

extension GlossaryTeacher {

    /// The punctuation half of the pass: pairs where only the marks moved are
    /// distilled into a few rules that ride along in every later prompt.
    static func learnStyleRules(
        corrector: TextCorrector,
        entries: [TranscriptLog.Entry],
        minimumPairs: Int = 8,
        provider: PromptAnswering? = nil,
        local: PromptAnswering? = nil
    ) async -> (count: Int, usedLocalFallback: Bool) {
        let pairs = StyleRules.punctuationPairs(from: entries)
        guard pairs.count >= minimumPairs else { return (StyleRules.load().count, false) }
        do {
            let local = local ?? OllamaBrain(corrector: corrector)
            let response = try await GlossaryLearningSettings.ask(
                StyleRules.prompt(for: pairs),
                selected: provider ?? local,
                local: local,
                timeout: 180
            )
            let rules = StyleRules.sanitize(response.text)
            guard !rules.isEmpty else { return (StyleRules.load().count, response.usedLocalFallback) }
            StyleRules.writeLearned(rules)
            DebugLogger.shared.log("style rules learned: \(rules.count)", source: "Glossary")
            return (rules.count, response.usedLocalFallback)
        } catch {
            DebugLogger.shared.log("style rules pass failed: \(error.localizedDescription)", source: "Glossary")
            return (StyleRules.load().count, false)
        }
    }
}

// MARK: - Spell checking

protocol SpellChecking {
    func unknownWords(in text: String) -> [String]
}

/// macOS ships 43 dictionaries. Picking the right one is the whole sieve: run
/// English through the Ukrainian dictionary and 6 of 11 ordinary words come back
/// "unknown", which buried the two real names in noise and taught nothing.
struct SystemSpellChecker: SpellChecking {
    /// nil means "decide from the text itself", which is the normal case: one
    /// log holds Ukrainian and English dictations side by side and each sentence
    /// has to meet its own dictionary.
    var language: String?
    /// The language the user picked in the menu. It is the tiebreaker for Latin
    /// text, which the detector cannot split into English, Polish or German.
    var dictationLanguage: String?

    init(language: String? = nil, dictationLanguage: String? = nil) {
        self.language = language
        self.dictationLanguage = dictationLanguage
    }

    /// Dictionaries this Mac actually has, so an unavailable language falls back
    /// instead of silently checking against whatever NSSpellChecker last used.
    static let available: Set<String> = Set(NSSpellChecker.shared.availableLanguages)

    static func language(for text: String, dictationLanguage: String?) -> String {
        switch LanguageProfile.detect(text) {
        case .ukrainian: return resolve("uk")
        case .russian: return resolve("ru")
        // A neighbour has no dictionary we can name from the text alone, and
        // sieving it through the wrong Slavic one is worse than not sieving.
        case .otherCyrillic: return ""
        case .latin, .unknown:
            // Latin covers a dozen languages the detector does not separate, so
            // the setting the user chose decides, and English is the fallback.
            let tag = (dictationLanguage ?? "en").lowercased()
            return resolve(tag == "auto" ? "en" : tag)
        }
    }

    private static func resolve(_ tag: String) -> String {
        if available.contains(tag) { return tag }
        let base = String(tag.prefix(2))
        if available.contains(base) { return base }
        if let regional = available.first(where: { $0.hasPrefix(base + "_") }) { return regional }
        return "en"
    }

    func unknownWords(in text: String) -> [String] {
        let language = self.language ?? Self.language(for: text, dictationLanguage: dictationLanguage)
        guard !language.isEmpty else { return [] }
        let checker = NSSpellChecker.shared
        let ns = text as NSString
        var words: [String] = []
        var start = 0
        while start < ns.length {
            let range = checker.checkSpelling(
                of: text,
                startingAt: start,
                language: language,
                wrap: false,
                inSpellDocumentWithTag: 0,
                wordCount: nil
            )
            guard range.location != NSNotFound, range.length > 0 else { break }
            words.append(ns.substring(with: range))
            start = range.location + range.length
        }
        return words
    }
}
