import Foundation

/// C3 (the answer half): a short answer and an optional longer draft, built
/// from an `AssistantContext` bundle - each broken into statements, each
/// statement carrying either a resolved citation or the plain mark that it
/// is a guess. `AssistantObservations` (a separate file, a separate worker)
/// is the other half of C3 - what is being discussed, unanswered questions,
/// contradictions. Nothing here builds that.
///
/// ## Grounding is computed here, never claimed by the model
///
/// A model asked to "cite your sources" will say it cited something whether
/// or not it actually did - that verdict is not trustworthy on its own
/// authority, the same reason nothing in this codebase ever hands a
/// model's own verdict straight to a person. So the model is asked for a
/// narrow, checkable signal instead of a claim: a bracketed id at the end
/// of a statement, naming exactly one item it says it is drawing from (see
/// "Tagging convention" below). This file then does the actual checking -
/// `AssistantAnswerBuilder.resolve` looks that id up in the very
/// `AssistantContext` the model was handed, not in anything the model said
/// about itself.
///
/// **A statement is a guess by default.** A citation has to be earned: the
/// tag has to name an id that is actually present in the bundle. A tag
/// naming an id that is not there does not get a citation and does not get
/// to leak that fabricated id anywhere into the result either - the bracket
/// is always stripped from the visible text, resolved or not, so a
/// fabricated id never survives into any field of `AssistantAnswer`, only
/// into a `.guess`. `AssistantAnswerTests
/// .testFabricatedCitationBecomesGuessAndIDNeverAppears` proves this by
/// searching every field of the built value for the fake id, not just the
/// one field it would have landed in if it had resolved.
///
/// ## Tagging convention
///
/// Every citable item in the bundle - a recent segment, an open task, a
/// retrieved claim, a retrieved document chunk - is shown to the model
/// under its own heading with a short bracketed id: `[s1]`, `[s2]` for
/// segments, `[t1]` for tasks, `[c1]` for claims, `[d1]` for document
/// chunks, numbered in the order the bundle already lists them. The model
/// is told, in the prompt, that a bracket at the end of a statement line
/// means exactly one thing - "this statement is drawn from the item with
/// this id" - and that a statement with no trailing bracket is its own
/// inference, not a citation dressed up as one. These ids are invented
/// fresh for each prompt, not the items' own stored ids
/// (`segmentID`/`claimID`/`taskID`/`documentTitle`+`chunkOrdinal`) - a short
/// numbered tag is unambiguous to ask a small local model to reproduce
/// exactly, where a stored id (often a UUID or a compound string) is not.
/// Once a tag resolves, though, the citation carried in the result is built
/// from the bundle item's own real provenance, never from the tag - see
/// `AssistantAnswer.Citation`.
///
/// ## A citation resolves to a real item, not to a string
///
/// `AssistantAnswer.Citation` carries exactly the provenance
/// `AssistantContext` already proved for that item - a segment's meeting id
/// and segment id, a claim's id and the full list of segments it cites, a
/// document chunk's title and ordinal, a task's id - never re-derived, and
/// never anything the tag itself said. This file does not call
/// `KnowledgeStore` or `UnifiedSearch` again to "look up" a citation; the
/// bundle it was handed already proved everything a citation needs.
///
/// ## Modes gate this, and a refusal produces nothing
///
/// Producing any answer at all requires `AssistantModeState
/// .permits(.answerWhenAsked)`; a state that does not permit it yields
/// `AssistantAnswerOutcome.refused`, never a partial or empty `AssistantAnswer`
/// standing in for "no"). Producing the longer draft additionally requires
/// `.permits(.writeDraft)` - when that is not permitted, `draft` is `nil`,
/// not an empty array standing in for "not shown": the prompt itself never
/// asks for a draft section when it is not permitted, and even if a model
/// wrote one anyway (ignoring the prompt, as a small local model sometimes
/// does), the parser never looks for it - the mode gate is enforced in
/// code, not merely requested in the prompt.
///
/// ## Model text is sanitized before it is anything
///
/// The raw reply is folded through `ModelTextSanitizer.sanitize` - the same
/// function the dictation path already runs every model answer through -
/// before a single line of it is split into statements. `sanitize` runs
/// `normalizeDashes` first, so no em dash from the model can survive into
/// any `AssistantAnswer` this file produces; see `CLAUDE.md`, "only plain
/// hyphens", the same non-negotiable this file inherits rather than
/// re-litigates.
///
/// ## The answer is in a language somebody actually spoke
///
/// See `AssistantAnswerBuilder.establishLanguage` for exactly how the
/// language is picked and why - never a silent default to English, and
/// `.unknown` (an existing `LanguageProfile.Language` case, not one this
/// file invents) is the honest value when the bundle gives no signal at
/// all.
///
/// ## A bad model answer produces no answer, with a reason
///
/// An empty reply, a call that throws, a call that times out, or a reply
/// that sanitizes and parses down to zero statements for the short answer
/// all produce `AssistantAnswerOutcome.refused` with a specific, honest
/// reason (`AssistantAnswerRefusal`) - never a fabricated reason, never an
/// `AssistantAnswer` with an empty-string statement pretending to be real
/// content. The model call itself is time-boxed by racing it against a
/// timer the same way `AssistantContextBuilder.timeBoxedRetrieve` races
/// retrieval - see `AssistantAnswerBuilder.timeBoxedAsk`, the same
/// `ResumeGuard`-plus-two-racing-`Task`s shape, so a model call that never
/// returns cannot hang `build()`.
///
/// ## Structurally unable to send
///
/// This file's only import is `Foundation`. It names none of
/// `NSPasteboard`, `FocusedTextReplacer`, `URLSession`, `CGEvent`,
/// `NSWorkspace`, `Process`, `NSSharingService`, `write(to:` or
/// `Data(contentsOf:`. `AssistantAnswerTests
/// .testFileNamesNoSendCapableSymbol` reads this file's own source and
/// checks for them, exactly as `AssistantModesTests
/// .testFileNamesNoSendCapableSymbol` already does for `AssistantModes
/// .swift`. That proves this file has no direct reference to a way of
/// sending something - it cannot prove anything about a type this file
/// might one day be handed, since a caller could always pass one in and
/// call it itself outside this file entirely. Stated here with the same
/// honesty `AssistantModes.swift`'s own doc comment states it.
///
/// ## Injected by protocol
///
/// The model is `AssistantAnswering`, a narrow protocol shaped exactly like
/// `RollingSummaryProposing` in `RollingSummary.swift` - its own protocol
/// rather than a shared one, for the same reason that file gives: this file
/// should not have to depend on `RollingSummary.swift` (or
/// `ClaimExtraction.swift`, or `MeetingCoordinator.swift`) just to get a
/// method shape it can already state on its own. `TextCorrector` already
/// has exactly this method (`ask(_:timeout:) async throws -> String`), so
/// it conforms for free by extension, below. Every test in
/// `AssistantAnswerTests` hands the builder a fake instead - none of them
/// ever reaches Ollama.
struct AssistantAnswer: Equatable {

