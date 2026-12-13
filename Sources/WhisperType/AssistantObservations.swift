import Foundation

/// C3: what the assistant can work out for itself about a conversation -
/// what is being discussed, which questions nobody has answered yet, and
/// where a speaker's own words disagree with something the group already
/// decided. This file calls no language model. Everything here is a
/// mechanical read of `MeetingSegment`, `RollingSummary.Snapshot` and
/// `Claim` - three things this codebase already has - because a fact the
/// code can work out for itself should never be outsourced to a model that
/// might invent it. `AssistantContext` (C1) assembles the bundle a model
/// would read; this file assembles the three things a model is never asked
/// for in the first place.
///
/// ## 1. Topic: summary first, repeated words only as a fallback
///
/// What is being discussed comes from `RollingSummary.Snapshot` whenever
/// one exists - it is already the compression of the whole meeting, built
/// for exactly this. With no summary yet (a meeting just started, or
/// `RollingSummary` has not produced one), the fallback is the most
/// repeated significant words in recent speech - a much weaker signal, and
/// `TopicObservation.source` records which of the two produced the value,
/// so a caller can tell "the meeting told me what it is about" from "I
/// guessed from word frequency" without re-deriving that itself. See
/// `AssistantObservationsTests.testTopicRecordsWhichDerivationProducedIt`.
///
/// The fallback reuses `ClaimExtraction.subjectKey(for:)` rather than
/// building a second stopword list next to the one that type already
/// maintains - "significant content word" is the same idea whether it is
/// being used to compare two sentences' subjects or to count what recurs
/// across a window of speech, and a second list would only ever drift from
/// the first, never improve on it.
///
/// ## 2. Unanswered questions: three choices, each named as a choice
///
/// A question is text ending in `?` - the cheapest signal that costs
/// nothing to get right on well-punctuated transcript text, and the one
/// this app's correction pipeline already produces. It is a choice, not a
/// measurement: a question that lost its mark to a transcription error
/// reads as a statement and is silently skipped. Detecting interrogative
/// words (uk "чому"/"хто", ru "почему"/"кто", en "why"/"who"...) per
/// language would catch more of those at the cost of a per-language rule
/// this file does not otherwise need - revisit if mis-punctuated questions
/// turn out to be common.
///
/// A question counts as answered only by a **substantive** turn from a
/// **different** speaker:
///
/// - Different speaker, because the rule itself is "no substantive turn
///   from a different speaker" - a speaker's own follow-up is them
///   continuing their own thought out loud, not anyone answering them.
///   `AssistantObservationsTests.testSameSpeakerFollowUpDoesNotAnswerTheirOwnQuestion`
///   pins this the other way: a self-follow-up never clears the question.
/// - Substantive, because a bare acknowledgement ("ага", "ok", "мм") is not
///   an answer, it is the other person still listening. The bar is a word
///   count (`substantiveMinimumWordCount`, default 3) - a choice, not a
///   measurement: it undercounts a real one-word answer ("так", "п'ять")
///   as non-substantive, which is the safe direction for "unanswered" to
///   err in (a false "still unanswered" costs nothing; a false "answered"
///   hides a question that needed a reply). Revisit if one-word answers
///   turn out to be common enough that this misses them often.
/// - Within a window, because a reply an hour later in an unrelated part
///   of the meeting is not really answering this question, it is a
///   different exchange that happens to follow it in the log. The window
///   is `questionAnswerWindowSegments` (default 6) - a choice, not a
///   measurement: counted in turns rather than milliseconds because a
///   short exchange of quick turns and a long monologue turn cover very
///   different amounts of wall-clock time for the same "how far away is
///   still close", and turns are what "nobody picked this up before the
///   conversation moved on" is actually about. Revisit once there is a
///   real distribution of question-to-answer gaps to measure against.
///
/// ## 3. Contradictions: the same strict rule, a different scope
///
/// `KnowledgeStore.contradictions()` already answers "same subject,
/// opposite polarity" for two claims - and it earned that rule the hard
/// way: the first version (two shared words, opposite polarity) flagged 56
/// of 24,090 real sentence pairs and every one was a false positive; the
/// Jaccard-overlap version that replaced it (`ClaimExtraction
/// .sharesSubject`, `.subjectKey`, `.polarity`) flagged zero of the same
/// pairs (`ContradictionFalsePositiveTests`). This file calls those same
/// three `static` functions rather than approximating them again - a
/// second, slightly different "same subject" rule sitting next to the
/// measured one would be exactly the kind of change nobody re-measures.
///
/// What is different here is the scope, because C3's question is not
/// `KnowledgeStore.contradictions()`'s question. That function pairs
/// claims within one meeting. C3 needs recent live speech - segments,
/// never extracted into claims, because extraction takes a model call and
/// this file makes none - checked against **confirmed** claims from
/// **earlier** meetings. Both restrictions matter:
///
/// - Confirmed only (decision 4): a `.proposed` claim is the extraction's
///   own guess, unread by anyone. Nobody has agreed to it, so a segment
///   that disagrees with it is not contradicting a decision, it is
///   disagreeing with an unreviewed sentence a model wrote. Only `.confirmed`
///   claims are "earlier decisions" in the sense this feature promises -
///   `AssistantObservationsTests.testProposedClaimIsNeverTreatedAsADecision`
///   proves a proposed claim never produces a contradiction here, with the
///   exact same contradicting text that a confirmed claim does.
/// - Earlier meetings only: a claim from the meeting the recent speech is
///   itself part of is not "an earlier decision" being contradicted, it is
///   the same conversation being compared to itself out of order - that
///   case already belongs to `KnowledgeStore.contradictions()`, not here.
///   The "current" meeting is read the same way `AssistantContextBuilder`
///   already does it: whichever meeting id belongs to the recent segment
///   with the latest `startMs`, or nothing when `recentSpeech` is empty (see
///   `currentMeetingID(of:)` below, duplicated rather than reached into
///   because `AssistantContext.swift` may be called but not edited for this
///   task).
///
/// Question segments are excluded from the recent-speech side before the
/// comparison even runs: a question is not an assertion, so checking its
/// polarity against a claim's answers a question this feature was never
/// asked ("does this question disagree with that decision?" is not
/// meaningful the way "does this statement disagree with that decision?"
/// is).
///
/// **Measured, not assumed:** `AssistantObservationsTests
/// .testFalsePositiveRateOnRealisticSentences` runs this exact function
/// (`AssistantObservationsBuilder.build`, the contradiction half) over a
/// generated corpus of realistic recent-speech-style and claim-style
/// sentences and asserts the count actually observed. It does not use
/// `TranscriptLog` / the real dictation log, because this task's own
/// boundary forbids any test here from reading or writing
/// `~/Library/Application Support/AED Whisper` - so it is not literally the
/// same 24,090-pair corpus `ContradictionFalsePositiveTests` measures
/// against, and that is stated here rather than left to look like it is.
/// What is known: the comparison primitive is the identical, already-measured
/// function, called the identical way (two-shared-word-or-more Jaccard
/// overlap plus opposed polarity), so no new comparison logic is introduced
/// by this file - only a different pair of texts get handed to it, and a
/// pre-filter (confirmed-only, earlier-meeting-only, no questions) that can
/// only shrink the candidate set, never grow it past what the measured rule
/// already tolerates. What is not known, and is not proven by this file's
/// own test: whether this holds on the real corpus itself, since that
/// corpus is exactly what this file may not touch.
///
/// ## 5. Every observation carries its source
///
/// `QuestionObservation.segment` and `ContradictionObservation.recentSegment`
/// are `AssistantContext.SegmentItem` - the same citable, source-carrying
/// type C1 already uses for a segment, reused rather than duplicated.
/// `ContradictionObservation` additionally carries `earlierClaimID` and
/// `earlierClaimText`, so a caller can point back at exactly the claim that
/// was contradicted, not just describe it. `TopicObservation.source`
/// distinguishes the two derivations (decision 1); `TopicObservation
/// .contributingSegmentIDs` is empty for a summary-derived topic (the whole
/// `RollingSummary.Snapshot` already is its own source, nothing extra to
/// cite) and lists exactly which recent segments contributed a repeated
/// word otherwise.
///
/// D-20 tier 1 adds `anchorSegmentID` to all three kinds - the one live
/// partial each observation is pinned to, so a caller never has to reach
/// into `segment`/`recentSegment` itself just to know which segment to
/// point at. D-20 tier 2 adds `retrievedSource` to the two kinds anchored
/// to a single live moment (`QuestionObservation`, `ContradictionObservation`)
/// - `var`, filled in later by `AssistantSession`, never by this file: see
/// `AssistantSession`'s own doc comment, "Tier 2: memory retrieval, off the
/// live lane".
///
/// ## 6. Empty in, empty out
///
/// With no recent speech, no summary and no earlier claims,
/// `AssistantObservationsBuilder.build` returns an `AssistantObservations`
/// whose `topic` is `nil` and whose two lists are empty - never a crash,
/// never a placeholder standing in for "nothing to say".
/// `AssistantObservationsTests.testEmptyInputProducesEmptyObservations`
/// proves this for all three kinds at once. An observation this file
/// cannot source is simply never constructed - there is no code path that
/// builds a `QuestionObservation` or `ContradictionObservation` without the
/// segment or claim it came from, because both carry their source as a
/// non-optional field at construction.
///
/// ## 7. No user-facing strings
///
/// `TopicObservation.Source`'s cases are identifiers, not sentences.
/// Every other string this file produces (`TopicObservation.text`, a
/// question's or contradiction's segment/claim text) is a direct read of
/// real conversation content, not app-authored copy - the same posture
/// `AssistantContext` already takes for segment, task and claim text. No
/// wording about what any of this means is decided here; that lands with
/// whatever later reads this structure and renders it in the meeting's own
/// language.
///
/// No em dash appears anywhere in this file - only the plain hyphen, the
/// project's own non-negotiable.
struct AssistantObservations: Equatable {

