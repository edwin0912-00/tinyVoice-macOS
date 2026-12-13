import Foundation

/// One question, every source: `MemoryWorkspace`'s dictation log,
/// `MeetingSearch`'s meeting segments, and `KnowledgeBrowser`'s claims and
/// document chunks, ranked together instead of as three separate answers a
/// caller has to already know which haystack to ask.
///
/// This file owns no storage and adds no new notion of relevance - it calls
/// into the three searches that already exist and reuses the same
/// IDF-weighted-stem scoring `MemoryWorkspace.rankItems` runs for both
/// dictation and meeting search today (see that function's own doc comment
/// for why a second scoring scheme is a bug waiting to be filed as "search
/// is inconsistent").
///
/// ## Making the scores comparable
///
/// `MemoryWorkspace.rankItems` weighs a term by how rare it is **in
/// whatever corpus it is handed** (`log((total + 1) / (documentFrequency +
/// 1))`). That is exactly why a dictation score and a meeting-segment score
/// are not comparable as they stand: `MemoryWorkspace.rank` scores
/// dictation entries against a corpus of dictation entries, and
/// `MeetingSearch.search` scores segments against a corpus of segments -
/// two different totals, two different document-frequency tables, for
/// what might be the same word. Sitting a "0.8" from one next to a "0.3"
/// from the other means nothing; and `KnowledgeStore.search`'s ranking
/// (SQLite FTS5's bm25 `rank`) is not even a number this codebase reads
/// back - `KnowledgeHit` doesn't carry one.
///
/// The fix here is the second of the two honest answers the brief names:
/// **re-scoring everything with one function**, rather than normalising
/// three incompatible numbers after the fact. `search(_:limit:)` pools
/// every candidate from every source into one list first, and
/// `unifiedScore` scores that pooled list once, building a single
/// document-frequency table across all of it. A dictation hit and a
/// meeting hit sitting in that pool were weighed against the same
/// denominator, so "this beats that" means the same thing for both.
///
/// `unifiedScore` is not a new formula: it is the exact loop
/// `MemoryWorkspace.rankItems` runs, built only from that type's public
/// pieces (`tokens`, `stem`, `minimumUsefulWeight`) - kept line-for-line
/// close to the original so a change there is easy to notice as drift from
/// here. It has to be a copy rather than a call, for two reasons:
/// `rankItems` returns the final ordered items and the winning terms
/// (`GenericRanking`), never a per-item score, and `MemoryWorkspace.swift`
/// is on the read-and-call, never-edit list for this task, so a scored
/// variant cannot be added to it. `KnowledgeStore`'s own FTS5 pass is used
/// only to *retrieve* claim and document-chunk candidates (what FTS5 is
/// fast at); its `rank` ordering is discarded and every candidate is
/// re-ranked by `unifiedScore` the same way.
///
/// ## Deduplication
///
/// A meeting segment is indexed twice at the storage layer: once as the
/// meeting transcript `MeetingSearch` reads directly, and again inside
/// `KnowledgeStore` (`KnowledgeStore.importMeetings`, source `.segment`),
/// which exists so a segment can be cited by a claim. Asking both for
/// "matching segments" would return the same segment twice under two
/// different source labels. `search(_:limit:)` never asks
/// `KnowledgeBrowser` for `.segment` hits at all - `MeetingSearch` already
/// covers every segment, with a richer citation (speaker, timestamp) than
/// the knowledge index carries - so the duplicate can't arise by
/// construction. A defensive key-based dedup still runs underneath in case
/// two sources ever name the same underlying id for some other reason.
final class UnifiedSearch {

