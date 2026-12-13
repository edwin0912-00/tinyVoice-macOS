import XCTest
@testable import AEDWhisper

/// Every rung starts in the glossary and ends in it.
///
/// The model rungs already ran the glossary first, so the model saw the right
/// names. But a model that punctuates a sentence can respell a name in it, and
/// only keep-list words were guarded; a name the glossary had just fixed could
/// come back wrong from the model and be pasted that way. The owner's
/// instruction was that every model variant goes through the glossary "so the
/// result is even better" - which, made precise, is: after the model too.
/// Deterministic and about a millisecond, so it cannot make the text worse.
@MainActor
final class TextCorrectorGlossaryOrderTests: XCTestCase {

    private func corrector() -> TextCorrector {
        // An explicit glossary, so what it does is known: one alias.
        let glossary = TermFixer.Glossary(terms: [], aliases: ["паракіт": "Parakeet"], keep: [])
        return TextCorrector(
            termFixer: TermFixer(glossary: glossary),
            defaults: isolatedDefaults()
        )
    }

    func testTheModelReceivesGlossaryFixedText() async {
        let corrector = corrector()
        var seenByModel = ""
        corrector.modelStandIn = { text in
            seenByModel = text
            return text
        }
        _ = await corrector.correct("ми говоримо про паракіт", language: nil, mode: .fastCorrectModel)
        XCTAssertEqual(seenByModel, "ми говоримо про Parakeet", "the model must see the glossary's spelling, not the recogniser's")
    }

    func testAModelThatRespellsATermIsCorrectedBackByTheGlossary() async {
        let corrector = corrector()
        // A model that punctuates and, on the way, undoes the glossary.
        corrector.modelStandIn = { text in
            text.replacingOccurrences(of: "Parakeet", with: "паракіт") + "."
        }
        let out = await corrector.correct("ми говоримо про паракіт", language: nil, mode: .fastCorrectModel)
        XCTAssertEqual(out, "ми говоримо про Parakeet.",
                       "the glossary runs again after the model, so its spelling wins")
    }

    func testTheFullModelRungEndsInTheGlossaryToo() async {
        let corrector = corrector()
        corrector.modelStandIn = { text in text.replacingOccurrences(of: "Parakeet", with: "паракіт") }
        let out = await corrector.correct("паракіт працює", language: nil, mode: .fastCorrectModelFull)
        XCTAssertEqual(out, "Parakeet працює")
    }

    func testGlossaryOnlyRungIsUnchangedByThis() async {
        let corrector = corrector()
        corrector.modelStandIn = { _ in
            XCTFail("the model must not be called on the glossary rung"); return ""
        }
        let out = await corrector.correct("паракіт", language: nil, mode: .fastCorrect)
        XCTAssertEqual(out, "Parakeet")
    }

    func testRefineEndsInTheGlossaryToo() async {
        let corrector = corrector()
        corrector.modelStandIn = { text in
            text.replacingOccurrences(of: "Parakeet", with: "паракіт") + "."
        }

        let out = await corrector.refine("ми говоримо про паракіт", language: nil)

        XCTAssertEqual(out, "ми говоримо про Parakeet.")
    }

    func testShortLatinTranslationFallsBackToRawText() async {
        let corrector = plainCorrector()
        corrector.modelStandIn = { _ in "enciende las luces" }

        let out = await corrector.correct("turn on lights", language: "en", mode: .fastCorrectModel)

        XCTAssertEqual(out, "turn on lights")
        guard case .glossaryOnly = corrector.status else {
            return XCTFail("a short Latin translation must be rejected")
        }
    }

    func testShortLatinSpellingAndPunctuationStillPass() async {
        let corrector = plainCorrector()
        corrector.modelStandIn = { _ in "Open files." }

        let out = await corrector.correct("open files", language: "en", mode: .fastCorrectModel)

        XCTAssertEqual(out, "Open files.")
        XCTAssertEqual(corrector.status, .full)
    }

    func testShortLatinBrandNameStillPasses() async {
        let corrector = plainCorrector()
        corrector.modelStandIn = { _ in "Open GitHub." }

        let out = await corrector.correct("open GitHub", language: "en", mode: .fastCorrectModel)

        XCTAssertEqual(out, "Open GitHub.")
        XCTAssertEqual(corrector.status, .full)
    }

    func testShortMixedLanguageInputKeepsTheEmbeddedBrand() async {
        let corrector = plainCorrector()
        corrector.modelStandIn = { _ in "Відкрий GitHub." }

        let out = await corrector.correct("відкрий GitHub", language: nil, mode: .fastCorrectModel)

        XCTAssertEqual(out, "Відкрий GitHub.")
        XCTAssertEqual(corrector.status, .full)
    }

    private func plainCorrector() -> TextCorrector {
        TextCorrector(
            termFixer: TermFixer(glossary: TermFixer.Glossary(terms: [], aliases: [:], keep: [])),
            defaults: isolatedDefaults()
        )
    }

    private func isolatedDefaults() -> UserDefaults {
        let defaults = UserDefaults(suiteName: "TextCorrectorGlossaryOrderTests.\(UUID().uuidString)")!
        defaults.set(true, forKey: "glossary.enabled")
        return defaults
    }
}
