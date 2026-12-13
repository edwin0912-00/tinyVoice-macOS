import Carbon.HIToolbox
import XCTest
@testable import AEDWhisper

/// Covers the second, independent shortcut that starts and stops Meeting
/// mode (`HotkeyManager.meetingToggleBinding` / `onMeetingToggle`), kept
/// separate from `HotkeyManagerTests` above because it exercises a different
/// binding with its own storage keys and its own learn flow. No live event
/// tap is created anywhere here - every assertion goes through
/// `processObservedEvent`, the same synthetic entry point the dictation
/// trigger tests already use, exactly as `HotkeyManagerTests` does.
final class MeetingToggleHotkeyTests: XCTestCase {
    /// A letter combo, for the tests about key events; the default is a chord.
    private let letterBinding = MeetingToggleBinding(keyCode: Int64(kVK_ANSI_M), flags: [.maskControl, .maskAlternate])

    override func setUp() {
        super.setUp()
        UserDefaults.standard.removeObject(forKey: "trigger.meetingToggle.keyCode.v1")
        UserDefaults.standard.removeObject(forKey: "trigger.meetingToggle.flags.v1")
    }

    // MARK: - Default

    func testDefaultBindingIsTheControlOptionChordWithNoKey() {
        let binding = MeetingToggleBinding.default
        XCTAssertTrue(binding.isModifierOnly)
        XCTAssertEqual(binding.flags, [.maskControl, .maskAlternate])
        XCTAssertEqual(binding.label, "⌃⌥")
        XCTAssertTrue(binding.chordIsDown(flags: [.maskControl, .maskAlternate, .maskAlphaShift]))
        XCTAssertFalse(binding.chordIsDown(flags: [.maskControl]))
        XCTAssertFalse(binding.matches(keyCode: Int64(kVK_ANSI_M), flags: [.maskControl, .maskAlternate]),
                       "a chord binding never matches a letter")
    }

    /// Control is also the dictation hold. Control then Option must end that
    /// hold as a stray tap and toggle the meeting - once per chord.
    func testChordReleasesADictationHoldAndFiresOnceOnRelease() {
        let name = "toggle-chord-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        defer { defaults.removePersistentDomain(forName: name) }
        let manager = HotkeyManager(setupTapOnInit: false, initialTapActive: true, defaults: defaults)
        var toggles = 0
        manager.onMeetingToggle = { toggles += 1 }
        let control = Int64(kVK_Control), option = Int64(kVK_Option)
        _ = manager.processObservedEvent(type: .flagsChanged, keyCode: control, flags: [.maskControl])
        _ = manager.processObservedEvent(type: .flagsChanged, keyCode: option, flags: [.maskControl, .maskAlternate])
        XCTAssertFalse(manager.isTriggerHeldForTesting, "the dictation hold ends when the chord completes")
        drainMain()
        XCTAssertEqual(toggles, 0, "nothing fires while the chord is still down")
        _ = manager.processObservedEvent(type: .flagsChanged, keyCode: option, flags: [.maskControl])
        _ = manager.processObservedEvent(type: .flagsChanged, keyCode: control, flags: [])
        drainMain()
        XCTAssertEqual(toggles, 1)
    }

    /// Control+Option+F is the fix-paste shortcut; it must not toggle the
    /// meeting on its way through the Control+Option state.
    /// Measured 7 September: two of the owner's three Control+Option
    /// presses logged the chord going down and never a release event -
    /// the same way the dictation modifier's key-up goes missing now and
    /// then ("recovering missed trigger up" in the log). The physical flag
    /// state is polled while the chord is held, and a release the events
    /// skipped is taken from there, once.
    func testAMissedChordReleaseIsRecoveredFromThePhysicalFlags() {
        let toggled = expectation(description: "chord recovered from the physical flags")
        let name = "toggle-chord-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        defer { defaults.removePersistentDomain(forName: name) }
        let manager = HotkeyManager(
            setupTapOnInit: false,
            initialTapActive: true,
            modifierFlagsState: { [] },
            modifierReleaseCheckInterval: 0.01,
            defaults: defaults
        )
        manager.onMeetingToggle = { toggled.fulfill() }
        let control = Int64(kVK_Control), option = Int64(kVK_Option)

        _ = manager.processObservedEvent(type: .flagsChanged, keyCode: control, flags: [.maskControl])
        _ = manager.processObservedEvent(type: .flagsChanged, keyCode: option, flags: [.maskControl, .maskAlternate])
        // No release event ever arrives.

        wait(for: [toggled], timeout: 0.5)
    }

