import Foundation

/// What a window needs, read out of `KnowledgeStore` in the exact shapes a
/// window draws: rows for a list, a detail for a selection, and one
/// summary - `inbox()` - of everything still waiting on a person to look at
/// it.
///
/// Model only, the same discipline `MeetingBrowser` already follows over
/// `MeetingStore`: every read here is non-throwing. A window has nowhere
/// useful to put a thrown error from a read - an empty result is the honest
/// answer both to "the store had nothing" and to "the store failed to
/// open", and a caller never has to tell the two apart. The four actions a
/// person actually clicks - confirm, reject, complete, drop - stay
/// `throws`, because those are exactly the calls `KnowledgeStore` itself
/// throws for (a claim or task that no longer exists), and swallowing that
/// would tell someone their click worked when it did not.
///
/// This is also the only place besides `KnowledgeStore` itself that can
/// move a claim to `.confirmed` or a task to `.done`: `confirmClaim` and
/// `completeTask` below are thin wrappers over the store's own gated
/// methods, and there is no other method here that touches either status.
/// A click is the only thing that moves either state - never a read, never
/// a refresh, never opening the window.
final class KnowledgeBrowser {
    private let store: KnowledgeStore?

    /// Wraps an already-open store. What every test uses, and what any
    /// caller who has already handled `KnowledgeStore`'s throwing init
    /// itself should use too.
    init(store: KnowledgeStore) {
        self.store = store
    }

    /// The app's own knowledge base, opened at its default location -
    /// `~/Library/Application Support/AED Whisper/knowledge.sqlite`, the
    /// same "AED Whisper" directory `MeetingStore` and `SpeakerDirectory`
    /// already use (CLAUDE.md: "the old name on purpose"). Never throws and
    /// never leaves the window it backs without something to show: if the
    /// database genuinely cannot be opened, `store` is simply `nil` and
    /// every read below comes back empty - indistinguishable from an empty
    /// store on purpose, because there is nowhere better to report an open
    /// failure from here.
    convenience init() {
        self.init(storeOrNil: try? KnowledgeStore(databaseURL: Self.defaultDatabaseURL()))
    }

    private init(storeOrNil store: KnowledgeStore?) {
        self.store = store
    }

    private static func defaultDatabaseURL(fileManager: FileManager = .default) -> URL {
        let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("AED Whisper/knowledge.sqlite", isDirectory: false)
    }

    // MARK: - Read helpers

    /// Runs a store read, returning `fallback` when there is no store or
    /// the read threw - the one place that swallow happens, so every public
    /// method below reads as a plain, honest, non-throwing lookup.
    private func read<T>(_ fallback: T, _ operation: (KnowledgeStore) throws -> T) -> T {
        guard let store else { return fallback }
        return (try? operation(store)) ?? fallback
    }

    // MARK: - Citation

    /// Where a row came from, when it came from something said: which
    /// meeting, which segment(s), and whose voice - carried on every inbox
    /// row so a window can show provenance without a second trip to
    /// `KnowledgeStore`.
    struct Citation: Equatable {
        let meetingID: String?
        let segmentIDs: [String]
        let speakerID: String?

        static let none = Citation(meetingID: nil, segmentIDs: [], speakerID: nil)
    }

    private func citation(for claim: Claim) -> Citation {
        Citation(meetingID: claim.meetingID, segmentIDs: claim.segmentIDs, speakerID: claim.speakerID)
    }

    private func citation(for task: KnowledgeTask) -> Citation {
        guard let provenance = read(nil, { try $0.taskProvenance(task.id) }) else {
            return Citation(meetingID: nil, segmentIDs: task.sourceSegmentIDs, speakerID: nil)
        }
        return Citation(
            meetingID: provenance.meeting?.id,
            segmentIDs: task.sourceSegmentIDs,
            speakerID: provenance.speakerIDs.first
        )
    }

    // MARK: - Search

    func search(_ query: String) -> [KnowledgeHit] {
        read([]) { try $0.search(query) }
    }

    /// A search hit names what it matched (`KnowledgeHit.Source`) - this
    /// groups `search(_:)`'s flat results by that, in the fixed order a
    /// window shows them: what was said, what was asserted about it, what a
    /// document said. Empty groups are omitted, never shown as empty
    /// sections.
    struct SearchGroup: Equatable {
        let source: KnowledgeHit.Source
        let hits: [KnowledgeHit]
    }

