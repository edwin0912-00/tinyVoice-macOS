import Foundation

/// The narrow surface `ClaimExtraction` needs from a model: one prompt in,
/// one answer out - identical in shape to `MeetingCoordinator`'s
/// `MeetingSummarizing`, but its own protocol so this file does not need to
/// depend on `MeetingCoordinator.swift` to get it. `TextCorrector` already
/// has exactly this method, so it conforms for free; a test hands
/// `ClaimExtraction` a fake instead, exactly the way `MeetingCoordinator`
/// tests do, so no test here ever reaches Ollama.
protocol ClaimProposing {
    func ask(_ prompt: String, timeout: TimeInterval) async throws -> String
}

extension TextCorrector: ClaimProposing {}

/// Reads a meeting's segments and proposes `Claim`s - it never asserts one.
///
/// Everything this type produces comes back `.proposed`; there is no path
/// from here to `.confirmed` because `Claim.init` cannot construct anything
/// else and `KnowledgeStore.confirmClaim` is the only thing that moves a
/// claim past `.proposed`. Three rules keep a proposal honest before it ever
/// reaches the store:
///
/// - A proposal without at least one segment id that actually exists in the
///   transcript handed in is discarded, not stored - the model does not get
///   to decide that a claim needs no source (see `extractClaims`).
/// - `confidence` is whatever the model gave, or `nil` - never a default,
///   the same rule `MeetingSegment.sttConfidence` already follows.
/// - Re-running extraction on the same meeting does not double the claims:
///   a proposal whose normalized text already matches an existing claim for
///   that meeting (or another proposal from the same pass) is dropped. See
///   `normalizedForDedup` for exactly what "matches" means and what it
///   therefore misses - a claim reworded to say the same thing differently
///   is not caught, and is meant to be handled by a person via
///   `KnowledgeStore.supersedeClaim`, not silently merged here.
struct ClaimExtraction {
    private let model: ClaimProposing

    init(model: ClaimProposing) {
        self.model = model
    }

    /// Proposes claims for one meeting's segments, discarding anything
    /// uncitable and anything that duplicates `existingClaims` (normally
    /// `KnowledgeStore.allClaims()` filtered to this meeting - the caller
    /// passes it in rather than this type reaching into a store, so
    /// `ClaimExtraction` stays storage-agnostic and easy to test with a
    /// plain array).
    ///
    /// Returns `[]` without calling the model when `segments` is empty -
    /// there is nothing to extract from and nothing to cite even if the
    /// model invented something.
    func extractClaims(
        meetingID: String,
        segments: [MeetingSegment],
        existingClaims: [Claim] = [],
        timeout: TimeInterval = 180
    ) async throws -> [Claim] {
        guard !segments.isEmpty else { return [] }

        let knownSegmentIDs = Set(segments.map(\.segmentID))
        let segmentsByID = Dictionary(segments.map { ($0.segmentID, $0) }, uniquingKeysWith: { first, _ in first })
        let existingNormalized = Set(
            existingClaims
                .filter { $0.meetingID == meetingID }
                .map { Self.normalizedForDedup($0.text) }
        )

        let raw = try await model.ask(Self.prompt(for: segments), timeout: timeout)
        let proposals = Self.parseProposals(from: raw)

        var seenThisPass = Set<String>()
        var result: [Claim] = []
        for proposal in proposals {
            // Discarded, not stored: only segment ids that actually exist
            // in this meeting's transcript count as citable. A hallucinated
            // id is the same as no id.
            let citableSegmentIDs = proposal.segmentIDs.filter { knownSegmentIDs.contains($0) }
            guard !citableSegmentIDs.isEmpty else { continue }

            let trimmedText = proposal.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedText.isEmpty else { continue }

            let normalized = Self.normalizedForDedup(trimmedText)
            guard !existingNormalized.contains(normalized), !seenThisPass.contains(normalized) else { continue }
            seenThisPass.insert(normalized)

            // Attributed to a single speaker only when every cited segment
            // agrees on who said it - a claim stitched together from two
            // different speakers' segments names neither.
            let speakers = Set(citableSegmentIDs.compactMap { segmentsByID[$0]?.speakerID })
            let speakerID = speakers.count == 1 ? speakers.first : nil

            guard let claim = Claim(
                text: trimmedText,
                meetingID: meetingID,
                segmentIDs: citableSegmentIDs,
                speakerID: speakerID,
                confidence: proposal.confidence
            ) else { continue }

            result.append(claim)
        }
        return result
    }

