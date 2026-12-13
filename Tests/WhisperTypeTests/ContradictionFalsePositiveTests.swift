import XCTest
@testable import AEDWhisper

/// Measures the one thing that must not happen: a pair shown as contradictory
/// that plainly is not. Real sentences, from the real dictation log on this
/// machine, paired every way round. Anything flagged here is a false positive
/// unless it genuinely contradicts.
final class ContradictionFalsePositiveTests: XCTestCase {

    func testFalsePositiveRateOnRealSentences() throws {
        guard ProcessInfo.processInfo.environment["TINYVOICE_PROBE"] == "1" else {
            throw XCTSkip("set TINYVOICE_PROBE=1")
        }
        let entries = TranscriptLog.entries(since: Date(timeIntervalSince1970: 0), now: Date())
        guard entries.count > 50 else { throw XCTSkip("log too small") }

        // Sentences, not whole dictations: a claim is one statement.
        var sentences: [String] = []
        for entry in entries {
            for piece in entry.corrected.split(whereSeparator: { ".!?".contains($0) }) {
                let text = piece.trimmingCharacters(in: .whitespacesAndNewlines)
                if text.split(separator: " ").count >= 4 { sentences.append(text) }
            }
        }
        let sample = Array(sentences.prefix(220))
        print("CONTRA sentences: \(sample.count)")

        var flagged: [(String, String)] = []
        var pairs = 0
        for i in sample.indices {
            for j in sample.indices where j > i {
                pairs += 1
                let a = ClaimExtraction.subjectKey(for: sample[i])
                let b = ClaimExtraction.subjectKey(for: sample[j])
                let shared = a.intersection(b).count
                let opposed = ClaimExtraction.polarity(of: sample[i]) != ClaimExtraction.polarity(of: sample[j])
                // Stricter: the two claims must be ABOUT the same thing, not
                // merely share two words. Jaccard over subject keys.
                _ = shared
                if ClaimExtraction.sharesSubject(a, b) && opposed {
                    flagged.append((sample[i], sample[j]))
                }
            }
        }
        let rate = Double(flagged.count) / Double(max(1, pairs)) * 100
        print(String(format: "CONTRA pairs=%d flagged=%d rate=%.4f%%", pairs, flagged.count, rate))
        for (a, b) in flagged.prefix(8) {
            print("CONTRA  first:  \(a.prefix(70))")
            print("CONTRA  second: \(b.prefix(70))")
        }

        // The bar this feature has to clear. The loose rule this replaced
        // flagged 56 of these pairs and not one was a contradiction; a feature
        // that is wrong every time it speaks teaches a person to stop looking.
        XCTAssertEqual(flagged.count, 0,
                       "contradiction detection cried wolf on real sentences")
    }
}