    /// Where a cited statement's provenance points - the bundle's own
    /// section shape, carried straight through from whichever
    /// `AssistantContext` item the model's tag resolved to. See this file's
    /// doc comment, "A citation resolves to a real item, not to a string".
    enum Citation: Equatable {
        /// A recent segment - `AssistantContext.SegmentItem.meetingID` /
        /// `.segmentID`, straight through.
        case segment(meetingID: String, segmentID: String)
        /// A retrieved claim - `AssistantContext.ClaimItem.claimID` and its
        /// full `.segmentIDs`, straight through. `AssistantContext`'s own
        /// doc comment already explains why the claim carries every
        /// segment it cites rather than just the first.
        case claim(claimID: String, segmentIDs: [String])
        /// A retrieved document chunk - `AssistantContext.DocumentChunkItem
        /// .documentTitle` / `.chunkOrdinal`, straight through.
        case documentChunk(documentTitle: String, chunkOrdinal: Int)
        /// An open task or past commitment - `AssistantContext.TaskItem
        /// .taskID`, straight through.
        case task(taskID: String)
    }

    /// Whether a statement earned a citation or defaults to a guess - see
    /// this file's doc comment, "a statement is a guess by default".
    enum Grounding: Equatable {
        case guess
        case cited(Citation)
    }

    /// One statement out of the model's reply, tag stripped either way -
    /// see this file's doc comment on why a fabricated tag never survives
    /// into `text` even when it fails to resolve.
    struct Statement: Equatable {
        let text: String
        let grounding: Grounding
    }

