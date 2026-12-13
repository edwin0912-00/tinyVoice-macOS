import AppKit
import Carbon.HIToolbox

enum TriggerKey: String {
    case fn = "fn"
    case rightOption = "right_option"
    case rightControl = "right_control"
    case rightCommand = "right_command"
    case f19 = "f19"
    case custom = "custom"

    static let presets: [TriggerKey] = [.fn, .rightOption, .rightControl, .rightCommand, .f19]

    var label: String {
        switch self {
        case .fn: return "FN / Globe"
        case .rightOption: return "Right Option"
        case .rightControl: return "Right Control"
        case .rightCommand: return "Right Command"
        case .f19: return "F19"
        case .custom:
            return UserDefaults.standard.string(forKey: "trigger.custom.label") ?? "Custom Key"
        }
    }

    var keyCode: Int64 {
        switch self {
        case .fn: return Int64(kVK_Function)
        case .rightOption: return Int64(kVK_RightOption)
        case .rightControl: return Int64(kVK_RightControl)
        case .rightCommand: return Int64(kVK_RightCommand)
        case .f19: return Int64(kVK_F19)
        case .custom: return Int64(UserDefaults.standard.integer(forKey: "trigger.custom.keyCode"))
        }
    }

    var usesFlagsChanged: Bool {
        switch self {
        case .fn, .rightOption, .rightControl, .rightCommand: return true
        case .f19: return false
        case .custom: return UserDefaults.standard.bool(forKey: "trigger.custom.flagsChanged")
        }
    }
}

enum HotkeyEventDisposition: Equatable {
    case passThrough
    case suppress
}

/// A second, independent shortcut that starts and stops Meeting mode,
/// separate from the dictation trigger key above. Unlike `TriggerKey` it is
/// always a key *plus* modifiers, never a bare key - a modifierless letter
/// bound globally would swallow that letter everywhere on the system, which
/// a hold-to-dictate key does not risk because it is never an ordinary
/// typing key.
struct MeetingToggleBinding: Equatable {
    let keyCode: Int64
    /// Always normalised - see `normalizedModifiers(from:)`. Comparing raw
    /// `CGEventFlags` values here was the first version of this and it never
    /// matched a real key press twice, because the OS also sets bits this
    /// type does not carry (see below).
    let flags: CGEventFlags

    /// A binding with no letter: the chord of modifiers alone. The owner
    /// asked for Control+Option, no key. `keyCode` carries this sentinel.
    static let modifierOnlyKeyCode: Int64 = -1
    static let defaultKeyCode = modifierOnlyKeyCode
    static let defaultFlags: CGEventFlags = [.maskControl, .maskAlternate]
    static let `default` = MeetingToggleBinding(keyCode: defaultKeyCode, flags: defaultFlags)

    /// "Fix last paste" - Control+Option+F. A real key, not a bare chord,
    /// because the gesture is a deliberate one-shot action (diff the field
    /// against the last paste), not a hold/toggle the way Meeting mode is.
    static let fixPasteDefaultKeyCode = Int64(kVK_ANSI_F)
    static let fixPasteDefaultFlags: CGEventFlags = [.maskControl, .maskAlternate]
    static let fixPasteDefault = MeetingToggleBinding(keyCode: fixPasteDefaultKeyCode, flags: fixPasteDefaultFlags)

    var isModifierOnly: Bool { keyCode == Self.modifierOnlyKeyCode }

    /// For a modifier-only binding: do these flags hold exactly the chord?
    func chordIsDown(flags: CGEventFlags) -> Bool {
        isModifierOnly && Self.normalizedModifiers(from: flags) == self.flags
    }

    /// Caps Lock (`maskAlphaShift`) and fn (`maskSecondaryFn`) ride along on
    /// an ordinary key event whether or not the user meant them as part of a
    /// combo, and `maskNumericPad` appears on some keyboards' arrow/navigation
    /// clusters. None of the three are things a person deliberately holds as
    /// part of a shortcut, so a match only ever looks at Shift, Control,
    /// Option and Command - the four modifiers a combo can actually name.
    static func normalizedModifiers(from flags: CGEventFlags) -> CGEventFlags {
        var result: CGEventFlags = []
        if flags.contains(.maskShift) { result.insert(.maskShift) }
        if flags.contains(.maskControl) { result.insert(.maskControl) }
        if flags.contains(.maskAlternate) { result.insert(.maskAlternate) }
        if flags.contains(.maskCommand) { result.insert(.maskCommand) }
        return result
    }