    /// What is being discussed - `nil` when neither a summary nor a
    /// repeated word could produce one (see decision 6, "empty in, empty
    /// out").
    struct TopicObservation: Equatable {
        /// Which of the two derivations in this file's doc comment,
        /// decision 1, produced `text` - never something a caller has to
        /// infer by inspecting `text` itself.
        enum Source: Equatable {
            case rollingSummary
            case repeatedWords
        }

        let text: String
        let source: Source
        /// The recent segments that contributed a repeated word to `text` -
        /// always empty when `source == .rollingSummary`, since the whole
        /// summary snapshot is already its own source. See this file's
        /// doc comment, decision 5.
        let contributingSegmentIDs: [String]
        /// D-20 tier 1: which live partial this topic is anchored to, for
        /// a caller (`AssistantPanelBuilder`) that wants to point at one
        /// segment rather than describe the whole window. `nil` for a
        /// rolling-summary-derived topic (the summary is not any one
        /// segment) and for the repeated-words fallback when there were no
        /// contributors to anchor on; otherwise the most recent
        /// contributing segment, since that is the partial that most
        /// recently made this the topic. Defaulted so every existing call
        /// site in this file and in `AssistantPanelTests` still compiles
        /// unchanged.
        let anchorSegmentID: String?

        init(text: String, source: Source, contributingSegmentIDs: [String], anchorSegmentID: String? = nil) {
            self.text = text
            self.source = source
            self.contributingSegmentIDs = contributingSegmentIDs
            self.anchorSegmentID = anchorSegmentID
        }
    }

