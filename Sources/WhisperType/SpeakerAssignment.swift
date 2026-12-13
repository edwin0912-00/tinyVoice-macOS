import Foundation

/// One row of the after-meeting speaker review: what a person needs in order
/// to put a name to a voice, and nothing more.
///
/// Built only from the system lane. The mic lane is `You` by definition
/// (see `MeetingCoordinator.buildMicSegments` and the invariant in
/// `CLAUDE.md`) - there is no one to identify there, so it never appears in
/// this list.
struct SpeakerReviewRow: Equatable {
    /// The diarizer's own label for this voice within this one meeting -
    /// "Speaker 1", "Speaker 2" and so on (`MeetingDiarizer.label`). It means
    /// nothing across meetings, which is exactly why `SpeakerDirectory`
    /// exists; within this row it doubles as the neutral, no-name-assumed
    /// label a review shows before anyone has clicked anything.
    let speakerID: String
    let segmentCount: Int
    let totalTalkSeconds: Double
    /// The profile this speaker is already attached to in *this* meeting, if
    /// any - read straight off `MeetingSegment.profileID`. Non-nil means
    /// "already assigned".
    let assignedProfileID: String?
    /// The strongest known-voice match worth mentioning, or nil. A hint
    /// never assigns anything by itself; see `SpeakerAssignment.suggestionThreshold`
    /// for what "worth mentioning" means, and `SpeakerAssignment.review` for
    /// why at most one speaker per meeting ever carries a hint for a given
    /// profile.
    let hint: SpeakerHint?

    /// Same value as `speakerID`, spelled out for callers that want to say
    /// "the neutral label" rather than "the speaker id".
    var label: String { speakerID }

    var isAssigned: Bool { assignedProfileID != nil }
}

struct SpeakerHint: Equatable {
    let profileID: String
    let profileName: String?
    let score: Float
}

/// Turns the after-meeting review into something a person can act on, and
/// carries out exactly what their click said to do. Nothing in this file
/// runs on its own: every mutation here (`assign`, `createProfile`,
/// `unassign`, `rename`) is the direct result of an explicit call a person's
/// click in `SpeakerNamingWindowController` would make. Building `review` or
/// computing a hint never writes anything.
enum SpeakerAssignment {

    /// Below this cosine similarity a hint is not shown at all, rather than
    /// shown weakly.
    ///
    /// Reuses `SpeakerDirectory.matchThreshold` (0.62) instead of inventing a
    /// second number. That threshold already draws the line between "same
    /// person, different room" and "different person" for the *automatic*
    /// voice-print merge in `SpeakerDirectory.observe` - and a hint here is
    /// strictly less consequential than that merge, since nothing happens
    /// until a person clicks it. There is no measured reason to hold a
    /// non-committing suggestion to a stricter bar than a committing,
    /// automatic one.
    static let suggestionThreshold: Float = SpeakerDirectory.matchThreshold

    // MARK: - Review

