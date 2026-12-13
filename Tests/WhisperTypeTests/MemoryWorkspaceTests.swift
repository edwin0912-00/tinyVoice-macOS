import XCTest
@testable import AEDWhisper

final class MemoryWorkspaceTests: XCTestCase {
    private func entry(_ text: String, minutesAgo: Double = 0) -> TranscriptLog.Entry {
        TranscriptLog.Entry(
            date: Date().addingTimeInterval(-minutesAgo * 60),
            raw: text,
            corrected: text
        )
    }

    func testSearchPrioritizesMatchingDictation() {
        let matches = MemoryWorkspace.ranked(
            entries: [entry("Зроби анімацію для AED Whisper"), entry("Купити каву")],
            query: "анімацію",
            limit: 5
        )
        XCTAssertEqual(matches.map(\.corrected), ["Зроби анімацію для AED Whisper"])
    }

    /// The defect this ranking exists for. Measured on the real 584-dictation
    /// log: "що" appears in 32% of entries, "ми" in 25%, "з" in 24%. Counting
    /// those as heavily as the one word that matters returned the noise floor
    /// for every natural question.
    func testCommonWordsDoNotDrownTheOneWordThatMatters() {
        var corpus = (0..<40).map { entry("Що ми з тобою робили в цьому місці номер \($0)") }
        corpus.append(entry("Треба поправити меню застосунку"))

        let ranking = MemoryWorkspace.rank(entries: corpus, query: "що ми робили з меню", limit: 10)

        XCTAssertEqual(ranking.entries.first?.corrected, "Треба поправити меню застосунку")
        XCTAssertTrue(ranking.terms.contains("меню"), "the rare term must carry the search")
        XCTAssertFalse(ranking.terms.contains("ми"), "a term in a quarter of the corpus is noise")
        XCTAssertLessThan(ranking.entries.count, 10, "filler words must not pull in the whole corpus")
    }

    /// Dictated Ukrainian inflects everything, so the query and the entry rarely
    /// share an exact word.
    func testInflectedFormsStillMatch() {
        let corpus = [entry("Навчання словника працює двічі на добу"), entry("Купити каву")]
        let ranking = MemoryWorkspace.rank(entries: corpus, query: "словником", limit: 5)
        XCTAssertEqual(ranking.entries.map(\.corrected), ["Навчання словника працює двічі на добу"])
    }

    /// A question made only of filler still gets answered rather than silently
    /// returning nothing.
    func testAQuestionOfOnlyCommonWordsStillReturnsSomething() {
        let corpus = (0..<5).map { entry("Ми з тобою це вже робили \($0)") }
        let ranking = MemoryWorkspace.rank(entries: corpus, query: "ми це", limit: 5)
        XCTAssertFalse(ranking.entries.isEmpty)
    }

    func testAQueryThatMatchesNothingReturnsNothing() {
        let corpus = [entry("Зроби анімацію"), entry("Купити каву")]
        XCTAssertTrue(MemoryWorkspace.rank(entries: corpus, query: "гелікоптер", limit: 5).entries.isEmpty)
    }

    func testTaskCandidatesFindActionableDictationAndDeduplicate() {
        let candidates = MemoryWorkspace.taskCandidates(in: [
            entry("Зроби Meeting Mode. Перевір анімацію."),
            entry("Зроби Meeting Mode.")
        ])
        XCTAssertEqual(candidates.map(\.text), ["Зроби Meeting Mode", "Перевір анімацію"])
    }
}
