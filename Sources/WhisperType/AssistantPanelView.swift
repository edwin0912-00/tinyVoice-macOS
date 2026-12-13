import AppKit

/// C3.6: the first of two surfaces that make the assistant reachable from
/// the running app - see `AppDelegate.swift`'s own wiring for the second
/// (the mode menu). This file draws what C3 already computed
/// (`AssistantObservations.swift`) and, when one exists, what C3's answer
/// half computed (`AssistantAnswer.swift`) - it invents nothing itself, the
/// same posture every file downstream of C3 already takes.
///
/// ## Model, then view - same split as this window's other pieces
///
/// `AssistantPanelRow` / `AssistantPanelContent` / `AssistantPanelBuilder`
/// below are plain, `Equatable` types that never call an AppKit API. The
/// AppKit view stays a thin adapter and exposes internal render hooks for
/// deterministic hierarchy tests and root-owned preview probes.
///
/// ## Guess is marked, and only the answer half is ever a guess
///
/// `AssistantPanelRow.isGuess` is `true` for exactly one thing: an
/// `AssistantAnswer.Statement` whose `grounding` is `.guess`. Every
/// observation row (`topic`, `unansweredQuestion`, `contradiction`) is
/// never a guess in this sense - each one is already a mechanical read of
/// real speech or a real earlier claim, sourced by construction
/// (`AssistantObservations.swift`, decision 6, "empty in, empty out":
/// there is no code path that builds one of these without the segment or
/// claim it came from). Marking them as guesses too would blur the one
/// distinction this file exists to keep sharp - see this task's own
/// brief, "that distinction is the entire point of C3's answer half and
/// it must survive into what a person sees".
///
/// ## `off` is named, not left empty
///
/// `AssistantPanelBuilder.build` checks `modeState.permits(.showObservations)`
/// itself, defensively, the same way `AssistantSession.addPartial` already
/// has to rather than trusting a caller to have checked first - a caller
/// that hands this function a populated `AssistantObservations` (or an
/// `AssistantAnswer`) while the level is `off` still gets `.off` back,
/// never the rows: the level is the reason nothing shows, so it is the
/// thing named, not an empty list that looks like a bug. Since
/// `AssistantModeState.permits(.answerWhenAsked)` can only ever be `true`
/// when `.permits(.showObservations)` already is (`answering`'s rank sits
/// above `watching`'s in `AssistantLevel`'s own ladder), this one check
/// already covers the answer half too - a second, separate check for
/// `.answerWhenAsked` here would only ever repeat what this one already
/// guarantees.
///
/// ## Empty is honest, not a spinner and not a blank box
///
/// With the level permitting but nothing yet to show, `build` returns
/// `.empty` - a distinct case a caller renders as a sentence saying what
/// will eventually fill the space (`AssistantPanelBuilder.emptyMessage`),
/// the same "says what would fill it" promise `LiveMeetingWindowController
/// .emptyLabel` already keeps for the transcript itself.
///
/// ## Never polls
///
/// Everything below is a pure function of the arguments handed to it -
/// `AssistantPanelBuilder.build` reads no stored state of its own, calls
/// nothing asynchronous, and starts no timer. `AssistantPanelView.update(
/// modeState:observations:answer:)` is the *only* thing that ever changes
/// what it shows, and it only ever runs when a caller calls it - from
/// `LiveMeetingWindowController`, that is exactly (and only)
/// `AssistantSession.setOnObservationsChange`'s own callback firing, plus
/// one call at meeting start for an honest initial state (see that file's
/// own wiring in `meetingStarted()`). `AssistantPanelTests
/// .testFileContainsNoPollingMechanism` scans this file's own source for a
/// timer or run-loop symbol and finds none; `AssistantPanelTests
/// .testBuilderIsPureGivenTheSameArgumentsTwice` proves `build` itself
/// returns the identical value for the identical input, called twice,
/// independently. Together they are the honest limit of what a unit test
/// can prove about "never polls": neither test (nor any other in this
/// file) can prove no timer is ever *added* to this file in the future,
/// only that none exists in it today - the same limit
/// `AssistantSessionTests.testFileNamesNoSendCapableSymbol`'s own doc
/// comment already states for its own scan.
///
/// ## The ask surface, filled in (C3.7)
///
/// `AssistantSession.ask(_:)` existed, was tested, and nothing called
/// it - this revision is what calls it. `questionField` at the bottom of
/// the view submits on Return (`submitQuestion`, wired the plain AppKit
/// way: `target`/`action`, no delegate needed); `AssistantAskController`
/// (below) is the model half that dispatches the call, tracks whether an
/// answer is in flight, and makes sure a stale one can never land under a
/// newer question. `AssistantPanelBuilder.build`'s own `answer` parameter
/// - already able to render a result the moment something passed one in,
/// per this file's history - is exactly what `applyAskState` now feeds
/// from `AssistantAskState.answer` on every state change, so the answer
/// half of `build` needed no change at all to pick this up.
///
/// A refusal is never swallowed: `AssistantAskState.refused` reaches
/// `AssistantPanelBuilder.askStatusMessage`, which turns it into a
/// sentence through `AssistantModeMenuText.askRefusalMessage` rather than
/// showing a raw case name - per this task's own brief, "reuse the
/// existing register rather than invent a second one". The field itself
/// follows the mode: disabled, with `AssistantPanelBuilder
/// .askDisabledMessage` naming the level, whenever `modeState` does not
/// permit `.answerWhenAsked` - and `AssistantAskController
/// .ask(_:modeState:)` re-checks that same permission itself before
/// dispatching anything, the identical defensive doubling
/// `AssistantPanelBuilder.build` already applies to `.showObservations`
/// rather than trusting a caller (here, the field's own disabled state) to
/// have already enforced it.
///
/// ## The draft, shown below the short answer (gap closed)
///
/// `AssistantAnswer.draft` (the longer, `writeDraft`-gated text) used to be
/// left unrendered here - not unsupportable, simply not asked for by
/// anything wired up in this file, the same scope boundary this section
/// used to draw. This revision is what renders it.
///
/// `AssistantPanelRowKind.draftStatement` is the whole change: `build`
/// appends one more row per `answer.draft` statement, after every
/// `shortAnswer` row, using the same `answerSource(_:)` and the same
/// `grounding == .guess` check the `shortAnswer` loop already uses just
/// above it - no second citation-to-text function, no parallel path. A
/// draft statement's mark is therefore earned exactly the way a short
/// answer statement's is; nothing about being in the draft loosens it,
/// and nothing about being longer text makes an unmarked guess more
/// tolerable there - if anything it is where an unmarked guess would do
/// the most damage. Because the rows are one flat, ordered array, "below
/// the short answer" is just append order, and "a caller can tell the
/// two apart" is `row.kind` - `.answerStatement` vs `.draftStatement` -
/// never something read out of `text`.
///
/// `AssistantPanelView.render()` opens a small "Draft" heading (with a
/// hairline `NSBox` separator above it) the first time it meets a
/// `.draftStatement` row, and draws every such row one step more muted
/// than an ordinary answer row - smaller text, `DesignTokens.Color
/// .textSecondary` instead of `.textPrimary`, `.textTertiary` instead of
/// `.textSecondary` on its kind label. None of that is measured;
/// it is a choice in service of this task's own decision 1: the draft
/// must read as secondary, not as more answer.
///
/// `answer.draft == nil` (not permitted, or permitted but empty per
/// `AssistantAnswer.swift`'s own doc comment) means the loop that builds
/// draft rows simply never runs - no placeholder row, no disabled
/// section, nothing for `render()` to skip. Absence at the model layer is
/// absence at the view layer, the same "empty is honest" posture this
/// file already takes for `.empty` above.
///
/// This is a rendering change only. `AssistantAskController`,
/// `AssistantAnswer.swift` and `AssistantSession.ask(_:)` are untouched -
/// the draft already arrived inside every `AssistantAnswer` this file was
/// handed, it was simply never read. Nothing here puts the draft's text
/// anywhere but the panel: this file still names none of the symbols
/// `AssistantPanelTests.testFileNamesNoSendCapableSymbol` scans for, and
/// no copy affordance was added - a copy button is a send path wearing a
/// clipboard icon, not a rendering concern.
///
/// No em dash appears anywhere in this file - only the plain hyphen, the
/// project's own non-negotiable.

