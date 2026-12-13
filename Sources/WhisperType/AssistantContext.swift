import Foundation

/// C1: the context a later answer (C3) would read, assembled and bounded -
/// never the answer itself. This file calls no language model, renders no
/// UI and writes nothing; it only pools what already exists into one
/// value with a fixed size and a known shape, so C3 can be handed
/// something it never has to re-derive.
///
/// ## Every item carries where it came from
///
/// A recent segment is shown with its meeting id, segment id, speaker and
/// start time (`AssistantContext.SegmentItem`, straight off
/// `MeetingSegment`); a task with its id and its own recorded source
/// (`KnowledgeTask.sourceClaimID` / `.sourceSegmentIDs`); a document chunk
/// with the document's title and the chunk's ordinal
/// (`UnifiedSearch.Citation.documentTitle` / `.chunkOrdinal`, exactly as
/// that type already carries them). A claim carries its own id
/// (`UnifiedSearch.Citation.claimID`, `hit.id` from the search that found
/// it - see `UnifiedSearch.swift`'s claim-hit construction) and the full
/// list of segments it cites (`Citation.segmentIDs`, `claim.segmentIDs` in
/// full, not just the first) - `AssistantContext.ClaimItem` carries both
/// straight through in `init(hit:)` below.
///
/// ## One budget, spent in a fixed order, unspent share flows down only
///
/// The bundle has one character budget (default 6000, settable), divided
/// into shares reserved for each section and filled in this order:
///
/// | order | section | share |
/// |---|---|---|
/// | 1 | pinned opening context | 5% |
/// | 2 | recent segments | 30% |
/// | 3 | rolling summary | 15% |
/// | 4 | open tasks and past commitments | 15% |
/// | 5 | retrieved claims | 20% |
/// | 6 | retrieved document chunks | 15% |
///
/// The pinned note goes first because it is what the user themselves said
/// the call is about - hand-written and tiny, it should never lose to
/// anything else. Recent speech goes next because it is what is being
/// asked about right now. The rolling summary follows because it is the
/// compression of everything the recent window already dropped. Tasks and
/// claims are the highest value per character this app can produce, so
/// they outrank the last section, document chunks: the longest text for
/// the lowest value per character, spent only with whatever nothing else
/// wanted.
///
/// A section that does not spend its whole share hands the remainder to
/// the sections **after** it, never before - `AssistantContextBuilder`
/// runs the six sections in exactly this order, threading one `carry`
/// value forward and only forward, so a 4000-character pinned note can
/// never eat the transcript budget even though it is filled first, and an
/// empty pinned note and an empty summary measurably widen the room left
/// for claims and chunks. This is proved, not just implemented that way -
/// see `AssistantContextTests`.
///
/// ## Truncation drops whole items, never a partial one
///
/// Every list section keeps items from the high-value end and drops from
/// the low-value end until what remains fits its share: for recent
/// segments that is the oldest; for anything ranked (retrieved claims,
/// retrieved document chunks) that is the lowest-scored. Each section
/// records `droppedCount`, so a later answer can say "and 4 more" instead
/// of silently implying it saw everything. The pinned note and the
/// rolling summary are the one exception, because they are single blobs
/// of text rather than lists: instead of being dropped outright when they
/// do not fit, they are cut down to their share, and `TextBlob.wasCut`
/// makes that visible in the value itself rather than a silent shortening
/// nobody downstream can detect.
///
/// ## Retrieval: queried by recent speech, time-boxed, never hangs the build
///
/// The query handed to search is built only from the tail of the live
/// conversation (`AssistantContextBuilder.buildRetrievalQuery`, capped at
/// `retrievalQuerySegmentCap` segments) - never from the summary, the
/// pinned note or the project name, because those were not just said and
/// a retrieval "about" them would be answering a question nobody asked.
/// With no recent segments there is nothing to build a query from, so no
/// retrieval runs at all - not a fallback query, an absence.
///
/// A `UnifiedSearch.search` call also returns `.dictation` and
/// `.meetingSegment` hits alongside `.claim` and `.documentChunk` ones.
/// This builder keeps only the latter two: the recent-segments section
/// already covers the live meeting's own speech (returning it again under
/// "retrieved claims" would show the same words twice under two labels),
/// and a past, unrelated dictation has no section in this bundle to
/// honestly belong to - C1's shape has exactly the categories the brief
/// named, not a catch-all "other search hits" bucket.
///
/// Retrieval is time-boxed (default 2s, settable). On timeout the claims
/// and document-chunk sections come back absent with
/// `retrievalUnavailableReason` recorded, while the transcript, summary,
/// tasks, person and project are still present - a hung search must never
/// hang `build()`. See `AssistantContextBuilder.timeBoxedRetrieve` for how
/// that is made true structurally, the same way
/// `RollingSummary.maybeRefresh` fires its own model call as a
/// free-floating `Task` rather than one a caller ever waits on.
///
/// ## Read-only, model-free, by construction
///
/// Nothing in this file writes to `KnowledgeStore`, calls
/// `RollingSummaryProposing` or any other model, or mutates an input.
/// `AssistantContextBuilder`'s injected `AssistantRetrieving` and
/// `AssistantKnowledgeReading` protocols name only read methods, so there
/// is nothing a conforming fake or a conforming real store could be asked
/// to do here that writes anything - `AssistantContextTests
/// .testNothingIsWritten` proves this operationally against a real
/// `KnowledgeStore` on a scratch database, the same way
/// `RollingSummaryTests.testNothingReachesMeetingStore` proves it for
/// `RollingSummary`.
struct AssistantContext: Equatable {

