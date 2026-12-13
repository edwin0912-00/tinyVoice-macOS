import XCTest
@testable import AEDWhisper

/// Pure arithmetic over hand-built embeddings - no audio, no models, nothing
/// that could flake. Each test is built so the property it names can only
/// pass if `SpeakerConfidence.margin` actually computes what its doc comment
/// says it computes; a stub that returns a constant, an average, or the
/// wrong speaker's distance fails at least one of these.
final class SpeakerConfidenceTests: XCTestCase {

    // MARK: - Confident end

    /// A turn identical to its own speaker's voice print, with the other
    /// speaker's print far away, scores exactly at the top of the range: the
    /// own-speaker distance is 0, so the whole ratio collapses to 1.0.
    func testIdenticalToOwnSpeakerAndFarFromOtherScoresAtTheConfidentEnd() throws {
        let ownPrint: [Float] = [1, 0, 0]
        let embedding: [Float] = [1, 0, 0]
        let otherPrint: [Float] = [-1, 0, 0] // antipodal: as far as a unit vector can get

        let confidence = SpeakerConfidence.margin(
            embedding: embedding,
            ownSpeaker: "a",
            voicePrints: ["a": ownPrint, "b": otherPrint]
        )

        XCTAssertEqual(try XCTUnwrap(confidence), 1.0, accuracy: 1e-9)
    }

    // MARK: - Unconfident end

    /// A turn sitting exactly equidistant between its own speaker and the
    /// nearest other one scores exactly 0.5 - the point at which nothing
    /// separates the two clusters for this turn. This asserts the actual
    /// value, not merely "lower than the confident case": a formula that
    /// merely tracks direction without meaning "coin toss" at its midpoint
    /// would fail here even if it still ranked cases correctly.
    func testExactlyEquidistantBetweenTwoSpeakersScoresAtTheUnconfidentEnd() throws {
        // (1,0) and (-1,0) are both distance sqrt(2) from (0,1).
        let ownPrint: [Float] = [1, 0]
        let otherPrint: [Float] = [-1, 0]
        let embedding: [Float] = [0, 1]

        let confidence = SpeakerConfidence.margin(
            embedding: embedding,
            ownSpeaker: "a",
            voicePrints: ["a": ownPrint, "b": otherPrint]
        )

        XCTAssertEqual(try XCTUnwrap(confidence), 0.5, accuracy: 1e-9)
    }

    // MARK: - Nil, never invented

    /// One speaker in the meeting: there is no *other* print to measure
    /// against, so there is no margin - `nil`, not a manufactured 1.0.
    func testOneSpeakerInTheMeetingGivesNil() {
        let confidence = SpeakerConfidence.margin(
            embedding: [1, 0, 0],
            ownSpeaker: "a",
            voicePrints: ["a": [1, 0, 0]]
        )
        XCTAssertNil(confidence)
    }

    /// An empty embedding gives `nil` - never 0.0, which would read as
    /// "confidently wrong" rather than "nothing was measured".
    func testEmptyEmbeddingGivesNil() {
        let confidence = SpeakerConfidence.margin(
            embedding: [],
            ownSpeaker: "a",
            voicePrints: ["a": [1, 0, 0], "b": [0, 1, 0]]
        )
        XCTAssertNil(confidence)
    }

    /// The meeting has other speakers, but this turn's own speaker has no
    /// voice print at all (an empty embedding for every one of their turns,
    /// or a speaker id absent from the map entirely) - still `nil`, since
    /// there is no own-side distance to form a ratio from.
    func testOwnSpeakerWithNoVoicePrintGivesNil() {
        let confidence = SpeakerConfidence.margin(
            embedding: [1, 0, 0],
            ownSpeaker: "a",
            voicePrints: ["b": [0, 1, 0]]
        )
        XCTAssertNil(confidence)
    }

    // MARK: - Nearest, not average, not second-assigned