    /// The recovered release obeys the same rule as a seen one: a key
    /// pressed inside the chord made it somebody else's shortcut.
    func testARecoveredReleaseStillHonoursAKeyPressedInside() {
        let toggled = expectation(description: "must not toggle")
        toggled.isInverted = true
        let name = "toggle-chord-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        defer { defaults.removePersistentDomain(forName: name) }
        let manager = HotkeyManager(
            setupTapOnInit: false,
            initialTapActive: true,
            modifierFlagsState: { [] },
            modifierReleaseCheckInterval: 0.01,
            defaults: defaults
        )
        manager.onMeetingToggle = { toggled.fulfill() }
        let control = Int64(kVK_Control), option = Int64(kVK_Option), f = Int64(kVK_ANSI_F)

        _ = manager.processObservedEvent(type: .flagsChanged, keyCode: control, flags: [.maskControl])
        _ = manager.processObservedEvent(type: .flagsChanged, keyCode: option, flags: [.maskControl, .maskAlternate])
        _ = manager.processObservedEvent(type: .keyDown, keyCode: f, flags: [.maskControl, .maskAlternate])

        wait(for: [toggled], timeout: 0.2)
        XCTAssertFalse(manager.isTriggerHeldForTesting)
    }

    func testAKeyPressedInsideTheChordCancelsTheToggle() {
        let name = "toggle-chord-key-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        defer { defaults.removePersistentDomain(forName: name) }
        let manager = HotkeyManager(setupTapOnInit: false, initialTapActive: true, defaults: defaults)
        var toggles = 0
        manager.onMeetingToggle = { toggles += 1 }
        let control = Int64(kVK_Control), option = Int64(kVK_Option), f = Int64(kVK_ANSI_F)
        _ = manager.processObservedEvent(type: .flagsChanged, keyCode: control, flags: [.maskControl])
        _ = manager.processObservedEvent(type: .flagsChanged, keyCode: option, flags: [.maskControl, .maskAlternate])
        _ = manager.processObservedEvent(type: .keyDown, keyCode: f, flags: [.maskControl, .maskAlternate])
        _ = manager.processObservedEvent(type: .keyUp, keyCode: f, flags: [.maskControl, .maskAlternate])
        _ = manager.processObservedEvent(type: .flagsChanged, keyCode: option, flags: [.maskControl])
        _ = manager.processObservedEvent(type: .flagsChanged, keyCode: control, flags: [])
        drainMain()
        XCTAssertEqual(toggles, 0)
    }

    private func drainMain() {
        let expectation = XCTestExpectation(description: "main queue drained")
        DispatchQueue.main.async { expectation.fulfill() }
        wait(for: [expectation], timeout: 1)
    }

    func testFreshManagerReadsDefaultBindingWhenNothingStored() {
        let manager = HotkeyManager(setupTapOnInit: false, initialTapActive: true)
        XCTAssertEqual(manager.meetingToggleBinding, MeetingToggleBinding.default)
    }

    // MARK: - Pure matching function

    func testMatchesRequiresBothKeyCodeAndModifiers() {
        let binding = letterBinding

        XCTAssertTrue(binding.matches(keyCode: Int64(kVK_ANSI_M), flags: [.maskControl, .maskAlternate]))
        XCTAssertFalse(
            binding.matches(keyCode: Int64(kVK_ANSI_N), flags: [.maskControl, .maskAlternate]),
            "a different key must not match even with the right modifiers"
        )
        XCTAssertFalse(
            binding.matches(keyCode: Int64(kVK_ANSI_M), flags: [.maskControl]),
            "a missing modifier must not match"
        )
        XCTAssertFalse(
            binding.matches(keyCode: Int64(kVK_ANSI_M), flags: [.maskControl, .maskAlternate, .maskShift]),
            "an extra deliberate modifier must not match a narrower binding"
        )
    }

    func testMatchingIgnoresCapsLockFnAndNumericPadBits() {
        let binding = letterBinding
        let incidentalBits: CGEventFlags = [
            .maskControl, .maskAlternate,
            .maskAlphaShift,   // Caps Lock happens to be on
            .maskSecondaryFn,  // fn state some keyboards report on every event
            .maskNumericPad    // reported by some keyboards' navigation cluster
        ]

        XCTAssertTrue(
            binding.matches(keyCode: Int64(kVK_ANSI_M), flags: incidentalBits),
            "Caps Lock / fn / numeric-pad bits riding along on the event must not break a real match"
        )
    }