    /// A recent segment of the conversation - straight off `MeetingSegment`,
    /// never resolved to a `Person`: `CLAUDE.md`'s own rule is that a
    /// segment stores a speaker id, never a name, and this file has no
    /// reason to do what that rule was written to prevent.
    struct SegmentItem: Equatable {
        let meetingID: String
        let segmentID: String
        let speaker: String
        let startMs: Int
        let text: String
    }

    /// A retrieved claim. `claimID` and `segmentIDs` are carried straight
    /// through from `UnifiedSearch.Citation` - see this file's own doc
    /// comment, "Every item carries where it came from". `claimID` is
    /// `nil` only if this were ever built from a non-`.claim` hit, which
    /// `AssistantContextBuilder.build` never does (it appends to
    /// `retrievedClaims` only inside `case .claim`).
    struct ClaimItem: Equatable {
        let text: String
        let claimID: String?
        let segmentIDs: [String]
        let meetingID: String?
        let speaker: String?
        let score: Double
    }

    /// A retrieved document chunk.
    struct DocumentChunkItem: Equatable {
        let text: String
        let documentTitle: String
        let chunkOrdinal: Int
        let score: Double
    }

    /// An open task or a past commitment carried forward from an earlier
    /// meeting - `taskID` and the task's own recorded source, never a
    /// resolved provenance lookup: see `AssistantContextBuilder`'s doc
    /// comment on why this section never calls `taskProvenance(_:)`.
    struct TaskItem: Equatable {
        let text: String
        let taskID: String
        let ownerPersonID: String?
        let sourceClaimID: String?
        let sourceSegmentIDs: [String]
    }

    /// A bounded list section: what survived the budget, and how many
    /// sibling items did not - see this file's "Truncation" doc comment.
    struct Section<Item: Equatable>: Equatable {
        let items: [Item]
        let droppedCount: Int

        static var empty: Section<Item> { Section(items: [], droppedCount: 0) }
        var isEmpty: Bool { items.isEmpty }
    }

    /// A single blob of text (the pinned note, the rolling summary) that
    /// may have been cut to fit its share - `wasCut` and
    /// `originalLength` make that visible rather than silent. See this
    /// file's "Truncation" doc comment for why blobs are cut and every
    /// other section's items are dropped whole instead.
    struct TextBlob: Equatable {
        let text: String
        let wasCut: Bool
        let originalLength: Int
    }

    /// The user's own hand-written note on what this call is about -
    /// `nil` when nobody pinned one, never an empty string standing in
    /// for that. See decision 3 in this file's doc comment: an absent
    /// section, not a placeholder.
    let pinnedNote: TextBlob?
    let recentSegments: Section<SegmentItem>
    /// The live, running summary `RollingSummary` produced so far - `nil`
    /// when no meeting is in progress or none has been generated yet.
    let rollingSummary: TextBlob?
    let openTasks: Section<TaskItem>
    let retrievedClaims: Section<ClaimItem>
    let retrievedDocumentChunks: Section<DocumentChunkItem>
    /// Small, fixed-size headers supplied by the caller, not derived here
    /// and not budgeted - see this file's "One budget" doc comment for
    /// why they sit outside the six reserved shares.
    let personInView: Person?
    let projectInView: Project?
    /// Why the retrieved sections came back empty for a reason worth
    /// telling a later answer about - "no recent speech to build a query
    /// from", "no retriever configured", or a timeout message. `nil`
    /// whenever retrieval ran and returned (including returning zero
    /// matches, which is not a failure and needs no explanation).
    let retrievalUnavailableReason: String?
}

