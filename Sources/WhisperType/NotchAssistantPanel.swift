import AppKit
import CoreText

/// The assistant's surface: a translucent dark panel hanging under the notch.
///
/// Until this existed the assistant was reachable in exactly one place - a pane
/// inside the Live meeting window - and the owner, who had switched it on, had
/// never once seen it do anything. Observations cost no model time, so during a
/// call they belong where a person is already looking, which is under the
/// notch. Not in it: the notch is a hole in the display and cannot hold
/// anything. The owner corrected that wording out loud, and the canon agrees -
/// the light comes out from under the notch.
///
/// Three things are deliberately separate here, and tested separately:
///
/// - `NotchAssistantPanelSettings` is the one preference: whether the panel is
///   shown at all. A "Show hints in the notch" switch stood in the menu for
///   weeks controlling nothing; this is the thing it was waiting for.
/// - `NotchAssistantPanelModel` is pure: level, preference, recording state
///   and content in, one `NotchPanelState` out. Every rule about *what* shows
///   lives there, with no `NSView` in reach, so a test can enumerate it.
/// - `NotchAssistantPanelController` only draws the state it is given and
///   moves between states by fading. Appearing and disappearing by fade rather
///   than by jump was the whole of the owner's complaint about the other
///   animations, and it is asserted, not hoped for.
enum NotchAssistantPanelSettings {
    static let key = "assistant.notchPanel.visible.v1"

    static func isVisible(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: key) as? Bool ?? true
    }

    static func setVisible(_ visible: Bool, defaults: UserDefaults = .standard) {
        defaults.set(visible, forKey: key)
    }

    /// 30 October: the ribbon is the panel's shape, the two transcript lanes
    /// are the legacy one. Kept behind this key for the tests that pin the
    /// lanes and for a way back; no control offers it.
    static let layoutKey = "assistant.notchPanel.layout.v1"

    static func layout(defaults: UserDefaults = .standard) -> NotchPanelLayout {
        NotchPanelLayout(rawValue: defaults.string(forKey: layoutKey) ?? "") ?? .ribbon
    }

    static func setLayout(_ layout: NotchPanelLayout, defaults: UserDefaults = .standard) {
        defaults.set(layout.rawValue, forKey: layoutKey)
    }
}

/// How the panel under the notch is drawn.
enum NotchPanelLayout: String {
    /// Two transcript lanes with anchored callouts; the shape until 30 October.
    case lanes
    /// One line in the notch's own strip, no frame: an answer, a hint or the
    /// live summary, with a muted second line. The owner's pick of
    /// 30 October ("A - Стрічка"), from
    /// `loop/evidence/notch-assistant-20261030/notch-assistant-mockups.png`.
    case ribbon
}

/// What the ribbon says right now: one line, one tone, a muted second line.
struct NotchRibbon: Equatable {
    enum Tone: Equatable {
        /// An answer from the owner's notes, meetings and files: violet dot.
        case answer
        /// Something to say: a contradiction, or a question waiting on him: amber dot.
        case hint
        /// The live summary while nothing else is up: violet dot.
        case summary
    }

    let tone: Tone
    let primary: String
    let secondary: String?
    /// The question on the call this answer is for (P1, 31 October): echoed
    /// in the muted line before the source. Nil when none is known.
    let question: String?
    /// An answer that earned no citation (P3, 31 October): the dot is a ring.
    let isGuess: Bool

    init(tone: Tone, primary: String, secondary: String?, question: String? = nil, isGuess: Bool = false) {
        self.tone = tone
        self.primary = primary
        self.secondary = secondary
        self.question = question
        self.isGuess = isGuess
    }
}

/// The words the ribbon adds in its own language (31 October, P1 and P2):
/// the small tone label before the line and the "re" before the echoed
/// question. The language is the ribbon's own text, detected, so an
/// English call gets English words and a Ukrainian one Ukrainian.
enum NotchRibbonWording {
    struct Words: Equatable {
        let answer: String
        let hint: String
        let summary: String
        let questionPrefix: String
        let openQuote: String
        let closeQuote: String
    }

    static func words(for language: LanguageProfile.Language) -> Words {
        switch language {
        case .ukrainian:
            return Words(answer: "відповідь", hint: "підказка", summary: "конспект", questionPrefix: "до", openQuote: "«", closeQuote: "»")
        case .russian:
            return Words(answer: "ответ", hint: "подсказка", summary: "конспект", questionPrefix: "к", openQuote: "«", closeQuote: "»")
        default:
            return Words(answer: "answer", hint: "hint", summary: "summary", questionPrefix: "re", openQuote: "\u{201C}", closeQuote: "\u{201D}")
        }
    }

    /// The dictation detector answers "unknown" for a short line without a
    /// telling letter or word; a ribbon line is short, so when it does not
    /// decide, the alphabet does: Cyrillic is Ukrainian unless only Russian
    /// letters (ы, э, ъ, ё) appear, anything else is English.
    static func language(of text: String) -> LanguageProfile.Language {
        switch LanguageProfile.detect(text) {
        case .ukrainian: return .ukrainian
        case .russian: return .russian
        default:
            let lowered = text.lowercased()
            let cyrillic = lowered.filter { ("а"..."я").contains($0) || "іїєґыэъё".contains($0) }.count
            let latin = lowered.filter { ("a"..."z").contains($0) }.count
            guard cyrillic > latin else { return .unknown }
            let russianOnly = lowered.contains { "ыэъё".contains($0) }
            let ukrainianOnly = lowered.contains { "іїєґ".contains($0) }
            return russianOnly && !ukrainianOnly ? .russian : .ukrainian
        }
    }

    static func label(for ribbon: NotchRibbon) -> String {
        let words = words(for: language(of: ribbon.primary))
        switch ribbon.tone {
        case .answer: return words.answer
        case .hint: return words.hint
        case .summary: return words.summary
        }
    }

