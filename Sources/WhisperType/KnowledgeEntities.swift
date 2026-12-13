import Foundation

/// The people, projects, documents, claims and tasks a meeting knowledge
/// base is built from.
///
/// Every type here is a plain, `Codable`, `Equatable` value with a stable
/// `id: String` (a UUID string unless the type says otherwise). None of them
/// know how they are stored - `KnowledgeStore` owns SQLite, these just own
/// their own shape and the rules that keep that shape honest: a claim that
/// cites nothing is refused at construction, and a claim only reaches
/// `.confirmed` through an explicit `confirm()` call, never through a
/// setter.

// MARK: - Person

/// A person a meeting knowledge base knows about.
///
/// The actual voice print stays in `SpeakerDirectory` - that is where
/// embeddings, `firstHeard`/`lastHeard` and the naming sample already live,
/// and duplicating a few hundred floats per person here for no reader would
/// ever use would only let the two copies drift apart. `speakerIDs` is the
/// link: the directory speaker ids (`SpeakerDirectory.Speaker.id`) known to
/// be this person's voice. It is plural because one person can be heard
/// under more than one directory entry before those entries are merged.
struct Person: Codable, Equatable {
    let id: String
    var name: String
    var company: String?
    var role: String?
    var notes: String?
    var speakerIDs: [String]
    let createdAt: Date
    var updatedAt: Date

    init(
        id: String = UUID().uuidString,
        name: String,
        company: String? = nil,
        role: String? = nil,
        notes: String? = nil,
        speakerIDs: [String] = [],
        createdAt: Date = Date(),
        updatedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.company = company
        self.role = role
        self.notes = notes
        self.speakerIDs = speakerIDs
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
    }
}

// MARK: - Voice links

/// What `KnowledgeStore.linkVoice` actually did. A voice belongs to at most
/// one person, so linking a voice that already belonged to someone else
/// necessarily moves it rather than duplicating it - `.moved` names who it
/// moved from, so a caller can tell a person "that voice was Oleh's, it is
/// Nadia's now" instead of silently reassigning it underneath them.
enum VoiceLinkResult: Equatable {
    case attached
    case moved(from: String)
}

// MARK: - Project

struct Project: Codable, Equatable {
    let id: String
    var name: String
    var objective: String?
    var constraints: String?
    var startedAt: Date?
    var dueAt: Date?
    var notes: String?
    let createdAt: Date
    var updatedAt: Date

    init(
        id: String = UUID().uuidString,
        name: String,
        objective: String? = nil,
        constraints: String? = nil,
        startedAt: Date? = nil,
        dueAt: Date? = nil,
        notes: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.objective = objective
        self.constraints = constraints
        self.startedAt = startedAt
        self.dueAt = dueAt
        self.notes = notes
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
    }
}

// MARK: - KnowledgeDocument

/// A document imported into the knowledge base: something with bytes and a
/// checksum, not a meeting recording (those are `meeting`/`segment` rows,
/// imported straight from `MeetingStore`).
struct KnowledgeDocument: Codable, Equatable {
    let id: String
    var title: String
    var sourcePath: String?
    /// Hex-encoded SHA-256 of the source bytes at `extractedAt`. This is
    /// what makes re-importing the same file a no-op and a changed file a
    /// new extraction rather than a silent overwrite.
    let checksum: String
    let extractedAt: Date
    let byteCount: Int
    var projectID: String?
    var personID: String?

    init(
        id: String = UUID().uuidString,
        title: String,
        sourcePath: String? = nil,
        checksum: String,
        extractedAt: Date = Date(),
        byteCount: Int,
        projectID: String? = nil,
        personID: String? = nil
    ) {
        self.id = id
        self.title = title
        self.sourcePath = sourcePath
        self.checksum = checksum
        self.extractedAt = extractedAt
        self.byteCount = byteCount
        self.projectID = projectID
        self.personID = personID
    }
}

// MARK: - Claim

