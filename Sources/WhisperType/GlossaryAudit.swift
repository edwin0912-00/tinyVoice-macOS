import Foundation

/// Reads the glossary back.
///
/// The teaching pass only ever looks at words the glossary does not know yet, so
/// by construction it can never notice that something already inside it is wrong,
/// dead or contradictory. This is the other direction: everything that is already
/// stored, checked against how it actually behaves on real dictation.
///
/// It deletes almost nothing. Entries the user or the teacher added are reported
/// for review; only contradictions that cannot be right either way are repaired.
enum GlossaryAudit {

    struct Finding: Equatable {
        enum Kind: String {
            /// Never fired on any recent dictation.
            case dead
            /// Both replaced and protected, or replaced by itself.
            case conflict
            /// Two entries collapse onto one sound and disagree.
            case duplicate
            /// The model does not believe this is a real name.
            case suspicious
        }

        var kind: Kind
        var word: String
        var detail: String
    }

    struct Result: Equatable {
        var findings: [Finding] = []
        var repaired: [String] = []

        var summary: String {
            findings.isEmpty && repaired.isEmpty
                ? "glossary is clean"
                : "\(findings.count) to review, \(repaired.count) repaired"
        }
    }

    static var reviewURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AED Whisper", isDirectory: true)
            .appendingPathComponent("glossary-review.md")
    }

    // MARK: - Deterministic checks

    /// How often each alias actually fired. An alias that never fires is not
    /// free: every term takes part in phonetic matching, so dead weight raises
    /// the chance of a wrong hit.
    static func usageCounts(aliases: [String: String], in texts: [String]) -> [String: Int] {
        var counts: [String: Int] = [:]
        let words = texts.flatMap { text in
            text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        }
        var histogram: [String: Int] = [:]
        for word in words { histogram[word, default: 0] += 1 }
        for source in aliases.keys {
            counts[source] = histogram[source.lowercased()] ?? 0
        }
        return counts
    }

    /// Contradictions that cannot be right whichever way they are read. These are
    /// the only entries the audit repairs by itself.
    static func contradictions(in glossary: TermFixer.Glossary) -> [Finding] {
        var findings: [Finding] = []
        let kept = Set(glossary.keep.map { $0.lowercased() })

        for (source, replacement) in glossary.aliases {
            let lowerSource = source.lowercased()
            if kept.contains(lowerSource) {
                findings.append(Finding(
                    kind: .conflict,
                    word: source,
                    detail: "both replaced by \(replacement) and on the keep list"
                ))
                continue
            }
            if lowerSource == replacement.lowercased() {
                findings.append(Finding(
                    kind: .conflict,
                    word: source,
                    detail: "replaces itself"
                ))
            }
        }
        return findings.sorted { $0.word < $1.word }
    }

    /// Terms whose phonetic keys collide: dictation cannot tell them apart, so
    /// whichever matches first wins and the other silently never applies.
    static func duplicates(in glossary: TermFixer.Glossary) -> [Finding] {
        var byKey: [String: [String]] = [:]
        for term in glossary.terms {
            let key = TermFixer.phoneticKey(term)
            guard key.count >= TermFixer.minimumFuzzyKeyLength else { continue }
            byKey[key, default: []].append(term)
        }
        return byKey
            .filter { $0.value.count > 1 }
            .map { Finding(kind: .duplicate, word: $0.value.joined(separator: ", "), detail: "same sound") }
            .sorted { $0.word < $1.word }
    }

    static func deadEntries(counts: [String: Int], aliases: [String: String]) -> [Finding] {
        counts
            .filter { $0.value == 0 }
            .map { entry in
                Finding(
                    kind: .dead,
                    word: entry.key,
                    detail: "never heard; would write \(aliases[entry.key] ?? "?")"
                )
            }
            .sorted { $0.word < $1.word }
    }

    /// Applies only the contradictions. Keep wins over replace, because a word
    /// declared correct as dictated is a statement about the language; a self
    /// replacement is a no-op that only costs matching time.
    static func repair(
        _ glossary: TermFixer.Glossary,
        findings: [Finding]
    ) -> (glossary: TermFixer.Glossary, applied: [Finding]) {
        var repaired = glossary
        var applied: [Finding] = []
        for finding in findings where finding.kind == .conflict {
            if repaired.aliases.removeValue(forKey: finding.word) != nil {
                applied.append(finding)
            }
        }
        return (repaired, applied)
    }

    // MARK: - Asking the model

    static func prompt(for aliases: [String: String], counts: [String: Int]) -> String {
        let rows = aliases
            .sorted { $0.key < $1.key }
            .map { "- \($0.key) => \($0.value) (heard \(counts[$0.key] ?? 0)x)" }
            .joined(separator: "\n")
        return """
        This is a dictation glossary. Each line replaces a misheard Ukrainian word with the canonical spelling of a real product, brand or technical name.

        \(rows)

        List only the lines that look wrong: the replacement is not a real name, or the misheard word is an ordinary Ukrainian word that should never be replaced.
        One per line, in the form:
        word => why it is wrong, in five words
        Say nothing about the lines that are fine. If every line looks right, output nothing.
        """
    }

    static func parseSuspicious(_ response: String, known: Set<String>) -> [Finding] {
        response.split(separator: "\n").compactMap { line in
            let parts = line.components(separatedBy: "=>")
            guard parts.count == 2 else { return nil }
            let word = parts[0]
                .trimmingCharacters(in: CharacterSet(charactersIn: " \t-*"))
                .lowercased()
            guard known.contains(word) else { return nil }
            return Finding(
                kind: .suspicious,
                word: word,
                detail: parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
    }

    // MARK: - Report

    static func writeReport(_ result: Result, now: Date = Date()) {
        let stamp = ISO8601DateFormatter().string(from: now)
        var body = "# Glossary review \(stamp)\n\n"
        if result.repaired.isEmpty {
            body += "Nothing was changed automatically.\n\n"
        } else {
            body += "## Repaired\n" + result.repaired.map { "- \($0)\n" }.joined() + "\n"
        }
        if result.findings.isEmpty {
            body += "No entries need review.\n"
        } else {
            body += "## For your review\n"
            body += "Edit the glossary yourself; nothing here was removed.\n\n"
            for kind in [Finding.Kind.suspicious, .conflict, .duplicate, .dead] {
                let group = result.findings.filter { $0.kind == kind }
                guard !group.isEmpty else { continue }
                body += "### \(kind.rawValue)\n"
                body += group.map { "- \($0.word): \($0.detail)\n" }.joined()
                body += "\n"
            }
        }
        try? FileManager.default.createDirectory(
            at: reviewURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? Data(body.utf8).write(to: reviewURL)
    }
}

// MARK: - Running a review

extension GlossaryAudit {

    /// One review pass. Deterministic checks always run; the model is asked only
    /// when there is something to ask about and it is reachable.
    static func runPass(
        corrector: TextCorrector,
        since: Date,
        now: Date = Date()
    ) async -> Result {
        var result = Result()
        let glossary = TermFixer.loadGlossary()
        guard !glossary.aliases.isEmpty || !glossary.terms.isEmpty else { return result }

        let texts = TranscriptLog.entries(since: since, now: now).map(\.raw)
        let counts = usageCounts(aliases: glossary.aliases, in: texts)

        var findings = contradictions(in: glossary)
        findings += duplicates(in: glossary)
        if !texts.isEmpty {
            findings += deadEntries(counts: counts, aliases: glossary.aliases)
        }

        let (repairedGlossary, applied) = repair(glossary, findings: findings)
        if !applied.isEmpty {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(repairedGlossary) {
                try? data.write(to: TermFixer.glossaryURL)
            }
        }

        if !repairedGlossary.aliases.isEmpty,
           let answer = try? await corrector.ask(prompt(for: repairedGlossary.aliases, counts: counts)) {
            findings += parseSuspicious(
                answer,
                known: Set(repairedGlossary.aliases.keys.map { $0.lowercased() })
            )
        }

        // A contradiction that was repaired belongs in the repaired list, not in
        // the list of things the user still has to look at.
        result.findings = findings.filter { !applied.contains($0) }
        result.repaired = applied.map { "removed alias \($0.word): \($0.detail)" }
        writeReport(result, now: now)
        DebugLogger.shared.log("glossary review: \(result.summary)", source: "Glossary")
        return result
    }
}
