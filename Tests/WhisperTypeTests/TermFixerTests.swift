import XCTest
@testable import AEDWhisper

final class TermFixerTests: XCTestCase {

    private let fixer = TermFixer(glossary: TermFixer.defaultGlossary)

    func testRepairsGarbledProductNames() {
        XCTAssertEqual(fixer.fix("використовую як візпер"), "використовую як Whisper")
        XCTAssertEqual(fixer.fix("що розуміє віспер"), "що розуміє Whisper")
        XCTAssertEqual(fixer.fix("на фоні без олами цю модель"), "на фоні без Ollama цю модель")
    }

    func testRepairsShortAliases() {
        XCTAssertEqual(fixer.fix("конвертований через ГМу-текст"), "конвертований через LLM-текст")
        XCTAssertEqual(fixer.fix("маленька на двабет"), "маленька на 2B")
    }

    func testOldStoredGlossaryInheritsGitHubRepairs() {
        let stale = TermFixer.Glossary(terms: ["Whisper"], aliases: ["власне": "Custom"])
        let merged = TermFixer.mergingDefaults(into: stale)
        let upgraded = TermFixer(glossary: merged)

        XCTAssertEqual(upgraded.fix("Гитхаб."), "GitHub.")
        XCTAssertEqual(upgraded.fix("Хитхаб."), "GitHub.")
        XCTAssertEqual(upgraded.fix("Перевір аналоги на хітхаб."), "Перевір аналоги на GitHub.")
        XCTAssertEqual(merged.aliases["власне"], "Custom", "a shipped update must not erase user aliases")
    }

    func testKeepsPunctuationAndSpacing() {
        let input = "Окей, чому він сам не увімкнув без олами? Це ж баг."
        XCTAssertEqual(fixer.fix(input), "Окей, чому він сам не увімкнув без Ollama? Це ж баг.")
    }

    func testLeavesCanonicalSpellingUntouched() {
        XCTAssertEqual(fixer.fix("Whisper і Ollama працюють"), "Whisper і Ollama працюють")
        XCTAssertEqual(fixer.fix("whisper лишається як є"), "whisper лишається як є")
    }

    func testRepairsLatinHiggsfieldWithCyrillicSuffix() {
        XCTAssertEqual(fixer.fix("Hicksfielду"), "Higgsfield")
    }

    func testDoesNotTouchOrdinaryUkrainianWords() {
        let ordinary = [
            "палітра", "обмеження", "характеристика", "аватар", "референс",
            "монітор", "програми", "пунктуація", "переклад", "модель",
            "картинка", "світло", "дошка", "камера", "шрифт", "музика",
            "розкадровка", "виправити", "запитання", "швидко", "повітря"
        ]
        for word in ordinary {
            XCTAssertEqual(fixer.fix(word), word, "glossary must not rewrite \(word)")
        }
    }

    func testPhoneticKeyCollapsesSpellingVariants() {
        XCTAssertEqual(TermFixer.phoneticKey("візпер"), TermFixer.phoneticKey("віспер"))
        XCTAssertEqual(TermFixer.phoneticKey("Whisper"), TermFixer.phoneticKey("віспер"))
        XCTAssertLessThanOrEqual(
            TermFixer.levenshtein(TermFixer.phoneticKey("Whisper"), TermFixer.phoneticKey("уіспер")), 1)
    }

    func testDistinctPhonemesDoNotCollapse() {
        XCTAssertNotEqual(TermFixer.phoneticKey("шрифт"), TermFixer.phoneticKey("Swift"))
        XCTAssertGreaterThan(
            TermFixer.levenshtein(TermFixer.phoneticKey("шрифт"), TermFixer.phoneticKey("Swift")), 1)
    }

    func testPunctuationGuardRejectsStripping() {
        let input = "Окей, чому він сам не увімкнув цю модель, щоб вона поправлялась? Це ж баг."
        let stripped = "Окей чому він сам не увімкнув цю модель щоб вона поправлялась це ж баг"
        XCTAssertFalse(TextCorrector.preservesPunctuation(input: input, output: stripped))
    }

    func testPunctuationGuardAllowsAddedMarks() {
        let input = "Це питання було"
        let improved = "Це питання було."
        XCTAssertTrue(TextCorrector.preservesPunctuation(input: input, output: improved))
    }

    func testPunctuationGuardToleratesSingleDroppedMark() {
        let input = "Це питання було."
        let output = "Це питання було"
        XCTAssertTrue(TextCorrector.preservesPunctuation(input: input, output: output))
    }