/// Where a claim stands in its own life cycle.
///
/// `.proposed` is where every claim starts. Nothing moves it to any other
/// state except the matching method on `Claim` (`confirm()`, `reject()`,
/// `markSuperseded(by:)`) or the store method that wraps it
/// (`KnowledgeStore.supersedeClaim(_:with:)`) - there is deliberately no
/// public setter for `Claim.status`, because a person clicking "confirm" is
/// the only thing that should ever be able to produce a `.confirmed` claim.
enum ClaimStatus: String, Codable, Equatable {
    case proposed
    case confirmed
    case rejected
    case superseded
}

/// A single asserted fact, always tied to the segment(s) and/or document
/// chunk(s) it came from.
///
/// A claim with an empty `segmentIDs` **and** an empty `chunkIDs` cites
/// nothing and is not a claim - it cannot be constructed. Either kind of
/// citation alone is enough: a claim can stand entirely on speech, entirely
/// on a document, or on both at once. `confidence` follows the same rule the
/// segment pipeline already uses for `sttConfidence`/`diarizationConfidence`
/// (`MeetingSegment`): recorded when something actually produced a number,
/// `nil` otherwise, never invented to fill the field.
struct Claim: Codable, Equatable {
    let id: String
    var text: String
    var meetingID: String?
    var segmentIDs: [String]
    /// `DocumentChunk.id`s this claim cites. A chunk can be replaced out
    /// from under a claim - a document re-ingested with different bytes
    /// gets new chunks - so a chunk id here is not a guarantee the chunk
    /// still exists; `KnowledgeStore.orphanedChunkIDs(for:)` is how a
    /// caller finds out whether it still does.
    var chunkIDs: [String]
    var speakerID: String?
    var personID: String?
    let extractedAt: Date
    var confidence: Double?
    private(set) var status: ClaimStatus
    /// The id of the claim this one replaces, when it exists because it
    /// supersedes an older claim. `nil` for a claim proposed on its own.
    private(set) var supersedesID: String?
    private(set) var lastEditedAt: Date?

    /// Refuses a claim that cites neither a segment nor a chunk. This is
    /// the only ordinary way to make a `Claim`: it always starts
    /// `.proposed`, exactly like a person's first read of an extracted
    /// sentence before anyone has looked at it.
    init?(
        id: String = UUID().uuidString,
        text: String,
        meetingID: String? = nil,
        segmentIDs: [String] = [],
        chunkIDs: [String] = [],
        speakerID: String? = nil,
        personID: String? = nil,
        extractedAt: Date = Date(),
        confidence: Double? = nil,
        supersedesID: String? = nil
    ) {
        guard !segmentIDs.isEmpty || !chunkIDs.isEmpty else { return nil }
        self.id = id
        self.text = text
        self.meetingID = meetingID
        self.segmentIDs = segmentIDs
        self.chunkIDs = chunkIDs
        self.speakerID = speakerID
        self.personID = personID
        self.extractedAt = extractedAt
        self.confidence = confidence
        self.status = .proposed
        self.supersedesID = supersedesID
        self.lastEditedAt = nil
    }

    /// Rebuilds a claim exactly as a row in `KnowledgeStore` already read it
    /// back - in *any* status, including `.confirmed` - because reading a
    /// stored row is not the same act as a person confirming it, and must
    /// not be forced through `confirm()`'s guard (there is none to force
    /// through; this initializer is the one place besides those methods
    /// that may set `status` directly, and it exists only for
    /// `KnowledgeStore` to reconstruct what SQLite already holds).
    init(
        rehydrating id: String,
        text: String,
        meetingID: String?,
        segmentIDs: [String],
        chunkIDs: [String],
        speakerID: String?,
        personID: String?,
        extractedAt: Date,
        confidence: Double?,
        status: ClaimStatus,
        supersedesID: String?,
        lastEditedAt: Date?
    ) {
        self.id = id
        self.text = text
        self.meetingID = meetingID
        self.segmentIDs = segmentIDs
        self.chunkIDs = chunkIDs
        self.speakerID = speakerID
        self.personID = personID
        self.extractedAt = extractedAt
        self.confidence = confidence
        self.status = status
        self.supersedesID = supersedesID
        self.lastEditedAt = lastEditedAt
    }