    // MARK: - Prompt

    private static func prompt(for segments: [MeetingSegment]) -> String {
        let transcript = segments
            .map { "[\($0.segmentID)] \($0.speakerID): \($0.displayText)" }
            .joined(separator: "\n")

        return """
        You read a meeting transcript and propose factual claims - statements \
        of fact or commitment someone actually made. You do not summarize, \
        you do not infer beyond what was said, and you do not answer or \
        continue the conversation.

        Every line is tagged with its segment id in brackets, like \
        [abc-123]. For every claim, list every segment id it came from. A \
        claim you cannot trace to at least one real id from this transcript \
        will be discarded rather than stored, so never invent an id and \
        never omit the ones that support the claim.

        Only propose a statement that is a fact or a commitment - something \
        that happened, was decided, or was promised. Skip questions, small \
        talk, and anything you are not confident was actually said.

        Give "confidence" (0 to 1) only when you are genuinely unsure of the \
        claim; omit the field entirely when you have no reason to doubt it. \
        Never invent a number just to fill the field.

        Respond with a JSON array and nothing else, in exactly this shape:
        [{"text": "...", "segment_ids": ["abc-123"], "confidence": 0.8}]

        An empty array `[]` is a correct answer when the transcript contains \
        no claims.

        Transcript:
        \(transcript)
        """
    }

    // MARK: - Parsing the model's answer

    private struct RawProposal: Decodable {
        let text: String
        let segmentIDs: [String]
        let confidence: Double?

        enum CodingKeys: String, CodingKey {
            case text
            case segmentIDs = "segment_ids"
            case confidence
        }
    }

