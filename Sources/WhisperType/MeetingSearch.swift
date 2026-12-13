import Foundation

/// Full-text search across every stored meeting's segments.
///
/// Kept as its own file rather than folded into `MemoryWorkspace`: that file
/// already owns one corpus (dictation history, `TranscriptLog`) and one UI
/// contract (`Result`, the model-answer window). Meeting search has a
/// different corpus (segments, spread across many meeting directories) and a
/// different contract (a list of citations, no model call, no window text) -
/// bolting that onto `MemoryWorkspace` would make one file own two unrelated
/// shapes of "search". What it must not have is a *second ranking scheme*:
/// scoring reuses `MemoryWorkspace.rankItems`, the same IDF-weighted stemmed
/// ranking dictation search already runs, so the app has one notion of
/// relevance, not two that quietly disagree.
final class MeetingSearch {

    /// One matching segment, together with everything needed to show where
    /// it came from - a hit that is only text is not a citation.
    struct Hit: Equatable {
        let segmentID: String
        let meetingID: String
        let meetingDate: Date
        /// The person's name when the segment carries a `profileID` that
        /// resolves in the given `SpeakerDirectory`, otherwise the neutral
        /// diarizer label (`segment.speakerID`, e.g. "Speaker 1") - the same
        /// fallback `MeetingWindowController.speakerLabel(for:)` already
        /// uses for the transcript view, so a search hit and the transcript
        /// row it came from never disagree about who is speaking.
        let speaker: String
        /// Milliseconds from the start of the meeting, matching
        /// `MeetingSegment.startMs` and how the transcript view already
        /// formats a timestamp (`MeetingWindowController.formatClock`).
        let startMs: Int
        /// `displayText`: the edited text when a human corrected this
        /// segment, otherwise what the recogniser produced. A hit is what a
        /// person would find if they read the transcript, not a stale first
        /// draft of it.
        let text: String
    }

    private let store: MeetingStore

    /// One meeting's segments, cached, plus what is needed to notice the
    /// cache has gone stale and to place a segment in absolute time.
    private struct CachedMeeting {
        let segmentsModifiedAt: Date?
        let meetingDate: Date
        let segments: [MeetingSegment]
    }

    /// A segment paired with its meeting's start time, so the ranking has an
    /// absolute date to break ties on without every `Hit` needing to look its
    /// meeting back up.
    private struct IndexedSegment {
        let segment: MeetingSegment
        let meetingDate: Date
    }

    /// Meeting id -> cached segments. Empty at cold start; `search` builds it
    /// lazily rather than eagerly on init, so constructing a `MeetingSearch`
    /// is free and a search before any meeting exists needs no special case.
    private var cache: [String: CachedMeeting] = [:]

    init(store: MeetingStore = MeetingStore()) {
        self.store = store
    }

    /// Ranked hits for `query` across every meeting on disk.
    ///
    /// Scale: this does not re-read every meeting's `segments.jsonl` on
    /// every call. `refreshCache()` stats (not reads) each known meeting's
    /// segment file - a metadata call, not a parse - and only re-reads and
    /// re-indexes a meeting whose modification time has moved past what is
    /// cached. That is also how an edited segment's new text is picked up:
    /// `MeetingEdit`'s rewrite touches the file's mtime, so the next search
    /// notices and reloads that one meeting. A meeting that appears after the
    /// index was first built is simply a meeting id `refreshCache` has not
    /// seen before; it has no cache entry, so it is loaded on this call the
    /// same way a fresh cold start (empty `cache`) loads every meeting on its
    /// first call. Correctness therefore never depends on when a meeting
    /// showed up relative to the first search - only on `refreshCache`
    /// running before the ranking does, which every call does unconditionally.
    ///
    /// `directory` resolves `profileID` to a person's name; pass an empty
    /// `SpeakerDirectory()` (the default) to get neutral labels for every
    /// hit, e.g. in a context with no directory loaded.
    func search(_ query: String, directory: SpeakerDirectory = SpeakerDirectory(), limit: Int = 24) -> [Hit] {
        refreshCache()

        let indexed = cache.values.flatMap { cached in
            cached.segments.map { IndexedSegment(segment: $0, meetingDate: cached.meetingDate) }
        }
        guard !indexed.isEmpty else { return [] }

        // chronological: false - a search result reads in relevance order,
        // not narrative order (that is what the meeting's own transcript
        // view is for). Ties still break on recency, same rule as dictation
        // search, because `rankItems` uses the same comparator either way.
        let ranking = MemoryWorkspace.rankItems(
            indexed,
            text: { $0.segment.displayText },
            date: { $0.meetingDate.addingTimeInterval(Double($0.segment.startMs) / 1000) },
            query: query,
            limit: limit,
            chronological: false
        )

        return ranking.items.map { entry in
            Hit(
                segmentID: entry.segment.segmentID,
                meetingID: entry.segment.meetingID,
                meetingDate: entry.meetingDate,
                speaker: Self.speakerLabel(for: entry.segment, directory: directory),
                startMs: entry.segment.startMs,
                text: entry.segment.displayText
            )
        }
    }

    // MARK: - Private

    private func refreshCache() {
        let meetingIDs = store.allMeetingIDs()
        let liveMeetingIDs = Set(meetingIDs)
        cache = cache.filter { liveMeetingIDs.contains($0.key) }

        for meetingID in meetingIDs {
            let modifiedAt = store.segmentsModifiedAt(forMeetingID: meetingID)
            if let cached = cache[meetingID], cached.segmentsModifiedAt == modifiedAt {
                continue
            }
            // A meeting directory with no manifest is not one this store
            // ever produced (`startSession` always writes one first); skip
            // it rather than indexing segments with no known meeting date.
            guard let meetingDate = store.session(forMeetingID: meetingID)?.startedAt else { continue }
            cache[meetingID] = CachedMeeting(
                segmentsModifiedAt: modifiedAt,
                meetingDate: meetingDate,
                segments: store.transcript(for: meetingID)
            )
        }
    }

    /// Mirrors `MeetingWindowController.speakerLabel(for:)` exactly, so a
    /// search hit names a speaker the same way the transcript view does.
    private static func speakerLabel(for segment: MeetingSegment, directory: SpeakerDirectory) -> String {
        if let profileID = segment.profileID,
           let name = directory.speakers.first(where: { $0.id == profileID })?.name {
            return name
        }
        return segment.speakerID
    }
}