// MARK: - Item construction from source types

extension AssistantContext.SegmentItem {
    init(_ segment: MeetingSegment) {
        self.init(
            meetingID: segment.meetingID,
            segmentID: segment.segmentID,
            speaker: segment.speakerID,
            startMs: segment.startMs,
            text: segment.displayText
        )
    }
}

extension AssistantContext.TaskItem {
    init(_ task: KnowledgeTask) {
        self.init(
            text: task.text,
            taskID: task.id,
            ownerPersonID: task.ownerPersonID,
            sourceClaimID: task.sourceClaimID,
            sourceSegmentIDs: task.sourceSegmentIDs
        )
    }
}

extension AssistantContext.ClaimItem {
    init(hit: UnifiedSearch.UnifiedHit) {
        self.init(
            text: hit.text,
            claimID: hit.citation.claimID,
            segmentIDs: hit.citation.segmentIDs,
            meetingID: hit.citation.meetingID,
            speaker: hit.citation.speaker,
            score: hit.score
        )
    }
}

extension AssistantContext.DocumentChunkItem {
    /// `nil` when the hit cannot prove the two fields a document-chunk
    /// citation requires - never fabricated in their place. In practice
    /// every `.documentChunk`-sourced `UnifiedHit` carries both (that is
    /// exactly what `UnifiedSearch` populates them from), but this file
    /// has no way to enforce that from outside, so it checks rather than
    /// assumes.
    init?(hit: UnifiedSearch.UnifiedHit) {
        guard let title = hit.citation.documentTitle, let ordinal = hit.citation.chunkOrdinal else { return nil }
        self.init(text: hit.text, documentTitle: title, chunkOrdinal: ordinal, score: hit.score)
    }
}

// MARK: - Injected dependencies

/// The narrow read `AssistantContextBuilder` needs from search: one query,
/// one bounded result list. `UnifiedSearch.search` already does exactly
/// this, synchronously; `retrieve` is `async` only so a fake can model a
/// retriever that never returns (see `AssistantContextBuilder
/// .timeBoxedRetrieve`) - the same reason `RollingSummaryProposing` exists
/// as its own narrow protocol next to a model that already has the method
/// it needs.
protocol AssistantRetrieving {
    func retrieve(_ query: String, limit: Int) async -> [UnifiedSearch.UnifiedHit]
}

extension UnifiedSearch: AssistantRetrieving {
    func retrieve(_ query: String, limit: Int) async -> [UnifiedHit] {
        search(query, limit: limit)
    }
}

/// The narrow read `AssistantContextBuilder` needs from the knowledge
/// store for the "open tasks and past commitments" section - nothing else
/// `KnowledgeStore` can do is named here, so nothing else is callable
/// through this type. `KnowledgeStore` already has both methods with this
/// exact shape, so it conforms for free, exactly as
/// `extension TextCorrector: RollingSummaryProposing {}` does in
/// `RollingSummary.swift`.
protocol AssistantKnowledgeReading {
    func openTasksBefore(_ meetingID: String) throws -> [KnowledgeTask]
    func openTasks() throws -> [KnowledgeTask]
}

extension KnowledgeStore: AssistantKnowledgeReading {}

// MARK: - Rendering

/// Turns an `AssistantContext` into the plain text a prompt would read -
/// deterministic, and the only place that decides what a section's header
/// and item lines look like. `AssistantContextBuilder` calls these same
/// functions to measure what it is about to keep, not a separate estimate
/// of them: the budget is enforced against exactly what this type
/// produces, headers and all, never against raw item text alone.
enum AssistantContextRenderer {

    static let pinnedNoteHeader = "PINNED CONTEXT:\n"
    static let segmentsHeader = "RECENT SEGMENTS:\n"
    static let rollingSummaryHeader = "SUMMARY SO FAR:\n"
    static let tasksHeader = "OPEN TASKS AND PAST COMMITMENTS:\n"
    static let claimsHeader = "RETRIEVED CLAIMS:\n"
    static let chunksHeader = "RETRIEVED DOCUMENT CHUNKS:\n"

    // MARK: Item lines

    static func segmentLine(_ item: AssistantContext.SegmentItem) -> String {
        "[\(formatOffset(item.startMs))] \(item.speaker): \(item.text)\n"
    }

    static func taskLine(_ item: AssistantContext.TaskItem) -> String {
        "- \(item.text)\n"
    }

