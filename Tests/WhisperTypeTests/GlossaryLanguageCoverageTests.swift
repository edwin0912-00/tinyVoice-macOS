import XCTest
@testable import AEDWhisper

/// The glossary and the corrector are supposed to serve whatever language is
/// being dictated, not one of them. Each test here is a case that used to fail.
final class GlossaryLanguageCoverageTests: XCTestCase {

    // MARK: - Phonetic key

    /// A marked Latin letter is not ASCII, and dropping it left "Łódź" as the
    /// single character "t" - unmatchable, and close to words it is nothing like.
    func testMarkedLatinLettersFoldInsteadOfVanishing() {
        XCTAssertEqual(TermFixer.phoneticKey("Łódź"), TermFixer.phoneticKey("Lodz"))
        XCTAssertEqual(TermFixer.phoneticKey("Müller"), TermFixer.phoneticKey("Muller"))
        XCTAssertEqual(TermFixer.phoneticKey("Kraków"), TermFixer.phoneticKey("Krakow"))
        XCTAssertEqual(TermFixer.phoneticKey("señor"), TermFixer.phoneticKey("senor"))
        XCTAssertTrue(TermFixer.phoneticKey("Łódź").count >= 4)
    }

    /// Folding must stay on the Latin side: the Cyrillic table is what decides
    /// Cyrillic, and folding the whole string would move keys the corpus rests on.
    func testCyrillicKeysAreUnchangedByFolding() {
        XCTAssertEqual(TermFixer.phoneticKey("візпер"), TermFixer.phoneticKey("Whisper"))
        XCTAssertNotEqual(TermFixer.phoneticKey("шрифт"), TermFixer.phoneticKey("Swift"))
    }

    // MARK: - Language detection

    /// Bulgarian used to come back as Ukrainian and Serbian as Russian, which
    /// then ordered the corrector to rewrite them into a language they are not.
    func testNeighbouringCyrillicIsNotClaimedAsUkrainianOrRussian() {
        let neighbours = [
            "как е това, той каза че ще го направим сега",
            "трябва днес да изпратим инсталатора",
            "он је рекао да ћемо то урадити сада",
            "тој рече дека ќе го направиме тоа сега",
            "трэба сёння адправіць інсталятар і праверыць меню"
        ]
        for text in neighbours {
            XCTAssertEqual(LanguageProfile.detect(text), .otherCyrillic, text)
        }
    }

    func testUkrainianAndRussianStillSeparateCleanly() {
        XCTAssertEqual(LanguageProfile.detect("треба сьогодні відправити інсталятор і перевірити меню"), .ukrainian)
        XCTAssertEqual(LanguageProfile.detect("давай зробимо це зараз, бо потім не буде часу"), .ukrainian)
        XCTAssertEqual(LanguageProfile.detect("нужно сегодня отправить инсталлятор и проверить меню"), .russian)
        XCTAssertEqual(LanguageProfile.detect("давай сделаем это сейчас, потому что потом не будет времени"), .russian)
    }

    /// A language with no neighbour to name gets no neighbour clause, rather
    /// than being told it is Ukrainian.
    func testNeighbourIsNeverNamedToTheModel() {
        XCTAssertNil(LanguageProfile.promptName(for: .otherCyrillic))
        XCTAssertEqual(LanguageProfile.promptName(for: .ukrainian), "Ukrainian")
    }

    // MARK: - The vocabulary guard

    /// Script and neighbour checks are both blind on Latin input, so an English
    /// dictation coming back translated passed every gate that existed.
    func testTranslationIsRejectedWithoutNamingALanguage() {
        let english = "we need to ship the installer today and check the menu"
        XCTAssertFalse(TextCorrector.preservesVocabulary(
            input: english,
            output: "нам треба сьогодні відправити інсталятор і перевірити меню"))
        XCTAssertFalse(TextCorrector.preservesVocabulary(
            input: english,
            output: "musimy dzisiaj wyslac instalator i sprawdzic menu"))
        XCTAssertFalse(TextCorrector.preservesVocabulary(
            input: "треба сьогодні відправити інсталятор і перевірити меню",
            output: "нужно сегодня отправить инсталлятор и проверить меню"))
    }