    /// Three other speakers at three different distances from the turn's
    /// embedding: the margin must use the *nearest* one. The distances are
    /// chosen so the nearest, the average of all three, and the
    /// second-in-order speaker each produce a different confidence value -
    /// so this test can only pass if `margin` actually picks the minimum.
    func testWithThreeOrMoreSpeakersMarginUsesTheNearestOtherNotTheAverageOrSecond() {
        // All vectors are 2D unit vectors at the stated angle from 0 radians,
        // so the Euclidean distance between any two is the closed-form
        // 2*sin(|angle difference| / 2) - computed independently below, not
        // by calling anything in SpeakerConfidence.
        func unitVector(radians: Double) -> [Float] {
            [Float(cos(radians)), Float(sin(radians))]
        }
        func chordDistance(_ a: Double, _ b: Double) -> Double {
            2 * abs(sin((a - b) / 2))
        }

        let embeddingAngle = 0.0
        let ownAngle = Double.pi / 2 // 90 degrees
        let secondAngle = 5 * Double.pi / 6 // 150 degrees - first "other" speaker heard
        let nearestAngle = Double.pi / 6 // 30 degrees - the actual closest other speaker
        let farAngle = 175 * Double.pi / 180 // 175 degrees - the farthest

        let embedding = unitVector(radians: embeddingAngle)
        let voicePrints: [String: [Float]] = [
            "own": unitVector(radians: ownAngle),
            "second": unitVector(radians: secondAngle),
            "nearest": unitVector(radians: nearestAngle),
            "far": unitVector(radians: farAngle)
        ]

        let ownDistance = chordDistance(embeddingAngle, ownAngle)
        let nearestDistance = chordDistance(embeddingAngle, nearestAngle)
        let secondDistance = chordDistance(embeddingAngle, secondAngle)
        let farDistance = chordDistance(embeddingAngle, farAngle)
        let averageOfOthers = (nearestDistance + secondDistance + farDistance) / 3

        let expectedUsingNearest = nearestDistance / (ownDistance + nearestDistance)
        let expectedUsingAverage = averageOfOthers / (ownDistance + averageOfOthers)
        let expectedUsingSecond = secondDistance / (ownDistance + secondDistance)

        // The three candidate answers must actually differ, or this test
        // would not be able to tell them apart.
        XCTAssertGreaterThan(abs(expectedUsingNearest - expectedUsingAverage), 0.05)
        XCTAssertGreaterThan(abs(expectedUsingNearest - expectedUsingSecond), 0.05)

        let confidence = try! XCTUnwrap(SpeakerConfidence.margin(
            embedding: embedding,
            ownSpeaker: "own",
            voicePrints: voicePrints
        ))

        // A looser tolerance than the other tests here: the vectors are
        // irrational cosine/sine values stored in `Float`, so a few bits of
        // rounding are expected before this is compared against the
        // `Double`-precision closed-form distance computed independently
        // above - the point of this test is the choice of nearest-vs-average
        // vs-second, not sub-epsilon float equality.
        XCTAssertEqual(confidence, expectedUsingNearest, accuracy: 1e-5)
        XCTAssertNotEqual(confidence, expectedUsingAverage, accuracy: 1e-3)
        XCTAssertNotEqual(confidence, expectedUsingSecond, accuracy: 1e-3)
    }

    // MARK: - Metric matches the clustering's own notion of distance

    /// The distance is Euclidean over embeddings normalized to unit length
    /// first - not raw Euclidean distance over whatever scale the caller
    /// happened to hand in. Each of the three vectors below is rescaled by
    /// its *own*, different factor; a raw (non-normalized) Euclidean
    /// distance would come out different once own, other, and the turn's
    /// embedding no longer share one scale, while unit normalization divides
    /// each vector's own scale straight back out and leaves the ratio
    /// unchanged.
    func testDistanceIsOverUnitNormalizedEmbeddingsNotRawScale() {
        let ownPrint: [Float] = [1, 0, 0]
        let otherPrint: [Float] = [-1, 0, 0]
        let embedding: [Float] = [1, 0, 0]

        let baseline = try! XCTUnwrap(SpeakerConfidence.margin(
            embedding: embedding, ownSpeaker: "a", voicePrints: ["a": ownPrint, "b": otherPrint]
        ))

        let scaled = try! XCTUnwrap(SpeakerConfidence.margin(
            embedding: embedding.map { $0 * 50 },
            ownSpeaker: "a",
            voicePrints: ["a": ownPrint.map { $0 * 7 }, "b": otherPrint.map { $0 * 0.02 }]
        ))
        XCTAssertEqual(baseline, scaled, accuracy: 1e-9)
    }
}
