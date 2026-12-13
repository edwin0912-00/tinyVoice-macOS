import Foundation

/// The narrow surface `RollingSummary` needs from a model: one prompt in,
/// one answer out - identical in shape to `ClaimExtraction`'s
/// `ClaimProposing` and `MeetingCoordinator`'s `MeetingSummarizing`, but its
/// own protocol so this file does not need to depend on either of those
/// files to get it. `TextCorrector` already has exactly this method, so it
/// conforms for free; a test hands `RollingSummary` a fake instead, exactly
/// the way `ClaimExtractionTests` and `MeetingCoordinator`'s own tests do,
/// so no test here ever reaches Ollama.
protocol RollingSummaryProposing {
    func ask(_ prompt: String, timeout: TimeInterval) async throws -> String
}

extension TextCorrector: RollingSummaryProposing {}

/// A short, running "what this is about" for a meeting still in progress -
/// built from the partials `LiveTranscript` has produced so far, so someone
/// joining late or coming back to the live window can catch up without
/// reading the whole thing.
///
/// ## It is a guess about a guess, and is treated that way structurally
///
/// A partial segment is itself provisional - the recogniser's best read of
/// audio that has not been through the real, diarized final pass yet. A
/// summary built from partials inherits that uncertainty and adds its own:
/// it is a model's compression of provisional text. Two rules keep that
/// honest without depending on anyone remembering to enforce them by hand:
///
/// - `RollingSummary` has no dependency on `MeetingStore` at all - not even
///   a read-only one, exactly the same answer `LiveTranscript.swift`'s own
///   doc comment gives for why partials never reach disk. There is no
///   `write`/`save` method anywhere in this file because there is nothing
///   here that could call one - `RollingSummaryTests
///   .testNothingReachesMeetingStore` proves this operationally, with a
///   real `MeetingStore` alive in the same test and never touched.
/// - `reset()` is called by `LiveMeetingWindowController` both when a new
///   meeting starts (so a reused window never opens showing the last
///   meeting's guess) and when the real, final summary is written
///   (`meetingFinalized`). It bumps `generation`, so a refresh that was
///   already in flight when the meeting ended is dropped when it resolves
///   rather than landing late and being mistaken for something that
///   describes the meeting that just replaced it - the identical pattern
///   `LiveTranscript.generation` already uses for the same reason.
///
/// Nothing here ever produces `.confirmed` anything, and nothing here is
/// ever shown as if it were the meeting's actual record: the live window
/// marks it "provisional" in the same vocabulary a partial transcript line
/// already carries, and it disappears the instant the real summary exists.
///
/// ## The trigger: enough new words, or a lull that has gone on too long
///
/// `RollingSummary` has no timer. `addPartial(_:)` is the only thing that
/// ever runs its trigger check, and that method is only ever called when a
/// partial actually arrived - which only happens when there was speech (see
/// `LiveTranscript.emitPartial`, which never calls its own `onPartial` for
/// empty text). A meeting that goes quiet for an hour therefore produces
/// exactly zero model calls in that hour, not because of a guard clause
/// bolted onto a periodic tick, but because the tick does not exist -
/// `RollingSummaryTests.testSilenceProducesNoModelCallAtAll` proves it.
///
/// Two conditions, either one, decide whether the arriving partial is the
/// one that triggers a refresh:
///
/// - **Enough new words.** `wordsSinceLastRefresh >= wordThreshold` (default
///   60), counted in speech rather than wall-clock time, so a fast-moving
///   conversation gets a fresh summary often and a slow one waits until there
///   is actually something new to say.
///
///   What 60 words costs in seconds was measured on this machine rather than
///   guessed at, though only weakly: pairing surviving recordings against the
///   dictations they produced gives a median of 1.92 words per second, about
///   115 a minute, which puts 60 words at roughly 31 seconds of talk. Three
///   pairs is not a sample anyone should stake a constant on - recordings are
///   pruned after a fortnight while the transcript log outlives them, so most
///   dictations have no audio left to measure against. Read it as confirming
///   the right order of magnitude and nothing more; it is worth re-measuring
///   the day a real meeting's audio is still around to measure.
/// - **A lull, once there is already a summary to refresh.** Once at least
///   one refresh has happened (`lastRefreshAt != nil`), if
///   `minElapsedForCatchUp` (default 45 s) has passed since it *and* at
///   least one word has arrived since then, that is treated as the same
///   kind of moment a person naturally uses to catch up: the burst of talk
///   has thinned out, a few new words trickled in, and there is no reason
///   to make a late viewer wait for another 60-word burst that might be
///   minutes away. This is the "elapsed time with new speech" case, and it
///   is what stops a very talkative-then-quiet meeting from showing a
///   summary that is minutes stale.
///
/// `lastRefreshAt == nil` (nothing has ever been summarized yet) means the
/// catch-up condition cannot fire on its own - only the word count can
/// trigger the very first refresh. Without that guard the first partial of
/// any meeting, no matter how short, would immediately cost a model call:
/// "elapsed since never" would otherwise read as infinite and satisfy the
/// catch-up condition trivially. Requiring the word count to earn the first
/// refresh means the first call always has something worth summarizing
/// behind it.
///
/// `isRefreshing` additionally rate-limits both conditions to one in-flight
/// call at a time: a refresh already running is never joined by a second
/// one, and `wordsSinceLastRefresh` is zeroed the moment a refresh *starts*
/// (not when it finishes), so the next refresh - by either trigger - always
/// has to wait for genuinely new words to arrive after that point.
///
/// ## Never blocks the live transcript
///
/// `addPartial(_:)` never itself awaits the model. When the trigger fires,
/// it builds the prompt (synchronous, cheap) and hands the model call to a
/// freshly spawned, unstructured `Task` - `addPartial` returns the instant
/// that `Task` is scheduled, not when it finishes. The spawned task's own
/// `await model.ask(...)` line does suspend, but it suspends *that task*,
/// not the actor: Swift releases an actor's exclusivity at every `await`,
/// so while the spawned task sits inside `model.ask`, `RollingSummary`'s
/// actor is free to accept the very next `addPartial(_:)` call immediately,
/// exactly as if no refresh were running. Nothing about this is a matter of
/// care at the call site - it is true because of how the spawn is
/// structured, and `RollingSummaryTests
/// .testPartialStreamKeepsFlowingWhileSummaryCallIsInFlight` proves it
/// directly: with a fake model deliberately parked mid-call, further
/// partials are still accepted in well under the time the fake model stays
/// blocked, not "eventually, once it returns".
///
/// ## Language
///
/// The prompt names the language the meeting is actually in
/// (`LanguageProfile.detect`, run over the accumulated transcript exactly
/// as `MeetingCoordinator.summaryPrompt` already does for the real record)
/// rather than asking the model to "match the transcript" - the same fix
/// `MeetingCoordinator`'s own doc comment describes: unnamed, the model
/// answers in English regardless of what was actually said. Unlike the
/// final record, this is never written twice: a live viewer wants the
/// summary in the language of the call they are in, not a bilingual pair -
/// that pairing is `MeetingCoordinator.summaryPrompt`'s job for the
/// finished record, not this one's.
actor RollingSummary {

    /// One refreshed summary: plain text, the language it was asked for,
    /// and when it landed - the live window's "time it was last refreshed".
    struct Snapshot: Equatable {
        let text: String
        let language: LanguageProfile.Language
        let generatedAt: Date
    }

    private let model: RollingSummaryProposing
    private let wordThreshold: Int
    private let minElapsedForCatchUp: TimeInterval
    private let timeout: TimeInterval

    private var segments: [MeetingSegment] = []
    private var wordsSinceLastRefresh = 0
    private var lastRefreshAt: Date?
    private var isRefreshing = false

    /// Bumped by `reset()`. A refresh captures the generation it started
    /// with and checks it again once the model answers; if `reset()` ran in
    /// the meantime, the answer is dropped instead of landing late - see
    /// this type's own doc comment and `LiveTranscript.generation`, which
    /// this mirrors exactly.
    private var generation = 0

    private(set) var latest: Snapshot?
    private var onUpdate: ((Snapshot) -> Void)?

    /// - Parameters:
    ///   - wordThreshold: new words since the last refresh that, on their
    ///     own, trigger the next one. Default 60.
    ///   - minElapsedForCatchUp: once at least one refresh has happened,
    ///     how long since then (with at least one new word in that span)
    ///     before a lull still gets a catch-up refresh. Default 45 s. Tests
    ///     override both to make the trigger deterministic without sitting
    ///     through real minutes of synthetic speech, the same reason
    ///     `LiveTranscript`'s tests override `pollInterval`.
    ///   - timeout: the model call's own timeout. Deliberately short next
    ///     to `MeetingCoordinator.summaryPrompt`'s 240 s: this prompt is a
    ///     handful of plain sentences over whatever has been said so far,
    ///     not the full, sectioned final record, and a live viewer is
    ///     waiting on it.
    init(
        model: RollingSummaryProposing,
        wordThreshold: Int = 60,
        minElapsedForCatchUp: TimeInterval = 45,
        timeout: TimeInterval = 60
    ) {
        self.model = model
        self.wordThreshold = wordThreshold
        self.minElapsedForCatchUp = minElapsedForCatchUp
        self.timeout = timeout
    }

    /// Registers where a refreshed summary goes - not a constructor
    /// argument for the same reason `LiveTranscript.setOnPartial` is not
    /// one: a caller can attach or detach a live view without rebuilding
    /// this actor (and losing its accumulated segments) each time.
    func setOnUpdate(_ handler: @escaping (Snapshot) -> Void) {
        onUpdate = handler
    }

    /// Throws away everything accumulated so far and invalidates any
    /// refresh already in flight - call this when a new meeting starts
    /// (nothing from the last one should linger) and when the real summary
    /// has just been written (this guess is no longer needed and must never
    /// be mistaken for it). See this type's own doc comment for why that is
    /// what makes both guarantees structural rather than a matter of care.
    func reset() {
        generation += 1
        segments = []
        wordsSinceLastRefresh = 0
        lastRefreshAt = nil
        isRefreshing = false
        latest = nil
    }

    /// A partial segment just arrived from the live lane. Non-partial
    /// segments are rejected outright - the same defence-in-depth
    /// `LiveMeetingTranscriptModel.appendPartial` already applies, since a
    /// final segment reaching here would mean this type is being fed
    /// something it was never meant to see.
    ///
    /// Appends the segment, folds its word count into
    /// `wordsSinceLastRefresh`, and checks the trigger - see this type's
    /// own doc comment for exactly what that check is and why. Never
    /// itself awaits the model; see "Never blocks the live transcript"
    /// above.
    func addPartial(_ segment: MeetingSegment) {
        guard segment.isPartial else { return }
        segments.append(segment)
        segments.sort { ($0.startMs, $0.segmentID) < ($1.startMs, $1.segmentID) }
        wordsSinceLastRefresh += Self.wordCount(segment.displayText)
        maybeRefresh()
    }

    // MARK: - Trigger

    private func maybeRefresh() {
        guard !isRefreshing else { return }

        let crossedWordThreshold = wordsSinceLastRefresh >= wordThreshold
        let crossedCatchUp: Bool
        if let lastRefreshAt {
            crossedCatchUp = wordsSinceLastRefresh > 0
                && Date().timeIntervalSince(lastRefreshAt) >= minElapsedForCatchUp
        } else {
            // Nothing has ever been summarized yet - only the word count
            // can earn the first refresh. See this type's own doc comment
            // for why "elapsed since never" must not count as a lull.
            crossedCatchUp = false
        }
        guard crossedWordThreshold || crossedCatchUp else { return }

        isRefreshing = true
        wordsSinceLastRefresh = 0
        lastRefreshAt = Date()
        let myGeneration = generation
        let body = Self.transcriptBody(for: segments)
        let language = LanguageProfile.detect(body)
        let prompt = Self.prompt(body: body, language: language)

        // Spawned, not awaited - `addPartial` (and therefore this method)
        // must return before the model call finishes, not after. See
        // "Never blocks the live transcript" above for why this alone is
        // what makes that true rather than merely intended.
        Task { [weak self] in
            await self?.performRefresh(prompt: prompt, language: language, generation: myGeneration)
        }
    }

    private func performRefresh(prompt: String, language: LanguageProfile.Language, generation myGeneration: Int) async {
        let raw: String?
        do {
            raw = try await model.ask(prompt, timeout: timeout)
        } catch {
            raw = nil
        }

        // A meeting that ended (or restarted) while this call was in
        // flight - drop the answer rather than deliver it late. Same rule,
        // same reason, as `LiveTranscript.emitPartial`'s own generation
        // check.
        guard generation == myGeneration else { return }
        isRefreshing = false
        guard let raw else { return }

        let cleaned = Self.cleanedSummary(raw, source: prompt)
        guard !cleaned.isEmpty else { return }

        let snapshot = Snapshot(text: cleaned, language: language, generatedAt: Date())
        latest = snapshot
        onUpdate?(snapshot)
    }

    // MARK: - Prompt

    private static func transcriptBody(for segments: [MeetingSegment]) -> String {
        segments.map { "\($0.speakerID): \($0.displayText)" }.joined(separator: "\n")
    }

    private static func prompt(body: String, language: LanguageProfile.Language) -> String {
        let languageInstruction: String
        if let name = spokenLanguageName(for: language) {
            // Naming the language is the whole point - see
            // `MeetingCoordinator.summaryPrompt`'s own comment for the
            // measured reason: left unnamed, the model answers in English
            // regardless of what was actually said.
            languageInstruction = "Write your answer in \(name), the language this meeting is being held in. " +
                "Do not switch to English or any other language."
        } else {
            languageInstruction = "Write your answer in the same language as the transcript below."
        }

        return """
        This is a meeting still in progress, seen only through partial, unproofed recognition of \
        what has been said so far - not the finished transcript. Write a short, running summary \
        for someone joining late or catching up, not the meeting's final record.

        \(languageInstruction)

        Two to four plain sentences: what this meeting is about, and what has been covered so \
        far. No headings, no lists, no markdown of any kind - no #, no *, no backticks, plain \
        prose only. Use only the plain hyphen "-", never an em dash. Do not invent facts, names \
        or numbers that were not said. If too little has been said yet to summarize, say that in \
        one short sentence instead of guessing.

        TRANSCRIPT SO FAR (partial and provisional - may contain recognition errors):
        \(body.suffix(12_000))
        """
        // `.suffix`, not `.prefix` as `MeetingCoordinator.summaryPrompt`
        // uses for the finished record: that record is read once, after
        // the fact, so keeping the beginning and dropping an overlong
        // ending is the right cut. A rolling summary exists to say what is
        // going on *right now* in a call that is still running - on a long
        // meeting it is the most recent turns, not the opening ones, that
        // matter to someone catching up mid-call.
    }

    /// Mirrors `MeetingCoordinator`'s own private `spokenLanguage(for:)` in
    /// which languages get named at all - kept as its own small copy rather
    /// than reached into, since that method is `private` on a type this
    /// file has read-only access to and returns headings this prompt has no
    /// use for (no sectioned record here, just plain sentences).
    private static func spokenLanguageName(for language: LanguageProfile.Language) -> String? {
        switch language {
        case .ukrainian: return "Ukrainian"
        case .russian: return "Russian"
        case .otherCyrillic, .latin, .unknown: return nil
        }
    }

    private static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: { $0.isWhitespace }).count
    }

    // MARK: - Cleanup

    /// Runs the model's answer through the same dash/preamble/reasoning
    /// cleanup every other model answer in this app already gets
    /// (`ModelTextSanitizer.sanitize` - see `CLAUDE.md`, "only plain
    /// hyphens" and "the sanitizer is input-aware"), then strips markdown
    /// decoration the prompt already asked the model not to use. Asking is
    /// not enough on its own - `MeetingCoordinator.summaryPrompt` makes the
    /// same request and still calls the result "plain text out, same as the
    /// model was asked for" only because nothing downstream would notice if
    /// it were not; here it is enforced instead of assumed, because a
    /// stray `##` or `**` in a summary that is meant to read like a plain
    /// sentence is exactly the kind of thing a person notices and a test
    /// can catch.
    private static func cleanedSummary(_ raw: String, source: String) -> String {
        var text = ModelTextSanitizer.sanitize(raw, source: source)

        // Heading/bullet markers at the start of a line: "## ", "- ", "* ",
        // "+ ", "• " and numbered/backtick fences.
        text = text.replacingOccurrences(
            of: #"(?m)^[ \t]*(#{1,6}[ \t]+|[-*+•][ \t]+|```)"#,
            with: "",
            options: .regularExpression
        )
        // Inline emphasis: **bold**, *italic*, `code` - unwrap rather than
        // delete, the same "packaging, not content" rule
        // `ModelTextSanitizer.unwrapDelimiters` already applies elsewhere.
        text = text.replacingOccurrences(of: #"\*\*([^*\n]+)\*\*"#, with: "$1", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\*([^*\n]+)\*"#, with: "$1", options: .regularExpression)
        text = text.replacingOccurrences(of: "`", with: "")
        // Whatever markdown characters survived unwrapping (an unmatched
        // `*` or a stray `#` mid-sentence) are dropped outright rather than
        // left for a person to notice - "no markdown" means none, not
        // "none that came in matched pairs".
        text = text.replacingOccurrences(of: "#", with: "")
        text = text.replacingOccurrences(of: "*", with: "")

        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
