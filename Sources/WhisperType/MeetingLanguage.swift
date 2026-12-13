import Foundation

/// The language a meeting is held in - the live lane's own setting.
///
/// Measured on a real call, 2 September 2026: of ~390 live windows the
/// recogniser was asked to guess the language of, it answered `ru` 148 times,
/// `uk` 67, `en` 73, nothing 71, and Croatian, Portuguese, Kazakh and
/// Icelandic for the rest. Nearly half wrong or blank. The reason is not the
/// model: dictation goes through the same Parakeet and comes out right. The
/// reason is that the live lane hands it one second of audio at a time and
/// asks it to guess the language from that second alone - and a second of
/// "ну" is Croatian as far as any detector can tell. Dictation guesses once,
/// over a whole take. The live lane has to guess once too, and then stop.
enum MeetingLanguageSettings {
    static let key = "meeting.language.v1"

    enum Choice: String, CaseIterable {
        case auto
        case ukrainian = "uk"
        case russian = "ru"
        case english = "en"

        var label: String {
            switch self {
            case .auto: return "Auto (multilingual)"
            case .ukrainian: return "Українська"
            case .russian: return "Русский"
            case .english: return "English"
            }
        }

        /// The code handed to the recogniser, or nil for per-window Auto.
        var explicitCode: String? { self == .auto ? nil : rawValue }
    }

    static func choice(defaults: UserDefaults = .standard) -> Choice {
        guard let raw = defaults.string(forKey: key), let choice = Choice(rawValue: raw) else {
            return .auto
        }
        return choice
    }

    static func setChoice(_ choice: Choice, defaults: UserDefaults = .standard) {
        defaults.set(choice.rawValue, forKey: key)
    }
}

/// Applies an explicit meeting language, or lets Auto vote its way to one and
/// off it again.
///
/// An explicit choice (`explicit != nil`) pins every window unconditionally,
/// forever - a person picked it, so nothing here ever second-guesses it.
/// Auto is the hard case, and it has failed in both directions on real
/// recordings:
///
/// - **Never locking.** Per-window `auto` detection on 0.5-2 s of audio is
///   what produced the ~390-window measurement in `MeetingLanguageSettings`'s
///   own doc comment above: `ru` 148, `uk` 67, `en` 73, nothing 71, plus
///   Croatian, Portuguese, Kazakh and Icelandic. A real call's
///   `segments.jsonl` (`meeting-2026-09-03-113154`) shows one speaker
///   labelled `uk, uk, uk, uk, uk, es, en, uk` - five right guesses, two
///   single-window slips, then right again. Every slip is the label visibly
///   changing under a speaker who never stopped talking Ukrainian.
/// - **Locking forever** (decision 74, undone by decision 87 for exactly this
///   reason). Once every window is pinned, the recogniser can only confirm
///   its own pin - three early Ukrainian votes locked the whole meeting, and
///   later genuinely English and Russian speech was forced through Ukrainian
///   for the rest of the call.
///
/// Both are measured, real failures, so the lock now does both jobs: Auto
/// forms a lock from `votesToLock` agreeing votes (unchanged from decision
/// 74), and - new here - breaks it the moment `votesToLock` *consecutive*
/// windows disagree with the lock and agree with each other, at which point
/// it clears completely and re-votes from nothing rather than jumping
/// straight to the new language. The break reuses the lock's own threshold
/// on purpose: nothing measured here says reversing a decision needs a
/// different bar than making one, and reusing the number decision 74 already
/// measured and had accepted is the smaller change. Three consecutive
/// windows survives the real flapping sequence above (which never repeats a
/// wrong language twice in a row, let alone three times), and costs only
/// three windows - 9 s at the live lane's 3 s poll interval
/// (`LiveTranscript.productionPollInterval`) - to admit a real switch.
struct LiveLanguageLock: Equatable {
    /// A window's recognised text needs at least this many words to vote at
    /// all, in either direction - one or two words match either language's
    /// word list too easily to mean anything. Decision 74's own bar,
    /// unchanged because nothing has measured a better one.
    private static let minimumWords = 3
    /// Cumulative agreeing votes needed to form a lock from a cold start,
    /// and - reused, see the type's doc comment - the number of consecutive
    /// disagreeing votes needed to break one.
    private static let votesToLock = 3
    /// A lock only forms when the leading language is ahead of the
    /// runner-up by this much. Two votes to one is a coin that landed the
    /// same way twice, not evidence.
    private static let leadToLock = 2

