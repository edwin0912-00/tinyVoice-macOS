import Foundation

/// Errors thrown by the human-correction operations on a stored transcript
/// (`editSegment`, `splitSegment`, `mergeSegments`). Each case names exactly
/// what was violated, so a caller (and a test) can tell a rejected merge from
/// a missing segment from a bad split point without parsing prose.
enum MeetingEditError: Error, Equatable, LocalizedError {
    /// No segment with this id exists for this meeting - including the case
    /// where the meeting has no `segments.jsonl` at all (an old, pre-segment
    /// meeting, or a meeting id nothing was ever recorded under).
    case segmentNotFound(segmentID: String)
    /// `atMs` was not strictly inside the segment's `(startMs, endMs)` range,
    /// so there is nothing to split there.
    case splitOutOfRange(segmentID: String, atMs: Int, startMs: Int, endMs: Int)
    /// Fewer than two segment ids were given to merge.
    case mergeNeedsAtLeastTwoSegments
    /// The requested ids are not a contiguous run in the meeting's timeline -
    /// something else sits between two of them.
    case mergeSegmentsNotAdjacent
    /// The requested segments do not all belong to the same speaker.
    case mergeSpeakersDiffer
    /// The requested segments are not all on the same capture lane.
    case mergeLanesDiffer

    var errorDescription: String? {
        switch self {
        case let .segmentNotFound(segmentID):
            return "no segment '\(segmentID)' in this meeting"
        case let .splitOutOfRange(segmentID, atMs, startMs, endMs):
            return "split point \(atMs)ms is outside segment '\(segmentID)' (\(startMs)-\(endMs)ms)"
        case .mergeNeedsAtLeastTwoSegments:
            return "merge needs at least two segment ids"
        case .mergeSegmentsNotAdjacent:
            return "only adjacent segments (nothing else between them in the timeline) may be merged"
        case .mergeSpeakersDiffer:
            return "only segments from the same speaker may be merged"
        case .mergeLanesDiffer:
            return "only segments from the same lane may be merged"
        }
    }
}

/// One entry in a meeting's undo journal: the full segment list exactly as
/// it was immediately before one editing operation. Restoring it is a plain
/// overwrite, so "undo" can never partially apply - it is either the whole
/// prior transcript back, or (on a decode failure) nothing.
///
/// This shape has never changed and does not change here. A meeting edited
/// before the bound below existed wrote lines in exactly this format, so it
/// needs no upgrade and no version tag to keep decoding: the fix for
/// unbounded growth is entirely in how many of these lines are kept, not in
/// what one line looks like.
private struct MeetingEditJournalEntry: Codable {
    let label: String
    let previousSegments: [MeetingSegment]
}

/// One line of the audit trail for an undo-journal entry that pruning has
/// discarded: which operation it was and when it was dropped. Never the
/// segments themselves - keeping those would just move the bloat this file
/// exists to bound, and undo already will not reach past the bound below.
struct MeetingEditPruneRecord: Codable, Equatable {
    let label: String
    let droppedAt: Date
}

/// Human correction of a stored transcript: editing a segment's text,
/// splitting one segment into two, merging adjacent segments, and undoing
/// the last such change.
///
/// This deliberately lives apart from `MeetingStore.swift`, which owns
/// capture (append-only writes as a meeting records). Everything here runs
/// after the fact, on a transcript that already exists, and every mutating
/// operation goes through the same `overwriteSegments` atomic-write path
/// `MeetingStore` uses for a speaker rename - there is exactly one place
/// `segments.jsonl` is ever rewritten wholesale.
///
/// **`text` is evidence and is never destroyed.** `editSegment` never
/// touches it. `splitSegment` divides it, because dividing one segment into
/// two has no other way to produce two segments' worth of original text -
/// but nothing here ever discards it outright the way an edit could.
extension MeetingStore {
    // MARK: - Edit

    /// Sets `textEdited` on one segment. `text` - what the recogniser
    /// actually heard - is never touched; it stays forever as the record of
    /// what was said, independent of any correction layered on top.
    ///
    /// Passing the empty string, or text identical to `text`, clears
    /// `textEdited` back to `nil` instead of storing a redundant copy: a
    /// correction that says nothing new is not a correction.
    func editSegment(_ segmentID: String, to text: String, meetingID: String) throws {
        var segments = readSegments(for: meetingID)
        guard let index = segments.firstIndex(where: { $0.segmentID == segmentID }) else {
            throw MeetingEditError.segmentNotFound(segmentID: segmentID)
        }

        let newEdit: String? = (text.isEmpty || text == segments[index].text) ? nil : text
        guard newEdit != segments[index].textEdited else { return } // already in this state - no-op, no journal entry

        try appendUndoEntry(segments, meetingID: meetingID, label: "editSegment(\(segmentID))")
        segments[index].textEdited = newEdit
        try overwriteSegments(segments, for: meetingID)
    }

