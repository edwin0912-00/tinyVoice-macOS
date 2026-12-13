import Foundation

/// Learns a glossary correction from what the owner actually typed after a
/// paste landed - not from the app's own output.
///
/// `GlossaryTeacher` only ever reads `transcripts.jsonl`, which is raw and
/// corrected text the app produced itself. Two weeks of twice-daily passes
/// over that log taught zero new aliases, because nothing in it ever
/// disagrees with the app - a wrong word the app is confident about looks
/// exactly like a right one to a reader that only sees the app's side. A
/// human editing the pasted text a moment later is the disagreement, from
/// the one source that is right by definition, so one sighting is enough.
///
/// Pure and synchronous - no Accessibility call lives here. The caller reads
/// the focused field's live value through the Accessibility API and hands
/// both strings in; this file only ever compares two strings, which is what
/// keeps it testable without a real focused text field.
enum PasteCorrectionLearner {

    /// One thing learned from a single fix.
    enum Candidate: Equatable {
        /// A single pasted word the owner changed to one or two words -
        /// written to `TermFixer.Glossary.aliases[source] = replacement`.
        /// `source` is lowercased, matching every other alias key in the
        /// glossary (`GlossaryTeacher.parse`, `TermFixer.defaultGlossary`).
        case alias(source: String, replacement: String)
        /// The owner changed a word back to what an existing alias's source
        /// used to read - undoing a lesson the glossary already believes.
        /// This goes on the keep list instead of a mirror alias, which would
        /// just flip the word back and forth on every future sighting.
        case keep(String)
    }

    /// A word plus the lowercase form diffing is done on, so the diff itself
    /// never has to care about case, and the original casing survives into
    /// the alias `replacement` untouched.
    private struct Word {
        let text: String
        let normalized: String
    }

    /// Runs of letters and digits only - punctuation and whitespace are
    /// separators and never become part of a token, which is what makes a
    /// trailing comma or a dropped capital invisible to the diff below
    /// instead of a special case inside it.
    private static func tokenize(_ text: String) -> [Word] {
        var words: [Word] = []
        var current = ""
        for scalar in text.unicodeScalars {
            let ch = Character(scalar)
            if ch.isLetter || ch.isNumber {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                words.append(Word(text: current, normalized: current.lowercased()))
                current = ""
            }
        }
        if !current.isEmpty {
            words.append(Word(text: current, normalized: current.lowercased()))
        }
        return words
    }

    /// One contiguous span where `old` and `new` disagree, between two runs
    /// that matched. `oldRange`/`newRange` index into the tokenized word
    /// arrays, not characters.
    private struct DiffBlock {
        let oldRange: Range<Int>
        let newRange: Range<Int>
    }

    /// A difflib-style alignment: the longest common subsequence of
    /// normalized words anchors the match, and everything between two
    /// anchors (or before the first / after the last) is one block that
    /// disagrees. O(n*m) on word counts, which is fine - a paste is a
    /// sentence or two, not a document.
    private static func diffBlocks(old: [Word], new: [Word]) -> [DiffBlock] {
        let n = old.count, m = new.count
        guard n > 0 || m > 0 else { return [] }

        var dp = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
        if n > 0, m > 0 {
            for i in stride(from: n - 1, through: 0, by: -1) {
                for j in stride(from: m - 1, through: 0, by: -1) {
                    if old[i].normalized == new[j].normalized {
                        dp[i][j] = dp[i + 1][j + 1] + 1
                    } else {
                        dp[i][j] = max(dp[i + 1][j], dp[i][j + 1])
                    }
                }
            }
        }

        var matches: [(Int, Int)] = []
        var i = 0, j = 0
        while i < n, j < m {
            if old[i].normalized == new[j].normalized {
                matches.append((i, j))
                i += 1
                j += 1
            } else if dp[i + 1][j] >= dp[i][j + 1] {
                i += 1
            } else {
                j += 1
            }
        }

        var blocks: [DiffBlock] = []
        var oldPos = 0, newPos = 0
        for (mi, mj) in matches {
            if mi > oldPos || mj > newPos {
                blocks.append(DiffBlock(oldRange: oldPos..<mi, newRange: newPos..<mj))
            }
            oldPos = mi + 1
            newPos = mj + 1
        }
        if oldPos < n || newPos < m {
            blocks.append(DiffBlock(oldRange: oldPos..<n, newRange: newPos..<m))
        }
        return blocks
    }

    /// Diffs the text the app pasted against what the owner's fix left in
    /// the field, and returns what should be learned from it.
    ///
    /// - Parameters:
    ///   - pasted: what `TextPaster` last put in the field.
    ///   - fixed: what the field holds now.
    ///   - aliases: the glossary's current aliases (lowercase source ->
    ///     replacement), used only to recognise a revert - the diff itself
    ///     does not need the glossary to find a plain replacement.
    static func diff(pasted: String, fixed: String, aliases: [String: String] = [:]) -> [Candidate] {
        let old = tokenize(pasted)
        let new = tokenize(fixed)
        guard !old.isEmpty || !new.isEmpty else { return [] }

        var candidates: [Candidate] = []
        for block in diffBlocks(old: old, new: new) {
            let oldWords = old[block.oldRange]
            let newWords = new[block.newRange]
            // Only a clean one-word swap is unambiguous enough to learn from
            // without a person reviewing it - the same reasoning
            // `GlossaryTeacher.isAcceptable` applies to a model's guess.
            // "one word -> one or two words" per the brief: a single
            // replaced word growing into two (a first and last name, a
            // product and its variant) is still one clear correction: a
            // three-or-more-word new side, or more than one old word, is not.
            guard oldWords.count == 1, (1...2).contains(newWords.count) else { continue }

            let oldWord = oldWords[oldWords.startIndex]
            let newText = newWords.map(\.text).joined(separator: " ")

            if newWords.count == 1 {
                let newWord = newWords[newWords.startIndex]
                // A revert: the glossary already turns `newWord` into
                // `oldWord` (case-insensitively), and the owner just typed
                // `newWord` back over the paste. Teaching a mirror alias
                // (`oldWord` -> `newWord`) here would fight the existing one
                // forever; the honest lesson is "leave this word alone".
                if let existingReplacement = aliases[newWord.normalized],
                   existingReplacement.lowercased() == oldWord.normalized {
                    candidates.append(.keep(newWord.normalized))
                    continue
                }
            }

            candidates.append(.alias(source: oldWord.normalized, replacement: newText))
        }
        return candidates
    }
}
