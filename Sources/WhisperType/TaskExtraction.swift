import Foundation

/// The narrow surface `TaskExtraction` needs from a model: one prompt in,
/// one answer out - identical in shape to `ClaimExtraction`'s
/// `ClaimProposing`, but its own protocol so this file does not need to
/// depend on `ClaimExtraction.swift` to get it. `TextCorrector` already has
/// exactly this method, so it conforms for free; a test hands
/// `TaskExtraction` a fake instead, exactly the way `ClaimExtraction` tests
/// do, so no test here ever reaches Ollama.
protocol TaskProposing {
    func ask(_ prompt: String, timeout: TimeInterval) async throws -> String
}

extension TextCorrector: TaskProposing {}

/// Reads a meeting's segments and proposes `KnowledgeTask`s - it never
/// assigns one to anyone by guessing.
///
/// Everything this produces enters `.open`, because `KnowledgeTask.init`
/// starts there and nothing here ever calls `complete()`/`drop()`. Four
/// rules keep a proposal honest before it ever reaches the store, the same
/// shape `ClaimExtraction` already follows for claims:
///
/// - A proposal without at least one segment id that actually exists in the
///   transcript handed in is discarded, not stored - the model does not get
///   to decide that a task needs no source (see `extractTasks`).
/// - The owner is set only when every cited segment's linked voice agrees
///   on one person who is actually in `people` (normally
///   `KnowledgeStore.people(inMeeting:)`) - never a name the model typed
///   into the JSON. A task said by a voice nobody has linked yet, or by two
///   different voices at once, gets no owner.
/// - `dueAt` is set only when the model quoted a date phrase it actually
///   heard, and only when this type can resolve that phrase deterministically
///   against the meeting's own date (see `resolveDueDate`) - never a
///   relative date computed by the model itself, which is exactly how
///   "next Friday" gets invented from nothing.
/// - Re-running extraction on the same meeting does not double the tasks:
///   a proposal whose normalized text already matches an existing task
///   (normally `KnowledgeStore.tasks(forMeeting:)`) is dropped, the same
///   dedup `ClaimExtraction.normalizedForDedup` performs for claims.
struct TaskExtraction {
    private let model: TaskProposing

    init(model: TaskProposing) {
        self.model = model
    }