    func testNormalizedModifiersDropsEverythingButTheFourRealModifiers() {
        let raw: CGEventFlags = [.maskShift, .maskAlphaShift, .maskSecondaryFn, .maskNumericPad, .maskNonCoalesced]
        XCTAssertEqual(MeetingToggleBinding.normalizedModifiers(from: raw), [.maskShift])
    }

    // MARK: - Round trip through an injected UserDefaults suite

    func testBindingRoundTripsThroughInjectedUserDefaults() {
        let suiteName = "meeting-toggle-round-trip-\(UUID().uuidString)"
        guard let suite = UserDefaults(suiteName: suiteName) else {
            return XCTFail("could not create an injected UserDefaults suite")
        }
        defer { suite.removePersistentDomain(forName: suiteName) }

        let writer = HotkeyManager(setupTapOnInit: false, initialTapActive: true, defaults: suite)
        let custom = MeetingToggleBinding(keyCode: Int64(kVK_ANSI_J), flags: [.maskCommand, .maskShift])
        writer.meetingToggleBinding = custom

        // A second manager over the same suite, standing in for the next
        // launch reading what this one persisted.
        let reader = HotkeyManager(setupTapOnInit: false, initialTapActive: true, defaults: suite)
        XCTAssertEqual(reader.meetingToggleBinding, custom)

        // The default `.standard`-backed manager must see none of this -
        // proves the injected suite is actually isolated, not a fallback
        // that happens to agree.
        let standardManager = HotkeyManager(setupTapOnInit: false, initialTapActive: true)
        XCTAssertEqual(standardManager.meetingToggleBinding, MeetingToggleBinding.default)
    }

    // MARK: - Firing and consuming

    func testMatchingKeyDownFiresOnMeetingToggleAndSuppressesTheEvent() {
        let manager = HotkeyManager(setupTapOnInit: false, initialTapActive: true)
        manager.meetingToggleBinding = letterBinding
        let fired = expectation(description: "meeting toggle fired")
        manager.onMeetingToggle = { fired.fulfill() }

        XCTAssertEqual(
            manager.processObservedEvent(
                type: .keyDown,
                keyCode: Int64(kVK_ANSI_M),
                flags: [.maskControl, .maskAlternate]
            ),
            .suppress
        )
        wait(for: [fired], timeout: 1)
    }

    func testKeyRepeatWhileHeldFiresOnlyOnce() {
        let manager = HotkeyManager(setupTapOnInit: false, initialTapActive: true)
        manager.meetingToggleBinding = letterBinding
        var fireCount = 0
        manager.onMeetingToggle = { fireCount += 1 }

        // Three keyDowns in a row, as macOS delivers for a held key, then one keyUp.
        for _ in 0..<3 {
            _ = manager.processObservedEvent(
                type: .keyDown,
                keyCode: Int64(kVK_ANSI_M),
                flags: [.maskControl, .maskAlternate]
            )
        }
        _ = manager.processObservedEvent(
            type: .keyUp,
            keyCode: Int64(kVK_ANSI_M),
            flags: [.maskControl, .maskAlternate]
        )

        let ranOnce = expectation(description: "callback queue drained")
        DispatchQueue.main.async { ranOnce.fulfill() }
        wait(for: [ranOnce], timeout: 1)
        XCTAssertEqual(fireCount, 1)
    }

    func testKeyUpAfterModifierReleasedEarlyStillClosesTheHeldGate() {
        // Real key-up events do not always still carry every modifier that
        // was down at key-down time (the user can lift Control a moment
        // before M) - the held gate must still close on keyCode alone, or
        // the shortcut would silently stop firing after one such release.
        let manager = HotkeyManager(setupTapOnInit: false, initialTapActive: true)
        manager.meetingToggleBinding = letterBinding
        var fireCount = 0
        manager.onMeetingToggle = { fireCount += 1 }

        _ = manager.processObservedEvent(
            type: .keyDown,
            keyCode: Int64(kVK_ANSI_M),
            flags: [.maskControl, .maskAlternate]
        )
        _ = manager.processObservedEvent(type: .keyUp, keyCode: Int64(kVK_ANSI_M), flags: [])

        _ = manager.processObservedEvent(
            type: .keyDown,
            keyCode: Int64(kVK_ANSI_M),
            flags: [.maskControl, .maskAlternate]
        )

        let ranTwice = expectation(description: "callback queue drained")
        DispatchQueue.main.async { ranTwice.fulfill() }
        wait(for: [ranTwice], timeout: 1)
        XCTAssertEqual(fireCount, 2, "the second, later press must still fire")
    }