// MARK: - Model

/// Which of C3's three observation kinds, or which half of the answer
/// (short vs. draft), a row came from - never inferred by a caller from
/// the text, always carried alongside it. `.answerStatement` and
/// `.draftStatement` are the one thing that tells those two rows apart
/// structurally - see this file's own doc comment, "The draft, shown
/// below the short answer".
enum AssistantPanelRowKind: Equatable {
    case topic
    case unansweredQuestion
    case contradiction
    case answerStatement
    case draftStatement
    case brainCallout
}

/// One line the panel shows - kind, text, source, and whether it is a
/// guess. Pure and `Equatable` so `AssistantPanelTests` can assert on the
/// list directly, with no `NSView` ever built - see this file's own doc
/// comment, "Model, then view".
struct AssistantPanelRow: Equatable {
    typealias Kind = AssistantPanelRowKind

    let kind: AssistantPanelRowKind
    let text: String
    /// Where this row came from, already turned into a sentence - a
    /// speaker and a timestamp for a segment, the earlier claim a
    /// contradiction disagrees with, or (for an answer or draft statement)
    /// what the citation resolved to. Never blank: every branch in
    /// `AssistantPanelBuilder.build` that constructs a row supplies one.
    let source: String
    /// See this file's own doc comment, "Guess is marked, and only the
    /// answer half is ever a guess".
    let isGuess: Bool
    /// D-20 tier 1: which live partial this row is anchored to - carried
    /// straight through from `AssistantObservations.TopicObservation
    /// /QuestionObservation/ContradictionObservation.anchorSegmentID` by
    /// `AssistantPanelBuilder.build` below. `nil` for `.answerStatement`
    /// and `.draftStatement` (an answer is not anchored to one live
    /// segment) and defaulted here so every call site that predates D-20 -
    /// inside this file and in `NotchAssistantPanelTests` /
    /// `NotchAssistantPanelRenderProbeTests` - still compiles unchanged.
    let anchorSegmentID: String?
    /// F1 (31 October): the question on the call an answer row answers,
    /// so the ribbon can echo it under the answer. Only `.answerStatement`
    /// and `.draftStatement` rows carry one.
    let question: String?
    /// F6 (31 October): a question asked in another language, glossed in
    /// the owner's. Only `.unansweredQuestion` rows carry one.
    let gloss: String?

