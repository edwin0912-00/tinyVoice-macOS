import XCTest
@testable import AEDWhisper

final class MeetingEditTests: XCTestCase {
    private func makeSegment(
        meetingID: String,
        lane: Lane,
        ordinal: Int,
        speakerID: String,
        startMs: Int,
        endMs: Int,
        text: String,
        textEdited: String? = nil
    ) -> MeetingSegment {
        MeetingSegment(
            segmentID: MeetingSegment.id(meetingID: meetingID, lane: lane, ordinal: ordinal),
            meetingID: meetingID,
            speakerID: speakerID,
            profileID: nil,
            startMs: startMs,
            endMs: endMs,
            text: text,
            textEdited: textEdited,
            language: "uk",
            sttConfidence: nil,
            diarizationConfidence: nil,
            isPartial: false,
            lane: lane,
            chunkIndex: ordinal
        )
    }

    private func makeStore() -> (MeetingStore, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-edit-\(UUID().uuidString)", isDirectory: true)
        return (MeetingStore(rootDirectory: root), root)
    }

    // MARK: - editSegment

    func testEditSegmentSetsTextEditedAndLeavesTextUntouched() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-edit-000001"
        let segment = makeSegment(meetingID: meetingID, lane: .mic, ordinal: 0, speakerID: "You", startMs: 0, endMs: 1000, text: "привет как дела")
        try store.writeSegments([segment], for: meetingID)

        try store.editSegment(segment.segmentID, to: "привіт як справи", meetingID: meetingID)