    // MARK: - Never interferes with the dictation hold

    func testToggleDuringDictationHoldIsIgnored() {
        let manager = HotkeyManager(setupTapOnInit: false, initialTapActive: true)
        manager.meetingToggleBinding = letterBinding
        manager.triggerKey = .f19
        var toggleFired = false
        manager.onMeetingToggle = { toggleFired = true }

        // Begin a dictation hold.
        XCTAssertEqual(manager.processObservedEvent(type: .keyDown, keyCode: Int64(kVK_F19), flags: []), .suppress)

        // The meeting-toggle combo arrives mid-hold.
        XCTAssertEqual(
            manager.processObservedEvent(
                type: .keyDown,
                keyCode: Int64(kVK_ANSI_M),
                flags: [.maskControl, .maskAlternate]
            ),
            .suppress,
            "still consumed so it never leaks into the focused app"
        )

        let settled = expectation(description: "callback queue drained")
        DispatchQueue.main.async { settled.fulfill() }
        wait(for: [settled], timeout: 1)
        XCTAssertFalse(toggleFired, "a toggle press mid-hold must not fire Meeting mode")

        // The dictation hold itself is unaffected by the toggle press.
        let dictationEnded = expectation(description: "dictation hold released normally")
        manager.onKeyUp = { dictationEnded.fulfill() }
        XCTAssertEqual(manager.processObservedEvent(type: .keyUp, keyCode: Int64(kVK_F19), flags: []), .suppress)
        wait(for: [dictationEnded], timeout: 1)
    }

    // MARK: - Learning a new shortcut

    func testLearningCapturesNextModifierComboAndPersistsIt() {
        let suiteName = "meeting-toggle-learn-\(UUID().uuidString)"
        guard let suite = UserDefaults(suiteName: suiteName) else {
            return XCTFail("could not create an injected UserDefaults suite")
        }
        defer { suite.removePersistentDomain(forName: suiteName) }

        let manager = HotkeyManager(setupTapOnInit: false, initialTapActive: true, defaults: suite)
        let learned = expectation(description: "meeting toggle learned")
        manager.onMeetingToggleLearned = { label in
            XCTAssertEqual(label, "⇧⌘J")
            learned.fulfill()
        }

        XCTAssertTrue(manager.beginLearningMeetingToggle())
        XCTAssertEqual(
            manager.processObservedEvent(
                type: .keyDown,
                keyCode: Int64(kVK_ANSI_J),
                flags: [.maskCommand, .maskShift]
            ),
            .suppress
        )
        XCTAssertFalse(manager.isLearningMeetingToggle)
        XCTAssertEqual(
            manager.meetingToggleBinding,
            MeetingToggleBinding(keyCode: Int64(kVK_ANSI_J), flags: [.maskCommand, .maskShift])
        )
        // The keyUp that closes out the captured key must also be swallowed,
        // the same way the trigger-learning flow swallows it.
        XCTAssertEqual(
            manager.processObservedEvent(type: .keyUp, keyCode: Int64(kVK_ANSI_J), flags: [.maskCommand, .maskShift]),
            .suppress
        )

        wait(for: [learned], timeout: 1)
    }

    func testLearningRejectsAModifierlessKey() {
        let manager = HotkeyManager(setupTapOnInit: false, initialTapActive: true)
        var learnedCount = 0
        manager.onMeetingToggleLearned = { _ in learnedCount += 1 }

        XCTAssertTrue(manager.beginLearningMeetingToggle())
        _ = manager.processObservedEvent(type: .keyDown, keyCode: Int64(kVK_ANSI_J), flags: [])
        XCTAssertTrue(manager.isLearningMeetingToggle, "a bare key must not be accepted as a global shortcut")
        XCTAssertEqual(learnedCount, 0)
    }

    func testEscapeCancelsMeetingToggleLearning() {
        let manager = HotkeyManager(setupTapOnInit: false, initialTapActive: true)
        let cancelled = expectation(description: "meeting toggle learning cancelled")
        manager.onMeetingToggleLearningCancelled = { reason in
            XCTAssertEqual(reason, .escape)
            cancelled.fulfill()
        }

        XCTAssertTrue(manager.beginLearningMeetingToggle())
        XCTAssertEqual(
            manager.processObservedEvent(type: .keyDown, keyCode: Int64(kVK_Escape), flags: []),
            .suppress
        )
        XCTAssertFalse(manager.isLearningMeetingToggle)

        wait(for: [cancelled], timeout: 1)
    }