    /// The click that a person makes when a proposed claim is correct.
    mutating func confirm(at date: Date = Date()) {
        status = .confirmed
        lastEditedAt = date
    }

    /// The click that a person makes when a proposed claim is wrong.
    mutating func reject(at date: Date = Date()) {
        status = .rejected
        lastEditedAt = date
    }

    /// Retires this claim because `newClaimID` now says the same thing
    /// better (or differently). Called on the *old* claim; the new claim
    /// carries `supersedesID` pointing back at this one's id, so both
    /// remain readable and the relationship reads in either direction.
    mutating func markSuperseded(by newClaimID: String, at date: Date = Date()) {
        status = .superseded
        lastEditedAt = date
    }
}

// MARK: - KnowledgeTask

enum KnowledgeTaskStatus: String, Codable, Equatable {
    case open
    case done
    case dropped
}

/// A commitment with an owner, a state and a source - what "Commitments" and
/// "My actions" in a meeting summary turn into once they are more than
/// prose. Every task enters `.open`; nothing else can produce `.done` or
/// `.dropped` except the matching method below (`complete()`, `drop()`,
/// `reopen()`) - same discipline as `Claim.status`, and for the same
/// reason: a state that can be set from anywhere can be set by accident.
///
/// `sourceSegmentIDs` is the citation - a task extracted from a transcript
/// without at least one real segment id is discarded before it ever reaches
/// this initializer (see `TaskExtraction`), the same rule `Claim` enforces
/// for itself at construction. A hand-entered task (a person typing their
/// own to-do, not something the model read out of speech) legitimately has
/// none, so this initializer does not refuse an empty array the way
/// `Claim.init` refuses empty citations - only extraction does.
struct KnowledgeTask: Codable, Equatable {
    let id: String
    var text: String
    var ownerPersonID: String?
    private(set) var status: KnowledgeTaskStatus
    var dueAt: Date?
    var sourceClaimID: String?
    var sourceSegmentIDs: [String]
    let createdAt: Date

    init(
        id: String = UUID().uuidString,
        text: String,
        ownerPersonID: String? = nil,
        status: KnowledgeTaskStatus = .open,
        dueAt: Date? = nil,
        sourceClaimID: String? = nil,
        sourceSegmentIDs: [String] = [],
        createdAt: Date = Date()
    ) {
        self.id = id
        self.text = text
        self.ownerPersonID = ownerPersonID
        self.status = status
        self.dueAt = dueAt
        self.sourceClaimID = sourceClaimID
        self.sourceSegmentIDs = sourceSegmentIDs
        self.createdAt = createdAt
    }

    /// The click that marks a task done. The only way `status` reaches
    /// `.done`.
    mutating func complete() {
        status = .done
    }

    /// The click that marks a task dropped. The record stays exactly as
    /// readable as an open or done one - a dropped task is evidence someone
    /// decided not to do it, not something that disappears. The only way
    /// `status` reaches `.dropped`.
    mutating func drop() {
        status = .dropped
    }

    /// Reopens a task that was marked `.done` or `.dropped`. The only way
    /// `status` returns to `.open` after leaving it.
    mutating func reopen() {
        status = .open
    }
}

// MARK: - Task provenance

/// What `KnowledgeStore.taskProvenance(_:)` hands back for one task: the
/// segments it cites, and what those segments themselves say about where
/// and by whom - never a separate record that could drift from the
/// segments, because it is read from them fresh every time.
struct TaskProvenance: Equatable {
    let segments: [MeetingSegment]
    let meeting: KnowledgeStore.StoredMeeting?
    /// The diarizer speaker label(s) (`MeetingSegment.speakerID`) behind
    /// the cited segments. Plural, and not resolved to a `Person`, because
    /// a task can cite segments spoken by more than one label and this is
    /// meant to show exactly what was said, not a guess at who it was.
    let speakerIDs: [String]
}