    /// Proposes tasks for one meeting's segments, discarding anything
    /// uncitable and anything that duplicates `existingTasks` (normally
    /// `KnowledgeStore.tasks(forMeeting:)` - the caller passes it in rather
    /// than this type reaching into a store, so `TaskExtraction` stays
    /// storage-agnostic and easy to test with a plain array, exactly like
    /// `ClaimExtraction.extractClaims`).
    ///
    /// `people` is who this meeting's roster actually is - normally
    /// `KnowledgeStore.people(inMeeting:)` - and is the only source an
    /// owner can be matched from; a diarizer label with no linked voice, or
    /// a voice not in this list, never produces a guessed owner.
    ///
    /// `meetingDate` anchors any weekday the transcript names ("due
    /// Friday") to a real calendar date - see `resolveDueDate`.
    ///
    /// Returns `[]` without calling the model when `segments` is empty -
    /// there is nothing to extract from and nothing to cite even if the
    /// model invented something.
    func extractTasks(
        meetingID: String,
        meetingDate: Date,
        segments: [MeetingSegment],
        people: [Person],
        existingTasks: [KnowledgeTask] = [],
        timeout: TimeInterval = 180
    ) async throws -> [KnowledgeTask] {
        guard !segments.isEmpty else { return [] }

        let knownSegmentIDs = Set(segments.map(\.segmentID))
        let segmentsByID = Dictionary(segments.map { ($0.segmentID, $0) }, uniquingKeysWith: { first, _ in first })
        let existingNormalized = Set(existingTasks.map { Self.normalizedForDedup($0.text) })

        let raw = try await model.ask(Self.prompt(for: segments), timeout: timeout)
        let proposals = Self.parseProposals(from: raw)

        var seenThisPass = Set<String>()
        var result: [KnowledgeTask] = []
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

            // An owner only when every cited segment's linked voice agrees
            // on a single person who is actually in this meeting's roster -
            // a task stitched together from two different voices, or from
            // a voice nobody has named yet, names nobody.
            let voiceIDs = Set(citableSegmentIDs.compactMap { segmentsByID[$0]?.profileID })
            let ownerPersonID: String?
            if voiceIDs.count == 1, let voiceID = voiceIDs.first {
                ownerPersonID = people.first { $0.speakerIDs.contains(voiceID) }?.id
            } else {
                ownerPersonID = nil
            }

            let dueAt = proposal.due.flatMap { Self.resolveDueDate($0, relativeTo: meetingDate) }

            let task = KnowledgeTask(
                text: trimmedText,
                ownerPersonID: ownerPersonID,
                dueAt: dueAt,
                sourceSegmentIDs: citableSegmentIDs
            )
            result.append(task)
        }
        return result
    }

    // MARK: - Deriving a task from a claim

    /// Turns an existing claim - normally a confirmed commitment such as
    /// "Іван обіцяв надіслати звіт до пʼятниці" - into a task that carries
    /// `sourceClaimID` pointing back at it, instead of re-deriving a
    /// citation from raw speech. This is the one path by which a task's
    /// `sourceClaimID` is ever set; `extractTasks` above, reading straight
    /// from segments, never sets it.
    ///
    /// Refuses (`nil`) a claim with no `segmentIDs` - a claim that cites
    /// only a document chunk has nothing `KnowledgeTask.sourceSegmentIDs`
    /// could hold, and a task with no citable segments is exactly what
    /// `extractTasks` already refuses to create, so this stays consistent
    /// with that rule rather than being a second, looser door into the
    /// same table.
    static func proposeTask(
        fromClaim claim: Claim,
        ownerPersonID: String? = nil,
        dueAt: Date? = nil,
        text: String? = nil
    ) -> KnowledgeTask? {
        guard !claim.segmentIDs.isEmpty else { return nil }
        return KnowledgeTask(
            text: text ?? claim.text,
            ownerPersonID: ownerPersonID ?? claim.personID,
            dueAt: dueAt,
            sourceClaimID: claim.id,
            sourceSegmentIDs: claim.segmentIDs
        )
    }

    // MARK: - Prompt

    private static func prompt(for segments: [MeetingSegment]) -> String {
        let transcript = segments
            .map { "[\($0.segmentID)] \($0.speakerID): \($0.displayText)" }
            .joined(separator: "\n")

        return """
        You read a meeting transcript and propose action items - things \
        someone committed to do, was assigned, or agreed to follow up on. \
        You do not summarize, you do not infer beyond what was said, and \
        you do not answer or continue the conversation.

        Every line is tagged with its segment id in brackets, like \
        [abc-123]. For every task, list every segment id it came from. A \
        task you cannot trace to at least one real id from this transcript \
        will be discarded rather than stored, so never invent an id and \
        never omit the ones that support it.

        Only propose something that is an actual commitment or assignment -
        skip questions, small talk, and anything you are not confident was \
        actually said.

        Do not name who owns a task and do not compute a calendar date \
        yourself. If, and only if, a due date was actually spoken, quote \
        the exact words used for it verbatim in "due" - a weekday name \
        ("пʼятницю", "Friday") or an explicit date as said ("10 вересня"). \
        Omit "due" entirely when no date was said; never guess one.

        Respond with a JSON array and nothing else, in exactly this shape:
        [{"text": "...", "segment_ids": ["abc-123"], "due": "пʼятницю"}]

        An empty array `[]` is a correct answer when the transcript \
        contains no action items.

        Transcript:
        \(transcript)
        """
    }

    // MARK: - Parsing the model's answer

    private struct RawProposal: Decodable {
        let text: String
        let segmentIDs: [String]
        let due: String?

        enum CodingKeys: String, CodingKey {
            case text
            case segmentIDs = "segment_ids"
            case due
        }
    }

    /// Pulls the JSON array out of whatever the model actually returned -
    /// see `ClaimExtraction.parseProposals` for why: a local model asked for
    /// "JSON and nothing else" still sometimes wraps it in a code fence or a
    /// sentence. Anything that still fails to decode comes back as `[]`: an
    /// unparsable answer proposes nothing, it does not throw and it does
    /// not guess.
    private static func parseProposals(from raw: String) -> [RawProposal] {
        guard let start = raw.firstIndex(of: "["), let end = raw.lastIndex(of: "]"), start < end else { return [] }
        guard let data = String(raw[start...end]).data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([RawProposal].self, from: data)) ?? []
    }

    // MARK: - Deduplication

    /// Lowercased, whitespace-collapsed, trailing-punctuation-stripped text
    /// - identical rule to `ClaimExtraction.normalizedForDedup`, and the
    /// same limits: it catches exact restatement, not a task reworded to
    /// say the same thing differently.
    static func normalizedForDedup(_ text: String) -> String {
        let lowered = text.lowercased()
        let collapsed = lowered.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return collapsed.trimmingCharacters(in: CharacterSet(charactersIn: ".!?,;:…"))
    }

    // MARK: - Resolving a spoken date

    private static let utcCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        return calendar
    }()

    /// Weekday names this type recognises, in English, Ukrainian and
    /// Russian - the languages `LanguageProfile` already treats as
    /// first-class (see `CLAUDE.md`). Not exhaustive: Ukrainian and Russian
    /// inflect a weekday differently depending on the preposition ("у
    /// пʼятницю" vs "до пʼятниці"), and only the forms actually seen in
    /// manual samples are listed here. Missing a form only ever costs a
    /// `dueAt` that stays `nil` - the safe direction, never a wrong date.
    private static let weekdayNames: [Int: Set<String>] = [
        1: ["sunday", "неділю", "неділі", "неділя", "воскресенье"],
        2: ["monday", "понеділок", "понеділка", "понедельник"],
        3: ["tuesday", "вівторок", "вівторка", "вторник"],
        4: ["wednesday", "середу", "середа", "середи", "среда", "среду"],
        5: ["thursday", "четвер", "четверга", "четверг"],
        6: ["friday", "пʼятницю", "п'ятницю", "пʼятниця", "п'ятниця", "пʼятниці", "п'ятниці", "пятница", "пятницу"],
        7: ["saturday", "суботу", "субота", "суботи", "суббота", "субботу"]
    ]

    /// Resolves a verbatim spoken date phrase against `meetingDate` -
    /// deterministically, never by asking a model to do date arithmetic,
    /// because that is exactly how "next Friday" gets invented rather than
    /// computed. Two forms are recognised:
    ///
    /// - An explicit `yyyy-MM-dd` string, for the case where the transcript
    ///   named a specific calendar date and the model transcribed it into
    ///   that literal shape.
    /// - A bare weekday name (`weekdayNames`), resolved to the nearest date
    ///   on or after `meetingDate` that actually falls on that weekday - if
    ///   `meetingDate` itself is a Friday and the phrase is "Friday", that
    ///   is today; the model is never asked to do this arithmetic itself.
    ///
    /// Anything else - "next week", "soon", an unrecognised word - resolves
    /// to `nil` rather than a guess.
    ///
    /// `calendar` defaults to UTC rather than the system's local calendar
    /// on purpose: which weekday a meeting's timestamp falls on must not
    /// depend on which machine (or which timezone) resolves it.
    static func resolveDueDate(_ phrase: String, relativeTo meetingDate: Date, calendar: Calendar = utcCalendar) -> Date? {
        let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let isoDayFormatter: DateFormatter = {
            let formatter = DateFormatter()
            formatter.calendar = calendar
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "UTC")
            formatter.dateFormat = "yyyy-MM-dd"
            return formatter
        }()
        if let explicit = isoDayFormatter.date(from: trimmed) {
            return explicit
        }

        let lowered = trimmed.lowercased()
        guard let targetWeekday = weekdayNames.first(where: { $0.value.contains(lowered) })?.key else { return nil }

        var cursor = calendar.startOfDay(for: meetingDate)
        for _ in 0..<7 {
            if calendar.component(.weekday, from: cursor) == targetWeekday {
                return cursor
            }
            guard let next = calendar.date(byAdding: .day, value: 1, to: cursor) else { return nil }
            cursor = next
        }
        return nil
    }
}