    init(kind: AssistantPanelRowKind, text: String, source: String, isGuess: Bool, anchorSegmentID: String? = nil,
         question: String? = nil, gloss: String? = nil) {
        self.kind = kind
        self.text = text
        self.source = source
        self.isGuess = isGuess
        self.anchorSegmentID = anchorSegmentID
        self.question = question
        self.gloss = gloss
    }
}

/// What the panel has to show right now - `AssistantPanelView.render()`
/// switches on this and never has to re-derive any of the three cases
/// itself. See this file's own doc comment, "`off` is named" and "Empty
/// is honest".
enum AssistantPanelContent: Equatable {
    case off
    case empty
    case rows([AssistantPanelRow])
}

/// Builds one `AssistantPanelContent` from what `AssistantSession` already
/// computed - no store read, no model call, nothing asynchronous. See this
/// file's own doc comment for the reasoning behind every choice below.
enum AssistantPanelBuilder {

    /// Shown for `.off` - names the level as the reason, per this file's
    /// own doc comment. A choice of wording, not a measurement.
    static let offMessage = "Assistant is off - nothing is being analyzed."

    /// Shown for `.empty` - says what will fill the space, per this file's
    /// own doc comment. A choice of wording, not a measurement.
    static let emptyMessage = "Nothing to show yet - the topic, unanswered questions and contradictions will appear here as the call goes on."

    /// Shown under the question field whenever `modeState` does not permit
    /// `.answerWhenAsked` - names the level, the same "level is the
    /// reason" posture `offMessage` above already takes. Built from
    /// `AssistantModeMenuText.askRefusalMessage` rather than its own
    /// separate sentence, so the disabled reason and a live refusal for
    /// the identical cause read as the same words - see this file's own
    /// doc comment, "The ask surface, filled in".
    static let askDisabledMessage = AssistantModeMenuText.askRefusalMessage(.notPermitted(.answerWhenAsked))

    /// Shown under the field while an answer is in flight. A choice of
    /// wording, not a measurement.
    static let askWaitingMessage = "Asking…"

    /// What the question field's own status line shows for `state` -
    /// `nil` for `.idle` (the field is simply empty and ready) and for
    /// `.answered` (its statement(s) already render as ordinary rows via
    /// `build`'s own `answer` parameter, not as a second copy in this
    /// line). See this file's own doc comment, "The ask surface, filled
    /// in".
    static func askStatusMessage(for state: AssistantAskState) -> String? {
        switch state {
        case .idle, .answered:
            return nil
        case .waiting:
            return askWaitingMessage
        case .refused(let refusal):
            return AssistantModeMenuText.askRefusalMessage(refusal)
        }
    }

    static func build(
        modeState: AssistantModeState,
        observations: AssistantObservations,
        answer: AssistantAnswer?,
        question: String? = nil,
        glosses: [String: String] = [:]
    ) -> AssistantPanelContent {
        guard modeState.permits(.showObservations) else {
            return .off
        }

        var rows: [AssistantPanelRow] = []

        if let topic = observations.topic {
            rows.append(AssistantPanelRow(
                kind: .topic,
                text: topic.text,
                source: topicSource(topic),
                isGuess: false,
                anchorSegmentID: topic.anchorSegmentID
            ))
        }

        for question in observations.unansweredQuestions {
            rows.append(AssistantPanelRow(
                kind: .unansweredQuestion,
                text: question.segment.text,
                source: segmentSource(question.segment),
                isGuess: false,
                anchorSegmentID: question.anchorSegmentID,
                gloss: question.anchorSegmentID.flatMap { glosses[$0] }
            ))
        }

        for contradiction in observations.contradictions {
            rows.append(AssistantPanelRow(
                kind: .contradiction,
                text: contradiction.recentSegment.text,
                source: contradictionSource(contradiction),
                isGuess: false,
                anchorSegmentID: contradiction.anchorSegmentID
            ))
        }

        for callout in observations.brainCallouts {
            rows.append(AssistantPanelRow(
                kind: .brainCallout,
                text: callout.text,
                source: "tinyBrain",
                isGuess: false,
                anchorSegmentID: callout.anchorSegmentID
            ))
        }

        if let answer {
            for statement in answer.shortAnswer {
                rows.append(AssistantPanelRow(
                    kind: .answerStatement,
                    text: statement.text,
                    source: answerSource(statement.grounding),
                    isGuess: statement.grounding == .guess,
                    question: question
                ))
            }

            // Appended after every `shortAnswer` row, never interleaved -
            // this is what makes "below the short answer" true by
            // construction rather than by sorting. `answer.draft` is `nil`
            // whenever `writeDraft` was not permitted or produced nothing
            // (`AssistantAnswer.swift`'s own doc comment), so this loop
            // simply does not run then - no placeholder row. See this
            // file's own doc comment, "The draft, shown below the short
            // answer".
            if let draft = answer.draft {
                for statement in draft {
                    rows.append(AssistantPanelRow(
                        kind: .draftStatement,
                        text: statement.text,
                        source: answerSource(statement.grounding),
                        isGuess: statement.grounding == .guess,
                        question: question
                    ))
                }
            }
        }

        guard !rows.isEmpty else { return .empty }
        return .rows(rows)
    }

