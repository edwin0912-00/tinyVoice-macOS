import Foundation

/// Which rung of the correction ladder a meeting's lines go through.
///
/// Its own setting, separate from dictation's, because the two want different
/// answers and used to share one switch. The glossary alone is right for
/// dictation - it was tuned for it, it costs a millisecond, and a dictation
/// that waits is a dictation that gets turned off. A meeting has already
/// waited: its text is written after the call, nobody is watching a cursor, and
/// three seconds a line for punctuation and names costs nothing anyone feels.
/// One switch forced the same rung on both, and the owner asked for them apart.
///
/// Reuses `DictationMode` for the rungs rather than inventing a second ladder:
/// same four steps, same labels, same model tiers. Only the stored key differs.
enum MeetingPolishSettings {
    static let key = "meeting.polish.mode.v1"

    /// Glossary only, matching what dictation ran at the time this was split
    /// out - so introducing the setting changed nothing until somebody moved it.
    static let defaultMode: DictationMode = .fastCorrect

    static func mode(defaults: UserDefaults = .standard) -> DictationMode {
        guard let raw = defaults.string(forKey: key), let mode = DictationMode(rawValue: raw) else {
            return defaultMode
        }
        return mode
    }

    static func setMode(_ mode: DictationMode, defaults: UserDefaults = .standard) {
        defaults.set(mode.rawValue, forKey: key)
    }
}

/// The meeting lane's polisher: the shared `TextCorrector`, driven by the
/// meeting's own rung instead of dictation's.
///
/// `MeetingCoordinator` falls back to using its summariser as the polisher
/// when none is named, and the summariser is this same `TextCorrector` - which
/// would run at dictation's rung. Naming this wrapper is what makes the two
/// settings actually independent rather than merely stored separately.
struct MeetingPolisher: MeetingTextPolishing {
    let corrector: TextCorrector
    let defaults: UserDefaults

    init(corrector: TextCorrector, defaults: UserDefaults = .standard) {
        self.corrector = corrector
        self.defaults = defaults
    }

    func correct(_ text: String, language: String?) async -> String {
        await corrector.correct(text, language: language, mode: MeetingPolishSettings.mode(defaults: defaults))
    }
}