    /// Measured over the real dictation log: the worst genuine correction kept
    /// 73% of its words, so ordinary repair work must sail through.
    func testOrdinaryCorrectionSurvivesTheGuard() {
        XCTAssertTrue(TextCorrector.preservesVocabulary(
            input: "we need to shipp the instaler today and chek the menu",
            output: "We need to ship the installer today and check the menu."))
        XCTAssertTrue(TextCorrector.preservesVocabulary(
            input: "треба сьогодні відправити інсталятор і перевірити меню",
            output: "Треба сьогодні відправити інсталятор і перевірити меню."))
    }

    /// Short dictation is where a legitimate repair can replace most of it.
    func testShortDictationIsNotJudged() {
        XCTAssertTrue(TextCorrector.preservesVocabulary(input: "ага добре", output: "Ага, добре."))
    }

    // MARK: - What the teacher may learn

    /// Without a same-script path an English or Polish dictation could never
    /// teach the glossary anything: every proposal was refused on the spot.
    func testLatinNameRespellingIsLearnable() {
        let observation = GlossaryTeacher.Observation(word: "magnifik", count: 3, examples: [])
        XCTAssertTrue(GlossaryTeacher.isAcceptable(
            .init(source: "magnifik", replacement: "Magnific"), observation: observation))
        XCTAssertTrue(GlossaryTeacher.isAcceptable(
            .init(source: "elevn labs", replacement: "ElevenLabs"),
            observation: .init(word: "elevn labs", count: 3, examples: [])))
    }

    /// Same script means the sound has to carry the proof, otherwise the
    /// glossary turns into a place where the model edits vocabulary.
    func testSameScriptSwapForADifferentWordIsRefused() {
        XCTAssertFalse(GlossaryTeacher.isAcceptable(
            .init(source: "installer", replacement: "Whisper"),
            observation: .init(word: "installer", count: 5, examples: [])))
        XCTAssertFalse(GlossaryTeacher.isAcceptable(
            .init(source: "dzisiaj", replacement: "Docker"),
            observation: .init(word: "dzisiaj", count: 5, examples: [])))
        // Polish for "installer" is not a respelling of the English word.
        XCTAssertFalse(GlossaryTeacher.isAcceptable(
            .init(source: "instalator", replacement: "Installer"),
            observation: .init(word: "instalator", count: 5, examples: [])))
    }

    func testCyrillicToCyrillicStaysRefused() {
        XCTAssertFalse(GlossaryTeacher.isAcceptable(
            .init(source: "нема", replacement: "Гема"),
            observation: .init(word: "нема", count: 9, examples: [])))
    }

    // MARK: - The sieve

    /// Running English through the Ukrainian dictionary flagged 6 of 11 ordinary
    /// words, which buried the two real names in noise.
    func testSieveChoosesADictionaryPerLanguage() {
        XCTAssertEqual(SystemSpellChecker.language(for: "we need to ship the installer today", dictationLanguage: "en"), "en")
        XCTAssertEqual(SystemSpellChecker.language(for: "треба сьогодні відправити інсталятор", dictationLanguage: "auto"), "uk")
        XCTAssertEqual(SystemSpellChecker.language(for: "нужно сегодня отправить инсталлятор", dictationLanguage: "auto"), "ru")
        // A neighbour has no dictionary we can name, and the wrong Slavic one is
        // worse than none: sieving it would flag the whole sentence.
        XCTAssertEqual(SystemSpellChecker.language(for: "трябва днес да изпратим инсталатора", dictationLanguage: "auto"), "")
        XCTAssertTrue(SystemSpellChecker(dictationLanguage: "auto")
            .unknownWords(in: "трябва днес да изпратим инсталатора").isEmpty)
    }

    func testUnavailableDictionaryFallsBackInsteadOfGuessing() {
        XCTAssertEqual(SystemSpellChecker.language(for: "hello there friend", dictationLanguage: "zz"), "en")
    }
}