    // MARK: - Source text

    private static func topicSource(_ topic: AssistantObservations.TopicObservation) -> String {
        switch topic.source {
        case .rollingSummary: return "From the rolling summary"
        case .repeatedWords: return "From words repeated in recent speech"
        }
    }

    private static func segmentSource(_ segment: AssistantContext.SegmentItem) -> String {
        "\(segment.speaker) at \(formatClock(segment.startMs))"
    }

    private static func contradictionSource(_ contradiction: AssistantObservations.ContradictionObservation) -> String {
        "\(segmentSource(contradiction.recentSegment)) - contradicts an earlier claim: \"\(contradiction.earlierClaimText)\""
    }

    /// `.guess` reads distinctly from every `.cited` case on purpose - the
    /// one place this file has to keep that contrast unmistakable, per
    /// this file's own doc comment.
    private static func answerSource(_ grounding: AssistantAnswer.Grounding) -> String {
        switch grounding {
        case .guess:
            return "Guess - not grounded in anything said or recorded"
        case .cited(let citation):
            switch citation {
            case .segment: return "From what was said earlier in this meeting"
            case .claim: return "From an earlier confirmed decision"
            case .documentChunk(let documentTitle, _): return "From \(documentTitle)"
            case .task: return "From an open task"
            }
        }
    }

    /// Duplicated from `LiveMeetingWindowController.formatClock` rather
    /// than reused - that function is `private` to a file this task may
    /// edit only surgically, and changing its access level just to share
    /// five lines would be a wider edit than the five lines themselves.
    private static func formatClock(_ startMs: Int) -> String {
        let totalSeconds = max(0, startMs / 1000)
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}

/// Turns C2's raw, log-stable identifier (`AssistantLevel.rawValue`) into
/// the sentences a person reads - the one place that translation happens,
/// used by the mode menu in `AppDelegate.swift` for its item titles, and by
/// the typed-question affordance below for showing a refusal in words
/// rather than a raw case name. See `AssistantModes.swift`'s own doc
/// comment, "No user-facing strings", for why the raw identifier itself
/// must never reach a menu directly.
enum AssistantModeMenuText {
    /// Matches the exact wording the menu shows - see `AppDelegate
    /// .swift`'s own assistant menu section.
    static func levelLabel(_ level: AssistantLevel) -> String {
        switch level {
        case .off: return "Off"
        case .watching: return "Watches the call"
        case .answering: return "Watches, and answers afterwards"
        }
    }

    /// What the panel shows when `AssistantSession.ask(_:)` itself refuses
    /// - never a silent no-op, per this task's own brief, decision 3.
    /// `.notPermitted` is the only case this app can actually build today
    /// (`AssistantAnswerBuilder.build` only ever refuses that way for
    /// `.answerWhenAsked` - see `AssistantAnswer.swift`'s own doc comment
    /// on `AssistantAnswerRefusal`), but every case is handled so a future
    /// refusal reason can never surface as a raw, unworded identifier.
    static func askRefusalMessage(_ refusal: AssistantAnswerRefusal) -> String {
        switch refusal {
        case .notPermitted:
            return "Asking needs \(levelLabel(.answering)) or higher"
        case .modelUnavailable, .modelCallFailed:
            return "The assistant could not reach its model - try again"
        case .modelTimedOut:
            return "The assistant took too long to answer - try again"
        case .modelReplyEmpty, .modelReplyUnusable:
            return "The assistant had nothing usable to answer with - try asking differently"
        }
    }
}

// MARK: - Ask (C3.7 - the model half of the typed-question affordance)

/// The narrow surface `AssistantAskController` needs from
/// `AssistantSession` - the same single-method shape `AssistantAnswering`
/// and `RollingSummaryProposing` already use for their own models
/// (`AssistantAnswer.swift`, `RollingSummary.swift`). `AssistantSession
/// .ask(_:)` already has exactly this signature, so it conforms for free,
/// below - `AssistantPanelTests` hands `AssistantAskController` a spy
/// instead, so no test in this file ever reaches Ollama or
/// `~/Library/Application Support/AED Whisper`.
protocol AssistantAsking {
    func ask(_ question: String) async -> AssistantAnswerOutcome
}

extension AssistantSession: AssistantAsking {}

/// What the typed-question affordance is showing right now - distinct
/// cases, not a single optional `AssistantAnswer?`, so a caller can tell
/// "never asked" apart from "asked, still waiting" apart from "answered"
/// apart from "refused". See this task's own brief, "the in-flight state
/// is visible".
enum AssistantAskState: Equatable {
    case idle
    case waiting
    case answered(AssistantAnswer)
    case refused(AssistantAnswerRefusal)
}

extension AssistantAskState {
    /// The value to hand `AssistantPanelBuilder.build`'s own `answer`
    /// parameter - `nil` for every case but `.answered`, so `.waiting` and
    /// `.refused` never masquerade as an answer with nothing to show.
    var answer: AssistantAnswer? {
        if case .answered(let answer) = self { return answer }
        return nil
    }
}

/// Dispatches a typed question to `AssistantSession.ask(_:)` and tracks
/// what to show while it is in flight - the "ask" surface this file's own
/// doc comment used to say was left for a later task, filled in by this
/// one. An actor, not a `@MainActor` class, the same reason `RollingSummary`
/// and `AssistantSession` itself already are: it must go on accepting a
/// fresh `ask(_:)` the instant one is dispatched, never once the model
/// call already in flight finishes - see this task's own brief, "asking
/// never blocks the window".
///
/// ## Newest question wins
///
/// `askGeneration`, bumped by every call to `ask(_:)` that actually
/// dispatches, is captured by `performAsk` and checked again once the
/// session answers - the identical pattern `RollingSummary.generation`,
/// `LiveTranscript.generation` and `AssistantSession.generation` itself
/// already use for exactly this reason: an older question's answer that
/// resolves after a newer one is already showing must be dropped, never
/// applied over it. See this task's own brief, decision 5.
///
/// ## Nothing is dispatched for an empty question or a level that forbids it
///
/// `ask(_:modeState:)` checks both before doing anything else - a blank
/// or whitespace-only question, or `modeState` not permitting
/// `.answerWhenAsked` - the same defensive re-check `AssistantPanelBuilder
/// .build` already applies to `.showObservations` rather than trusting a
/// caller (here, the AppKit field's own disabled state) to have already
/// enforced it. See this task's own brief, decisions 2 and 6.
@MainActor
final class AssistantAskController {
    private let session: AssistantAsking
    private(set) var state: AssistantAskState = .idle
    private var askGeneration = 0
    private var onStateChange: ((AssistantAskState) -> Void)?

