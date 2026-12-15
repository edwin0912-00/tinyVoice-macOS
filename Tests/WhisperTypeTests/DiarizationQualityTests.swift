import XCTest
import FluidAudio
@testable import AEDWhisper

/// No audio anywhere in this file - every reference and hypothesis below is a
/// hand-built literal, exactly what the project decision log asked for before any
/// number gets pinned: a test that holds a claim, not a probe against one
/// person's recording. The probe that reads real files is
/// `DiarizerFixtureProbeTests`, gated behind `TINYVOICE_PROBE=1`.
final class DiarizationQualityTests: XCTestCase {

    // MARK: - Reference format round trip

    func testReferenceRoundTripsIncludingASpeakerWithSeparatedTurns() throws {
        // SPK1 speaks, yields to SPK2, then speaks again later - the case a
        // naive "one block per speaker" writer would collapse into one turn
        // and lose the gap.
        let original = [
            DERSpeakerSegment(speaker: "SPK1", start: 0.0, end: 2.0),
            DERSpeakerSegment(speaker: "SPK2", start: 2.0, end: 5.0),
            DERSpeakerSegment(speaker: "SPK1", start: 5.5, end: 7.25),
        ]

        let rttm = DiarizationReference.write(original)
        let parsed = try DiarizationReference.parse(rttm)

        XCTAssertEqual(parsed, original)
    }

    func testReferenceParserIgnoresBlankLinesAndComments() throws {
        let rttm = """
        # hand-labelled reference for fixture X
        SPEAKER reference 1 0.000 2.000 <NA> <NA> SPK1 <NA> <NA>

        SPEAKER reference 1 2.000 3.000 <NA> <NA> SPK2 <NA> <NA>
        """
        let parsed = try DiarizationReference.parse(rttm)
        XCTAssertEqual(parsed.count, 2)
        XCTAssertEqual(parsed[0].speaker, "SPK1")
        XCTAssertEqual(parsed[1].speaker, "SPK2")
    }

    // MARK: - Malformed lines are rejected, not skipped

    func testMalformedReferenceLineIsRejectedWithAReason() {
        let cases: [(line: String, expectedReasonSubstring: String)] = [
            ("SPEAKER reference 1 0.000 <NA> <NA> SPK1 <NA> <NA>", "10 space-separated fields"),
            ("SPEAKER reference 1 not-a-number 2.000 <NA> <NA> SPK1 <NA> <NA>", "not a number"),
            ("SPEAKER reference 1 0.000 -1.000 <NA> <NA> SPK1 <NA> <NA>", "positive number"),
            ("SPEAKER reference 1 0.000 2.000 <NA> <NA> <NA> <NA> <NA>", "placeholder"),
            ("SPKR reference 1 0.000 2.000 <NA> <NA> SPK1 <NA> <NA>", "first field must be SPEAKER"),
        ]
        for (line, expectedReasonSubstring) in cases {
            XCTAssertThrowsError(try DiarizationReference.parse(line), "line: \(line)") { error in
                guard let refError = error as? DiarizationReferenceError else {
                    XCTFail("expected DiarizationReferenceError, got \(error)")
                    return
                }
                XCTAssertTrue(
                    refError.description.contains(expectedReasonSubstring),
                    "expected reason containing \"\(expectedReasonSubstring)\", got: \(refError.description)")
            }
        }
    }

    func testMalformedLineIsNotSilentlySkipped() {
        // Two good lines bracket one bad one. A parser that skips malformed
        // lines instead of rejecting them would return 2 turns here and look
        // like it worked.
        let rttm = """
        SPEAKER reference 1 0.000 2.000 <NA> <NA> SPK1 <NA> <NA>
        this line is not RTTM at all
        SPEAKER reference 1 2.000 3.000 <NA> <NA> SPK2 <NA> <NA>
        """
        XCTAssertThrowsError(try DiarizationReference.parse(rttm)) { error in
            guard let refError = error as? DiarizationReferenceError else {
                XCTFail("expected DiarizationReferenceError, got \(error)")
                return
            }
            if case let .malformedLine(number, _, _) = refError {
                XCTAssertEqual(number, 2, "the bad line is the second one in the file")
            }
        }
    }

