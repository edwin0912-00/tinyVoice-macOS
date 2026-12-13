import Foundation

/// C2: whether the assistant is allowed to do a given thing right now -
/// nothing else. This file builds no UI, calls no model, produces no text.
/// It answers one question for whoever asks it: `permits(_:)` over a
/// closed set of actions. The one property everything else here exists to
/// hold up:
///
/// **Nothing sends anything automatically, ever, and that is a property of
/// the design rather than a setting.**
///
/// ## Why three levels, not four plus extras
///
/// This file used to have one ladder of four rungs - `listenOnly`,
/// `liveTranscript`, `assist`, `proactive` - plus two add-ons, each gated
/// by a minimum rung. That shape treated "notice something" and "answer a
/// question" as neighbouring steps of one scale.
///
/// Measured on 29 August 2026, on this machine: a local answer from
/// `gemma4:12b-it-qat`, on a five-turn context, takes 16 to 18 seconds.
/// The observations `permits(.showObservations)` gates below - topic,
/// unanswered questions, contradictions with an earlier decision - use no
/// model at all and cost nothing. Those were never neighbouring rungs;
/// there is a sixteen-second gap between them, and it changes what the app
/// can offer during a call versus after one. Three levels draw a hard line
/// across that gap instead of blurring it into one more step of a ladder:
///
/// | level | meaning |
/// |---|---|
/// | `off` | nothing at all. The default. |
/// | `watching` | the model-free observations, live during a call - instant, so it can be offered unasked because it costs nothing. Also what permits the live transcript. |
/// | `answering` | adds asking a question, which needs a model, which needs the seconds measured above. In practice this is used after a call, not during one. |
///
/// There are no add-ons any more. Writing a draft and translating both
/// need a model exactly as answering a question does - there was never a
/// state in which either could exist without one - so a separate switch
/// for either, sitting next to a level that had no model at all, was
/// always describing something the app could not actually do. `answering`
/// simply permits all three (see the table inside `permits(_:)` below),
/// with nothing left to turn on or off independently of the level.
///
/// Recording a meeting is not one of these and is not gated here - that is
/// `MeetingRecorder`'s decision, made separately, elsewhere, by the user.
/// Folding it into this level would make starting a recording depend on an
/// assistant-permission setting nobody thinks of as related, so it stays
/// out on purpose.
///
/// ## Hints in the notch are a display setting, not a level
///
/// Whether the observations `watching` already permits also appear
/// layered into the notch overlay while a call is running is
/// a setting of its own when it exists - entirely
/// separate from `AssistantLevel` and never read by `permits(_:)`. The
/// level answers "may this happen at all"; the notch setting answers
/// "where do I want to see this" - two different questions, and mixing
/// them is exactly what made the old four-rung ladder read as arbitrary. A
/// display preference has no business moving what the assistant is
/// permitted to do, and a permission has no business being decided by
/// where a person prefers to look.
///
/// ## Fails closed, not partway
///
/// `AssistantModeState.offDefault` is `off`. A store that cannot be
/// trusted - a missing key, or a level string this build does not
/// recognise either as current or as one of the legacy values "Migration"
/// below maps (including a level string some future version might write) -
/// reads back exactly that default. This file has no way to tell "a
/// future version's new level" apart from "garbage", so both are refused
/// the same way.
///
/// ## Raising is explicit, taking away is not a separate mechanism
///
/// `setLevel(_:)` moves to exactly the level asked - never higher, never
/// lower than requested, regardless of what was stored before. There is no
/// `enableExtra`/`disableExtra` pair any more for it to cascade into: with
/// every extra gone, "lowering the level takes away what it permitted" is
/// no longer a rule this file has to enforce by hand - `permits(_:)` reads
/// the current level fresh on every call, so a level that no longer meets
/// an action's threshold simply stops permitting it the instant
/// `setLevel(_:)` is called, with nothing else to keep in sync. The
/// asymmetry the old design had - turning something on is explicit, losing
/// it to a lower level is not - survives unchanged; it is just inherent to
/// the ordering now, rather than a separate cascade this file writes and
/// tests.
///
/// ## No `.send` action
///
/// `AssistantAction` is the closed set `permits(_:)` is asked about:
/// showing the live transcript, showing the model-free observations,
/// answering when asked, writing a draft, translating. There is
/// deliberately no `.send` case, because nothing in the assistant can send
/// anything - adding one here would imply there is a decision to gate, and
/// there is not. If a future reader finds the omission suspicious enough
/// to "fix", this paragraph is the record that it was not an oversight.
///
/// ## Structurally unable to send
///
/// This file's only dependency is a `UserDefaults` it was handed. It
/// imports nothing beyond `Foundation` and names none of `NSPasteboard`,
/// `FocusedTextReplacer`, `URLSession`, `CGEvent`, `NSWorkspace`,
/// `Process`, `NSSharingService`, `write(to:` or `Data(contentsOf:`.
/// `AssistantModesTests.testFileNamesNoSendCapableSymbol` reads this
/// file's own source and checks for them. That proves this file has no
/// direct reference to a way of sending something - it cannot prove
/// anything about a type this file might one day be handed, since a
/// caller could always pass one in and call it itself, outside this file
/// entirely. See that test's own comment for the same honesty stated
/// again at the point that matters.
///
/// ## Migration
///
/// A store written before this revision may hold one of the old ladder's
/// four raw values - `listenOnly`, `liveTranscript`, `assist`, `proactive`
/// - under the same `assistant.level` key this file still uses.
/// `AssistantModePolicy.state` recognises them on read and maps each to
/// the level named above: `listenOnly` to `off`, `liveTranscript` to
/// `watching`, and both `assist` and `proactive` to `answering`, since
/// `answering` already permits everything either of those two used to.
/// Whatever an old store's `assistant.extras` array held - `draft`,
/// `translate`, anything a future build might have added - is never read
/// by this file at all any more; that key, if still sitting in the store,
/// is simply never looked at. Those names are dropped, and that is
/// correct rather than lossy, because `answering` already permits what
/// they used to gate. An unknown level string - one this build recognises
/// neither as current nor as a mapped legacy value - reads back
/// `AssistantModeState.offDefault`, exactly as an absent key already does;
/// see "Fails closed, not partway" above.
///
/// ## Persistence
///
/// One key, dotted under `assistant.` the same way `trigger.key`,
/// `dim.enabled` and `live.preview.enabled` already are: `assistant.level`
/// (a level's raw string). The `UserDefaults` instance is injected with a
/// `.standard` default, exactly as `RecordingStore.init(directory:
/// defaults:)` already does it. That is
/// injected and persisted the identical way, under its own key
/// (`assistant.notchHints.enabled`) - a second, unrelated stored value, not
/// a second field of this file's own state.
///
/// ## No user-facing strings
///
/// `AssistantLevel.rawValue` is a stable identifier for logs and for the
/// settings key above - not text for a menu. The menu's own wording lands
/// with the menu, in whatever language that dictation is in; a raw English
/// identifier dropped into a Ukrainian interface is exactly the failure
/// "no user-facing strings" is here to prevent.
enum AssistantLevel: String, CaseIterable, Hashable {
    case off
    case watching
    case answering