    /// The muted line as drawn: the question first, then the source.
    static func mutedLine(for ribbon: NotchRibbon, questionLimit: Int = 48) -> String? {
        var parts: [String] = []
        if let question = ribbon.question?.trimmingCharacters(in: .whitespacesAndNewlines), !question.isEmpty {
            let words = words(for: language(of: question))
            let shown = question.count > questionLimit ? String(question.prefix(questionLimit)).trimmingCharacters(in: .whitespaces) + "…" : question
            parts.append("\(words.questionPrefix) \(words.openQuote)\(shown)\(words.closeQuote)")
        }
        if let secondary = ribbon.secondary, !secondary.isEmpty { parts.append(secondary) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// The facts in a line (31 October, P1): amounts, percentages, dates and
/// times, set heavier than the words around them so the number is what
/// the eye lands on. A lone digit is not a fact.
enum NotchRibbonFacts {
    private static let pattern = try! NSRegularExpression(
        pattern: #"(?:[€$£]\s?)?\d[\d\u00a0 ]*(?:[.,:]\d+)*(?:\s?(?:%|€|\$|£|грн|k|K|тис\.?|млн))?"#
    )

    static func ranges(in text: String, limit: Int = 4) -> [Range<String.Index>] {
        let whole = NSRange(text.startIndex..., in: text)
        var found: [Range<String.Index>] = []
        for match in pattern.matches(in: text, range: whole) {
            guard var range = Range(match.range, in: text) else { continue }
            while range.upperBound > range.lowerBound, text[text.index(before: range.upperBound)].isWhitespace {
                range = range.lowerBound..<text.index(before: range.upperBound)
            }
            guard text.distance(from: range.lowerBound, to: range.upperBound) >= 2 else { continue }
            found.append(range)
            if found.count == limit { break }
        }
        return found
    }
}

/// The ribbon from the assistant's rows, by what helps most on a call
/// (the owner, 30 October: answer questions from the call, keep a live
/// summary with tasks, hint what to say). Newest row of the strongest kind
/// wins; a row that the session has dropped because the conversation
/// moved on takes its line with it, which is the "until the topic changes"
/// the owner asked for: nothing here counts seconds.
enum NotchRibbonModel {
    static func ribbon(from rows: [AssistantPanelRow]) -> NotchRibbon? {
        let topic = rows.last { $0.kind == .topic }
        if let answer = rows.last(where: { $0.kind == .answerStatement || $0.kind == .brainCallout }) {
            let source = answer.source.isEmpty ? nil : answer.source
            // The row says which question it answers (F1); failing that, the
            // newest question waiting on the call is what a cited answer
            // answers, and a brain callout is not tied to one.
            let inferred = answer.kind == .answerStatement ? rows.last(where: { $0.kind == .unansweredQuestion })?.text : nil
            let question = answer.question ?? inferred
            return NotchRibbon(tone: .answer, primary: answer.text, secondary: source ?? topic?.text,
                               question: question, isGuess: answer.isGuess)
        }
        if let contradiction = rows.last(where: { $0.kind == .contradiction }) {
            let earlier = contradiction.source.isEmpty ? nil : contradiction.source
            return NotchRibbon(tone: .hint, primary: contradiction.text, secondary: earlier ?? topic?.text)
        }
        if let question = rows.last(where: { $0.kind == .unansweredQuestion }) {
            // F6: the gloss of a question asked in another language comes first.
            let under = question.gloss ?? (question.source.isEmpty ? topic?.text : question.source)
            return NotchRibbon(tone: .hint, primary: question.text, secondary: under)
        }
        if let topic {
            return NotchRibbon(tone: .summary, primary: topic.text, secondary: nil)
        }
        return nil
    }

    /// The summary alone: what the watching level shows.
    static func summaryRibbon(from rows: [AssistantPanelRow]) -> NotchRibbon? {
        guard let topic = rows.last(where: { $0.kind == .topic }) else { return nil }
        return NotchRibbon(tone: .summary, primary: topic.text, secondary: nil)
    }
}

/// One line of the live transcript as the panel shows it.
struct NotchTranscriptRow: Equatable {
    let segmentID: String?
    let speaker: String
    let text: String

    init(segmentID: String? = nil, speaker: String, text: String) {
        self.segmentID = segmentID
        self.speaker = speaker
        self.text = text
    }

    /// Whether this row contains any letters (Unicode alphabetic characters).
    /// Rows consisting only of numbers, punctuation, or whitespace are omitted.
    var containsLetters: Bool {
        text.contains(where: \.isLetter)
    }
}

extension Array where Element == NotchTranscriptRow {
    mutating func upsert(_ row: NotchTranscriptRow) {
        if let id = row.segmentID, let index = firstIndex(where: { $0.segmentID == id }) {
            self[index] = row
        } else { append(row) }
    }
}

/// The newest visible transcript row with an observation carrying that exact
/// segment id. Text is deliberately ignored: partials can be revised while a
/// stable segment id remains the same.
struct NotchAnchoredCallout: Equatable {
    let transcriptRow: NotchTranscriptRow
    let callout: AssistantPanelRow

    static func resolve(
        transcript: [NotchTranscriptRow],
        callouts: [AssistantPanelRow]
    ) -> NotchAnchoredCallout? {
        for transcriptRow in transcript.reversed() where transcriptRow.containsLetters {
            guard let segmentID = transcriptRow.segmentID,
                  let callout = callouts.last(where: { $0.anchorSegmentID == segmentID }) else {
                continue
            }
            return NotchAnchoredCallout(transcriptRow: transcriptRow, callout: callout)
        }
        return nil
    }
}

/// Container view that intercepts key navigation for `.proposals` state.
final class NotchContainerView: NSView {
    var keyHandler: ((NSEvent) -> Bool)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let keyHandler, keyHandler(event) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        if let keyHandler, keyHandler(event) {
            return
        }
        super.keyDown(with: event)
    }
}

/// What the panel shows right now. `hidden` is a state, not an absence, so the
/// controller can fade *to* it and the model can say *why* it is hidden.
enum NotchPanelState: Equatable {
    case hidden
    /// The live lane, newest last. `watching` and above.
    case transcript([NotchTranscriptRow])
    /// Answers keeps the same two transcript lanes and adds one callout tied
    /// to the exact segment that caused it.
    case answers(transcript: [NotchTranscriptRow], callouts: [AssistantPanelRow])
    /// Glossary proposals awaiting decision.
    case proposals(current: GlossaryProposals.Proposal, remaining: Int)
    /// 30 October: one line under the notch instead of the lanes.
    case ribbon(NotchRibbon)
    /// 31 October (F5): the summary is ready; a click opens the meeting.
    case card(NotchCard)
    /// 31 October (F4): a guest's voice matched a known name; Yes / No.
    case nameHint(NotchNameHint)
}

/// The rules of what the panel shows, with nothing else in reach.
enum NotchAssistantPanelModel {
    /// How many transcript lines fit under the notch before it becomes a
    /// wall. Six was chosen against the agreed concept, which showed three
    /// with room to spare.
    static let transcriptRowLimit = 6
    /// Shown as the only row of an Answers panel that has nothing to say yet.
    static let listeningPlaceholder = "Listening. Nothing to add yet."

    static func state(
        level: AssistantLevel,
        panelEnabled: Bool,
        isRecording: Bool,
        transcript: [NotchTranscriptRow],
        observations: AssistantPanelContent,
        layout: NotchPanelLayout = .lanes
    ) -> NotchPanelState {
        // The preference is the quiet mode the owner asked for: notch glows,
        // nothing hangs under it. It wins over everything.
        guard panelEnabled else { return .hidden }
        // Nothing is being listened to, so there is nothing to show - and a
        // panel that lingers after a meeting is the "did it stop?" anxiety
        // the notch colour already answers.
        guard isRecording else { return .hidden }

        if layout == .ribbon {
            // No transcript under the notch any more: a line that helps, or
            // nothing. The lanes never answered a question (owner, 30 October).
            let rows: [AssistantPanelRow]
            if case .rows(let built) = observations { rows = built } else { rows = [] }
            switch level {
            case .off:
                return .hidden
            case .watching:
                return NotchRibbonModel.summaryRibbon(from: rows).map { .ribbon($0) } ?? .hidden
            case .answering:
                return NotchRibbonModel.ribbon(from: rows).map { .ribbon($0) } ?? .hidden
            }
        }

        let validTranscript = transcript.filter(\.containsLetters)
        let visibleTranscript = Array(validTranscript.suffix(transcriptRowLimit))
        switch level {
        case .off:
            return .hidden
        case .watching:
            return .transcript(visibleTranscript)
        case .answering:
            if case .rows(let rows) = observations {
                return .answers(transcript: visibleTranscript, callouts: rows)
            }
            return .answers(transcript: visibleTranscript, callouts: [])
        }
    }
}

/// Draws a `NotchPanelState` under the notch and fades between states.
@MainActor
final class NotchAssistantPanelController {

    /// Width of the panel in points. From the agreed concept.
    static let width: CGFloat = 520
    /// Horizontal inset on left and right of the container.
    static let horizontalInset: CGFloat = 24
    /// Available width inside the panel's insets.
    static var contentWidth: CGFloat { width - 2 * horizontalInset }
    /// Lane width for the two-lane transcript. Spacing between lanes is 22 pt.
    static var laneWidth: CGFloat { (contentWidth - 22) / 2 }
    /// The two lanes' colours: you cool, the guest warm. A lane is told apart
    /// by colour before a word is read.
    static let youColour = NSColor(calibratedRed: 0.72, green: 0.64, blue: 1.00, alpha: 1)
    static let guestColour = NSColor(calibratedRed: 1.00, green: 0.80, blue: 0.50, alpha: 1)
    static let laneRowLimit = 4
    /// How far below the notch's bottom the panel's shoulders reach full
    /// width. The panel's top edge is exactly the notch's width and colour,
    /// so it reads as the notch opening downward rather than as a card
    /// hung under it; the shoulders are the liquid part.
    static let shoulderDrop: CGFloat = 8
    /// Bottom corners only - the top corners meet the notch and are square.
    static let bottomRadius: CGFloat = 34
    /// The last part of the panel dissolves instead of ending at an edge:
    /// this fraction of the height, from the bottom, fades to nothing.
    static let featherFraction: CGFloat = 0.26
    /// Content never sits inside the feather: this much bottom inset keeps
    /// the newest line clear of the dissolve. On the first real screen
    /// capture (3 September) the feather ate the newest, brightest line.
    static let bottomInset: CGFloat = 22
    /// The panel grows out of the notch over this, and retracts back into it
    /// over `retractSeconds`. Not a fade: the notch opens and closes.
    static let revealSeconds: TimeInterval = 0.7
    static let retractSeconds: TimeInterval = 0.35
    /// Each new or changed row arrives over this: opacity from nothing,
    /// scale from slightly small, blur from soft to sharp, and a short
    /// sideways drift. The drift's direction carries meaning - see
    /// `RowChange`.
    static let rowRiseSeconds: TimeInterval = 0.5
    /// A ribbon that changes while shown fades in over this (31 October, P3).
    static let ribbonChangeSeconds: TimeInterval = 0.18
    /// How far a row drifts in, in points, and how soft it starts.
    static let rowDriftPoints: CGFloat = 14
    static let rowStartScale: CGFloat = 0.94
    static let rowStartBlur: CGFloat = 6
    /// A replaced row's old text leaves over this, blurring out.
    static let rowLeaveSeconds: TimeInterval = 0.28

    /// The arrival's curve, as cubic-bezier control points, shared by the
    /// animation and by the frame probe so the two cannot drift apart.
    ///
    /// Measured off rendered frames on 5 September: the previous curve
    /// (0.2, 0.8, 0.2, 1.0) had a row 68% of the way there at 100 ms of its
    /// 500 and 95% at 250 - the eye read it as a pop with a long settle, not
    /// as an appearance. This one keeps the travel in the middle of the
    /// half second: 16% at 100 ms, 76% at 250, and a soft landing after.
    static let arrivalCurve: (x1: Float, y1: Float, x2: Float, y2: Float) = (0.35, 0.0, 0.25, 1.0)

    /// The reveal's curve. The old (0.18, 0.9, 0.22, 1.0) was the same shape
    /// as the old arrival - most of the opening in the first tenth. Slightly
    /// eased-out rather than symmetric, because a window growing out of a
    /// hole should still lead a little.
    static let revealCurve: (x1: Float, y1: Float, x2: Float, y2: Float) = (0.4, 0.0, 0.2, 1.0)
    static let calloutWidth: CGFloat = 224
    static let calloutGap: CGFloat = 8
    static let calloutScreenInset: CGFloat = 8
    private static let calloutRadius: CGFloat = 16
    private static let calloutPadding: CGFloat = 12
    private static let calloutMinHeight: CGFloat = 88

    private let panel: NSPanel
    /// Tests: the panel's content, for the visual probe of the ribbon.
    var contentViewForTesting: NSView? { panel.contentView }
    private let container: NSView
    /// The OS material view, kept so the gallery can change its style and
    /// tint on the live compositor - the one place glass can be looked at.
    private var glassView: NSView?
    /// The button beside the notch and the hints that flash while collapsed.
    let accessory = NotchAccessory()
    /// What the model last asked for, so un-collapsing can bring it back.
    private var lastRequested: NotchPanelState = .hidden
    var isCollapsed: Bool { accessory.isCollapsed }
    private let stack: NSStackView
    private let tag: NSTextField
    /// The light on the glass: a rim along the outline and a soft top light,
    /// both on their own layer-backed view above the material. Without them
    /// the material read as a flat grey rectangle on the first screen capture.
    private let lightView: NSView
    private let rim = CAGradientLayer()
    private let rimStroke = CAShapeLayer()
    private let topLight = CAGradientLayer()
    /// The notch's own black, poured down into the glass: opaque at the join,
    /// gone by a third of the way down. This is what makes the panel read as
    /// the notch stretched rather than a window hung under it.
    private let pour = CAGradientLayer()
    private let bridge = CAShapeLayer()
    /// The callout is a separate transparent panel so the approved 520 pt
    /// notch glass never shifts or grows. Only its own system-glass content
    /// extends to the right of the anchored transcript row.
    private let calloutPanel: NSPanel
    private let calloutContainer: NSView
    private let calloutKindLabel: NSTextField
    private let calloutTextLabel: NSTextField
    private let calloutSourceLabel: NSTextField
    private let calloutStack: NSStackView
    private var laneRows: [Side: [NotchTranscriptRow]] = [:]
    private var transcriptViews: [String: NSView] = [:]
    private(set) var presented: NotchPanelState = .hidden
    private(set) var presentedCallout: NotchAnchoredCallout?
    private var renderedCallout: NotchAnchoredCallout?
    private var rowViews: [NSView] = []
    /// The ribbon on screen, so a change can fade in instead of snapping (P3).
    private var lastRibbon: NotchRibbon?
    private var panelGeneration = 0
    var onProposalAccepted: ((GlossaryProposals.Proposal) -> Void)?
    var onProposalRejected: ((GlossaryProposals.Proposal) -> Void)?
    var shouldAcceptProposal: ((GlossaryProposals.Proposal) -> Bool)?
    private var proposalQueue: [GlossaryProposals.Proposal] = []
    private var stateBeforeProposals: NotchPanelState = .hidden

    /// How a row got here, which decides how it arrives.
    ///
    /// The live lane grows in two ways and they should read differently. A
    /// **new** utterance is a new line: it starts a sentence, so it drifts in
    /// from the left, the way reading begins. A **changed** line is the
    /// recogniser revising a partial - words appended or corrected at the
    /// end - so the new text drifts in from the right, where the sentence is
    /// still being written, while the old text blurs out beneath it. A line
    /// that is the same does not move at all: motion that carries no
    /// information is noise.
    enum RowChange: Equatable {
        case unchanged
        case new
        case changed(previous: String)

        static func diff(previous: [NotchTranscriptRow], current: [NotchTranscriptRow]) -> [RowChange] {
            // ponytail: the scan is bounded by the four-row lane cap; map IDs if that cap grows.
            current.map { row in
                guard let segmentID = row.segmentID,
                      let previousRow = previous.first(where: { $0.segmentID == segmentID }) else {
                    return previous.contains(where: { $0.segmentID == nil && $0.text == row.text })
                        ? .unchanged
                        : .new
                }
                return previousRow.text == row.text ? .unchanged : .changed(previous: previousRow.text)
            }
        }
    }

    /// Where the notch is, in screen coordinates - supplied by whoever knows
    /// (`OverlayController`), never measured twice.
    var apertureProvider: (() -> CGRect?)?

    init() {
        panel = NSPanel(
            contentRect: CGRect(x: 0, y: 0, width: Self.width, height: 120),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        calloutPanel = NSPanel(
            contentRect: CGRect(x: 0, y: 0, width: Self.calloutWidth, height: 88),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        calloutContainer = NSView()
        calloutKindLabel = NSTextField(wrappingLabelWithString: "")
        calloutTextLabel = NSTextField(wrappingLabelWithString: "")
        calloutSourceLabel = NSTextField(wrappingLabelWithString: "")
        calloutStack = NSStackView(views: [calloutKindLabel, calloutTextLabel, calloutSourceLabel])

        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.maximumWindow)))
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.alphaValue = 0

        calloutPanel.isOpaque = false
        calloutPanel.backgroundColor = .clear
        calloutPanel.hasShadow = false
        calloutPanel.ignoresMouseEvents = true
        calloutPanel.level = panel.level
        calloutPanel.collectionBehavior = panel.collectionBehavior
        calloutPanel.alphaValue = 0

        calloutContainer.wantsLayer = true
        calloutContainer.layer?.backgroundColor = NSColor.clear.cgColor
        let calloutGlass = Self.makeGlass(cornerRadius: Self.calloutRadius)
        calloutGlass.translatesAutoresizingMaskIntoConstraints = false
        calloutContainer.addSubview(calloutGlass)

        calloutKindLabel.font = .systemFont(ofSize: 9.5, weight: .semibold)
        calloutKindLabel.lineBreakMode = .byWordWrapping
        calloutKindLabel.maximumNumberOfLines = 0
        calloutKindLabel.preferredMaxLayoutWidth = Self.calloutWidth - 2 * Self.calloutPadding

        calloutTextLabel.wantsLayer = true
        calloutTextLabel.font = .systemFont(ofSize: 12.5, weight: .medium)
        calloutTextLabel.textColor = NSColor(calibratedWhite: 1, alpha: 0.94)
        calloutTextLabel.preferredMaxLayoutWidth = Self.calloutWidth - 2 * Self.calloutPadding
        calloutTextLabel.maximumNumberOfLines = 0
        calloutTextLabel.lineBreakMode = .byWordWrapping

        calloutSourceLabel.font = .systemFont(ofSize: 9.5)
        calloutSourceLabel.textColor = NSColor(calibratedWhite: 1, alpha: 0.42)
        calloutSourceLabel.preferredMaxLayoutWidth = Self.calloutWidth - 2 * Self.calloutPadding
        calloutSourceLabel.maximumNumberOfLines = 0
        calloutSourceLabel.lineBreakMode = .byWordWrapping

        calloutStack.wantsLayer = true
        calloutStack.orientation = .vertical
        calloutStack.alignment = .leading
        calloutStack.spacing = 3
        calloutStack.edgeInsets = NSEdgeInsets(
            top: Self.calloutPadding,
            left: Self.calloutPadding,
            bottom: Self.calloutPadding,
            right: Self.calloutPadding
        )
        calloutStack.translatesAutoresizingMaskIntoConstraints = false
        calloutContainer.addSubview(calloutStack)
        NSLayoutConstraint.activate([
            calloutGlass.leadingAnchor.constraint(equalTo: calloutContainer.leadingAnchor),
            calloutGlass.trailingAnchor.constraint(equalTo: calloutContainer.trailingAnchor),
            calloutGlass.topAnchor.constraint(equalTo: calloutContainer.topAnchor),
            calloutGlass.bottomAnchor.constraint(equalTo: calloutContainer.bottomAnchor),
            calloutStack.leadingAnchor.constraint(equalTo: calloutContainer.leadingAnchor),
            calloutStack.trailingAnchor.constraint(equalTo: calloutContainer.trailingAnchor),
            calloutStack.topAnchor.constraint(equalTo: calloutContainer.topAnchor),
            calloutStack.bottomAnchor.constraint(equalTo: calloutContainer.bottomAnchor),
            calloutContainer.widthAnchor.constraint(equalToConstant: Self.calloutWidth),
            calloutKindLabel.widthAnchor.constraint(equalToConstant: Self.calloutWidth - 2 * Self.calloutPadding),
            calloutTextLabel.widthAnchor.constraint(equalToConstant: Self.calloutWidth - 2 * Self.calloutPadding),
            calloutSourceLabel.widthAnchor.constraint(equalToConstant: Self.calloutWidth - 2 * Self.calloutPadding)
        ])
        calloutPanel.contentView = calloutContainer

        // The material. Liquid Glass where the OS has it; the HUD vibrancy
        // material below that, which is the same idea a generation older.
        // Either way it is the OS's own glass, not a painted rectangle, and
        // it is tinted towards the notch's black so text stays legible on
        // any wallpaper.
        // Three layers, bottom up: a dark base fill, the OS glass, the text.
        // The base fill is the notch's own black at most of its opacity. It is
        // what a headless render shows, since glass only draws under a live
        // compositor - and it is what a person sees for the first frame
        // before the material resolves, and if it ever fails to. The glass
        // sits over it; text over that. The shape and the feather are one
        // mask on the container, so all three are cut together.
        let containerView = NotchContainerView()
        container = containerView
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.clear.cgColor
        container.layer?.masksToBounds = false
        // The base fill follows the glass's own rounded shape. Captured on the
        // live compositor, 6 September: a square fill under a rounded material
        // showed its dark corners beside the notch, on every frame.
        container.layer?.cornerRadius = Self.bottomRadius
        container.layer?.cornerCurve = .continuous

        let pourView = NSView()
        pourView.wantsLayer = true
        pourView.translatesAutoresizingMaskIntoConstraints = false
        pour.colors = [NSColor(calibratedWhite: 0.0, alpha: 0.40).cgColor,
                       NSColor(calibratedWhite: 0.0, alpha: 0.10).cgColor,
                       NSColor(calibratedWhite: 0.02, alpha: 0.04).cgColor]
        pour.locations = [0, 0.3, 1]
        pour.startPoint = CGPoint(x: 0.5, y: 1)
        pour.endPoint = CGPoint(x: 0.5, y: 0)
        pourView.layer?.addSublayer(pour)
        bridge.fillColor = NSColor.black.cgColor
        pourView.layer?.addSublayer(bridge)

        let glass = Self.makeGlass(cornerRadius: Self.bottomRadius)
        glass.translatesAutoresizingMaskIntoConstraints = false
        glassView = glass
        container.addSubview(glass)
        container.addSubview(pourView)
        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            glass.topAnchor.constraint(equalTo: container.topAnchor),
            glass.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            pourView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            pourView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            pourView.topAnchor.constraint(equalTo: container.topAnchor),
            pourView.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])