    // MARK: - Split

    /// Splits one segment into two at `atMs`, an absolute millisecond
    /// timestamp that must fall strictly inside the segment's
    /// `(startMs, endMs)` range. Throws `splitOutOfRange` otherwise - a split
    /// point outside the segment silently doing nothing would be a much
    /// worse failure than a thrown error, since it would look like it
    /// worked.
    ///
    /// Returns the two new segments' ids, in time order
    /// `[firstHalfID, secondHalfID]`.
    ///
    /// **Design decisions, since there is no correct automatic way to split
    /// words by time:**
    ///
    /// - The first half gets `startMs...atMs`, the second gets
    ///   `atMs...endMs`. This is what makes "no gap, no overlap" true by
    ///   construction rather than by careful arithmetic - the two halves
    ///   share the single millisecond `atMs` as a boundary, one as its end,
    ///   the other as its start.
    /// - `text` is divided by the *same time fraction* `atMs` represents
    ///   within the original span, applied to its own character count, and
    ///   snapped to the nearest whitespace so a word is not cut in half. If
    ///   `textEdited` is set, it is divided the same way, independently,
    ///   using its own character count - a correction is very often a
    ///   different length and different wording than what was heard, so
    ///   reusing the split point computed for `text` would drift away from
    ///   proportional the moment the two texts diverge. There is no claim
    ///   this lands on the exact word a listener would pick by ear; it is a
    ///   reasonable default a person can immediately fix with a second edit.
    ///   A half can come out empty (e.g. splitting one word off the very
    ///   start) - that is allowed, not an error.
    /// - New ids are the original segment's id with `-a` / `-b` appended,
    ///   e.g. `meeting-…-mic-0007-a`. The existing ordinal-based id scheme
    ///   (`MeetingSegment.id`) never produces an id with a trailing
    ///   non-numeric suffix, so an `-a`/`-b` id can never collide with a
    ///   future recorded segment's id, and it is fully deterministic and
    ///   stable - splitting the same segment the same way always yields the
    ///   same two ids. Splitting an already-split half again just extends
    ///   the suffix (`…-0007-a-a`, `…-0007-a-b`); a defensive uniqueness
    ///   check still guards against any id already present, appending `-2`,
    ///   `-3`, … in the unlikely event of a real collision.
    @discardableResult
    func splitSegment(_ segmentID: String, atMs: Int, meetingID: String) throws -> [String] {
        var segments = readSegments(for: meetingID)
        guard let index = segments.firstIndex(where: { $0.segmentID == segmentID }) else {
            throw MeetingEditError.segmentNotFound(segmentID: segmentID)
        }
        let original = segments[index]
        guard atMs > original.startMs, atMs < original.endMs else {
            throw MeetingEditError.splitOutOfRange(
                segmentID: segmentID,
                atMs: atMs,
                startMs: original.startMs,
                endMs: original.endMs
            )
        }

        try appendUndoEntry(segments, meetingID: meetingID, label: "splitSegment(\(segmentID))")

        let fraction = Double(atMs - original.startMs) / Double(original.endMs - original.startMs)
        let (firstText, secondText) = Self.splitByFraction(original.text, fraction: fraction)
        var firstEdited: String?
        var secondEdited: String?
        if let edited = original.textEdited {
            let (a, b) = Self.splitByFraction(edited, fraction: fraction)
            firstEdited = a
            secondEdited = b
        }

        let existingIDs = Set(segments.map(\.segmentID))
        let firstID = Self.uniqueID("\(segmentID)-a", avoiding: existingIDs)
        let secondID = Self.uniqueID("\(segmentID)-b", avoiding: existingIDs.union([firstID]))

        let first = MeetingSegment(
            segmentID: firstID,
            meetingID: original.meetingID,
            speakerID: original.speakerID,
            profileID: original.profileID,
            startMs: original.startMs,
            endMs: atMs,
            text: firstText,
            textEdited: firstEdited,
            language: original.language,
            sttConfidence: original.sttConfidence,
            diarizationConfidence: original.diarizationConfidence,
            isPartial: original.isPartial,
            lane: original.lane,
            chunkIndex: original.chunkIndex
        )
        let second = MeetingSegment(
            segmentID: secondID,
            meetingID: original.meetingID,
            speakerID: original.speakerID,
            profileID: original.profileID,
            startMs: atMs,
            endMs: original.endMs,
            text: secondText,
            textEdited: secondEdited,
            language: original.language,
            sttConfidence: original.sttConfidence,
            diarizationConfidence: original.diarizationConfidence,
            isPartial: original.isPartial,
            lane: original.lane,
            chunkIndex: original.chunkIndex
        )

        segments.replaceSubrange(index...index, with: [first, second])
        try overwriteSegments(segments, for: meetingID)
        return [firstID, secondID]
    }

