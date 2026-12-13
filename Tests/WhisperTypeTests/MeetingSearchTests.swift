import XCTest
@testable import AEDWhisper

final class MeetingSearchTests: XCTestCase {

    // MARK: - Fixtures

    private func makeStore() -> (store: MeetingStore, root: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("meeting-search-\(UUID().uuidString)", isDirectory: true)
        return (MeetingStore(rootDirectory: root), root)
    }

    /// Creates a real meeting (manifest + optional segments) through the
    /// same `MeetingStore` API production code uses, never touching the
    /// real `~/Library/Application Support/AED Whisper`. Meeting ids are
    /// derived from `startedAt` (`MeetingStore.startSession`), so distinct
    /// `startedAt` values give distinct meeting ids for free.
    @discardableResult
    private func addMeeting(
        to store: MeetingStore,
        startedAt: Date,
        segments: [MeetingSegment]
    ) throws -> String {
        let session = try store.startSession(now: startedAt)
        if !segments.isEmpty {
            try store.writeSegments(segments, for: session.id)
        }
        return session.id
    }

    private func segment(
        id: String,
        meetingID: String,
        speakerID: String = "Speaker 1",
        profileID: String? = nil,
        startMs: Int,
        text: String,
        edited: String? = nil
    ) -> MeetingSegment {
        MeetingSegment(
            segmentID: id,
            meetingID: meetingID,
            speakerID: speakerID,
            profileID: profileID,
            startMs: startMs,
            endMs: startMs + 1_000,
            text: text,
            textEdited: edited,
            language: "uk",
            sttConfidence: nil,
            diarizationConfidence: nil,
            isPartial: false,
            lane: .mic,
            chunkIndex: 0
        )
    }

    private let base = Date(timeIntervalSince1970: 1_700_000_000)

    // MARK: - Tests

    func testSearchReturnsExpectedSegmentIdsInRelevanceOrder() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = try addMeeting(to: store, startedAt: base, segments: [])
        try store.writeSegments(
            [
                segment(id: "s1", meetingID: meetingID, startMs: 0, text: "Обговорили бюджет проєкту"),
                segment(id: "s2", meetingID: meetingID, startMs: 5_000, text: "Бюджет бюджет бюджет треба переглянути"),
                segment(id: "s3", meetingID: meetingID, startMs: 10_000, text: "Купили каву для офісу")
            ],
            for: meetingID
        )

        let hits = MeetingSearch(store: store).search("бюджет")