        lightView = NSView()
        lightView.wantsLayer = true
        lightView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(lightView)
        NSLayoutConstraint.activate([
            lightView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            lightView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            lightView.topAnchor.constraint(equalTo: container.topAnchor),
            lightView.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
        topLight.colors = [NSColor(calibratedWhite: 1, alpha: 0.0).cgColor, NSColor(calibratedWhite: 1, alpha: 0).cgColor]
        topLight.locations = [0, 0.5]
        topLight.startPoint = CGPoint(x: 0.5, y: 1)
        topLight.endPoint = CGPoint(x: 0.5, y: 0)
        rim.colors = [NSColor(calibratedWhite: 1, alpha: 0.0).cgColor,
                      NSColor(calibratedWhite: 1, alpha: 0.16).cgColor,
                      NSColor(calibratedWhite: 1, alpha: 0.06).cgColor]
        rim.locations = [0, 0.45, 1]
        rim.startPoint = CGPoint(x: 0.5, y: 1)
        rim.endPoint = CGPoint(x: 0.5, y: 0)
        rimStroke.fillColor = nil
        rimStroke.strokeColor = NSColor.black.cgColor
        rimStroke.lineWidth = 1.2
        rim.mask = rimStroke
        lightView.layer?.addSublayer(topLight)
        lightView.layer?.addSublayer(rim)

        tag = NSTextField(wrappingLabelWithString: "")
        tag.font = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
        tag.textColor = NSColor(calibratedWhite: 1, alpha: 0.34)
        tag.lineBreakMode = .byWordWrapping
        tag.maximumNumberOfLines = 0
        tag.preferredMaxLayoutWidth = Self.contentWidth

        stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 5

        let outer = NSStackView(views: [tag, stack])
        outer.orientation = .vertical
        outer.alignment = .leading
        outer.spacing = 9
        // Top inset clears the shoulders - the mask is only the notch's width
        // for the first `shoulderDrop` points, and a tag drawn there loses its
        // first letters (the render probe showed "RANSCRIPT"). Bottom inset
        // leaves the feather something to dissolve that is not the last line.
        outer.edgeInsets = NSEdgeInsets(top: 22, left: Self.horizontalInset, bottom: Self.bottomInset, right: Self.horizontalInset)
        outer.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(outer)
        NSLayoutConstraint.activate([
            outer.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            outer.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            outer.topAnchor.constraint(equalTo: container.topAnchor),
            outer.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            tag.widthAnchor.constraint(lessThanOrEqualTo: outer.widthAnchor)
        ])
        panel.contentView = container
        container.translatesAutoresizingMaskIntoConstraints = false
        container.widthAnchor.constraint(equalToConstant: Self.width).isActive = true
        containerView.keyHandler = { [weak self] event in
            self?.handleKeyDown(event) ?? false
        }
    }

    static func makeGlass(cornerRadius: CGFloat, tint: NSColor? = nil) -> NSView {
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.cornerRadius = cornerRadius
            // Variant 02 of the compositor gallery, chosen by the owner on
            // 6 September: the clear style, no tint for the panel. Under a
            // tint and an 86% base fill the material was invisible - a dark
            // box on every frame. The small capsules beside and under the
            // notch pass a tint of their own: white text on clear glass over
            // a white window is white on white (captured, same day).
            glass.style = .clear
            glass.tintColor = tint
            return glass
        }
        let effect = NSVisualEffectView()
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = cornerRadius
        effect.layer?.masksToBounds = true
        effect.layer?.backgroundColor = NSColor(calibratedRed: 0.04, green: 0.04, blue: 0.05, alpha: 0.55).cgColor
        return effect
    }

