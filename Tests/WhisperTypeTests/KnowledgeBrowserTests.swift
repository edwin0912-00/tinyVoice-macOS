import XCTest
@testable import AEDWhisper

/// `KnowledgeBrowser` is the model behind `KnowledgeWindowController` - there
/// is no UI test target, so everything the window shows is proven here
/// instead: the inbox that makes the window worth opening, the rows and
/// details every list needs, search grouped by what it matched, and the
/// single invariant the whole Inbox section rests on - a claim or task only
/// ever changes status because one of the browser's four action methods was
/// called, never as a side effect of a read.
final class KnowledgeBrowserTests: XCTestCase {

    // MARK: - Fixtures (mirrors KnowledgeStoreTests - never the real
    // `~/Library/Application Support/AED Whisper`)

    private func scratchDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("knowledge-browser-\(UUID().uuidString)", isDirectory: true)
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

    @discardableResult
    private func addMeeting(to store: MeetingStore, startedAt: Date, segments: [MeetingSegment]) throws -> String {
        let session = try store.startSession(now: startedAt)
        if !segments.isEmpty {
            try store.writeSegments(segments, for: session.id)
        }
        return session.id
    }

    private func makeDocument(id: String = UUID().uuidString, sourcePath: String? = nil, title: String, checksum: String) -> KnowledgeDocument {
        KnowledgeDocument(id: id, title: title, sourcePath: sourcePath, checksum: checksum, byteCount: checksum.utf8.count)
    }

    private func chunk(id: String = UUID().uuidString, documentID: String, ordinal: Int = 0, text: String) -> DocumentChunk {
        DocumentChunk(id: id, documentID: documentID, ordinal: ordinal, startOffset: 0, endOffset: text.utf16.count, text: text)
    }

    // MARK: - Inbox

    func testEmptyStoreInboxIsEmpty() throws {
        let (knowledgeStore, root) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let browser = KnowledgeBrowser(store: knowledgeStore)

        let inbox = browser.inbox()
        XCTAssertTrue(inbox.isEmpty)
        XCTAssertEqual(inbox.proposedClaims, [])
        XCTAssertEqual(inbox.contradictions, [])
        XCTAssertEqual(inbox.carriedOverTasks, [])
        XCTAssertEqual(inbox.changedDocuments, [])
    }