        let read = store.readSegments(for: meetingID)
        XCTAssertEqual(read.count, 1)
        XCTAssertEqual(read[0].text, "привет как дела")
        XCTAssertEqual(read[0].textEdited, "привіт як справи")
        XCTAssertEqual(read[0].displayText, "привіт як справи")
    }

    func testEditingToEmptyStringClearsTheEdit() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-edit-000002"
        let segment = makeSegment(meetingID: meetingID, lane: .mic, ordinal: 0, speakerID: "You", startMs: 0, endMs: 1000, text: "original", textEdited: "corrected")
        try store.writeSegments([segment], for: meetingID)

        try store.editSegment(segment.segmentID, to: "", meetingID: meetingID)

        let read = store.readSegments(for: meetingID)
        XCTAssertNil(read[0].textEdited)
        XCTAssertEqual(read[0].text, "original")
    }

    func testEditingBackToTheOriginalTextClearsTheEdit() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-edit-000003"
        let segment = makeSegment(meetingID: meetingID, lane: .mic, ordinal: 0, speakerID: "You", startMs: 0, endMs: 1000, text: "original", textEdited: "corrected")
        try store.writeSegments([segment], for: meetingID)

        try store.editSegment(segment.segmentID, to: "original", meetingID: meetingID)

        let read = store.readSegments(for: meetingID)
        XCTAssertNil(read[0].textEdited)
        XCTAssertEqual(read[0].text, "original")
    }

    func testEditingIdsNeverChange() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-edit-000004"
        let segment = makeSegment(meetingID: meetingID, lane: .mic, ordinal: 0, speakerID: "You", startMs: 0, endMs: 1000, text: "original")
        try store.writeSegments([segment], for: meetingID)

        try store.editSegment(segment.segmentID, to: "changed", meetingID: meetingID)
        try store.editSegment(segment.segmentID, to: "changed again", meetingID: meetingID)

        let read = store.readSegments(for: meetingID)
        XCTAssertEqual(read.count, 1)
        XCTAssertEqual(read[0].segmentID, segment.segmentID)
    }

    // MARK: - splitSegment

    func testSplitProducesTwoSegmentsCoveringTheOriginalWithNoGapNoOverlap() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-edit-000005"
        let segment = makeSegment(meetingID: meetingID, lane: .mic, ordinal: 0, speakerID: "You", startMs: 1000, endMs: 3000, text: "hello there friend how are you")
        try store.writeSegments([segment], for: meetingID)

        let ids = try store.splitSegment(segment.segmentID, atMs: 2000, meetingID: meetingID)
        XCTAssertEqual(ids.count, 2)

        let read = store.transcript(for: meetingID)
        XCTAssertEqual(read.count, 2)
        XCTAssertEqual(read[0].segmentID, ids[0])
        XCTAssertEqual(read[1].segmentID, ids[1])

        XCTAssertEqual(read[0].startMs, 1000)
        XCTAssertEqual(read[0].endMs, 2000)
        XCTAssertEqual(read[1].startMs, 2000)
        XCTAssertEqual(read[1].endMs, 3000)
        // No gap, no overlap: second half starts exactly where the first ends.
        XCTAssertEqual(read[0].endMs, read[1].startMs)

        // Original text survives, divided between the two halves.
        XCTAssertEqual("\(read[0].text) \(read[1].text)".trimmingCharacters(in: .whitespaces), segment.text)
        XCTAssertFalse(read[0].text.isEmpty)
        XCTAssertFalse(read[1].text.isEmpty)
    }

    func testSplitDividesTextEditedIndependentlyOfText() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-edit-000006"
        let segment = makeSegment(
            meetingID: meetingID,
            lane: .mic,
            ordinal: 0,
            speakerID: "You",
            startMs: 0,
            endMs: 2000,
            text: "raw words here",
            textEdited: "a much longer human corrected version of these words"
        )
        try store.writeSegments([segment], for: meetingID)

        let ids = try store.splitSegment(segment.segmentID, atMs: 1000, meetingID: meetingID)
        let read = store.transcript(for: meetingID)

        XCTAssertEqual(read.map(\.segmentID), ids)
        // Both halves' text and textEdited reassemble the originals.
        XCTAssertEqual("\(read[0].text) \(read[1].text)".trimmingCharacters(in: .whitespaces), segment.text)
        let joinedEdited = "\(read[0].textEdited ?? "") \(read[1].textEdited ?? "")".trimmingCharacters(in: .whitespaces)
        XCTAssertEqual(joinedEdited, segment.textEdited)
    }

    func testSplitWithoutAnEditLeavesBothHalvesWithNoTextEdited() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-edit-000007"
        let segment = makeSegment(meetingID: meetingID, lane: .mic, ordinal: 0, speakerID: "You", startMs: 0, endMs: 2000, text: "one two three four")
        try store.writeSegments([segment], for: meetingID)

        _ = try store.splitSegment(segment.segmentID, atMs: 1000, meetingID: meetingID)
        let read = store.transcript(for: meetingID)

        XCTAssertNil(read[0].textEdited)
        XCTAssertNil(read[1].textEdited)
    }

    func testSplitIDsAreStableAndDoNotCollideWithOrdinalScheme() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-edit-000008"
        let segment = makeSegment(meetingID: meetingID, lane: .mic, ordinal: 7, speakerID: "You", startMs: 0, endMs: 2000, text: "some words to split apart")
        try store.writeSegments([segment], for: meetingID)

        let ids = try store.splitSegment(segment.segmentID, atMs: 1000, meetingID: meetingID)
        XCTAssertEqual(ids[0], "\(segment.segmentID)-a")
        XCTAssertEqual(ids[1], "\(segment.segmentID)-b")
        // Neither collides with a plausible future ordinal-scheme id.
        let futureOrdinalID = MeetingSegment.id(meetingID: meetingID, lane: .mic, ordinal: 8)
        XCTAssertFalse(ids.contains(futureOrdinalID))
    }

    func testSplitOutsideTheRangeThrows() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-edit-000009"
        let segment = makeSegment(meetingID: meetingID, lane: .mic, ordinal: 0, speakerID: "You", startMs: 1000, endMs: 2000, text: "hello world")
        try store.writeSegments([segment], for: meetingID)

        XCTAssertThrowsError(try store.splitSegment(segment.segmentID, atMs: 500, meetingID: meetingID)) { error in
            XCTAssertEqual(
                error as? MeetingEditError,
                .splitOutOfRange(segmentID: segment.segmentID, atMs: 500, startMs: 1000, endMs: 2000)
            )
        }
        XCTAssertThrowsError(try store.splitSegment(segment.segmentID, atMs: 2500, meetingID: meetingID))
        // Boundary values (exactly start or exactly end) are also out of range.
        XCTAssertThrowsError(try store.splitSegment(segment.segmentID, atMs: 1000, meetingID: meetingID))
        XCTAssertThrowsError(try store.splitSegment(segment.segmentID, atMs: 2000, meetingID: meetingID))

        // Nothing was modified by the failed attempts.
        XCTAssertEqual(store.readSegments(for: meetingID), [segment])
    }

    // MARK: - mergeSegments

    func testMergingTwoAdjacentSameSpeakerSegmentsProducesOneSpanningBoth() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-edit-000010"
        let first = makeSegment(meetingID: meetingID, lane: .mic, ordinal: 0, speakerID: "You", startMs: 0, endMs: 1000, text: "hello there")
        let second = makeSegment(meetingID: meetingID, lane: .mic, ordinal: 1, speakerID: "You", startMs: 1000, endMs: 2000, text: "how are you")
        try store.writeSegments([first, second], for: meetingID)

        let mergedID = try store.mergeSegments([first.segmentID, second.segmentID], meetingID: meetingID)

        let read = store.transcript(for: meetingID)
        XCTAssertEqual(read.count, 1)
        XCTAssertEqual(read[0].segmentID, mergedID)
        XCTAssertEqual(read[0].startMs, 0)
        XCTAssertEqual(read[0].endMs, 2000)
        XCTAssertEqual(read[0].text, "hello there how are you")
        XCTAssertNil(read[0].textEdited)
        XCTAssertNil(read[0].sttConfidence)
        XCTAssertNil(read[0].diarizationConfidence)
    }

    func testMergingJoinsDisplayTextWhenAnyPartWasEdited() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-edit-000011"
        let first = makeSegment(meetingID: meetingID, lane: .mic, ordinal: 0, speakerID: "You", startMs: 0, endMs: 1000, text: "helo", textEdited: "hello")
        let second = makeSegment(meetingID: meetingID, lane: .mic, ordinal: 1, speakerID: "You", startMs: 1000, endMs: 2000, text: "world")
        try store.writeSegments([first, second], for: meetingID)

        let mergedID = try store.mergeSegments([first.segmentID, second.segmentID], meetingID: meetingID)
        let read = store.transcript(for: meetingID)

        XCTAssertEqual(read[0].segmentID, mergedID)
        XCTAssertEqual(read[0].text, "helo world")
        XCTAssertEqual(read[0].textEdited, "hello world")
        XCTAssertEqual(read[0].displayText, "hello world")
    }

    func testMergingAcrossSpeakersThrows() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-edit-000012"
        let first = makeSegment(meetingID: meetingID, lane: .system, ordinal: 0, speakerID: "Speaker 1", startMs: 0, endMs: 1000, text: "hi")
        let second = makeSegment(meetingID: meetingID, lane: .system, ordinal: 1, speakerID: "Speaker 2", startMs: 1000, endMs: 2000, text: "hello")
        try store.writeSegments([first, second], for: meetingID)

        XCTAssertThrowsError(try store.mergeSegments([first.segmentID, second.segmentID], meetingID: meetingID)) { error in
            XCTAssertEqual(error as? MeetingEditError, .mergeSpeakersDiffer)
        }
        // Nothing was modified.
        XCTAssertEqual(store.readSegments(for: meetingID), [first, second])
    }

    func testMergingAcrossLanesThrows() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-edit-000013"
        // Same speakerID value on both, but one is the mic lane (always "You"
        // in real data) and one is the system lane - lanes still differ, and
        // that alone must block the merge.
        let first = makeSegment(meetingID: meetingID, lane: .mic, ordinal: 0, speakerID: "You", startMs: 0, endMs: 1000, text: "hi")
        let second = makeSegment(meetingID: meetingID, lane: .system, ordinal: 0, speakerID: "You", startMs: 1000, endMs: 2000, text: "hello")
        try store.writeSegments([first, second], for: meetingID)

        XCTAssertThrowsError(try store.mergeSegments([first.segmentID, second.segmentID], meetingID: meetingID)) { error in
            XCTAssertEqual(error as? MeetingEditError, .mergeLanesDiffer)
        }
        XCTAssertEqual(store.readSegments(for: meetingID), [first, second])
    }

    func testMergingNonAdjacentSegmentsThrows() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-edit-000014"
        let first = makeSegment(meetingID: meetingID, lane: .mic, ordinal: 0, speakerID: "You", startMs: 0, endMs: 1000, text: "one")
        let middle = makeSegment(meetingID: meetingID, lane: .system, ordinal: 0, speakerID: "Speaker 1", startMs: 1000, endMs: 2000, text: "two")
        let last = makeSegment(meetingID: meetingID, lane: .mic, ordinal: 1, speakerID: "You", startMs: 2000, endMs: 3000, text: "three")
        try store.writeSegments([first, middle, last], for: meetingID)

        XCTAssertThrowsError(try store.mergeSegments([first.segmentID, last.segmentID], meetingID: meetingID)) { error in
            XCTAssertEqual(error as? MeetingEditError, .mergeSegmentsNotAdjacent)
        }
    }

    func testMergingFewerThanTwoSegmentsThrows() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-edit-000015"
        let only = makeSegment(meetingID: meetingID, lane: .mic, ordinal: 0, speakerID: "You", startMs: 0, endMs: 1000, text: "solo")
        try store.writeSegments([only], for: meetingID)

        XCTAssertThrowsError(try store.mergeSegments([only.segmentID], meetingID: meetingID)) { error in
            XCTAssertEqual(error as? MeetingEditError, .mergeNeedsAtLeastTwoSegments)
        }
    }

    // MARK: - Undo

    func testUndoAfterEditRestoresExactPriorTranscript() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-edit-000016"
        let segment = makeSegment(meetingID: meetingID, lane: .mic, ordinal: 0, speakerID: "You", startMs: 0, endMs: 1000, text: "original text")
        try store.writeSegments([segment], for: meetingID)
        let before = store.transcript(for: meetingID)

        try store.editSegment(segment.segmentID, to: "corrected text", meetingID: meetingID)
        XCTAssertNotEqual(store.transcript(for: meetingID), before)

        let undone = try store.undoLastEdit(meetingID: meetingID)
        XCTAssertTrue(undone)
        XCTAssertEqual(store.transcript(for: meetingID), before)
    }

    func testUndoAfterSplitRestoresExactPriorTranscript() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-edit-000017"
        let segment = makeSegment(meetingID: meetingID, lane: .mic, ordinal: 0, speakerID: "You", startMs: 0, endMs: 2000, text: "one two three four")
        try store.writeSegments([segment], for: meetingID)
        let before = store.transcript(for: meetingID)

        _ = try store.splitSegment(segment.segmentID, atMs: 1000, meetingID: meetingID)
        XCTAssertEqual(store.transcript(for: meetingID).count, 2)

        let undone = try store.undoLastEdit(meetingID: meetingID)
        XCTAssertTrue(undone)
        XCTAssertEqual(store.transcript(for: meetingID), before)
    }

    func testUndoAfterMergeRestoresExactPriorTranscript() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-edit-000018"
        let first = makeSegment(meetingID: meetingID, lane: .mic, ordinal: 0, speakerID: "You", startMs: 0, endMs: 1000, text: "hello there")
        let second = makeSegment(meetingID: meetingID, lane: .mic, ordinal: 1, speakerID: "You", startMs: 1000, endMs: 2000, text: "how are you")
        try store.writeSegments([first, second], for: meetingID)
        let before = store.transcript(for: meetingID)

        _ = try store.mergeSegments([first.segmentID, second.segmentID], meetingID: meetingID)
        XCTAssertEqual(store.transcript(for: meetingID).count, 1)

        let undone = try store.undoLastEdit(meetingID: meetingID)
        XCTAssertTrue(undone)
        XCTAssertEqual(store.transcript(for: meetingID), before)
    }

    func testUndoWithNoPriorEditsReturnsFalseAndDoesNotThrow() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-edit-000019"
        let segment = makeSegment(meetingID: meetingID, lane: .mic, ordinal: 0, speakerID: "You", startMs: 0, endMs: 1000, text: "untouched")
        try store.writeSegments([segment], for: meetingID)

        let undone = try store.undoLastEdit(meetingID: meetingID)
        XCTAssertFalse(undone)
        XCTAssertEqual(store.readSegments(for: meetingID), [segment])
    }

    // MARK: - Old meeting with no segments file

    func testEditOnMeetingWithNoSegmentsFileThrowsRatherThanCrashing() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-old-no-segments-1"

        XCTAssertThrowsError(try store.editSegment("does-not-exist", to: "text", meetingID: meetingID)) { error in
            XCTAssertEqual(error as? MeetingEditError, .segmentNotFound(segmentID: "does-not-exist"))
        }
    }

    func testSplitOnMeetingWithNoSegmentsFileThrowsRatherThanCrashing() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-old-no-segments-2"

        XCTAssertThrowsError(try store.splitSegment("does-not-exist", atMs: 500, meetingID: meetingID)) { error in
            XCTAssertEqual(error as? MeetingEditError, .segmentNotFound(segmentID: "does-not-exist"))
        }
    }

    func testMergeOnMeetingWithNoSegmentsFileThrowsRatherThanCrashing() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-old-no-segments-3"

        XCTAssertThrowsError(try store.mergeSegments(["a", "b"], meetingID: meetingID)) { error in
            XCTAssertEqual(error as? MeetingEditError, .segmentNotFound(segmentID: "a"))
        }
    }

    func testUndoOnMeetingWithNoSegmentsFileIsANoOpNotACrash() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-old-no-segments-4"

        let undone = try store.undoLastEdit(meetingID: meetingID)
        XCTAssertFalse(undone)
    }

    // MARK: - Journal pruning (bounded edits.jsonl)

    private func editsJSONLURL(_ store: MeetingStore, meetingID: String) -> URL {
        store.directory(forMeetingID: meetingID).appendingPathComponent("edits.jsonl")
    }

    private func journalLineCount(_ store: MeetingStore, meetingID: String) -> Int {
        guard let text = try? String(contentsOf: editsJSONLURL(store, meetingID: meetingID), encoding: .utf8) else {
            return 0
        }
        return text.split(separator: "\n", omittingEmptySubsequences: true).count
    }

    func testJournalGrowthIsBoundedNotUnlimited() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-edit-prune-000001"
        let segment = makeSegment(meetingID: meetingID, lane: .mic, ordinal: 0, speakerID: "You", startMs: 0, endMs: 1000, text: "seed")
        try store.writeSegments([segment], for: meetingID)

        // Drive well past the bound - many more edits than the journal is
        // allowed to keep.
        for i in 1...(MeetingStore.maxJournalEntries + 15) {
            try store.editSegment(segment.segmentID, to: "edit \(i)", meetingID: meetingID)
        }

        XCTAssertEqual(journalLineCount(store, meetingID: meetingID), MeetingStore.maxJournalEntries)

        // And it has actually stopped growing, not merely reached the bound
        // once: more edits do not push it past that line.
        for i in 1...5 {
            try store.editSegment(segment.segmentID, to: "further edit \(i)", meetingID: meetingID)
        }
        XCTAssertEqual(journalLineCount(store, meetingID: meetingID), MeetingStore.maxJournalEntries)
    }

    func testUndoStillWorksToTheStatedDepthAfterPruning() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-edit-prune-000002"
        let segment = makeSegment(meetingID: meetingID, lane: .mic, ordinal: 0, speakerID: "You", startMs: 0, endMs: 1000, text: "seed")
        try store.writeSegments([segment], for: meetingID)

        let total = MeetingStore.maxJournalEntries + 5
        for i in 1...total {
            try store.editSegment(segment.segmentID, to: "edit \(i)", meetingID: meetingID)
        }

        // The stated depth: exactly maxJournalEntries undos succeed, each
        // peeling back one more of the most recent operations.
        for _ in 1...MeetingStore.maxJournalEntries {
            let undone = try store.undoLastEdit(meetingID: meetingID)
            XCTAssertTrue(undone)
        }

        // Having undone exactly maxJournalEntries operations from `total`
        // edits, the transcript lands on the state right after edit number
        // (total - maxJournalEntries) - the oldest state the bounded journal
        // still remembers.
        let expectedRemaining = total - MeetingStore.maxJournalEntries
        let read = store.readSegments(for: meetingID)
        XCTAssertEqual(read[0].textEdited, "edit \(expectedRemaining)")

        // Beyond the stated depth: nothing left to undo, and that is
        // reported honestly rather than crashing or fabricating a state.
        let undoneAgain = try store.undoLastEdit(meetingID: meetingID)
        XCTAssertFalse(undoneAgain)
        let stillRead = store.readSegments(for: meetingID)
        XCTAssertEqual(stillRead[0].textEdited, "edit \(expectedRemaining)")
    }

    func testAnOldShapeJournalLineIsStillReadCorrectly() throws {
        // Mirrors the private `MeetingEditJournalEntry` shape exactly (same
        // field names, so the same JSON keys) without depending on it, to
        // stand in for a line written by a version of the app that existed
        // before this file's pruning was added. The wire format never
        // changed, so this line must still decode and restore verbatim.
        struct LegacyJournalEntry: Codable {
            let label: String
            let previousSegments: [MeetingSegment]
        }

        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-edit-legacy-000001"
        let original = makeSegment(meetingID: meetingID, lane: .mic, ordinal: 0, speakerID: "You", startMs: 0, endMs: 1000, text: "original text", textEdited: "old correction")
        let current = makeSegment(meetingID: meetingID, lane: .mic, ordinal: 0, speakerID: "You", startMs: 0, endMs: 1000, text: "original text", textEdited: "newer correction")
        try store.writeSegments([current], for: meetingID)

        let legacyEntry = LegacyJournalEntry(label: "editSegment(\(original.segmentID))", previousSegments: [original])
        var data = try JSONEncoder().encode(legacyEntry)
        data.append(0x0A)
        try data.write(to: editsJSONLURL(store, meetingID: meetingID), options: .atomic)

        let undone = try store.undoLastEdit(meetingID: meetingID)
        XCTAssertTrue(undone)

        let read = store.readSegments(for: meetingID)
        XCTAssertEqual(read.count, 1)
        XCTAssertEqual(read[0].text, "original text")
        XCTAssertEqual(read[0].textEdited, "old correction")
        XCTAssertEqual(read[0], original)
    }

    func testPruningNeverLosesTheNewestState() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-edit-prune-000003"
        let segment = makeSegment(meetingID: meetingID, lane: .mic, ordinal: 0, speakerID: "You", startMs: 0, endMs: 1000, text: "seed")
        try store.writeSegments([segment], for: meetingID)

        let total = MeetingStore.maxJournalEntries + 10
        for i in 1...total {
            try store.editSegment(segment.segmentID, to: "edit \(i)", meetingID: meetingID)
        }

        // Pruning has definitely happened (see testJournalGrowthIsBounded...),
        // but the current transcript is exactly what the last edit produced -
        // pruning only ever touches edits.jsonl, never segments.jsonl.
        XCTAssertEqual(journalLineCount(store, meetingID: meetingID), MeetingStore.maxJournalEntries)
        let read = store.transcript(for: meetingID)
        XCTAssertEqual(read.count, 1)
        XCTAssertEqual(read[0].textEdited, "edit \(total)")
    }

    func testWhatWasPrunedIsRecordedAndReadableBack() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-edit-prune-000004"
        let segment = makeSegment(meetingID: meetingID, lane: .mic, ordinal: 0, speakerID: "You", startMs: 0, endMs: 1000, text: "seed")
        try store.writeSegments([segment], for: meetingID)

        let total = MeetingStore.maxJournalEntries + 5
        let before = Date()
        for i in 1...total {
            try store.editSegment(segment.segmentID, to: "edit \(i)", meetingID: meetingID)
        }
        let after = Date()

        let dropped = store.prunedEditRecords(meetingID: meetingID)
        XCTAssertEqual(dropped.count, total - MeetingStore.maxJournalEntries)
        for record in dropped {
            XCTAssertTrue(record.label.contains(segment.segmentID))
            XCTAssertTrue(record.label.hasPrefix("editSegment("))
            XCTAssertGreaterThanOrEqual(record.droppedAt, before)
            XCTAssertLessThanOrEqual(record.droppedAt, after)
        }
    }

    func testACorruptedJournalLineBlocksPruningRatherThanGuessing() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = "meeting-edit-prune-000005"
        let segment = makeSegment(meetingID: meetingID, lane: .mic, ordinal: 0, speakerID: "You", startMs: 0, endMs: 1000, text: "seed")
        try store.writeSegments([segment], for: meetingID)

        // Fill the journal to exactly the bound - no pruning has fired yet.
        for i in 1...MeetingStore.maxJournalEntries {
            try store.editSegment(segment.segmentID, to: "edit \(i)", meetingID: meetingID)
        }
        XCTAssertEqual(journalLineCount(store, meetingID: meetingID), MeetingStore.maxJournalEntries)

        // Corrupt one of the existing lines - simulating a torn write or
        // disk error nothing here caused.
        let url = editsJSONLURL(store, meetingID: meetingID)
        var lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        lines[3] = "{not valid json at all"
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)

        // One more edit appends a new (well-formed) entry, which would
        // normally trigger a prune since the count now exceeds the bound.
        // Because the boundary can no longer be trusted, pruning must be
        // skipped entirely rather than guess - the file is left oversized,
        // not truncated, and the edit itself still succeeds.
        XCTAssertNoThrow(try store.editSegment(segment.segmentID, to: "one more edit", meetingID: meetingID))
        XCTAssertEqual(journalLineCount(store, meetingID: meetingID), MeetingStore.maxJournalEntries + 1)

        // The newest entry is still valid and undo still works from it.
        let undone = try store.undoLastEdit(meetingID: meetingID)
        XCTAssertTrue(undone)
        XCTAssertEqual(store.readSegments(for: meetingID)[0].textEdited, "edit \(MeetingStore.maxJournalEntries)")
    }
}
