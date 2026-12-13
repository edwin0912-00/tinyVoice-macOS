import AppKit
import XCTest
@testable import AEDWhisper

@MainActor
final class OverlayMeetingTests: XCTestCase {

    /// A meeting can run for an hour, so the one thing that must never happen is
    /// the glow being cleared by ordinary cleanup, the way the refine glow once
    /// was by the key release that started it.
    func testMeetingOverlaySurvivesOrdinaryHides() {
        let controller = OverlayController { _ in }
        controller.showMeeting()
        XCTAssertTrue(controller.isPresenting)

        controller.hide()
        controller.hide()
        XCTAssertTrue(controller.isPresenting, "a meeting must outlive an ordinary hide")
    }

    func testSummarizingAlsoHoldsTheOverlay() {
        let controller = OverlayController { _ in }
        controller.showMeeting()
        controller.showMeetingSummarizing()
        controller.hide()
        XCTAssertTrue(controller.isPresenting)
    }

    /// The burst is the end of the meeting: it is allowed to close what nothing
    /// else may.
    func testTheBurstEndsIt() {
        let controller = OverlayController { _ in }
        controller.showMeetingSummarizing()
        controller.burst(then: 0)
        XCTAssertFalse(waitUntilHidden(controller), "the summary landing must end the glow")
    }

    func testTransientMessageReturnsTheMeetingLayerUnderIt() {
        let controller = OverlayController { _ in }
        controller.showMeeting()
        controller.showMessage("Saved", isListening: false)

        controller.hide()
        controller.hide()

        XCTAssertTrue(
            staysPresent(controller),
            "dismissing a transient message must reveal the meeting owner"
        )
    }

    func testOldMessageTimerCannotHideANewerDictation() {
        let controller = OverlayController { _ in }
        controller.showLearning()
        let oldMessage = controller.showMessage("Old status", isListening: false)
        controller.show(state: .recording)

        controller.hideMessage(oldMessage)

        XCTAssertFalse(controller.isShowingLearning, "the newer recording must still own the notch")
        controller.hide()
        XCTAssertTrue(waitUntilShowingLearning(controller))
    }

    func testOldMessageTimerCannotHideAReplacementMessage() {
        let controller = OverlayController { _ in }
        controller.showLearning()
        let oldMessage = controller.showMessage("Old status", isListening: false)
        let newMessage = controller.showMessage("New status", isListening: false)

        controller.hideMessage(oldMessage)
        XCTAssertFalse(controller.isShowingLearning, "the replacement message must remain on top")
        controller.hideMessage(newMessage)
        XCTAssertTrue(waitUntilShowingLearning(controller))
    }

    func testOldTakeCleanupCannotHideANewerRecording() throws {
        let controller = OverlayController { _ in }
        controller.showLearning()
        controller.show(state: .recording)
        let oldTake = try XCTUnwrap(controller.currentDictationLayerID)
        controller.show(state: .recording)
        let newTake = try XCTUnwrap(controller.currentDictationLayerID)
        XCTAssertNotEqual(oldTake, newTake)

        controller.hide(ifCurrent: oldTake)

        XCTAssertEqual(controller.currentDictationLayerID, newTake)
        controller.hide(ifCurrent: newTake)
        XCTAssertTrue(waitUntilShowingLearning(controller))
    }

    func testOldProcessingCompletionCannotHideOrBurstANewerMeeting() throws {
        var bursts: [OverlayState] = []
        let controller = OverlayController { bursts.append($0) }
        controller.show(state: .processing)
        let oldProcessing = try XCTUnwrap(controller.currentDictationLayerID)
        controller.showMeeting()

        controller.hide(ifCurrent: oldProcessing, force: true)
        controller.burst(ifCurrent: oldProcessing, reason: "old dictation pasted")

        XCTAssertTrue(staysPresent(controller))
        XCTAssertTrue(bursts.isEmpty)
    }

    func testMeetingCompletionCannotEndANewerDictation() throws {
        var bursts: [OverlayState] = []
        let controller = OverlayController { bursts.append($0) }
        controller.showMeetingSummarizing()
        controller.show(state: .recording)
        let currentTake = try XCTUnwrap(controller.currentDictationLayerID)

        XCTAssertFalse(controller.finishMeeting(shouldBurst: true))
        XCTAssertEqual(controller.currentDictationLayerID, currentTake)
        XCTAssertTrue(bursts.isEmpty)

        controller.hide(ifCurrent: currentTake)
        XCTAssertFalse(waitUntilHidden(controller), "the old meeting layer must also be released")
    }

    func testBothMeetingStatesReachTheRendererUnderTheirOwnName() {
        XCTAssertEqual(OverlayState.meeting.rendererID, "meeting")
        XCTAssertEqual(OverlayState.meetingSummarizing.rendererID, "meeting_summarizing")
        XCTAssertTrue(OverlayState.meeting.holdsOverlay)
        XCTAssertTrue(OverlayState.meetingSummarizing.holdsOverlay)
        XCTAssertFalse(OverlayState.recording.holdsOverlay)
    }

    private func waitUntilHidden(_ controller: OverlayController, timeout: TimeInterval = 1.5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !controller.isPresenting { return false }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return controller.isPresenting
    }

    private func staysPresent(_ controller: OverlayController, duration: TimeInterval = 0.35) -> Bool {
        RunLoop.current.run(until: Date().addingTimeInterval(duration))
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
