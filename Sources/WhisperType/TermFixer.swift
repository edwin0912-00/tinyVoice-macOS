import Foundation

/// Deterministic dictation glossary: repairs garbled proper nouns before (and
/// independently of) the LLM correction stage. Pure string work, sub-millisecond,
/// so it also runs on the offline path when Ollama is unreachable.
final class TermFixer {

    struct Glossary: Codable {
        /// Canonical spellings matched phonetically ("візпер" → "Whisper").
        var terms: [String]
        /// Exact lowercase aliases for forms too short or too mangled for
        /// phonetic matching ("гму" → "LLM").
        var aliases: [String: String]
        /// Words that are correct exactly as dictated. The system dictionary
        /// does not know them — "ноч", "глов", personal slang — so both the
        /// glossary and the model must be told to leave them alone, or the model
        /// helpfully "fixes" them into ordinary Ukrainian.
        var keep: [String]

        init(terms: [String], aliases: [String: String], keep: [String] = []) {
            self.terms = terms
            self.aliases = aliases
            self.keep = keep
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            terms = try container.decode([String].self, forKey: .terms)
            aliases = try container.decode([String: String].self, forKey: .aliases)
            // Absent in glossaries written before the keep list existed.
            keep = try container.decodeIfPresent([String].self, forKey: .keep) ?? []
        }
    }

    /// Fuzzy matching is only safe on long keys. Anything shorter collides with
    /// ordinary speech — "нема" sits one edit from "Gemma", "шрифт" from "Swift" —
    /// so short names are repaired through explicit aliases instead.
    /// Six. It went to five on 4 September so that GitHub's five-character
    /// key could be matched fuzzily, and the corpus test over the owner's
    /// real dictations then caught "вибір" - an ordinary word, "choice" -
    /// being rewritten to "Whisper" (keys "vipir" and "vispir", one edit
    /// apart). A paste that turns a common word into a product name is
    /// worse than a misheard product name left alone; the short names are
    /// covered by aliases, which are exact. Five characters is where
    /// ordinary words live, and the floor stays above it.
    static let minimumFuzzyKeyLength = 6

    static let defaultGlossary = Glossary(
        terms: [
            "Whisper", "WhisperType", "Parakeet", "ElevenLabs",
            "Freepik", "Magnific", "Higgsfield", "GitHub", "refpack"
        ],
        aliases: [
            "візпер": "Whisper", "віспер": "Whisper", "уіспер": "Whisper",
            "олами": "Ollama", "оламу": "Ollama", "оламі": "Ollama", "олама": "Ollama",
            "гемма": "Gemma", "гема": "Gemma", "джемма": "Gemma",
            "клод": "Claude", "клауд": "Claude",
            "свіфт": "Swift", "іксод": "Xcode", "ранвей": "Runway",
            "гітхаб": "GitHub", "гитхаб": "GitHub", "хітхаб": "GitHub", "хитхаб": "GitHub",
            "гідхаб": "GitHub", "гидхаб": "GitHub",
            "гму": "LLM", "елелем": "LLM", "емсіпі": "MCP",
            "двабе": "2B", "двабет": "2B"
        ]
    )

    private var glossary: Glossary
    private var termKeys: [(key: String, term: String)]

    init(glossary: Glossary? = nil) {
        let resolved = glossary ?? Self.loadGlossary()
        self.glossary = resolved
        self.termKeys = Self.buildTermKeys(resolved.terms)
    }

    private static func buildTermKeys(_ terms: [String]) -> [(key: String, term: String)] {
        terms.compactMap { term in
            let key = phoneticKey(term)
            guard key.count >= minimumFuzzyKeyLength else { return nil }
            return (key, term)
        }
    }

    // MARK: - Glossary persistence

    static var glossaryURLOverride: URL?

    static var glossaryURL: URL {
        if let glossaryURLOverride { return glossaryURLOverride }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("WhisperType", isDirectory: true)
        return base.appendingPathComponent("glossary.json")
    }

    static func loadGlossary() -> Glossary {
        let url = glossaryURL
        if let data = try? Data(contentsOf: url),
           let stored = try? JSONDecoder().decode(Glossary.self, from: data) {
            return mergingDefaults(into: stored)
        }
        writeDefaultGlossary()
        return defaultGlossary
    }

