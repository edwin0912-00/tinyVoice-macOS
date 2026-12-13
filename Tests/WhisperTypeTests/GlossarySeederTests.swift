import XCTest
@testable import AEDWhisper

/// Pure-logic coverage for `GlossarySeeder`: the diff/filter that turns a
/// raw/corrected pair into (or refuses to turn it into) a glossary
/// candidate, the sighting count across dictations, and the JSON shape
/// `GlossaryTeacher.writeGlossary` expects to merge later. No model, no
/// Ollama, no filesystem beyond a scratch directory - the real pass
/// (`GlossarySeeder.run`, which does need Ollama) is
/// `GlossarySeedProbeTests`, gated behind `TINYVOICE_PROBE=1`.
final class GlossarySeederTests: XCTestCase {

    // MARK: - The pair filter

    func testAcceptsNameGarbledAsCyrillicIntoLatin() {
        let pairs = GlossarySeeder.candidatePairs(
            raw: "Я використовую клод для цього.",
            corrected: "Я використовую Claude для цього."
        )
        XCTAssertEqual(pairs.count, 1)
        XCTAssertEqual(pairs.first?.source, "клод")
        XCTAssertEqual(pairs.first?.replacement, "Claude")
    }

    func testAcceptsOneSourceWordBecomingTwoReplacementWords() {
        let pairs = GlossarySeeder.candidatePairs(
            raw: "Купи новий макміні для студії.",
            corrected: "Купи новий Mac Mini для студії."
        )
        XCTAssertEqual(pairs.count, 1)
        XCTAssertEqual(pairs.first?.source, "макміні")
        XCTAssertEqual(pairs.first?.replacement, "Mac Mini")
    }

    func testRejectsPlainUkrainianRespelling() {
        // "відразу" -> "одразу" is the corrector doing its job, not a name
        // surfacing - the replacement carries no Latin letter, digit or
        // capital, so it must never reach the glossary.
        let pairs = GlossarySeeder.candidatePairs(
            raw: "Ми зробимо це відразу.",
            corrected: "Ми зробимо це одразу."
        )
        XCTAssertTrue(pairs.isEmpty)
    }

    func testRejectsPunctuationOnlyChange() {
        // Punctuation is stripped before words are even compared, so a
        // period turning into an exclamation mark never produces a block
        // at all.
        let pairs = GlossarySeeder.candidatePairs(
            raw: "Привіт, друже!",
            corrected: "Привіт, друже."
        )
        XCTAssertTrue(pairs.isEmpty)
    }

    func testRejectsLeadingCapitalAsSoleEvidence() {
        // Measured on the real 447-dictation pass: "текси" -> "Тексти" is the
        // full model applying ordinary Ukrainian sentence-case
        // capitalisation, not a name surfacing - it must not pass on a
        // leading capital alone. (The words differ by more than case, so
        // this is not the same case as testRejectsCaseOnlyChange.)
        let pairs = GlossarySeeder.candidatePairs(
            raw: "Далі йдуть текси для сайту.",
            corrected: "Далі йдуть Тексти для сайту."
        )
        XCTAssertTrue(pairs.isEmpty)
    }

    func testRejectsLeadingCapitalEvenWhenSourceWasAlreadyCapitalized() {
        // Measured on the real pass: "Текси" -> "Тексти" and "Словный" ->
        // "Сложный" both had a source word that was *already* capitalised in
        // the raw dictation - because it was the first word of a sentence,
        // not because it is a name. A leading capital on both sides is not
        // evidence either; only a mid-word capital or an ASCII/digit is.
        let pairs = GlossarySeeder.candidatePairs(
            raw: "Текси значення змінюємо. Просто підпорядковуємо законам.",
            corrected: "Тексти значення змінюємо. Просто підпорядковуємо законам."
        )
        XCTAssertTrue(pairs.isEmpty)
    }

    func testAcceptsMidWordCapitalAsEvidence() {
        // A capital that is not simply the first letter (a camelCase-shaped
        // spelling) is real evidence on its own, even with no ASCII letter
        // or digit in this particular replacement and even though the
        // letters themselves also changed (so this does not trip the
        // case-only guard).
        let pairs = GlossarySeeder.candidatePairs(
            raw: "Дивись на гітхабу постійно.",
            corrected: "Дивись на ГітХаб постійно."
        )
        XCTAssertEqual(pairs.first?.replacement, "ГітХаб")
    }

    func testRejectsCaseOnlyChange() {
        // Same letters, only the capitalisation moved - explicitly refused
        // by rule (ii), not accidentally accepted because the replacement
        // happens to carry an uppercase letter.
        let pairs = GlossarySeeder.candidatePairs(
            raw: "whisper тестує це.",
            corrected: "Whisper тестує це."
        )
        XCTAssertTrue(pairs.isEmpty)
    }

    func testRejectsMultiWordSourceReplacement() {
        // Two source words becoming one is a clause-level edit, not a
        // glossary pair - rule (i) restricts the source side to exactly one
        // word.
        let pairs = GlossarySeeder.candidatePairs(
            raw: "піш апі магніфік",
            corrected: "Push API Magnific"
        )
        XCTAssertTrue(pairs.isEmpty)
    }

    func testRejectsThreeWordReplacement() {
        let pairs = GlossarySeeder.candidatePairs(
            raw: "запусти елевенлабс зараз",
            corrected: "запусти Eleven Labs Dubbing зараз"
        )
        XCTAssertTrue(pairs.isEmpty)
    }