    /// A question in recent speech with no substantive turn from a
    /// different speaker after it, within the window - see this file's
    /// doc comment, decision 2, for what each of those three words means
    /// here and why.
    struct QuestionObservation: Equatable {
        let segment: AssistantContext.SegmentItem
        /// D-20 tier 1: the segment that caused this observation - always
        /// `segment.segmentID` here, since a question is anchored to
        /// itself. Carried as its own field (rather than a caller reading
        /// `segment.segmentID` back out) so `AssistantPanelRow` and every
        /// other observation kind expose the same name for "which live
        /// partial produced this".
        let anchorSegmentID: String?
        /// D-20 tier 2: up to three memory-search snippets `AssistantSession`
        /// attached after this observation was built - each already a
        /// sentence naming who said it and when (see `AssistantSession
        /// .formatRetrievedSnippet`). Empty until retrieval has run for
        /// this observation's `anchorSegmentID`; never produced by this
        /// file itself, which reads no store (see this file's own doc
        /// comment, decision 6, "no store is read here" - tier 2 retrieval
        /// happens in `AssistantSession`, off the live lane, and is
        /// stitched back onto a copy of this observation). `var`, not
        /// `let`, so `AssistantSession` can attach it to an
        /// already-built observation without reconstructing every other
        /// field.
        var retrievedSource: [String]

