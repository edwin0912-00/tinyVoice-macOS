import XCTest
@testable import AEDWhisper

final class TapGestureDetectorTests: XCTestCase {

    private let start = Date(timeIntervalSince1970: 1_000_000)

    /// The gesture as it is actually performed: two sharp taps in a row. The first
    /// attempt at this feature measured taps inside the recording pipeline, where
    /// a press this short is cancelled before the recorder starts — so nothing
    /// ever fired and the user still had to use the menu.
    func testTwoSharpTapsAskForARepeatedPaste() {
        var detector = TapGestureDetector()
        XCTAssertEqual(detector.register(held: 0.04, at: start), .awaitSingleTap)
        XCTAssertEqual(detector.register(held: 0.05, at: start.addingTimeInterval(0.18)),
                       .awaitDoubleTap)
    }

    /// A deliberately slow double tap — not asserted on the exact 0.6 s boundary,
    /// which floating point cannot represent and no hand can hit anyway.
    func testASlowDoubleTapStillCounts() {
        var detector = TapGestureDetector()
        _ = detector.register(held: 0.02, at: start)
        XCTAssertEqual(detector.register(held: 0.02, at: start.addingTimeInterval(0.55)),
                       .awaitDoubleTap)
    }

    /// Three taps are the only gesture that can act immediately: nothing can
    /// follow them.
    func testThreeTapsRefineAtOnce() {
        var detector = TapGestureDetector()
        XCTAssertEqual(detector.register(held: 0.03, at: start), .awaitSingleTap)
        XCTAssertEqual(detector.register(held: 0.03, at: start.addingTimeInterval(0.15)),
                       .awaitDoubleTap)
        XCTAssertEqual(detector.register(held: 0.03, at: start.addingTimeInterval(0.30)),
                       .refineLastPaste)
    }

    /// Three fast taps in a row are hard to perform, so once a run has started
    /// the next tap is allowed to be slower than the first pair.
    func testTheThirdTapMayBeSlow() {
        var detector = TapGestureDetector()
        _ = detector.register(held: 0.03, at: start)
        _ = detector.register(held: 0.03, at: start.addingTimeInterval(0.3))
        XCTAssertEqual(detector.register(held: 0.03, at: start.addingTimeInterval(1.3)),
                       .refineLastPaste)
    }

    /// But not arbitrarily slow: a tap after the wider window starts over.
    func testAVerySlowThirdTapStartsANewGesture() {
        var detector = TapGestureDetector()
        _ = detector.register(held: 0.03, at: start)
        _ = detector.register(held: 0.03, at: start.addingTimeInterval(0.3))
        XCTAssertEqual(detector.register(held: 0.03, at: start.addingTimeInterval(1.8)),
                       .awaitSingleTap)
    }

    /// The second tap keeps the tighter window, so a single tap still submits
    /// without a long pause.
    func testTheSecondTapKeepsTheShortWindow() {
        var detector = TapGestureDetector()
        _ = detector.register(held: 0.03, at: start)
        XCTAssertEqual(detector.register(held: 0.03, at: start.addingTimeInterval(0.9)),
                       .awaitSingleTap)
    }

    /// A fourth tap starts a fresh gesture rather than refining twice.
    func testAFourthTapStartsOver() {
        var detector = TapGestureDetector()
        _ = detector.register(held: 0.03, at: start)
        _ = detector.register(held: 0.03, at: start.addingTimeInterval(0.15))
        _ = detector.register(held: 0.03, at: start.addingTimeInterval(0.30))
        XCTAssertEqual(detector.register(held: 0.03, at: start.addingTimeInterval(0.45)),
                       .awaitSingleTap)
    }

    /// A single tap cannot act immediately: it is still possibly the first tap of
    /// a longer gesture.
    func testOneTapWaitsBeforeItMeansAnything() {
        var detector = TapGestureDetector()
        XCTAssertEqual(detector.register(held: 0.05, at: start), .awaitSingleTap)
    }

    func testTapsTooFarApartAreSeparateGestures() {
        var detector = TapGestureDetector()
        _ = detector.register(held: 0.05, at: start)
        XCTAssertEqual(detector.register(held: 0.05, at: start.addingTimeInterval(1.2)),
                       .awaitSingleTap)
    }

    func testDictationIsNeverAGesture() {
        var detector = TapGestureDetector()
        XCTAssertEqual(detector.register(held: 4.0, at: start), .none)
        XCTAssertEqual(detector.register(held: 12.0, at: start.addingTimeInterval(0.3)), .none)
    }

    /// Tap, then speak: the pending gesture must be withdrawn, or Return would be
    /// sent in the middle of dictating.
    func testATapFollowedBySpeechCancelsTheGesture() {
        var detector = TapGestureDetector()
        _ = detector.register(held: 0.05, at: start)
        XCTAssertEqual(detector.register(held: 3.0, at: start.addingTimeInterval(0.2)),
                       .cancelPendingTap)
        XCTAssertEqual(detector.register(held: 0.05, at: start.addingTimeInterval(3.4)),
                       .awaitSingleTap)
    }

    func testResetForgetsAPendingTap() {
        var detector = TapGestureDetector()
        _ = detector.register(held: 0.05, at: start)
        detector.reset()
        XCTAssertEqual(detector.register(held: 0.05, at: start.addingTimeInterval(0.2)),
                       .awaitSingleTap)
    }

    /// A missing key-down timestamp must be treated as a long hold, never as a tap.
    func testUnknownHoldIsNotAGesture() {
        var detector = TapGestureDetector()
        XCTAssertEqual(detector.register(held: .greatestFiniteMagnitude, at: start), .none)
    }

    // MARK: - Submit window

    func testTapJustAfterAPasteSubmits() {
        XCTAssertTrue(RecordingDurationPolicy.isWithinSubmitWindow(sincePaste: 0.7))
        XCTAssertTrue(RecordingDurationPolicy.isWithinSubmitWindow(sincePaste: 5))
    }

    /// Outside the window a stray tap must never fire Return into whatever the
    /// user happens to be looking at.
    func testTapLongAfterAPasteDoesNothing() {
        XCTAssertFalse(RecordingDurationPolicy.isWithinSubmitWindow(sincePaste: 5.5))
        XCTAssertFalse(RecordingDurationPolicy.isWithinSubmitWindow(sincePaste: 600))
    }
}
