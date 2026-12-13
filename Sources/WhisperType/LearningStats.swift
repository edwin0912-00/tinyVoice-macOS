import Foundation

/// What the app has actually learned, in numbers the menu can show.
///
/// The teaching pass reports what it did on its last run; this is the standing
/// picture: how much was dictated today, how big the glossary is, and how much
/// is still waiting for a third confirmation.
struct LearningStats: Equatable {
    var dictationsToday = 0
    var wordsToday = 0
    var dictationsWeek = 0
    var aliases = 0
    var keptWords = 0
    var pendingPairs = 0
    var pendingKeeps = 0
    var styleRules = 0

    /// One line for the top level: the two numbers that change daily.
    var headline: String {
        dictationsToday == 0
            ? "nothing dictated today"
            : "\(dictationsToday) dictations today, \(wordsToday) words"
    }

    /// The detail lines, in the order they are worth reading.
    var lines: [String] {
        [
            "Today: \(dictationsToday) dictations, \(wordsToday) words",
            "This week: \(dictationsWeek) dictations",
            "Glossary: \(aliases) replacements, \(keptWords) protected",
            "Waiting: \(pendingPairs) pairs, \(pendingKeeps) protected words",
            "Style rules: \(styleRules)"
        ]
    }

    static func make(
        entries: [TranscriptLog.Entry],
        glossary: TermFixer.Glossary,
        candidates: [String: GlossaryTeacher.Candidate],
        styleRules: [String],
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> LearningStats {
        var stats = LearningStats()
        let weekAgo = now.addingTimeInterval(-7 * 24 * 3600)

        for entry in entries {
            if entry.date >= weekAgo { stats.dictationsWeek += 1 }
            guard calendar.isDate(entry.date, inSameDayAs: now) else { continue }
            stats.dictationsToday += 1
            stats.wordsToday += entry.corrected
                .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                .count
        }

        stats.aliases = glossary.aliases.count
        stats.keptWords = glossary.keep.count
        stats.pendingPairs = candidates.keys.filter { !$0.hasPrefix("keep:") }.count
        stats.pendingKeeps = candidates.keys.filter { $0.hasPrefix("keep:") }.count
        stats.styleRules = styleRules.count
        return stats
    }

    /// Reads everything off disk. Cheap enough for a menu: a few kilobytes of
    /// JSON and a fourteen-day transcript file.
    static func current(now: Date = Date()) -> LearningStats {
        make(
            entries: TranscriptLog.entries(since: now.addingTimeInterval(-14 * 24 * 3600), now: now),
            glossary: TermFixer.loadGlossary(),
            candidates: GlossaryTeacher.loadCandidates(),
            styleRules: StyleRules.load(),
            now: now
        )
    }
}
