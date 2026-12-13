import XCTest
@testable import AEDWhisper

final class StatusButtonInteractionStateMachineTests: XCTestCase {
    func testShortClickOpensMenuOnReleaseInsideButton() {
        var machine = StatusButtonInteractionStateMachine()

        XCTAssertEqual(
            machine.handle(.leftMouseDown),
            [.installMouseUpMonitors, .scheduleLongPress]
        )
        XCTAssertEqual(
            machine.handle(.leftMouseUp),
            [.cancelLongPress, .removeMouseUpMonitors, .openMenu]
        )
    }

    func testReleaseOutsideBeforeThresholdCancelsInteraction() {
        var machine = StatusButtonInteractionStateMachine()
        _ = machine.handle(.leftMouseDown)

        XCTAssertEqual(
            machine.handle(.cancel),
            [.cancelLongPress, .removeMouseUpMonitors]
        )
    }

    func testLongPressStartsRecordingAndStopsOnRelease() {
        var machine = StatusButtonInteractionStateMachine()
        _ = machine.handle(.leftMouseDown)

        XCTAssertEqual(machine.handle(.longPressElapsed), [.startRecording])
        XCTAssertEqual(machine.handle(.leftMouseUp), [.removeMouseUpMonitors, .stopRecording])
    }

    func testCancelAfterLongPressStillStopsRecording() {
        var machine = StatusButtonInteractionStateMachine()
        _ = machine.handle(.leftMouseDown)
        _ = machine.handle(.longPressElapsed)

        XCTAssertEqual(machine.handle(.cancel), [.removeMouseUpMonitors, .stopRecording])
    }

    func testRightClickOpensMenuImmediately() {
        var machine = StatusButtonInteractionStateMachine()

        XCTAssertEqual(machine.handle(.rightMouseDown), [.openMenu])
    }

    func testRightClickDuringPendingPressCancelsTimerAndOpensMenu() {
        var machine = StatusButtonInteractionStateMachine()
        _ = machine.handle(.leftMouseDown)

        XCTAssertEqual(
            machine.handle(.rightMouseDown),
            [.cancelLongPress, .removeMouseUpMonitors, .openMenu]
        )
    }

    func testLongPressTimerRunsInsideStatusItemTrackingLoop() throws {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let appDelegateURL = repositoryRoot
            .appendingPathComponent("Sources/WhisperType/AppDelegate.swift")
        let source = try String(contentsOf: appDelegateURL, encoding: .utf8)
        let scheduleStart = try XCTUnwrap(
            source.range(of: "private func scheduleStatusLongPress()")
        )
        let scheduleEnd = try XCTUnwrap(
            source.range(
                of: "private func cancelStatusLongPress()",
                range: scheduleStart.upperBound..<source.endIndex
            )
        )
        let implementation = source[scheduleStart.lowerBound..<scheduleEnd.lowerBound]

        XCTAssertTrue(implementation.contains("#selector(statusLongPressTimerFired(_:))"))
        XCTAssertTrue(implementation.contains("RunLoop.main.add(timer, forMode: .common)"))
        XCTAssertTrue(implementation.contains("handle(.longPressElapsed)"))
        XCTAssertFalse(implementation.contains("Task {"))
    }
}
