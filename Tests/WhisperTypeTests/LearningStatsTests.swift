import XCTest
@testable import AEDWhisper

final class LearningStatsTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_760_000_000)

    private func entry(_ text: String, daysAgo: Double) -> TranscriptLog.Entry {
        TranscriptLog.Entry(
            date: now.addingTimeInterval(-daysAgo * 24 * 3600),
            raw: text.lowercased(),
            corrected: text
        )
    }

    func testCountsTodayAndTheWeekSeparately() {
        let stats = LearningStats.make(
            entries: [
                entry("Перше речення сьогодні.", daysAgo: 0),
                entry("Друге речення теж сьогодні, трохи довше.", daysAgo: 0),
                entry("Це було три дні тому.", daysAgo: 3),
                entry("А це місяць тому.", daysAgo: 30)
            ],
            glossary: TermFixer.Glossary(terms: [], aliases: ["візпер": "Whisper"], keep: ["ноч"]),
            candidates: [
                "сідбенс": .init(replacement: "Seedance", count: 2, firstSeen: now, lastSeen: now),
                "keep:епку": .init(replacement: "keep", count: 1, firstSeen: now, lastSeen: now)
            ],
            styleRules: ["Put a comma before що."],
            now: now
        )

        XCTAssertEqual(stats.dictationsToday, 2)
        XCTAssertEqual(stats.wordsToday, 9)
        XCTAssertEqual(stats.dictationsWeek, 3)
        XCTAssertEqual(stats.aliases, 1)
        XCTAssertEqual(stats.keptWords, 1)
        XCTAssertEqual(stats.pendingPairs, 1)
        XCTAssertEqual(stats.pendingKeeps, 1)
        XCTAssertEqual(stats.styleRules, 1)
    }

    func testHeadlineSaysSoWhenNothingWasDictated() {
        let stats = LearningStats.make(
            entries: [],
            glossary: TermFixer.Glossary(terms: [], aliases: [:]),
            candidates: [:],
            styleRules: [],
            now: now
        )
        XCTAssertEqual(stats.headline, "nothing dictated today")
        XCTAssertEqual(stats.lines.count, 5)
    }
}