    init(session: AssistantAsking) {
        self.session = session
    }

    /// Registers where a change in `state` goes - not a constructor
    /// argument, the same reasoning `AssistantSession
    /// .setOnObservationsChange` already gives for its own callback.
    func setOnStateChange(_ handler: ((AssistantAskState) -> Void)?) {
        onStateChange = handler
    }

    func ask(_ question: String, modeState: AssistantModeState) {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, modeState.permits(.answerWhenAsked) else { return }

        askGeneration += 1
        let myGeneration = askGeneration
        state = .waiting
        onStateChange?(state)

        Task { [weak self] in
            await self?.performAsk(trimmed, generation: myGeneration)
        }
    }

    /// Drops the current request and fences its eventual result. The model
    /// call may finish later, but it can no longer update this controller.
    func invalidatePendingAsk() {
        askGeneration += 1
        guard state != .idle else { return }
        state = .idle
        onStateChange?(state)
    }

    private func performAsk(_ question: String, generation myGeneration: Int) async {
        let outcome = await session.ask(question)
        // A newer question was asked while this one was still in flight -
        // drop the answer rather than deliver it late. See this type's own
        // doc comment, "Newest question wins".
        guard myGeneration == askGeneration else { return }
        switch outcome {
        case .answer(let answer): state = .answered(answer)
        case .refused(let refusal): state = .refused(refusal)
        }
        onStateChange?(state)
    }
}

// MARK: - View (AppKit)

/// Draws whatever `AssistantPanelBuilder.build` last returned - one
/// heading, then either the `off` sentence, the empty sentence, or
/// one small stack per row. Rebuilds `bodyStack`'s arranged subviews on
/// every `update(...)` rather than diffing - "keep it plain", the same
/// house style `LiveMeetingWindowController.render()` already states for
/// its own from-scratch rebuild of the transcript.
@MainActor
final class AssistantPanelView: NSStackView {

    private let headingLabel = NSTextField(labelWithString: "Assistant")
    private let bodyStack = TopAlignedStackView()
    private let bodyScrollView = NSScrollView()

    /// C3.7: the typed-question field and its status line - see this
    /// file's own doc comment, "The ask surface, filled in".
    private let questionField = NSTextField()
    private let sendButton = NSButton()
    private let cancelButton = NSButton()
    private let askStatusLabel = NSTextField(labelWithString: "")
    private var questionRow: NSStackView!

    /// The content last rendered - kept so a caller (or a future test,
    /// were this view ever built in one) can read back what is on screen
    /// without re-deriving it. Nothing in this file reads it back today;
    /// see this file's own doc comment, "Model, then view", for why no
    /// test in `AssistantPanelTests` constructs this class at all.
    private(set) var content: AssistantPanelContent = .off

    /// The `modeState`/`observations` most recently handed to `update(...)`
    /// - kept so `applyAskState` can rebuild `content` on its own, from an
    /// `AssistantAskController` state change that `update(...)` was never
    /// itself told about. Starts at the same fail-closed default
    /// `AssistantModeState.offDefault` already is, so the field
    /// reads disabled until a real `update(...)` call says otherwise -
    /// never briefly enabled before the first one arrives.
    private var latestModeState: AssistantModeState = .offDefault
    private var latestObservations: AssistantObservations = .empty

    /// What the field is showing right now - `.idle` until `configureAsk`
    /// wires a real `AssistantAskController` and someone asks it something.
    private var askState: AssistantAskState = .idle
    private var askController: AssistantAskController?
    private var assistantSession: AssistantSession?
    private var askBindingGeneration = 0
    private var pendingQuestion: String?

    static let minimumBodyHeight: CGFloat = 96

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        orientation = .vertical
        alignment = .leading
        spacing = DesignTokens.Spacing.xs
        translatesAutoresizingMaskIntoConstraints = false