    static func claimLine(_ item: AssistantContext.ClaimItem) -> String {
        "- \(item.text)\n"
    }

    static func chunkLine(_ item: AssistantContext.DocumentChunkItem) -> String {
        "- [\(item.documentTitle) #\(item.chunkOrdinal)] \(item.text)\n"
    }

    /// `mm:ss` from a segment's meeting-relative offset - not a wall-clock
    /// time, since `MeetingSegment.startMs` never carries one.
    private static func formatOffset(_ ms: Int) -> String {
        let totalSeconds = max(0, ms) / 1_000
        return String(format: "%02d:%02d", totalSeconds / 60, totalSeconds % 60)
    }

    // MARK: Blobs

    /// The exact overhead `AssistantContextBuilder.fitBlob` must reserve
    /// for a given blob header: the header's own characters plus the one
    /// trailing newline `renderPinnedNote`/`renderRollingSummary` add
    /// after the text. Kept as one function so the two places can never
    /// drift apart.
    static func blobOverhead(header: String) -> Int { header.count + 1 }

    static func renderPinnedNote(_ blob: AssistantContext.TextBlob) -> String {
        pinnedNoteHeader + blob.text + "\n"
    }

    static func renderRollingSummary(_ blob: AssistantContext.TextBlob) -> String {
        rollingSummaryHeader + blob.text + "\n"
    }

    // MARK: Sections

    static func renderSegments(_ items: [AssistantContext.SegmentItem]) -> String {
        guard !items.isEmpty else { return "" }
        return segmentsHeader + items.map(segmentLine).joined()
    }

    static func renderTasks(_ items: [AssistantContext.TaskItem]) -> String {
        guard !items.isEmpty else { return "" }
        return tasksHeader + items.map(taskLine).joined()
    }

    static func renderClaims(_ items: [AssistantContext.ClaimItem]) -> String {
        guard !items.isEmpty else { return "" }
        return claimsHeader + items.map(claimLine).joined()
    }

    static func renderDocumentChunks(_ items: [AssistantContext.DocumentChunkItem]) -> String {
        guard !items.isEmpty else { return "" }
        return chunksHeader + items.map(chunkLine).joined()
    }

    // MARK: Whole bundle

    /// Exactly the text the character budget governs: the six budgeted
    /// sections, concatenated with no inserted separator - each section's
    /// own header and item lines already end in `\n`, so nothing extra is
    /// needed between them, and nothing extra is left uncounted by
    /// `AssistantContextBuilder`'s per-section fitting either. Person and
    /// project headers are deliberately not part of this function - see
    /// `render(_:)`.
    static func renderBudgetedBody(_ context: AssistantContext) -> String {
        var out = ""
        if let pinnedNote = context.pinnedNote { out += renderPinnedNote(pinnedNote) }
        out += renderSegments(context.recentSegments.items)
        if let rollingSummary = context.rollingSummary { out += renderRollingSummary(rollingSummary) }
        out += renderTasks(context.openTasks.items)
        out += renderClaims(context.retrievedClaims.items)
        out += renderDocumentChunks(context.retrievedDocumentChunks.items)
        return out
    }

    /// The full prompt text: the small, fixed, unbudgeted person/project
    /// headers (present only when the caller supplied them), followed by
    /// the budgeted body. The character-budget guarantee applies to
    /// `renderBudgetedBody(_:)` alone, exactly as decision 4 in this
    /// file's doc comment describes person/project as headers that "are
    /// not budgeted" - `render(_:)` adds a small, bounded amount on top of
    /// that, never an unbounded one.
    static func render(_ context: AssistantContext) -> String {
        var parts: [String] = []
        if let person = context.personInView {
            var line = "PERSON IN VIEW: \(person.name)"
            if let role = person.role, !role.isEmpty { line += " (\(role))" }
            parts.append(line)
        }
        if let project = context.projectInView {
            parts.append("PROJECT IN VIEW: \(project.name)")
        }
        let body = renderBudgetedBody(context)
        if !body.isEmpty { parts.append(body) }
        return parts.joined(separator: "\n")
    }
}

// MARK: - Builder

/// Assembles one `AssistantContext` - see this file's own doc comment for
/// the full contract (budget shares and order, truncation rule, retrieval
/// rules, read-only guarantee). Every dependency is injected through
/// `AssistantRetrieving` / `AssistantKnowledgeReading`, so a test builds
/// this from fakes alone and never opens the real database, exactly as
/// `UnifiedSearchTests` does for `UnifiedSearch`.
struct AssistantContextBuilder {