    /// Builds the review for one meeting: every distinct system-lane
    /// speaker, sorted by how much they talked (most first), each with a
    /// hint only when one is confident and not already claimed by someone
    /// who matches it better.
    ///
    /// `embeddings` is the per-meeting voice print for each `speakerID`
    /// (`"Speaker 1"` → the embedding of their longest turn), keyed exactly
    /// like `MeetingSegment.speakerID`. It is supplied by the caller rather
    /// than recomputed here because nothing on disk keeps a meeting-local
    /// speaker's embedding once the meeting has been filed (`segments.jsonl`
    /// stores no embedding, by design - see `MeetingSegment`); a caller with
    /// no embeddings for this meeting still gets a complete, honest review,
    /// just with `hint` always nil rather than a fabricated one.
    static func review(
        meetingID: String,
        store: MeetingStore,
        directory: SpeakerDirectory,
        embeddings: [String: [Float]] = [:]
    ) -> [SpeakerReviewRow] {
        let segments = store.transcript(for: meetingID).filter { $0.lane == .system }
        guard !segments.isEmpty else { return [] }

        let bySpeaker = Dictionary(grouping: segments, by: \.speakerID)

        // Every speaker's own best match, before the no-duplicate-suggestion
        // rule below is applied.
        var rawHints: [String: SpeakerHint] = [:]
        for speakerID in bySpeaker.keys {
            guard let embedding = embeddings[speakerID], !embedding.isEmpty else { continue }
            if let hint = bestMatch(for: embedding, in: directory) {
                rawHints[speakerID] = hint
            }
        }

        // If the same profile is the best match for two speakers in this
        // meeting, only the stronger of the two keeps the suggestion. The
        // weaker one gets no hint at all - not a downgraded second choice -
        // because a second-best guess is exactly the kind of weak
        // suggestion `suggestionThreshold` already exists to withhold, and
        // it would still be wrong just as often as the tie it was resolving.
        var winners: [String: SpeakerHint] = [:] // speakerID -> hint
        for (_, contenders) in Dictionary(grouping: rawHints, by: { $0.value.profileID }) {
            guard let strongest = contenders.max(by: { $0.value.score < $1.value.score }) else { continue }
            winners[strongest.key] = strongest.value
        }

        let rows = bySpeaker.map { speakerID, segs -> SpeakerReviewRow in
            let totalSeconds = segs.reduce(0.0) { $0 + Double($1.endMs - $1.startMs) / 1000.0 }
            let assignedProfileID = segs.first(where: { $0.profileID != nil })?.profileID
            return SpeakerReviewRow(
                speakerID: speakerID,
                segmentCount: segs.count,
                totalTalkSeconds: totalSeconds,
                assignedProfileID: assignedProfileID,
                hint: winners[speakerID]
            )
        }
        return rows.sorted { $0.totalTalkSeconds > $1.totalTalkSeconds }
    }

    private static func bestMatch(for embedding: [Float], in directory: SpeakerDirectory) -> SpeakerHint? {
        var best: (speaker: SpeakerDirectory.Speaker, score: Float)?
        for speaker in directory.speakers {
            let score = SpeakerDirectory.cosineSimilarity(embedding, speaker.embedding)
            guard score >= suggestionThreshold, score > (best?.score ?? -1) else { continue }
            best = (speaker, score)
        }
        guard let best else { return nil }
        return SpeakerHint(profileID: best.speaker.id, profileName: best.speaker.name, score: best.score)
    }

    // MARK: - Assignment

    /// Attaches a speaker to an existing, already-known profile: writes the
    /// profile id onto every one of that speaker's segments
    /// (`MeetingStore.assignSpeaker`), and - when a voice print for this
    /// speaker is available - folds it into that profile in `directory` so
    /// the same person is recognised in later meetings without asking again.
    ///
    /// Assigning a speaker who is already assigned simply overwrites
    /// `profileID` on their segments with the new value; there is only ever
    /// one `profileID` per segment, so a reassignment moves the speaker, it
    /// cannot duplicate them.
    @discardableResult
    static func assign(
        speaker speakerID: String,
        toProfileID profileID: String,
        meetingID: String,
        store: MeetingStore,
        directory: inout SpeakerDirectory,
        embedding: [Float]? = nil,
        at date: Date = Date()
    ) throws -> Int {
        let updated = try store.assignSpeaker(speakerID, toProfile: profileID, meetingID: meetingID)
        if let embedding {
            let seconds = talkSeconds(forSpeaker: speakerID, meetingID: meetingID, store: store)
            directory.recordVoicePrint(profileID: profileID, embedding: embedding, seconds: seconds, at: date)
        }
        return updated
    }