    /// Position in the ordered ladder above, lowest first. A `switch`
    /// rather than `allCases.firstIndex(of:)` so a new case added later
    /// forces a decision about where it ranks instead of silently
    /// inheriting declaration order.
    fileprivate var rank: Int {
        switch self {
        case .off: return 0
        case .watching: return 1
        case .answering: return 2
        }
    }
}

extension AssistantLevel: Comparable {
    static func < (lhs: AssistantLevel, rhs: AssistantLevel) -> Bool {
        lhs.rank < rhs.rank
    }
}

/// The closed set `permits(_:)` is asked about. See this file's doc
/// comment, "No `.send` action", for why sending is not and will not be
/// one of these.
enum AssistantAction: CaseIterable {
    case showLiveTranscript
    case showObservations
    case answerWhenAsked
    case writeDraft
    case translate
}

/// The level currently in effect. Equatable and Hashable so a test can
/// compare a read-back state to what was written without hand-rolled
/// field comparisons.
struct AssistantModeState: Equatable, Hashable {
    let level: AssistantLevel

    /// `off` - what a brand-new install has, and what any untrusted read
    /// falls back to. See this file's doc comment, "Fails closed, not
    /// partway".
    static let offDefault = AssistantModeState(level: .off)
}

extension AssistantModeState {
    /// The whole policy table in one place, over the closed action set -
    /// pure, so `AssistantModesTests` can enumerate every level against it
    /// directly, with no `UserDefaults` involved.
    ///
    /// | action | minimum level |
    /// |---|---|
    /// | `showLiveTranscript` | `watching` |
    /// | `showObservations` | `watching` |
    /// | `answerWhenAsked` | `answering` |
    /// | `writeDraft` | `answering` |
    /// | `translate` | `answering` |
    func permits(_ action: AssistantAction) -> Bool {
        switch action {
        case .showLiveTranscript, .showObservations:
            return level >= .watching
        case .answerWhenAsked, .writeDraft, .translate:
            return level >= .answering
        }
    }
}

/// The policy itself: reads and writes `AssistantModeState` through an
/// injected `UserDefaults`, and answers `permits(_:)` against whatever is
/// currently stored. See this file's doc comment for the guarantees this
/// type exists to hold up.
struct AssistantModePolicy {
    private enum Keys {
        static let level = "assistant.level"
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// The state currently on record - `AssistantModeState.offDefault`
    /// whenever the store cannot be trusted. See this file's doc comment,
    /// "Fails closed, not partway".
    var state: AssistantModeState {
        guard
            let raw = defaults.string(forKey: Keys.level),
            let level = Self.resolveLevel(fromStored: raw)
        else {
            return .offDefault
        }
        return AssistantModeState(level: level)
    }

    /// Whether `action` is allowed right now, against whatever is
    /// currently stored.
    func permits(_ action: AssistantAction) -> Bool {
        state.permits(action)
    }

    /// Moves the level to exactly `level` - never higher, never lower than
    /// asked, regardless of what was there before. See this file's doc
    /// comment, "Raising is explicit, taking away is not a separate
    /// mechanism".
    func setLevel(_ level: AssistantLevel) {
        defaults.set(level.rawValue, forKey: Keys.level)
    }

    /// Resolves a stored level string against both this build's own raw
    /// values and the four raw values the level ladder used before this
    /// revision - see this file's doc comment, "Migration". `nil` for
    /// anything else, including a level string some future build might
    /// write: this file has no way to tell that apart from garbage, so it
    /// is refused the same way `AssistantLevel(rawValue:)` alone already
    /// refuses an unrecognised string.
    private static func resolveLevel(fromStored raw: String) -> AssistantLevel? {
        if let level = AssistantLevel(rawValue: raw) {
            return level
        }
        switch raw {
        case "listenOnly": return .off
        case "liveTranscript": return .watching
        case "assist", "proactive": return .answering
        default: return nil
        }
    }
}
