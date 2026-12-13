import XCTest
@testable import AEDWhisper

final class GlossaryAuditTests: XCTestCase {

    private let glossary = TermFixer.Glossary(
        terms: ["Whisper", "Magnific"],
        aliases: ["візпер": "Whisper", "магніфік": "Magnific", "ноча": "ноча", "скіл": "Skill"],
        keep: ["скіл"]
    )

    func testCountsHowOftenEachAliasActuallyFired() {
        let counts = GlossaryAudit.usageCounts(
            aliases: glossary.aliases,
            in: ["перевір візпер сьогодні", "візпер знову впав"]
        )
        XCTAssertEqual(counts["візпер"], 2)
        XCTAssertEqual(counts["магніфік"], 0)
    }

    /// A word that is both replaced and protected cannot be right either way, so
    /// this is the one thing the review repairs on its own.
    func testFindsAndRepairsContradictions() {
        let findings = GlossaryAudit.contradictions(in: glossary)
        XCTAssertEqual(findings.map(\.word).sorted(), ["ноча", "скіл"])

        let (repaired, applied) = GlossaryAudit.repair(glossary, findings: findings)
        XCTAssertNil(repaired.aliases["скіл"])
        XCTAssertNil(repaired.aliases["ноча"])
        XCTAssertEqual(repaired.aliases["візпер"], "Whisper")
        XCTAssertEqual(applied.map(\.word).sorted(), ["ноча", "скіл"])
    }

    func testReportsEntriesThatNeverFire() {
        let counts = GlossaryAudit.usageCounts(aliases: glossary.aliases, in: ["візпер тут"])
        let dead = GlossaryAudit.deadEntries(counts: counts, aliases: glossary.aliases)
        XCTAssertTrue(dead.contains { $0.word == "магніфік" })
        XCTAssertFalse(dead.contains { $0.word == "візпер" })
    }

    func testTermsThatSoundTheSameAreFlagged() {
        let clashing = TermFixer.Glossary(terms: ["Parakeet", "Paraket"], aliases: [:])
        XCTAssertEqual(GlossaryAudit.duplicates(in: clashing).count, 1)
        XCTAssertTrue(GlossaryAudit.duplicates(in: glossary).isEmpty)
    }

    /// The model may only comment on entries that exist; anything else it says is
    /// discarded rather than shown as a finding.
    func testSuspiciousLinesAreMatchedAgainstTheGlossary() {
        let findings = GlossaryAudit.parseSuspicious(
            """
            магніфік => not a real product name
            вигадане => invented by the model
            """,
            known: Set(glossary.aliases.keys)
        )
        XCTAssertEqual(findings.map(\.word), ["магніфік"])
        XCTAssertEqual(findings.first?.kind, .suspicious)
    }
}