        init(segment: AssistantContext.SegmentItem, anchorSegmentID: String? = nil, retrievedSource: [String] = []) {
            self.segment = segment
            self.anchorSegmentID = anchorSegmentID
            self.retrievedSource = retrievedSource
        }
    }

    /// A recent statement whose subject and polarity disagree with a
    /// confirmed claim from an earlier meeting - see this file's doc
    /// comment, decision 3 and decision 4.
    struct ContradictionObservation: Equatable {
        let recentSegment: AssistantContext.SegmentItem
        let earlierClaimID: String
        let earlierClaimText: String
        let earlierClaimMeetingID: String?
        /// The words `ClaimExtraction.sharesSubject` matched on - carried
        /// along for the same reason `ClaimContradiction.sharedSubjectWords`
        /// is: so a person (or a test) can see why the pair was flagged,
        /// not just that it was.
        let sharedSubjectWords: Set<String>
        /// D-20 tier 1: the segment that caused this observation - always
        /// `recentSegment.segmentID`, the partial whose statement disagreed
        /// with `earlierClaimText`. See `QuestionObservation
        /// .anchorSegmentID`'s doc comment for why this is its own field.
        let anchorSegmentID: String?
        /// D-20 tier 2: see `QuestionObservation.retrievedSource`'s doc
        /// comment - identical role, attached the same way.
        var retrievedSource: [String]

        init(
            recentSegment: AssistantContext.SegmentItem,
            earlierClaimID: String,
            earlierClaimText: String,
            earlierClaimMeetingID: String?,
            sharedSubjectWords: Set<String>,
            anchorSegmentID: String? = nil,
            retrievedSource: [String] = []
        ) {
            self.recentSegment = recentSegment
            self.earlierClaimID = earlierClaimID
            self.earlierClaimText = earlierClaimText
            self.earlierClaimMeetingID = earlierClaimMeetingID
            self.sharedSubjectWords = sharedSubjectWords
            self.anchorSegmentID = anchorSegmentID
            self.retrievedSource = retrievedSource
        }
    }

    /// Tier 3/4 brain callout: a warm small model decides per candidate moment
    /// and writes a callout, and a big model optionally proposes an answer or question.
    struct BrainCallout: Equatable, Sendable {
        let anchorSegmentID: String?
        let kind: String
        var text: String
        var citations: [String]
        var isProposal: Bool

        init(
            anchorSegmentID: String?,
            kind: String,
            text: String,
            citations: [String] = [],
            isProposal: Bool = false
        ) {
            self.anchorSegmentID = anchorSegmentID
            self.kind = kind
            self.text = text
            self.citations = citations
            self.isProposal = isProposal
        }
    }

    let topic: TopicObservation?
    var unansweredQuestions: [QuestionObservation]
    var contradictions: [ContradictionObservation]
    var brainCallouts: [BrainCallout]

    init(
        topic: TopicObservation?,
        unansweredQuestions: [QuestionObservation],
        contradictions: [ContradictionObservation],
        brainCallouts: [BrainCallout] = []
    ) {
        self.topic = topic
        self.unansweredQuestions = unansweredQuestions
        self.contradictions = contradictions
        self.brainCallouts = brainCallouts
    }

    /// What `build(recentSpeech: [], rollingSummary: nil, earlierClaims: [])`
    /// returns - named so a test (or a caller with nothing yet) does not
    /// have to spell out all three empty fields itself.
    static let empty = AssistantObservations(topic: nil, unansweredQuestions: [], contradictions: [], brainCallouts: [])
}

/// Builds one `AssistantObservations` from inputs the caller already has -
/// no store is read here, no model is called, nothing is fetched. See
/// `AssistantObservations`'s own doc comment for the reasoning behind every
/// choice this makes.
enum AssistantObservationsBuilder {