        XCTAssertEqual(hits.map(\.segmentID), ["s2", "s1"], "the segment repeating the term outranks the one mentioning it once")
    }

    func testHitCarriesMeetingIdDateSpeakerTimestamp() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = try addMeeting(to: store, startedAt: base, segments: [])
        try store.writeSegments(
            [segment(id: "s1", meetingID: meetingID, speakerID: "Speaker 1", startMs: 12_000, text: "Обговорили дедлайн релізу")],
            for: meetingID
        )

        let hits = MeetingSearch(store: store).search("дедлайн")
        guard let hit = hits.first else { return XCTFail("expected one hit") }

        XCTAssertEqual(hit.segmentID, "s1")
        XCTAssertEqual(hit.meetingID, meetingID)
        XCTAssertEqual(hit.meetingDate, base)
        XCTAssertEqual(hit.speaker, "Speaker 1")
        XCTAssertEqual(hit.startMs, 12_000)
        XCTAssertEqual(hit.text, "Обговорили дедлайн релізу")
    }

    func testHitOnEditedSegmentReturnsEditedTextNotOriginal() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = try addMeeting(to: store, startedAt: base, segments: [])
        try store.writeSegments(
            [segment(id: "s1", meetingID: meetingID, startMs: 0, text: "оригінальний текст", edited: "виправлений текст")],
            for: meetingID
        )

        let hits = MeetingSearch(store: store).search("виправлений")
        XCTAssertEqual(hits.map(\.text), ["виправлений текст"])
        XCTAssertFalse(hits.contains { $0.text.contains("оригінальний") })
    }

    func testSpeakerWithProfileIDShowsPersonName() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = try addMeeting(to: store, startedAt: base, segments: [])
        try store.writeSegments(
            [segment(id: "s1", meetingID: meetingID, speakerID: "Speaker 1", profileID: "profile-1", startMs: 0, text: "Про план продажів")],
            for: meetingID
        )

        var directory = SpeakerDirectory()
        directory.speakers = [
            SpeakerDirectory.Speaker(id: "profile-1", name: "Надія", embedding: [], firstHeard: base, lastHeard: base, totalSeconds: 1, sampleFile: nil)
        ]

        let hits = MeetingSearch(store: store).search("продажів", directory: directory)
        XCTAssertEqual(hits.map(\.speaker), ["Надія"])
    }

    func testSpeakerWithoutProfileIDShowsNeutralLabel() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = try addMeeting(to: store, startedAt: base, segments: [])
        try store.writeSegments(
            [segment(id: "s1", meetingID: meetingID, speakerID: "Speaker 2", profileID: nil, startMs: 0, text: "Про план продажів")],
            for: meetingID
        )

        let hits = MeetingSearch(store: store).search("продажів", directory: SpeakerDirectory())
        XCTAssertEqual(hits.map(\.speaker), ["Speaker 2"])
    }

    func testQueryMatchingNothingReturnsEmpty() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = try addMeeting(to: store, startedAt: base, segments: [])
        try store.writeSegments(
            [segment(id: "s1", meetingID: meetingID, startMs: 0, text: "Зроби анімацію для застосунку")],
            for: meetingID
        )

        let hits = MeetingSearch(store: store).search("гелікоптер")
        XCTAssertTrue(hits.isEmpty)
    }

    /// Mirrors `MemoryWorkspaceTests.testCommonWordsDoNotDrownTheOneWordThatMatters`:
    /// a word that sits in most of the corpus must not swamp the one segment
    /// carrying the term that actually distinguishes the query.
    func testCommonWordAloneDoesNotReturnEverything() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = try addMeeting(to: store, startedAt: base, segments: [])
        var segments = (0..<40).map { index in
            segment(id: "filler-\(index)", meetingID: meetingID, startMs: index * 1_000, text: "Що ми з тобою робили в цьому місці номер \(index)")
        }
        segments.append(segment(id: "rare", meetingID: meetingID, startMs: 100_000, text: "Треба поправити меню застосунку"))
        try store.writeSegments(segments, for: meetingID)

        let hits = MeetingSearch(store: store).search("що ми робили з меню", limit: 10)

        XCTAssertEqual(hits.first?.segmentID, "rare", "the rare term must carry the search")
        XCTAssertLessThan(hits.count, segments.count, "filler words must not pull in the whole corpus")
    }

    /// The corpus is scanned meeting by meeting internally (a dictionary
    /// cache, keyed by meeting id), but the ranking must be computed over the
    /// whole corpus at once: whichever meeting happens to be read first must
    /// not decide the winner.
    func testSearchAcrossTwoMeetingsRanksByRelevanceNotByWhichMeetingWasReadFirst() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        // The newer meeting is mostly unrelated filler, plus one segment that
        // mentions the term exactly once; the older meeting has one segment
        // that repeats it and should outrank the newer, weaker match on
        // relevance alone - recency would pick the newer meeting instead if
        // the ranking were driven by read/processing order rather than score.
        let newerMeetingID = try addMeeting(to: store, startedAt: base.addingTimeInterval(3_600), segments: [])
        try store.writeSegments(
            (0..<4).map { index in
                segment(id: "newer-filler-\(index)", meetingID: newerMeetingID, startMs: index * 1_000, text: "Обговорили каву та розклад дня")
            } + [segment(id: "newer-weak", meetingID: newerMeetingID, startMs: 4_000, text: "Коротка згадка проєкту раз")],
            for: newerMeetingID
        )

        let olderMeetingID = try addMeeting(to: store, startedAt: base, segments: [])
        try store.writeSegments(
            [segment(id: "older-strong", meetingID: olderMeetingID, startMs: 0, text: "проєкт проєкт проєкт головна тема сьогодні")],
            for: olderMeetingID
        )

        let hits = MeetingSearch(store: store).search("проєкт")
        XCTAssertEqual(hits.first?.segmentID, "older-strong")
        XCTAssertEqual(hits.first?.meetingID, olderMeetingID)
    }

    func testEmptyCorpusReturnsEmptyAndDoesNotCrash() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let hits = MeetingSearch(store: store).search("будь-що")
        XCTAssertTrue(hits.isEmpty)
    }

    /// Documents the cold-start/incremental-index contract: a meeting that
    /// did not exist yet when `search` first ran is still found once it
    /// does, on the very next call - there is no separate "rebuild the
    /// index" step a caller has to remember to run.
    func testMeetingCreatedAfterFirstSearchIsFoundOnTheNextSearch() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let search = MeetingSearch(store: store)
        XCTAssertTrue(search.search("унікальний").isEmpty)

        let meetingID = try addMeeting(to: store, startedAt: base, segments: [])
        try store.writeSegments(
            [segment(id: "s1", meetingID: meetingID, startMs: 0, text: "Це унікальний термін")],
            for: meetingID
        )

        XCTAssertEqual(search.search("унікальний").map(\.segmentID), ["s1"])
    }

    /// A human edit rewrites `segments.jsonl` in place (`overwriteSegments`),
    /// which changes the file's modification time; the cache must notice and
    /// re-index rather than keep serving the pre-edit text.
    func testEditAfterCacheWasBuiltIsPickedUpOnTheNextSearch() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = try addMeeting(to: store, startedAt: base, segments: [])
        let original = segment(id: "s1", meetingID: meetingID, startMs: 0, text: "стара версія тексту")
        try store.writeSegments([original], for: meetingID)

        let search = MeetingSearch(store: store)
        XCTAssertEqual(search.search("стара").map(\.segmentID), ["s1"])
        XCTAssertTrue(search.search("виправлено").isEmpty)

        var edited = original
        edited.textEdited = "щойно виправлено"
        try store.overwriteSegments([edited], for: meetingID)

        XCTAssertEqual(search.search("виправлено").map(\.segmentID), ["s1"])
        XCTAssertEqual(search.search("виправлено").first?.text, "щойно виправлено")
    }

    func testDeletedMeetingIsPurgedFromTheLiveSearchCache() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = try addMeeting(to: store, startedAt: base, segments: [])
        try store.writeSegments(
            [segment(id: "deleted", meetingID: meetingID, startMs: 0, text: "унікальний кешований термін")],
            for: meetingID
        )

        let search = MeetingSearch(store: store)
        XCTAssertEqual(search.search("унікальний").map(\.segmentID), ["deleted"])

        try FileManager.default.removeItem(at: store.directory(forMeetingID: meetingID))

        XCTAssertTrue(search.search("унікальний").isEmpty)
    }
}