    // MARK: - Merge

    /// Merges two or more segments into one, only when every one of them is
    /// the **same speaker**, the **same lane**, and **adjacent** - meaning
    /// contiguous in the meeting's own timeline (`transcript(for:)`, sorted
    /// by `startMs`), with nothing else from anyone else sitting between
    /// them. Any other combination throws a specific error rather than
    /// silently merging something that should not be merged.
    ///
    /// The merged segment spans the earliest `startMs` to the latest
    /// `endMs`. Texts are joined with a single space, in timeline order:
    /// `text` is the join of every part's original `text` (the evidence
    /// survives, whole, inside the merge), and if any part had an edit, the
    /// merged `textEdited` is the join of every part's `displayText` (so a
    /// correction on one part is not silently dropped just because its
    /// neighbour was never touched). `sttConfidence` and
    /// `diarizationConfidence` are `nil` on the merged segment - averaging
    /// them would invent a number nothing measured, and the project's own
    /// rule for these fields is "recorded or left nil, never invented".
    ///
    /// Returns the merged segment's id, formed by joining the component ids
    /// with `+` (e.g. `id-a+id-b`) - deterministic, always unique because its
    /// parts are each already unique, and never collides with the ordinal
    /// scheme, which contains no `+`.
    @discardableResult
    func mergeSegments(_ segmentIDs: [String], meetingID: String) throws -> String {
        guard segmentIDs.count >= 2 else {
            throw MeetingEditError.mergeNeedsAtLeastTwoSegments
        }

        let timeline = transcript(for: meetingID)
        var indexByID: [String: Int] = [:]
        for (offset, segment) in timeline.enumerated() {
            indexByID[segment.segmentID] = offset
        }

        var indices: [Int] = []
        for id in segmentIDs {
            guard let index = indexByID[id] else {
                throw MeetingEditError.segmentNotFound(segmentID: id)
            }
            indices.append(index)
        }
        let sortedIndices = indices.sorted()
        for i in 1..<sortedIndices.count where sortedIndices[i] != sortedIndices[i - 1] + 1 {
            throw MeetingEditError.mergeSegmentsNotAdjacent
        }

        let group = sortedIndices.map { timeline[$0] }
        guard let speakerID = group.first?.speakerID, group.allSatisfy({ $0.speakerID == speakerID }) else {
            throw MeetingEditError.mergeSpeakersDiffer
        }
        guard let lane = group.first?.lane, group.allSatisfy({ $0.lane == lane }) else {
            throw MeetingEditError.mergeLanesDiffer
        }

        var raw = readSegments(for: meetingID)
        try appendUndoEntry(raw, meetingID: meetingID, label: "mergeSegments(\(segmentIDs.joined(separator: ",")))")

        let startMs = group.map(\.startMs).min() ?? group[0].startMs
        let endMs = group.map(\.endMs).max() ?? group[0].endMs
        let joinedText = group.map(\.text).joined(separator: " ")
        let anyEdited = group.contains { $0.textEdited != nil }
        let joinedEdited = anyEdited ? group.map(\.displayText).joined(separator: " ") : nil

        let existingIDs = Set(raw.map(\.segmentID))
        let mergedID = Self.uniqueID(group.map(\.segmentID).joined(separator: "+"), avoiding: existingIDs)

        let merged = MeetingSegment(
            segmentID: mergedID,
            meetingID: meetingID,
            speakerID: speakerID,
            profileID: group.first?.profileID ?? nil,
            startMs: startMs,
            endMs: endMs,
            text: joinedText,
            textEdited: joinedEdited,
            language: group.first?.language ?? nil,
            sttConfidence: nil,
            diarizationConfidence: nil,
            isPartial: group.contains { $0.isPartial },
            lane: lane,
            chunkIndex: group.first?.chunkIndex ?? 0
        )

        let groupIDs = Set(group.map(\.segmentID))
        raw.removeAll { groupIDs.contains($0.segmentID) }
        raw.append(merged)
        try overwriteSegments(raw, for: meetingID)
        return mergedID
    }

