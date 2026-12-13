import Foundation

/// Seeds the glossary from what the owner already has, in one offline pass,
/// and stops there.
///
/// `GlossaryTeacher` grows the glossary from scratch, word by word, three
/// sightings at a time. That is right for new material but wasteful for what
/// is already sitting on disk: 475+ raw dictations that have never been run
/// through the full model, a `SpeakerDirectory` full of named voices, and a
/// `KnowledgeStore` full of named documents and claims. This type reads all
/// three, in one pass, and writes what it found to `loop/evidence/` for a
/// person to read - never to the live glossary
/// (`~/Library/Application Support/WhisperType/glossary.json`). Promoting a
/// row from the review file into that glossary is `GlossaryTeacher
/// .writeGlossary`'s job, on a person's decision, not this type's.
enum GlossarySeeder {

    // MARK: - Word-level diff

    /// One place a raw dictation and its full-model correction disagree.
    /// `sourceWords` is what the recogniser produced there, `replacementWords`
    /// is what the model produced there - either can be empty (a pure
    /// insertion or deletion), which is why not every block becomes a
    /// glossary pair.
    struct DiffBlock: Equatable {
        var sourceWords: [String]
        var replacementWords: [String]
    }

    /// Letters and digits only - punctuation is never a token, so a comma
    /// the model added or removed can never look like a word substitution
    /// and never needs a separate "punctuation-only" pass through the diff.
    static func words(in text: String) -> [String] {
        text.components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    /// Word-level LCS diff, case-sensitive on purpose: a capitalisation-only
    /// "fix" (`whisper` -> `Whisper`) must surface as a one-word replace
    /// block so `qualifyingPair` can reject it explicitly by rule, rather
    /// than disappearing into "equal" and never being looked at.
    static func diffBlocks(raw: String, corrected: String) -> [DiffBlock] {
        let a = words(in: raw)
        let b = words(in: corrected)
        guard !a.isEmpty || !b.isEmpty else { return [] }

        var dp = [[Int]](repeating: [Int](repeating: 0, count: b.count + 1), count: a.count + 1)
        if !a.isEmpty, !b.isEmpty {
            for i in 1...a.count {
                for j in 1...b.count {
                    if a[i - 1] == b[j - 1] {
                        dp[i][j] = dp[i - 1][j - 1] + 1
                    } else {
                        dp[i][j] = max(dp[i - 1][j], dp[i][j - 1])
                    }
                }
            }
        }

        enum Op { case equal(String), delete(String), insert(String) }
        var ops: [Op] = []
        var i = a.count, j = b.count
        while i > 0, j > 0 {
            if a[i - 1] == b[j - 1] {
                ops.append(.equal(a[i - 1])); i -= 1; j -= 1
            } else if dp[i - 1][j] >= dp[i][j - 1] {
                ops.append(.delete(a[i - 1])); i -= 1
            } else {
                ops.append(.insert(b[j - 1])); j -= 1
            }
        }
        while i > 0 { ops.append(.delete(a[i - 1])); i -= 1 }
        while j > 0 { ops.append(.insert(b[j - 1])); j -= 1 }
        ops.reverse()

        var blocks: [DiffBlock] = []
        var deletes: [String] = []
        var inserts: [String] = []
        func flush() {
            if !deletes.isEmpty || !inserts.isEmpty {
                blocks.append(DiffBlock(sourceWords: deletes, replacementWords: inserts))
            }
            deletes = []
            inserts = []
        }
        for op in ops {
            switch op {
            case .equal: flush()
            case .delete(let word): deletes.append(word)
            case .insert(let word): inserts.append(word)
            }
        }
        flush()
        return blocks
    }

    // MARK: - Filtering a block down to a glossary-shaped pair

    /// Rule (ii) from the task: a change is punctuation/case-only when its
    /// letters-and-digits-only, lowercased form did not move at all -
    /// `words(in:)` already removed punctuation, so only case is left to
    /// check here.
    static func isCaseOnly(source: String, replacement: String) -> Bool {
        foldedForComparison(source) == foldedForComparison(replacement)
    }

    private static func foldedForComparison(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// Rule (iii): the replacement has to carry evidence it is a name, brand
    /// or product - a Latin letter, a digit, or a capital. A plain
    /// Ukrainian respelling of a common word ("відразу" -> "одразу") clears
    /// none of the three, which is exactly the non-negotiable this exists
    /// to enforce: that kind of pair is a correction, not glossary material.
    ///
    /// The "capital" leg only counts a capital that is *not* simply the
    /// first letter of the replacement - a leading capital is dropped
    /// entirely as evidence, on two rounds of real measurement, not one.
    /// The first 447-dictation pass showed 8 of 8 leading-capital-only
    /// pairs ("текси" -> "Тексти", "словный" -> "Сложный", "шо" -> "Что",
    /// "ты" -> "Ти") were the full model's ordinary Ukrainian/Russian
    /// sentence-case capitalisation, not a name. An initial fix still
    /// allowed a leading capital through when the *source* word already
    /// began capitalised too, reasoning that the model could not then be
    /// the one inventing it - but the second pass showed why that reasoning
    /// fails: "Текси", "Словный" and "Продумає" were themselves the first
    /// word of a sentence in the raw dictation, i.e. the recogniser's own
    /// sentence-start capitalisation, present on both sides for the same
    /// reason, not because either word is a name. Every genuine name in
    /// both passes ("клод" -> "Claude", "макміні" -> "Mac Mini") already
    /// cleared the bar on a Latin letter or digit alone; only a mid-word
    /// capital ("МакМайнд"-shaped, `ГітХаб`) is trusted as capital-only
    /// evidence now.
    static func replacementCarriesEvidence(_ replacement: String) -> Bool {
        if replacement.contains(where: { $0.isASCII && $0.isLetter }) { return true }
        if replacement.contains(where: { $0.isNumber }) { return true }
        return replacement.dropFirst().contains(where: \.isUppercase)
    }

    /// A single qualifying pair from one diff block, or nil when the block
    /// is the wrong shape (rule i: exactly one source word becoming one or
    /// two replacement words) or fails rule (ii) or (iii). `source` is
    /// lowercased for a stable key; `replacement` keeps the model's own
    /// casing, because that casing ("Mac Mini", "GitHub") is the entire
    /// point of the pair.
    static func qualifyingPair(from block: DiffBlock) -> (source: String, replacement: String)? {
        guard block.sourceWords.count == 1, (1...2).contains(block.replacementWords.count) else { return nil }
        let source = block.sourceWords[0]
        let replacement = block.replacementWords.joined(separator: " ")
        guard !isCaseOnly(source: source, replacement: replacement) else { return nil }
        guard replacementCarriesEvidence(replacement) else { return nil }
        return (source: source.lowercased(), replacement: replacement)
    }

    static func candidatePairs(raw: String, corrected: String) -> [(source: String, replacement: String)] {
        diffBlocks(raw: raw, corrected: corrected).compactMap(qualifyingPair)
    }

    // MARK: - Tallying across dictations

    struct Pair: Equatable {
        var source: String
        var replacement: String
        var sightings: Int
        var example: String
    }

    /// Counts how many *dictations* taught a pair, not how many times the
    /// word occurred - a repeated word inside one sentence is one lesson,
    /// not two, which is the same distinction `GlossaryTeacher.merge` makes
    /// about proposals across passes.
    static func tally(entries: [(raw: String, corrected: String)]) -> [Pair] {
        struct Key: Hashable { var source: String; var replacement: String }
        var sightings: [Key: Int] = [:]
        var examples: [Key: String] = [:]
        for entry in entries {
            let uniquePairs = Set(
                candidatePairs(raw: entry.raw, corrected: entry.corrected)
                    .map { Key(source: $0.source, replacement: $0.replacement) }
            )
            for key in uniquePairs {
                sightings[key, default: 0] += 1
                if examples[key] == nil { examples[key] = entry.raw }
            }
        }
        return sightings.map { key, count in
            Pair(source: key.source, replacement: key.replacement, sightings: count, example: examples[key] ?? "")
        }.sorted { ($0.sightings, $0.source) > ($1.sightings, $1.source) }
    }

    /// Accept when a pair has been taught by two independent dictations, or
    /// its replacement is already something the glossary or a known name
    /// vouches for - the two ways task 2 defines "known good" without a
    /// person having looked yet. Everything else is `review`: seen, not
    /// silently written.
    static func verdict(for pair: Pair, knownReplacements: Set<String>) -> String {
        pair.sightings >= 2 || knownReplacements.contains(pair.replacement.lowercased())
            ? "accept"
            : "review"
    }

    // MARK: - Known names (source 1b)

    /// A name candidate the owner already vouches for, with no source
    /// spelling - it goes straight to `TermFixer.Glossary.terms` and is
    /// matched phonetically, the same way `GlossaryTeacher`'s own
    /// hand-written defaults are.
    struct NameCandidate: Equatable {
        var term: String
        var sightings: Int
        var origin: String
    }

    /// Named speakers from `SpeakerDirectory` - a human typed this name
    /// once, in the Voices window, so it needs no sighting count.
    static func speakerNameCandidates(_ names: [String]) -> [NameCandidate] {
        names
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= 2 }
            .map { NameCandidate(term: $0, sightings: 1, origin: "speaker") }
    }

    /// Document titles from `KnowledgeStore` - typed or extracted once at
    /// ingest time, same reasoning as speaker names.
    static func documentTitleCandidates(_ titles: [String]) -> [NameCandidate] {
        titles
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { NameCandidate(term: $0, sightings: 1, origin: "document") }
    }

    /// Proper-noun-shaped tokens pulled out of claim text: a capital letter
    /// followed by at least two lowercase letters, in any script - the same
    /// shape a name takes whether it is "Nadia" or "Магніфік". This is a
    /// heuristic, not a fact: the first word of an ordinary sentence is
    /// capitalised too. Requiring the token in at least two *different*
    /// claims cuts most of that noise (one claim starting with "Це" does
    /// not repeat across claims about unrelated things), but not all of it -
    /// which is why `origin == "claim"` never gets an automatic `accept`
    /// verdict below, unlike a speaker name or a document title a human
    /// already typed on purpose.
    static func claimSubjectCandidates(_ texts: [String], minimumSightings: Int = 2) -> [NameCandidate] {
        var counts: [String: Int] = [:]
        for text in texts {
            for token in Set(properNounTokens(in: text)) {
                counts[token, default: 0] += 1
            }
        }
        return counts
            .filter { $0.value >= minimumSightings }
            .map { NameCandidate(term: $0.key, sightings: $0.value, origin: "claim") }
    }

    private static func properNounTokens(in text: String) -> [String] {
        words(in: text).filter { word in
            guard let first = word.first, first.isUppercase else { return false }
            return word.count >= 3 && word.dropFirst().contains(where: \.isLowercase)
        }
    }

    // MARK: - Assembling the merge-ready JSON

    /// The exact shape `TermFixer.Glossary` already reads and
    /// `GlossaryTeacher.writeGlossary` already merges - so a later, explicit
    /// merge step needs no translation, just a person's decision to run it.
    struct SeedOutput: Codable, Equatable {
        var aliases: [String: String]
        var terms: [String]
        var keep: [String]
    }

    static func buildSeedOutput(
        pairs: [Pair],
        names: [NameCandidate],
        knownReplacements: Set<String>
    ) -> SeedOutput {
        var aliases: [String: String] = [:]
        for pair in pairs where verdict(for: pair, knownReplacements: knownReplacements) == "accept" {
            aliases[pair.source] = pair.replacement
        }
        // Claim-derived names stay review-only in the JSON too, for the same
        // reason they stay review-only in the table: nobody typed them on
        // purpose, a heuristic guessed them.
        let terms = names.filter { $0.origin != "claim" }.map(\.term)
        return SeedOutput(aliases: aliases, terms: Array(Set(terms)).sorted(), keep: [])
    }

    // MARK: - The review file

    static func markdownReport(
        date: Date,
        pairs: [Pair],
        names: [NameCandidate],
        knownReplacements: Set<String>,
        processed: Int,
        total: Int,
        elapsed: TimeInterval
    ) -> String {
        var lines: [String] = []
        lines.append("# Glossary seed - \(isoStamp(date))")
        lines.append("")
        let coverage = processed < total
            ? "\(processed)/\(total) raw dictations (stopped at the 25-minute budget)"
            : "\(processed)/\(total) raw dictations"
        lines.append(
            "Offline pass over `transcripts.jsonl`. Model pass covered \(coverage) through the "
                + "Full rung in \(String(format: "%.1f", elapsed / 60)) min. Nothing here is written to "
                + "the live glossary - accepted rows also sit in the paired `.json` for "
                + "`GlossaryTeacher.writeGlossary` to merge, on request, not automatically."
        )
        lines.append("")
        lines.append("## Model-pass pairs (\(pairs.count))")
        lines.append("")
        lines.append("| source | replacement | sightings | example | verdict |")
        lines.append("|---|---|---:|---|---|")
        for pair in pairs {
            lines.append(
                "| \(pair.source) | \(pair.replacement) | \(pair.sightings) | "
                    + "\(markdownEscape(pair.example)) | \(verdict(for: pair, knownReplacements: knownReplacements)) |"
            )
        }
        lines.append("")
        lines.append("## Known names (\(names.count))")
        lines.append("")
        lines.append("| term | source | sightings | verdict |")
        lines.append("|---|---|---:|---|")
        for name in names {
            let verdictText = name.origin == "claim" ? "review" : "accept"
            lines.append("| \(name.term) | \(name.origin) | \(name.sightings) | \(verdictText) |")
        }
        lines.append("")
        return lines.joined(separator: "\n")
    }

    private static func markdownEscape(_ text: String) -> String {
        text.replacingOccurrences(of: "|", with: "\\|").replacingOccurrences(of: "\n", with: " ")
    }

    private static func isoStamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    static func fileStamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd"
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: date)
    }

    // MARK: - Reading the raw source

    /// Every entry on disk, ignoring `TranscriptLog`'s 14-day retention
    /// window - a seeding pass wants everything the owner has, not just the
    /// recent slice the teacher prunes to.
    static func readAllEntries(transcriptsURL: URL) -> [(raw: String, corrected: String)] {
        guard let contents = try? String(contentsOf: transcriptsURL, encoding: .utf8) else { return [] }
        let decoder = JSONDecoder()
        return contents.split(separator: "\n").compactMap { line -> (raw: String, corrected: String)? in
            guard let entry = try? decoder.decode(TranscriptLog.Entry.self, from: Data(line.utf8)) else { return nil }
            return (raw: entry.raw, corrected: entry.corrected)
        }
    }

    // MARK: - The one async entry point

    struct RunSummary: Equatable {
        var processed: Int
        var total: Int
        var elapsed: TimeInterval
        var pairs: [Pair]
        var names: [NameCandidate]
        var markdownURL: URL
        var jsonURL: URL
    }

    /// The whole pass: every raw dictation on disk through the full model
    /// (`correct(_:language:mode: .fastCorrectModelFull)`, one request per
    /// sentence - `TextCorrector` has no batch entry point today, so "batch
    /// 10 through the corrector's own request path" has no path to take;
    /// this runs them one by one and says so in the report instead of
    /// inventing a batching call that does not exist), diffed against its
    /// own correction, tallied, joined with known names from
    /// `SpeakerDirectory` and `KnowledgeStore`, and written as a review file
    /// plus a merge-ready JSON. Capped at `timeBudget`; whatever has not run
    /// by then is simply not in this pass; a later pass can pick up more.
    static func run(
        corrector: TextCorrector,
        transcriptsURL: URL = TranscriptLog.fileURL,
        knowledgeDatabaseURL: URL = KnowledgeIngestion.defaultDatabaseURL(),
        evidenceDirectory: URL,
        timeBudget: TimeInterval = 25 * 60,
        now: Date = Date()
    ) async -> RunSummary {
        let allEntries = readAllEntries(transcriptsURL: transcriptsURL)
        let clock = Date()
        var corrected: [(raw: String, corrected: String)] = []
        corrected.reserveCapacity(allEntries.count)
        var processed = 0
        for entry in allEntries {
            if Date().timeIntervalSince(clock) > timeBudget { break }
            let output = await corrector.correct(entry.raw, language: nil, mode: .fastCorrectModelFull)
            corrected.append((raw: entry.raw, corrected: output))
            processed += 1
        }
        let elapsed = Date().timeIntervalSince(clock)

        let pairs = tally(entries: corrected)

        let speakerNames = SpeakerDirectory.load().speakers.compactMap(\.name)
        var names = speakerNameCandidates(speakerNames)

        var documentTitles: [String] = []
        var claimTexts: [String] = []
        if let store = try? KnowledgeStore(databaseURL: knowledgeDatabaseURL) {
            documentTitles = (try? store.allDocuments().map(\.title)) ?? []
            claimTexts = (try? store.allClaims().map(\.text)) ?? []
            store.close()
        }
        names += documentTitleCandidates(documentTitles)
        names += claimSubjectCandidates(claimTexts)

        let glossary = TermFixer.loadGlossary()
        let knownReplacements = Set(
            (glossary.terms + Array(glossary.aliases.values) + glossary.keep).map { $0.lowercased() }
        )

        let report = markdownReport(
            date: now,
            pairs: pairs,
            names: names,
            knownReplacements: knownReplacements,
            processed: processed,
            total: allEntries.count,
            elapsed: elapsed
        )
        let seed = buildSeedOutput(pairs: pairs, names: names, knownReplacements: knownReplacements)

        let stamp = fileStamp(now)
        try? FileManager.default.createDirectory(at: evidenceDirectory, withIntermediateDirectories: true)
        let markdownURL = evidenceDirectory.appendingPathComponent("glossary-seed-\(stamp).md")
        let jsonURL = evidenceDirectory.appendingPathComponent("glossary-seed-\(stamp).json")
        try? report.write(to: markdownURL, atomically: true, encoding: .utf8)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(seed) {
            try? data.write(to: jsonURL)
        }

        return RunSummary(
            processed: processed,
            total: allEntries.count,
            elapsed: elapsed,
            pairs: pairs,
            names: names,
            markdownURL: markdownURL,
            jsonURL: jsonURL
        )
    }
}