    /// Makes a brand new profile - a fresh, stable id, the given name, and
    /// (when available) this speaker's voice print - then assigns this
    /// speaker to it exactly as `assign` would.
    @discardableResult
    static func createProfile(
        named name: String,
        fromSpeaker speakerID: String,
        meetingID: String,
        store: MeetingStore,
        directory: inout SpeakerDirectory,
        embedding: [Float]? = nil,
        at date: Date = Date()
    ) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let profileID = UUID().uuidString
        let seconds = talkSeconds(forSpeaker: speakerID, meetingID: meetingID, store: store)
        let profile = SpeakerDirectory.Speaker(
            id: profileID,
            name: trimmed.isEmpty ? nil : trimmed,
            embedding: embedding ?? [],
            firstHeard: date,
            lastHeard: date,
            totalSeconds: seconds,
            sampleFile: nil
        )
        directory.speakers.append(profile)
        _ = try store.assignSpeaker(speakerID, toProfile: profileID, meetingID: meetingID)
        return profileID
    }

    /// Back to Unknown: clears `profileID` on every segment of this speaker.
    /// Never touches `directory` - the profile and its voice print (if this
    /// speaker was ever attached to one) are left exactly as they were, so
    /// undoing a wrong assignment in one meeting never costs the profile
    /// itself or what it has learned from other meetings.
    @discardableResult
    static func unassign(speaker speakerID: String, meetingID: String, store: MeetingStore) throws -> Int {
        try store.assignSpeaker(speakerID, toProfile: nil, meetingID: meetingID)
    }

    /// Changes a person's name in the one place it lives: the profile. No
    /// segment file is touched - segments store a profile id, never a name,
    /// precisely so this never has to rewrite them (see the invariant in
    /// `CLAUDE.md`, "A segment stores a profile id, never a name").
    static func rename(profileID: String, to name: String, directory: inout SpeakerDirectory) {
        directory.name(profileID, to: name)
    }

    private static func talkSeconds(forSpeaker speakerID: String, meetingID: String, store: MeetingStore) -> Double {
        store.transcript(for: meetingID)
            .filter { $0.speakerID == speakerID }
            .reduce(0.0) { $0 + Double($1.endMs - $1.startMs) / 1000.0 }
    }

    // MARK: - Assignment to a person

    /// Attaches a meeting speaker straight to a **person**, closing the
    /// seam between "this is a voice" and "this is somebody": reuses
    /// whichever voice this speaker's segments already carry in this
    /// meeting (exactly what `SpeakerReviewRow.assignedProfileID` already
    /// reports) when there is one, mints a fresh, stable voice id when
    /// there is none yet, writes it onto every one of that speaker's
    /// segments (`MeetingStore.assignSpeaker`, called here, never edited),
    /// and links that voice to the person (`KnowledgeStore.linkVoice`).
    ///
    /// Nothing else records the meeting as one this person was in -
    /// `KnowledgeStore.people(inMeeting:)` reads it straight back out of
    /// the segments and the link, so there is no second place for that
    /// fact to go stale, and no separate call this function needs to make
    /// to keep it true.
    ///
    /// The two writes are kept honest with each other: if the link fails
    /// (for instance `personID` names nobody `knowledge` has a `Person`
    /// row for), the segment write is rolled back to exactly what it was
    /// before this call, so a segment can never end up carrying a voice id
    /// that the knowledge store does not also know is this person's.
    @discardableResult
    static func assignToPerson(
        speaker speakerID: String,
        personID: String,
        meetingID: String,
        store: MeetingStore,
        knowledge: KnowledgeStore
    ) throws -> Int {
        let previousVoiceID = store.transcript(for: meetingID)
            .first(where: { $0.speakerID == speakerID })?.profileID
        let voiceID = previousVoiceID ?? UUID().uuidString

        let updated = try store.assignSpeaker(speakerID, toProfile: voiceID, meetingID: meetingID)
        guard updated > 0 else { return 0 }

        do {
            try knowledge.linkVoice(speakerID: voiceID, toPerson: personID)
        } catch {
            _ = try? store.assignSpeaker(speakerID, toProfile: previousVoiceID, meetingID: meetingID)
            throw error
        }
        return updated
    }

    /// Creates a brand new `Person`, links this speaker's voice to it, and
    /// assigns the segments. This is the only place in this file - and, per
    /// the invariant it closes, the only path anywhere - a name comes into
    /// existence off a click, never inferred or guessed automatically.
    ///
    /// Delegates the write-and-link half to `assignToPerson` so the two
    /// paths can never disagree about what "attached" means. If that half
    /// fails, the just-created person is removed rather than left behind
    /// with no voice and no segments - creating a person is only ever
    /// meant to happen together with attaching them to what they said.
    @discardableResult
    static func createPerson(
        named name: String,
        fromSpeaker speakerID: String,
        meetingID: String,
        store: MeetingStore,
        knowledge: KnowledgeStore,
        at date: Date = Date()
    ) throws -> Person {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let person = try knowledge.upsertPerson(Person(name: trimmed, createdAt: date))
        do {
            _ = try assignToPerson(
                speaker: speakerID, personID: person.id, meetingID: meetingID, store: store, knowledge: knowledge
            )
        } catch {
            try? knowledge.deletePerson(id: person.id)
            throw error
        }
        return person
    }
}