    /// The language this answer is written in - established from the
    /// bundle, never picked. See `AssistantAnswerBuilder.establishLanguage`
    /// and this file's doc comment, "The answer is in a language somebody
    /// actually spoke". `.unknown` is `LanguageProfile.Language`'s own
    /// existing case for "no signal", not a value this file invents.
    let language: LanguageProfile.Language
    let shortAnswer: [Statement]
    /// `nil` when `writeDraft` was not permitted, or when it was permitted
    /// but the model wrote nothing under the draft section - never an
    /// empty array standing in for either. See this file's doc comment,
    /// "Modes gate this, and a refusal produces nothing".
    let draft: [Statement]?
}

/// Why `AssistantAnswerBuilder.build` produced no `AssistantAnswer` at all -
/// structured, not a sentence, the same reasoning `AssistantModes.swift`
/// gives under "No user-facing strings": these are stable identifiers for
/// logs, not text a menu would show.
enum AssistantAnswerRefusal: Equatable {
    /// `answerWhenAsked` was not permitted by the mode state handed in -
    /// the only action this case is ever actually built with, though it
    /// carries which one for the same honesty a log line needs.
    case notPermitted(AssistantAction)
    /// No model was configured to ask at all (a caller passed `nil`) -
    /// distinct from every other reason below, all of which mean a model
    /// was asked and something about that specific call went wrong.
    case modelUnavailable
    case modelTimedOut
    case modelCallFailed
    /// The reply was empty (or all whitespace) before any parsing was
    /// attempted.
    case modelReplyEmpty
    /// The reply had content, but sanitizing and parsing it left zero
    /// usable statements for the short answer - "a reply that parses to
    /// nothing", per this file's doc comment.
    case modelReplyUnusable
}

/// Either an `AssistantAnswer`, or why there is none - see this file's doc
/// comment, "Modes gate this, and a refusal produces nothing".
enum AssistantAnswerOutcome: Equatable {
    case answer(AssistantAnswer)
    case refused(AssistantAnswerRefusal)
}

/// The narrow surface `AssistantAnswerBuilder` needs from a model - see
/// this file's doc comment, "Injected by protocol".
protocol AssistantAnswering {
    func ask(_ prompt: String, timeout: TimeInterval) async throws -> String
}

extension TextCorrector: AssistantAnswering {}

/// Builds one `AssistantAnswer` from an `AssistantContext` bundle, or
/// refuses with a reason - see this file's own doc comment for the full
/// contract.
struct AssistantAnswerBuilder {

    private let model: AssistantAnswering?
    private let timeout: TimeInterval

    /// - Parameters:
    ///   - model: what is asked. Defaults to a real `TextCorrector()`, the
    ///     same way `AssistantContextBuilder`'s own default retriever opens
    ///     a real `UnifiedSearch()` - tests always pass a fake instead, so
    ///     this default is only ever reached from production code.
    ///   - timeout: the model call's own time box, raced against a plain
    ///     timer rather than trusted to the model's own internal timeout -
    ///     see this file's doc comment, "A bad model answer produces no
    ///     answer, with a reason". 45s - a choice, not a measurement: long
    ///     enough for the full correction tier's measured cold start
    ///     (`CLAUDE.md`'s correction-tiers table: 7.3s) plus a
    ///     meeting-sized prompt, short enough that a person who just asked
    ///     a question is not left staring at nothing for a minute.
    init(
        model: AssistantAnswering? = AssistantAnswerBuilder.defaultModel(),
        timeout: TimeInterval = 45
    ) {
        self.model = model
        self.timeout = timeout
    }

    private static func defaultModel() -> AssistantAnswering? {
        TextCorrector()
    }

    // MARK: - Build

