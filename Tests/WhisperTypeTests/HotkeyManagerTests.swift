import Carbon.HIToolbox
import XCTest
@testable import AEDWhisper

final class HotkeyManagerTests: XCTestCase {
    override func setUp() {
        super.setUp()
        UserDefaults.standard.removeObject(forKey: "trigger.key")
        UserDefaults.standard.removeObject(forKey: "trigger.custom.keyCode")
        UserDefaults.standard.removeObject(forKey: "trigger.custom.label")
        UserDefaults.standard.removeObject(forKey: "trigger.custom.flagsChanged")
    }

    func testBeginLearningRequiresActiveTap() {
        let inactive = HotkeyManager(setupTapOnInit: false, initialTapActive: false)
        XCTAssertFalse(inactive.beginLearningTrigger())

        let active = HotkeyManager(setupTapOnInit: false, initialTapActive: true)
        XCTAssertTrue(active.beginLearningTrigger())
    }

    func testOrdinaryTriggerKeyIsSuppressedOnDownAndUp() {
        let manager = HotkeyManager(setupTapOnInit: false, initialTapActive: true)
        manager.triggerKey = .f19

        XCTAssertEqual(
            manager.processObservedEvent(type: .keyDown, keyCode: Int64(kVK_F19), flags: []),
            .suppress
        )
        XCTAssertEqual(
            manager.processObservedEvent(type: .keyUp, keyCode: Int64(kVK_F19), flags: []),
            .suppress
        )
    }

    func testModifierTriggerUsesFlagsChangedWithoutSuppression() {
        let manager = HotkeyManager(setupTapOnInit: false, initialTapActive: true)
        manager.triggerKey = .fn

        XCTAssertEqual(
            manager.processObservedEvent(type: .flagsChanged, keyCode: Int64(kVK_Function), flags: [.maskSecondaryFn]),
            .passThrough
        )
        XCTAssertEqual(
            manager.processObservedEvent(type: .flagsChanged, keyCode: Int64(kVK_Function), flags: []),
            .passThrough
        )
    }

    func testLearningOrdinaryKeySuppressesDownAndUpAndStoresSelection() {
        let manager = HotkeyManager(setupTapOnInit: false, initialTapActive: true)
        let learned = expectation(description: "ordinary trigger learned")
        manager.onTriggerLearned = { label in
            XCTAssertEqual(label, "A")
            learned.fulfill()
        }

        XCTAssertTrue(manager.beginLearningTrigger())
        XCTAssertEqual(
            manager.processObservedEvent(type: .keyDown, keyCode: Int64(kVK_ANSI_A), flags: []),
            .suppress
        )
        XCTAssertEqual(manager.triggerKey, .custom)
        XCTAssertEqual(manager.triggerLabel, "A")
        XCTAssertEqual(
            manager.processObservedEvent(type: .keyUp, keyCode: Int64(kVK_ANSI_A), flags: []),
            .suppress
        )
        XCTAssertEqual(
            manager.processObservedEvent(type: .keyUp, keyCode: Int64(kVK_ANSI_A), flags: []),
            .suppress,
            "The selected trigger remains suppressed after learning"
        )

        wait(for: [learned], timeout: 1)
    }

    func testLearningModifierPassesThroughAndStoresPreset() {
        let manager = HotkeyManager(setupTapOnInit: false, initialTapActive: true)
        let learned = expectation(description: "modifier trigger learned")
        manager.onTriggerLearned = { label in
            XCTAssertEqual(label, "Right Control")
            learned.fulfill()
        }

        XCTAssertTrue(manager.beginLearningTrigger())
        XCTAssertEqual(
            manager.processObservedEvent(
                type: .flagsChanged,
                keyCode: Int64(kVK_RightControl),
                flags: [.maskControl]
            ),
            .passThrough
        )
        XCTAssertEqual(manager.triggerKey, .rightControl)
        XCTAssertEqual(
            manager.processObservedEvent(type: .flagsChanged, keyCode: Int64(kVK_RightControl), flags: []),
            .passThrough
        )

        wait(for: [learned], timeout: 1)
    }