    /// A glossary written by an older build keeps every user choice while
    /// inheriting correctness fixes shipped later. User aliases win on a key
    /// collision; shipped entries only fill gaps.
    static func mergingDefaults(into stored: Glossary) -> Glossary {
        var merged = stored
        var terms = Set(merged.terms.map { $0.lowercased() })
        for term in defaultGlossary.terms where terms.insert(term.lowercased()).inserted {
            merged.terms.append(term)
        }
        for (alias, canonical) in defaultGlossary.aliases where merged.aliases[alias] == nil {
            merged.aliases[alias] = canonical
        }
        var kept = Set(merged.keep.map { $0.lowercased() })
        for word in defaultGlossary.keep where kept.insert(word.lowercased()).inserted {
            merged.keep.append(word)
        }
        return merged
    }

    static func writeDefaultGlossary() {
        let url = glossaryURL
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(defaultGlossary) {
            try? data.write(to: url, options: .atomic)
        }
    }

    func reload() {
        glossary = Self.loadGlossary()
        termKeys = Self.buildTermKeys(glossary.terms)
    }

    /// Comma-separated canonical terms, injected into the LLM system prompt.
    var promptHint: String {
        (glossary.terms + Array(Set(glossary.aliases.values))).sorted().joined(separator: ", ")
    }

    /// Words the model must hand back untouched.
    var protectedWords: [String] {
        glossary.keep.map { $0.lowercased() }.filter { !$0.isEmpty }
    }

    var keepHint: String {
        protectedWords.sorted().joined(separator: ", ")
    }

    // MARK: - Fixing

    func fix(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        var word = ""

        func flush() {
            guard !word.isEmpty else { return }
            result += replacement(for: word) ?? word
            word = ""
        }

        for ch in text {
            if ch.isLetter || ch.isNumber || ch == "'" || ch == "’" {
                word.append(ch)
            } else {
                flush()
                result.append(ch)
            }
        }
        flush()
        return result
    }

    private func replacement(for token: String) -> String? {
        let lower = token.lowercased()
        // The keep list outranks everything: a word declared correct is never
        // rewritten, however close it sits to a product name.
        guard !protectedWords.contains(lower) else { return nil }
        if let alias = glossary.aliases[lower] { return alias }
        guard token.count >= 4 else { return nil }

        let key = Self.phoneticKey(token)
        guard key.count >= Self.minimumFuzzyKeyLength else { return nil }
        // Already spelled canonically (any case) — leave the user's casing alone.
        if termKeys.contains(where: { $0.key == key && $0.term.lowercased() == lower }) { return nil }

        var best: (term: String, distance: Int)?
        for (termKey, term) in termKeys {
            let d = Self.levenshtein(key, termKey)
            if best == nil || d < best!.distance { best = (term, d) }
        }
        guard let match = best else { return nil }
        // Tight by default: only long keys may drift by two edits, otherwise
        // ordinary words start colliding with product names.
        // Eight, and it stays eight: at six the corpus test immediately
        // caught "фідбек" being rewritten to "Freepik" (4 September). A
        // near-miss that needs two edits on a short key is an alias's job,
        // not the fuzzy matcher's.
        var limit = key.count >= 8 ? 2 : 1
        // An inflected form carries the name plus a case ending, so its key
        // is a little longer and drifts by one more edit than the bare word:
        // "гітхабу" keys to "kitapo" against GitHub's "kitop" - two edits,
        // one over the limit, and the owner saw it unfixed. Allowed only
        // when the token's key is 1-2 characters longer AND the first three
        // agree, which an ordinary word of the same length cannot satisfy
        // ("фідбек" is the same length as "Freepik" and stays untouched).
        let bestKey = termKeys.first { $0.term == match.term }?.key ?? ""
        let lengthGain = key.count - bestKey.count
        if limit < 2, (1...2).contains(lengthGain), key.prefix(3) == bestKey.prefix(3) {
            limit = 2
        }
        guard match.distance <= limit else { return nil }
        // The name is already spelled correctly inside the token ("Magnifics",
        // "Whisper-ом") — the user wrote it, leave it alone.
        guard !lower.contains(match.term.lowercased()) else { return nil }
        return match.term
    }

    // MARK: - Phonetic key