    // MARK: - Undo

    /// Reverts the most recent `editSegment` / `splitSegment` /
    /// `mergeSegments` call for this meeting, restoring the transcript to
    /// exactly what it was immediately before that call - not just the
    /// field the operation appeared to change.
    ///
    /// One level per call: each successful mutating call appends the
    /// pre-operation segment list to `edits.jsonl` beside `segments.jsonl`;
    /// `undoLastEdit` restores the last entry and then removes it from the
    /// journal, so calling undo twice in a row undoes two different prior
    /// operations rather than bouncing between two states. Keeping the rest
    /// of the journal around rather than clearing it on every undo is what
    /// lets a second undo fall out naturally instead of needing separate
    /// plumbing.
    ///
    /// The journal keeps at most `maxJournalEntries` operations
    /// (`appendUndoEntry` prunes the rest away as it appends), so undo
    /// reaches back exactly that many operations, not the whole editing
    /// history of the meeting. That is a reduction from before, when nothing
    /// was ever pruned and undo could in principle reach all the way back to
    /// the first edit ever made - at the cost of a full copy of the
    /// transcript sitting on disk for every single edit, forever, which is
    /// the defect this bound exists to fix. `maxJournalEntries` operations of
    /// undo is far more than a real correction session uses in one sitting,
    /// and what falls off the far end is not silently gone: see
    /// `prunedEditRecords`.
    ///
    /// Returns `false`, without throwing, when there is nothing to undo:
    /// no journal file, an empty one, or (defensively) a line that fails to
    /// decode. A meeting with no edits is not an error state.
    @discardableResult
    func undoLastEdit(meetingID: String) throws -> Bool {
        let url = editsURL(for: meetingID)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return false }
        var lines = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        guard let lastLine = lines.last else { return false }
        guard let entry = try? JSONDecoder().decode(MeetingEditJournalEntry.self, from: Data(lastLine.utf8)) else {
            return false
        }

        try overwriteSegments(entry.previousSegments, for: meetingID)