    /// The outline: the notch's own width along the top edge, two concave
    /// shoulders swelling to full width over `shoulderDrop`, continuous
    /// (superellipse) corners at the bottom only. Then the feather: the
    /// mask itself is masked by a vertical gradient, so the bottom
    /// `featherFraction` of the panel dissolves rather than ends. Rebuilt
    /// whenever the size or the notch width changes.
    private func applyShape(size: CGSize, notchWidth: CGFloat) {
        // No custom mask any more: a masked NSGlassEffectView loses the
        // material's own edge light and refraction, and what was left read as
        // a grey cut-out (the owner: "Windows 95"). The system draws the
        // glass on its own rounded shape; the join to the notch is a soft
        // black bridge of the notch's width, poured into the glass.
        container.layer?.mask = nil
        let bounds = CGRect(origin: .zero, size: size)
        pour.frame = bounds
        let rounded = CAShapeLayer()
        rounded.frame = bounds
        rounded.path = CGPath(roundedRect: bounds, cornerWidth: Self.bottomRadius, cornerHeight: Self.bottomRadius, transform: nil)
        pour.mask = rounded
        // The bridge: notch-width, hangs `shoulderDrop` down into the glass
        // with round bottom corners, the notch's own black.
        let nw = min(max(notchWidth, 80), size.width - 2 * Self.bottomRadius)
        let bridgeRect = CGRect(x: (size.width - nw) / 2, y: size.height - Self.shoulderDrop, width: nw, height: Self.shoulderDrop + 40)
        bridge.frame = bounds
        bridge.path = CGPath(roundedRect: bridgeRect, cornerWidth: 18, cornerHeight: 18, transform: nil)
        topLight.frame = .zero
        rim.frame = .zero
        rimStroke.frame = .zero
    }

    /// The outline as a path, on its own so the render probe can draw it
    /// with raw layers - `CALayer.render(in:)` does not honour a mask that
    /// itself has a mask, and `cacheDisplay` honours no layer property at
    /// all, so the shape could not be looked at through the view.
    static func outlinePath(size: CGSize, notchWidth: CGFloat) -> CGPath {
        let w = size.width, h = size.height
        let nw = min(max(notchWidth, 80), w - 2 * Self.bottomRadius)
        let inset = (w - nw) / 2
        let drop = min(Self.shoulderDrop, h / 2)
        let r = min(Self.bottomRadius, h / 2)

        // AppKit layer space: y grows upward, so the notch join is at y = h.
        let path = CGMutablePath()
        path.move(to: CGPoint(x: inset, y: h))
        // left shoulder: from the notch edge out to the panel edge, concave
        path.addCurve(to: CGPoint(x: 0, y: h - drop),
                      control1: CGPoint(x: inset, y: h - drop * 0.9),
                      control2: CGPoint(x: inset * 0.35, y: h - drop))
        path.addLine(to: CGPoint(x: 0, y: r))
        // bottom-left, continuous-feeling corner (two-control curve)
        path.addCurve(to: CGPoint(x: r, y: 0),
                      control1: CGPoint(x: 0, y: r * 0.45),
                      control2: CGPoint(x: r * 0.45, y: 0))
        path.addLine(to: CGPoint(x: w - r, y: 0))
        path.addCurve(to: CGPoint(x: w, y: r),
                      control1: CGPoint(x: w - r * 0.45, y: 0),
                      control2: CGPoint(x: w, y: r * 0.45))
        path.addLine(to: CGPoint(x: w, y: h - drop))
        // right shoulder back in to the notch edge
        path.addCurve(to: CGPoint(x: w - inset, y: h),
                      control1: CGPoint(x: w - inset * 0.35, y: h - drop),
                      control2: CGPoint(x: w - inset, y: h - drop * 0.9))
        path.closeSubpath()
        return path
    }

    /// Opaque from the top down to where the feather begins, then to
    /// nothing at the bottom edge. Layer y grows upward, so the start point
    /// is the top.
    static func featherMask(size: CGSize) -> CAGradientLayer {
        let feather = CAGradientLayer()
        feather.frame = CGRect(origin: .zero, size: size)
        feather.colors = [NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor]
        feather.locations = [0, NSNumber(value: Double(1 - Self.featherFraction)), 1]
        feather.startPoint = CGPoint(x: 0.5, y: 1)
        feather.endPoint = CGPoint(x: 0.5, y: 0)
        return feather
    }

    /// Shows `state`. The panel grows out of the notch on first show and
    /// retracts into it on hide; content changes while visible re-lay out
    /// without a jump. Idempotent.
    /// The notch, measured by the overlay when it has been, else read from
    /// the screen the way `layoutUnderNotch` does. The accessory needs the
    /// same fallback the panel has: on the gallery's first run the button
    /// sat at the screen's origin because the overlay had not measured yet.
    func resolvedAperture() -> CGRect? {
        if let measured = apertureProvider?() { return measured }
        guard let screen = Self.notchScreen() else { return nil }
        return Self.notchRect(on: screen)
    }

    /// The screen that has the notch. `NSScreen.main` is wherever the key
    /// window is, which on a Mac with an external display is usually the
    /// display without a notch - and on 6 September that put the button and
    /// the hint on a menu bar with no notch while the panel hung under the
    /// real one. The notch is a property of exactly one screen.
    static func notchScreen() -> NSScreen? {
        NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main
    }

    /// A hint while collapsed: one line, three to six seconds by importance.
    func flashHint(_ text: String, importance: Double) {
        accessory.flashHint(text, importance: importance)
    }

    func present(_ state: NotchPanelState) {
        lastRequested = state
        if case .proposals = presented, case .proposals = state {
            presentEffective(state)
            return
        }
        if case .proposals = presented {
            stateBeforeProposals = state
            return
        }
        // The button lives whenever there is something to fold away or
        // bring back; when the model has nothing (no meeting), it goes too.
        if state == .hidden {
            accessory.hide()
        } else {
            if accessory.apertureProvider == nil {
                accessory.apertureProvider = { [weak self] in self?.resolvedAperture() }
            }
            if accessory.onToggle == nil {
                accessory.onToggle = { [weak self] _ in
                    guard let self else { return }
                    self.present(self.lastRequested)
                }
            }
            accessory.show()
        }
        let effective: NotchPanelState = (state != .hidden && accessory.isCollapsed) ? .hidden : state
        presentEffective(effective)
        // After the panel, so the button is never underneath it.
        if state != .hidden { accessory.show() }
    }

    private func presentEffective(_ state: NotchPanelState) {
        guard state != presented else { return }
        let wasVisible = presented != .hidden
        presented = state
        panelGeneration += 1

        if state == .hidden {
            laneRows = [:]
            lastRibbon = nil
            panel.ignoresMouseEvents = true
            presentedCallout = nil
            hideCallout(animated: wasVisible)
            retract(generation: panelGeneration)
            return
        }

        switch state {
        case .proposals, .card, .nameHint:
            panel.ignoresMouseEvents = false
        default:
            panel.ignoresMouseEvents = true
        }

        rebuildRows(for: state)
        let layout = layoutUnderNotch(animated: wasVisible)
        if let layout {
            updateCallout(
                panelFrame: layout.frame,
                screenFrame: layout.calloutBounds,
                animated: wasVisible
            )
        } else {
            hideCallout(animated: false)
        }
        if !wasVisible, let layout {
            reveal(to: layout.frame)
        }
    }