    func matches(keyCode: Int64, flags: CGEventFlags) -> Bool {
        !isModifierOnly && keyCode == self.keyCode && Self.normalizedModifiers(from: flags) == self.flags
    }

    var label: String {
        var symbols = ""
        if flags.contains(.maskControl) { symbols += "⌃" }
        if flags.contains(.maskAlternate) { symbols += "⌥" }
        if flags.contains(.maskShift) { symbols += "⇧" }
        if flags.contains(.maskCommand) { symbols += "⌘" }
        return isModifierOnly ? symbols : symbols + labelForKeyCode(keyCode)
    }
}

class HotkeyManager {

    var onKeyDown: (() -> Void)?
    var onKeyUp:   (() -> Void)?
    var onTriggerLearned: ((String) -> Void)?
    var onTriggerLearningCancelled: ((TriggerLearningCancellationReason) -> Void)?
    var onTapStateChange: ((Bool) -> Void)?

    /// Fired on the keyDown that matches `meetingToggleBinding` - never
    /// alongside `onKeyDown`/`onKeyUp`, since Meeting mode's shortcut and the
    /// dictation hold key are two independent bindings on the same tap.
    var onMeetingToggle: (() -> Void)?
    var onMeetingToggleLearned: ((String) -> Void)?
    var onMeetingToggleLearningCancelled: ((TriggerLearningCancellationReason) -> Void)?

    /// Fired on the keyDown that matches `fixPasteBinding` - "Learn from my
    /// fix": diff the focused field's current text against the last paste
    /// and teach the glossary from what changed. A third independent
    /// binding on the same tap, same shape as `onMeetingToggle` above.
    var onFixPaste: (() -> Void)?

    private(set) var tapActive = false
    private(set) var isLearningTrigger = false
    private(set) var isLearningMeetingToggle = false
    private var eventTap: CFMachPort?
    private var triggerActive = false
    /// Tests: whether the dictation hold is currently active.
    var isTriggerHeldForTesting: Bool { triggerActive }
    private var retryTimer: Timer?
    private var suppressedKeyUpCode: Int64?
    private var suppressedMeetingToggleKeyUpCode: Int64?
    /// Set on the meeting-toggle keyDown, cleared on its keyUp - guards
    /// against key-repeat autofiring `onMeetingToggle` many times while the
    /// combo is held down, the way the dictation trigger's `triggerActive`
    /// guards `pressTrigger()`.
    private var meetingToggleKeyHeld = false
    /// A key pressed while the modifier-only chord was down turns it into
    /// somebody else's shortcut; the chord then does not fire on release.
    private var chordSawAKey = false
    private var suppressedFixPasteKeyUpCode: Int64?
    /// Mirrors `meetingToggleKeyHeld` for the Fix Paste binding - see that
    /// property's comment.
    private var fixPasteKeyHeld = false
    private let accessibilityCheck: () -> Bool
    private let modifierFlagsState: () -> CGEventFlags
    private let modifierReleaseCheckInterval: TimeInterval
    private let maximumHoldDuration: TimeInterval = 2 * 60 * 60
    private let defaults: UserDefaults

    private static let meetingToggleKeyCodeKey = "trigger.meetingToggle.keyCode.v1"
    private static let meetingToggleFlagsKey = "trigger.meetingToggle.flags.v1"
    private static let fixPasteKeyCodeKey = "trigger.fixPaste.keyCode.v1"
    private static let fixPasteFlagsKey = "trigger.fixPaste.flags.v1"

