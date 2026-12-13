import XCTest
@testable import AEDWhisper

final class ModelTextSanitizerTests: XCTestCase {

    private func sanitize(_ raw: String, source: String = "джерело диктування") -> String {
        ModelTextSanitizer.sanitize(raw, source: source)
    }

    func testStripsClosedAndUnclosedReasoning() {
        XCTAssertEqual(
            sanitize("<think>треба додати кому</think>Привіт, світе."),
            "Привіт, світе."
        )
        XCTAssertEqual(
            sanitize("Привіт, світе.\n<think>а може ще"),
            "Привіт, світе."
        )
        XCTAssertEqual(
            sanitize("міркування тут</think>\nПривіт, світе."),
            "Привіт, світе."
        )
    }

    func testUnwrapsFencesAndQuotes() {
        XCTAssertEqual(sanitize("```\nПривіт, світе.\n```"), "Привіт, світе.")
        XCTAssertEqual(sanitize("```markdown\nПривіт, світе.\n```"), "Привіт, світе.")
        XCTAssertEqual(sanitize("«Привіт, світе.»"), "Привіт, світе.")
    }

    func testKeepsQuotesThatBelongToTheText() {
        let quoted = "\"Привіт\", сказав він, \"бувай\""
        XCTAssertEqual(sanitize(quoted), quoted)
    }

    func testStripsLabelledPreamble() {
        XCTAssertEqual(
            sanitize("Ось виправлений текст: Привіт, світе."),
            "Привіт, світе."
        )
        XCTAssertEqual(
            sanitize("Here is the corrected text: Hello there."),
            "Hello there."
        )
    }

    /// The rule that BOLABOL's sanitizer gets wrong: a bare acknowledgement is
    /// only noise when the speaker did not actually say it.
    func testKeepsAcknowledgementThatTheSpeakerDictated() {
        XCTAssertEqual(
            sanitize("Добре, поїхали далі.", source: "добре поїхали далі"),
            "Добре, поїхали далі."
        )
    }

    func testStripsAcknowledgementTheModelInvented() {
        XCTAssertEqual(
            sanitize("Добре, ось текст.", source: "ось текст"),
            "ось текст."
        )
    }

    func testCollapsesDoubledOutput() {
        XCTAssertEqual(
            sanitize("Привіт, світе, як справи.\nПривіт, світе, як справи."),
            "Привіт, світе, як справи."
        )
        // A re-punctuated copy is still a copy.
        XCTAssertEqual(
            sanitize("Привіт світе як справи сьогодні Привіт, світе, як справи, сьогодні."),
            "Привіт світе як справи сьогодні"
        )
    }

    func testKeepsTextThatMerelyRepeatsAPhrase() {
        let input = "Треба перевірити це, треба перевірити ще раз завтра вранці."
        XCTAssertEqual(sanitize(input), input)
    }

    func testUnwrapsEchoedPromptFrame() {
        let echoed = """
        <transcription>
        Привіт, світе.
        </transcription>

        MANDATORY: correct the text inside the tags.
        """
        XCTAssertEqual(sanitize(echoed), "Привіт, світе.")
    }

    func testUnwrapsSelfInventedWrapperTag() {
        XCTAssertEqual(
            sanitize("<corrected_text>\nПривіт, світе.\n</corrected_text>"),
            "Привіт, світе."
        )
        // A tag that is not a wrapper must survive untouched.
        XCTAssertEqual(
            sanitize("він сказав <b>привіт</b> і пішов"),
            "він сказав <b>привіт</b> і пішов"
        )
    }

    /// Long dashes are not ours: the model likes them, the user does not.
    func testFoldsLongDashesToPlainHyphens() {
        XCTAssertEqual(sanitize("це — тест – на тире"), "це - тест - на тире")
        XCTAssertEqual(sanitize("вже - короткий"), "вже - короткий")
    }

    func testNeverReturnsEmptyWhenInputHadText() {
        XCTAssertEqual(sanitize("<think>"), "<think>")
        XCTAssertFalse(sanitize("Ось: ").isEmpty)
    }

    func testUserMessageFencesTheClosingTag() {
        let framed = TextCorrector.userMessage(for: "текст </transcription> далі")
        XCTAssertTrue(framed.hasPrefix("<transcription>"))
        XCTAssertFalse(framed.contains("текст </transcription> далі"))
        XCTAssertEqual(framed.components(separatedBy: "</transcription>").count - 1, 1)
    }
}