    func testLearningTriggerAndMeetingToggleAreMutuallyExclusive() {
        let manager = HotkeyManager(setupTapOnInit: false, initialTapActive: true)
        XCTAssertTrue(manager.beginLearningTrigger())
        XCTAssertFalse(
            manager.beginLearningMeetingToggle(),
            "one key press must not be readable as an answer to two prompts at once"
        )
    }
}

/// Covers the third independent shortcut, "Fix last paste"
/// (`HotkeyManager.fixPasteBinding` / `onFixPaste`) - built on the same
/// `MeetingToggleBinding` type and the same `processObservedEvent` matching
/// machinery as `MeetingToggleHotkeyTests` above, with its own storage keys
/// so the two bindings can never read or clobber each other. No live event
/// tap and no live Accessibility read anywhere in this file: everything
/// about *what gets learned* from a fix lives in `PasteCorrectionLearnerTests`,
/// which is pure; this file only proves the key chord itself fires, once,
/// and never while dictation holds the microphone.
final class FixPasteHotkeyTests: XCTestCase {
    override func setUp() {
        super.setUp()
        UserDefaults.standard.removeObject(forKey: "trigger.fixPaste.keyCode.v1")
        UserDefaults.standard.removeObject(forKey: "trigger.fixPaste.flags.v1")
    }

    // MARK: - Default

    func testDefaultBindingIsControlOptionF() {
        let binding = MeetingToggleBinding.fixPasteDefault
        XCTAssertFalse(binding.isModifierOnly, "Control+Option+F carries a real key, unlike the meeting toggle chord")
        XCTAssertEqual(binding.keyCode, Int64(kVK_ANSI_F))
        XCTAssertEqual(binding.flags, [.maskControl, .maskAlternate])
        XCTAssertEqual(binding.label, "⌃⌥F")
    }

    func testFreshManagerReadsDefaultFixPasteBindingWhenNothingStored() {
        let manager = HotkeyManager(setupTapOnInit: false, initialTapActive: true)
        XCTAssertEqual(manager.fixPasteBinding, MeetingToggleBinding.fixPasteDefault)
    }

    // MARK: - Round trip through an injected UserDefaults suite

    func testFixPasteBindingRoundTripsThroughInjectedUserDefaultsIndependentlyOfMeetingToggle() {
        let suiteName = "fix-paste-round-trip-\(UUID().uuidString)"
        guard let suite = UserDefaults(suiteName: suiteName) else {
            return XCTFail("could not create an injected UserDefaults suite")
        }
        defer { suite.removePersistentDomain(forName: suiteName) }

        let writer = HotkeyManager(setupTapOnInit: false, initialTapActive: true, defaults: suite)
        let custom = MeetingToggleBinding(keyCode: Int64(kVK_ANSI_G), flags: [.maskCommand, .maskShift])
        writer.fixPasteBinding = custom

        let reader = HotkeyManager(setupTapOnInit: false, initialTapActive: true, defaults: suite)
        XCTAssertEqual(reader.fixPasteBinding, custom)
        // Rebinding Fix Paste must never touch the Meeting toggle default in
        // the same suite - separate keys, separate values.
        XCTAssertEqual(reader.meetingToggleBinding, MeetingToggleBinding.default)

        let standardManager = HotkeyManager(setupTapOnInit: false, initialTapActive: true)
        XCTAssertEqual(standardManager.fixPasteBinding, MeetingToggleBinding.fixPasteDefault)
    }

    // MARK: - Firing and consuming

    func testDefaultChordFiresOnFixPasteAndSuppressesTheEvent() {
        let manager = HotkeyManager(setupTapOnInit: false, initialTapActive: true)
        let fired = expectation(description: "fix paste fired")
        manager.onFixPaste = { fired.fulfill() }

        XCTAssertEqual(
            manager.processObservedEvent(
                type: .keyDown,
                keyCode: Int64(kVK_ANSI_F),
                flags: [.maskControl, .maskAlternate]
            ),
            .suppress
        )
        wait(for: [fired], timeout: 1)
    }