    /// The budget's shares, one per section, spent in the fixed priority
    /// order documented on `AssistantContext` - order 1 through 6 above.
    struct BudgetShares: Equatable {
        var pinnedNote: Double
        var recentSegments: Double
        var rollingSummary: Double
        var openTasks: Double
        var retrievedClaims: Double
        var retrievedDocumentChunks: Double

        /// The shares named in the brief - see `AssistantContext`'s doc
        /// comment for the reasoning behind both the split and the order
        /// it is spent in. These six numbers sum to 1.0 by construction,
        /// not enforced at runtime: a caller building a custom
        /// `BudgetShares` that does not sum to 1.0 simply leaves some of
        /// `totalBudget` unspent (shares summing under 1.0) or lets later
        /// sections start with less headroom than the table implies
        /// (summing over 1.0) - never a crash, since every section still
        /// only ever spends its own reserved amount plus whatever earlier
        /// sections left unspent.
        static let `default` = BudgetShares(
            pinnedNote: 0.05,
            recentSegments: 0.30,
            rollingSummary: 0.15,
            openTasks: 0.15,
            retrievedClaims: 0.20,
            retrievedDocumentChunks: 0.15
        )
    }

    private let retriever: AssistantRetrieving?
    private let knowledge: AssistantKnowledgeReading?
    private let totalBudget: Int
    private let shares: BudgetShares
    private let retrievalTimeout: TimeInterval
    private let retrievalQuerySegmentCap: Int
    private let retrievalLimit: Int

    /// - Parameters:
    ///   - retriever: where retrieved claims and document chunks come
    ///     from. Defaults to a real `UnifiedSearch()`, exactly the way
    ///     `UnifiedSearch`'s own default `knowledgeStore` opens the real
    ///     database - tests always pass a fake instead, so this default
    ///     is only ever reached from production code.
    ///   - knowledge: where "open tasks and past commitments" comes from.
    ///     Defaults to a real `KnowledgeStore` opened at the same path
    ///     `UnifiedSearch` and `KnowledgeBrowser` already use, `nil` if it
    ///     could not be opened (the section is then simply empty, never a
    ///     crash).
    ///   - totalBudget: the whole bundle's character budget. Default
    ///     6000, as named in the brief.
    ///   - shares: the per-section split. Default `.default` - see that
    ///     type's own doc comment.
    ///   - retrievalTimeout: how long retrieval is allowed to run before
    ///     the claims/chunks sections are given up on. Default 2s, as
    ///     named in the brief.
    ///   - retrievalQuerySegmentCap: how many of the most recent segments
    ///     contribute to the retrieval query. A choice, not a
    ///     measurement: a longer window drifts the query toward what was
    ///     discussed minutes ago rather than what is being asked right
    ///     now, and a much shorter one risks a query built from a single
    ///     half-finished sentence. 8 was picked as "a handful of recent
    ///     turns" - revisit if retrieval quality is ever actually
    ///     measured against this.
    ///   - retrievalLimit: the `limit` passed to `retriever.retrieve`. A
    ///     choice, not a measurement: a generous pool, the same reasoning
    ///     `UnifiedSearch.search`'s own internal over-fetch comment gives
    ///     for `meetingSearch.search` - the budget-fitting step below
    ///     should be what decides which hits survive, not the search
    ///     call's own cutoff running out first.
    init(
        retriever: AssistantRetrieving? = AssistantContextBuilder.defaultRetriever(),
        knowledge: AssistantKnowledgeReading? = AssistantContextBuilder.defaultKnowledgeReader(),
        totalBudget: Int = 6_000,
        shares: BudgetShares = .default,
        retrievalTimeout: TimeInterval = 2,
        retrievalQuerySegmentCap: Int = 8,
        retrievalLimit: Int = 40
    ) {
        self.retriever = retriever
        self.knowledge = knowledge
        self.totalBudget = totalBudget
        self.shares = shares
        self.retrievalTimeout = retrievalTimeout
        self.retrievalQuerySegmentCap = retrievalQuerySegmentCap
        self.retrievalLimit = retrievalLimit
    }

    /// Mirrors `UnifiedSearch`'s own private `defaultKnowledgeDatabaseURL()`
    /// exactly (same "AED Whisper" directory, same filename) - duplicated
    /// rather than reached into, since `UnifiedSearch.swift` may be called
    /// but not edited for this task, and that helper is private to it.
    private static func defaultKnowledgeDatabaseURL(fileManager: FileManager = .default) -> URL {
        let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("AED Whisper/knowledge.sqlite", isDirectory: false)
    }