    /// Stems of the words the glossary may touch. Stems rather than full forms
    /// because dictated Ukrainian inflects them freely — "Магніфіку",
    /// "Магніфіком", "Хіксфілді" — and no hand-written list of exact forms
    /// survives contact with real speech.
    private static let expectedSourceStems: [String] = [
        "візпер", "віспер", "уіспер", "виспер",
        "олам", "гемм", "гем", "джемм", "клод", "клауд",
        "свіфт", "іксод", "ранвей", "гму", "елелем", "емсіпі", "двабе",
        "гітхаб", "гитхаб", "хітхаб", "хитхаб", "гідхаб", "гидхаб",
        "парокіт", "паракіт", "паракет", "фріпік", "магніф", "магниф", "magnif",
        "рефпак", "хіксф", "хиксв", "hicksf",
        // 7 September: "Евенлапс" is ElevenLabs, a legitimate rewrite the corpus test found.
        "евенлапс"
    ]

    func testLeavesTokensThatAlreadyContainTheName() {
        XCTAssertEqual(fixer.fix("два Magnifics підряд"), "два Magnifics підряд")
        XCTAssertEqual(fixer.fix("через Whispera"), "через Whispera")
    }

    func testFixedCorpusRepairsNamesWithoutChangingOrdinaryWords() {
        let cases = [
            ("Перевір аналоги на хітхаб.", "Перевір аналоги на GitHub."),
            ("На фоні без олами цю модель.", "На фоні без Ollama цю модель."),
            ("Палітра, шрифт і музика лишаються.", "Палітра, шрифт і музика лишаються.")
        ]
        for (spoken, expected) in cases {
            XCTAssertEqual(fixer.fix(spoken), expected)
        }
    }

    /// Dictation spells the same borrowed name several ways — "Хіксфільд",
    /// "Хіксфилд", "Хиксфилд" — so the stem list is matched on folded vowels
    /// rather than growing an entry per variant.
    private static func foldSpellingVariants(_ text: String) -> String {
        var folded = ""
        for character in text.lowercased() {
            switch character {
            case "и", "і", "ї", "й", "ы": folded.append("и")
            case "е", "є", "э":           folded.append("е")
            case "ь", "'", "’":           break
            default:                      folded.append(character)
            }
        }
        return folded
    }

    /// Opt-in probe: the owner's real dictation log changes independently of
    /// the checkout, so it cannot define the ordinary suite's pass/fail result.
    func testCorpusHasNoFalsePositives() throws {
        guard ProcessInfo.processInfo.environment["TINYVOICE_PROBE"] == "1" else {
            throw XCTSkip("set TINYVOICE_PROBE=1 to inspect the changing local dictation corpus")
        }
        let path = "/tmp/whisper_debug.log"
        guard let contents = try? String(contentsOfFile: path, encoding: .utf8) else {
            throw XCTSkip("no local dictation log available")
        }
        var rewrittenWords: [(String, String)] = []
        var lines = 0
        for line in contents.split(separator: "\n") where line.hasPrefix("  [") {
            guard let range = line.range(of: "] ") else { continue }
            let text = String(line[range.upperBound...])
            lines += 1
            let fixed = fixer.fix(text)
            guard fixed != text else { continue }

            let before = text.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            let after = fixed.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            XCTAssertEqual(before.count, after.count, "glossary changed word count:\n  \(text)")
            for (from, to) in zip(before, after) where from != to {
                rewrittenWords.append((String(from), String(to)))
            }
        }
        // A freshly rotated log has no utterances yet - nothing to assert on,
        // which is not the same as a regression.
        guard lines > 0 else { throw XCTSkip("dictation log holds no utterances yet") }
        for (from, to) in rewrittenWords {
            print("rewrite: \(from) -> \(to)")
            let normalized = Self.foldSpellingVariants(from)
            XCTAssertTrue(Self.expectedSourceStems.contains {
                normalized.hasPrefix(Self.foldSpellingVariants($0))
            }, "glossary rewrote an unexpected word: \(from) -> \(to)")
        }
        // A tripwire on volume as well as on identity: if the glossary starts
        // firing on a large share of ordinary speech, something is too loose.
        // Only meaningful once the log holds enough speech — on a freshly
        // rotated log a couple of technical sentences are the whole corpus.
        if lines >= 40 {
            XCTAssertLessThan(Double(rewrittenWords.count) / Double(lines), 0.1)
        }
        print("corpus: \(lines) utterances, \(rewrittenWords.count) words rewritten")
    }
}
