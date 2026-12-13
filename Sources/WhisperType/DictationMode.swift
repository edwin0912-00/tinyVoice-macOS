import Foundation

/// How much work is done on the text after it is recognised.
///
/// One ladder, not two switches. Every step keeps the fast local recogniser and
/// adds a stage on top, so the menu can show a single choice instead of asking
/// separately whether the model runs and which model it is.
enum DictationMode: String, CaseIterable {
    /// Raw recogniser output. Nothing added, nothing to wait for.
    case fast
    /// The deterministic glossary: fixes names, costs about a millisecond.
    case fastCorrect
    /// A small local model on top: punctuation, casing and obvious slips.
    case fastCorrectModel
    /// The large model: also normalises names the glossary does not know yet.
    case fastCorrectModelFull

    var label: String {
        switch self {
        case .fast:                  return "Off"
        case .fastCorrect:           return "Learning glossary"
        case .fastCorrectModel:      return "Quick model"
        case .fastCorrectModelFull:  return "Full model"
        }
    }

    var detail: String {
        switch self {
        case .fast:                  return "raw text"
        case .fastCorrect:           return "names it learned, ~1 ms"
        case .fastCorrectModel:      return "punctuation, ~0.9 s"
        case .fastCorrectModelFull:  return "names + punctuation, ~3 s"
        }
    }

    /// The rung the owner wants everyone to see as the default: the glossary
    /// was tuned on this machine's own dictation, costs a millisecond and
    /// cannot damage text. Menus mark it and colour it; nothing else is.
    var isRecommended: Bool { self == .fastCorrect }

    /// What a picker offers. `.fast` - raw recogniser output with the
    /// glossary switched off - is no longer on the menu, on the owner's
    /// instruction ("remove the one with nothing"). The case stays so a
    /// stored value from before still decodes; `from(glossaryEnabled:...)`
    /// can still produce it, and a picker showing the current rung will then
    /// show none ticked, which is the honest picture until a rung is chosen.
    static var selectable: [DictationMode] {
        allCases.filter { $0 != .fast }
    }

    var glossaryEnabled: Bool {
        self != .fast
    }

    var modelEnabled: Bool {
        self == .fastCorrectModel || self == .fastCorrectModelFull
    }

    var modelTier: TextCorrector.ModelTier {
        self == .fastCorrectModelFull ? .full : .quick
    }

    /// Derives the rung from the underlying switches, so the menu can never show
    /// a level that does not match the settings behind it.
    static func from(
        glossaryEnabled: Bool,
        modelEnabled: Bool,
        modelTier: TextCorrector.ModelTier = .quick
    ) -> DictationMode {
        if modelEnabled { return modelTier == .full ? .fastCorrectModelFull : .fastCorrectModel }
        return glossaryEnabled ? .fastCorrect : .fast
    }
}
