import XCTest
@testable import AEDWhisper

final class KnowledgeStoreTests: XCTestCase {

    // MARK: - Fixtures

    /// A scratch directory under the system temp dir, never the real
    /// `~/Library/Application Support/AED Whisper`. Every test that opens a
    /// `KnowledgeStore` or a `MeetingStore` gets its own, removed on
    /// teardown.
    private func scratchDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("knowledge-\(UUID().uuidString)", isDirectory: true)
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

    /// Creates a real meeting (manifest + optional segments) through the
    /// same `MeetingStore` API production code uses.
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

    // MARK: - Schema / migrations

    func testOpenCloseReopenSchemaSurvivesWithoutDuplicateMigration() throws {
        let root = scratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let dbURL = root.appendingPathComponent("knowledge.sqlite")

        let first = try KnowledgeStore(databaseURL: dbURL)
        _ = try first.upsertPerson(Person(name: "Nadia"))
        first.close()

        let second = try KnowledgeStore(databaseURL: dbURL)
        XCTAssertEqual(try second.allPersons().map(\.name), ["Nadia"])

        // Reopening a third time must not re-run migration 1 or duplicate
        // the schema_version row - if it did, the person row would still
        // be readable but a raw COUNT on schema_version would climb past 1
        // per migration. We only have public API, so assert indirectly:
        // reopening does not throw and the data is exactly what was there.
        second.close()
        let third = try KnowledgeStore(databaseURL: dbURL)
        defer { third.close() }
        XCTAssertEqual(try third.allPersons().count, 1)
    }

    // MARK: - Import

