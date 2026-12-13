import XCTest
@testable import AEDWhisper

/// `PasteCorrectionLearner` is pure - no Accessibility call lives inside it,
/// so every case here hands it two plain strings, exactly what
/// `AppDelegate.learnFromLastFix()` reads from the last paste and the live
/// focused field. No live AX anywhere in this file, on purpose: a fake
/// focused element would prove nothing about the diff logic and would need
/// a real window to be meaningful, which this suite must not depend on.
final class PasteCorrectionLearnerTests: XCTestCase {

    // MARK: - A clean one-word replacement

    func testSingleWordReplacementBecomesAnAliasCandidate() {
        let candidates = PasteCorrectionLearner.diff(
            pasted: "Спитай клод про це",
            fixed: "Спитай Claude про це"
        )
        XCTAssertEqual(candidates, [.alias(source: "клод", replacement: "Claude")])
    }

    // MARK: - One word growing into two

    func testOneWordReplacedByTwoWordsBecomesOneAliasCandidate() {
        let candidates = PasteCorrectionLearner.diff(
            pasted: "Відкрий клод будь ласка",
            fixed: "Відкрий Claude Code будь ласка"
        )
        XCTAssertEqual(candidates, [.alias(source: "клод", replacement: "Claude Code")])
    }

    // MARK: - Punctuation-only differences are invisible to the diff

    func testPunctuationOnlyDifferenceIsIgnored() {
        let candidates = PasteCorrectionLearner.diff(
            pasted: "Привіт, як справи?",
            fixed: "Привіт як справи"
        )
        XCTAssertEqual(candidates, [])
    }

    func testTrailingPunctuationOnAWordIsIgnored() {
        let candidates = PasteCorrectionLearner.diff(
            pasted: "Дякую, Клод.",
            fixed: "Дякую Клод"
        )
        XCTAssertEqual(candidates, [])
    }

    // MARK: - Case-only differences are invisible to the diff

    func testCaseOnlyDifferenceIsIgnored() {
        let candidates = PasteCorrectionLearner.diff(
            pasted: "запусти whisper зараз",
            fixed: "запусти Whisper зараз"
        )
        XCTAssertEqual(candidates, [])
    }

    // MARK: - Reverting an existing alias becomes a keep candidate

    func testRevertingAnExistingAliasBecomesAKeepCandidate() {
        // The glossary already turns "чатгпт" into "ChatGPT" - the app pasted
        // the corrected form, and the owner typed the raw word back over it,
        // undoing that lesson rather than teaching a new one.
        let candidates = PasteCorrectionLearner.diff(
            pasted: "Спитай в ChatGPT",
            fixed: "Спитай в чатгпт",
            aliases: ["чатгпт": "ChatGPT"]
        )
        XCTAssertEqual(candidates, [.keep("чатгпт")])
    }

    func testRevertDetectionIsCaseInsensitiveOnTheAliasValue() {
        let candidates = PasteCorrectionLearner.diff(
            pasted: "мій chatgpt",
            fixed: "мій чатгпт",
            aliases: ["чатгпт": "ChatGPT"]
        )
        XCTAssertEqual(candidates, [.keep("чатгпт")])
    }

    // MARK: - No difference at all

    func testIdenticalTextsProduceNoCandidates() {
        XCTAssertEqual(PasteCorrectionLearner.diff(pasted: "все добре", fixed: "все добре"), [])
    }

    func testEmptyTextsProduceNoCandidates() {
        XCTAssertEqual(PasteCorrectionLearner.diff(pasted: "", fixed: ""), [])
    }

    // MARK: - Ambiguous blocks are skipped, not guessed at

    func testMultiWordOldSideIsNotACandidate() {
        // Two old words collapsing into one new word is not the shape this
        // feature teaches from - too easy to learn the wrong half.
        let candidates = PasteCorrectionLearner.diff(
            pasted: "дуже добре сьогодні",
            fixed: "чудово сьогодні"
        )
        XCTAssertEqual(candidates, [])
    }

    func testThreeOrMoreNewWordsIsNotACandidate() {
        let candidates = PasteCorrectionLearner.diff(
            pasted: "клод зараз",
            fixed: "Claude Code Desktop зараз"
        )
        XCTAssertEqual(candidates, [])
    }

    // MARK: - A real correction sits among unrelated matching words

    func testReplacementIsFoundInsideALongerSentence() {
        let candidates = PasteCorrectionLearner.diff(
            pasted: "Сьогодні я тестував олами і все працює добре",
            fixed: "Сьогодні я тестував Ollama і все працює добре"
        )
        XCTAssertEqual(candidates, [.alias(source: "олами", replacement: "Ollama")])
    }
}