    /// Where a hit came from, in the shape each source can actually prove -
    /// never a value invented to fill a field a source has no way to
    /// answer. All-nil is the correct, non-fabricated citation for
    /// `.dictation`: its only provenance is its own timestamp, already
    /// carried by `UnifiedHit.when`, not an unresolved lookup.
    ///
    /// `claimID` exists only for `.claim` hits - `hit.id` from
    /// `KnowledgeBrowser.search`, which is `claim.id` (see
    /// `KnowledgeStore.proposeClaim`'s own indexing call). `nil` for every
    /// other source, same as every other field here: a meeting segment, a
    /// dictation entry and a document chunk have no claim to point back to,
    /// and inventing one would be exactly the fabricated provenance this
    /// type's own rule refuses.
    ///
    /// `segmentIDs` carries every segment a hit can prove, not just the
    /// first: for a `.meetingSegment` hit that is the one segment
    /// `MeetingSearch` matched, and for a `.claim` hit it is
    /// `claim.segmentIDs` in full. Nothing outside this file reads this
    /// field (checked: `AssistantContext.swift` is the only caller, and it
    /// already carries the same shape through), so there was no cost to
    /// carrying the whole list instead of inventing a second, differently-
    /// named field for "the rest of them".
    struct Citation: Equatable {
        let meetingID: String?
        let claimID: String?
        let segmentIDs: [String]
        let speaker: String?
        let startMs: Int?
        let documentTitle: String?
        let chunkOrdinal: Int?

        static let none = Citation(meetingID: nil, claimID: nil, segmentIDs: [], speaker: nil, startMs: nil, documentTitle: nil, chunkOrdinal: nil)
    }

    struct UnifiedHit: Equatable {
        enum Source: Equatable {
            case dictation
            case meetingSegment
            case claim
            case documentChunk
        }

        let source: Source
        let text: String
        let when: Date
        let citation: Citation
        let score: Double
    }

    /// One candidate pulled from any source, normalised to the shape
    /// `unifiedScore` and the final citation-building step both need.
    private struct Candidate {
        let source: UnifiedHit.Source
        /// What a window shows.
        let displayText: String
        /// What is actually indexed and scored - for dictation this
        /// includes the raw text alongside the corrected text, mirroring
        /// `MemoryWorkspace.rank`'s own `text:` closure exactly, so a
        /// dictation candidate is tokenised the same way here as it would
        /// be by dictation search on its own.
        let matchText: String
        let when: Date
        let citation: Citation
        /// Identifies this candidate across sources for the defensive
        /// dedup pass - not shown to a caller.
        let dedupKey: String
    }

    private let meetingSearch: MeetingSearch
    private let knowledgeBrowser: KnowledgeBrowser
    /// A second, independent connection to the same knowledge database
    /// `knowledgeBrowser` already opened. `KnowledgeBrowser` does not expose
    /// the `KnowledgeStore` it wraps (by design - see its own doc comment),
    /// and a claim's or a chunk's date isn't part of `KnowledgeHit` either,
    /// so resolving "when" for those two sources needs a store handle of
    /// its own. `nil` when it could not be opened; every claim and chunk
    /// candidate is then dropped rather than shown with a fabricated date -
    /// see `claimDetail(for:)` and `chunkDocument(for:)`.
    private let knowledgeStore: KnowledgeStore?
    private let directory: SpeakerDirectory
    /// Supplies the dictation corpus. Defaults to the real retained
    /// history; tests inject a fixed array instead so nothing here ever
    /// touches `~/Library/Application Support/AED Whisper` from a test.
    private let dictationEntries: () -> [TranscriptLog.Entry]

    init(
        meetingSearch: MeetingSearch = MeetingSearch(),
        knowledgeBrowser: KnowledgeBrowser = KnowledgeBrowser(),
        knowledgeStore: KnowledgeStore? = UnifiedSearch.openDefaultKnowledgeStore(),
        directory: SpeakerDirectory = SpeakerDirectory(),
        dictationEntries: @escaping () -> [TranscriptLog.Entry] = UnifiedSearch.defaultDictationEntries
    ) {
        self.meetingSearch = meetingSearch
        self.knowledgeBrowser = knowledgeBrowser
        self.knowledgeStore = knowledgeStore
        self.directory = directory
        self.dictationEntries = dictationEntries
    }