    // MARK: - Speaker-count confusion

    func testSpeakerCountConfusionOnHandBuiltCounts() {
        let observations = [
            SpeakerCountObservation(recording: "match-2", trueCount: 2, predictedCount: 2),
            SpeakerCountObservation(recording: "collapsed-3-to-1", trueCount: 3, predictedCount: 1),
            SpeakerCountObservation(recording: "split-1-to-3", trueCount: 1, predictedCount: 3),
            SpeakerCountObservation(recording: "match-2-again", trueCount: 2, predictedCount: 2),
            SpeakerCountObservation(recording: "match-3", trueCount: 3, predictedCount: 3),
        ]
        let confusion = SpeakerCountConfusion(observations)

        XCTAssertEqual(confusion.total, 5)
        XCTAssertEqual(confusion.exactMatches, 3)
        XCTAssertEqual(confusion.exactMatchRate, 0.6, accuracy: 0.0001)

        // Prediction falls short of truth.
        XCTAssertEqual(confusion.underCounted.map(\.recording), ["collapsed-3-to-1"])
        // Prediction exceeds truth.
        XCTAssertEqual(confusion.overCounted.map(\.recording), ["split-1-to-3"])

        XCTAssertEqual(confusion.count(trueCount: 2, predictedCount: 2), 2)
        XCTAssertEqual(confusion.count(trueCount: 3, predictedCount: 1), 1)
        XCTAssertEqual(confusion.count(trueCount: 1, predictedCount: 3), 1)
        XCTAssertEqual(confusion.count(trueCount: 3, predictedCount: 3), 1)
        // A cell nobody landed in reads as zero, not missing.
        XCTAssertEqual(confusion.count(trueCount: 5, predictedCount: 5), 0)
    }

    // MARK: - DER, worked out by hand

    /// Reference: SPK1 speaks 0-4s, SPK2 speaks 4-8s (8s of ref speech total,
    /// no overlap, 8-9s is ref silence).
    ///
    /// Hypothesis: A 0-3s (correctly overlaps SPK1 for 3s), then nothing
    /// 3-4s (a 1s miss - the hypothesis fell silent while SPK1 was still
    /// talking), B 4-6s (correctly overlaps SPK2 for 2s), A again 6-8s (A's
    /// total overlap is 3s with SPK1 and 2s with SPK2, so the optimal
    /// mapping still sends A to SPK1 - which makes this stretch, where SPK2
    /// is actually talking, a 2s confusion rather than a correct match), and
    /// C 8-9s (a 1s false alarm - the hypothesis reports a speaker where the
    /// reference has silence).
    ///
    /// Worked by hand: miss = 1s, false alarm = 1s, confusion = 2s, total
    /// ref speech = 8s, DER = (1 + 1 + 2) / 8 = 0.5.
    func testDERComponentsOnAHandComputedPair() {
        let reference = [
            DERSpeakerSegment(speaker: "SPK1", start: 0, end: 4),
            DERSpeakerSegment(speaker: "SPK2", start: 4, end: 8),
        ]
        let hypothesis = [
            DERSpeakerSegment(speaker: "A", start: 0, end: 3),
            DERSpeakerSegment(speaker: "B", start: 4, end: 6),
            DERSpeakerSegment(speaker: "A", start: 6, end: 8),
            DERSpeakerSegment(speaker: "C", start: 8, end: 9),
        ]

        // frameStep 1.0 with every boundary an integer second removes any
        // floating-point rounding at the frame grid - the numbers above were
        // worked out assuming exact 1s frames, and a finer default grid
        // would only reintroduce risk this test does not need to take.
        let result = DiarizationQuality.der(reference: reference, hypothesis: hypothesis, frameStep: 1.0)

        XCTAssertEqual(result.miss, 1.0, accuracy: 0.0001)
        XCTAssertEqual(result.falseAlarm, 1.0, accuracy: 0.0001)
        XCTAssertEqual(result.confusion, 2.0, accuracy: 0.0001)
        XCTAssertEqual(result.totalRefSpeech, 8.0, accuracy: 0.0001)
        XCTAssertEqual(result.der, 0.5, accuracy: 0.0001)

        // The mapping is the renaming DER scored under: A -> SPK1, B -> SPK2.
        // C drew no reference partner (zero overlap with everyone) and is
        // correctly absent from the mapping rather than forced onto one.
        XCTAssertEqual(result.mapping["A"], "SPK1")
        XCTAssertEqual(result.mapping["B"], "SPK2")
        XCTAssertNil(result.mapping["C"])
    }

