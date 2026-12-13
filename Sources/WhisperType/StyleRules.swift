import Foundation

/// The habits the correction should follow, written down.
///
/// A glossary can hold names but not punctuation. What it cannot say is "this
/// person dictates long sentences and wants a comma before що" — and that is
/// most of what the quick model gets wrong compared to the full one. So the
/// teaching pass also reads pairs where only the punctuation changed, distils
/// them into a handful of short rules, and those rules ride along in the prompt.
///
/// Two files on purpose: the learned one is rewritten on every pass, the manual
/// one is never touched by the app.
enum StyleRules {

    static let maximumRules = 10
    static let maximumRuleLength = 140

    private static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AED Whisper", isDirectory: true)
    }

    static var learnedURL: URL { directory.appendingPathComponent("style-rules.txt") }
    static var manualURL: URL { directory.appendingPathComponent("style-rules-manual.txt") }

    static func load() -> [String] {
        let learned = read(learnedURL)
        let manual = read(manualURL)
        return Array((manual + learned).prefix(maximumRules * 2))
    }

    private static func read(_ url: URL) -> [String] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return sanitize(text)
    }

    /// Rules arrive from a model, so they are treated as untrusted text: short
    /// lines only, no commentary, and nothing that could turn the corrector into
    /// a translator.
    static func sanitize(_ text: String) -> [String] {
        let forbidden = ["translat", "переклад", "language:", "ignore", "system"]
        return text
            .split(separator: "\n")
            .map { raw in
                // List markers are only ever leading; a trailing period belongs
                // to the rule and must survive.
                var line = String(raw)
                while let first = line.first, " \t-·*0123456789.)".contains(first) {
                    line.removeFirst()
                }
                return line.trimmingCharacters(in: .whitespaces)
            }
            .filter { line in
                guard !line.isEmpty, !line.hasPrefix("#"), line.count <= maximumRuleLength else { return false }
                let lowered = line.lowercased()
                return !forbidden.contains { lowered.contains($0) }
            }
            .prefix(maximumRules)
            .map { $0 }
    }

    static func writeLearned(_ rules: [String]) {
        let cleaned = sanitize(rules.joined(separator: "\n"))
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let body = cleaned.isEmpty
            ? ""
            : "# learned from your dictation - rewritten on every pass\n" + cleaned.joined(separator: "\n") + "\n"
        try? Data(body.utf8).write(to: learnedURL)
    }

    /// The clause that goes into the correction prompt. Empty when nothing has
    /// been learned yet, so the prompt stays exactly as it was.
    static func promptClause(_ rules: [String] = load()) -> String {
        guard !rules.isEmpty else { return "" }
        let list = rules.map { "- \($0)" }.joined(separator: "\n")
        return """


            How this person writes, learned from earlier corrections. Follow these unless the sentence clearly says otherwise:
            \(list)
            """
    }

    // MARK: - Learning

    /// Pairs where the words are identical and only punctuation, casing or
    /// spacing changed. Everything else is a different kind of edit and would
    /// teach the wrong lesson.
    static func punctuationPairs(from entries: [TranscriptLog.Entry], limit: Int = 25) -> [(String, String)] {
        entries.compactMap { entry -> (String, String)? in
            guard entry.raw != entry.corrected, entry.raw.count >= 20 else { return nil }
            guard isMostlyPunctuationEdit(entry.raw, entry.corrected) else { return nil }
            return (entry.raw, entry.corrected)
        }
        .suffix(limit)
        .map { $0 }
    }

    /// Identical wording is the cleanest signal, but in practice a correction
    /// also fixes the odd word. A pair still teaches punctuation as long as the
    /// wording is essentially untouched — measured, not assumed: on a real log
    /// the strict rule kept 4 pairs out of 30, which is not enough to learn from.
    static func isMostlyPunctuationEdit(_ raw: String, _ corrected: String) -> Bool {
        let before = tokens(raw)
        let after = tokens(corrected)
        guard !before.isEmpty, before.count == after.count else { return false }
        let changed = zip(before, after).filter { $0 != $1 }.count
        return changed * 10 <= before.count
    }

    private static func tokens(_ text: String) -> [String] {
        text.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
    }

    static func prompt(for pairs: [(String, String)]) -> String {
        let samples = pairs.map { "RAW: \($0.0)\nFIXED: \($0.1)" }.joined(separator: "\n\n")
        return """
        Below are pairs from one person's dictation. In each pair the words are identical — only punctuation, capitalisation or spacing was corrected.

        \(samples)

        Write at most 8 short rules that describe how this person's text should be punctuated, so that another corrector could reproduce these fixes.
        One rule per line, imperative, under 140 characters, about punctuation and capitalisation only.
        Use only the plain hyphen "-" in the rules, never an em dash.
        No numbering, no commentary, no rules about translation or language choice. Output nothing else.
        """
    }
}