    func testUnrelatedSentenceProducesNoPairs() {
        let pairs = GlossarySeeder.candidatePairs(
            raw: "Це звичайне речення без жодних змін.",
            corrected: "Це звичайне речення без жодних змін."
        )
        XCTAssertTrue(pairs.isEmpty)
    }

    // MARK: - Sighting counts

    func testTallyCountsIndependentDictationsNotOccurrences() {
        let entries: [(raw: String, corrected: String)] = [
            (raw: "Я використовую клод для цього.", corrected: "Я використовую Claude для цього."),
            (raw: "Клод, а потім клод знову.", corrected: "Claude, а потім Claude знову."),
            (raw: "Купи новий макміні.", corrected: "Купи новий Mac Mini.")
        ]
        let pairs = GlossarySeeder.tally(entries: entries)
        let claude = pairs.first { $0.source == "клод" }
        XCTAssertEqual(claude?.sightings, 2, "two dictations taught it, even though the second said it twice")
        let macMini = pairs.first { $0.source == "макміні" }
        XCTAssertEqual(macMini?.sightings, 1)
    }

    func testTallyKeepsFirstExampleSentence() {
        let entries: [(raw: String, corrected: String)] = [
            (raw: "Перше речення про клод.", corrected: "Перше речення про Claude."),
            (raw: "Друге речення про клод.", corrected: "Друге речення про Claude.")
        ]
        let pairs = GlossarySeeder.tally(entries: entries)
        XCTAssertEqual(pairs.first?.example, "Перше речення про клод.")
    }

    // MARK: - Verdicts

    func testVerdictAcceptsOnTwoSightings() {
        let pair = GlossarySeeder.Pair(source: "клод", replacement: "Claude", sightings: 2, example: "x")
        XCTAssertEqual(GlossarySeeder.verdict(for: pair, knownReplacements: []), "accept")
    }

    func testVerdictAcceptsOnKnownReplacementEvenAtOneSighting() {
        let pair = GlossarySeeder.Pair(source: "візпер", replacement: "Whisper", sightings: 1, example: "x")
        XCTAssertEqual(
            GlossarySeeder.verdict(for: pair, knownReplacements: ["whisper"]),
            "accept"
        )
    }

    func testVerdictReviewsOnOneUnknownSighting() {
        let pair = GlossarySeeder.Pair(source: "макміні", replacement: "Mac Mini", sightings: 1, example: "x")
        XCTAssertEqual(GlossarySeeder.verdict(for: pair, knownReplacements: []), "review")
    }

    // MARK: - Known names (1b)

    func testClaimSubjectsNeedTwoIndependentClaims() {
        let names = GlossarySeeder.claimSubjectCandidates([
            "Ми обговорили Проєкт Аврора вчора.",
            "Проєкт Аврора запускається наступного тижня.",
            "Ще одне речення без нічого спільного."
        ])
        let terms = names.map(\.term)
        XCTAssertTrue(terms.contains("Проєкт"))
        XCTAssertTrue(terms.contains("Аврора"))
    }

    func testClaimSubjectSeenOnceIsDropped() {
        let names = GlossarySeeder.claimSubjectCandidates([
            "Одна згадка Оріона тут.",
            "Зовсім інше речення."
        ])
        XCTAssertTrue(names.isEmpty)
    }

    // MARK: - JSON shape

    func testSeedOutputEncodesInGlossaryShape() throws {
        let pairs = [
            GlossarySeeder.Pair(source: "клод", replacement: "Claude", sightings: 2, example: "x"),
            GlossarySeeder.Pair(source: "макміні", replacement: "Mac Mini", sightings: 1, example: "y")
        ]
        let names = [
            GlossarySeeder.NameCandidate(term: "Nadia", sightings: 1, origin: "speaker"),
            GlossarySeeder.NameCandidate(term: "Оріон", sightings: 3, origin: "claim")
        ]
        let seed = GlossarySeeder.buildSeedOutput(pairs: pairs, names: names, knownReplacements: [])

        // Two-sighting pair is accepted; one-sighting, unknown pair is not.
        XCTAssertEqual(seed.aliases, ["клод": "Claude"])
        // The speaker name is a term; the claim-derived name is review-only
        // and stays out of the merge-ready JSON.
        XCTAssertEqual(seed.terms, ["Nadia"])
        XCTAssertEqual(seed.keep, [])

        let data = try JSONEncoder().encode(seed)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(Set(object?.keys.map { $0 } ?? []), ["aliases", "terms", "keep"])
        XCTAssertEqual((object?["aliases"] as? [String: String]), ["клод": "Claude"])
        XCTAssertEqual((object?["terms"] as? [String]), ["Nadia"])
        XCTAssertEqual((object?["keep"] as? [String]), [])
    }

    func testSeedOutputDecodesAsTermFixerGlossary() throws {
        let seed = GlossarySeeder.SeedOutput(aliases: ["клод": "Claude"], terms: ["Nadia"], keep: [])
        let data = try JSONEncoder().encode(seed)
        let decoded = try JSONDecoder().decode(TermFixer.Glossary.self, from: data)
        XCTAssertEqual(decoded.aliases, ["клод": "Claude"])
        XCTAssertEqual(decoded.terms, ["Nadia"])
        XCTAssertEqual(decoded.keep, [])
    }
}
