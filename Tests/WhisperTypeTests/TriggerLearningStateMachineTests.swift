import XCTest
@testable import AEDWhisper

final class TriggerLearningStateMachineTests: XCTestCase {
    func testLearningStartsOnlyWhenTapIsActive() {
        var machine = TriggerLearningStateMachine()

        XCTAssertEqual(machine.handle(.beginRequested(tapActive: false)), [])
        XCTAssertEqual(
            machine.handle(.beginRequested(tapActive: true)),
            [.clearStatusMessage, .dim, .showPrompt, .startTimeout, .rebuildMenu]
        )
    }

    func testLearningSuccessUndimsAndShowsLearnedFeedback() {
        var machine = TriggerLearningStateMachine()
        _ = machine.handle(.beginRequested(tapActive: true))

        XCTAssertEqual(
            machine.handle(.learned(label: "F19")),
            [.cancelTimeout, .undim, .showLearned("F19"), .rebuildMenu]
        )
    }

    func testEscapeCancelUndimsAndHidesOverlay() {
        var machine = TriggerLearningStateMachine()
        _ = machine.handle(.beginRequested(tapActive: true))

        XCTAssertEqual(
            machine.handle(.cancelled(.escape)),
            [.cancelTimeout, .undim, .hideOverlay, .rebuildMenu]
        )
    }

    func testTimeoutCancelUndimsAndHidesOverlay() {
        var machine = TriggerLearningStateMachine()
        _ = machine.handle(.beginRequested(tapActive: true))

        XCTAssertEqual(
            machine.handle(.cancelled(.timeout)),
            [.cancelTimeout, .undim, .hideOverlay, .rebuildMenu]
        )
    }
}