    func testInboxSurfacesProposedClaimsContradictionsCarriedOverTasksAndChangedDocuments() throws {
        let (meetingStore, meetingRoot) = makeMeetingStore()
        defer { try? FileManager.default.removeItem(at: meetingRoot) }
        let (knowledgeStore, knowledgeRoot) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: knowledgeRoot) }
        let browser = KnowledgeBrowser(store: knowledgeStore)

        // A meeting with two contradicting statements and one task.
        let meetingID = try addMeeting(to: meetingStore, startedAt: Date(timeIntervalSince1970: 1_700_000_000), segments: [])
        let segYes = segment(id: "\(meetingID)-mic-0000", meetingID: meetingID, speakerID: "Speaker 1", startMs: 0, text: "Реліз буде готовий вчасно")
        let segNo = segment(id: "\(meetingID)-mic-0001", meetingID: meetingID, speakerID: "Speaker 2", startMs: 1_000, text: "Реліз не буде готовий вчасно")
        let segTask = segment(id: "\(meetingID)-mic-0002", meetingID: meetingID, speakerID: "Speaker 1", startMs: 2_000, text: "Треба надіслати договір")
        try meetingStore.overwriteSegments([segYes, segNo, segTask], for: meetingID)
        _ = try knowledgeStore.importMeetings(from: meetingStore)

        guard let claimYes = Claim(
            text: "Реліз проєкту буде готовий вчасно", meetingID: meetingID, segmentIDs: [segYes.segmentID], speakerID: "Speaker 1"
        ) else { return XCTFail("claim should have been constructible") }
        guard let claimNo = Claim(
            text: "Реліз проєкту не буде готовий вчасно", meetingID: meetingID, segmentIDs: [segNo.segmentID], speakerID: "Speaker 2"
        ) else { return XCTFail("claim should have been constructible") }
        _ = try knowledgeStore.proposeClaim(claimYes)
        _ = try knowledgeStore.proposeClaim(claimNo)

        let task = try knowledgeStore.upsertTask(KnowledgeTask(text: "Надіслати договір", sourceSegmentIDs: [segTask.segmentID]))

        // A document that changes under a live claim's citation.
        let sourcePath = "/tmp/fake-\(UUID().uuidString).txt"
        let firstDocument = makeDocument(sourcePath: sourcePath, title: "Спека", checksum: "v1")
        let firstChunk = chunk(documentID: firstDocument.id, text: "Термін дії до вересня")
        _ = try knowledgeStore.ingest(document: firstDocument, chunks: [firstChunk])
        guard let claimDoc = Claim(text: "Термін дії до вересня", chunkIDs: [firstChunk.id]) else {
            return XCTFail("claim should have been constructible")
        }
        _ = try knowledgeStore.proposeClaim(claimDoc)
        let secondDocument = makeDocument(sourcePath: sourcePath, title: "Спека", checksum: "v2")
        let secondChunk = chunk(documentID: secondDocument.id, text: "Термін дії до жовтня")
        _ = try knowledgeStore.ingest(document: secondDocument, chunks: [secondChunk])

        let inbox = browser.inbox()

        XCTAssertFalse(inbox.isEmpty)

        // Proposed claims: all three, each carrying its citation.
        XCTAssertEqual(Set(inbox.proposedClaims.map(\.claim.id)), Set([claimYes.id, claimNo.id, claimDoc.id]))
        let yesRow = try XCTUnwrap(inbox.proposedClaims.first { $0.claim.id == claimYes.id })
        XCTAssertEqual(yesRow.citation.meetingID, meetingID)
        XCTAssertEqual(yesRow.citation.segmentIDs, [segYes.segmentID])
        XCTAssertEqual(yesRow.citation.speakerID, "Speaker 1")

        // Contradictions: exactly the release-status pair.
        XCTAssertEqual(inbox.contradictions.count, 1)
        let pair = try XCTUnwrap(inbox.contradictions.first)
        XCTAssertEqual(Set([pair.first.id, pair.second.id]), Set([claimYes.id, claimNo.id]))

        // Carried-over (open) tasks, with citation resolved back to the meeting.
        XCTAssertEqual(inbox.carriedOverTasks.map(\.task.id), [task.id])
        let taskRow = try XCTUnwrap(inbox.carriedOverTasks.first)
        XCTAssertEqual(taskRow.citation.meetingID, meetingID)
        XCTAssertEqual(taskRow.citation.segmentIDs, [segTask.segmentID])
        XCTAssertEqual(taskRow.citation.speakerID, "Speaker 1")

        // Changed documents: the claim whose cited chunk is now orphaned.
        XCTAssertEqual(inbox.changedDocuments.map(\.claim.id), [claimDoc.id])
        let docRow = try XCTUnwrap(inbox.changedDocuments.first)
        XCTAssertEqual(docRow.document.title, "Спека")
        XCTAssertEqual(docRow.orphanedChunkIDs, [firstChunk.id])
    }

    // MARK: - People

    func testPersonRowCountsAreCorrect() throws {
        let (meetingStore, meetingRoot) = makeMeetingStore()
        defer { try? FileManager.default.removeItem(at: meetingRoot) }
        let (knowledgeStore, knowledgeRoot) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: knowledgeRoot) }
        let browser = KnowledgeBrowser(store: knowledgeStore)

        let meetingA = try addMeeting(to: meetingStore, startedAt: Date(timeIntervalSince1970: 1_700_000_000), segments: [])
        var segA = segment(id: "\(meetingA)-mic-0000", meetingID: meetingA, startMs: 0, text: "Перше")
        segA.profileID = "voice-1"
        try meetingStore.overwriteSegments([segA], for: meetingA)

        let meetingB = try addMeeting(to: meetingStore, startedAt: Date(timeIntervalSince1970: 1_700_010_000), segments: [])
        var segB = segment(id: "\(meetingB)-mic-0000", meetingID: meetingB, startMs: 0, text: "Друге")
        segB.profileID = "voice-1"
        try meetingStore.overwriteSegments([segB], for: meetingB)
        _ = try knowledgeStore.importMeetings(from: meetingStore)

        let nadia = try knowledgeStore.upsertPerson(Person(name: "Надія"))
        _ = try knowledgeStore.linkVoice(speakerID: "voice-1", toPerson: nadia.id)

        guard let claim = Claim(text: "Претензія", meetingID: meetingA, segmentIDs: [segA.segmentID], personID: nadia.id) else {
            return XCTFail("claim should have been constructible")
        }
        _ = try knowledgeStore.proposeClaim(claim)

        let openTask = try knowledgeStore.upsertTask(KnowledgeTask(text: "Відкрита задача", ownerPersonID: nadia.id))
        var doneTask = try knowledgeStore.upsertTask(KnowledgeTask(text: "Закрита задача", ownerPersonID: nadia.id))
        doneTask = try knowledgeStore.completeTask(doneTask.id)

        let rows = browser.people()
        let row = try XCTUnwrap(rows.first { $0.id == nadia.id })
        XCTAssertEqual(row.meetingCount, 2)
        XCTAssertEqual(row.claimCount, 1)
        XCTAssertEqual(row.openTaskCount, 1, "the done task must not count as open")
        _ = openTask
    }

    func testPersonDetailListsMeetingsNewestFirst() throws {
        let (meetingStore, meetingRoot) = makeMeetingStore()
        defer { try? FileManager.default.removeItem(at: meetingRoot) }
        let (knowledgeStore, knowledgeRoot) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: knowledgeRoot) }
        let browser = KnowledgeBrowser(store: knowledgeStore)

        let older = try addMeeting(to: meetingStore, startedAt: Date(timeIntervalSince1970: 1_700_000_000), segments: [])
        var segOld = segment(id: "\(older)-mic-0000", meetingID: older, startMs: 0, text: "Старе")
        segOld.profileID = "voice-1"
        try meetingStore.overwriteSegments([segOld], for: older)

        let newer = try addMeeting(to: meetingStore, startedAt: Date(timeIntervalSince1970: 1_700_050_000), segments: [])
        var segNew = segment(id: "\(newer)-mic-0000", meetingID: newer, startMs: 0, text: "Нове")
        segNew.profileID = "voice-1"
        try meetingStore.overwriteSegments([segNew], for: newer)
        _ = try knowledgeStore.importMeetings(from: meetingStore)

        let oleh = try knowledgeStore.upsertPerson(Person(name: "Олег"))
        _ = try knowledgeStore.linkVoice(speakerID: "voice-1", toPerson: oleh.id)

        let detail = try XCTUnwrap(browser.person(oleh.id))
        XCTAssertEqual(detail.meetings.map(\.id), [newer, older], "newest meeting must come first")
    }

    func testPersonWithNoMeetingsHasEmptyDetail() throws {
        let (knowledgeStore, root) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let browser = KnowledgeBrowser(store: knowledgeStore)

        let person = try knowledgeStore.upsertPerson(Person(name: "Ніхто"))
        let detail = try XCTUnwrap(browser.person(person.id))
        XCTAssertEqual(detail.meetings, [])
        XCTAssertEqual(detail.claims, [])
        XCTAssertEqual(detail.openTasks, [])
    }

    // MARK: - Projects

    func testProjectDetailListsItsMeetingsAndThePeopleInThem() throws {
        let (meetingStore, meetingRoot) = makeMeetingStore()
        defer { try? FileManager.default.removeItem(at: meetingRoot) }
        let (knowledgeStore, knowledgeRoot) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: knowledgeRoot) }
        let browser = KnowledgeBrowser(store: knowledgeStore)

        let meetingA = try addMeeting(to: meetingStore, startedAt: Date(timeIntervalSince1970: 1_700_000_000), segments: [])
        var segA = segment(id: "\(meetingA)-mic-0000", meetingID: meetingA, startMs: 0, text: "Перше")
        segA.profileID = "voice-nadia"
        try meetingStore.overwriteSegments([segA], for: meetingA)

        let meetingB = try addMeeting(to: meetingStore, startedAt: Date(timeIntervalSince1970: 1_700_010_000), segments: [])
        var segB = segment(id: "\(meetingB)-mic-0000", meetingID: meetingB, startMs: 0, text: "Друге")
        segB.profileID = "voice-oleh"
        try meetingStore.overwriteSegments([segB], for: meetingB)
        _ = try knowledgeStore.importMeetings(from: meetingStore)

        let project = try knowledgeStore.upsertProject(Project(name: "Проєкт X"))
        try knowledgeStore.attachMeeting(meetingA, toProject: project.id)
        try knowledgeStore.attachMeeting(meetingB, toProject: project.id)

        let nadia = try knowledgeStore.upsertPerson(Person(name: "Надія"))
        _ = try knowledgeStore.linkVoice(speakerID: "voice-nadia", toPerson: nadia.id)
        let oleh = try knowledgeStore.upsertPerson(Person(name: "Олег"))
        _ = try knowledgeStore.linkVoice(speakerID: "voice-oleh", toPerson: oleh.id)

        let document = makeDocument(title: "Специфікація", checksum: "abc")
        var docWithProject = document
        docWithProject.projectID = project.id
        _ = try knowledgeStore.upsertDocument(docWithProject)

        let detail = try XCTUnwrap(browser.project(project.id))
        XCTAssertEqual(Set(detail.meetings.map(\.id)), Set([meetingA, meetingB]))
        XCTAssertEqual(Set(detail.people.map(\.id)), Set([nadia.id, oleh.id]))
        XCTAssertEqual(detail.documents.map(\.id), [docWithProject.id])
    }

    func testProjectRowOpenTaskCountReflectsItsMeetingsTasks() throws {
        let (meetingStore, meetingRoot) = makeMeetingStore()
        defer { try? FileManager.default.removeItem(at: meetingRoot) }
        let (knowledgeStore, knowledgeRoot) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: knowledgeRoot) }
        let browser = KnowledgeBrowser(store: knowledgeStore)

        let meetingID = try addMeeting(to: meetingStore, startedAt: Date(timeIntervalSince1970: 1_700_000_000), segments: [])
        let seg = segment(id: "\(meetingID)-mic-0000", meetingID: meetingID, startMs: 0, text: "Задача")
        try meetingStore.overwriteSegments([seg], for: meetingID)
        _ = try knowledgeStore.importMeetings(from: meetingStore)

        let project = try knowledgeStore.upsertProject(Project(name: "Проєкт Y"))
        try knowledgeStore.attachMeeting(meetingID, toProject: project.id)
        _ = try knowledgeStore.upsertTask(KnowledgeTask(text: "Зробити щось", sourceSegmentIDs: [seg.segmentID]))

        let row = try XCTUnwrap(browser.projects().first { $0.id == project.id })
        XCTAssertEqual(row.meetingCount, 1)
        XCTAssertEqual(row.openTaskCount, 1)
    }

    // MARK: - Search

    func testSearchGroupsHitsByKindAndEachHitCarriesACitation() throws {
        let (meetingStore, meetingRoot) = makeMeetingStore()
        defer { try? FileManager.default.removeItem(at: meetingRoot) }
        let (knowledgeStore, knowledgeRoot) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: knowledgeRoot) }
        let browser = KnowledgeBrowser(store: knowledgeStore)

        let meetingID = try addMeeting(to: meetingStore, startedAt: Date(timeIntervalSince1970: 1_700_000_000), segments: [])
        let seg = segment(id: "\(meetingID)-mic-0000", meetingID: meetingID, startMs: 0, text: "Бюджет обговорили детально")
        try meetingStore.overwriteSegments([seg], for: meetingID)
        _ = try knowledgeStore.importMeetings(from: meetingStore)

        guard let claim = Claim(text: "Бюджет затверджено", meetingID: meetingID, segmentIDs: [seg.segmentID]) else {
            return XCTFail("claim should have been constructible")
        }
        _ = try knowledgeStore.proposeClaim(claim)

        let document = makeDocument(title: "Бюджетний документ", checksum: "abc")
        let docChunk = chunk(documentID: document.id, text: "Бюджет проєкту складає сто тисяч")
        _ = try knowledgeStore.ingest(document: document, chunks: [docChunk])

        let groups = browser.searchGrouped("Бюджет")
        XCTAssertFalse(groups.isEmpty)

        // Each returned group only ever holds hits of its own kind.
        for group in groups {
            XCTAssertTrue(group.hits.allSatisfy { $0.source == group.source })
            XCTAssertFalse(group.hits.isEmpty)
        }

        let sources = Set(groups.map(\.source))
        XCTAssertTrue(sources.contains(.segment))
        XCTAssertTrue(sources.contains(.claim))
        XCTAssertTrue(sources.contains(.chunk))

        let segmentGroup = try XCTUnwrap(groups.first { $0.source == .segment })
        XCTAssertTrue(segmentGroup.hits.allSatisfy { $0.meetingID == meetingID })

        let chunkGroup = try XCTUnwrap(groups.first { $0.source == .chunk })
        XCTAssertTrue(chunkGroup.hits.allSatisfy { $0.documentTitle == "Бюджетний документ" })
    }

    func testSearchWithNoMatchesReturnsNoGroups() throws {
        let (knowledgeStore, root) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let browser = KnowledgeBrowser(store: knowledgeStore)

        XCTAssertEqual(browser.search("нічогонема"), [])
        XCTAssertEqual(browser.searchGrouped("нічогонема"), [])
    }

    // MARK: - Actions: confirm/reject/complete/drop are the only mutators

    func testConfirmingThroughTheBrowserMovesAClaimToConfirmedAndNothingElseCan() throws {
        let (knowledgeStore, root) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let browser = KnowledgeBrowser(store: knowledgeStore)

        guard let claim = Claim(text: "Твердження", segmentIDs: ["seg-1"]) else {
            return XCTFail("claim should have been constructible")
        }
        _ = try knowledgeStore.proposeClaim(claim)

        // Every read below is pure - none of them may move the claim's
        // status. Only the explicit `confirmClaim` call is allowed to.
        _ = browser.inbox()
        _ = browser.people()
        _ = browser.projects()
        _ = browser.search("Твердження")
        XCTAssertEqual(try knowledgeStore.claim(id: claim.id)?.status, .proposed, "a read must never move a claim's status")

        let confirmed = try browser.confirmClaim(claim.id)
        XCTAssertEqual(confirmed.status, .confirmed)
        XCTAssertEqual(try knowledgeStore.claim(id: claim.id)?.status, .confirmed)

        // Once confirmed, the claim no longer shows up as something to
        // confirm.
        XCTAssertFalse(browser.inbox().proposedClaims.contains { $0.claim.id == claim.id })
    }

    func testRejectingThroughTheBrowserMovesAClaimToRejected() throws {
        let (knowledgeStore, root) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let browser = KnowledgeBrowser(store: knowledgeStore)

        guard let claim = Claim(text: "Твердження", segmentIDs: ["seg-1"]) else {
            return XCTFail("claim should have been constructible")
        }
        _ = try knowledgeStore.proposeClaim(claim)

        let rejected = try browser.rejectClaim(claim.id)
        XCTAssertEqual(rejected.status, .rejected)
        XCTAssertFalse(browser.inbox().proposedClaims.contains { $0.claim.id == claim.id })
    }

    func testCompletingAndDroppingATaskThroughTheBrowser() throws {
        let (knowledgeStore, root) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let browser = KnowledgeBrowser(store: knowledgeStore)

        let doneTask = try knowledgeStore.upsertTask(KnowledgeTask(text: "Зробити А"))
        let droppedTask = try knowledgeStore.upsertTask(KnowledgeTask(text: "Зробити Б"))

        let completed = try browser.completeTask(doneTask.id)
        XCTAssertEqual(completed.status, .done)

        let dropped = try browser.dropTask(droppedTask.id)
        XCTAssertEqual(dropped.status, .dropped)

        // Neither shows up as carried-over (open) work any more.
        let openIDs = Set(browser.inbox().carriedOverTasks.map(\.task.id))
        XCTAssertFalse(openIDs.contains(doneTask.id))
        XCTAssertFalse(openIDs.contains(droppedTask.id))
    }

    func testConfirmingAnUnknownClaimThrows() throws {
        let (knowledgeStore, root) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let browser = KnowledgeBrowser(store: knowledgeStore)

        XCTAssertThrowsError(try browser.confirmClaim("no-such-claim"))
    }

    // MARK: - Empty store: never throws, never returns anything but empty

    func testEmptyStoreYieldsEmptyRowsEverywhereAndNeverThrows() throws {
        let (knowledgeStore, root) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let browser = KnowledgeBrowser(store: knowledgeStore)

        XCTAssertEqual(browser.people(), [])
        XCTAssertEqual(browser.projects(), [])
        XCTAssertNil(browser.person("nobody"))
        XCTAssertNil(browser.project("nothing"))
        XCTAssertTrue(browser.inbox().isEmpty)
        XCTAssertEqual(browser.search("anything"), [])
        XCTAssertEqual(browser.searchGrouped("anything"), [])
    }
}