    func testEscapeCancelsLearningAndSuppressesBothEscapeEvents() {
        let manager = HotkeyManager(setupTapOnInit: false, initialTapActive: true)
        let cancelled = expectation(description: "learning cancelled")
        manager.onTriggerLearningCancelled = { reason in
            XCTAssertEqual(reason, .escape)
            cancelled.fulfill()
        }

        XCTAssertTrue(manager.beginLearningTrigger())
        XCTAssertEqual(
            manager.processObservedEvent(type: .keyDown, keyCode: Int64(kVK_Escape), flags: []),
            .suppress
        )
        XCTAssertEqual(
            manager.processObservedEvent(type: .keyUp, keyCode: Int64(kVK_Escape), flags: []),
            .suppress
        )

        wait(for: [cancelled], timeout: 1)
    }

    func testTimeoutCancelsLearningAndRestoresNormalEventRouting() {
        let manager = HotkeyManager(setupTapOnInit: false, initialTapActive: true)
        let cancelled = expectation(description: "learning timed out")
        manager.onTriggerLearningCancelled = { reason in
            XCTAssertEqual(reason, .timeout)
            cancelled.fulfill()
        }

        XCTAssertTrue(manager.beginLearningTrigger())
        manager.cancelLearningTrigger(reason: .timeout)
        XCTAssertFalse(manager.isLearningTrigger)
        XCTAssertEqual(
            manager.processObservedEvent(type: .keyDown, keyCode: Int64(kVK_ANSI_A), flags: []),
            .passThrough
        )

        wait(for: [cancelled], timeout: 1)
    }

    func testRepeatedOrdinaryKeyDownStartsAndStopsOnlyOnce() {
        let manager = HotkeyManager(setupTapOnInit: false, initialTapActive: true)
        manager.triggerKey = .f19
        let started = expectation(description: "recording started once")
        let stopped = expectation(description: "recording stopped once")
        manager.onKeyDown = { started.fulfill() }
        manager.onKeyUp = { stopped.fulfill() }

        XCTAssertEqual(manager.processObservedEvent(type: .keyDown, keyCode: Int64(kVK_F19), flags: []), .suppress)
        XCTAssertEqual(manager.processObservedEvent(type: .keyDown, keyCode: Int64(kVK_F19), flags: []), .suppress)
        XCTAssertEqual(manager.processObservedEvent(type: .keyUp, keyCode: Int64(kVK_F19), flags: []), .suppress)
        XCTAssertEqual(manager.processObservedEvent(type: .keyUp, keyCode: Int64(kVK_F19), flags: []), .suppress)

        wait(for: [started, stopped], timeout: 1)
    }

    func testTapDisabledEventsRequestReenableWithoutSuppressing() {
        let manager = HotkeyManager(setupTapOnInit: false, initialTapActive: true)

        XCTAssertEqual(manager.processObservedEvent(type: .tapDisabledByTimeout, keyCode: 0, flags: []), .passThrough)
        XCTAssertEqual(manager.processObservedEvent(type: .tapDisabledByUserInput, keyCode: 0, flags: []), .passThrough)
        XCTAssertTrue(manager.tapActive)
    }

    func testMissedModifierKeyUpIsRecoveredFromPhysicalFlags() {
        let released = expectation(description: "missed key-up recovered")
        let manager = HotkeyManager(
            setupTapOnInit: false,
            initialTapActive: true,
            modifierFlagsState: { [] },
            modifierReleaseCheckInterval: 0.01
        )
        manager.triggerKey = .rightControl
        manager.onKeyUp = { released.fulfill() }

        _ = manager.processObservedEvent(
            type: .flagsChanged,
            keyCode: Int64(kVK_RightControl),
            flags: [.maskControl]
        )

        wait(for: [released], timeout: 0.5)
    }
}