    private static func defaultRetriever() -> AssistantRetrieving? {
        UnifiedSearch()
    }

    private static func defaultKnowledgeReader() -> AssistantKnowledgeReading? {
        try? KnowledgeStore(databaseURL: defaultKnowledgeDatabaseURL())
    }

    // MARK: - Build

    /// Assembles one bounded, ordered, fully-attributed `AssistantContext`.
    /// Never throws: every read this performs is wrapped so a store error
    /// or an empty result both simply mean "this section is empty", never
    /// a crash - the same posture `UnifiedSearch.search` already takes for
    /// "no matches".
    ///
    /// - Parameters:
    ///   - recentSegments: whatever the caller considers "recent" - this
    ///     builder trusts that list as given (it does not filter partial
    ///     segments out, since the brief does not say to and doing so
    ///     unasked would be a silent policy choice). The "current meeting"
    ///     used for the tasks section is derived from these: the meeting
    ///     id of whichever segment has the latest `startMs`, or `nil` when
    ///     `recentSegments` is empty.
    ///   - rollingSummary: `RollingSummary.latest`, or `nil`.
    ///   - pinnedNote: whatever the caller currently has pinned - this
    ///     type never persists or builds one itself, per decision 9 in
    ///     `AssistantContext`'s doc comment.
    ///   - personInView: a small, fixed-size header, included whenever
    ///     supplied - never derived here.
    ///   - projectInView: same as `personInView`.
    func build(
        recentSegments: [MeetingSegment],
        rollingSummary: RollingSummary.Snapshot?,
        pinnedNote: String?,
        personInView: Person?,
        projectInView: Project?
    ) async -> AssistantContext {
        let reserved = Self.reservedBudgets(total: totalBudget, shares: shares)
        var carry = 0

        // 1. Pinned opening context - first in line, so a section after it
        // can never claim back room this one already spent, but it can
        // never eat into anything before it either (there is nothing
        // before it).
        let pinnedAvailable = reserved.pinnedNote + carry
        let (pinnedBlob, pinnedUsed) = Self.fitBlob(
            pinnedNote, budget: pinnedAvailable, header: AssistantContextRenderer.pinnedNoteHeader
        )
        carry = pinnedAvailable - pinnedUsed

        // 2. Recent segments - decide which survive by recency (oldest
        // dropped first), then restore chronological order for display,
        // exactly as this file's doc comment describes.
        let segmentsByRecency = recentSegments
            .map(AssistantContext.SegmentItem.init)
            .sorted { $0.startMs > $1.startMs }
        let segmentsAvailable = reserved.recentSegments + carry
        let segFit = Self.fitSection(
            segmentsByRecency, budget: segmentsAvailable,
            header: AssistantContextRenderer.segmentsHeader, line: AssistantContextRenderer.segmentLine
        )
        let orderedSegments = segFit.kept.sorted { $0.startMs < $1.startMs }
        carry = segmentsAvailable - segFit.usedChars

        // 3. Rolling summary.
        let summaryAvailable = reserved.rollingSummary + carry
        let (summaryBlob, summaryUsed) = Self.fitBlob(
            rollingSummary?.text, budget: summaryAvailable, header: AssistantContextRenderer.rollingSummaryHeader
        )
        carry = summaryAvailable - summaryUsed

        // 4. Open tasks and past commitments - see readTasks for which
        // store call this is and why.
        let currentMeetingID = recentSegments.max(by: { $0.startMs < $1.startMs })?.meetingID
        let orderedTasks = Self.readTasks(knowledge: knowledge, currentMeetingID: currentMeetingID)
            .sorted { $0.createdAt > $1.createdAt }
            .map(AssistantContext.TaskItem.init)
        let tasksAvailable = reserved.openTasks + carry
        let taskFit = Self.fitSection(
            orderedTasks, budget: tasksAvailable,
            header: AssistantContextRenderer.tasksHeader, line: AssistantContextRenderer.taskLine
        )
        carry = tasksAvailable - taskFit.usedChars

        // 5 & 6. Retrieval - one time-boxed call feeds both the claims
        // and the document-chunks sections. See this file's doc comment,
        // "Retrieval", for the query-building and dedup rules.
        var retrievalReason: String?
        var claimCandidates: [AssistantContext.ClaimItem] = []
        var chunkCandidates: [AssistantContext.DocumentChunkItem] = []

        if let query = Self.buildRetrievalQuery(from: recentSegments, segmentCap: retrievalQuerySegmentCap) {
            if let retriever {
                if let hits = await Self.timeBoxedRetrieve(
                    retriever, query: query, limit: retrievalLimit, timeout: retrievalTimeout
                ) {
                    for hit in hits {
                        switch hit.source {
                        case .claim:
                            claimCandidates.append(AssistantContext.ClaimItem(hit: hit))
                        case .documentChunk:
                            if let item = AssistantContext.DocumentChunkItem(hit: hit) {
                                chunkCandidates.append(item)
                            }
                        case .dictation, .meetingSegment:
                            // Already covered by the recent-segments
                            // section, or belongs to no section this
                            // bundle has - see this file's doc comment.
                            continue
                        }
                    }
                } else {
                    retrievalReason = "retrieval did not finish within \(retrievalTimeout)s"
                }
            } else {
                retrievalReason = "no retriever configured"
            }
        } else {
            retrievalReason = "no recent speech to build a retrieval query from"
        }

        let claimsAvailable = reserved.retrievedClaims + carry
        let claimFit = Self.fitSection(
            claimCandidates.sorted { $0.score > $1.score }, budget: claimsAvailable,
            header: AssistantContextRenderer.claimsHeader, line: AssistantContextRenderer.claimLine
        )
        carry = claimsAvailable - claimFit.usedChars

        let chunksAvailable = reserved.retrievedDocumentChunks + carry
        let chunkFit = Self.fitSection(
            chunkCandidates.sorted { $0.score > $1.score }, budget: chunksAvailable,
            header: AssistantContextRenderer.chunksHeader, line: AssistantContextRenderer.chunkLine
        )

        return AssistantContext(
            pinnedNote: pinnedBlob,
            recentSegments: AssistantContext.Section(items: orderedSegments, droppedCount: segFit.droppedCount),
            rollingSummary: summaryBlob,
            openTasks: AssistantContext.Section(items: taskFit.kept, droppedCount: taskFit.droppedCount),
            retrievedClaims: AssistantContext.Section(items: claimFit.kept, droppedCount: claimFit.droppedCount),
            retrievedDocumentChunks: AssistantContext.Section(items: chunkFit.kept, droppedCount: chunkFit.droppedCount),
            personInView: personInView,
            projectInView: projectInView,
            retrievalUnavailableReason: retrievalReason
        )
    }