    /// Pulls the JSON array out of whatever the model actually returned -
    /// a local model asked for "JSON and nothing else" still sometimes
    /// wraps it in a code fence or a sentence, so this takes the substring
    /// between the first `[` and the last `]` rather than requiring the
    /// whole response to be valid JSON on its own. Anything that still
    /// fails to decode comes back as `[]`: an unparsable answer proposes
    /// nothing, it does not throw and it does not guess.
    private static func parseProposals(from raw: String) -> [RawProposal] {
        guard let start = raw.firstIndex(of: "["), let end = raw.lastIndex(of: "]"), start < end else { return [] }
        guard let data = String(raw[start...end]).data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([RawProposal].self, from: data)) ?? []
    }

    // MARK: - Deduplication

    /// Lowercased, whitespace-collapsed, trailing-punctuation-stripped text
    /// - two proposals with the same normalized text are treated as the
    /// same claim said twice, whether that is a second extraction pass over
    /// unchanged segments or the model repeating itself within one pass.
    /// This is deliberately shallow: it catches exact restatement and
    /// nothing cleverer, so a claim reworded to say the same thing in
    /// different words is not caught here - that is a person's call via
    /// `KnowledgeStore.supersedeClaim`, not something this type should
    /// guess at.
    static func normalizedForDedup(_ text: String) -> String {
        let lowered = text.lowercased()
        let collapsed = lowered.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return collapsed.trimmingCharacters(in: CharacterSet(charactersIn: ".!?,;:…"))
    }

    // MARK: - Contradiction signal (cheap, local, no model call)

    /// How many words two claims' `subjectKey`s must share before
    /// `KnowledgeStore.contradictions()` treats them as being about the
    /// same thing. `1` was tried first and flagged claims that shared only
    /// one incidental word (e.g. both mentioning "проєкт"); `2` cut that
    /// down to almost nothing in a 40-claim manual sample while still
    /// catching genuine restatements, which is the trade this heuristic is
    /// meant to make - false negatives are acceptable, false positives are
    /// not.
    static let minimumSharedSubjectWords = 2

    /// How much of the two claims' subject has to be the SAME subject.
    ///
    /// Measured, not chosen. "Two shared words plus opposite polarity" was run
    /// over 24,090 pairs of real sentences from this machine's dictation log:
    /// it flagged 56, and not one of them was a contradiction - they were
    /// sentences that happened to share two words while one of them contained
    /// "не" attached to something else entirely. A feature that is wrong every
    /// time it speaks teaches a person to stop looking at it, which is worse
    /// than one that says nothing.
    ///
    /// Requiring the subjects to genuinely overlap - Jaccard, not a raw count -
    /// flagged zero of those 24,090. Recall is the open question: there is no
    /// corpus of real contradicting claims to measure it against, so what is
    /// known is that it does not cry wolf, and what is not known is how often
    /// it stays silent when it should not.
    static let minimumSubjectOverlap = 0.6

    /// Below this a claim is too short for its subject to mean anything.
    static let minimumSubjectWords = 3

    /// Whether two claims are about the same thing closely enough that
    /// disagreeing about it is worth a person's attention.
    static func sharesSubject(_ a: Set<String>, _ b: Set<String>) -> Bool {
        guard a.count >= minimumSubjectWords, b.count >= minimumSubjectWords else { return false }
        let union = a.union(b).count
        guard union > 0 else { return false }
        return Double(a.intersection(b).count) / Double(union) >= minimumSubjectOverlap
    }

    /// Short, common words that would otherwise pollute `subjectKey` with
    /// false overlap - not an exhaustive stopword list, just the ones that
    /// showed up in manual samples of real dictation across the languages
    /// this app already treats as first-class (see `LanguageProfile` in
    /// `CLAUDE.md`). Missing one only ever makes the "same subject" signal
    /// slightly noisier, never wrong in the unsafe direction, because a
    /// stray shared stopword still needs `minimumSharedSubjectWords` of
    /// them to matter.
    private static let subjectStopwords: Set<String> = [
        "буде", "були", "цього", "після", "разом", "треба", "можна",
        "точно", "дуже", "тому", "коли", "щось", "також", "просто",
        "зараз", "чтобы", "этого", "после", "вместе", "нужно", "можно",
        "точно", "очень", "тогда", "когда", "сейчас", "просто", "also",
        "about", "which", "their", "there", "would", "should", "could",
        "really", "going", "think", "still", "maybe", "again"
    ]

    /// The significant words in `text`: lowercased, split on anything that
    /// is not a letter or digit, filtered to length 4+ (which already
    /// drops most pronouns and particles in Ukrainian, Russian and
    /// English without needing a per-language rule) and to
    /// `subjectStopwords`. Two claims are "about the same subject" when
    /// this set overlaps by at least `minimumSharedSubjectWords` - sharing
    /// one word is treated as noise, not a match.
    static func subjectKey(for text: String) -> Set<String> {
        let words = text
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 4 && !subjectStopwords.contains($0) }
        return Set(words)
    }

    /// Explicit negation cue words, checked as whole tokens, plus a raw
    /// substring check for the English contractions splitting on
    /// non-letters would otherwise break ("won't" -> "won" + "t"). This is
    /// a keyword heuristic, not a parse: a claim that means the opposite
    /// without one of these words - irony, "unlikely to ship", a double
    /// negative - reads as affirmative and produces a false negative on the
    /// contradiction check. That is the accepted trade, the same one
    /// `subjectKey` makes: missing a contradiction is silent, flagging one
    /// that is not there teaches a person to ignore the feature.
    private static let negationCues: Set<String> = [
        "не", "нема", "немає", "ніколи", "нельзя", "нет", "никогда", "не буде",
        "not", "never", "no", "nobody", "nothing"
    ]

    static func polarity(of text: String) -> ClaimPolarity {
        let lowered = text.lowercased()
        if lowered.contains("n't") || lowered.contains("cannot") {
            return .negated
        }
        let words = lowered
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        return words.contains(where: negationCues.contains) ? .negated : .affirmative
    }
}