    /// Stored independently of `triggerKey` above - two bindings, two sets of
    /// defaults keys, so learning one can never clobber the other.
    var meetingToggleBinding: MeetingToggleBinding {
        get {
            guard defaults.object(forKey: Self.meetingToggleKeyCodeKey) != nil else {
                return .default
            }
            let keyCode = Int64(defaults.integer(forKey: Self.meetingToggleKeyCodeKey))
            let rawFlags = UInt64(bitPattern: Int64(defaults.integer(forKey: Self.meetingToggleFlagsKey)))
            return MeetingToggleBinding(
                keyCode: keyCode,
                flags: MeetingToggleBinding.normalizedModifiers(from: CGEventFlags(rawValue: rawFlags))
            )
        }
        set {
            let normalized = MeetingToggleBinding.normalizedModifiers(from: newValue.flags)
            defaults.set(Int(newValue.keyCode), forKey: Self.meetingToggleKeyCodeKey)
            defaults.set(Int(normalized.rawValue), forKey: Self.meetingToggleFlagsKey)
            meetingToggleKeyHeld = false
            suppressedMeetingToggleKeyUpCode = nil
        }
    }

    /// Stored independently of both bindings above, same reasoning: its own
    /// defaults keys so learning or resetting one can never clobber another.
    var fixPasteBinding: MeetingToggleBinding {
        get {
            guard defaults.object(forKey: Self.fixPasteKeyCodeKey) != nil else {
                return .fixPasteDefault
            }
            let keyCode = Int64(defaults.integer(forKey: Self.fixPasteKeyCodeKey))
            let rawFlags = UInt64(bitPattern: Int64(defaults.integer(forKey: Self.fixPasteFlagsKey)))
            return MeetingToggleBinding(
                keyCode: keyCode,
                flags: MeetingToggleBinding.normalizedModifiers(from: CGEventFlags(rawValue: rawFlags))
            )
        }
        set {
            let normalized = MeetingToggleBinding.normalizedModifiers(from: newValue.flags)
            defaults.set(Int(newValue.keyCode), forKey: Self.fixPasteKeyCodeKey)
            defaults.set(Int(normalized.rawValue), forKey: Self.fixPasteFlagsKey)
            fixPasteKeyHeld = false
            suppressedFixPasteKeyUpCode = nil
        }
    }

