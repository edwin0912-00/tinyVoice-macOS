import XCTest
@testable import AEDWhisper

/// Synthetic examples cover punctuation stripping and sentence splitting
/// without using recorded dictation or model output.
final class TextCorrectorPunctuationGuardTests: XCTestCase {

    /// An explicit empty glossary so `glossaryFixed == input` exactly and
    /// nothing about these assertions depends on this machine's learned
    /// terms, matching `TextCorrectorGlossaryOrderTests`'s own convention.
    private func corrector() -> TextCorrector {
        TextCorrector(termFixer: TermFixer(glossary: TermFixer.Glossary(terms: [], aliases: [:], keep: [])))
    }

    private static let runOnInput =
        "Спочатку ми відкрили проект, потім знайшли баг, після цього виправили код, " +
        "написали документацію, а тепер треба написати тести."

    // MARK: - Still rejected: wholesale stripping

    func testWholesaleStrippingOnRichInputIsStillRejected() {
        let stripped =
            "Спочатку ми відкрили проект потім знайшли баг після цього виправили код " +
            "написали документацію а тепер треба написати тести"
        XCTAssertFalse(TextCorrector.preservesPunctuation(input: Self.runOnInput, output: stripped))
    }

    func testModelThatStripsPunctuationWholesaleFallsBackToGlossaryOnly() async {
        let corrector = corrector()
        corrector.modelStandIn = { text in
            text.replacingOccurrences(of: ",", with: "").replacingOccurrences(of: ".", with: "")
        }
        let out = await corrector.correct(Self.runOnInput, language: "uk", mode: .fastCorrectModel)
        XCTAssertEqual(out, Self.runOnInput, "a model that strips every mark must never reach the paste")
        guard case .glossaryOnly = corrector.status else {
            return XCTFail("expected the punctuation guard to reject, got \(corrector.status)")
        }
    }

    // MARK: - Now accepted: a genuine multi-mark rebalance

    /// Splitting a comma-spliced run-on into proper sentences folds two of
    /// its four commas into periods - correct Ukrainian, and net-neutral on
    /// total punctuation (5 marks either way), so this exercises the
    /// per-kind floor specifically, not the overall 70% total floor.
    func testGenuineRunOnSplitThatMovesTwoCommasToPeriodsIsAccepted() {
        let corrected =
            "Спочатку ми відкрили проект. Потім знайшли баг. Після цього виправили код, " +
            "написали документацію, а тепер треба написати тести."

        XCTAssertEqual(Self.runOnInput.filter { $0 == "," }.count, 4)
        XCTAssertEqual(corrected.filter { $0 == "," }.count, 2, "two of the four commas were promoted to periods")
        XCTAssertTrue(
            TextCorrector.preservesPunctuation(input: Self.runOnInput, output: corrected),
            "a comma-heavy run-on split into proper sentences must survive the guard"
        )
    }

    /// Same pair as above, pinning the arithmetic the old code used so this
    /// keeps documenting the regression even if the formula changes again
    /// later: under "survivors >= count - 1", 2 commas survived out of 4, and
    /// 2 >= 4 - 1 is false, so the old guard rejected this genuine split.
    func testTheSameSplitWouldHaveFailedTheOldFlatTolerance() {
        let survivingCommas = 2
        let originalCommas = 4
        XCTAssertFalse(survivingCommas >= originalCommas - 1)
    }

    func testGenuineRunOnSplitSurvivesTheFullCorrectionPipeline() async {
        let corrector = corrector()
        let corrected =
            "Спочатку ми відкрили проект. Потім знайшли баг. Після цього виправили код, " +
            "написали документацію, а тепер треба написати тести."
        corrector.modelStandIn = { _ in corrected }

        let out = await corrector.correct(Self.runOnInput, language: "uk", mode: .fastCorrectModel)
        XCTAssertEqual(out, corrected)
        XCTAssertEqual(corrector.status, .full)
    }

    // MARK: - One mark moved

    func testOneMarkMovedFromPeriodToCommaStillPasses() async {
        let corrector = corrector()
        let raw = "Ми обрали варіант 2. До того, щоб почати роботу, потрібен дозвіл."
        let modelOutput = "Ми обрали варіант 2, до того, щоб почати роботу, потрібен дозвіл."
        corrector.modelStandIn = { _ in modelOutput }

        XCTAssertTrue(TextCorrector.preservesPunctuation(input: raw, output: modelOutput))

        let out = await corrector.correct(raw, language: "uk", mode: .fastCorrectModel)
        XCTAssertEqual(out, modelOutput)
        XCTAssertEqual(corrector.status, .full)
    }
}
