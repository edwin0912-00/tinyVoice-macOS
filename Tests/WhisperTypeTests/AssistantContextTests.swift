import XCTest
@testable import AEDWhisper

/// `AssistantContext` / `AssistantContextBuilder`: C1, the bounded context
/// bundle a later answer would read. Every test here hands the builder
/// fakes for both injected dependencies - nothing here ever opens the real
/// `~/Library/Application Support/AED Whisper`, except
/// `testNothingIsWritten`, which deliberately uses a real `KnowledgeStore`
/// on a scratch database to prove operationally that build() never writes
/// to it, the same shape `RollingSummaryTests.testNothingReachesMeetingStore`
/// uses for `RollingSummary`.
final class AssistantContextTests: XCTestCase {

    // MARK: - Fakes

    /// Records every query/limit it was asked to retrieve with, and hands
    /// back whatever hits it was constructed with - the same "records
    /// what it saw" shape `RollingSummaryTests.FakeRollingSummaryModel`
    /// uses for `RollingSummaryProposing`.
    private actor SpyRetriever: AssistantRetrieving {
        private(set) var queriesSeen: [String] = []
        private(set) var limitsSeen: [Int] = []
        var hitsToReturn: [UnifiedSearch.UnifiedHit]

        init(hitsToReturn: [UnifiedSearch.UnifiedHit] = []) {
            self.hitsToReturn = hitsToReturn
        }

        func retrieve(_ query: String, limit: Int) async -> [UnifiedSearch.UnifiedHit] {
            queriesSeen.append(query)
            limitsSeen.append(limit)
            return hitsToReturn
        }
    }

    /// A retriever whose call parks on a continuation that is never
    /// resumed - the only way to prove, rather than argue, that a hung
    /// retriever cannot hang `build()`. Mirrors
    /// `RollingSummaryTests.BlockingModel` exactly.
    private actor BlockingRetriever: AssistantRetrieving {
        private(set) var queriesSeen: [String] = []
        private var waiter: CheckedContinuation<[UnifiedSearch.UnifiedHit], Never>?

        func retrieve(_ query: String, limit: Int) async -> [UnifiedSearch.UnifiedHit] {
            queriesSeen.append(query)
            return await withCheckedContinuation { continuation in
                waiter = continuation
            }
        }

        /// Not needed to prove the timeout property (the test asserts
        /// `build()` returned without this ever being called), but calling
        /// it once the assertions are done lets the parked continuation
        /// resolve instead of leaking - tidiness, not part of the proof.
        func release() {
            waiter?.resume(returning: [])
            waiter = nil
        }
    }

    /// Hands back pre-set task lists for both `AssistantKnowledgeReading`
    /// methods, or throws when told to - a plain (non-actor) fake since
    /// the protocol it conforms to is synchronous.
    private final class FakeKnowledgeReader: AssistantKnowledgeReading {
        var tasksBeforeResult: [KnowledgeTask] = []
        var openTasksResult: [KnowledgeTask] = []
        var shouldThrow = false

        func openTasksBefore(_ meetingID: String) throws -> [KnowledgeTask] {
            if shouldThrow { throw KnowledgeStoreError.notFound(meetingID) }
            return tasksBeforeResult
        }

        func openTasks() throws -> [KnowledgeTask] {
            if shouldThrow { throw KnowledgeStoreError.notFound("all") }
            return openTasksResult
        }
    }

    // MARK: - Fixtures