    /// Builds one `AssistantAnswer`, or refuses - see this file's own doc
    /// comment for the full contract.
    ///
    /// - Parameters:
    ///   - question: what the user asked. `AssistantContext` has no field
    ///     for this - its own `pinnedNote` is described, in that file's own
    ///     doc comment, as a hand-written note on what a call is *about*,
    ///     not a record of a specific question asked of the assistant. A
    ///     caller producing an answer necessarily has the question in hand
    ///     (that is what triggered `.answerWhenAsked` in the first place),
    ///     so this file asks for it directly rather than trying to recover
    ///     it from a bundle never built to carry it.
    ///   - context: the bounded, attributed bundle from C1 - every citable
    ///     item this answer could possibly ground a statement in.
    ///   - recentSegments: the same segments a caller would have used to
    ///     build `context` in the first place (via
    ///     `AssistantContextBuilder.build`). `AssistantContext.SegmentItem`
    ///     does not carry `MeetingSegment.language` - C1 deliberately
    ///     narrows a segment down to what a prompt needs to show a person,
    ///     and a per-segment recognizer language code is not that. This
    ///     file needs it for `establishLanguage`, so it asks for the raw
    ///     segments as a second parameter rather than asking C1 to carry a
    ///     field it has no other reason to keep.
    ///   - rollingSummary: same reasoning, for the same call C1 already
    ///     received - `AssistantContext.rollingSummary` is a `TextBlob`
    ///     (text plus whether it was cut), not the `RollingSummary
    ///     .Snapshot` that also carries `.language`.
    ///   - modes: the policy gate - see this file's doc comment, "Modes
    ///     gate this, and a refusal produces nothing".
    func build(
        question: String,
        context: AssistantContext,
        recentSegments: [MeetingSegment],
        rollingSummary: RollingSummary.Snapshot?,
        modes: AssistantModeState
    ) async -> AssistantAnswerOutcome {
        guard modes.permits(.answerWhenAsked) else {
            return .refused(.notPermitted(.answerWhenAsked))
        }
        guard let model else {
            return .refused(.modelUnavailable)
        }

        let wantsDraft = modes.permits(.writeDraft)
        let language = Self.establishLanguage(rollingSummary: rollingSummary, recentSegments: recentSegments)
        let (citableText, citableIndex) = Self.buildCitableIndex(context)
        let prompt = Self.buildPrompt(
            question: question, context: context, language: language,
            wantsDraft: wantsDraft, citableIndexText: citableText
        )

        switch await Self.timeBoxedAsk(model, prompt: prompt, timeout: timeout) {
        case .timedOut:
            return .refused(.modelTimedOut)
        case .failed:
            return .refused(.modelCallFailed)
        case .reply(let raw):
            guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .refused(.modelReplyEmpty)
            }
            guard let parsed = Self.parseReply(
                raw, source: question, wantsDraft: wantsDraft, index: citableIndex
            ) else {
                return .refused(.modelReplyUnusable)
            }
            return .answer(AssistantAnswer(language: language, shortAnswer: parsed.short, draft: parsed.draft))
        }
    }

    // MARK: - Language

    /// Picks the language this answer is written in - never a silent
    /// default to English, and never a language nobody in the bundle used.
    /// See this file's doc comment, "The answer is in a language somebody
    /// actually spoke".
    ///
    /// The rolling summary, when there is one, wins outright - it is
    /// `RollingSummary`'s own considered verdict (`LanguageProfile.detect`
    /// already run over the accumulated transcript, see `RollingSummary
    /// .maybeRefresh`), not something worth re-deriving.
    ///
    /// With no summary, this reads `recentSegments` - specifically, whether
    /// each segment's own `language` field is set at all
    /// (`MeetingSegment.language`, filled by `NLLanguageRecognizer` in
    /// `MeetingCoordinator.detectedLanguage`). A segment the recognizer
    /// could not place is left out rather than let its text vote on a
    /// bucket nothing actually established for it. If every segment was
    /// left out this way, there is no established language at all -
    /// `.unknown`, not a guess. Otherwise `LanguageProfile.detect` runs
    /// over the established segments' own text, the identical function
    /// `RollingSummary` and `MeetingCoordinator` both already use to turn
    /// transcript text into a `LanguageProfile.Language` - reusing it here
    /// rather than inventing a second mapping from `MeetingSegment
    /// .language`'s wider vocabulary of raw `NLLanguageRecognizer` codes
    /// (which is not restricted to the five buckets `LanguageProfile
    /// .Language` names) keeps this file's notion of "language" consistent
    /// with the rest of the app instead of adding a translation table nothing
    /// else uses.
    static func establishLanguage(
        rollingSummary: RollingSummary.Snapshot?,
        recentSegments: [MeetingSegment]
    ) -> LanguageProfile.Language {
        if let rollingSummary {
            return rollingSummary.language
        }
        let established = recentSegments.filter { $0.language != nil }
        guard !established.isEmpty else { return .unknown }
        let body = established
            .sorted { $0.startMs < $1.startMs }
            .map(\.displayText)
            .joined(separator: " ")
        return LanguageProfile.detect(body)
    }

    // MARK: - Citable index

    /// Renders every citable section of `context` with a short, freshly
    /// numbered bracketed tag per item, and returns the matching
    /// `tag -> Citation` lookup built from the exact same pass - one
    /// function producing both, so the prompt text and the resolution
    /// table can never drift apart. See this file's doc comment, "Tagging
    /// convention".
    ///
    /// An item this file cannot build a real citation for (in practice
    /// only a `ClaimItem` whose `claimID` is `nil` - see `AssistantContext
    /// .ClaimItem`'s own doc comment for when that can happen) is left out
    /// of the index entirely: it is never assigned a tag, so the model can
    /// never be handed something to cite that this file could not resolve
    /// back to real provenance.
    static func buildCitableIndex(_ context: AssistantContext) -> (text: String, index: [String: AssistantAnswer.Citation]) {
        var text = ""
        var index: [String: AssistantAnswer.Citation] = [:]

        func appendSection<Item>(
            header: String,
            items: [Item],
            tagPrefix: String,
            line: (Item) -> String,
            citation: (Item) -> AssistantAnswer.Citation?
        ) {
            var sectionText = ""
            var ordinal = 0
            for item in items {
                guard let value = citation(item) else { continue }
                ordinal += 1
                let tag = "\(tagPrefix)\(ordinal)"
                sectionText += "[\(tag)] \(line(item))"
                index[tag] = value
            }
            guard !sectionText.isEmpty else { return }
            text += header + sectionText
        }

        appendSection(
            header: "RECENT SEGMENTS - cite with the bracketed id, e.g. [s1]:\n",
            items: context.recentSegments.items, tagPrefix: "s",
            line: AssistantContextRenderer.segmentLine,
            citation: { .segment(meetingID: $0.meetingID, segmentID: $0.segmentID) }
        )
        appendSection(
            header: "OPEN TASKS AND PAST COMMITMENTS - cite with the bracketed id, e.g. [t1]:\n",
            items: context.openTasks.items, tagPrefix: "t",
            line: AssistantContextRenderer.taskLine,
            citation: { .task(taskID: $0.taskID) }
        )
        appendSection(
            header: "RETRIEVED CLAIMS - cite with the bracketed id, e.g. [c1]:\n",
            items: context.retrievedClaims.items, tagPrefix: "c",
            line: AssistantContextRenderer.claimLine,
            citation: { item in
                item.claimID.map { AssistantAnswer.Citation.claim(claimID: $0, segmentIDs: item.segmentIDs) }
            }
        )
        appendSection(
            header: "RETRIEVED DOCUMENT CHUNKS - cite with the bracketed id, e.g. [d1]:\n",
            items: context.retrievedDocumentChunks.items, tagPrefix: "d",
            line: AssistantContextRenderer.chunkLine,
            citation: { .documentChunk(documentTitle: $0.documentTitle, chunkOrdinal: $0.chunkOrdinal) }
        )

        return (text, index)
    }

    // MARK: - Prompt

    private static func buildPrompt(
        question: String,
        context: AssistantContext,
        language: LanguageProfile.Language,
        wantsDraft: Bool,
        citableIndexText: String
    ) -> String {
        var parts: [String] = [instructions(language: language, wantsDraft: wantsDraft)]

        if let person = context.personInView {
            var line = "PERSON IN VIEW: \(person.name)"
            if let role = person.role, !role.isEmpty { line += " (\(role))" }
            parts.append(line)
        }
        if let project = context.projectInView {
            parts.append("PROJECT IN VIEW: \(project.name)")
        }
        if let pinnedNote = context.pinnedNote {
            parts.append(AssistantContextRenderer.renderPinnedNote(pinnedNote))
        }
        if let summary = context.rollingSummary {
            parts.append(AssistantContextRenderer.renderRollingSummary(summary))
        }
        if !citableIndexText.isEmpty {
            parts.append(citableIndexText)
        }
        if let reason = context.retrievalUnavailableReason {
            parts.append(
                "NOTE: retrieved claims and document chunks are unavailable right now (\(reason)) - " +
                "do not claim you searched them, and do not cite anything that is not listed above."
            )
        }

        parts.append("QUESTION:\n\(question)")
        return parts.joined(separator: "\n\n")
    }

    private static func instructions(language: LanguageProfile.Language, wantsDraft: Bool) -> String {
        let languageLine: String
        if let name = LanguageProfile.promptName(for: language) {
            languageLine = "Write your entire answer in \(name), the language this conversation is in. " +
                "Do not switch to English or any other language."
        } else {
            languageLine = "Write your entire answer in the same language as the material below."
        }

        var lines = [
            languageLine,
            "You will be shown numbered, bracketed ids such as [s1], [t1], [c1], [d1] under headings " +
                "below, one per citable item. Those brackets are the only citation mechanism there is: " +
                "end a statement with the exact bracketed id, for example \"Alex owns the migration. " +
                "[t1]\", only when that exact listed item is what the statement is drawn from. Never " +
                "invent an id that is not shown to you, never reuse a bracket for anything except a " +
                "citation, and leave a statement with no bracket at all whenever you are not directly " +
                "drawing it from one of the listed items - an uncited statement is treated as your own " +
                "inference, which is fine on its own, just do not dress it up as a citation.",
            "Write each statement on its own line, one plain sentence per line - no headings, no " +
                "bullets, no markdown, no numbering. Use only the plain hyphen \"-\", never an em dash.",
            "Start your reply with a line that reads exactly \"SHORT ANSWER:\", followed by two to four " +
                "statement lines that directly answer the question."
        ]
        if wantsDraft {
            lines.append(
                "After the short answer, add a blank line, then a line that reads exactly \"DRAFT:\", " +
                    "then a longer set of statement lines with more detail - still one statement per " +
                    "line, still tagged the same way."
            )
        }
        return lines.joined(separator: "\n\n")
    }

    // MARK: - Reply parsing

    /// Sanitizes the raw reply, splits it into the short-answer block and
    /// (when asked for) the draft block, and turns each block's lines into
    /// statements. `nil` when the short answer has nothing usable in it -
    /// the caller reads that as `.modelReplyUnusable`.
    static func parseReply(
        _ raw: String,
        source: String,
        wantsDraft: Bool,
        index: [String: AssistantAnswer.Citation]
    ) -> (short: [AssistantAnswer.Statement], draft: [AssistantAnswer.Statement]?)? {
        let sanitized = ModelTextSanitizer.sanitize(raw, source: source)
        guard !sanitized.isEmpty else { return nil }

        let (beforeDraft, afterDraft) = splitOnDraftMarker(sanitized)
        let shortBlock = stripHeaderLine(beforeDraft, headerPattern: #"^short\s+answer\s*:?$"#)
        let shortLines = statementLines(from: shortBlock)
        guard !shortLines.isEmpty else { return nil }
        let shortStatements = shortLines.map { parseStatement($0, index: index) }

        var draftStatements: [AssistantAnswer.Statement]?
        if wantsDraft, let afterDraft {
            let draftLines = statementLines(from: afterDraft)
            if !draftLines.isEmpty {
                draftStatements = draftLines.map { parseStatement($0, index: index) }
            }
        }

        return (shortStatements, draftStatements)
    }

    /// Finds a line that is only the word "draft" (an optional trailing
    /// colon, any case) and splits there. `after` is `nil` when no such
    /// line exists - the whole text is then the short answer, and (per
    /// `parseReply`) never looked at again for a draft even when
    /// `wantsDraft` is true: a model that never wrote the section wrote
    /// nothing to parse.
    private static func splitOnDraftMarker(_ text: String) -> (before: String, after: String?) {
        let lines = text.components(separatedBy: "\n")
        guard let markerIndex = lines.firstIndex(where: { isHeaderLine($0, pattern: #"^draft\s*:?$"#) }) else {
            return (text, nil)
        }
        let before = lines[..<markerIndex].joined(separator: "\n")
        let after = lines[(markerIndex + 1)...].joined(separator: "\n")
        return (before, after)
    }

    /// Drops a leading line matching `pattern` (e.g. "SHORT ANSWER:") if
    /// present - tolerated but not required, since a model that skipped
    /// the header and went straight to statement lines should not lose its
    /// short answer over it.
    private static func stripHeaderLine(_ text: String, headerPattern: String) -> String {
        let lines = text.components(separatedBy: "\n")
        guard let first = lines.first, isHeaderLine(first, pattern: headerPattern) else { return text }
        return lines.dropFirst().joined(separator: "\n")
    }

    private static func isHeaderLine(_ line: String, pattern: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }
        return trimmed.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func statementLines(from text: String) -> [String] {
        text.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// One line -> one `Statement`. A trailing bracket that resolves in
    /// `index` earns a citation; a trailing bracket that does not resolve
    /// (a fabricated or malformed id) is still stripped from the visible
    /// text but earns nothing - see this file's doc comment, "a statement
    /// is a guess by default". A line with no trailing bracket at all is a
    /// guess with its full text kept as-is.
    private static func parseStatement(_ line: String, index: [String: AssistantAnswer.Citation]) -> AssistantAnswer.Statement {
        guard let (text, tag) = extractTrailingTag(line), !text.isEmpty else {
            return AssistantAnswer.Statement(text: line, grounding: .guess)
        }
        if let citation = index[tag] {
            return AssistantAnswer.Statement(text: text, grounding: .cited(citation))
        }
        return AssistantAnswer.Statement(text: text, grounding: .guess)
    }

    /// A hard-coded, fixed pattern - never built from external input, so
    /// unlike `TextCorrector`'s dynamically-built patterns
    /// (`DocumentIngest.swift`, `TextCorrector.swift`) this cannot fail to
    /// compile at runtime; it is still built with `try?` rather than
    /// `try!`, matching this codebase's own convention for
    /// `NSRegularExpression` (see those two files), so a failure here
    /// degrades to "no tag found" instead of a crash.
    private static let trailingTagRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^(.*?)\s*\[([^\[\]]{1,64})\]\s*$"#,
        options: [.dotMatchesLineSeparators]
    )

    private static func extractTrailingTag(_ line: String) -> (text: String, tag: String)? {
        guard let regex = trailingTagRegex else { return nil }
        let ns = line as NSString
        guard let match = regex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges == 3
        else {
            return nil
        }
        let text = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespaces)
        let tag = ns.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespaces)
        guard !tag.isEmpty else { return nil }
        return (text, tag)
    }

    // MARK: - Time-boxed model call

    private enum AskResult {
        case reply(String)
        case failed
        case timedOut
    }

    /// Guarantees a `CheckedContinuation` is resumed exactly once even when
    /// two independent, racing tasks might both try - identical in shape to
    /// `AssistantContextBuilder`'s own private `ResumeGuard`, duplicated
    /// rather than reached into since that one is private to a file this
    /// task may only read and call, not edit.
    private actor ResumeGuard {
        private var claimed = false
        func tryClaim() -> Bool {
            guard !claimed else { return false }
            claimed = true
            return true
        }
    }

    /// Races `model.ask` against a plain timer by firing both as
    /// free-floating, unawaited `Task`s that race to resume one shared
    /// continuation - the exact shape `AssistantContextBuilder
    /// .timeBoxedRetrieve` already uses for retrieval, and for the same
    /// reason: a `TaskGroup` would have to await every child task before
    /// this function could return, so a model call that never resumes
    /// (proved in `AssistantAnswerTests` with a fake parked on its own
    /// `CheckedContinuation`, the same fixture shape `RollingSummaryTests
    /// .BlockingModel` and `AssistantContextTests.BlockingRetriever` both
    /// already use) would hang this function too. Whichever task loses the
    /// race keeps running, unobserved, after this function has already
    /// returned.
    private static func timeBoxedAsk(
        _ model: AssistantAnswering,
        prompt: String,
        timeout: TimeInterval
    ) async -> AskResult {
        await withCheckedContinuation { (continuation: CheckedContinuation<AskResult, Never>) in
            let claim = ResumeGuard()
            Task {
                do {
                    let reply = try await model.ask(prompt, timeout: timeout)
                    if await claim.tryClaim() { continuation.resume(returning: .reply(reply)) }
                } catch {
                    if await claim.tryClaim() { continuation.resume(returning: .failed) }
                }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(max(timeout, 0) * 1_000_000_000))
                if await claim.tryClaim() { continuation.resume(returning: .timedOut) }
            }
        }
    }
}