    func testImportTwoMeetingsCountsMeetingsAndSegments() throws {
        let (meetingStore, meetingRoot) = makeMeetingStore()
        defer { try? FileManager.default.removeItem(at: meetingRoot) }
        let (knowledgeStore, knowledgeRoot) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: knowledgeRoot) }

        let meetingA = try addMeeting(to: meetingStore, startedAt: Date(timeIntervalSince1970: 1_700_000_000), segments: [])
        try meetingStore.overwriteSegments(
            [
                segment(id: "\(meetingA)-mic-0000", meetingID: meetingA, startMs: 0, text: "Перше речення"),
                segment(id: "\(meetingA)-mic-0001", meetingID: meetingA, startMs: 1_000, text: "Друге речення")
            ],
            for: meetingA
        )
        let meetingB = try addMeeting(to: meetingStore, startedAt: Date(timeIntervalSince1970: 1_700_001_000), segments: [])
        try meetingStore.overwriteSegments(
            [segment(id: "\(meetingB)-mic-0000", meetingID: meetingB, startMs: 0, text: "Третє речення")],
            for: meetingB
        )

        let report = try knowledgeStore.importMeetings(from: meetingStore)

        XCTAssertEqual(report.meetingsSeen, 2)
        XCTAssertEqual(report.segmentsImported, 3)
        XCTAssertEqual(report.segmentsSkipped, 0)
        XCTAssertEqual(try knowledgeStore.meetingCount(), 2)
        XCTAssertEqual(try knowledgeStore.segmentCount(), 3)
        XCTAssertEqual(try knowledgeStore.segments(meetingID: meetingA).count, 2)
        XCTAssertEqual(try knowledgeStore.segments(meetingID: meetingB).count, 1)
    }

    func testImportingTwiceChangesNothing() throws {
        let (meetingStore, meetingRoot) = makeMeetingStore()
        defer { try? FileManager.default.removeItem(at: meetingRoot) }
        let (knowledgeStore, knowledgeRoot) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: knowledgeRoot) }

        let meetingID = try addMeeting(
            to: meetingStore,
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            segments: []
        )
        try meetingStore.overwriteSegments(
            [segment(id: "x-mic-0000", meetingID: meetingID, startMs: 0, text: "Одне")],
            for: meetingID
        )

        let first = try knowledgeStore.importMeetings(from: meetingStore)
        let countAfterFirst = try knowledgeStore.segmentCount()
        let second = try knowledgeStore.importMeetings(from: meetingStore)
        let countAfterSecond = try knowledgeStore.segmentCount()

        XCTAssertEqual(first.segmentsImported, second.segmentsImported)
        XCTAssertEqual(countAfterFirst, countAfterSecond)
        XCTAssertEqual(try knowledgeStore.meetingCount(), 1)
        XCTAssertEqual(try knowledgeStore.segments(meetingID: meetingID).map(\.text), ["Одне"])
    }

    func testMeetingWithNoSegmentsImportsAsZeroSegmentsNotAnError() throws {
        let (meetingStore, meetingRoot) = makeMeetingStore()
        defer { try? FileManager.default.removeItem(at: meetingRoot) }
        let (knowledgeStore, knowledgeRoot) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: knowledgeRoot) }

        let meetingID = try addMeeting(to: meetingStore, startedAt: Date(timeIntervalSince1970: 1_700_000_000), segments: [])

        let report = try knowledgeStore.importMeetings(from: meetingStore)

        XCTAssertEqual(report.meetingsSeen, 1)
        XCTAssertEqual(report.segmentsImported, 0)
        XCTAssertNotNil(try knowledgeStore.meeting(id: meetingID))
        XCTAssertEqual(try knowledgeStore.segments(meetingID: meetingID), [])
    }

    // MARK: - Rebuild: the core invariant

    func testDeleteDatabaseRebuildEqualsFirstImport() throws {
        let (meetingStore, meetingRoot) = makeMeetingStore()
        defer { try? FileManager.default.removeItem(at: meetingRoot) }
        let knowledgeRoot = scratchDirectory()
        defer { try? FileManager.default.removeItem(at: knowledgeRoot) }
        let dbURL = knowledgeRoot.appendingPathComponent("knowledge.sqlite")

        let meetingA = try addMeeting(to: meetingStore, startedAt: Date(timeIntervalSince1970: 1_700_000_000), segments: [])
        try meetingStore.overwriteSegments(
            [
                segment(id: "\(meetingA)-mic-0000", meetingID: meetingA, startMs: 0, text: "Раз"),
                segment(id: "\(meetingA)-mic-0001", meetingID: meetingA, startMs: 1_000, text: "Два")
            ],
            for: meetingA
        )
        let meetingB = try addMeeting(to: meetingStore, startedAt: Date(timeIntervalSince1970: 1_700_002_000), segments: [])
        try meetingStore.overwriteSegments(
            [segment(id: "\(meetingB)-mic-0000", meetingID: meetingB, startMs: 0, text: "Три")],
            for: meetingB
        )

        let firstStore = try KnowledgeStore(databaseURL: dbURL)
        let firstReport = try firstStore.importMeetings(from: meetingStore)
        let firstMeetingCount = try firstStore.meetingCount()
        let firstSegmentCount = try firstStore.segmentCount()
        let firstSegmentsA = try firstStore.segments(meetingID: meetingA)
        let firstSegmentsB = try firstStore.segments(meetingID: meetingB)
        firstStore.close()

        // Delete the database entirely.
        try FileManager.default.removeItem(at: dbURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dbURL.path))

        // Reopen fresh (migrations run again on an empty file) and rebuild.
        let rebuiltStore = try KnowledgeStore(databaseURL: dbURL)
        defer { rebuiltStore.close() }
        let rebuiltReport = try rebuiltStore.rebuild(from: meetingStore)

        XCTAssertEqual(rebuiltReport, firstReport)
        XCTAssertEqual(try rebuiltStore.meetingCount(), firstMeetingCount)
        XCTAssertEqual(try rebuiltStore.segmentCount(), firstSegmentCount)
        XCTAssertEqual(try rebuiltStore.segments(meetingID: meetingA), firstSegmentsA)
        XCTAssertEqual(try rebuiltStore.segments(meetingID: meetingB), firstSegmentsB)
    }

    /// The decision this task calls out explicitly: rebuild clears and
    /// repopulates only `meeting`/`segment` (what is derivable from
    /// `MeetingStore`'s files). It never touches `person`/`claim`/etc,
    /// because nothing in this phase ever writes those from a file - they
    /// only exist because something put them there directly. So hand-
    /// entered data must survive a rebuild untouched.
    func testRebuildPreservesHandEnteredPersonAndConfirmedClaim() throws {
        let (meetingStore, meetingRoot) = makeMeetingStore()
        defer { try? FileManager.default.removeItem(at: meetingRoot) }
        let (knowledgeStore, knowledgeRoot) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: knowledgeRoot) }

        let meetingID = try addMeeting(to: meetingStore, startedAt: Date(timeIntervalSince1970: 1_700_000_000), segments: [])
        let seg = segment(id: "\(meetingID)-mic-0000", meetingID: meetingID, startMs: 0, text: "Бюджет обговорили")
        try meetingStore.overwriteSegments([seg], for: meetingID)
        _ = try knowledgeStore.importMeetings(from: meetingStore)

        let person = try knowledgeStore.upsertPerson(Person(name: "Nadia", company: "Acme"))
        guard let claim = Claim(text: "Бюджет затверджено", meetingID: meetingID, segmentIDs: [seg.segmentID]) else {
            XCTFail("claim should have been constructible")
            return
        }
        _ = try knowledgeStore.proposeClaim(claim)
        let confirmed = try knowledgeStore.confirmClaim(claim.id)
        XCTAssertEqual(confirmed.status, .confirmed)

        let report = try knowledgeStore.rebuild(from: meetingStore)
        XCTAssertEqual(report.segmentsImported, 1)

        let personAfter = try knowledgeStore.person(id: person.id)
        XCTAssertEqual(personAfter?.company, "Acme")

        let claimAfter = try knowledgeStore.claim(id: claim.id)
        XCTAssertEqual(claimAfter?.status, .confirmed)
        XCTAssertEqual(claimAfter?.segmentIDs, [seg.segmentID])

        // The derived data was also correctly rebuilt.
        XCTAssertEqual(try knowledgeStore.segments(meetingID: meetingID).map(\.text), ["Бюджет обговорили"])
    }

    // MARK: - Claim rules

    func testClaimWithNoSegmentIDsIsRefused() {
        XCTAssertNil(Claim(text: "Нічого не підтверджує", segmentIDs: []))
        XCTAssertNotNil(Claim(text: "Підтверджує сегмент", segmentIDs: ["seg-1"]))
    }

    func testClaimWithNeitherSegmentsNorChunksIsRefused() {
        XCTAssertNil(Claim(text: "Нічого не підтверджує", segmentIDs: [], chunkIDs: []))
    }

    func testClaimCitingOnlyAChunkIsValid() {
        guard let claim = Claim(text: "Документ каже дедлайн у вересні", chunkIDs: ["chunk-1"]) else {
            return XCTFail("a claim citing a chunk alone must be constructible")
        }
        XCTAssertTrue(claim.segmentIDs.isEmpty)
        XCTAssertEqual(claim.chunkIDs, ["chunk-1"])
        XCTAssertEqual(claim.status, .proposed)
    }

    func testConfirmedCannotBeReachedExceptThroughConfirm() throws {
        guard var claim = Claim(text: "Проєкт запускаємо в липні", segmentIDs: ["seg-1"]) else {
            return XCTFail("claim should have been constructible")
        }
        XCTAssertEqual(claim.status, .proposed)
        // There is no public setter for `status` - the only way to reach
        // `.confirmed` is the `confirm()` method itself.
        claim.confirm()
        XCTAssertEqual(claim.status, .confirmed)

        let (knowledgeStore, root) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        guard let fresh = Claim(text: "Друга заявка", segmentIDs: ["seg-2"]) else {
            return XCTFail("claim should have been constructible")
        }
        _ = try knowledgeStore.proposeClaim(fresh)
        XCTAssertEqual(try knowledgeStore.claim(id: fresh.id)?.status, .proposed)
        let confirmed = try knowledgeStore.confirmClaim(fresh.id)
        XCTAssertEqual(confirmed.status, .confirmed)
        XCTAssertEqual(try knowledgeStore.claim(id: fresh.id)?.status, .confirmed)
    }

    func testSupersedingLeavesBothClaimsReadableOldOneSuperseded() throws {
        let (knowledgeStore, root) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        guard let original = Claim(text: "Реліз у вересні", segmentIDs: ["seg-9"]) else {
            return XCTFail("claim should have been constructible")
        }
        _ = try knowledgeStore.proposeClaim(original)
        _ = try knowledgeStore.confirmClaim(original.id)

        let (old, new) = try knowledgeStore.supersedeClaim(original.id, with: "Реліз перенесено на жовтень")

        XCTAssertEqual(old.status, .superseded)
        XCTAssertEqual(new.status, .proposed)
        XCTAssertEqual(new.supersedesID, original.id)

        let oldReadBack = try knowledgeStore.claim(id: original.id)
        let newReadBack = try knowledgeStore.claim(id: new.id)
        XCTAssertEqual(oldReadBack?.status, .superseded)
        XCTAssertEqual(oldReadBack?.text, "Реліз у вересні")
        XCTAssertEqual(newReadBack?.text, "Реліз перенесено на жовтень")
        XCTAssertEqual(newReadBack?.supersedesID, original.id)
    }

    // MARK: - Claim <-> document chunk citations

    private func makeDocument(id: String = UUID().uuidString, sourcePath: String? = nil, title: String, checksum: String) -> KnowledgeDocument {
        KnowledgeDocument(id: id, title: title, sourcePath: sourcePath, checksum: checksum, byteCount: checksum.utf8.count)
    }

    private func chunk(id: String = UUID().uuidString, documentID: String, ordinal: Int = 0, text: String) -> DocumentChunk {
        DocumentChunk(id: id, documentID: documentID, ordinal: ordinal, startOffset: 0, endOffset: text.utf16.count, text: text)
    }

    func testClaimsCitingDocumentIDFindsClaimsThroughTheirChunks() throws {
        let (knowledgeStore, root) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let document = makeDocument(title: "Contract", checksum: "checksum-only")
        let docChunk = chunk(documentID: document.id, text: "Payment due within 30 days")
        // A fresh document with no existing row for its id/path always
        // inserts, so calling `ingest` directly (rather than
        // `upsertDocument` first) is what actually writes the chunk.
        _ = try knowledgeStore.ingest(document: document, chunks: [docChunk])

        guard let claim = Claim(text: "Payment is due within 30 days", chunkIDs: [docChunk.id]) else {
            return XCTFail("claim should have been constructible")
        }
        _ = try knowledgeStore.proposeClaim(claim)

        guard let unrelated = Claim(text: "Something unrelated", segmentIDs: ["seg-x"]) else {
            return XCTFail("claim should have been constructible")
        }
        _ = try knowledgeStore.proposeClaim(unrelated)

        let citing = try knowledgeStore.claimsCiting(documentID: document.id)
        XCTAssertEqual(citing.map(\.id), [claim.id])
    }

    func testDocumentReingestedWithDifferentBytesSurfacesEveryClaimThatCitedIt() throws {
        let (knowledgeStore, root) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let sourcePath = "/tmp/fake-\(UUID().uuidString).txt"
        let firstDocument = makeDocument(sourcePath: sourcePath, title: "Spec", checksum: "checksum-v1")
        let firstChunk = chunk(documentID: firstDocument.id, text: "Deadline is September")
        let insertOutcome = try knowledgeStore.ingest(document: firstDocument, chunks: [firstChunk])
        guard case .inserted(let inserted) = insertOutcome else {
            return XCTFail("expected .inserted, got \(insertOutcome)")
        }

        guard let claim = Claim(text: "The deadline is September", chunkIDs: [firstChunk.id]) else {
            return XCTFail("claim should have been constructible")
        }
        _ = try knowledgeStore.proposeClaim(claim)

        let checkpoint = Date()

        let secondDocument = makeDocument(sourcePath: sourcePath, title: "Spec", checksum: "checksum-v2")
        let secondChunk = chunk(documentID: secondDocument.id, text: "Deadline is October")
        let changeOutcome = try knowledgeStore.ingest(document: secondDocument, chunks: [secondChunk])
        guard case .changed(let previous, let current) = changeOutcome else {
            return XCTFail("expected .changed, got \(changeOutcome)")
        }
        XCTAssertEqual(previous.checksum, "checksum-v1")
        XCTAssertEqual(current.id, inserted.id, "the row keeps its id across a change so an old citation by document id still resolves")

        let affected = try knowledgeStore.claimsAffectedByChangedDocuments(since: checkpoint)
        XCTAssertEqual(affected.map(\.id), [claim.id])
    }

    /// What happens to a claim whose cited chunk no longer exists after a
    /// re-ingest, made concrete: the citation is never dropped
    /// (`claim.chunkIDs` still names the dead chunk, and the claim is still
    /// findable by document id), but `orphanedChunkIDs(for:)` names exactly
    /// which of its citations stopped quoting anything real - visible, not
    /// silently swallowed.
    func testAClaimWhoseCitedChunkVanishedIsVisibleAsOrphanedNotSilentlyDropped() throws {
        let (knowledgeStore, root) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let sourcePath = "/tmp/fake-\(UUID().uuidString).txt"
        let firstDocument = makeDocument(sourcePath: sourcePath, title: "Spec", checksum: "checksum-v1")
        let firstChunk = chunk(documentID: firstDocument.id, text: "Deadline is September")
        _ = try knowledgeStore.ingest(document: firstDocument, chunks: [firstChunk])

        guard let claim = Claim(text: "The deadline is September", chunkIDs: [firstChunk.id]) else {
            return XCTFail("claim should have been constructible")
        }
        _ = try knowledgeStore.proposeClaim(claim)
        XCTAssertEqual(try knowledgeStore.orphanedChunkIDs(for: claim), [], "the chunk still exists, nothing is orphaned yet")

        let secondDocument = makeDocument(sourcePath: sourcePath, title: "Spec", checksum: "checksum-v2")
        let secondChunk = chunk(documentID: secondDocument.id, text: "Deadline is October")
        _ = try knowledgeStore.ingest(document: secondDocument, chunks: [secondChunk])

        let reread = try XCTUnwrap(knowledgeStore.claim(id: claim.id))
        XCTAssertEqual(reread.chunkIDs, [firstChunk.id], "the citation itself is not rewritten or dropped by a re-ingest")
        XCTAssertEqual(
            try knowledgeStore.claimsCiting(documentID: firstDocument.id).map(\.id), [claim.id],
            "the claim must still be findable through the document it cited, even though that chunk is gone"
        )

        let orphaned = try knowledgeStore.orphanedChunkIDs(for: reread)
        XCTAssertEqual(orphaned, [firstChunk.id], "the vanished chunk must be named, not hidden")
    }

    // MARK: - Contradiction

    func testContradictionPairIsSurfacedCompatibleClaimsAreNot() throws {
        let (meetingStore, meetingRoot) = makeMeetingStore()
        defer { try? FileManager.default.removeItem(at: meetingRoot) }
        let (knowledgeStore, knowledgeRoot) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: knowledgeRoot) }

        let meetingID = try addMeeting(to: meetingStore, startedAt: Date(timeIntervalSince1970: 1_700_000_000), segments: [])
        let segA = segment(id: "\(meetingID)-mic-0000", meetingID: meetingID, startMs: 0, text: "Реліз буде готовий вчасно")
        let segB = segment(id: "\(meetingID)-mic-0001", meetingID: meetingID, startMs: 1_000, text: "Реліз не буде готовий вчасно")
        let segC = segment(id: "\(meetingID)-mic-0002", meetingID: meetingID, startMs: 2_000, text: "Бюджет затверджено на наступний квартал")
        try meetingStore.overwriteSegments([segA, segB, segC], for: meetingID)
        _ = try knowledgeStore.importMeetings(from: meetingStore)

        guard let claimA = Claim(text: "Реліз проєкту буде готовий вчасно", meetingID: meetingID, segmentIDs: [segA.segmentID]) else {
            return XCTFail("claim should have been constructible")
        }
        guard let claimB = Claim(text: "Реліз проєкту не буде готовий вчасно", meetingID: meetingID, segmentIDs: [segB.segmentID]) else {
            return XCTFail("claim should have been constructible")
        }
        guard let claimC = Claim(text: "Бюджет проєкту затверджено на наступний квартал", meetingID: meetingID, segmentIDs: [segC.segmentID]) else {
            return XCTFail("claim should have been constructible")
        }
        _ = try knowledgeStore.proposeClaim(claimA)
        _ = try knowledgeStore.proposeClaim(claimB)
        _ = try knowledgeStore.proposeClaim(claimC)

        let contradictions = try knowledgeStore.contradictions()
        XCTAssertEqual(contradictions.count, 1, "only the release-status pair should be flagged, got \(contradictions)")
        let pair = try XCTUnwrap(contradictions.first)
        XCTAssertEqual(Set([pair.first.id, pair.second.id]), Set([claimA.id, claimB.id]))

        // The compatible pair (A and C, or B and C) is never flagged - they
        // do not even share enough subject words to be considered.
        XCTAssertFalse(contradictions.contains { Set([$0.first.id, $0.second.id]).contains(claimC.id) })
    }

    // MARK: - Search

    func testSearchReturnsHitsAcrossSegmentsAndClaimsWithSource() throws {
        let (meetingStore, meetingRoot) = makeMeetingStore()
        defer { try? FileManager.default.removeItem(at: meetingRoot) }
        let (knowledgeStore, knowledgeRoot) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: knowledgeRoot) }

        let meetingID = try addMeeting(to: meetingStore, startedAt: Date(timeIntervalSince1970: 1_700_000_000), segments: [])
        let seg = segment(id: "\(meetingID)-mic-0000", meetingID: meetingID, startMs: 0, text: "Ми обговорили бюджет проєкту")
        try meetingStore.overwriteSegments([seg], for: meetingID)
        _ = try knowledgeStore.importMeetings(from: meetingStore)

        guard let claim = Claim(text: "Бюджет проєкту затверджено на наступний квартал", meetingID: meetingID, segmentIDs: [seg.segmentID]) else {
            return XCTFail("claim should have been constructible")
        }
        _ = try knowledgeStore.proposeClaim(claim)

        let hits = try knowledgeStore.search("бюджет", limit: 10)
        let sources = Set(hits.map(\.source))
        XCTAssertTrue(sources.contains(.segment), "expected a segment hit, got \(hits)")
        XCTAssertTrue(sources.contains(.claim), "expected a claim hit, got \(hits)")
        for hit in hits {
            XCTAssertFalse(hit.id.isEmpty)
            XCTAssertFalse(hit.text.isEmpty)
        }
    }

    func testFTS5IsAvailableOnThisPlatform() throws {
        // This pins the fallback decision down: if this ever starts
        // failing on some future SQLite build, `search` still works (via
        // the LIKE fallback) but the report must say so honestly rather
        // than silently degrading.
        let (knowledgeStore, root) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertTrue(knowledgeStore.isFTS5Available)
    }

    // MARK: - Voice links

    func testLinkingAVoiceAlreadyLinkedElsewhereMovesItAndTheOldPersonNoLongerListsIt() throws {
        let (knowledgeStore, root) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let oleh = try knowledgeStore.upsertPerson(Person(name: "Олег"))
        let nadia = try knowledgeStore.upsertPerson(Person(name: "Надія"))

        let attached = try knowledgeStore.linkVoice(speakerID: "voice-1", toPerson: oleh.id)
        XCTAssertEqual(attached, .attached)
        XCTAssertEqual(try knowledgeStore.voices(of: oleh.id), ["voice-1"])

        let moved = try knowledgeStore.linkVoice(speakerID: "voice-1", toPerson: nadia.id)
        XCTAssertEqual(moved, .moved(from: oleh.id))

        XCTAssertEqual(try knowledgeStore.voices(of: oleh.id), [], "the old person must no longer list the moved voice")
        XCTAssertEqual(try knowledgeStore.voices(of: nadia.id), ["voice-1"])
        XCTAssertEqual(try knowledgeStore.person(forVoice: "voice-1")?.id, nadia.id)
    }

    func testAPersonWithTwoVoicesListsBothAndBothResolveBackToThem() throws {
        let (knowledgeStore, root) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let nadia = try knowledgeStore.upsertPerson(Person(name: "Надія"))
        _ = try knowledgeStore.linkVoice(speakerID: "voice-office", toPerson: nadia.id)
        _ = try knowledgeStore.linkVoice(speakerID: "voice-home", toPerson: nadia.id)

        XCTAssertEqual(Set(try knowledgeStore.voices(of: nadia.id)), ["voice-office", "voice-home"])
        XCTAssertEqual(try knowledgeStore.person(forVoice: "voice-office")?.id, nadia.id)
        XCTAssertEqual(try knowledgeStore.person(forVoice: "voice-home")?.id, nadia.id)
    }

    func testUnlinkingAVoiceLeavesItBelongingToNobody() throws {
        let (knowledgeStore, root) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let nadia = try knowledgeStore.upsertPerson(Person(name: "Надія"))
        _ = try knowledgeStore.linkVoice(speakerID: "voice-1", toPerson: nadia.id)
        try knowledgeStore.unlinkVoice(speakerID: "voice-1")

        XCTAssertNil(try knowledgeStore.person(forVoice: "voice-1"))
        XCTAssertEqual(try knowledgeStore.voices(of: nadia.id), [])
    }

    func testLinkingAVoiceToAPersonThatDoesNotExistThrowsRatherThanSilentlyCreatingARow() throws {
        let (knowledgeStore, root) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        XCTAssertThrowsError(try knowledgeStore.linkVoice(speakerID: "voice-1", toPerson: "nobody")) { error in
            XCTAssertEqual(error as? KnowledgeStoreError, .notFound("person nobody"))
        }
        XCTAssertNil(try knowledgeStore.person(forVoice: "voice-1"))
    }

    // MARK: - A segment written before this task must still resolve

    /// `profileID` on a segment means, and has always meant, the *voice*
    /// (`SpeakerDirectory.Speaker.id` / `KnowledgeStore` voice id) - never
    /// the person. A segment written by the pre-existing
    /// `SpeakerAssignment.assign`/`createProfile` before this task's
    /// `linkVoice` existed already carries exactly that shape: a bare voice
    /// id and no idea of a person at all. Linking that same voice id to a
    /// person after the fact must be enough to make the segment resolve to
    /// somebody, with nothing about the segment itself rewritten.
    func testASegmentCarryingAnOldStyleProfileIDStillResolvesToItsPersonOnceLinked() throws {
        let (meetingStore, meetingRoot) = makeMeetingStore()
        defer { try? FileManager.default.removeItem(at: meetingRoot) }
        let (knowledgeStore, knowledgeRoot) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: knowledgeRoot) }

        let meetingID = try addMeeting(to: meetingStore, startedAt: Date(timeIntervalSince1970: 1_700_000_000), segments: [])
        // Exactly what the old `SpeakerAssignment.assign` already wrote
        // before this task: a bare SpeakerDirectory voice id, no person in
        // sight.
        let oldStyleSegment = segment(id: "\(meetingID)-mic-0000", meetingID: meetingID, startMs: 0, text: "Привіт")
        var withOldProfile = oldStyleSegment
        withOldProfile.profileID = "profile-nadia"
        try meetingStore.overwriteSegments([withOldProfile], for: meetingID)
        _ = try knowledgeStore.importMeetings(from: meetingStore)

        XCTAssertNil(try knowledgeStore.person(forVoice: "profile-nadia"), "not yet linked to anybody")

        let nadia = try knowledgeStore.upsertPerson(Person(name: "Надія"))
        _ = try knowledgeStore.linkVoice(speakerID: "profile-nadia", toPerson: nadia.id)

        XCTAssertEqual(try knowledgeStore.person(forVoice: "profile-nadia")?.id, nadia.id)
        XCTAssertEqual(try knowledgeStore.people(inMeeting: meetingID).map(\.id), [nadia.id])
    }

    // MARK: - Meeting <-> Project

    func testAMeetingBelongsToAtMostOneProjectAttachingToASecondMovesIt() throws {
        let (meetingStore, meetingRoot) = makeMeetingStore()
        defer { try? FileManager.default.removeItem(at: meetingRoot) }
        let (knowledgeStore, knowledgeRoot) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: knowledgeRoot) }

        let meetingID = try addMeeting(to: meetingStore, startedAt: Date(timeIntervalSince1970: 1_700_000_000), segments: [])
        _ = try knowledgeStore.importMeetings(from: meetingStore)

        let projectA = try knowledgeStore.upsertProject(Project(name: "Проєкт А"))
        let projectB = try knowledgeStore.upsertProject(Project(name: "Проєкт Б"))

        try knowledgeStore.attachMeeting(meetingID, toProject: projectA.id)
        XCTAssertEqual(try knowledgeStore.project(ofMeeting: meetingID)?.id, projectA.id)
        XCTAssertEqual(try knowledgeStore.meetings(inProject: projectA.id).map(\.id), [meetingID])

        try knowledgeStore.attachMeeting(meetingID, toProject: projectB.id)
        XCTAssertEqual(try knowledgeStore.project(ofMeeting: meetingID)?.id, projectB.id)
        XCTAssertEqual(try knowledgeStore.meetings(inProject: projectA.id), [], "the old project must no longer list the moved meeting")
        XCTAssertEqual(try knowledgeStore.meetings(inProject: projectB.id).map(\.id), [meetingID])
    }

    func testDetachingAMeetingLeavesItBelongingToNoProject() throws {
        let (meetingStore, meetingRoot) = makeMeetingStore()
        defer { try? FileManager.default.removeItem(at: meetingRoot) }
        let (knowledgeStore, knowledgeRoot) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: knowledgeRoot) }

        let meetingID = try addMeeting(to: meetingStore, startedAt: Date(timeIntervalSince1970: 1_700_000_000), segments: [])
        _ = try knowledgeStore.importMeetings(from: meetingStore)
        let project = try knowledgeStore.upsertProject(Project(name: "Проєкт"))
        try knowledgeStore.attachMeeting(meetingID, toProject: project.id)

        try knowledgeStore.detachMeeting(meetingID)

        XCTAssertNil(try knowledgeStore.project(ofMeeting: meetingID))
        XCTAssertEqual(try knowledgeStore.meetings(inProject: project.id), [])
    }

    // MARK: - people(inMeeting:)

    func testPeopleInMeetingReflectsTheLinksAndNeedsNoSeparateBookkeeping() throws {
        let (meetingStore, meetingRoot) = makeMeetingStore()
        defer { try? FileManager.default.removeItem(at: meetingRoot) }
        let (knowledgeStore, knowledgeRoot) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: knowledgeRoot) }

        let meetingID = try addMeeting(to: meetingStore, startedAt: Date(timeIntervalSince1970: 1_700_000_000), segments: [])
        var segmentA = segment(id: "\(meetingID)-sys-0000", meetingID: meetingID, speakerID: "Speaker 1", startMs: 0, text: "Привіт")
        segmentA.profileID = "voice-1"
        var segmentB = segment(id: "\(meetingID)-sys-0001", meetingID: meetingID, speakerID: "Speaker 2", startMs: 1_000, text: "Добрий день")
        segmentB.profileID = "voice-2"
        try meetingStore.overwriteSegments([segmentA, segmentB], for: meetingID)
        _ = try knowledgeStore.importMeetings(from: meetingStore)

        // Nobody is linked yet - no separate bookkeeping means this is
        // empty even though the segments exist and carry voice ids.
        XCTAssertEqual(try knowledgeStore.people(inMeeting: meetingID), [])

        let nadia = try knowledgeStore.upsertPerson(Person(name: "Надія"))
        _ = try knowledgeStore.linkVoice(speakerID: "voice-1", toPerson: nadia.id)

        XCTAssertEqual(try knowledgeStore.people(inMeeting: meetingID).map(\.id), [nadia.id])

        let oleh = try knowledgeStore.upsertPerson(Person(name: "Олег"))
        _ = try knowledgeStore.linkVoice(speakerID: "voice-2", toPerson: oleh.id)

        XCTAssertEqual(Set(try knowledgeStore.people(inMeeting: meetingID).map(\.id)), [nadia.id, oleh.id])

        // Unlinking removes them from the derived list too, without
        // touching a single segment.
        try knowledgeStore.unlinkVoice(speakerID: "voice-2")
        XCTAssertEqual(try knowledgeStore.people(inMeeting: meetingID).map(\.id), [nadia.id])
    }

    // MARK: - Reachability

    func testReachabilityFromAPersonToTheirMeetingsAndClaimsAndFromAMeetingBackToItsPeople() throws {
        let (meetingStore, meetingRoot) = makeMeetingStore()
        defer { try? FileManager.default.removeItem(at: meetingRoot) }
        let (knowledgeStore, knowledgeRoot) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: knowledgeRoot) }

        let meetingID = try addMeeting(to: meetingStore, startedAt: Date(timeIntervalSince1970: 1_700_000_000), segments: [])
        var seg = segment(id: "\(meetingID)-sys-0000", meetingID: meetingID, speakerID: "Speaker 1", startMs: 0, text: "Бюджет обговорили")
        seg.profileID = "voice-1"
        try meetingStore.overwriteSegments([seg], for: meetingID)
        _ = try knowledgeStore.importMeetings(from: meetingStore)

        let project = try knowledgeStore.upsertProject(Project(name: "Проєкт"))
        try knowledgeStore.attachMeeting(meetingID, toProject: project.id)

        let nadia = try knowledgeStore.upsertPerson(Person(name: "Надія"))
        _ = try knowledgeStore.linkVoice(speakerID: "voice-1", toPerson: nadia.id)

        guard let claim = Claim(text: "Бюджет затверджено", meetingID: meetingID, segmentIDs: [seg.segmentID], personID: nadia.id) else {
            return XCTFail("claim should have been constructible")
        }
        _ = try knowledgeStore.proposeClaim(claim)

        let task = try knowledgeStore.upsertTask(KnowledgeTask(text: "Надіслати звіт", ownerPersonID: nadia.id))

        // Person -> meetings, claims, tasks, projects.
        XCTAssertEqual(try knowledgeStore.meetings(ofPerson: nadia.id).map(\.id), [meetingID])
        XCTAssertEqual(try knowledgeStore.claims(ofPerson: nadia.id).map(\.id), [claim.id])
        XCTAssertEqual(try knowledgeStore.tasks(ofPerson: nadia.id).map(\.id), [task.id])
        XCTAssertEqual(try knowledgeStore.projects(ofPerson: nadia.id).map(\.id), [project.id])

        // Meeting -> project, people.
        XCTAssertEqual(try knowledgeStore.project(ofMeeting: meetingID)?.id, project.id)
        XCTAssertEqual(try knowledgeStore.people(inMeeting: meetingID).map(\.id), [nadia.id])

        // A search hit reaches back to both.
        let hits = try knowledgeStore.search("Бюджет", limit: 10)
        let segmentHit = try XCTUnwrap(hits.first { $0.source == .segment })
        XCTAssertEqual(try knowledgeStore.person(forHit: segmentHit)?.id, nadia.id)
        XCTAssertEqual(try knowledgeStore.project(forHit: segmentHit)?.id, project.id)

        let claimHit = try XCTUnwrap(hits.first { $0.source == .claim })
        XCTAssertEqual(try knowledgeStore.person(forHit: claimHit)?.id, nadia.id)
        XCTAssertEqual(try knowledgeStore.project(forHit: claimHit)?.id, project.id)
    }

    /// Saving an edited name must not decide which voices are someone's.
    ///
    /// `upsertPerson` used to delete every voice link and rewrite them from the
    /// struct it was handed, so a UI that fetched a person, then linked a voice,
    /// then saved a corrected name would silently delete that voice. No error,
    /// nothing on screen - the link was simply gone.
    func testSavingANameDoesNotDeleteAVoiceLinkedSinceItWasFetched() throws {
        let (store, root) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        var person = Person(id: "p1", name: "Nadia")
        _ = try store.upsertPerson(person)

        // A UI is holding `person` from before this link happened.
        _ = try store.linkVoice(speakerID: "voice-a", toPerson: "p1")
        XCTAssertEqual(try store.voices(of: "p1"), ["voice-a"])

        person.name = "Nadia K."
        _ = try store.upsertPerson(person)

        XCTAssertEqual(try store.voices(of: "p1"), ["voice-a"], "the voice survived the rename")
        XCTAssertEqual(try store.person(forVoice: "voice-a")?.name, "Nadia K.")
    }

    /// Taking a voice away is an explicit act, and still works.
    func testUnlinkIsTheOnlyWayAVoiceLeavesAPerson() throws {
        let (store, root) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try store.upsertPerson(Person(id: "p1", name: "Nadia"))
        _ = try store.linkVoice(speakerID: "voice-a", toPerson: "p1")
        try store.unlinkVoice(speakerID: "voice-a")
        XCTAssertTrue(try store.voices(of: "p1").isEmpty)
        XCTAssertNil(try store.person(forVoice: "voice-a"))
    }

    // MARK: - Task state transitions

    /// Every task enters `.open`, and `complete()`/`drop()`/`reopen()` are
    /// the only things that ever move it - there is no public setter for
    /// `status`, the same shape `Claim` already enforces for itself.
    func testEveryTaskEntersOpenAndOnlyCompleteDropReopenChangeStatus() throws {
        var task = KnowledgeTask(text: "Надіслати звіт")
        XCTAssertEqual(task.status, .open)

        task.complete()
        XCTAssertEqual(task.status, .done)

        task.reopen()
        XCTAssertEqual(task.status, .open)

        task.drop()
        XCTAssertEqual(task.status, .dropped)

        task.reopen()
        XCTAssertEqual(task.status, .open)
    }

    /// Dropping a task does not delete it - it stays exactly as readable as
    /// an open one, because it is evidence someone decided not to do it.
    func testADroppedTaskIsStillReadable() throws {
        let (store, root) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let task = try store.upsertTask(KnowledgeTask(text: "Замовити кейтеринг"))
        let dropped = try store.dropTask(task.id)

        XCTAssertEqual(dropped.status, .dropped)
        let readBack = try store.task(id: task.id)
        XCTAssertEqual(readBack?.status, .dropped)
        XCTAssertEqual(readBack?.text, "Замовити кейтеринг", "a dropped task keeps its full record, not just a status flag")
        XCTAssertEqual(try store.allTasks().map(\.id), [task.id], "dropping never removes the row")

        let reopened = try store.reopenTask(task.id)
        XCTAssertEqual(reopened.status, .open)
    }

    func testCompleteTaskPersistsThroughTheStore() throws {
        let (store, root) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let task = try store.upsertTask(KnowledgeTask(text: "Оплатити рахунок"))
        XCTAssertEqual(try store.task(id: task.id)?.status, .open)

        _ = try store.completeTask(task.id)
        XCTAssertEqual(try store.task(id: task.id)?.status, .done)
    }

    // MARK: - taskProvenance

    /// A task traces back to what was actually said: the segments it
    /// cites, and through them the meeting and the speaker label - not a
    /// separate record that could drift from the transcript.
    func testTaskProvenanceReturnsTheSegmentsTheMeetingAndTheSpeaker() throws {
        let (meetingStore, meetingRoot) = makeMeetingStore()
        defer { try? FileManager.default.removeItem(at: meetingRoot) }
        let (knowledgeStore, knowledgeRoot) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: knowledgeRoot) }

        let meetingID = try addMeeting(to: meetingStore, startedAt: Date(timeIntervalSince1970: 1_700_000_000), segments: [])
        let seg = segment(id: "\(meetingID)-sys-0000", meetingID: meetingID, speakerID: "Speaker 1", startMs: 0, text: "Надішлю контракт до пʼятниці")
        try meetingStore.overwriteSegments([seg], for: meetingID)
        _ = try knowledgeStore.importMeetings(from: meetingStore)

        let task = try knowledgeStore.upsertTask(
            KnowledgeTask(text: "Надіслати контракт", sourceSegmentIDs: [seg.segmentID])
        )

        let provenance = try XCTUnwrap(knowledgeStore.taskProvenance(task.id))
        XCTAssertEqual(provenance.segments.map(\.segmentID), [seg.segmentID])
        XCTAssertEqual(provenance.meeting?.id, meetingID)
        XCTAssertEqual(provenance.speakerIDs, ["Speaker 1"])
    }

    /// A task nobody could trace to any speech - hand-entered, with no
    /// citation - reports exactly that emptiness rather than a guess.
    func testTaskProvenanceOfAnUncitedTaskIsEmptyNotAGuess() throws {
        let (store, root) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let task = try store.upsertTask(KnowledgeTask(text: "Купити каву для офісу"))
        let provenance = try XCTUnwrap(store.taskProvenance(task.id))

        XCTAssertTrue(provenance.segments.isEmpty)
        XCTAssertNil(provenance.meeting)
        XCTAssertTrue(provenance.speakerIDs.isEmpty)
    }

    func testTaskProvenanceOfAnUnknownTaskIsNil() throws {
        let (store, root) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertNil(try store.taskProvenance("no-such-task"))
    }

    // MARK: - openTasksBefore

    /// The carry-forward list a new meeting starts from: open tasks from
    /// earlier meetings, most recent meeting first, and never this
    /// meeting's own tasks even though they cite the same table.
    func testOpenTasksBeforeReturnsEarlierMeetingsOpenTasksAndNotThisMeetingsOwn() throws {
        let (meetingStore, meetingRoot) = makeMeetingStore()
        defer { try? FileManager.default.removeItem(at: meetingRoot) }
        let (knowledgeStore, knowledgeRoot) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: knowledgeRoot) }

        let meetingOld = try addMeeting(to: meetingStore, startedAt: Date(timeIntervalSince1970: 1_700_000_000), segments: [])
        try meetingStore.overwriteSegments(
            [segment(id: "\(meetingOld)-mic-0000", meetingID: meetingOld, startMs: 0, text: "Найстаріша нарада")],
            for: meetingOld
        )

        let meetingMiddle = try addMeeting(to: meetingStore, startedAt: Date(timeIntervalSince1970: 1_700_100_000), segments: [])
        try meetingStore.overwriteSegments(
            [segment(id: "\(meetingMiddle)-mic-0000", meetingID: meetingMiddle, startMs: 0, text: "Середня нарада")],
            for: meetingMiddle
        )

        let meetingNew = try addMeeting(to: meetingStore, startedAt: Date(timeIntervalSince1970: 1_700_200_000), segments: [])
        try meetingStore.overwriteSegments(
            [segment(id: "\(meetingNew)-mic-0000", meetingID: meetingNew, startMs: 0, text: "Найновіша нарада")],
            for: meetingNew
        )
        _ = try knowledgeStore.importMeetings(from: meetingStore)

        let oldTask = try knowledgeStore.upsertTask(
            KnowledgeTask(text: "Задача зі старої наради", sourceSegmentIDs: ["\(meetingOld)-mic-0000"])
        )
        let middleOpenTask = try knowledgeStore.upsertTask(
            KnowledgeTask(text: "Відкрита задача з середньої наради", sourceSegmentIDs: ["\(meetingMiddle)-mic-0000"])
        )
        let middleDoneTask = try knowledgeStore.upsertTask(
            KnowledgeTask(text: "Закрита задача з середньої наради", sourceSegmentIDs: ["\(meetingMiddle)-mic-0000"])
        )
        _ = try knowledgeStore.completeTask(middleDoneTask.id)
        let newTask = try knowledgeStore.upsertTask(
            KnowledgeTask(text: "Задача з найновішої наради", sourceSegmentIDs: ["\(meetingNew)-mic-0000"])
        )

        // Asked from the newest meeting: both earlier meetings' open tasks
        // come back, most recent meeting first, the completed task from
        // the middle meeting is excluded, and the newest meeting's own
        // task never appears.
        let carriedForward = try knowledgeStore.openTasksBefore(meetingNew)
        XCTAssertEqual(carriedForward.map(\.id), [middleOpenTask.id, oldTask.id])
        XCTAssertFalse(carriedForward.map(\.id).contains(newTask.id), "a meeting's carry-forward list must never include its own tasks")
        XCTAssertFalse(carriedForward.map(\.id).contains(middleDoneTask.id), "only open tasks carry forward")

        // Asked from the middle meeting: only the oldest meeting's open
        // task is earlier.
        XCTAssertEqual(try knowledgeStore.openTasksBefore(meetingMiddle).map(\.id), [oldTask.id])

        // Asked from the oldest meeting: nothing is earlier.
        XCTAssertEqual(try knowledgeStore.openTasksBefore(meetingOld), [])
    }

    // MARK: - tasks(forMeeting:) / openTasks() / tasks(dueBefore:)

    func testTasksForMeetingOpenTasksAndDueBefore() throws {
        let (meetingStore, meetingRoot) = makeMeetingStore()
        defer { try? FileManager.default.removeItem(at: meetingRoot) }
        let (knowledgeStore, knowledgeRoot) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: knowledgeRoot) }

        let meetingID = try addMeeting(to: meetingStore, startedAt: Date(timeIntervalSince1970: 1_700_000_000), segments: [])
        try meetingStore.overwriteSegments(
            [segment(id: "\(meetingID)-mic-0000", meetingID: meetingID, startMs: 0, text: "Одна нарада")],
            for: meetingID
        )
        _ = try knowledgeStore.importMeetings(from: meetingStore)

        let soon = Date(timeIntervalSince1970: 1_700_050_000)
        let later = Date(timeIntervalSince1970: 1_700_500_000)
        let taskWithDue = try knowledgeStore.upsertTask(
            KnowledgeTask(text: "Термінова задача", dueAt: soon, sourceSegmentIDs: ["\(meetingID)-mic-0000"])
        )
        let taskWithoutDue = try knowledgeStore.upsertTask(
            KnowledgeTask(text: "Задача без дедлайну", sourceSegmentIDs: ["\(meetingID)-mic-0000"])
        )
        let unrelatedHandEntered = try knowledgeStore.upsertTask(KnowledgeTask(text: "Задача без нaради"))

        XCTAssertEqual(
            Set(try knowledgeStore.tasks(forMeeting: meetingID).map(\.id)),
            [taskWithDue.id, taskWithoutDue.id],
            "a hand-entered task with no citation belongs to no meeting"
        )
        XCTAssertFalse(try knowledgeStore.tasks(forMeeting: meetingID).map(\.id).contains(unrelatedHandEntered.id))

        XCTAssertEqual(
            Set(try knowledgeStore.openTasks().map(\.id)),
            [taskWithDue.id, taskWithoutDue.id, unrelatedHandEntered.id]
        )

        XCTAssertEqual(try knowledgeStore.tasks(dueBefore: later).map(\.id), [taskWithDue.id])
        XCTAssertTrue(
            try knowledgeStore.tasks(dueBefore: Date(timeIntervalSince1970: 1_700_040_000)).isEmpty,
            "nothing is due before a date earlier than the only due date set"
        )
    }
}