    var triggerKey: TriggerKey {
        get {
            let raw = UserDefaults.standard.string(forKey: "trigger.key") ?? TriggerKey.fn.rawValue
            return TriggerKey(rawValue: raw) ?? .fn
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: "trigger.key")
            triggerActive = false
            suppressedKeyUpCode = nil
        }
    }

    var triggerLabel: String { triggerKey.label }

    // A missed key-up must eventually finish the recording instead of leaving it stuck.
    private var safetyTimer: Timer?
    /// The chord's twin of `safetyTimer`. A modifier-up the tap never saw
    /// must still release the chord: measured 7 September, two of the
    /// owner's three Control+Option presses logged the chord going down and
    /// never a release, and the same tap has recovered a missed trigger-up
    /// for the dictation modifier before. So while the chord is held the
    /// physical flag state is polled, exactly as it is for the dictation
    /// hold, and a release the events skipped is taken from there.
    private var chordSafetyTimer: Timer?

    init(
        setupTapOnInit: Bool = true,
        initialTapActive: Bool? = nil,
        accessibilityCheck: @escaping () -> Bool = { AXIsProcessTrusted() },
        modifierFlagsState: @escaping () -> CGEventFlags = {
            CGEventSource.flagsState(.combinedSessionState)
        },
        modifierReleaseCheckInterval: TimeInterval = 0.25,
        defaults: UserDefaults = .standard
    ) {
        self.accessibilityCheck = accessibilityCheck
        self.modifierFlagsState = modifierFlagsState
        self.modifierReleaseCheckInterval = modifierReleaseCheckInterval
        self.defaults = defaults
        if let initialTapActive {
            tapActive = initialTapActive
        }
        if setupTapOnInit {
            setupTap()
        }
    }

    // MARK: - Tap setup

    @discardableResult
    func setupTap() -> Bool {
        teardownTap()

        guard accessibilityCheck() else {
            updateTapActive(false)
            scheduleRetry()
            return false
        }

        // Listen to flagsChanged + keyDown/keyUp (macOS 26 may route FN differently)
        let mask: CGEventMask =
            (1 << CGEventType.flagsChanged.rawValue) |
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue)

        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon -> Unmanaged<CGEvent>? in
                let mgr = Unmanaged<HotkeyManager>.fromOpaque(refcon!).takeUnretainedValue()
                let disposition = mgr.processEvent(type: type, event: event)
                return disposition == .suppress ? nil : Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            updateTapActive(false)
            print("HotkeyManager: tapCreate failed — try removing and re-adding WhisperType in Accessibility")
            scheduleRetry()
            return false
        }

        eventTap = tap
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        updateTapActive(true)
        retryTimer?.invalidate()
        retryTimer = nil
        print("HotkeyManager: tap active")
        return true
    }

    // MARK: - Event processing

    @discardableResult
    func beginLearningTrigger() -> Bool {
        guard tapActive, !isLearningTrigger else { return false }
        isLearningTrigger = true
        triggerActive = false
        suppressedKeyUpCode = nil
        debug("learning started")
        return true
    }

    func cancelLearningTrigger(
        reason: TriggerLearningCancellationReason,
        suppressingKeyUpFor keyCode: Int64? = nil
    ) {
        guard isLearningTrigger else { return }
        isLearningTrigger = false
        triggerActive = false
        suppressedKeyUpCode = keyCode
        debug("learning cancelled reason=\(reason)")
        DispatchQueue.main.async { self.onTriggerLearningCancelled?(reason) }
    }

    /// Mirrors `beginLearningTrigger()`/`cancelLearningTrigger` for the second
    /// binding. The two learning modes are mutually exclusive - each begin
    /// guards on the other not being active - so one key press can never be
    /// read as an answer to two different prompts at once.
    @discardableResult
    func beginLearningMeetingToggle() -> Bool {
        guard tapActive, !isLearningTrigger, !isLearningMeetingToggle else { return false }
        isLearningMeetingToggle = true
        meetingToggleKeyHeld = false
        suppressedMeetingToggleKeyUpCode = nil
        debug("learning meeting toggle started")
        return true
    }

    func cancelLearningMeetingToggle(
        reason: TriggerLearningCancellationReason,
        suppressingKeyUpFor keyCode: Int64? = nil
    ) {
        guard isLearningMeetingToggle else { return }
        isLearningMeetingToggle = false
        suppressedMeetingToggleKeyUpCode = keyCode
        debug("learning meeting toggle cancelled reason=\(reason)")
        DispatchQueue.main.async { self.onMeetingToggleLearningCancelled?(reason) }
    }

    @discardableResult
    func processObservedEvent(type: CGEventType, keyCode: Int64, flags: CGEventFlags) -> HotkeyEventDisposition {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            reenableTap(after: type)
            return .passThrough
        }

        if type == .keyUp, suppressedKeyUpCode == keyCode {
            suppressedKeyUpCode = nil
            return .suppress
        }

        if type == .keyUp, suppressedMeetingToggleKeyUpCode == keyCode {
            suppressedMeetingToggleKeyUpCode = nil
            return .suppress
        }

        if type == .keyUp, suppressedFixPasteKeyUpCode == keyCode {
            suppressedFixPasteKeyUpCode = nil
            return .suppress
        }

        if isLearningMeetingToggle {
            if type == .keyDown, keyCode == Int64(kVK_Escape) {
                cancelLearningMeetingToggle(reason: .escape, suppressingKeyUpFor: keyCode)
                return .suppress
            }
            if type == .keyDown {
                let modifiers = MeetingToggleBinding.normalizedModifiers(from: flags)
                // A combo with no modifier would bind an ordinary letter
                // globally, stealing it from every app; wait for a real one.
                guard !modifiers.isEmpty else { return .suppress }
                let learned = MeetingToggleBinding(keyCode: keyCode, flags: modifiers)
                isLearningMeetingToggle = false
                meetingToggleBinding = learned
                suppressedMeetingToggleKeyUpCode = keyCode
                debug("learned meeting toggle label=\(learned.label) keyCode=\(keyCode) flags=\(modifiers.rawValue)")
                DispatchQueue.main.async { self.onMeetingToggleLearned?(learned.label) }
                return .suppress
            }
            if type == .flagsChanged {
                let modifiers = MeetingToggleBinding.normalizedModifiers(from: flags)
                // Two or more modifiers held together bind as a chord with no
                // letter (the owner's Control+Option). One modifier alone is
                // just the start of a combo and keeps waiting.
                if modifiers.rawValue.nonzeroBitCount >= 2 {
                    let learned = MeetingToggleBinding(keyCode: MeetingToggleBinding.modifierOnlyKeyCode, flags: modifiers)
                    isLearningMeetingToggle = false
                    meetingToggleBinding = learned
                    meetingToggleKeyHeld = true
                    debug("learned meeting toggle chord label=\(learned.label) flags=\(modifiers.rawValue)")
                    DispatchQueue.main.async { self.onMeetingToggleLearned?(learned.label) }
                }
            }
            // flagsChanged while waiting for the combo's keyDown: swallow it
            // so a bare modifier press does not leak to the app underneath.
            return .suppress
        }

        // A modifier-only chord fires when it is RELEASED, and only if no key
        // was pressed while it was down: Control+Option+F is a different
        // shortcut that passes through the same modifier state on the way
        // to F, and firing on the way down toggled the meeting every time.
        // The dictation trigger is a held modifier too (Left Control), so the
        // chord's first half may already have started a dictation; that hold
        // is released the moment the chord completes - AppDelegate drops
        // holds this short as a stray tap.
        if meetingToggleBinding.isModifierOnly {
            if type == .flagsChanged {
                // Diagnostic (7 September): the owner pressed the chord and
                // the log showed only the dictation trigger. One line per
                // modifier change with Option in it says what the chord saw.
                debug("chord sees flags=\(MeetingToggleBinding.normalizedModifiers(from: flags).rawValue) keyCode=\(keyCode) held=\(meetingToggleKeyHeld) sawKey=\(chordSawAKey)")
                if meetingToggleBinding.chordIsDown(flags: flags) {
                    if !meetingToggleKeyHeld {
                        meetingToggleKeyHeld = true
                        chordSawAKey = false
                        startChordSafetyTimer()
                        if triggerActive {
                            debug("meeting toggle chord: releasing the dictation hold as a stray tap")
                            releaseTrigger()
                        }
                    }
                    return .passThrough
                } else if meetingToggleKeyHeld {
                    releaseChord()
                }
            } else if type == .keyDown, meetingToggleKeyHeld {
                debug("chord saw a key: keyCode=\(keyCode) flags=\(MeetingToggleBinding.normalizedModifiers(from: flags).rawValue)")
                chordSawAKey = true
            }
        }

        // A held meeting-toggle key's matching keyUp always needs closing,
        // even if a modifier lifted first and the flags on this event no
        // longer match the binding exactly - checked before the exact-match
        // block below, on keyCode alone, so `meetingToggleKeyHeld` cannot get
        // stuck true and silently disable the shortcut on the next press.
        if type == .keyUp, keyCode == meetingToggleBinding.keyCode, meetingToggleKeyHeld {
            meetingToggleKeyHeld = false
            return .suppress
        }

        if type == .keyDown, meetingToggleBinding.matches(keyCode: keyCode, flags: flags) {
            if meetingToggleKeyHeld {
                // Key-repeat while held: already acted on, ignore.
                return .suppress
            }
            meetingToggleKeyHeld = true
            if triggerActive {
                // Dictation owns the microphone right now; a toggle press
                // mid-hold must not race the hold's own release logic, so it
                // is swallowed rather than acted on.
                debug("meeting toggle ignored: dictation trigger held")
            } else {
                debug("meeting toggle keyCode=\(keyCode)")
                DispatchQueue.main.async { self.onMeetingToggle?() }
            }
            return .suppress
        }

        // Mirrors the meeting-toggle keyDown-match block above, for the
        // third independent binding: Fix Paste. `fixPasteBinding` is never
        // modifier-only by default (Control+Option+F carries a real key), so
        // there is no flagsChanged chord path to mirror too, only the
        // keyDown match and its held/repeat guard.
        if type == .keyUp, keyCode == fixPasteBinding.keyCode, fixPasteKeyHeld {
            fixPasteKeyHeld = false
            return .suppress
        }

        if type == .keyDown, fixPasteBinding.matches(keyCode: keyCode, flags: flags) {
            if fixPasteKeyHeld {
                // Key-repeat while held: already acted on, ignore.
                return .suppress
            }
            fixPasteKeyHeld = true
            if triggerActive {
                // Same rule as the meeting toggle: dictation owns the
                // microphone, so a Fix Paste press mid-hold is swallowed
                // rather than acted on.
                debug("fix paste ignored: dictation trigger held")
            } else {
                debug("fix paste keyCode=\(keyCode)")
                DispatchQueue.main.async { self.onFixPaste?() }
            }
            return .suppress
        }

        if isLearningTrigger {
            if type == .keyDown, keyCode == Int64(kVK_Escape) {
                cancelLearningTrigger(reason: .escape, suppressingKeyUpFor: keyCode)
                return .suppress
            }

            if let learned = learnCandidate(type: type, keyCode: keyCode, flags: flags) {
                isLearningTrigger = false
                triggerActive = false
                if !learned.usesFlagsChanged {
                    suppressedKeyUpCode = learned.keyCode
                }
                applyLearnedTrigger(learned)
                debug("learned trigger label=\(learned.label) keyCode=\(learned.keyCode) flagsChanged=\(learned.usesFlagsChanged)")
                DispatchQueue.main.async { self.onTriggerLearned?(learned.label) }
                return learned.usesFlagsChanged ? .passThrough : .suppress
            }
        }

        switch type {
        case .flagsChanged:
            guard triggerKey.usesFlagsChanged, keyCode == triggerKey.keyCode else { return .passThrough }
            processModifierChange(flags: flags)
            return .passThrough

        case .keyDown:
            guard !triggerKey.usesFlagsChanged, keyCode == triggerKey.keyCode else { return .passThrough }
            if !triggerActive {
                pressTrigger()
            }
            return .suppress

        case .keyUp:
            guard !triggerKey.usesFlagsChanged, keyCode == triggerKey.keyCode else { return .passThrough }
            if triggerActive {
                releaseTrigger()
            }
            return .suppress

        default:
            return .passThrough
        }
    }

    private func processEvent(type: CGEventType, event: CGEvent) -> HotkeyEventDisposition {
        processObservedEvent(
            type: type,
            keyCode: event.getIntegerValueField(.keyboardEventKeycode),
            flags: event.flags
        )
    }

    private func learnCandidate(type: CGEventType, keyCode: Int64, flags: CGEventFlags) -> LearnedTrigger? {
        switch type {
        case .flagsChanged:
            if let preset = TriggerKey.presets.first(where: { $0.keyCode == keyCode && $0.usesFlagsChanged }) {
                guard modifierIsPressed(preset, flags: flags) else { return nil }
                return LearnedTrigger(preset: preset, keyCode: preset.keyCode, label: preset.label, usesFlagsChanged: true)
            }

            guard let modifier = modifierForKeyCode(keyCode), flags.contains(modifier.flag) else {
                return nil
            }
            return LearnedTrigger(preset: .custom, keyCode: keyCode, label: modifier.label, usesFlagsChanged: true)

        case .keyDown:
            if let preset = TriggerKey.presets.first(where: { $0.keyCode == keyCode }) {
                return LearnedTrigger(preset: preset, keyCode: preset.keyCode, label: preset.label, usesFlagsChanged: preset.usesFlagsChanged)
            }
            return LearnedTrigger(preset: .custom, keyCode: keyCode, label: labelForKeyCode(keyCode), usesFlagsChanged: false)

        default:
            return nil
        }
    }

    private func applyLearnedTrigger(_ learned: LearnedTrigger) {
        if learned.preset == .custom {
            UserDefaults.standard.set(TriggerKey.custom.rawValue, forKey: "trigger.key")
            UserDefaults.standard.set(Int(learned.keyCode), forKey: "trigger.custom.keyCode")
            UserDefaults.standard.set(learned.label, forKey: "trigger.custom.label")
            UserDefaults.standard.set(learned.usesFlagsChanged, forKey: "trigger.custom.flagsChanged")
        } else {
            triggerKey = learned.preset
        }
    }

    private func processModifierChange(flags: CGEventFlags) {
        let isPressed = modifierIsPressed(triggerKey, flags: flags)

        if isPressed && !triggerActive {
            pressTrigger()
        } else if !isPressed && triggerActive {
            releaseTrigger()
        }
    }

    private func modifierIsPressed(_ trigger: TriggerKey, flags: CGEventFlags) -> Bool {
        switch trigger {
        case .fn:
            return flags.contains(.maskSecondaryFn)
        case .rightOption:
            return flags.contains(.maskAlternate)
        case .rightControl:
            return flags.contains(.maskControl)
        case .rightCommand:
            return flags.contains(.maskCommand)
        case .custom:
            guard let modifier = modifierForKeyCode(trigger.keyCode) else { return false }
            return flags.contains(modifier.flag)
        case .f19:
            return false
        }
    }

    private func pressTrigger() {
        guard !triggerActive else { return }
        triggerActive = true
        startSafetyTimer()
        debug("trigger down \(triggerLabel)")
        DispatchQueue.main.async { self.onKeyDown?() }
    }

    private func releaseTrigger() {
        guard triggerActive else { return }
        triggerActive = false
        safetyTimer?.invalidate()
        safetyTimer = nil
        debug("trigger up \(triggerLabel)")
        DispatchQueue.main.async { self.onKeyUp?() }
    }

    /// The chord's release, whether the tap saw the modifier-up or
    /// `chordSafetyTimer` read it off the physical flags: fires the toggle
    /// once, unless a key was pressed inside the chord.
    private func releaseChord() {
        guard meetingToggleKeyHeld else { return }
        meetingToggleKeyHeld = false
        chordSafetyTimer?.invalidate()
        chordSafetyTimer = nil
        if !chordSawAKey {
            debug("meeting toggle chord \(meetingToggleBinding.label)")
            DispatchQueue.main.async { self.onMeetingToggle?() }
        }
    }

    private func startChordSafetyTimer() {
        chordSafetyTimer?.invalidate()
        chordSafetyTimer = Timer.scheduledTimer(
            withTimeInterval: modifierReleaseCheckInterval,
            repeats: true
        ) { [weak self] _ in
            guard let self else { return }
            guard self.meetingToggleKeyHeld else {
                self.chordSafetyTimer?.invalidate()
                self.chordSafetyTimer = nil
                return
            }
            if !self.meetingToggleBinding.chordIsDown(flags: self.modifierFlagsState()) {
                self.debug("recovering missed chord release for \(self.meetingToggleBinding.label)")
                self.releaseChord()
            }
        }
    }

    private func startSafetyTimer() {
        safetyTimer?.invalidate()
        if triggerKey.usesFlagsChanged {
            safetyTimer = Timer.scheduledTimer(
                withTimeInterval: modifierReleaseCheckInterval,
                repeats: true
            ) { [weak self] _ in
                guard let self else { return }
                if !self.modifierIsPressed(self.triggerKey, flags: self.modifierFlagsState()) {
                    self.debug("recovering missed trigger up for \(self.triggerLabel)")
                    self.releaseTrigger()
                }
            }
        } else {
            safetyTimer = Timer.scheduledTimer(withTimeInterval: maximumHoldDuration, repeats: false) { [weak self] _ in
                self?.releaseTrigger()
            }
        }
    }

    // MARK: - Retry

    private func scheduleRetry() {
        retryTimer?.invalidate()
        retryTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.accessibilityCheck() { self.setupTap() }
        }
    }

    private func teardownTap() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            eventTap = nil
        }
        updateTapActive(false)
        triggerActive = false
        isLearningTrigger = false
        suppressedKeyUpCode = nil
        safetyTimer?.invalidate()
        safetyTimer = nil
        chordSafetyTimer?.invalidate()
        chordSafetyTimer = nil
        meetingToggleKeyHeld = false
    }

    deinit {
        retryTimer?.invalidate()
        teardownTap()
    }

    private func debug(_ message: String) {
        DebugLogger.shared.log(message, source: "HotkeyManager")
    }

    private func reenableTap(after type: CGEventType) {
        guard let tap = eventTap else {
            debug("tap disabled event received without active tap for type \(type.rawValue)")
            return
        }

        CGEvent.tapEnable(tap: tap, enable: true)
        updateTapActive(true)
        debug("tap re-enabled after \(type.rawValue)")
    }

    private func updateTapActive(_ isActive: Bool) {
        guard tapActive != isActive else { return }
        tapActive = isActive
        let callback = onTapStateChange
        if Thread.isMainThread {
            callback?(isActive)
        } else {
            DispatchQueue.main.async { callback?(isActive) }
        }
    }
}