    private static func defaultDictationEntries() -> [TranscriptLog.Entry] {
        let now = Date()
        return TranscriptLog.entries(since: now.addingTimeInterval(-TranscriptLog.retention), now: now)
    }

    /// Mirrors `KnowledgeBrowser`'s own private `defaultDatabaseURL()`
    /// exactly (same "AED Whisper" directory, same filename) - duplicated
    /// rather than exposed, since `KnowledgeBrowser.swift` may be called
    /// but not edited by this task.
    private static func defaultKnowledgeDatabaseURL(fileManager: FileManager = .default) -> URL {
        let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("AED Whisper/knowledge.sqlite", isDirectory: false)
    }

    private static func openDefaultKnowledgeStore() -> KnowledgeStore? {
        try? KnowledgeStore(databaseURL: defaultKnowledgeDatabaseURL())
    }

    // MARK: - Search

    /// Ranked hits across dictation, meeting segments, claims and document
    /// chunks, merged into one list. Empty for an empty query and for a
    /// query nothing matches - never a crash, never a partial answer with
    /// no explanation.
    func search(_ query: String, limit: Int = 20) -> [UnifiedHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var candidates: [Candidate] = []
        var seenKeys = Set<String>()
        func add(_ candidate: Candidate) {
            guard seenKeys.insert(candidate.dedupKey).inserted else { return }
            candidates.append(candidate)
        }

        for entry in dictationEntries() {
            add(Candidate(
                source: .dictation,
                displayText: entry.corrected,
                matchText: "\(entry.corrected) \(entry.raw)",
                when: entry.date,
                citation: .none,
                dedupKey: "dictation:\(entry.date.timeIntervalSince1970):\(entry.corrected)"
            ))
        }

        // A generous pool, not the caller's `limit`: the merged ranking
        // below is what actually decides which `limit` hits survive, so
        // under-fetching here would let a source's own internal cutoff
        // quietly out-rank a candidate `unifiedScore` would have preferred.
        for hit in meetingSearch.search(trimmed, directory: directory, limit: max(limit * 4, 50)) {
            add(Candidate(
                source: .meetingSegment,
                displayText: hit.text,
                matchText: hit.text,
                when: hit.meetingDate.addingTimeInterval(Double(hit.startMs) / 1_000),
                citation: Citation(
                    meetingID: hit.meetingID,
                    claimID: nil,
                    segmentIDs: [hit.segmentID],
                    speaker: hit.speaker,
                    startMs: hit.startMs,
                    documentTitle: nil,
                    chunkOrdinal: nil
                ),
                dedupKey: "segment:\(hit.segmentID)"
            ))
        }

        for hit in knowledgeBrowser.search(trimmed) {
            switch hit.source {
            case .segment, .document:
                // `.segment`: already covered above, see the type's doc
                // comment on deduplication. `.document`: a document's title
                // only, no body text - not one of the four kinds
                // `UnifiedHit.Source` names, so there is nothing honest to
                // return it as.
                continue

            case .claim:
                guard let claim = claimDetail(for: hit.id) else { continue }
                add(Candidate(
                    source: .claim,
                    displayText: hit.text,
                    matchText: hit.text,
                    when: claim.extractedAt,
                    citation: Citation(
                        meetingID: claim.meetingID,
                        claimID: hit.id,
                        segmentIDs: claim.segmentIDs,
                        speaker: claim.speakerID,
                        startMs: nil,
                        documentTitle: nil,
                        chunkOrdinal: nil
                    ),
                    dedupKey: "claim:\(hit.id)"
                ))

            case .chunk:
                guard let title = hit.documentTitle,
                      let ordinal = hit.chunkOrdinal,
                      let extractedAt = chunkDocument(for: hit.id)
                else { continue } // can't say where it came from - not returned
                add(Candidate(
                    source: .documentChunk,
                    displayText: hit.text,
                    matchText: hit.text,
                    when: extractedAt,
                    citation: Citation(
                        meetingID: nil,
                        claimID: nil,
                        segmentIDs: [],
                        speaker: nil,
                        startMs: nil,
                        documentTitle: title,
                        chunkOrdinal: ordinal
                    ),
                    dedupKey: "chunk:\(hit.id)"
                ))
            }
        }

        guard !candidates.isEmpty else { return [] }

        let scored = Self.unifiedScore(candidates: candidates, query: trimmed)
        return scored
            .sorted { lhs, rhs in
                lhs.score == rhs.score ? lhs.candidate.when > rhs.candidate.when : lhs.score > rhs.score
            }
            .prefix(limit)
            .map { entry in
                UnifiedHit(
                    source: entry.candidate.source,
                    text: entry.candidate.displayText,
                    when: entry.candidate.when,
                    citation: entry.candidate.citation,
                    score: entry.score
                )
            }
    }