    // MARK: - Choices (see this file's doc comment for why each one is here)

    /// How many recent segments must share a word before that word counts
    /// as "repeated" for the fallback topic. A choice, not a measurement:
    /// `2` means a word said by two different turns, not just one long
    /// turn using it twice - see decision 1.
    static let topicMinimumWordRepeatCount = 2

    /// How many of the most-repeated words make up the fallback topic's
    /// text. A choice, not a measurement: enough to read as a topic
    /// ("проєкт, дедлайн, бюджет") rather than one bare word, not so many
    /// it turns into a word cloud.
    static let topicMaximumWords = 5

    /// See `AssistantObservations`'s doc comment, decision 2, "within a
    /// window".
    static let questionAnswerWindowSegments = 6

    /// See `AssistantObservations`'s doc comment, decision 2,
    /// "substantive".
    static let substantiveMinimumWordCount = 3

    /// Assembles the whole bundle. Never throws and never blocks: every
    /// input is already in memory, and every derivation below is a plain
    /// synchronous read of it.
    ///
    /// - Parameters:
    ///   - recentSpeech: whatever the caller considers "recent" - trusted
    ///     as given, exactly the way `AssistantContextBuilder.build` trusts
    ///     its own `recentSegments` parameter.
    ///   - rollingSummary: `RollingSummary.latest`, or `nil`.
    ///   - earlierClaims: candidate claims for the contradiction check -
    ///     normally `KnowledgeStore.allClaims()` or similar. This function
    ///     does its own filtering to `.confirmed` and to meetings other
    ///     than the current one (decision 3 and 4); a caller does not have
    ///     to pre-filter, and pre-filtering incorrectly cannot produce a
    ///     wrong result here, only a slower one.
    static func build(
        recentSpeech: [MeetingSegment],
        rollingSummary: RollingSummary.Snapshot?,
        earlierClaims: [Claim],
        questionAnswerWindowSegments: Int = AssistantObservationsBuilder.questionAnswerWindowSegments,
        substantiveMinimumWordCount: Int = AssistantObservationsBuilder.substantiveMinimumWordCount,
        topicMinimumWordRepeatCount: Int = AssistantObservationsBuilder.topicMinimumWordRepeatCount,
        topicMaximumWords: Int = AssistantObservationsBuilder.topicMaximumWords
    ) -> AssistantObservations {
        let orderedSpeech = recentSpeech.sorted { $0.startMs < $1.startMs }

        let topic = buildTopic(
            orderedSpeech: orderedSpeech,
            rollingSummary: rollingSummary,
            minimumRepeatCount: topicMinimumWordRepeatCount,
            maximumWords: topicMaximumWords
        )

        let unansweredQuestions = buildUnansweredQuestions(
            orderedSpeech: orderedSpeech,
            windowSegments: questionAnswerWindowSegments,
            substantiveMinimumWordCount: substantiveMinimumWordCount
        )

        let contradictions = buildContradictions(orderedSpeech: orderedSpeech, earlierClaims: earlierClaims)

        return AssistantObservations(
            topic: topic,
            unansweredQuestions: unansweredQuestions,
            contradictions: contradictions,
            brainCallouts: []
        )
    }

    // MARK: - 1. Topic

    private static func buildTopic(
        orderedSpeech: [MeetingSegment],
        rollingSummary: RollingSummary.Snapshot?,
        minimumRepeatCount: Int,
        maximumWords: Int
    ) -> AssistantObservations.TopicObservation? {
        if let rollingSummary, !rollingSummary.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return AssistantObservations.TopicObservation(
                text: rollingSummary.text, source: .rollingSummary, contributingSegmentIDs: []
            )
        }

        guard !orderedSpeech.isEmpty else { return nil }

        var counts: [String: Int] = [:]
        var contributorsByWord: [String: [String]] = [:]
        for segment in orderedSpeech {
            for word in ClaimExtraction.subjectKey(for: segment.displayText) {
                counts[word, default: 0] += 1
                contributorsByWord[word, default: []].append(segment.segmentID)
            }
        }