        // 10pt semibold -> `DesignTokens.Font.heading` (13pt semibold):
        // "Assistant" is this panel's own section heading, the exact case
        // the token's own doc comment names - not folded to caption/body
        // the way this file's smaller, per-row labels are below.
        headingLabel.font = DesignTokens.Font.heading
        headingLabel.textColor = DesignTokens.Color.textSecondary

        bodyStack.orientation = .vertical
        bodyStack.alignment = .leading
        bodyStack.spacing = DesignTokens.Spacing.s
        bodyStack.translatesAutoresizingMaskIntoConstraints = false

        bodyScrollView.documentView = bodyStack
        bodyScrollView.hasVerticalScroller = true
        bodyScrollView.hasHorizontalScroller = false
        bodyScrollView.autohidesScrollers = true
        bodyScrollView.scrollerStyle = .overlay
        bodyScrollView.borderType = .noBorder
        bodyScrollView.drawsBackground = false
        bodyScrollView.translatesAutoresizingMaskIntoConstraints = false
        bodyScrollView.setContentHuggingPriority(.defaultLow, for: .vertical)
        bodyScrollView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

        // Return submits, the plain AppKit way - `target`/`action`, no
        // delegate needed. See decision 1 of this task's own brief: a
        // typed field in the panel, not a separate window or a sheet.
        questionField.placeholderString = "Ask a question…"
        questionField.font = DesignTokens.Font.body
        // Audit-named defect: a bare `NSTextField()` carried no visual
        // identity of its own - "nothing marks it as the one place you can
        // type to the assistant." Rounded bezel is the same bezelled
        // treatment `MemoryWindowController`'s `NSSearchField` already
        // gets, so the app's one typed-question affordance reads as a
        // real control rather than an unstyled leftover.
        questionField.isBezeled = true
        questionField.bezelStyle = .roundedBezel
        questionField.target = self
        questionField.action = #selector(submitQuestion)
        questionField.setAccessibilityLabel("Question for assistant")
        questionField.translatesAutoresizingMaskIntoConstraints = false

        configureActionButton(
            sendButton,
            symbolName: "paperplane.fill",
            label: "Send question",
            help: "Send the question to the assistant",
            action: #selector(submitQuestion)
        )
        configureActionButton(
            cancelButton,
            symbolName: "xmark.circle.fill",
            label: "Cancel answer",
            help: "Cancel the pending assistant answer",
            action: #selector(cancelQuestion)
        )

        questionRow = NSStackView(views: [questionField, sendButton, cancelButton])
        questionRow.orientation = .horizontal
        questionRow.alignment = .centerY
        questionRow.spacing = DesignTokens.Spacing.xs
        questionRow.translatesAutoresizingMaskIntoConstraints = false
        questionField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        questionField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        sendButton.setContentHuggingPriority(.required, for: .horizontal)
        cancelButton.setContentHuggingPriority(.required, for: .horizontal)
        sendButton.widthAnchor.constraint(equalToConstant: 30).isActive = true
        cancelButton.widthAnchor.constraint(equalToConstant: 30).isActive = true

        askStatusLabel.font = DesignTokens.Font.caption
        askStatusLabel.textColor = DesignTokens.Color.textTertiary
        askStatusLabel.isHidden = true

        let askSection = NSStackView(views: [questionRow, askStatusLabel])
        askSection.orientation = .vertical
        askSection.alignment = .leading
        askSection.spacing = DesignTokens.Spacing.xs
        askSection.translatesAutoresizingMaskIntoConstraints = false

        addArrangedSubview(headingLabel)
        addArrangedSubview(bodyScrollView)
        addArrangedSubview(askSection)
        NSLayoutConstraint.activate([
            bodyScrollView.widthAnchor.constraint(equalTo: widthAnchor),
            bodyScrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: Self.minimumBodyHeight),
            bodyStack.widthAnchor.constraint(equalTo: bodyScrollView.contentView.widthAnchor),
            bodyStack.heightAnchor.constraint(greaterThanOrEqualTo: bodyScrollView.contentView.heightAnchor),
            questionRow.widthAnchor.constraint(equalTo: widthAnchor)
        ])