    // MARK: - Budget arithmetic

    private struct ReservedBudgets {
        let pinnedNote: Int
        let recentSegments: Int
        let rollingSummary: Int
        let openTasks: Int
        let retrievedClaims: Int
        let retrievedDocumentChunks: Int
    }

    private static func reservedBudgets(total: Int, shares: BudgetShares) -> ReservedBudgets {
        func portion(_ share: Double) -> Int { max(0, Int(Double(max(0, total)) * share)) }
        return ReservedBudgets(
            pinnedNote: portion(shares.pinnedNote),
            recentSegments: portion(shares.recentSegments),
            rollingSummary: portion(shares.rollingSummary),
            openTasks: portion(shares.openTasks),
            retrievedClaims: portion(shares.retrievedClaims),
            retrievedDocumentChunks: portion(shares.retrievedDocumentChunks)
        )
    }

    /// Greedily keeps items from `ordered` (index 0 already the most
    /// valuable - the caller sorts before calling this) until the next
    /// one's rendered line would push the section's rendered text past
    /// `budget`, then stops - never truncating a kept item's own line,
    /// only omitting whole ones from there on. `usedChars` is exactly
    /// what `header + kept.map(line).joined()` will render to, since it
    /// is accumulated from the same `header`/`line` the caller will use
    /// to render the result - see `AssistantContext`'s doc comment,
    /// "Truncation drops whole items, never a partial one".
    private static func fitSection<Item>(
        _ ordered: [Item],
        budget: Int,
        header: String,
        line: (Item) -> String
    ) -> (kept: [Item], droppedCount: Int, usedChars: Int) {
        guard budget > header.count, !ordered.isEmpty else {
            return ([], ordered.count, 0)
        }
        var kept: [Item] = []
        var used = header.count
        for item in ordered {
            let next = used + line(item).count
            guard next <= budget else { break }
            kept.append(item)
            used = next
        }
        // An empty `kept` means even the header alone did not clear the
        // budget once every item was tried and none fit after it - the
        // section is absent, not a header with nothing under it (decision
        // 3, "an empty section is absent, not a placeholder").
        return (kept, ordered.count - kept.count, kept.isEmpty ? 0 : used)
    }