    let explicit: String?

    /// Cumulative votes while no lock holds. Cleared the instant a lock
    /// forms or breaks - "re-votes from empty" means this map goes back to
    /// empty, not that the breaking run's votes carry over to the next guess.
    private var votes: [String: Int] = [:]
    /// What Auto has voted its way to, if anything. Nil before the first
    /// lock, and nil again for as long as no lock holds after a break.
    private var locked: String?
    /// The language a run of consecutive disagreeing votes is currently
    /// building against `locked`, and how long that run is. Any vote that
    /// agrees with `locked` resets this to nil/0 - only an unbroken run of
    /// votes for the *same* other language ever breaks the lock, so a
    /// meeting that wanders between several wrong guesses without settling
    /// on one never costs the lock its pin.
    private var breakingCode: String?
    private var breakingStreak = 0

    init(explicit: String?) {
        self.explicit = explicit
    }

    /// The code to hand the recogniser for the next window, if any.
    var current: String? { explicit ?? locked }

    /// Casts one window's vote from its own recognised text. Called after
    /// the recogniser has answered, whatever language it was asked for -
    /// a pin does not make its own output trustworthy evidence of what was
    /// actually said, which is exactly how decision 74's lock went wrong.
    /// A no-op whenever an explicit choice is already pinning every window;
    /// Auto is the only mode that ever moves.
    mutating func castVote(recognizedText text: String) {
        guard explicit == nil else { return }
        guard let code = Self.voteCode(for: text) else { return }

        guard let lockedCode = locked else {
            votes[code, default: 0] += 1
            if let winner = Self.winner(of: votes) {
                DebugLogger.shared.log(
                    "live lane language locked to \(winner), votes: \(Self.describe(votes))",
                    source: "LiveTranscript"
                )
                locked = winner
                votes = [:]
            }
            return
        }

        guard code != lockedCode else {
            // Confirms the lock - any disagreement run building against it
            // was wrong about the room having switched.
            breakingCode = nil
            breakingStreak = 0
            return
        }

        if breakingCode == code {
            breakingStreak += 1
        } else {
            breakingCode = code
            breakingStreak = 1
        }

        if breakingStreak >= Self.votesToLock {
            DebugLogger.shared.log(
                "live lane language lock broken, was \(lockedCode), \(breakingStreak) consecutive windows said \(code)",
                source: "LiveTranscript"
            )
            locked = nil
            votes = [:]
            breakingCode = nil
            breakingStreak = 0
        }
    }

    /// `LanguageProfile`'s five-way split, narrowed to the three codes this
    /// app can actually pin (`MeetingLanguageSettings.Choice`): Ukrainian and
    /// Russian map directly, Latin script maps to English - the only Latin
    /// language the menu offers - and a neighbour or an inconclusive window
    /// casts no vote at all, the same as one that is too short. Naming a
    /// neighbour Ukrainian or Russian is the mistake `LanguageProfile` exists
    /// to prevent everywhere else in this app; voting is not an exception.
    private static func voteCode(for text: String) -> String? {
        guard text.split(whereSeparator: { $0.isWhitespace }).count >= minimumWords else { return nil }
        switch LanguageProfile.detect(text) {
        case .ukrainian: return "uk"
        case .russian: return "ru"
        case .latin: return "en"
        case .otherCyrillic, .unknown: return nil
        }
    }

    private static func winner(of votes: [String: Int]) -> String? {
        let sorted = votes.sorted { $0.value > $1.value }
        guard let top = sorted.first, top.value >= votesToLock else { return nil }
        let runnerUp = sorted.dropFirst().first?.value ?? 0
        guard top.value - runnerUp >= leadToLock else { return nil }
        return top.key
    }

    private static func describe(_ votes: [String: Int]) -> String {
        votes.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", ")
    }
}
