import XCTest
@testable import AEDWhisper

final class FocusedTextReplacerTests: XCTestCase {

    private func range(_ text: String, caret: Int, previous: String) -> NSRange? {
        FocusedTextReplacer.trailingRange(
            in: text as NSString,
            caret: caret,
            previous: previous as NSString
        )
    }

    func testFindsThePasteThatSitsBeforeTheCaret() {
        let field = "чернетка: привіт, світе."
        let found = range(field, caret: (field as NSString).length, previous: "привіт, світе.")
        XCTAssertEqual(found, NSRange(location: 10, length: 14))
    }

    func testRefusesWhenTheUserKeptTyping() {
        let field = "привіт, світе. і ще трохи"
        XCTAssertNil(range(field, caret: (field as NSString).length, previous: "привіт, світе."))
    }

    func testRefusesWhenTheFieldNoLongerHoldsThePaste() {
        XCTAssertNil(range("зовсім інший текст", caret: 18, previous: "привіт, світе."))
    }

    private func lastRange(_ text: String, caret: Int, previous: String) -> NSRange? {
        FocusedTextReplacer.lastRange(of: previous as NSString, in: text as NSString, caret: caret)
    }

    func testFindsThePasteEarlierInTheFieldWhenTheUserKeptTyping() {
        // 20-30 October: 32 of 59 late polish answers found the owner already
        // typing past the paste; the trailing check refused all of them.
        let field = "привіт, світе. і ще трохи"
        XCTAssertEqual(lastRange(field, caret: (field as NSString).length, previous: "привіт, світе."), NSRange(location: 0, length: 14))
    }

    func testTakesTheLastOccurrenceBeforeTheCaretOnly() {
        let field = "так. так. так."
        XCTAssertEqual(lastRange(field, caret: 9, previous: "так."), NSRange(location: 5, length: 4))
        XCTAssertNil(lastRange(field, caret: 3, previous: "так."), "nothing complete before a caret inside the first word")
        XCTAssertNil(lastRange("зовсім інший текст", caret: 18, previous: "привіт, світе."))
    }

    func testRefusesOnAShortFieldOrEmptyPaste() {
        XCTAssertNil(range("коротко", caret: 7, previous: "довший за поле"))
        XCTAssertNil(range("привіт", caret: 6, previous: ""))
    }

    func testWorksWhenTheCaretSitsMidText() {
        let field = "привіт, світе. хвіст"
        XCTAssertEqual(range(field, caret: 14, previous: "привіт, світе."), NSRange(location: 0, length: 14))
    }
}
