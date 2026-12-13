import XCTest
@testable import AEDWhisper

/// The keys the glossary compares, printed for the spellings the owner
/// actually hears back.
///
/// Measured 4 September, and the reason "гібхаб" kept coming back wrong:
/// "г" transliterated to "h", and "h" is deleted from the key, so "гітхаб"
/// keyed to "itap" while "GitHub" keyed to "kitop" - two edits apart, past
/// the limit, never a match. Every G-name a Ukrainian speaker dictates hit
/// this. "г" is "g" now, and only an exact alias had ever fixed these.
final class PhoneticKeyTests: XCTestCase {

    /// The key of a Cyrillic G-name now sits one edit from its term's key -
    /// but a five-character key is below the fuzzy floor on purpose (see
    /// `minimumFuzzyKeyLength`), so GitHub's short spellings are matched by
    /// the shipped aliases, and a longer G-name is matched fuzzily.
    func testACyrillicGNameKeysNextToItsTerm() {
        XCTAssertEqual(TermFixer.phoneticKey("гітхаб"), "kitap")
        XCTAssertEqual(TermFixer.phoneticKey("GitHub"), "kitop")
        let fixer = TermFixer(glossary: TermFixer.Glossary(
            terms: ["Higgsfield"], aliases: [:], keep: []
        ))
        XCTAssertEqual(fixer.fix("гігсфілд"), "Higgsfield", "a long G-name reaches its term through the key alone")
    }

    /// The reason the floor is six: "вибір" (choice) keys to "vipir", one edit
    /// from Whisper's "vispir", and at five it was rewritten in a real paste.
    func testAnOrdinaryFiveLetterWordIsNeverAProductName() {
        let fixer = TermFixer(glossary: TermFixer.Glossary(
            terms: ["Whisper"], aliases: [:], keep: []
        ))
        XCTAssertEqual(fixer.fix("вибір"), "вибір")
    }

    func testTheKeyOfAGNameStartsWithK() {
        XCTAssertEqual(TermFixer.phoneticKey("GitHub").first, "k")
        XCTAssertEqual(TermFixer.phoneticKey("гітхаб").first, "k")
        XCTAssertEqual(TermFixer.phoneticKey("гема"), TermFixer.phoneticKey("Gemma"))
    }

    /// The inflection allowance is not a general loosening: an ordinary
    /// word of the same length as a term must still be left alone.
    func testAnInflectedFormReachesItsTermButASameLengthWordDoesNot() {
        // GitHub's own key is five characters and sits below the fuzzy
        // floor by design, so the inflection rule is shown on a long name.
        let fixer = TermFixer(glossary: TermFixer.Glossary(
            terms: ["Higgsfield", "Freepik"], aliases: [:], keep: []
        ))
        XCTAssertEqual(fixer.fix("гігсфілду"), "Higgsfield")
        XCTAssertEqual(fixer.fix("фідбек"), "фідбек")
    }

    /// Two edits on a short key rewrote "фідбек" to "Freepik" when the floor
    /// was lowered to six characters. It stays at eight.
    func testAnOrdinaryWordIsNotRewritten() {
        let fixer = TermFixer(glossary: TermFixer.Glossary(
            terms: ["Freepik", "GitHub"], aliases: [:], keep: []
        ))
        XCTAssertEqual(fixer.fix("фідбек"), "фідбек")
    }
}
