import AppKit
import XCTest
@testable import AEDWhisper

@MainActor
final class OverlayRefiningTests: XCTestCase {

    /// The third tap and the stray-tap cleanup arrive on the same key release:
    /// the cleanup calls hide() one frame after the glow appears. That is why the
    /// white notch used to blink once and vanish while the model was still
    /// working.
    func testRefiningSurvivesAnOrdinaryHide() {
        let controller = OverlayController { _ in }
        controller.showRefining(message: nil)
        XCTAssertTrue(controller.isPresenting)

        controller.hide()
        XCTAssertTrue(controller.isPresenting, "an ordinary hide must not end the refining state")
    }

    func testBurstIsAllowedToEndIt() {
        let controller = OverlayController { _ in }
        controller.showRefining(message: nil)
        controller.hide(force: true)
        // The panel leaves after its exit animation, not on the call itself.
        XCTAssertFalse(waitUntilHidden(controller), "a forced hide must end the refining state")
    }

    /// Starting a new dictation still takes over the overlay immediately.
    func testANewDictationTakesOverFromRefining() {
        let controller = OverlayController { _ in }
        controller.showRefining(message: nil)
        XCTAssertTrue(controller.isShowingRefining)
        controller.show(state: .recording)
        XCTAssertTrue(controller.isPresenting)
        XCTAssertFalse(controller.isShowingRefining)
        controller.hide()
        XCTAssertFalse(waitUntilHidden(controller))
    }

    func testRecordingStartDoesNotRejectAConcurrentRefinement() throws {
        let sourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/WhisperType/AppDelegate.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "private func beginRecordingSequence()"))
        let end = try XCTUnwrap(source.range(of: "private func startRecorderAfterCue()", range: start.upperBound..<source.endIndex))
        let body = source[start.lowerBound..<end.lowerBound]
        XCTAssertFalse(body.contains("guard !isRefiningLastPaste"))
    }

    func testPendingTapActionCannotFireWhileTriggerIsHeld() throws {
        let sourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/WhisperType/AppDelegate.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "private func scheduleTapGesture("))
        let end = try XCTUnwrap(source.range(of: "private func submitAfterSingleTap()", range: start.upperBound..<source.endIndex))
        let body = source[start.lowerBound..<end.lowerBound]
        XCTAssertTrue(body.contains("guard let self, self.triggerPressedAt == nil"))
    }

    func testRefinementFallbackNeverPastesIntoANewerDictation() {
        XCTAssertTrue(RefinementDeliveryPolicy.allowsFallbackPaste(
            sourceIsCurrent: true, anotherTakeStarted: false, recordingPending: false
        ))
        XCTAssertFalse(RefinementDeliveryPolicy.allowsFallbackPaste(
            sourceIsCurrent: true, anotherTakeStarted: true, recordingPending: false
        ))
        XCTAssertFalse(RefinementDeliveryPolicy.allowsFallbackPaste(
            sourceIsCurrent: true, anotherTakeStarted: false, recordingPending: true
        ))
        XCTAssertFalse(RefinementDeliveryPolicy.allowsFallbackPaste(
            sourceIsCurrent: false, anotherTakeStarted: false, recordingPending: false
        ))
    }

    func testEndingDictationReturnsTheLearningLayerUnderIt() {
        let controller = OverlayController { _ in }
        XCTAssertTrue(controller.showLearning())
        controller.show(state: .recording)

        controller.hide()

        XCTAssertTrue(
            waitUntilShowingLearning(controller),
            "ending dictation must reveal its background learning owner"
        )
    }

    func testBurstReturnsTheBackgroundOwnerInsteadOfHidingEverything() {
        let controller = OverlayController { _ in }
        controller.showRefining(message: nil)
        XCTAssertTrue(controller.showLearning())
        controller.burst(then: 0)

        XCTAssertTrue(
            waitUntilShowingLearning(controller),
            "the refining burst must clear refining only and reveal the learning owner"
        )
    }

    func testBurstHandsItsStateToTheFullScreenPayoff() {
        var received: [OverlayState] = []
        let controller = OverlayController { received.append($0) }
        controller.showRefining(message: nil)

        controller.burst(then: 0)

        XCTAssertEqual(received, [.refining])
    }

    /// The exit animation runs before the panel is ordered out, so presence is
    /// polled rather than read once.
    private func waitUntilHidden(_ controller: OverlayController, timeout: TimeInterval = 1.5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !controller.isPresenting { return false }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return controller.isPresenting
    }

    private func waitUntilShowingLearning(_ controller: OverlayController, timeout: TimeInterval = 1.5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if controller.isShowingLearning { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return controller.isShowingLearning
    }
}