        // Ties broken alphabetically, not by insertion order - `counts` is
        // a `Dictionary`, whose iteration order is not something this file
        // may depend on for a result that has to be the same every time it
        // is asked.
        let ranked = counts
            .filter { $0.value >= minimumRepeatCount }
            .sorted { lhs, rhs in
                lhs.value != rhs.value ? lhs.value > rhs.value : lhs.key < rhs.key
            }
        let topWords = ranked.prefix(maximumWords).map(\.key)
        guard !topWords.isEmpty else { return nil }

        let contributingSegmentIDs = Set(topWords.flatMap { contributorsByWord[$0] ?? [] })
        let orderedContributingSegmentIDs = orderedSpeech
            .map(\.segmentID)
            .filter { contributingSegmentIDs.contains($0) }

        return AssistantObservations.TopicObservation(
            text: topWords.joined(separator: ", "),
            source: .repeatedWords,
            contributingSegmentIDs: orderedContributingSegmentIDs,
            anchorSegmentID: orderedContributingSegmentIDs.last
        )
    }

    // MARK: - 2. Unanswered questions

    private static func isQuestion(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?")
    }

    private static func isSubstantive(_ text: String, minimumWordCount: Int) -> Bool {
        text.split(whereSeparator: { $0.isWhitespace }).count >= minimumWordCount
    }

    private static func buildUnansweredQuestions(
        orderedSpeech: [MeetingSegment],
        windowSegments: Int,
        substantiveMinimumWordCount: Int
    ) -> [AssistantObservations.QuestionObservation] {
        var result: [AssistantObservations.QuestionObservation] = []
        for (index, segment) in orderedSpeech.enumerated() {
            guard isQuestion(segment.displayText) else { continue }

            let windowEnd = min(orderedSpeech.count, index + 1 + windowSegments)
            let window = orderedSpeech[(index + 1)..<windowEnd]
            let answered = window.contains { candidate in
                candidate.speakerID != segment.speakerID
                    && isSubstantive(candidate.displayText, minimumWordCount: substantiveMinimumWordCount)
            }
            guard !answered else { continue }

            result.append(AssistantObservations.QuestionObservation(
                segment: AssistantContext.SegmentItem(segment),
                anchorSegmentID: segment.segmentID
            ))
        }
        return result
    }

    // MARK: - 3. Contradictions against earlier confirmed claims

    /// Mirrors `AssistantContextBuilder.build`'s own derivation of "the
    /// current meeting" exactly (whichever meeting id belongs to the
    /// recent segment with the latest `startMs`) - duplicated rather than
    /// reached into, since `AssistantContext.swift` may be called but not
    /// edited for this task, and that logic is inline there rather than a
    /// callable helper.
    private static func currentMeetingID(of orderedSpeech: [MeetingSegment]) -> String? {
        orderedSpeech.last?.meetingID
    }

    private static func buildContradictions(
        orderedSpeech: [MeetingSegment],
        earlierClaims: [Claim]
    ) -> [AssistantObservations.ContradictionObservation] {
        let currentMeeting = currentMeetingID(of: orderedSpeech)
        let earlierConfirmed = earlierClaims.filter { $0.status == .confirmed && $0.meetingID != currentMeeting }
        guard !earlierConfirmed.isEmpty else { return [] }

        var result: [AssistantObservations.ContradictionObservation] = []
        for segment in orderedSpeech where !isQuestion(segment.displayText) {
            let segmentSubject = ClaimExtraction.subjectKey(for: segment.displayText)
            guard !segmentSubject.isEmpty else { continue }
            let segmentPolarity = ClaimExtraction.polarity(of: segment.displayText)

            for claim in earlierConfirmed {
                let claimSubject = ClaimExtraction.subjectKey(for: claim.text)
                guard ClaimExtraction.sharesSubject(segmentSubject, claimSubject) else { continue }
                guard segmentPolarity != ClaimExtraction.polarity(of: claim.text) else { continue }

                result.append(AssistantObservations.ContradictionObservation(
                    recentSegment: AssistantContext.SegmentItem(segment),
                    earlierClaimID: claim.id,
                    earlierClaimText: claim.text,
                    earlierClaimMeetingID: claim.meetingID,
                    sharedSubjectWords: segmentSubject.intersection(claimSubject),
                    anchorSegmentID: segment.segmentID
                ))
            }
        }
        return result
    }
}