    /// Fits a single text blob (the pinned note, the rolling summary) into
    /// `budget`, cutting rather than dropping it when it does not fit -
    /// the one exception `AssistantContext`'s doc comment names. `nil`
    /// when there is no text, or no room at all (`budget` too small even
    /// for the header and one character of content) - never an empty
    /// string standing in for either.
    private static func fitBlob(
        _ text: String?, budget: Int, header: String
    ) -> (blob: AssistantContext.TextBlob?, usedChars: Int) {
        guard let text, !text.isEmpty else { return (nil, 0) }
        let overhead = AssistantContextRenderer.blobOverhead(header: header)
        guard budget > overhead else { return (nil, 0) }
        let contentBudget = budget - overhead
        if text.count <= contentBudget {
            return (AssistantContext.TextBlob(text: text, wasCut: false, originalLength: text.count), overhead + text.count)
        }
        let cut = String(text.prefix(contentBudget))
        return (AssistantContext.TextBlob(text: cut, wasCut: true, originalLength: text.count), overhead + cut.count)
    }

    // MARK: - Tasks

    /// "Open tasks and past commitments" is one section, so this always
    /// asks for one list: when a current meeting is known, that is
    /// `openTasksBefore(meetingID)` - every still-open task carried
    /// forward from an earlier meeting, which is exactly "past
    /// commitments" read back. With no current meeting (an empty
    /// `recentSegments`, so there is nothing to carry forward *from*) it
    /// falls back to `openTasks()` - every open task app-wide. Neither
    /// call's own ordering is trusted as "most relevant first" on its
    /// own - `openTasksBefore` already promises that, but `openTasks()`
    /// promises the opposite (`ORDER BY created_at`, oldest first) - so
    /// this re-sorts by `createdAt` descending itself before the section
    /// ever sees the list, rather than depending on which store method
    /// happened to run.
    private static func readTasks(knowledge: AssistantKnowledgeReading?, currentMeetingID: String?) -> [KnowledgeTask] {
        guard let knowledge else { return [] }
        do {
            if let currentMeetingID {
                return try knowledge.openTasksBefore(currentMeetingID)
            }
            return try knowledge.openTasks()
        } catch {
            return []
        }
    }

    // MARK: - Retrieval

    /// The retrieval query, built only from the tail of the live
    /// conversation - `nil` when there is none, which is the signal to
    /// run no retrieval at all rather than falling back to any other
    /// text. See `AssistantContext`'s doc comment, "Retrieval".
    private static func buildRetrievalQuery(from segments: [MeetingSegment], segmentCap: Int) -> String? {
        guard !segments.isEmpty else { return nil }
        let recent = segments.sorted { $0.startMs < $1.startMs }.suffix(segmentCap)
        let joined = recent.map(\.displayText).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return joined.isEmpty ? nil : joined
    }

    /// Guarantees a `CheckedContinuation` is resumed exactly once even
    /// when two independent, racing tasks might both try - see
    /// `timeBoxedRetrieve` below.
    private actor ResumeGuard {
        private var claimed = false
        func tryClaim() -> Bool {
            guard !claimed else { return false }
            claimed = true
            return true
        }
    }

    /// Races `retriever.retrieve` against a plain timer by firing both as
    /// free-floating, unawaited `Task`s that race to resume one shared
    /// continuation - never inside a `TaskGroup`, which would have to
    /// await every child task before this function could return, and a
    /// retriever that never resumes (proven in `AssistantContextTests`
    /// with a fake parked on its own `CheckedContinuation` forever, the
    /// same fixture shape `RollingSummaryTests.BlockingModel` uses for a
    /// blocked model call) would then hang this function too. Whichever
    /// task loses the race keeps running, unobserved, after this function
    /// has already returned - its eventual result, if it ever arrives, is
    /// simply never looked at again. This is the same shape
    /// `RollingSummary.maybeRefresh` uses to fire its own model call: a
    /// `Task` nobody ever awaits, not a bug in either place.
    private static func timeBoxedRetrieve(
        _ retriever: AssistantRetrieving,
        query: String,
        limit: Int,
        timeout: TimeInterval
    ) async -> [UnifiedSearch.UnifiedHit]? {
        await withCheckedContinuation { (continuation: CheckedContinuation<[UnifiedSearch.UnifiedHit]?, Never>) in
            let claim = ResumeGuard()
            Task {
                let hits = await retriever.retrieve(query, limit: limit)
                if await claim.tryClaim() {
                    continuation.resume(returning: hits)
                }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(max(timeout, 0) * 1_000_000_000))
                if await claim.tryClaim() {
                    continuation.resume(returning: nil)
                }
            }
        }
    }
}