    private func scratchDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("assistant-context-\(UUID().uuidString)", isDirectory: true)
    }

    private func makeKnowledgeStore() throws -> (store: KnowledgeStore, root: URL) {
        let root = scratchDirectory()
        let store = try KnowledgeStore(databaseURL: root.appendingPathComponent("knowledge.sqlite"))
        return (store, root)
    }

    private func segment(
        text: String,
        startMs: Int,
        ordinal: Int,
        speakerID: String = "You",
        meetingID: String = "m1"
    ) -> MeetingSegment {
        MeetingSegment(
            segmentID: MeetingSegment.id(meetingID: meetingID, lane: .mic, ordinal: ordinal),
            meetingID: meetingID,
            speakerID: speakerID,
            profileID: nil,
            startMs: startMs,
            endMs: startMs + 900,
            text: text,
            textEdited: nil,
            language: nil,
            sttConfidence: nil,
            diarizationConfidence: nil,
            isPartial: false,
            lane: .mic,
            chunkIndex: 0
        )
    }

    private func claimHit(text: String, score: Double, claimID: String = "claim-fixed-id") -> UnifiedSearch.UnifiedHit {
        UnifiedSearch.UnifiedHit(
            source: .claim,
            text: text,
            when: Date(),
            citation: UnifiedSearch.Citation(meetingID: "m1", claimID: claimID, segmentIDs: ["m1-mic-0000"], speaker: "You", startMs: nil, documentTitle: nil, chunkOrdinal: nil),
            score: score
        )
    }

    private func chunkHit(text: String, score: Double, title: String, ordinal: Int) -> UnifiedSearch.UnifiedHit {
        UnifiedSearch.UnifiedHit(
            source: .documentChunk,
            text: text,
            when: Date(),
            citation: UnifiedSearch.Citation(meetingID: nil, claimID: nil, segmentIDs: [], speaker: nil, startMs: nil, documentTitle: title, chunkOrdinal: ordinal),
            score: score
        )
    }

    // MARK: - 1. The rendered bundle never exceeds its budget

    /// Every section is fed far more than it could possibly keep - a huge
    /// pinned note, hundreds of padded segments, a huge summary, hundreds
    /// of padded tasks, and hundreds of padded claim/chunk hits - and the
    /// rendered text, headers included, still never exceeds the budget.
    func testRenderedBundleFitsBudgetUnderMaximalOverflow() async throws {
        let budget = 6_000
        let pinned = String(repeating: "P", count: 20_000)
        let summarySnapshot = RollingSummary.Snapshot(
            text: String(repeating: "S", count: 20_000), language: .unknown, generatedAt: Date()
        )

        let segments = (0..<300).map { i in
            segment(text: "Segment number \(i) padded out with extra words so each line costs real budget.", startMs: i * 1_000, ordinal: i)
        }

        let knowledge = FakeKnowledgeReader()
        knowledge.openTasksResult = (0..<200).map { i in
            KnowledgeTask(
                text: "Task number \(i) padded out with extra words so each line costs real budget too.",
                createdAt: Date(timeIntervalSince1970: Double(i))
            )
        }

        let hits = (0..<200).map { i in claimHit(text: "Claim number \(i) padded out with extra words to be long enough to matter.", score: Double(i)) }
            + (0..<200).map { i in chunkHit(text: "Chunk number \(i) padded out with extra words to be long enough to matter.", score: Double(i), title: "Doc\(i)", ordinal: i) }
        let retriever = SpyRetriever(hitsToReturn: hits)

        let builder = AssistantContextBuilder(retriever: retriever, knowledge: knowledge, totalBudget: budget)
        let context = await builder.build(
            recentSegments: segments,
            rollingSummary: summarySnapshot,
            pinnedNote: pinned,
            personInView: nil,
            projectInView: nil
        )

        let rendered = AssistantContextRenderer.renderBudgetedBody(context)
        XCTAssertLessThanOrEqual(
            rendered.count, budget,
            "rendered bundle must never exceed its budget, got \(rendered.count) characters for a budget of \(budget)"
        )
    }

    // MARK: - 2. Unspent share flows down, never up

    /// With no pinned note and no summary, the two sections after them
    /// (by way of every section that follows) end up with measurably more
    /// room - proving the leftover flows down, not that it simply
    /// vanishes.
    func testUnspentShareFlowsDownToLaterSectionsNeverUp() async throws {
        let hits = (0..<100).map { i in
            claimHit(text: "Claim \(i) with a good amount of padding text here to make each line cost real space.", score: Double(100 - i))
        }
        let fixedSegments = [segment(text: "hi", startMs: 0, ordinal: 0)]

        func build(pinnedNote: String?, summary: RollingSummary.Snapshot?) async -> AssistantContext {
            let retriever = SpyRetriever(hitsToReturn: hits)
            let builder = AssistantContextBuilder(retriever: retriever, knowledge: nil, totalBudget: 1_000)
            return await builder.build(
                recentSegments: fixedSegments, rollingSummary: summary, pinnedNote: pinnedNote,
                personInView: nil, projectInView: nil
            )
        }

        let withBoth = await build(
            pinnedNote: String(repeating: "x", count: 25),
            summary: RollingSummary.Snapshot(text: String(repeating: "y", count: 80), language: .unknown, generatedAt: Date())
        )
        let withNeither = await build(pinnedNote: nil, summary: nil)

        XCTAssertGreaterThan(
            withNeither.retrievedClaims.items.count,
            withBoth.retrievedClaims.items.count,
            "an empty pinned note and empty summary must free up strictly more room for claims than when both are present and spending their share"
        )
    }

    /// A pinned note far larger than its own 5% share is cut down to fit
    /// it (visibly - `wasCut`), rather than being allowed to eat into the
    /// recent-segments share that comes after it: a section never borrows
    /// from a section before it, but it also never gets robbed by one.
    func testOversizedPinnedNoteIsCutToItsShareAndDoesNotStarveTranscript() async throws {
        let hugePinned = String(repeating: "z", count: 5_000)
        let segments = (0..<50).map { i in
            segment(text: "Turn \(i) of real conversation content that should show up in the transcript section.", startMs: i * 1_000, ordinal: i)
        }

        let builder = AssistantContextBuilder(retriever: SpyRetriever(), knowledge: nil, totalBudget: 2_000)
        let context = await builder.build(
            recentSegments: segments, rollingSummary: nil, pinnedNote: hugePinned,
            personInView: nil, projectInView: nil
        )

        let pinned = try XCTUnwrap(context.pinnedNote, "an oversized pinned note must still be present, cut down to its share")
        XCTAssertTrue(pinned.wasCut)
        XCTAssertEqual(pinned.originalLength, hugePinned.count)
        XCTAssertLessThan(pinned.text.count, hugePinned.count)

        XCTAssertGreaterThan(
            context.recentSegments.items.count, 1,
            "an oversized pinned note eating only its own ~5% share must still leave the ~30% transcript share meaningfully populated"
        )
    }

    // MARK: - 3. Truncation drops whole items from the correct end

    func testTruncationDropsOldestSegmentsFirstAndRecordsDroppedCount() async throws {
        let segments = (0..<40).map { i in
            segment(text: "Segment text number \(i) padded so each line takes real budget space here now.", startMs: i * 1_000, ordinal: i)
        }
        let onlySegments = AssistantContextBuilder.BudgetShares(
            pinnedNote: 0, recentSegments: 1.0, rollingSummary: 0, openTasks: 0, retrievedClaims: 0, retrievedDocumentChunks: 0
        )
        let builder = AssistantContextBuilder(retriever: SpyRetriever(), knowledge: nil, totalBudget: 1_000, shares: onlySegments)
        let context = await builder.build(
            recentSegments: segments, rollingSummary: nil, pinnedNote: nil, personInView: nil, projectInView: nil
        )

        XCTAssertGreaterThan(context.recentSegments.droppedCount, 0, "the budget must not have fit all 40 padded segments")
        XCTAssertEqual(context.recentSegments.droppedCount + context.recentSegments.items.count, segments.count)

        let keptIndexes = context.recentSegments.items.map { item -> Int in
            let token = item.text.split(separator: " ")[3]
            return Int(token)!
        }
        XCTAssertEqual(keptIndexes, keptIndexes.sorted(), "surviving segments must still be shown oldest-to-newest")
        XCTAssertEqual(keptIndexes.max(), 39, "the very newest segment must always survive a truncation")
        let minKept = try XCTUnwrap(keptIndexes.min())
        XCTAssertGreaterThan(minKept, 0, "the oldest segments must be the ones dropped, not the newest")
    }

    func testTruncationDropsLowestScoredClaimsFirstAndRecordsDroppedCount() async throws {
        let hits = (0..<30).map { i in
            claimHit(text: "Claim content number \(i) with enough padding text to consume real budget space.", score: Double(i))
        }
        let onlyClaims = AssistantContextBuilder.BudgetShares(
            pinnedNote: 0, recentSegments: 0, rollingSummary: 0, openTasks: 0, retrievedClaims: 1.0, retrievedDocumentChunks: 0
        )
        let retriever = SpyRetriever(hitsToReturn: hits)
        let builder = AssistantContextBuilder(retriever: retriever, knowledge: nil, totalBudget: 1_000, shares: onlyClaims)
        let context = await builder.build(
            recentSegments: [segment(text: "trigger retrieval", startMs: 0, ordinal: 0)],
            rollingSummary: nil, pinnedNote: nil, personInView: nil, projectInView: nil
        )

        XCTAssertGreaterThan(context.retrievedClaims.droppedCount, 0, "the budget must not have fit all 30 padded claims")
        XCTAssertEqual(context.retrievedClaims.droppedCount + context.retrievedClaims.items.count, hits.count)

        let keptScores = context.retrievedClaims.items.map(\.score)
        XCTAssertEqual(keptScores, keptScores.sorted(by: >), "kept claims must stay ordered highest-scored first")
        let lowestKeptScore = try XCTUnwrap(keptScores.min())
        let expectedLowestKeptScore = Double(30 - context.retrievedClaims.items.count)
        XCTAssertEqual(lowestKeptScore, expectedLowestKeptScore, "the lowest-scored claims must be the ones dropped, not the highest-scored")
    }

    // MARK: - 4. Empty inputs produce a valid, absent-not-placeholder bundle

    func testEmptyKnowledgeAndEmptyMeetingProducesValidAbsentBundle() async throws {
        let retriever = SpyRetriever()
        let builder = AssistantContextBuilder(retriever: retriever, knowledge: FakeKnowledgeReader())
        let context = await builder.build(
            recentSegments: [], rollingSummary: nil, pinnedNote: nil, personInView: nil, projectInView: nil
        )

        XCTAssertNil(context.pinnedNote)
        XCTAssertTrue(context.recentSegments.isEmpty)
        XCTAssertNil(context.rollingSummary)
        XCTAssertTrue(context.openTasks.isEmpty)
        XCTAssertTrue(context.retrievedClaims.isEmpty)
        XCTAssertTrue(context.retrievedDocumentChunks.isEmpty)
        XCTAssertNil(context.personInView)
        XCTAssertNil(context.projectInView)

        XCTAssertEqual(AssistantContextRenderer.render(context), "", "a fully empty bundle must render to nothing, never placeholder text")

        let queries = await retriever.queriesSeen
        XCTAssertTrue(queries.isEmpty, "no query should ever have been built, let alone sent, with no recent speech")
    }

    // MARK: - 5. The retrieval query is built from recent speech only

    func testRetrievalQueryIsBuiltFromRecentSpeechAndSkippedWithNoSegments() async throws {
        let retriever = SpyRetriever()
        let segments = [
            segment(text: "We talked about the budget yesterday", startMs: 0, ordinal: 0),
            segment(text: "Now let's discuss the launch timeline for Project Falcon", startMs: 5_000, ordinal: 1)
        ]
        let builder = AssistantContextBuilder(retriever: retriever, knowledge: nil)
        _ = await builder.build(
            recentSegments: segments, rollingSummary: nil, pinnedNote: nil, personInView: nil, projectInView: nil
        )

        let queries = await retriever.queriesSeen
        XCTAssertEqual(queries.count, 1, "exactly one retrieval call must be made when there is recent speech")
        XCTAssertTrue(queries.first?.contains("Falcon") ?? false, "the query must be built from the recent segments' own words, got: \(queries.first ?? "")")

        let emptyRetriever = SpyRetriever()
        let emptyBuilder = AssistantContextBuilder(retriever: emptyRetriever, knowledge: nil)
        _ = await emptyBuilder.build(
            recentSegments: [], rollingSummary: nil, pinnedNote: nil, personInView: nil, projectInView: nil
        )
        let queriesWithNoSegments = await emptyRetriever.queriesSeen
        XCTAssertTrue(queriesWithNoSegments.isEmpty, "with no recent segments, the retriever must never be called at all")
    }

    // MARK: - 6. Nothing is written

    /// A real `KnowledgeStore` on a scratch database, seeded with a real
    /// project and a real task, is handed to the builder as its knowledge
    /// reader. Every count and row it can report, and the database file's
    /// own byte size, are identical before and after `build()`.
    func testNothingIsWritten() async throws {
        let (knowledgeStore, root) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let project = try knowledgeStore.upsertProject(Project(name: "Real Project"))
        _ = try knowledgeStore.upsertTask(KnowledgeTask(text: "Real open task", sourceSegmentIDs: []))

        let dbPath = root.appendingPathComponent("knowledge.sqlite").path
        let beforeTasks = try knowledgeStore.openTasks()
        let beforeProject = try knowledgeStore.project(id: project.id)
        let beforeSize = try FileManager.default.attributesOfItem(atPath: dbPath)[.size] as? Int64

        let retriever = SpyRetriever()
        let builder = AssistantContextBuilder(retriever: retriever, knowledge: knowledgeStore, totalBudget: 500)
        let segments = [segment(text: "some words to trigger retrieval", startMs: 0, ordinal: 0)]
        _ = await builder.build(
            recentSegments: segments, rollingSummary: nil, pinnedNote: "note", personInView: nil, projectInView: nil
        )

        let afterTasks = try knowledgeStore.openTasks()
        let afterProject = try knowledgeStore.project(id: project.id)
        let afterSize = try FileManager.default.attributesOfItem(atPath: dbPath)[.size] as? Int64

        XCTAssertEqual(beforeTasks, afterTasks, "build() must never change what the knowledge store reports for open tasks")
        XCTAssertEqual(beforeProject, afterProject, "build() must never change a stored project")
        XCTAssertEqual(beforeSize, afterSize, "build() must never write to the knowledge database, not even a byte")
    }

    // MARK: - 7. A hung retriever does not hang build()

    func testHungRetrieverDoesNotHangBuildAndRecordsWhy() async throws {
        let retriever = BlockingRetriever()
        let timeout: TimeInterval = 0.3
        let builder = AssistantContextBuilder(retriever: retriever, knowledge: nil, retrievalTimeout: timeout)
        let segments = [segment(text: "please search for something now", startMs: 0, ordinal: 0)]
        let summarySnapshot = RollingSummary.Snapshot(text: "Summary text so far.", language: .unknown, generatedAt: Date())

        let start = Date()
        let context = await builder.build(
            recentSegments: segments, rollingSummary: summarySnapshot, pinnedNote: "pinned note",
            personInView: nil, projectInView: nil
        )
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertLessThan(elapsed, timeout + 2.0, "a hung retriever must not hang build() well past its own timeout, took \(elapsed)s")

        XCTAssertTrue(context.retrievedClaims.isEmpty)
        XCTAssertTrue(context.retrievedDocumentChunks.isEmpty)
        XCTAssertEqual(context.retrievalUnavailableReason, "retrieval did not finish within \(timeout)s")

        XCTAssertNotNil(context.pinnedNote, "the pinned note must still be present even though retrieval hung")
        XCTAssertNotNil(context.rollingSummary, "the rolling summary must still be present even though retrieval hung")
        XCTAssertFalse(context.recentSegments.isEmpty, "the transcript must still be present even though retrieval hung")

        let queries = await retriever.queriesSeen
        XCTAssertEqual(queries.count, 1, "the retriever must actually have been called before it hung")

        await retriever.release()
    }

    // MARK: - 8. A retrieved claim carries its own id through

    /// `AssistantContext.ClaimItem.claimID` must be exactly the id the
    /// underlying `UnifiedHit`'s citation carried, proved end to end
    /// through `AssistantContextBuilder.build` - not a value this test
    /// invents and checks against itself, since `claimHit(_:score:claimID:)`
    /// hands the builder a specific id and the assertion below reads it
    /// back off the built context.
    func testRetrievedClaimCarriesTheClaimIDThroughBuild() async throws {
        let expectedClaimID = "claim-from-a-real-search-hit"
        let retriever = SpyRetriever(hitsToReturn: [
            claimHit(text: "A claim worth keeping.", score: 1.0, claimID: expectedClaimID)
        ])
        let builder = AssistantContextBuilder(retriever: retriever, knowledge: nil)
        let segments = [segment(text: "what did we decide about this", startMs: 0, ordinal: 0)]

        let context = await builder.build(
            recentSegments: segments, rollingSummary: nil, pinnedNote: nil,
            personInView: nil, projectInView: nil
        )

        let claimItem = try XCTUnwrap(context.retrievedClaims.items.first)
        XCTAssertEqual(claimItem.claimID, expectedClaimID)
        XCTAssertEqual(claimItem.segmentIDs, ["m1-mic-0000"], "the segment ids must also survive the build, not just the claim id")
    }
}