    func searchGrouped(_ query: String) -> [SearchGroup] {
        let hits = search(query)
        let order: [KnowledgeHit.Source] = [.segment, .claim, .chunk, .document]
        return order.compactMap { source in
            let matching = hits.filter { $0.source == source }
            guard !matching.isEmpty else { return nil }
            return SearchGroup(source: source, hits: matching)
        }
    }

    // MARK: - People

    struct PersonRow: Equatable {
        let id: String
        let name: String
        let company: String?
        let meetingCount: Int
        let claimCount: Int
        let openTaskCount: Int
    }

    func people() -> [PersonRow] {
        read([]) { try $0.allPersons() }.map(personRow)
    }

    private func personRow(_ person: Person) -> PersonRow {
        PersonRow(
            id: person.id,
            name: person.name,
            company: person.company,
            meetingCount: read([]) { try $0.meetings(ofPerson: person.id) }.count,
            claimCount: read([]) { try $0.claims(ofPerson: person.id) }.count,
            openTaskCount: read([]) { try $0.tasks(ofPerson: person.id) }.filter { $0.status == .open }.count
        )
    }

    struct PersonDetail: Equatable {
        let person: Person
        /// Newest first - the order a person actually wants a history read
        /// back in.
        let meetings: [KnowledgeStore.StoredMeeting]
        let claims: [Claim]
        let openTasks: [KnowledgeTask]
    }

    func person(_ id: String) -> PersonDetail? {
        guard let person = read(nil, { try $0.person(id: id) }) else { return nil }
        let meetings = read([]) { try $0.meetings(ofPerson: id) }.sorted { $0.startedAt > $1.startedAt }
        let claims = read([]) { try $0.claims(ofPerson: id) }
        let openTasks = read([]) { try $0.tasks(ofPerson: id) }.filter { $0.status == .open }
        return PersonDetail(person: person, meetings: meetings, claims: claims, openTasks: openTasks)
    }

    // MARK: - Projects

    struct ProjectRow: Equatable {
        let id: String
        let name: String
        let meetingCount: Int
        let openTaskCount: Int
    }

    func projects() -> [ProjectRow] {
        read([]) { try $0.allProjects() }.map(projectRow)
    }

    private func projectRow(_ project: Project) -> ProjectRow {
        let meetings = read([]) { try $0.meetings(inProject: project.id) }
        return ProjectRow(
            id: project.id,
            name: project.name,
            meetingCount: meetings.count,
            openTaskCount: openTasks(inMeetings: meetings.map(\.id)).count
        )
    }

    /// Every open task cited by a segment of any of `meetingIDs`, deduplicated
    /// - a task cites segments from exactly one meeting in the ordinary case,
    /// but nothing enforces that, so this never double-counts one that
    /// somehow cites more than one of them.
    private func openTasks(inMeetings meetingIDs: [String]) -> [KnowledgeTask] {
        var seen = Set<String>()
        var result: [KnowledgeTask] = []
        for meetingID in meetingIDs {
            let tasks = read([]) { try $0.tasks(forMeeting: meetingID) }
            for task in tasks where task.status == .open {
                guard !seen.contains(task.id) else { continue }
                seen.insert(task.id)
                result.append(task)
            }
        }
        return result
    }

    struct ProjectDetail: Equatable {
        let project: Project
        /// Newest first, the same reading order `PersonDetail` uses.
        let meetings: [KnowledgeStore.StoredMeeting]
        let people: [Person]
        let documents: [KnowledgeDocument]
    }

    func project(_ id: String) -> ProjectDetail? {
        guard let project = read(nil, { try $0.project(id: id) }) else { return nil }
        let meetings = read([]) { try $0.meetings(inProject: id) }.sorted { $0.startedAt > $1.startedAt }

        var seenPeople = Set<String>()
        var people: [Person] = []
        for meeting in meetings {
            let attendees = read([]) { try $0.people(inMeeting: meeting.id) }
            for person in attendees where !seenPeople.contains(person.id) {
                seenPeople.insert(person.id)
                people.append(person)
            }
        }

        let documents = read([]) { try $0.allDocuments() }.filter { $0.projectID == id }
        return ProjectDetail(project: project, meetings: meetings, people: people, documents: documents)
    }

