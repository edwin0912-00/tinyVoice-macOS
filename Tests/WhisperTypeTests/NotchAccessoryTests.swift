import XCTest
@testable import AEDWhisper

/// The button beside the notch and the hints that flash while collapsed.
@MainActor
final class NotchAccessoryTests: XCTestCase {

    func testAHintStaysThreeToSixSecondsByImportance() {
        XCTAssertEqual(NotchAccessory.hintSeconds(importance: 0), 3, accuracy: 0.001)
        XCTAssertEqual(NotchAccessory.hintSeconds(importance: 1), 6, accuracy: 0.001)
        XCTAssertEqual(NotchAccessory.hintSeconds(importance: 0.5), 4.5, accuracy: 0.001)
        XCTAssertEqual(NotchAccessory.hintSeconds(importance: 7), 6, accuracy: 0.001, "clamped")
    }

    func testAnOlderFadeCannotDismissAReplacementHint() {
        XCTAssertFalse(NotchAccessory.isCurrentHintGeneration(1, current: 2))
        XCTAssertTrue(NotchAccessory.isCurrentHintGeneration(2, current: 2))
    }

    func testCollapsingFoldsThePanelAndUncollapsingBringsItBack() {
        let controller = NotchAssistantPanelController()
        controller.apertureProvider = { CGRect(x: 771, y: 1085, width: 185, height: 32) }
        let rows = [NotchTranscriptRow(speaker: "You", text: "hello")]
        controller.present(.transcript(rows))
        XCTAssertEqual(controller.presented, .transcript(rows))

        controller.accessory.debugToggle()
        XCTAssertTrue(controller.isCollapsed)
        XCTAssertEqual(controller.presented, .hidden, "collapsed: the panel is folded away")

        controller.present(.transcript(rows))
        XCTAssertEqual(controller.presented, .hidden, "new lines while collapsed stay folded")

        controller.accessory.debugToggle()
        XCTAssertFalse(controller.isCollapsed)
        XCTAssertEqual(controller.presented, .transcript(rows), "un-collapsing brings the last state back")
    }

    func testTheButtonGoesWhenThereIsNothingToShow() {
        let controller = NotchAssistantPanelController()
        controller.apertureProvider = { CGRect(x: 771, y: 1085, width: 185, height: 32) }
        controller.present(.transcript([NotchTranscriptRow(speaker: "You", text: "hi")]))
        controller.present(.hidden)
        XCTAssertEqual(controller.presented, .hidden)
    }

    func testAccessoryIsAnAccessibleButtonWithDynamicPressAndLabel() {
        let accessory = NotchAccessory()
        var toggleCount = 0
        accessory.onToggle = { _ in toggleCount += 1 }

        XCTAssertEqual(accessory.debugAccessibilityRole, .button)
        XCTAssertEqual(accessory.debugAccessibilityLabel, "Hide assistant panel")
        XCTAssertTrue(accessory.debugAccessibilityPress())
        XCTAssertTrue(accessory.isCollapsed)
        XCTAssertEqual(accessory.debugAccessibilityLabel, "Show assistant panel")
        XCTAssertEqual(toggleCount, 1)
    }
}