// MARK: - DocumentChunk

/// One piece of a `KnowledgeDocument`'s extracted text, sized for
/// retrieval: roughly 800-1200 characters, split on paragraph boundaries
/// where possible and never mid-word (see `DocumentIngest.chunk`).
///
/// `startOffset`/`endOffset` are UTF-16 offsets into the document's
/// extracted text, the same unit `NSRange`/`NSString` use throughout
/// Foundation - so a caller can always recover this chunk's exact
/// substring from the full text without a second search. Adjacent chunks
/// overlap by design (`DocumentIngest.overlapCharacters`), so
/// `startOffset` does not equal the previous chunk's `endOffset`.
struct DocumentChunk: Codable, Equatable {
    let id: String
    let documentID: String
    let ordinal: Int
    let startOffset: Int
    let endOffset: Int
    let text: String

    init(
        id: String = UUID().uuidString,
        documentID: String,
        ordinal: Int,
        startOffset: Int,
        endOffset: Int,
        text: String
    ) {
        self.id = id
        self.documentID = documentID
        self.ordinal = ordinal
        self.startOffset = startOffset
        self.endOffset = endOffset
        self.text = text
    }
}

// MARK: - Search

/// One hit from `KnowledgeStore.search`, naming what it matched - a hit that
/// is only text is not a citation, the same rule `MeetingSearch.Hit` already
/// follows for segment-only search.
struct KnowledgeHit: Equatable {
    enum Source: String, Equatable, Hashable {
        case segment
        case claim
        case document
        case chunk
    }

    let source: Source
    let id: String
    let text: String
    let meetingID: String?
    var projectID: String?
    /// Set only for `.chunk` hits: the title of the `KnowledgeDocument` this
    /// chunk came from, so a citation can name the document, not just show
    /// a floating snippet of it.
    var documentTitle: String?
    /// Set only for `.chunk` hits: the chunk's ordinal within its document,
    /// so a citation can say where in the document the hit came from.
    var chunkOrdinal: Int?

    init(
        source: Source,
        id: String,
        text: String,
        meetingID: String?,
        projectID: String?,
        documentTitle: String? = nil,
        chunkOrdinal: Int? = nil
    ) {
        self.source = source
        self.id = id
        self.text = text
        self.meetingID = meetingID
        self.projectID = projectID
        self.documentTitle = documentTitle
        self.chunkOrdinal = chunkOrdinal
    }
}

// MARK: - Contradiction

/// Whether a claim's text reads as an assertion or its negation - the
/// cheap, local half of `KnowledgeStore.contradictions()`'s "same subject,
/// opposite polarity" heuristic. See `ClaimExtraction.polarity(of:)` for how
/// this is decided and what it misses.
enum ClaimPolarity: Equatable {
    case affirmative
    case negated
}

/// A pair of live claims (`.proposed` or `.confirmed`) that
/// `KnowledgeStore.contradictions()` flagged as unable to both be true - the
/// question the store hands to a person, not an answer it computes itself.
/// Nothing here resolves the pair; that stays `supersedeClaim`, called by a
/// human who looked at both.
struct ClaimContradiction: Equatable {
    let first: Claim
    let second: Claim
    /// The words the "same subject" half of the heuristic matched on -
    /// carried along so a person (or a test) can see why the pair was
    /// flagged, not just that it was.
    let sharedSubjectWords: Set<String>
}

// MARK: - Import

/// What `KnowledgeStore.importMeetings`/`rebuild` actually did, so a caller
/// (and a test) can tell "nothing new" from "nothing happened because it
/// broke".
struct ImportReport: Equatable {
    var meetingsSeen: Int = 0
    var segmentsImported: Int = 0
    var segmentsSkipped: Int = 0
    var skipReasons: [String] = []
}