    // MARK: - Inbox

    /// A proposed claim, waiting for a person to confirm or reject it.
    struct InboxClaim: Equatable {
        let claim: Claim
        let citation: Citation
    }

    /// An open task, carried forward because nobody has marked it done or
    /// dropped it yet.
    struct InboxTask: Equatable {
        let task: KnowledgeTask
        let citation: Citation
    }

    /// A live claim standing on a document that has since changed under it:
    /// at least one of the chunks it cites no longer exists, because the
    /// document was re-ingested with different bytes (`orphanedChunkIDs(for:)`
    /// on `KnowledgeStore` is what actually detects this). The claim is not
    /// wrong - it may still be exactly right - but its citation stopped
    /// quoting anything real, and a person should be asked to re-confirm or
    /// supersede it rather than trust a stale one silently.
    struct InboxDocumentChange: Equatable {
        let claim: Claim
        let document: KnowledgeDocument
        let orphanedChunkIDs: [String]
        let citation: Citation
    }

    /// Everything waiting on a person, in one place: this is the thing that
    /// makes the window worth opening, not a new layer of knowledge - every
    /// row here already existed in `KnowledgeStore` before this type did.
    struct Inbox: Equatable {
        let proposedClaims: [InboxClaim]
        let contradictions: [ClaimContradiction]
        let carriedOverTasks: [InboxTask]
        let changedDocuments: [InboxDocumentChange]

        static let empty = Inbox(proposedClaims: [], contradictions: [], carriedOverTasks: [], changedDocuments: [])

        /// True when there is nothing left to decide - the state a fresh
        /// store starts in, and the state a caught-up person eventually
        /// gets back to. The window's empty state reads this, not an
        /// absence of rows drawn.
        var isEmpty: Bool {
            proposedClaims.isEmpty && contradictions.isEmpty && carriedOverTasks.isEmpty && changedDocuments.isEmpty
        }
    }

    func inbox() -> Inbox {
        let proposedClaims = read([]) { try $0.allClaims() }
            .filter { $0.status == .proposed }
            .map { InboxClaim(claim: $0, citation: citation(for: $0)) }

        let contradictions = read([]) { try $0.contradictions() }

        let carriedOverTasks = read([]) { try $0.openTasks() }
            .map { InboxTask(task: $0, citation: citation(for: $0)) }

        return Inbox(
            proposedClaims: proposedClaims,
            contradictions: contradictions,
            carriedOverTasks: carriedOverTasks,
            changedDocuments: changedDocuments()
        )
    }

    private func changedDocuments() -> [InboxDocumentChange] {
        let documents = read([]) { try $0.allDocuments() }
        var result: [InboxDocumentChange] = []
        for document in documents {
            let claims = read([]) { try $0.claimsCiting(documentID: document.id) }
            for claim in claims where claim.status == .proposed || claim.status == .confirmed {
                let orphaned = read([]) { try $0.orphanedChunkIDs(for: claim) }
                guard !orphaned.isEmpty else { continue }
                result.append(InboxDocumentChange(
                    claim: claim,
                    document: document,
                    orphanedChunkIDs: orphaned,
                    citation: citation(for: claim)
                ))
            }
        }
        return result
    }

    // MARK: - Actions

    /// The click that confirms a proposed claim. The only way a claim
    /// reached through this browser becomes `.confirmed` - see the type's
    /// own doc comment.
    @discardableResult
    func confirmClaim(_ id: String) throws -> Claim {
        guard let store else { throw KnowledgeStoreError.notFound("claim \(id)") }
        return try store.confirmClaim(id)
    }

    /// The click that rejects a proposed claim.
    @discardableResult
    func rejectClaim(_ id: String) throws -> Claim {
        guard let store else { throw KnowledgeStoreError.notFound("claim \(id)") }
        return try store.rejectClaim(id)
    }

    /// The click that marks a task done.
    @discardableResult
    func completeTask(_ id: String) throws -> KnowledgeTask {
        guard let store else { throw KnowledgeStoreError.notFound("task \(id)") }
        return try store.completeTask(id)
    }

    /// The click that marks a task dropped.
    @discardableResult
    func dropTask(_ id: String) throws -> KnowledgeTask {
        guard let store else { throw KnowledgeStoreError.notFound("task \(id)") }
        return try store.dropTask(id)
    }
}