        updateAskAvailability()
        render()
    }

    /// Wires the field to a live `AssistantSession` - called once by
    /// `LiveMeetingWindowController` when one exists. Building
    /// `AssistantAskController` here, not at `init`, keeps this view
    /// constructible with no session at all, the same "everything stays
    /// optional" posture `LiveMeetingWindowController`'s own
    /// `assistantSession` property already states for itself. Nothing in
    /// Root uses the concrete session path; isolated UI tests attach a
    /// deterministic `AssistantAskController` through the internal hook below.
    func configureAsk(session: AssistantSession) {
        assistantSession = session
        replaceAskController(with: AssistantAskController(session: session))
    }

    private func replaceAskController(with controller: AssistantAskController) {
        if let oldController = askController {
            oldController.invalidatePendingAsk()
        }
        askBindingGeneration += 1
        let bindingGeneration = askBindingGeneration
        askController = controller
        askState = .idle
        controller.setOnStateChange { [weak self] newState in
            guard let self, self.askBindingGeneration == bindingGeneration else { return }
            self.applyAskState(newState)
        }
        applyAskState(controller.state)
    }

    /// Test/render hook for attaching a deterministic ask controller without
    /// constructing a real assistant session.
    internal func configureAskForTesting(controller: AssistantAskController) {
        replaceAskController(with: controller)
    }

    /// Clears answer state for a new meeting while fencing the previous
    /// controller's late completion. The current draft is intentionally kept
    /// until the caller explicitly replaces it.
    func resetForSession() {
        latestObservations = .empty
        askState = .idle
        pendingQuestion = nil
        if let assistantSession {
            replaceAskController(with: AssistantAskController(session: assistantSession))
        } else if let askController {
            askController.invalidatePendingAsk()
            askBindingGeneration += 1
            self.askController = nil
        }
        content = AssistantPanelBuilder.build(modeState: latestModeState, observations: latestObservations, answer: nil)
        updateAskAvailability()
        render()
    }

    /// The only entry point a caller ever needs - see this file's own doc
    /// comment, "Never polls".
    func update(modeState: AssistantModeState, observations: AssistantObservations, answer: AssistantAnswer? = nil) {
        let modeChanged = latestModeState != modeState
        latestModeState = modeState
        latestObservations = observations
        if modeChanged {
            askState = .idle
            askController?.invalidatePendingAsk()
        }
        content = AssistantPanelBuilder.build(modeState: modeState, observations: observations, answer: answer ?? askState.answer)
        updateAskAvailability()
        render()
    }

    /// `AssistantAskController`'s own callback - a state change that
    /// `update(...)` was never itself told about, so this rebuilds
    /// `content` from the `modeState`/`observations` `update(...)` most
    /// recently left behind rather than waiting for another call that may
    /// never come. See this file's own doc comment, "The ask surface,
    /// filled in".
    private func applyAskState(_ newState: AssistantAskState) {
        guard newState == .idle || latestModeState.permits(.answerWhenAsked) else { return }
        askState = newState
        switch newState {
        case .answered:
            if let pendingQuestion, questionField.stringValue == pendingQuestion {
                questionField.stringValue = ""
            }
            self.pendingQuestion = nil
        case .refused:
            pendingQuestion = nil
        case .idle, .waiting:
            break
        }
        content = AssistantPanelBuilder.build(modeState: latestModeState, observations: latestObservations, answer: newState.answer)
        updateAskAvailability()
        render()
    }

    /// Enables or disables the field to match `latestModeState`, and shows
    /// whichever status line applies - the disabled reason, or (once
    /// permitted) whatever `AssistantPanelBuilder.askStatusMessage` says
    /// about `askState`. See this task's own brief, decisions 2 and 3.
    private func updateAskAvailability() {
        let permitted = latestModeState.permits(.answerWhenAsked)
        questionField.isEnabled = permitted
        let waiting = askState == .waiting
        sendButton.isEnabled = permitted && !waiting
        cancelButton.isEnabled = waiting
        guard permitted else {
            askStatusLabel.stringValue = AssistantPanelBuilder.askDisabledMessage
            askStatusLabel.isHidden = false
            return
        }
        if let message = AssistantPanelBuilder.askStatusMessage(for: askState) {
            askStatusLabel.stringValue = message
            askStatusLabel.isHidden = false
        } else {
            askStatusLabel.isHidden = true
        }
    }

    /// `questionField`'s own action, fired on Return. An empty or
    /// whitespace-only question is never even handed to
    /// `AssistantAskController` - see this task's own brief, decision 6 -
    /// though `ask(_:modeState:)` would refuse it anyway; checking here
    /// too just avoids clearing the field for a question that was never
    /// going to be asked.
    @objc private func submitQuestion() {
        guard let askController else { return }
        guard askState != .waiting else { return }
        let text = questionField.stringValue
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        pendingQuestion = text
        let modeState = latestModeState
        askController.ask(text, modeState: modeState)
    }

    @objc private func cancelQuestion() {
        guard askState == .waiting, let askController else { return }
        askState = .idle
        updateAskAvailability()
        askController.invalidatePendingAsk()
    }

    private func configureActionButton(
        _ button: NSButton,
        symbolName: String,
        label: String,
        help: String,
        action: Selector
    ) {
        button.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: label)
        button.imagePosition = .imageOnly
        button.imageScaling = .scaleProportionallyDown
        button.bezelStyle = .texturedRounded
        button.isBordered = true
        button.toolTip = label
        button.setAccessibilityLabel(label)
        button.setAccessibilityHelp(help)
        button.target = self
        button.action = action
        button.translatesAutoresizingMaskIntoConstraints = false
    }

    private func render() {
        for view in bodyStack.arrangedSubviews {
            bodyStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        switch content {
        case .off:
            appendBodyView(makeMessageLabel(AssistantPanelBuilder.offMessage))
        case .empty:
            appendBodyView(makeMessageLabel(AssistantPanelBuilder.emptyMessage))
        case .rows(let rows):
            // Rows arrive with every `.draftStatement` already after every
            // other row (`AssistantPanelBuilder.build`'s own append order),
            // so the heading only ever needs to open once, the first time
            // one is met.
            var openedDraftSection = false
            for row in rows {
                if row.kind == .draftStatement, !openedDraftSection {
                    openedDraftSection = true
                    appendBodyView(makeDraftSectionHeading())
                }
                appendBodyView(makeRowView(row))
            }
        }
    }

    /// Adds the view to `bodyStack` and only then ties its width to the
    /// stack's. The order is the whole point: a constraint between two views
    /// needs a common ancestor, and until the view has joined `bodyStack`
    /// there is none - activating it first threw
    /// `NSInternalInconsistencyException` and took the app down on every
    /// meeting start from build 153 to 179 (decision 108).
    private func appendBodyView(_ view: NSView) {
        bodyStack.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: bodyStack.widthAnchor).isActive = true
    }

    /// Marks where the draft rows begin - a hairline separator plus a
    /// small "Draft" label, one step more muted
    /// (`DesignTokens.Color.textTertiary`) than `headingLabel`'s own
    /// `.textSecondary` above. See this file's own doc comment,
    /// "The draft, shown below the short answer": the draft must read as
    /// clearly separated and clearly secondary, not as more answer.
    private func makeDraftSectionHeading() -> NSView {
        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false

        // 10pt semibold -> `DesignTokens.Font.caption` (11pt regular): this
        // stays smaller and more muted than `headingLabel`'s own promoted
        // `type.heading`, which is the point - see this file's own doc
        // comment, "must read as clearly separated and clearly secondary".
        let label = NSTextField(labelWithString: "Draft")
        label.font = DesignTokens.Font.caption
        label.textColor = DesignTokens.Color.textTertiary

        let stack = NSStackView(views: [separator, label])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = DesignTokens.Spacing.xs
        stack.translatesAutoresizingMaskIntoConstraints = false
        separator.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        return stack
    }

    private func makeMessageLabel(_ text: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = NSFontManager.shared.convert(DesignTokens.Font.body, toHaveTrait: .italicFontMask)
        label.textColor = DesignTokens.Color.textTertiary
        return label
    }


    private func makeRowView(_ row: AssistantPanelRow) -> NSView {
        let isDraftRow = row.kind == .draftStatement

        let kindLabel = NSTextField(labelWithString: Self.kindTitle(row.kind) + (row.isGuess ? " - guess" : ""))
        // 10pt semibold -> `DesignTokens.Font.caption` (11pt regular): a
        // per-row kind tag, not a section heading, so it folds the same
        // way `makeDraftSectionHeading`'s own label does, not the way
        // `headingLabel`'s "Assistant" does.
        kindLabel.font = DesignTokens.Font.caption
        // Guess orange always wins - a guess in the draft must read as
        // urgently as a guess in the short answer, per this file's own
        // doc comment, "it is where an unmarked guess would do the most
        // damage". `.systemOrange` is left as its own literal - it is a
        // warning colour, not part of the identity/guest/text vocabulary
        // above. Otherwise a draft row's kind label sits one step more
        // muted than an ordinary row's, the same secondary step
        // `makeDraftSectionHeading` already takes.
        kindLabel.textColor = row.isGuess ? .systemOrange : (isDraftRow ? DesignTokens.Color.textTertiary : DesignTokens.Color.textSecondary)

        let textLabel = NSTextField(wrappingLabelWithString: row.text)
        // The draft reading one step smaller than an ordinary row is a
        // choice, not a measurement - it must not look like more answer,
        // per this task's own decision 1. Folding both onto the shared
        // scale keeps that same ordering (`caption` 11pt < `body` 13pt),
        // even though the ordinary row's own size moves by a point too.
        let textFont = isDraftRow ? DesignTokens.Font.caption : DesignTokens.Font.body
        textLabel.font = row.isGuess
            ? NSFontManager.shared.convert(textFont, toHaveTrait: .italicFontMask)
            : textFont
        textLabel.textColor = isDraftRow ? DesignTokens.Color.textSecondary : DesignTokens.Color.textPrimary

        let sourceLabel = NSTextField(labelWithString: row.source)
        sourceLabel.font = DesignTokens.Font.caption
        sourceLabel.textColor = DesignTokens.Color.textTertiary

        let stack = NSStackView(views: [kindLabel, textLabel, sourceLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = DesignTokens.Spacing.xs
        stack.translatesAutoresizingMaskIntoConstraints = false
        textLabel.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        return stack
    }

    static func kindTitle(_ kind: AssistantPanelRowKind) -> String {
        switch kind {
        case .topic: return "Topic"
        case .unansweredQuestion: return "Unanswered question"
        case .contradiction: return "Contradiction"
        case .answerStatement: return "Answer"
        case .draftStatement: return "Draft"
        case .brainCallout: return "Callout"
        }
    }

    // Internal render/test hooks. They expose the actual hierarchy without
    // widening the production API or requiring a window server interaction.
    internal var previewBodyScrollView: NSScrollView { bodyScrollView }
    internal var previewBodyStack: NSStackView { bodyStack }
    internal var previewQuestionField: NSTextField { questionField }
    internal var previewSendButton: NSButton { sendButton }
    internal var previewCancelButton: NSButton { cancelButton }
    internal var previewAskStatusLabel: NSTextField { askStatusLabel }
    internal func previewSetQuestion(_ text: String) { questionField.stringValue = text }
    internal func previewSubmitQuestion() { submitQuestion() }
    internal func previewCancelQuestion() { cancelQuestion() }
}