    /// The notch opens: the window starts as a zero-height line at the
    /// notch's bottom edge and grows downward to its full frame. Alpha is
    /// 1 throughout - the growth is the entrance, and the feathered bottom
    /// means the leading edge is soft the whole way down.
    private func reveal(to target: CGRect) {
        let closed = CGRect(x: target.minX, y: target.maxY, width: target.width, height: 0)
        panel.setFrame(closed, display: false)
        panel.alphaValue = 1
        // Never on the owner's real screen from a test run. Every full
        // suite run on 5 September put this panel, with its fixture text,
        // under the owner's notch - "hello" and "Earlier decision says
        // Monday" from NotchAssistantPanelTests - dozens of times in a day.
        // The window still exists and lays out, so tests measure it; it
        // simply does not order front while XCTest is the host.
        guard !DebugLogger.isRunningUnderXCTest else { return }
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.revealSeconds
            // Fast out of the notch, settling softly: a liquid ease, no overshoot.
            context.timingFunction = CAMediaTimingFunction(controlPoints: Self.revealCurve.x1, Self.revealCurve.y1, Self.revealCurve.x2, Self.revealCurve.y2)
            panel.animator().setFrame(target, display: true)
        }
    }

    /// The notch closes: the window shrinks back up into the notch's bottom
    /// edge, then goes away.
    private func retract(generation: Int) {
        let current = panel.frame
        let closed = CGRect(x: current.minX, y: current.maxY, width: current.width, height: 0)
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = Self.retractSeconds
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.4, 0.0, 0.8, 0.6)
            panel.animator().setFrame(closed, display: true)
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                      Self.shouldFinishRetraction(
                        startedGeneration: generation,
                        currentGeneration: self.panelGeneration,
                        isStillHidden: self.presented == .hidden
                      ) else { return }
                self.panel.orderOut(nil)
            }
        })
    }

    private func rebuildRows(for state: NotchPanelState) {
        rowViews.forEach { $0.removeFromSuperview() }
        rowViews = []
        transcriptViews = [:]
        presentedCallout = nil

        switch state {
        case .hidden:
            return
        case .transcript(let lines):
            tag.stringValue = ""
            rebuildLanes(lines)
            panel.setContentSize(container.fittingSize)
        case .answers(let lines, let callouts):
            let anchored = NotchAnchoredCallout.resolve(transcript: lines, callouts: callouts)
            presentedCallout = anchored
            if let anchored {
                configureCallout(anchored)
            }
            tag.textColor = Self.youColour.withAlphaComponent(0.58)
            tag.stringValue = anchored == nil ? "ANSWERS · LISTENING" : "ANSWERS"
            rebuildLanes(lines, anchoredSegmentID: anchored?.transcriptRow.segmentID)
            panel.setContentSize(container.fittingSize)
        case .proposals(let current, let remaining):
            tag.stringValue = ""
            rebuildProposals(current: current, remaining: remaining)
            panel.setContentSize(container.fittingSize)
        case .ribbon(let ribbon):
            tag.stringValue = ""
            rebuildRibbon(ribbon)
            panel.setContentSize(container.fittingSize)
        case .card(let card):
            tag.stringValue = ""
            rebuildCard(card)
            panel.setContentSize(container.fittingSize)
        case .nameHint(let hint):
            tag.stringValue = ""
            rebuildNameHint(hint)
            panel.setContentSize(container.fittingSize)
        }
    }

    /// F4 (31 October): the hint line of the amber tone with Yes / No after it.
    var onNameHintDecided: ((NotchNameHint, Bool) -> Void)?

    private func rebuildNameHint(_ hint: NotchNameHint) {
        let lines = NotchNameHintWording.lines(for: hint)
        rebuildRibbon(NotchRibbon(tone: .hint, primary: lines.primary, secondary: lines.secondary))
        guard let row = rowViews.last as? NSStackView else { return }
        let yes = nameHintButton(lines.yes, action: #selector(nameHintYes(_:)))
        let no = nameHintButton(lines.no, action: #selector(nameHintNo(_:)))
        let buttons = NSStackView(views: [yes, no])
        buttons.orientation = .horizontal
        buttons.spacing = 6
        buttons.setContentHuggingPriority(.required, for: .horizontal)
        buttons.setContentCompressionResistancePriority(.required, for: .horizontal)
        row.addArrangedSubview(buttons)
    }

    private func nameHintButton(_ title: String, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .inline
        button.controlSize = .small
        button.font = .systemFont(ofSize: 11, weight: .medium)
        button.contentTintColor = NSColor(calibratedWhite: 1, alpha: 0.9)
        return button
    }

    @objc private func nameHintYes(_ sender: Any?) { decideNameHint(true) }
    @objc private func nameHintNo(_ sender: Any?) { decideNameHint(false) }

    private func decideNameHint(_ yes: Bool) {
        guard case .nameHint(let hint) = presented else { return }
        onNameHintDecided?(hint, yes)
    }

    func decideNameHintForTesting(_ yes: Bool) {
        decideNameHint(yes)
    }

    /// F5 (31 October): the summary-ready line, drawn like a ribbon of the
    /// summary tone, and clickable: a click opens the meeting.
    var onCardOpened: ((String) -> Void)?

    private func rebuildCard(_ card: NotchCard) {
        let lines = NotchCardWording.lines(for: card)
        rebuildRibbon(NotchRibbon(tone: .summary, primary: lines.primary, secondary: lines.secondary))
        guard let row = rowViews.last else { return }
        let click = NSClickGestureRecognizer(target: self, action: #selector(cardClicked(_:)))
        row.addGestureRecognizer(click)
    }

    @objc private func cardClicked(_ sender: Any?) {
        openCard()
    }

    private func openCard() {
        guard case .card(let card) = presented else { return }
        onCardOpened?(card.meetingID)
    }

    func openCardForTesting() {
        openCard()
    }

    /// Variant A of the 30 October mockups: a dot, one line, a muted line.
    /// Nothing else under the notch. 31 October, the owner's three polish
    /// picks: the tone label in the dot's colour opens the line (P2), the
    /// facts in it are set heavier and the question it answers is echoed
    /// in the muted line (P1), a guess gets a ring for a dot and a change
    /// fades in over 180 ms (P3).
    private func rebuildRibbon(_ ribbon: NotchRibbon) {
        let colour = ribbon.tone == .hint ? Self.guestColour : Self.youColour
        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3.5
        if ribbon.isGuess {
            dot.layer?.borderWidth = 1.5
            dot.layer?.borderColor = colour.cgColor
            dot.layer?.backgroundColor = NSColor.clear.cgColor
        } else {
            dot.layer?.backgroundColor = colour.cgColor
        }
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.widthAnchor.constraint(equalToConstant: 7).isActive = true
        dot.heightAnchor.constraint(equalToConstant: 7).isActive = true

        let primary = NSTextField(wrappingLabelWithString: "")
        primary.attributedStringValue = Self.ribbonLine(ribbon, colour: colour)
        primary.maximumNumberOfLines = 2
        primary.lineBreakMode = .byTruncatingTail
        primary.preferredMaxLayoutWidth = Self.contentWidth - 20

        let lines = NSStackView(views: [primary])
        lines.orientation = .vertical
        lines.alignment = .leading
        lines.spacing = 3
        if let secondary = NotchRibbonWording.mutedLine(for: ribbon) {
            let muted = NSTextField(labelWithString: secondary)
            muted.font = .systemFont(ofSize: 10)
            muted.textColor = NSColor(calibratedWhite: 1, alpha: 0.42)
            muted.lineBreakMode = .byTruncatingTail
            muted.maximumNumberOfLines = 1
            lines.addArrangedSubview(muted)
            muted.widthAnchor.constraint(lessThanOrEqualToConstant: Self.contentWidth - 20).isActive = true
        }

        let row = NSStackView(views: [dot, lines])
        row.orientation = .horizontal
        row.alignment = .firstBaseline
        row.spacing = 9
        row.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(row)
        row.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true
        rowViews.append(row)

        if let previous = lastRibbon, previous != ribbon {
            row.wantsLayer = true
            row.alphaValue = 0
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Self.ribbonChangeSeconds
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                row.animator().alphaValue = 1
            }
        }
        lastRibbon = ribbon
    }

    /// The line as drawn: the small tone label in the dot's colour, two
    /// spaces, the text with its facts set heavier.
    static func ribbonLine(_ ribbon: NotchRibbon, colour: NSColor) -> NSAttributedString {
        let line = NSMutableAttributedString()
        line.append(NSAttributedString(string: NotchRibbonWording.label(for: ribbon), attributes: [
            .font: smallCapsFont(size: 9.5, weight: .semibold),
            .foregroundColor: colour.withAlphaComponent(0.95),
            .kern: 0.8
        ]))
        line.append(NSAttributedString(string: "  ", attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .medium)]))
        let body = NSMutableAttributedString(string: ribbon.primary, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor(calibratedWhite: 1, alpha: 0.94)
        ])
        for range in NotchRibbonFacts.ranges(in: ribbon.primary) {
            body.addAttribute(.font, value: NSFont.systemFont(ofSize: 13, weight: .bold), range: NSRange(range, in: ribbon.primary))
        }
        line.append(body)
        return line
    }

    static func smallCapsFont(size: CGFloat, weight: NSFont.Weight) -> NSFont {
        let base = NSFont.systemFont(ofSize: size, weight: weight)
        let descriptor = base.fontDescriptor.addingAttributes([
            .featureSettings: [[
                NSFontDescriptor.FeatureKey.typeIdentifier: kLowerCaseType,
                NSFontDescriptor.FeatureKey.selectorIdentifier: kLowerCaseSmallCapsSelector
            ]]
        ])
        return NSFont(descriptor: descriptor, size: size) ?? base
    }

    enum Side: Hashable { case left, right }

    /// Watches, as agreed: you on the left, the guest on the right, each
    /// lane in its own colour, newest line bright, older ones dimmed. Each
    /// lane keeps its own last lines and its own arrival diff, so a new line
    /// from you drifts in from the left and a new line from the guest from
    /// the right - the side already says who is speaking.
    private func rebuildLanes(_ lines: [NotchTranscriptRow], anchoredSegmentID: String? = nil) {
        let validLines = lines.filter(\.containsLetters)
        let you = Array(validLines.filter { $0.speaker == "You" }.suffix(Self.laneRowLimit))
        let guest = Array(validLines.filter { $0.speaker != "You" }.suffix(Self.laneRowLimit))
        let guestName = guest.last?.speaker ?? "Guest"
        let left = laneStack(
            title: "You", colour: Self.youColour, rows: you, side: .left,
            anchoredSegmentID: anchoredSegmentID
        )
        let right = laneStack(
            title: guestName, colour: Self.guestColour, rows: guest, side: .right,
            anchoredSegmentID: anchoredSegmentID
        )
        let lanes = NSStackView(views: [left, right])
        lanes.orientation = .horizontal
        lanes.alignment = .top
        lanes.distribution = .fillEqually
        lanes.spacing = 22
        lanes.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(lanes)
        lanes.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true
        rowViews.append(lanes)
    }

    private func laneStack(
        title: String,
        colour: NSColor,
        rows: [NotchTranscriptRow],
        side: Side,
        anchoredSegmentID: String?
    ) -> NSView {
        let header = NSTextField(wrappingLabelWithString: title)
        header.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        header.textColor = colour.withAlphaComponent(0.9)
        header.lineBreakMode = .byWordWrapping
        header.maximumNumberOfLines = 0
        header.preferredMaxLayoutWidth = Self.laneWidth
        let lane = NSStackView(views: [header])
        lane.orientation = .vertical
        lane.alignment = .leading
        lane.spacing = 6
        lane.translatesAutoresizingMaskIntoConstraints = false
        lane.widthAnchor.constraint(equalToConstant: Self.laneWidth).isActive = true
        header.widthAnchor.constraint(equalTo: lane.widthAnchor).isActive = true

        let changes = RowChange.diff(previous: laneRows[side] ?? [], current: rows)
        laneRows[side] = rows
        for (index, row) in rows.enumerated() {
            let view = Self.makeRow(
                text: row.text,
                width: Self.laneWidth,
                colour: colour,
                isAnchor: Self.shouldUnderline(segmentID: row.segmentID, anchorSegmentID: anchoredSegmentID)
            )
            lane.addArrangedSubview(view)
            // Width constraint tied to stack after addition (decision 108)
            view.widthAnchor.constraint(equalTo: lane.widthAnchor).isActive = true
            if let segmentID = row.segmentID {
                transcriptViews[segmentID] = view
            }
            let isNewest = index == rows.count - 1
            let target: CGFloat = isNewest ? 1 : 0.42
            view.alphaValue = target
            guard let layer = view.layer else { continue }
            switch changes[index] {
            case .unchanged: break
            case .new: Self.arrive(layer, from: side, targetOpacity: Float(target))
            case .changed(let previous):
                Self.arrive(layer, from: .right, targetOpacity: Float(target))
                Self.leave(previousText: previous, like: view, in: lane)
            }
        }
        if rows.isEmpty {
            let quiet = NSTextField(wrappingLabelWithString: "…")
            quiet.font = NSFont.systemFont(ofSize: 15, weight: .medium)
            quiet.textColor = colour.withAlphaComponent(0.35)
            quiet.lineBreakMode = .byWordWrapping
            quiet.maximumNumberOfLines = 0
            quiet.preferredMaxLayoutWidth = Self.laneWidth
            lane.addArrangedSubview(quiet)
            quiet.widthAnchor.constraint(equalTo: lane.widthAnchor).isActive = true
        }
        return lane
    }

    static func shouldUnderline(segmentID: String?, anchorSegmentID: String?) -> Bool {
        guard let anchorSegmentID else { return false }
        return segmentID == anchorSegmentID
    }

    /// The arrival: opacity from nothing, scale from slightly small, blur
    /// from soft to sharp, and a drift in from `side` - all on the
    /// presentation layer, all settling on the values the view already
    /// holds. One group so the four move as one thing.
    private static func arrive(_ layer: CALayer, from side: Side, targetOpacity: Float) {
        let dx: CGFloat = side == .left ? -rowDriftPoints : rowDriftPoints

        let opacity = CABasicAnimation(keyPath: "opacity")
        opacity.fromValue = 0
        opacity.toValue = targetOpacity

        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = rowStartScale
        scale.toValue = 1

        let drift = CABasicAnimation(keyPath: "transform.translation.x")
        drift.fromValue = dx
        drift.toValue = 0

        // Blur is a Core Image filter on the layer, animated on its radius.
        // Present for the duration of the arrival and removed with it, so a
        // settled row carries no filter and costs nothing to composite.
        if let blur = CIFilter(name: "CIGaussianBlur") {
            blur.name = "arrive"
            blur.setValue(rowStartBlur, forKey: kCIInputRadiusKey)
            layer.filters = [blur]
            let sharpen = CABasicAnimation(keyPath: "filters.arrive.inputRadius")
            sharpen.fromValue = rowStartBlur
            sharpen.toValue = 0
            let group = CAAnimationGroup()
            group.animations = [opacity, scale, drift, sharpen]
            group.duration = rowRiseSeconds
            group.timingFunction = CAMediaTimingFunction(controlPoints: Self.arrivalCurve.x1, Self.arrivalCurve.y1, Self.arrivalCurve.x2, Self.arrivalCurve.y2)
            group.isRemovedOnCompletion = true
            layer.add(group, forKey: "arrive")
            DispatchQueue.main.asyncAfter(deadline: .now() + rowRiseSeconds + 0.05) { [weak layer] in
                layer?.filters = nil
            }
        } else {
            let group = CAAnimationGroup()
            group.animations = [opacity, scale, drift]
            group.duration = rowRiseSeconds
            group.timingFunction = CAMediaTimingFunction(controlPoints: Self.arrivalCurve.x1, Self.arrivalCurve.y1, Self.arrivalCurve.x2, Self.arrivalCurve.y2)
            layer.add(group, forKey: "arrive")
        }
    }

    /// The old text of a changed row leaves under the new one: a throwaway
    /// copy that blurs and fades out over `rowLeaveSeconds`, then removes
    /// itself. The new text is already arriving from the right on top.
    private static func leave(previousText: String, like model: NSView, in stack: NSStackView) {
        let ghost = NSTextField(wrappingLabelWithString: previousText)
        ghost.wantsLayer = true
        ghost.font = NSFont.systemFont(ofSize: 13)
        ghost.textColor = NSColor(calibratedWhite: 1, alpha: 0.88)
        ghost.lineBreakMode = .byWordWrapping
        ghost.maximumNumberOfLines = 0
        ghost.preferredMaxLayoutWidth = laneWidth
        ghost.frame = model.frame
        ghost.alphaValue = 0.55
        stack.addSubview(ghost, positioned: .below, relativeTo: model)
        guard let layer = ghost.layer else { ghost.removeFromSuperview(); return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.55
        fade.toValue = 0
        let drift = CABasicAnimation(keyPath: "transform.translation.x")
        drift.fromValue = 0
        drift.toValue = -rowDriftPoints * 0.5
        let group = CAAnimationGroup()
        group.animations = [fade, drift]
        group.duration = rowLeaveSeconds
        group.timingFunction = CAMediaTimingFunction(name: .easeIn)
        group.fillMode = .forwards
        group.isRemovedOnCompletion = false
        layer.add(group, forKey: "leave")
        DispatchQueue.main.asyncAfter(deadline: .now() + rowLeaveSeconds) { [weak ghost] in
            ghost?.removeFromSuperview()
        }
    }

    private static func makeRow(
        text: String,
        width rowWidth: CGFloat,
        colour: NSColor,
        isAnchor: Bool
    ) -> NSView {
        let label = NSTextField(wrappingLabelWithString: "")
        label.wantsLayer = true
        label.font = NSFont.systemFont(ofSize: 15, weight: .medium)
        label.textColor = NSColor(calibratedWhite: 1, alpha: 0.94)
        label.lineBreakMode = .byWordWrapping
        label.maximumNumberOfLines = 0
        label.preferredMaxLayoutWidth = rowWidth
        let attributed = NSMutableAttributedString(
            string: "\u{2022}  ",
            attributes: [.foregroundColor: colour.withAlphaComponent(0.95)]
        )
        let textAttributes: [NSAttributedString.Key: Any] = isAnchor
            ? [
                .underlineStyle: NSUnderlineStyle.single.rawValue,
                .underlineColor: colour.withAlphaComponent(0.9)
            ]
            : [:]
        attributed.append(NSAttributedString(string: text, attributes: textAttributes))
        label.attributedStringValue = attributed
        return label
    }

    private func updateCallout(panelFrame: CGRect, screenFrame: CGRect, animated: Bool) {
        guard let anchored = presentedCallout,
              let segmentID = anchored.transcriptRow.segmentID,
              let anchorView = transcriptViews[segmentID] else {
            hideCallout(animated: animated)
            return
        }

        let changed = renderedCallout != anchored
        renderedCallout = anchored
        let size = calloutContentSize
        calloutPanel.setContentSize(size)
        calloutContainer.layoutSubtreeIfNeeded()
        let anchorFrame = anchorView.convert(anchorView.bounds, to: container)
        let target = Self.calloutFrame(
            panelFrame: panelFrame,
            anchorFrame: anchorFrame,
            calloutSize: size,
            screenFrame: screenFrame
        )

        let wasVisible = calloutPanel.isVisible
        if !wasVisible {
            calloutPanel.alphaValue = 0
            calloutPanel.setFrame(target.offsetBy(dx: Self.rowDriftPoints, dy: 0), display: false)
            if !DebugLogger.isRunningUnderXCTest { calloutPanel.orderFrontRegardless() }
        }
        if changed, let layer = calloutTextLabel.layer {
            Self.arrive(layer, from: .right, targetOpacity: 1)
        }

        if animated || !wasVisible {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Self.rowRiseSeconds
                context.timingFunction = CAMediaTimingFunction(controlPoints: Self.arrivalCurve.x1, Self.arrivalCurve.y1, Self.arrivalCurve.x2, Self.arrivalCurve.y2)
                calloutPanel.animator().alphaValue = 1
                calloutPanel.animator().setFrame(target, display: true)
            }
        } else {
            calloutPanel.alphaValue = 1
            calloutPanel.setFrame(target, display: true)
        }
    }

    private func configureCallout(_ anchored: NotchAnchoredCallout) {
        let accent = anchored.transcriptRow.speaker == "You" ? Self.youColour : Self.guestColour
        let guess = anchored.callout.isGuess ? " · GUESS" : ""
        calloutKindLabel.stringValue = AssistantPanelView.kindTitle(anchored.callout.kind).uppercased() + guess
        calloutKindLabel.textColor = accent.withAlphaComponent(0.92)
        calloutTextLabel.stringValue = anchored.callout.text
        calloutSourceLabel.stringValue = anchored.callout.source
    }

    private func hideCallout(animated: Bool) {
        renderedCallout = nil
        let generation = panelGeneration
        guard calloutPanel.isVisible else {
            calloutPanel.alphaValue = 0
            return
        }
        guard animated else {
            calloutPanel.orderOut(nil)
            calloutPanel.alphaValue = 0
            return
        }

        let exit = calloutPanel.frame.offsetBy(dx: Self.rowDriftPoints * 0.6, dy: 0)
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = Self.rowLeaveSeconds
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            calloutPanel.animator().alphaValue = 0
            calloutPanel.animator().setFrame(exit, display: true)
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                      self.panelGeneration == generation,
                      self.presentedCallout == nil else { return }
                self.calloutPanel.orderOut(nil)
            }
        })
    }

    private var calloutContentSize: CGSize {
        CGSize(width: Self.calloutWidth, height: max(Self.calloutMinHeight, calloutStack.fittingSize.height))
    }

    static func calloutFrame(
        panelFrame: CGRect,
        anchorFrame: CGRect,
        calloutSize: CGSize,
        screenFrame: CGRect
    ) -> CGRect {
        let idealX = panelFrame.maxX + calloutGap
        let x = min(idealX, screenFrame.maxX - calloutScreenInset - calloutSize.width)
        let idealY = panelFrame.minY + anchorFrame.midY - calloutSize.height / 2
        let y = min(
            max(idealY, screenFrame.minY + calloutScreenInset),
            screenFrame.maxY - calloutScreenInset - calloutSize.height
        )
        return CGRect(origin: CGPoint(x: x, y: y), size: calloutSize)
    }

    static func shouldFinishRetraction(
        startedGeneration: Int,
        currentGeneration: Int,
        isStillHidden: Bool
    ) -> Bool {
        startedGeneration == currentGeneration && isStillHidden
    }

    static func screenIndex(containing aperture: CGRect, screenFrames: [CGRect]) -> Int? {
        let centre = CGPoint(x: aperture.midX, y: aperture.midY)
        return screenFrames.firstIndex { $0.contains(centre) }
    }

    /// Positions the panel flush against the notch's bottom edge - no gap,
    /// it is the notch continuing - and applies the shape for the new size.
    /// Returns the frame it laid out to, so `reveal` can animate towards it.
    @discardableResult
    private func layoutUnderNotch(animated: Bool) -> (frame: CGRect, calloutBounds: CGRect)? {
        guard let mainScreen = NSScreen.main else {
            DebugLogger.shared.log("panel not shown: no notch geometry", source: "NotchPanel")
            return nil
        }
        let aperture: CGRect
        let screen: NSScreen
        if let measured = apertureProvider?() {
            aperture = measured
            let screens = NSScreen.screens
            if let index = Self.screenIndex(containing: measured, screenFrames: screens.map(\.frame)) {
                screen = screens[index]
            } else {
                screen = mainScreen
            }
        } else {
            screen = Self.notchScreen() ?? mainScreen
            guard let measured = Self.notchRect(on: screen) else {
                DebugLogger.shared.log("panel not shown: no notch geometry", source: "NotchPanel")
                return nil
            }
            aperture = measured
        }
        let size = CGSize(width: Self.width, height: container.fittingSize.height)
        let x = aperture.midX - Self.width / 2
        // AppKit's y grows upward: the panel's top is the aperture's bottom.
        // Tucked `shoulderDrop` up behind the notch, so the glass's top
        // corners are never seen and the panel comes out of the notch.
        let top = aperture.minY + Self.shoulderDrop
        let y = max(screen.frame.minY, top - size.height)
        let frame = CGRect(x: x, y: y, width: size.width, height: size.height)
        applyShape(size: size, notchWidth: aperture.width)
        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Self.rowRiseSeconds
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                panel.animator().setFrame(frame, display: true)
            }
        } else {
            panel.setFrame(frame, display: false)
        }
        return (frame, screen.visibleFrame)
    }

    /// The notch straight from the screen, for when the overlay has not
    /// measured one yet (no dictation or meeting has run since launch - the
    /// preview hit exactly that and drew nothing). The strips beside the
    /// notch give its exact width; a screen with a top safe area but empty
    /// strips (a full-screen app) gets the common width; a screen with no
    /// notch gets nothing, and the panel stays away.
    static func notchRect(on screen: NSScreen) -> CGRect? {
        let top = screen.safeAreaInsets.top
        guard top > 0 else { return nil }
        let frame = screen.frame
        if let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
            return CGRect(x: left.maxX, y: frame.maxY - top, width: right.minX - left.maxX, height: top)
        }
        let width: CGFloat = 185
        return CGRect(x: frame.midX - width / 2, y: frame.maxY - top, width: width, height: top)
    }

    /// For tests: is the window on screen at all.
    var isOnScreen: Bool { panel.isVisible }
    var debugContainer: NSView { container }
    var debugCalloutContainer: NSView { calloutContainer }

    /// Local-to-panel placement for the render probe. The live path uses
    /// `calloutFrame` with screen coordinates; this keeps the same right gap
    /// and anchor midpoint without depending on whichever display runs tests.
    func debugCalloutPlacement() -> CGRect? {
        guard let anchored = presentedCallout,
              let segmentID = anchored.transcriptRow.segmentID,
              let anchorView = transcriptViews[segmentID] else { return nil }
        panel.layoutIfNeeded()
        container.layoutSubtreeIfNeeded()
        let size = calloutContentSize
        let anchorFrame = anchorView.convert(anchorView.bounds, to: container)
        return CGRect(
            x: Self.width + Self.calloutGap,
            y: anchorFrame.midY - size.height / 2,
            width: size.width,
            height: size.height
        )
    }

    func debugRenderCallout(into ctx: CGContext) {
        guard presentedCallout != nil else { return }
        let size = calloutContentSize
        calloutPanel.setContentSize(size)
        calloutPanel.layoutIfNeeded()
        calloutContainer.layoutSubtreeIfNeeded()
        calloutContainer.displayIfNeeded()
        calloutStack.layoutSubtreeIfNeeded()
        calloutKindLabel.displayIfNeeded()
        calloutTextLabel.displayIfNeeded()
        calloutSourceLabel.displayIfNeeded()
        calloutStack.displayIfNeeded()
        let root = CALayer()
        root.frame = CGRect(origin: .zero, size: size)
        let background = CAShapeLayer()
        background.frame = root.bounds
        background.path = CGPath(
            roundedRect: CGRect(origin: .zero, size: size),
            cornerWidth: Self.calloutRadius,
            cornerHeight: Self.calloutRadius,
            transform: nil
        )
        background.fillColor = NSColor(calibratedRed: 0.04, green: 0.04, blue: 0.05, alpha: 0.62).cgColor
        root.addSublayer(background)

        func textLayer(
            _ text: String,
            frame: CGRect,
            font: NSFont,
            colour: NSColor,
            wrapped: Bool = false
        ) -> CATextLayer {
            let layer = CATextLayer()
            layer.contentsScale = 2
            layer.frame = frame
            layer.isWrapped = wrapped
            layer.truncationMode = .end
            layer.string = NSAttributedString(
                string: text,
                attributes: [.font: font, .foregroundColor: colour]
            )
            return layer
        }

        let textWidth = size.width - 2 * Self.calloutPadding
        let sourceHeight = min(max(12, calloutSourceLabel.fittingSize.height), 34)
        let bodyY = Self.calloutPadding + sourceHeight + 5
        root.addSublayer(textLayer(
            calloutKindLabel.stringValue,
            frame: CGRect(x: Self.calloutPadding, y: size.height - 24, width: textWidth, height: 12),
            font: calloutKindLabel.font ?? .systemFont(ofSize: 10),
            colour: calloutKindLabel.textColor ?? Self.youColour
        ))
        root.addSublayer(textLayer(
            calloutTextLabel.stringValue,
            frame: CGRect(
                x: Self.calloutPadding,
                y: bodyY,
                width: textWidth,
                height: max(18, size.height - bodyY - 29)
            ),
            font: calloutTextLabel.font ?? .systemFont(ofSize: 13),
            colour: calloutTextLabel.textColor ?? .white,
            wrapped: true
        ))
        root.addSublayer(textLayer(
            calloutSourceLabel.stringValue,
            frame: CGRect(x: Self.calloutPadding, y: Self.calloutPadding, width: textWidth, height: sourceHeight),
            font: calloutSourceLabel.font ?? .systemFont(ofSize: 10),
            colour: calloutSourceLabel.textColor ?? .secondaryLabelColor,
            wrapped: true
        ))
        root.render(in: ctx)
    }

    /// For the render probe: draws the panel's content layer tree into `ctx`
    /// at the origin, without the panel ever being ordered on screen, and
    /// returns the size it drew. The panel *is* an `NSWindow`, so its layer
    /// tree exists and carries contents once it has laid out and displayed -
    /// which is exactly what a view re-parented out of it lacked, and why the
    /// probe's earlier renders showed text floating on nothing. The glass
    /// material still does not draw here: it needs a live compositor.
    @discardableResult
    /// One frame of the arrival, at `progress` through `rowRiseSeconds`.
    ///
    /// A still cannot show motion and a re-drawn imitation would only prove
    /// that the imitation was drawn. This walks the real row layers to the
    /// values `arrive(_:from:targetOpacity:)` would have them at, through the
    /// same cubic-bezier the group carries, so a frame sequence rendered from
    /// here is the animation the app runs and not a picture of one.
    func debugRenderArrivalFrame(
        into ctx: CGContext,
        notchWidth: CGFloat,
        progress: CGFloat,
        from side: Side
    ) -> CGSize {
        let eased = Self.debugEase(progress)
        let dx: CGFloat = (side == .left ? -Self.rowDriftPoints : Self.rowDriftPoints) * (1 - eased)
        let scale = Self.rowStartScale + (1 - Self.rowStartScale) * eased
        let radius = Self.rowStartBlur * (1 - eased)
        for view in rowViews {
            guard let layer = view.layer else { continue }
            layer.opacity = Float(eased)
            layer.transform = CATransform3DConcat(
                CATransform3DMakeScale(scale, scale, 1),
                CATransform3DMakeTranslation(dx, 0, 0)
            )
            if radius > 0.01, let blur = CIFilter(name: "CIGaussianBlur") {
                blur.name = "arrive"
                blur.setValue(radius, forKey: kCIInputRadiusKey)
                layer.filters = [blur]
            } else {
                layer.filters = nil
            }
        }
        return debugRenderContent(into: ctx, notchWidth: notchWidth)
    }

    /// The group's own curve, `CAMediaTimingFunction(controlPoints: 0.2, 0.8,
    /// 0.2, 1.0)`, solved by bisection - close enough that a frame lands where
    /// Core Animation would put it, and honest about being a solver rather
    /// than a second set of numbers.
    static func debugEase(_ t: CGFloat, curve: (x1: Float, y1: Float, x2: Float, y2: Float) = arrivalCurve) -> CGFloat {
        let (x1, y1, x2, y2) = (CGFloat(curve.x1), CGFloat(curve.y1), CGFloat(curve.x2), CGFloat(curve.y2))
        func bezier(_ u: CGFloat, _ a: CGFloat, _ b: CGFloat) -> CGFloat {
            let v = 1 - u
            return 3 * v * v * u * a + 3 * v * u * u * b + u * u * u
        }
        var low: CGFloat = 0, high: CGFloat = 1, u: CGFloat = t
        for _ in 0..<24 {
            let x = bezier(u, x1, x2)
            if abs(x - t) < 0.0005 { break }
            if x < t { low = u } else { high = u }
            u = (low + high) / 2
        }
        return bezier(u, y1, y2)
    }

    /// One frame of the panel growing out of the notch, at `progress`
    /// through `revealSeconds`: the window is a zero-height line at the
    /// notch's edge and opens downward.
    func debugRenderRevealFrame(into ctx: CGContext, notchWidth: CGFloat, progress: CGFloat) -> CGSize {
        let full = CGSize(width: Self.width, height: container.fittingSize.height)
        let eased = Self.debugEase(progress, curve: Self.revealCurve)
        let size = CGSize(width: full.width, height: max(1, full.height * eased))
        panel.setFrame(CGRect(origin: .zero, size: size), display: false)
        applyShape(size: size, notchWidth: notchWidth)
        panel.layoutIfNeeded()
        container.layoutSubtreeIfNeeded()
        container.displayIfNeeded()
        panel.displayIfNeeded()
        container.layer?.render(in: ctx)
        return size
    }

    /// Sets the real material's knobs. macOS 26 exposes exactly two on
    /// `NSGlassEffectView` - `style` (`.regular` / `.clear`) and `tintColor` -
    /// and this is how the gallery walks them on screen. No-op below 26.
    func debugSetGlass(clear: Bool, tint: NSColor?) {
        if #available(macOS 26.0, *), let glass = glassView as? NSGlassEffectView {
            glass.style = clear ? .clear : .regular
            glass.tintColor = tint
        }
    }

    /// Shows or hides the feather mask and the light layers this app draws
    /// on top of the system material, so the gallery can show the material
    /// alone against the material dressed.
    func debugSetDressing(_ on: Bool) {
        lightView.isHidden = !on
        pour.isHidden = !on
    }

    /// The dark base fill under the material, on or off. Measured in the
    /// first gallery run: with it on, ten variants of style and tint came out
    /// nearly identical - an 86% black under a translucent material is what
    /// the eye sees, not the material. Off, the glass is the whole surface.
    func debugSetBaseFill(_ on: Bool) {
        container.layer?.backgroundColor = on
            ? NSColor(calibratedRed: 0.02, green: 0.02, blue: 0.03, alpha: 0.86).cgColor
            : NSColor.clear.cgColor
    }

    /// The panel's appearance, for the gallery: the material is a different
    /// thing in light and in dark, and the app only ever showed dark.
    func debugSetAppearance(light: Bool) {
        panel.appearance = NSAppearance(named: light ? .aqua : .darkAqua)
    }

    /// The panel window's frame in screen coordinates, for the capture.
    var debugScreenFrame: CGRect { panel.frame }

    /// Hides the OS material for an offscreen render.
    ///
    /// `NSGlassEffectView` and `NSVisualEffectView` only draw under a live
    /// compositor. Rendered into a bitmap they do not merely come out blank -
    /// they paint an opaque light rectangle across the whole context, which
    /// buried the stage behind the panel and made a dark panel look like a
    /// white card. Hiding the material leaves the layer underneath it, which
    /// is the panel's own dark base fill - the colour the first frame of a
    /// real reveal shows before the material resolves. Motion and text are
    /// therefore honest here; the material itself is only ever true on screen.
    func debugHideMaterial() {
        for view in container.subviews where view is NSVisualEffectView { view.isHidden = true }
        if #available(macOS 26.0, *) {
            for view in container.subviews where view is NSGlassEffectView { view.isHidden = true }
        }
    }

    func debugRenderContent(into ctx: CGContext, notchWidth: CGFloat) -> CGSize {
        let size = CGSize(width: Self.width, height: container.fittingSize.height)
        panel.setFrame(CGRect(origin: .zero, size: size), display: false)
        applyShape(size: size, notchWidth: notchWidth)
        panel.layoutIfNeeded()
        container.layoutSubtreeIfNeeded()
        container.displayIfNeeded()
        panel.displayIfNeeded()
        container.layer?.render(in: ctx)
        return size
    }

    // MARK: - Proposals

    private func rebuildProposals(current: GlossaryProposals.Proposal, remaining: Int) {
        tag.stringValue = ""
        let containerStack = NSStackView()
        containerStack.orientation = .vertical
        containerStack.alignment = .leading
        containerStack.spacing = DesignTokens.Spacing.m
        containerStack.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(containerStack)
        containerStack.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true
        rowViews.append(containerStack)

        let text = Self.proposalRowText(for: current)
        let row = NSTextField(wrappingLabelWithString: text)
        row.wantsLayer = true
        row.font = DesignTokens.Font.body
        row.textColor = NSColor(calibratedWhite: 1, alpha: DesignTokens.Color.Overlay.textPrimaryAlpha)
        row.lineBreakMode = .byWordWrapping
        row.maximumNumberOfLines = 0
        row.preferredMaxLayoutWidth = Self.contentWidth
        containerStack.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: containerStack.widthAnchor).isActive = true

        let actionRow = NSStackView()
        actionRow.orientation = .horizontal
        actionRow.alignment = .centerY
        actionRow.spacing = DesignTokens.Spacing.s

        let yesButton = makeProposalButton(
            title: "Yes",
            keyEquivalent: "\r",
            colour: Self.youColour,
            action: #selector(acceptProposalAction)
        )
        let noButton = makeProposalButton(
            title: "No",
            keyEquivalent: "\u{1b}",
            colour: DesignTokens.Color.textSecondary,
            action: #selector(rejectProposalAction)
        )
        let caption = NSTextField(wrappingLabelWithString: remaining > 0 ? "\(remaining) more" : "")
        caption.font = DesignTokens.Font.caption
        caption.textColor = DesignTokens.Color.textSecondary
        caption.lineBreakMode = .byWordWrapping
        caption.maximumNumberOfLines = 0
        caption.preferredMaxLayoutWidth = Self.contentWidth
        caption.isHidden = remaining <= 0

        actionRow.addArrangedSubview(yesButton)
        actionRow.addArrangedSubview(noButton)
        actionRow.addArrangedSubview(caption)
        containerStack.addArrangedSubview(actionRow)

        if let layer = row.layer {
            Self.arrive(layer, from: .right, targetOpacity: Float(DesignTokens.Color.Overlay.textPrimaryAlpha))
        }
    }

    private func makeProposalButton(
        title: String,
        keyEquivalent: String,
        colour: NSColor,
        action: Selector
    ) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.keyEquivalent = keyEquivalent
        button.bezelStyle = .rounded
        button.contentTintColor = colour
        let attr = NSMutableAttributedString(
            string: title,
            attributes: [
                .font: DesignTokens.Font.body,
                .foregroundColor: colour
            ]
        )
        button.attributedTitle = attr
        return button
    }

    @objc private func acceptProposalAction() {
        acceptCurrentProposal()
    }

    @objc private func rejectProposalAction() {
        rejectCurrentProposal()
    }

    /// Shows proposals one by one in the notch panel.
    func showProposals(_ pending: [GlossaryProposals.Proposal]) {
        guard !pending.isEmpty else { return }
        if case .proposals = presented {
            // Already showing proposals
        } else {
            stateBeforeProposals = presented
        }
        proposalQueue = pending
        let current = proposalQueue.removeFirst()
        presentEffective(.proposals(current: current, remaining: proposalQueue.count))
    }

    private func advanceProposal(accepted: Bool?) {
        guard case .proposals(let current, _) = presented else { return }
        if let accepted {
            if accepted {
                guard shouldAcceptProposal?(current) != false else { return }
                onProposalAccepted?(current)
            } else {
                onProposalRejected?(current)
            }
        }
        if proposalQueue.isEmpty {
            let returnState = stateBeforeProposals
            proposalQueue = []
            presentEffective(returnState)
        } else {
            let next = proposalQueue.removeFirst()
            presentEffective(.proposals(current: next, remaining: proposalQueue.count))
        }
    }

    func acceptCurrentProposal() {
        advanceProposal(accepted: true)
    }

    func rejectCurrentProposal() {
        advanceProposal(accepted: false)
    }

    func skipCurrentProposal() {
        advanceProposal(accepted: nil)
    }

    func accept() { acceptCurrentProposal() }
    func reject() { rejectCurrentProposal() }
    func skip() { skipCurrentProposal() }
    func acceptProposal() { acceptCurrentProposal() }
    func rejectProposal() { rejectCurrentProposal() }
    func skipProposal() { skipCurrentProposal() }

    @discardableResult
    func handleKeyDown(_ event: NSEvent) -> Bool {
        guard case .proposals = presented else { return false }
        if event.keyCode == 36 || event.charactersIgnoringModifiers == "\r" || event.characters == "\r" {
            acceptCurrentProposal()
            return true
        }
        if event.keyCode == 53 || event.charactersIgnoringModifiers == "\u{1b}" || event.characters == "\u{1b}" {
            rejectCurrentProposal()
            return true
        }
        if event.keyCode == 124 || event.specialKey == .rightArrow {
            skipCurrentProposal()
            return true
        }
        return false
    }

    @discardableResult
    func handleKey(characters: String) -> Bool {
        guard case .proposals = presented else { return false }
        if characters == "\r" || characters == "\n" {
            acceptCurrentProposal()
            return true
        }
        if characters == "\u{1b}" {
            rejectCurrentProposal()
            return true
        }
        if characters == String(utf16CodeUnits: [unichar(NSRightArrowFunctionKey)], count: 1) {
            skipCurrentProposal()
            return true
        }
        return false
    }

    var currentProposal: GlossaryProposals.Proposal? {
        guard case .proposals(let current, _) = presented else { return nil }
        return current
    }

    var remainingProposalsCount: Int? {
        guard case .proposals(_, let remaining) = presented else { return nil }
        return remaining
    }

    var proposalRowText: String? {
        guard case .proposals(let current, _) = presented else { return nil }
        return Self.proposalRowText(for: current)
    }

    var proposalCaptionText: String? {
        guard case .proposals(_, let remaining) = presented else { return nil }
        return remaining > 0 ? "\(remaining) more" : ""
    }

    static func proposalRowText(for proposal: GlossaryProposals.Proposal) -> String {
        "\(proposal.source) -> \(proposal.replacement)?"
    }
}