    private static let translit: [Character: String] = [
        // "г" is "g", not "h": every English name that starts with G is
        // dictated with г (гітхаб, гема, гугл), and "h" is silent in the key,
        // so GitHub keyed to "kitop" while гітхаб keyed to "itap" - two edits
        // apart, never a match. Measured 4 September: not one Cyrillic
        // spelling of a G-word had ever matched its term; every fix the
        // owner saw came from an exact alias.
        "а": "a", "б": "b", "в": "v", "г": "g", "ґ": "g", "д": "d", "е": "e",
        "є": "je", "ж": "zh", "з": "z", "и": "y", "і": "i", "ї": "ji", "й": "j",
        "к": "k", "л": "l", "м": "m", "н": "n", "о": "o", "п": "p", "р": "r",
        "с": "s", "т": "t", "у": "u", "ф": "f", "х": "h", "ц": "c", "ч": "ch",
        "ш": "sh", "щ": "shch", "ь": "", "ю": "ju", "я": "ja",
        "ы": "y", "э": "e", "ё": "jo", "ъ": ""
    ]

    /// Collapses spelling of the same sound across scripts: "візпер", "віспер"
    /// and "Whisper" all reduce to one key. Distinct phonemes stay distinct —
    /// "шрифт" must never reduce onto "Swift".
    /// Latin letters that carry a mark or a stroke. Decomposition strips the
    /// marks; these have no decomposed form, so they are spelled out.
    private static let latinFolds: [Character: String] = [
        "ł": "l", "ø": "o", "ß": "ss", "æ": "ae", "œ": "oe", "đ": "d", "ð": "d", "þ": "th"
    ]

    static func phoneticKey(_ token: String) -> String {
        // A marked Latin letter is not ASCII, so it used to be dropped outright:
        // "Łódź" reduced to a single character and "Müller" lost its vowel,
        // which left every Latin name outside English unmatchable. Marks are
        // folded one character at a time so the Cyrillic table below keeps
        // deciding Cyrillic - folding the whole string would quietly turn "й"
        // into "и" and move keys the corpus test is built on.
        var latin = ""
        for ch in token.lowercased() {
            if let mapped = translit[ch] {
                latin += mapped
                continue
            }
            let plain = Self.latinFolds[ch]
                ?? String(ch).folding(options: [.diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            for folded in plain where folded.isASCII && (folded.isLetter || folded.isNumber) {
                latin.append(folded)
            }
        }

        var out = latin
        // Protect the digraphs that carry their own phoneme before any letter
        // level rewriting can dissolve them.
        for (from, to) in [("shch", "S"), ("sh", "S"), ("ch", "C"), ("zh", "Z")] {
            out = out.replacingOccurrences(of: from, with: to)
        }
        for (from, to) in [("ph", "f"), ("w", "v"), ("x", "ks"), ("c", "k"), ("q", "k")] {
            out = out.replacingOccurrences(of: from, with: to)
        }
        // Silent/weak h (from г, х, and English wh-) carries no distinction here.
        out = out.replacingOccurrences(of: "h", with: "")
        // Fold voiced/unvoiced pairs and the vowels dictation keeps confusing.
        for (from, to) in [("z", "s"), ("g", "k"), ("d", "t"), ("b", "p"),
                           ("y", "i"), ("j", "i"), ("e", "i"), ("u", "o")] {
            out = out.replacingOccurrences(of: from, with: to)
        }

        var deduped = ""
        var prev: Character?
        for ch in out where ch != prev {
            deduped.append(ch)
            prev = ch
        }
        return deduped
    }

    static func levenshtein(_ a: String, _ b: String) -> Int {
        if a == b { return 0 }
        let ac = Array(a), bc = Array(b)
        if ac.isEmpty { return bc.count }
        if bc.isEmpty { return ac.count }
        var prev = Array(0...bc.count)
        var cur = [Int](repeating: 0, count: bc.count + 1)
        for i in 1...ac.count {
            cur[0] = i
            for j in 1...bc.count {
                cur[j] = Swift.min(
                    prev[j] + 1,
                    cur[j - 1] + 1,
                    prev[j - 1] + (ac[i - 1] == bc[j - 1] ? 0 : 1)
                )
            }
            swap(&prev, &cur)
        }
        return prev[bc.count]
    }
}
