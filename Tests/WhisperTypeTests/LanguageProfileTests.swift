import XCTest
@testable import AEDWhisper

final class LanguageProfileTests: XCTestCase {

    func testTellsUkrainianFromRussianOnASingleSentence() {
        XCTAssertEqual(
            LanguageProfile.detect("треба перевірити що це працює як слід"),
            .ukrainian
        )
        XCTAssertEqual(
            LanguageProfile.detect("надо проверить что это работает как следует"),
            .russian
        )
    }

    /// The marker letters carry sentences that contain none of the listed words.
    func testMarkerLettersAreEnough() {
        XCTAssertEqual(LanguageProfile.detect("їжак приніс ґудзик"), .ukrainian)
        XCTAssertEqual(LanguageProfile.detect("ёжик принёс пуговицу"), .russian)
    }

    func testLatinAndEmptyTextAreNotForcedIntoASlavicVerdict() {
        XCTAssertEqual(LanguageProfile.detect("check the build and ship it"), .latin)
        XCTAssertEqual(LanguageProfile.detect(""), .unknown)
    }

    /// The opening decides: a borrowed word later in the sentence must not flip
    /// the verdict for the whole dictation.
    func testTheOpeningOutweighsALaterBorrowing() {
        let text = "треба зробити це сьогодні бо завтра вже пізно і він сказав что делать"
        XCTAssertEqual(LanguageProfile.detect(text), .ukrainian)
    }

    func testCatchesRussianWordsTheModelInvented() {
        let intrusions = LanguageProfile.foreignIntrusions(
            input: "треба перевірити що це працює",
            output: "надо проверить что это работает"
        )
        XCTAssertFalse(intrusions.isEmpty)
        XCTAssertTrue(intrusions.contains("что"))
    }

    /// A Russian word the speaker actually said stays: the guard is about what
    /// the corrector adds, not about what was dictated.
    func testAQuotedForeignWordIsNotAnIntrusion() {
        let intrusions = LanguageProfile.foreignIntrusions(
            input: "він сказав что делать і пішов",
            output: "Він сказав что делать, і пішов."
        )
        XCTAssertTrue(intrusions.isEmpty)
    }

    func testCleanCorrectionPassesUntouched() {
        XCTAssertTrue(LanguageProfile.foreignIntrusions(
            input: "треба перевірити що це працює",
            output: "Треба перевірити, що це працює."
        ).isEmpty)
    }

    func testRussianDictationIsGuardedTheSameWay() {
        let intrusions = LanguageProfile.foreignIntrusions(
            input: "надо проверить что это работает",
            output: "Треба перевірити, що це працює."
        )
        XCTAssertFalse(intrusions.isEmpty)
    }
}