private struct LearnedTrigger {
    let preset: TriggerKey
    let keyCode: Int64
    let label: String
    let usesFlagsChanged: Bool
}

private struct ModifierTrigger {
    let flag: CGEventFlags
    let label: String
}

private func modifierForKeyCode(_ keyCode: Int64) -> ModifierTrigger? {
    switch Int(keyCode) {
    case kVK_Function: return ModifierTrigger(flag: .maskSecondaryFn, label: "FN / Globe")
    case kVK_Option: return ModifierTrigger(flag: .maskAlternate, label: "Left Option")
    case kVK_RightOption: return ModifierTrigger(flag: .maskAlternate, label: "Right Option")
    case kVK_Control: return ModifierTrigger(flag: .maskControl, label: "Left Control")
    case kVK_RightControl: return ModifierTrigger(flag: .maskControl, label: "Right Control")
    case kVK_Command: return ModifierTrigger(flag: .maskCommand, label: "Left Command")
    case kVK_RightCommand: return ModifierTrigger(flag: .maskCommand, label: "Right Command")
    case kVK_Shift: return ModifierTrigger(flag: .maskShift, label: "Left Shift")
    case kVK_RightShift: return ModifierTrigger(flag: .maskShift, label: "Right Shift")
    case kVK_CapsLock: return ModifierTrigger(flag: .maskAlphaShift, label: "Caps Lock")
    default: return nil
    }
}