    func testKeyRepeatWhileHeldFiresOnlyOnce() {
        let manager = HotkeyManager(setupTapOnInit: false, initialTapActive: true)
        var fireCount = 0
        manager.onFixPaste = { fireCount += 1 }

        for _ in 0..<3 {
            _ = manager.processObservedEvent(
                type: .keyDown,
                keyCode: Int64(kVK_ANSI_F),
                flags: [.maskControl, .maskAlternate]
            )
        }
        _ = manager.processObservedEvent(
            type: .keyUp,
            keyCode: Int64(kVK_ANSI_F),
            flags: [.maskControl, .maskAlternate]
        )

        let ranOnce = expectation(description: "callback queue drained")
        DispatchQueue.main.async { ranOnce.fulfill() }
        wait(for: [ranOnce], timeout: 1)
        XCTAssertEqual(fireCount, 1)
    }

    func testKeyUpAfterModifierReleasedEarlyStillClosesTheHeldGate() {
        let manager = HotkeyManager(setupTapOnInit: false, initialTapActive: true)
        var fireCount = 0
        manager.onFixPaste = { fireCount += 1 }

        _ = manager.processObservedEvent(
            type: .keyDown,
            keyCode: Int64(kVK_ANSI_F),
            flags: [.maskControl, .maskAlternate]
        )
        _ = manager.processObservedEvent(type: .keyUp, keyCode: Int64(kVK_ANSI_F), flags: [])

        _ = manager.processObservedEvent(
            type: .keyDown,
            keyCode: Int64(kVK_ANSI_F),
            flags: [.maskControl, .maskAlternate]
        )

        let ranTwice = expectation(description: "callback queue drained")
        DispatchQueue.main.async { ranTwice.fulfill() }
        wait(for: [ranTwice], timeout: 1)
        XCTAssertEqual(fireCount, 2, "the second, later press must still fire")
    }

    // MARK: - Never interferes with the dictation hold

    func testFixPasteDuringDictationHoldIsIgnored() {
        let manager = HotkeyManager(setupTapOnInit: false, initialTapActive: true)
        manager.triggerKey = .f19
        var fixPasteFired = false
        manager.onFixPaste = { fixPasteFired = true }

        // Begin a dictation hold.
        XCTAssertEqual(manager.processObservedEvent(type: .keyDown, keyCode: Int64(kVK_F19), flags: []), .suppress)

        // The Fix Paste combo arrives mid-hold.
        XCTAssertEqual(
            manager.processObservedEvent(
                type: .keyDown,
                keyCode: Int64(kVK_ANSI_F),
                flags: [.maskControl, .maskAlternate]
            ),
            .suppress,
            "still consumed so it never leaks into the focused app"
        )

        let settled = expectation(description: "callback queue drained")
        DispatchQueue.main.async { settled.fulfill() }
        wait(for: [settled], timeout: 1)
        XCTAssertFalse(fixPasteFired, "a Fix Paste press mid-hold must not fire while dictation holds the microphone")

        // The dictation hold itself is unaffected by the Fix Paste press.
        let dictationEnded = expectation(description: "dictation hold released normally")
        manager.onKeyUp = { dictationEnded.fulfill() }
        XCTAssertEqual(manager.processObservedEvent(type: .keyUp, keyCode: Int64(kVK_F19), flags: []), .suppress)
        wait(for: [dictationEnded], timeout: 1)
    }

    // MARK: - Independent of the Meeting toggle binding

    func testFixPasteAndMeetingToggleFireIndependentlyWhenReboundToDistinctChords() {
        let manager = HotkeyManager(setupTapOnInit: false, initialTapActive: true)
        // Rebind Meeting toggle away from its default Control+Option chord so
        // this test is not exercising the known overlap between that default
        // and Control+Option+F - see the worker report for that overlap.
        manager.meetingToggleBinding = MeetingToggleBinding(keyCode: Int64(kVK_ANSI_M), flags: [.maskCommand, .maskShift])
        var meetingFired = false
        var fixPasteFired = false
        manager.onMeetingToggle = { meetingFired = true }
        manager.onFixPaste = { fixPasteFired = true }

        XCTAssertEqual(
            manager.processObservedEvent(
                type: .keyDown,
                keyCode: Int64(kVK_ANSI_F),
                flags: [.maskControl, .maskAlternate]
            ),
            .suppress
        )

        let settled = expectation(description: "callback queue drained")
        DispatchQueue.main.async { settled.fulfill() }
        wait(for: [settled], timeout: 1)
        XCTAssertTrue(fixPasteFired)
        XCTAssertFalse(meetingFired, "a distinct Meeting toggle chord must never fire from the Fix Paste combo")
    }

}