        lines.removeLast()
        if lines.isEmpty {
            try? FileManager.default.removeItem(at: url)
        } else {
            try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        }
        return true
    }

    // MARK: - Journal

    /// How many operations `edits.jsonl` keeps. A chosen bound, not a
    /// measurement: a correction session fixes the handful of things a
    /// listener actually noticed, not every edit ever made to a meeting, and
    /// twenty operations of undo is already far past what one sitting uses.
    /// Whatever is dropped beyond this is recorded, never just discarded -
    /// see `recordPruned` and `prunedEditRecords`.
    static let maxJournalEntries = 20

    private func editsURL(for meetingID: String) -> URL {
        directory(forMeetingID: meetingID).appendingPathComponent("edits.jsonl")
    }

    private func prunedEditsURL(for meetingID: String) -> URL {
        directory(forMeetingID: meetingID).appendingPathComponent("edits-pruned.jsonl")
    }

    /// Appends the segment list as it stood *before* an operation to the
    /// journal, so `undoLastEdit` can restore it verbatim, then bounds the
    /// journal to `maxJournalEntries`. The prune happens here, synchronously,
    /// right after the entry that might have pushed the count over the
    /// bound is durably written - never on a timer that could race a second
    /// writer, and never before the new entry exists, so the operation being
    /// journaled right now is never itself at risk of being the one pruned.
    private func appendUndoEntry(_ previousSegments: [MeetingSegment], meetingID: String, label: String) throws {
        let dir = directory(forMeetingID: meetingID)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let entry = MeetingEditJournalEntry(label: label, previousSegments: previousSegments)
        var data = try JSONEncoder().encode(entry)
        data.append(0x0A)
        let url = editsURL(for: meetingID)
        if FileManager.default.fileExists(atPath: url.path) {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } else {
            try data.write(to: url, options: .atomic)
        }
        try pruneJournalIfNeeded(meetingID: meetingID)
    }

    /// Trims `edits.jsonl` down to the newest `maxJournalEntries` lines,
    /// recording the label and moment of anything dropped before it is
    /// dropped.
    ///
    /// Every line is decoded first, and if even one fails, pruning stops
    /// there and the file is left exactly as it was - oversized, but intact.
    /// A line that will not decode means the true count of entries can no
    /// longer be trusted, and guessing at a boundary in that state is
    /// exactly the silent truncation this must never do. The oversized file
    /// still answers `undoLastEdit` correctly regardless of its length,
    /// since that call only ever looks at the last line.
    private func pruneJournalIfNeeded(meetingID: String) throws {
        let url = editsURL(for: meetingID)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        guard lines.count > Self.maxJournalEntries else { return }

        var decoded: [MeetingEditJournalEntry] = []
        decoded.reserveCapacity(lines.count)
        let decoder = JSONDecoder()
        for line in lines {
            guard let entry = try? decoder.decode(MeetingEditJournalEntry.self, from: Data(line.utf8)) else {
                return
            }
            decoded.append(entry)
        }

        let dropCount = decoded.count - Self.maxJournalEntries
        guard dropCount > 0 else { return }

        // The audit record is written before the journal is trimmed: if
        // recording the drop fails, the journal must stay whole rather than
        // lose entries nothing ever wrote down.
        try recordPruned(decoded.prefix(dropCount).map(\.label), meetingID: meetingID)

        let kept = lines.suffix(Self.maxJournalEntries).joined(separator: "\n") + "\n"
        try kept.write(to: url, atomically: true, encoding: .utf8)
    }

    /// Appends one audit line per journal entry `pruneJournalIfNeeded` is
    /// about to drop: the operation's label and the moment it left the
    /// journal, never the segments it carried - those are the bulk this
    /// whole mechanism exists to bound, and once an entry is beyond
    /// `maxJournalEntries` steps back, undo was never going to reach it
    /// anyway.
    private func recordPruned(_ labels: [String], meetingID: String) throws {
        guard !labels.isEmpty else { return }
        let now = Date()
        let encoder = JSONEncoder()
        var data = Data()
        for label in labels {
            data.append(try encoder.encode(MeetingEditPruneRecord(label: label, droppedAt: now)))
            data.append(0x0A)
        }
        let dir = directory(forMeetingID: meetingID)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = prunedEditsURL(for: meetingID)
        if FileManager.default.fileExists(atPath: url.path) {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } else {
            try data.write(to: url, options: .atomic)
        }
    }

    /// Every undo-journal entry ever pruned away for this meeting, in the
    /// order they were dropped. Empty when nothing has been pruned - the
    /// common case, since `maxJournalEntries` is generous for a normal
    /// editing session. This is the audit trail that makes a bounded journal
    /// not a silent one: the segments are gone once an entry falls off the
    /// far end, but the fact that it happened, what it was, and when is not.
    func prunedEditRecords(meetingID: String) -> [MeetingEditPruneRecord] {
        let url = prunedEditsURL(for: meetingID)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let decoder = JSONDecoder()
        return text.split(separator: "\n", omittingEmptySubsequences: true).compactMap {
            try? decoder.decode(MeetingEditPruneRecord.self, from: Data($0.utf8))
        }
    }

    // MARK: - Text splitting helper (private)

    /// Splits `text` at the character offset nearest `fraction` of its
    /// length, snapped outward to the nearest whitespace so a word is not
    /// cut in half when one exists nearby. Both halves are trimmed of the
    /// whitespace that separated them. Falls back to a raw (possibly
    /// mid-word) split only when the text has no whitespace at all.
    fileprivate static func splitByFraction(_ text: String, fraction: Double) -> (String, String) {
        guard !text.isEmpty else { return ("", "") }
        let chars = Array(text)
        let raw = Int((Double(chars.count) * fraction).rounded())
        let clamped = min(max(raw, 0), chars.count)

        var splitIndex = clamped
        if let whitespaceIndex = nearestWhitespaceIndex(chars, around: clamped) {
            let first = String(chars[0..<whitespaceIndex]).trimmingCharacters(in: .whitespaces)
            let second = String(chars[(whitespaceIndex + 1)...]).trimmingCharacters(in: .whitespaces)
            return (first, second)
        }
        splitIndex = clamped
        let first = String(chars[0..<splitIndex]).trimmingCharacters(in: .whitespaces)
        let second = String(chars[splitIndex...]).trimmingCharacters(in: .whitespaces)
        return (first, second)
    }

    private static func nearestWhitespaceIndex(_ chars: [Character], around index: Int) -> Int? {
        guard !chars.isEmpty else { return nil }
        var offset = 0
        while offset <= chars.count {
            let left = index - offset
            if left >= 0, left < chars.count, chars[left].isWhitespace { return left }
            let right = index + offset
            if right >= 0, right < chars.count, chars[right].isWhitespace { return right }
            offset += 1
        }
        return nil
    }

    private static func uniqueID(_ candidate: String, avoiding existing: Set<String>) -> String {
        guard existing.contains(candidate) else { return candidate }
        var n = 2
        while existing.contains("\(candidate)-\(n)") { n += 1 }
        return "\(candidate)-\(n)"
    }
}