    // MARK: - Scoring

    /// The identical formula `MemoryWorkspace.rankItems` runs, evaluated
    /// once across the pooled multi-source candidate list. See the type's
    /// doc comment for why this exists as a copy instead of a call.
    private static func unifiedScore(candidates: [Candidate], query: String) -> [(candidate: Candidate, score: Double)] {
        let queryTerms = MemoryWorkspace.tokens(query)
        guard !queryTerms.isEmpty else { return [] }

        let documents = candidates.map { MemoryWorkspace.tokens($0.matchText) }
        let total = Double(documents.count)
        var documentFrequency: [String: Int] = [:]
        for document in documents {
            for stemmed in Set(document.map(MemoryWorkspace.stem)) {
                documentFrequency[stemmed, default: 0] += 1
            }
        }

        func weight(_ term: String) -> Double {
            let seen = Double(documentFrequency[MemoryWorkspace.stem(term)] ?? 0)
            return log((total + 1) / (seen + 1))
        }

        let weighted = queryTerms.map { ($0, weight($0)) }
        let strong = weighted.filter { $0.1 >= MemoryWorkspace.minimumUsefulWeight }
        let used = strong.isEmpty ? weighted : strong
        guard !used.isEmpty else { return [] }

        var scored: [(candidate: Candidate, score: Double)] = []
        for (candidate, document) in zip(candidates, documents) {
            var frequency: [String: Int] = [:]
            for stemmed in document.map(MemoryWorkspace.stem) { frequency[stemmed, default: 0] += 1 }

            var score = 0.0
            var matched = 0
            for (term, termWeight) in used {
                let count = frequency[MemoryWorkspace.stem(term)] ?? 0
                guard count > 0 else { continue }
                score += termWeight * (1 + log(Double(count)))
                matched += 1
            }
            guard matched > 0 else { continue }
            score *= Double(matched) / Double(used.count)
            scored.append((candidate, score))
        }
        return scored
    }

    // MARK: - Claim / chunk lookups

    /// A claim's date and citation fields are not part of `KnowledgeHit` -
    /// this reads the full `Claim` back by id to get them.
    private func claimDetail(for id: String) -> Claim? {
        guard let knowledgeStore else { return nil }
        return try? knowledgeStore.claim(id: id)
    }

    /// A document chunk has no date of its own; the document it belongs to
    /// does (`KnowledgeDocument.extractedAt`, when it was ingested).
    /// `KnowledgeStore` exposes no direct "chunk by id" lookup, so this
    /// walks every document's chunks once to find the one that owns
    /// `chunkID` - acceptable for the personal-scale corpus this app is
    /// built for (see `CLAUDE.md`), and only run for the handful of chunk
    /// hits a search actually returns, not for every chunk in the store.
    private func chunkDocument(for chunkID: String) -> Date? {
        guard let knowledgeStore else { return nil }
        guard let documents = try? knowledgeStore.allDocuments() else { return nil }
        for document in documents {
            guard let chunks = try? knowledgeStore.chunks(documentID: document.id) else { continue }
            if chunks.contains(where: { $0.id == chunkID }) {
                return document.extractedAt
            }
        }
        return nil
    }
}