private func labelForKeyCode(_ keyCode: Int64) -> String {
    switch Int(keyCode) {
    case kVK_Space: return "Space"
    case kVK_Tab: return "Tab"
    case kVK_Return: return "Return"
    case kVK_Escape: return "Escape"
    case kVK_Delete: return "Delete"
    case kVK_ForwardDelete: return "Forward Delete"
    case kVK_Home: return "Home"
    case kVK_End: return "End"
    case kVK_PageUp: return "Page Up"
    case kVK_PageDown: return "Page Down"
    case kVK_LeftArrow: return "Left Arrow"
    case kVK_RightArrow: return "Right Arrow"
    case kVK_UpArrow: return "Up Arrow"
    case kVK_DownArrow: return "Down Arrow"
    case kVK_F1: return "F1"
    case kVK_F2: return "F2"
    case kVK_F3: return "F3"
    case kVK_F4: return "F4"
    case kVK_F5: return "F5"
    case kVK_F6: return "F6"
    case kVK_F7: return "F7"
    case kVK_F8: return "F8"
    case kVK_F9: return "F9"
    case kVK_F10: return "F10"
    case kVK_F11: return "F11"
    case kVK_F12: return "F12"
    case kVK_F13: return "F13"
    case kVK_F14: return "F14"
    case kVK_F15: return "F15"
    case kVK_F16: return "F16"
    case kVK_F17: return "F17"
    case kVK_F18: return "F18"
    case kVK_F19: return "F19"
    case kVK_ANSI_A: return "A"
    case kVK_ANSI_B: return "B"
    case kVK_ANSI_C: return "C"
    case kVK_ANSI_D: return "D"
    case kVK_ANSI_E: return "E"
    case kVK_ANSI_F: return "F"
    case kVK_ANSI_G: return "G"
    case kVK_ANSI_H: return "H"
    case kVK_ANSI_I: return "I"
    case kVK_ANSI_J: return "J"
    case kVK_ANSI_K: return "K"
    case kVK_ANSI_L: return "L"
    case kVK_ANSI_M: return "M"
    case kVK_ANSI_N: return "N"
    case kVK_ANSI_O: return "O"
    case kVK_ANSI_P: return "P"
    case kVK_ANSI_Q: return "Q"
    case kVK_ANSI_R: return "R"
    case kVK_ANSI_S: return "S"
    case kVK_ANSI_T: return "T"
    case kVK_ANSI_U: return "U"
    case kVK_ANSI_V: return "V"
    case kVK_ANSI_W: return "W"
    case kVK_ANSI_X: return "X"
    case kVK_ANSI_Y: return "Y"
    case kVK_ANSI_Z: return "Z"
    default: return "Key \(keyCode)"
    }
}
