import XCTest
@testable import AEDWhisper

/// `UnifiedSearch` calls into `MemoryWorkspace` (via `MemoryWorkspace.tokens`
/// / `.stem` / `.minimumUsefulWeight`, the same public pieces
/// `MemoryWorkspace.rankItems` itself is built from), `MeetingSearch` and
/// `KnowledgeBrowser` - never touching the real
/// `~/Library/Application Support/AED Whisper`, exactly like
/// `MeetingSearchTests` and `KnowledgeBrowserTests` already do for their own
/// stores. Dictation is supplied through an injected closure for the same
/// reason: `TranscriptLog.entries` always reads the real file, and this
/// suite must never touch it.
final class UnifiedSearchTests: XCTestCase {

    // MARK: - Fixtures (mirrors MeetingSearchTests / KnowledgeBrowserTests)

    private let base = Date(timeIntervalSince1970: 1_700_000_000)

    private func scratchDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("unified-search-\(UUID().uuidString)", isDirectory: true)
    }

    private func makeMeetingStore() -> (store: MeetingStore, root: URL) {
        let root = scratchDirectory()
        return (MeetingStore(rootDirectory: root), root)
    }

    private func makeKnowledgeStore() throws -> (store: KnowledgeStore, root: URL) {
        let root = scratchDirectory()
        let store = try KnowledgeStore(databaseURL: root.appendingPathComponent("knowledge.sqlite"))
        return (store, root)
    }

    @discardableResult
    private func addMeeting(to store: MeetingStore, startedAt: Date, segments: [MeetingSegment]) throws -> String {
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
        startMs: Int,
        text: String
    ) -> MeetingSegment {
        MeetingSegment(
            segmentID: id,
            meetingID: meetingID,
            speakerID: speakerID,
            profileID: nil,
            startMs: startMs,
            endMs: startMs + 1_000,
            text: text,
            textEdited: nil,
            language: "uk",
            sttConfidence: nil,
            diarizationConfidence: nil,
            isPartial: false,
            lane: .mic,
            chunkIndex: 0
        )
    }

    private func dictationEntry(_ text: String, minutesAgo: Double = 0) -> TranscriptLog.Entry {
        TranscriptLog.Entry(date: base.addingTimeInterval(-minutesAgo * 60), raw: text, corrected: text)
    }

    private func makeDocument(id: String = UUID().uuidString, title: String, checksum: String) -> KnowledgeDocument {
        KnowledgeDocument(id: id, title: title, checksum: checksum, byteCount: checksum.utf8.count)
    }

    private func makeChunk(id: String = UUID().uuidString, documentID: String, ordinal: Int = 0, text: String) -> DocumentChunk {
        DocumentChunk(id: id, documentID: documentID, ordinal: ordinal, startOffset: 0, endOffset: text.utf16.count, text: text)
    }

    /// A `UnifiedSearch` wired to scratch stores only - a plain dictation
    /// array (no disk, no real `TranscriptLog`), a `MeetingSearch` over a
    /// temp `MeetingStore`, and a `KnowledgeBrowser`/`KnowledgeStore` pair
    /// over a temp SQLite file.
    private func makeUnifiedSearch(
        dictation: [TranscriptLog.Entry] = [],
        meetingStore: MeetingStore,
        knowledgeStore: KnowledgeStore
    ) -> UnifiedSearch {
        UnifiedSearch(
            meetingSearch: MeetingSearch(store: meetingStore),
            knowledgeBrowser: KnowledgeBrowser(store: knowledgeStore),
            knowledgeStore: knowledgeStore,
            dictationEntries: { dictation }
        )
    }

    // MARK: - Cross-source ranking

    func testQueryReturnsHitsFromMoreThanOneSourceRankedTogether() throws {
        let (meetingStore, meetingRoot) = makeMeetingStore()
        defer { try? FileManager.default.removeItem(at: meetingRoot) }
        let (knowledgeStore, knowledgeRoot) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: knowledgeRoot) }

        let meetingID = try addMeeting(to: meetingStore, startedAt: base, segments: [])
        try meetingStore.writeSegments(
            [segment(id: "s1", meetingID: meetingID, startMs: 0, text: "Обговорили запуск нової фічі")],
            for: meetingID
        )

        let search = makeUnifiedSearch(
            dictation: [dictationEntry("Треба нагадати собі про запуск нової фічі", minutesAgo: 5)],
            meetingStore: meetingStore,
            knowledgeStore: knowledgeStore
        )

        let hits = search.search("запуск фічі")
        let sources = Set(hits.map(\.source))
        XCTAssertTrue(sources.contains(.dictation), "expected a dictation hit, got \(hits)")
        XCTAssertTrue(sources.contains(.meetingSegment), "expected a meeting hit, got \(hits)")
        // One merged, ranked list - not two separate lists concatenated.
        XCTAssertEqual(hits.count, 2)
        XCTAssertEqual(hits, hits.sorted { $0.score > $1.score }, "hits must already be in descending score order")
    }

    /// The hard part named in the brief: a strongly matching meeting line
    /// must outrank a weakly matching dictation line, purely on relevance -
    /// not because one source is preferred over the other.
    func testStrongMeetingMatchOutranksWeakDictationMatch() throws {
        let (meetingStore, meetingRoot) = makeMeetingStore()
        defer { try? FileManager.default.removeItem(at: meetingRoot) }
        let (knowledgeStore, knowledgeRoot) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: knowledgeRoot) }

        let meetingID = try addMeeting(to: meetingStore, startedAt: base, segments: [])
        try meetingStore.writeSegments(
            [
                segment(id: "strong", meetingID: meetingID, startMs: 0, text: "Бюджет бюджет бюджет треба переглянути"),
                segment(id: "filler-1", meetingID: meetingID, startMs: 5_000, text: "Купили каву для офісу вранці"),
                segment(id: "filler-2", meetingID: meetingID, startMs: 10_000, text: "Замовили таксі до аеропорту")
            ],
            for: meetingID
        )

        // Filler on both sides so the query term is not in every pooled
        // document - otherwise its document frequency equals the corpus
        // size and its IDF weight collapses to exactly zero, which would
        // make this test pass or fail on a tie-break rather than on the
        // thing it is meant to prove.
        let search = makeUnifiedSearch(
            dictation: [
                dictationEntry("Раз згадали бюджет мимохідь і забули", minutesAgo: 5),
                dictationEntry("Погода сьогодні гарна для прогулянки", minutesAgo: 10),
                dictationEntry("Треба поправити меню застосунку", minutesAgo: 15)
            ],
            meetingStore: meetingStore,
            knowledgeStore: knowledgeStore
        )

        let hits = search.search("бюджет")
        XCTAssertEqual(hits.first?.source, .meetingSegment, "the repeated, on-topic mention should win, got \(hits)")
        XCTAssertGreaterThan(hits.first?.score ?? 0, hits.last?.score ?? 0)
    }

    /// The reverse case: a strongly matching dictation line must outrank a
    /// weakly matching meeting line. If this ever regressed to "meeting
    /// always wins" or "dictation always wins", one of these two tests
    /// would catch it.
    func testStrongDictationMatchOutranksWeakMeetingMatch() throws {
        let (meetingStore, meetingRoot) = makeMeetingStore()
        defer { try? FileManager.default.removeItem(at: meetingRoot) }
        let (knowledgeStore, knowledgeRoot) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: knowledgeRoot) }

        let meetingID = try addMeeting(to: meetingStore, startedAt: base, segments: [])
        try meetingStore.writeSegments(
            [
                segment(id: "weak", meetingID: meetingID, startMs: 0, text: "Коротка згадка бюджету раз"),
                segment(id: "filler-1", meetingID: meetingID, startMs: 5_000, text: "Купили каву для офісу вранці"),
                segment(id: "filler-2", meetingID: meetingID, startMs: 10_000, text: "Замовили таксі до аеропорту")
            ],
            for: meetingID
        )

        // Same reasoning as the mirrored test above: filler keeps the query
        // term's document frequency below the corpus size so its IDF
        // weight is not exactly zero.
        let search = makeUnifiedSearch(
            dictation: [
                dictationEntry("Бюджет бюджет бюджет це головна тема сьогодні", minutesAgo: 5),
                dictationEntry("Погода сьогодні гарна для прогулянки", minutesAgo: 10),
                dictationEntry("Треба поправити меню застосунку", minutesAgo: 15)
            ],
            meetingStore: meetingStore,
            knowledgeStore: knowledgeStore
        )

        let hits = search.search("бюджет")
        XCTAssertEqual(hits.first?.source, .dictation, "the repeated, on-topic dictation should win, got \(hits)")
        XCTAssertGreaterThan(hits.first?.score ?? 0, hits.last?.score ?? 0)
    }

    // MARK: - Citations

    func testEveryHitCarriesACitationAndOnlyClaimsChunksTiedToOnesActuallyResolve() throws {
        let (meetingStore, meetingRoot) = makeMeetingStore()
        defer { try? FileManager.default.removeItem(at: meetingRoot) }
        let (knowledgeStore, knowledgeRoot) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: knowledgeRoot) }

        let meetingID = try addMeeting(to: meetingStore, startedAt: base, segments: [])
        let seg = segment(id: "s1", meetingID: meetingID, speakerID: "Надія", startMs: 12_000, text: "Дизайн лендінгу готовий")
        try meetingStore.writeSegments([seg], for: meetingID)
        _ = try knowledgeStore.importMeetings(from: meetingStore)

        guard let claim = Claim(text: "Дизайн лендінгу підтверджено", meetingID: meetingID, segmentIDs: [seg.segmentID], speakerID: "Надія") else {
            return XCTFail("claim should have been constructible")
        }
        _ = try knowledgeStore.proposeClaim(claim)

        let document = makeDocument(title: "Бриф дизайну", checksum: "v1")
        let chunk = makeChunk(documentID: document.id, text: "Дизайн лендінгу описаний у розділі 2")
        _ = try knowledgeStore.ingest(document: document, chunks: [chunk])

        let search = makeUnifiedSearch(meetingStore: meetingStore, knowledgeStore: knowledgeStore)
        let hits = search.search("дизайн лендінгу")
        XCTAssertFalse(hits.isEmpty)

        let bySource = Dictionary(grouping: hits, by: \.source)

        let segmentHit = try XCTUnwrap(bySource[.meetingSegment]?.first)
        XCTAssertEqual(segmentHit.citation.meetingID, meetingID)
        XCTAssertEqual(segmentHit.citation.segmentIDs, [seg.segmentID])
        XCTAssertEqual(segmentHit.citation.speaker, "Надія")
        XCTAssertNil(segmentHit.citation.claimID, "a meeting segment cites no claim")

        let claimHit = try XCTUnwrap(bySource[.claim]?.first)
        XCTAssertEqual(claimHit.citation.meetingID, meetingID)
        XCTAssertEqual(claimHit.citation.claimID, claim.id)
        XCTAssertEqual(claimHit.citation.segmentIDs, [seg.segmentID])

        let chunkHit = try XCTUnwrap(bySource[.documentChunk]?.first)
        XCTAssertEqual(chunkHit.citation.documentTitle, "Бриф дизайну")
        XCTAssertEqual(chunkHit.citation.chunkOrdinal, 0)
    }

    /// Two claims sharing the same cited segment (so `meetingID` and
    /// `segmentIDs` alone cannot tell them apart) must still come back with
    /// their own, distinct `claimID` - not each other's, and not the
    /// meeting id or the segment id either, which is why both are compared
    /// against here too.
    func testClaimCitationCarriesTheClaimsOwnID() throws {
        let (meetingStore, meetingRoot) = makeMeetingStore()
        defer { try? FileManager.default.removeItem(at: meetingRoot) }
        let (knowledgeStore, knowledgeRoot) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: knowledgeRoot) }

        let meetingID = try addMeeting(to: meetingStore, startedAt: base, segments: [])
        let seg = segment(id: "s1", meetingID: meetingID, speakerID: "Надія", startMs: 12_000, text: "Дизайн лендінгу готовий")
        try meetingStore.writeSegments([seg], for: meetingID)
        _ = try knowledgeStore.importMeetings(from: meetingStore)

        guard let claimAlpha = Claim(
            id: "claim-alpha", text: "Дизайн лендінгу підтверджено остаточно",
            meetingID: meetingID, segmentIDs: [seg.segmentID], speakerID: "Надія"
        ) else { return XCTFail("claim should have been constructible") }
        guard let claimBeta = Claim(
            id: "claim-beta", text: "Дизайн лендінгу оновлено остаточно",
            meetingID: meetingID, segmentIDs: [seg.segmentID], speakerID: "Надія"
        ) else { return XCTFail("claim should have been constructible") }
        _ = try knowledgeStore.proposeClaim(claimAlpha)
        _ = try knowledgeStore.proposeClaim(claimBeta)

        let search = makeUnifiedSearch(meetingStore: meetingStore, knowledgeStore: knowledgeStore)
        let claimHits = search.search("дизайн лендінгу остаточно").filter { $0.source == .claim }
        XCTAssertEqual(claimHits.count, 2, "expected both claims to come back, got \(claimHits)")

        let alphaHit = try XCTUnwrap(claimHits.first { $0.text == claimAlpha.text })
        let betaHit = try XCTUnwrap(claimHits.first { $0.text == claimBeta.text })

        XCTAssertEqual(alphaHit.citation.claimID, claimAlpha.id)
        XCTAssertEqual(betaHit.citation.claimID, claimBeta.id)
        XCTAssertNotEqual(alphaHit.citation.claimID, betaHit.citation.claimID, "each claim must carry its own id, not the other one's")
        XCTAssertNotEqual(alphaHit.citation.claimID, meetingID, "the claim id must not be the meeting id")
        XCTAssertNotEqual(alphaHit.citation.claimID, seg.segmentID, "the claim id must not be a segment id")
    }

    /// Every source other than `.claim` must carry a `nil` `claimID` -
    /// a dictation entry, a meeting segment and a document chunk have no
    /// claim to point back to, and a fabricated value there would be
    /// exactly the invented provenance `Citation`'s own doc comment refuses.
    func testOnlyClaimHitsCarryAClaimID() throws {
        let (meetingStore, meetingRoot) = makeMeetingStore()
        defer { try? FileManager.default.removeItem(at: meetingRoot) }
        let (knowledgeStore, knowledgeRoot) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: knowledgeRoot) }

        let meetingID = try addMeeting(to: meetingStore, startedAt: base, segments: [])
        let seg = segment(id: "s1", meetingID: meetingID, speakerID: "Надія", startMs: 12_000, text: "Термінатор проєкту готовий")
        try meetingStore.writeSegments([seg], for: meetingID)
        _ = try knowledgeStore.importMeetings(from: meetingStore)

        guard let claim = Claim(text: "Термінатор проєкту підтверджено", meetingID: meetingID, segmentIDs: [seg.segmentID], speakerID: "Надія") else {
            return XCTFail("claim should have been constructible")
        }
        _ = try knowledgeStore.proposeClaim(claim)

        let document = makeDocument(title: "Термінатор нотатки", checksum: "v1")
        let chunk = makeChunk(documentID: document.id, text: "Термінатор проєкту описаний у розділі 2")
        _ = try knowledgeStore.ingest(document: document, chunks: [chunk])

        let search = makeUnifiedSearch(
            dictation: [dictationEntry("Термінатор проєкту не забути перевірити")],
            meetingStore: meetingStore,
            knowledgeStore: knowledgeStore
        )
        let hits = search.search("термінатор проєкту")
        let bySource = Dictionary(grouping: hits, by: \.source)

        XCTAssertNil(try XCTUnwrap(bySource[.dictation]?.first).citation.claimID)
        XCTAssertNil(try XCTUnwrap(bySource[.meetingSegment]?.first).citation.claimID)
        XCTAssertNil(try XCTUnwrap(bySource[.documentChunk]?.first).citation.claimID)
        XCTAssertNotNil(try XCTUnwrap(bySource[.claim]?.first).citation.claimID, "a claim hit must still carry one")
    }

    /// A claim citing three segments - not one - must come back with all
    /// three, proving `segmentIDs` is the full list and not just the first
    /// cited segment (the case that hid this bug in the first place).
    func testClaimCitationCarriesAllCitedSegmentsNotJustTheFirst() throws {
        let (meetingStore, meetingRoot) = makeMeetingStore()
        defer { try? FileManager.default.removeItem(at: meetingRoot) }
        let (knowledgeStore, knowledgeRoot) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: knowledgeRoot) }

        let meetingID = try addMeeting(to: meetingStore, startedAt: base, segments: [])
        let segments = [
            segment(id: "seg-a", meetingID: meetingID, speakerID: "Надія", startMs: 0, text: "Перше згадування бюджету"),
            segment(id: "seg-b", meetingID: meetingID, speakerID: "Надія", startMs: 5_000, text: "Друге згадування бюджету"),
            segment(id: "seg-c", meetingID: meetingID, speakerID: "Надія", startMs: 10_000, text: "Третє згадування бюджету")
        ]
        try meetingStore.writeSegments(segments, for: meetingID)
        _ = try knowledgeStore.importMeetings(from: meetingStore)

        guard let claim = Claim(
            text: "Бюджет остаточно узгоджено після трьох обговорень",
            meetingID: meetingID,
            segmentIDs: segments.map(\.segmentID),
            speakerID: "Надія"
        ) else { return XCTFail("claim should have been constructible") }
        _ = try knowledgeStore.proposeClaim(claim)

        let search = makeUnifiedSearch(meetingStore: meetingStore, knowledgeStore: knowledgeStore)
        let hits = search.search("бюджет остаточно узгоджено")
        let claimHit = try XCTUnwrap(hits.first { $0.source == .claim })

        XCTAssertEqual(
            Set(claimHit.citation.segmentIDs), Set(segments.map(\.segmentID)),
            "all three cited segments must come back, not just the first, got \(claimHit.citation.segmentIDs)"
        )
        XCTAssertEqual(claimHit.citation.segmentIDs.count, 3)
    }

    /// A chunk whose citation cannot be resolved (here: no working
    /// `KnowledgeStore` handle to look its parent document's date up
    /// through) must not be returned at all, rather than shown with a
    /// fabricated date. The matching dictation hit still comes back, so
    /// this proves selective exclusion, not a blanket failure.
    func testHitWhoseCitationCannotBeResolvedIsNotReturned() throws {
        let (knowledgeStore, knowledgeRoot) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: knowledgeRoot) }

        let document = makeDocument(title: "Нотатки", checksum: "v1")
        let chunk = makeChunk(documentID: document.id, text: "Унікальний термін живе тут")
        _ = try knowledgeStore.ingest(document: document, chunks: [chunk])

        let search = UnifiedSearch(
            meetingSearch: MeetingSearch(store: MeetingStore(rootDirectory: scratchDirectory())),
            knowledgeBrowser: KnowledgeBrowser(store: knowledgeStore),
            knowledgeStore: nil, // no direct store handle - chunk date cannot be resolved
            dictationEntries: { [self.dictationEntry("Десь бачив унікальний термін")] }
        )

        let hits = search.search("унікальний термін")
        XCTAssertFalse(hits.isEmpty, "the dictation hit, which can prove its citation, must still come back")
        XCTAssertFalse(hits.contains { $0.source == .documentChunk }, "a chunk whose date could not be resolved must be dropped, not shown")
    }

    // MARK: - Deduplication

    /// The same segment is indexed both by `MeetingStore` directly (what
    /// `MeetingSearch` reads) and, after `importMeetings`, inside
    /// `KnowledgeStore` under source `.segment` (proven below by calling
    /// `KnowledgeBrowser.search` directly first) - `UnifiedSearch` must
    /// still return exactly one hit for it.
    func testSameSegmentInBothStoresYieldsOneHit() throws {
        let (meetingStore, meetingRoot) = makeMeetingStore()
        defer { try? FileManager.default.removeItem(at: meetingRoot) }
        let (knowledgeStore, knowledgeRoot) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: knowledgeRoot) }

        let meetingID = try addMeeting(to: meetingStore, startedAt: base, segments: [])
        let seg = segment(id: "s1", meetingID: meetingID, startMs: 0, text: "Унікальна фраза про релокацію офісу")
        try meetingStore.writeSegments([seg], for: meetingID)
        _ = try knowledgeStore.importMeetings(from: meetingStore)

        // Confirms the duplicate risk is real: the knowledge index alone
        // already returns this segment under `.segment`.
        let rawKnowledgeHits = KnowledgeBrowser(store: knowledgeStore).search("релокацію")
        XCTAssertTrue(rawKnowledgeHits.contains { $0.source == .segment }, "expected KnowledgeBrowser to also surface the segment on its own")

        let search = makeUnifiedSearch(meetingStore: meetingStore, knowledgeStore: knowledgeStore)
        let hits = search.search("релокацію")

        let matchingText = hits.filter { $0.text == "Унікальна фраза про релокацію офісу" }
        XCTAssertEqual(matchingText.count, 1, "expected exactly one hit for the segment, got \(matchingText.count): \(hits)")
        XCTAssertEqual(matchingText.first?.source, .meetingSegment)
    }

    // MARK: - Empty / no-match

    func testEmptyQueryReturnsNothing() throws {
        let (meetingStore, meetingRoot) = makeMeetingStore()
        defer { try? FileManager.default.removeItem(at: meetingRoot) }
        let (knowledgeStore, knowledgeRoot) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: knowledgeRoot) }

        let search = makeUnifiedSearch(
            dictation: [dictationEntry("Будь-який текст")],
            meetingStore: meetingStore,
            knowledgeStore: knowledgeStore
        )

        XCTAssertTrue(search.search("").isEmpty)
        XCTAssertTrue(search.search("   ").isEmpty)
    }

    func testQueryMatchingNothingReturnsNothing() throws {
        let (meetingStore, meetingRoot) = makeMeetingStore()
        defer { try? FileManager.default.removeItem(at: meetingRoot) }
        let (knowledgeStore, knowledgeRoot) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: knowledgeRoot) }

        let meetingID = try addMeeting(to: meetingStore, startedAt: base, segments: [])
        try meetingStore.writeSegments(
            [segment(id: "s1", meetingID: meetingID, startMs: 0, text: "Купили каву для офісу")],
            for: meetingID
        )

        let search = makeUnifiedSearch(
            dictation: [dictationEntry("Зроби анімацію для застосунку")],
            meetingStore: meetingStore,
            knowledgeStore: knowledgeStore
        )

        XCTAssertTrue(search.search("гелікоптер марсохід").isEmpty)
    }
}