    /// A diarizer is not required to guess anyone's name - `DERResult.mapping`
    /// is the Hungarian renaming that lets a hypothesis using the reference's
    /// own labels, but swapped, score exactly as well as one that happened to
    /// pick matching labels. If this ever regressed to plain label equality,
    /// the swapped case below would score close to 100% DER instead of 0%.
    func testOptimalMappingScoresSwappedLabelsTheSameAsMatchingLabels() {
        let reference = [
            DERSpeakerSegment(speaker: "SPK1", start: 0, end: 5),
            DERSpeakerSegment(speaker: "SPK2", start: 5, end: 10),
        ]
        let matchingLabels = [
            DERSpeakerSegment(speaker: "SPK1", start: 0, end: 5),
            DERSpeakerSegment(speaker: "SPK2", start: 5, end: 10),
        ]
        // Same partition of time, but the diarizer's own arbitrary labels -
        // and, worse, its labels happen to collide with the reference's
        // under the wrong assignment.
        let arbitraryLabels = [
            DERSpeakerSegment(speaker: "X", start: 0, end: 5),
            DERSpeakerSegment(speaker: "Y", start: 5, end: 10),
        ]
        let swappedReferenceLabels = [
            DERSpeakerSegment(speaker: "SPK2", start: 0, end: 5),
            DERSpeakerSegment(speaker: "SPK1", start: 5, end: 10),
        ]

        let matchingResult = DiarizationQuality.der(
            reference: reference, hypothesis: matchingLabels, frameStep: 1.0)
        let arbitraryResult = DiarizationQuality.der(
            reference: reference, hypothesis: arbitraryLabels, frameStep: 1.0)
        let swappedResult = DiarizationQuality.der(
            reference: reference, hypothesis: swappedReferenceLabels, frameStep: 1.0)

        XCTAssertEqual(matchingResult.der, 0.0, accuracy: 0.0001)
        XCTAssertEqual(arbitraryResult.der, 0.0, accuracy: 0.0001)
        XCTAssertEqual(swappedResult.der, 0.0, accuracy: 0.0001)

        // And the mapping shows its work: the swapped case really did map
        // hyp "SPK2" onto ref "SPK1", not coast on the labels already
        // matching.
        XCTAssertEqual(swappedResult.mapping["SPK2"], "SPK1")
        XCTAssertEqual(swappedResult.mapping["SPK1"], "SPK2")
    }

    // MARK: - Quality band calibration

    func testQualityBandClassification() {
        XCTAssertEqual(DiarizationQualityBand.classify(der: 0.0), .good)
        XCTAssertEqual(DiarizationQualityBand.classify(der: 0.25), .good)
        XCTAssertEqual(DiarizationQualityBand.classify(der: 0.3), .borderline)
        XCTAssertEqual(DiarizationQualityBand.classify(der: 0.5), .notSeparating)
        XCTAssertEqual(DiarizationQualityBand.classify(der: 1.0), .notSeparating)
    }
}
