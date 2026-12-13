import XCTest
@testable import AEDWhisper

/// Tests wiring of tiers 3 and 4 of the brain into `AssistantSession` (docs/ASSISTANT-DESIGN.md section 4, D-20).
/// Verifies moment classification, proposal upgrading, cancellation gating, deduplication,
/// and that hung or slow model calls never delay observation delivery or block the session.
final class AssistantSessionBrainTests: XCTestCase {

    // MARK: - Fake Transport

    private actor BrainFakeTransport: AssistantModelTransport {
        var cannedResponse: String = ""
        var callCount: Int = 0
        var calls: [AssistantChatRequest] = []
        var isHanging: Bool = false
        private var hungContinuation: CheckedContinuation<String, Error>?

        func setCannedResponse(_ response: String) {
            cannedResponse = response
        }

        func setHanging(_ hanging: Bool) {
            isHanging = hanging
        }

        func releaseHanging(with response: String? = nil) {
            let resp = response ?? cannedResponse
            hungContinuation?.resume(returning: resp)
            hungContinuation = nil
            isHanging = false
        }

        func chat(_ request: AssistantChatRequest) async throws -> String {
            calls.append(request)
            callCount += 1
            if isHanging {
                return try await withCheckedThrowingContinuation { cont in
                    hungContinuation = cont
                }
            }
            return cannedResponse
        }
    }

    private actor BrainFakeRetriever: AssistantRetrieving {
        let hits: [UnifiedSearch.UnifiedHit]
        private(set) var callCount = 0

        init(hits: [UnifiedSearch.UnifiedHit]) {
            self.hits = hits
        }

        func retrieve(_ query: String, limit: Int) async -> [UnifiedSearch.UnifiedHit] {
            callCount += 1
            return Array(hits.prefix(limit))
        }
    }

    private actor BrainBlockingRetriever: AssistantRetrieving {
        let firstHits: [UnifiedSearch.UnifiedHit]
        private(set) var callCount = 0
        private var continuation: CheckedContinuation<Void, Never>?

        init(firstHits: [UnifiedSearch.UnifiedHit]) {
            self.firstHits = firstHits
        }

        var isBlocked: Bool { continuation != nil }

        func retrieve(_ query: String, limit: Int) async -> [UnifiedSearch.UnifiedHit] {
            callCount += 1
            guard callCount == 1 else { return [] }
            await withCheckedContinuation { continuation = $0 }
            return Array(firstHits.prefix(limit))
        }

        func release() {
            continuation?.resume()
            continuation = nil
        }
    }

    func testPermissionDropBeforeClassifierSendPreventsTransportUse() async throws {
        let transport = BrainFakeTransport()
        await transport.setCannedResponse(#"{"show":false}"#)
        let sleeper = TestSleeper()
        let classifier = AssistantMomentClassifier(transport: transport, debounce: 3,
            sleep: { await sleeper.sleep($0) })
        let session = makeSession(classifier: classifier)
        await session.setLevel(.answering)
        await session.addPartial(segment(text: "Who owns the migration?", startMs: 0))
        await sleeper.waitUntilSleeping(count: 1)
        await session.setLevel(.off)
        sleeper.release()
        try await Task.sleep(nanoseconds: 100_000_000)
        let count = await transport.callCount
        XCTAssertEqual(count, 0, "Queued speech must not be sent after permission is revoked")
    }

    func testVerifiedClarificationRefreshesTheActiveQuestionContext() async throws {
        let transport = BrainFakeTransport()
        await transport.setCannedResponse(#"{"show":true,"kind":"open_question","callout":"Find a recipe","propose":false}"#)
        let session = makeSession(classifierTransport: transport, classifierDebounce: 3)
        await session.setLevel(.answering)
        await session.addPartial(segment(text: "Where can we find a cake recipe?", startMs: 0), completionVerified: true)
        await waitUntil { await transport.callCount == 1 }
        let firstCount = await transport.callCount
        XCTAssertEqual(firstCount, 1, "Verified thoughts must not wait for the old 3-second partial debounce")
        await session.addPartial(segment(text: "And without sugar.", startMs: 2000, ordinal: 1), completionVerified: true)
        await waitUntil { await transport.callCount >= 2 }
        let calls = await transport.calls
        XCTAssertGreaterThanOrEqual(calls.count, 2)
        XCTAssertTrue(calls.last?.user.contains("without sugar") == true,
                      "The previous question must be reconsidered with the accepted refinement")
    }

    // MARK: - Helpers

    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "AssistantSessionBrainTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func makeSession(
        classifierTransport: BrainFakeTransport = BrainFakeTransport(),
        proposerTransport: BrainFakeTransport = BrainFakeTransport(),
        retriever: AssistantRetrieving? = nil,
        classifierDebounce: TimeInterval = 0.01,
        classifierTimeout: TimeInterval = 0.5,
        proposerTimeout: TimeInterval = 0.5
    ) -> AssistantSession {
        let modes = AssistantModePolicy(defaults: defaults)
        let classifier = AssistantMomentClassifier(
            transport: classifierTransport,
            debounce: classifierDebounce,
            timeout: classifierTimeout
        )
        let proposer = AssistantProposer(
            transport: proposerTransport,
            timeout: proposerTimeout
        )
        return AssistantSession(
            modes: modes,
            retriever: retriever,
            classifier: classifier,
            proposer: proposer
        )
    }

    private func hit(
        source: UnifiedSearch.UnifiedHit.Source,
        text: String,
        meetingID: String?,
        segmentIDs: [String]
    ) -> UnifiedSearch.UnifiedHit {
        UnifiedSearch.UnifiedHit(
            source: source,
            text: text,
            when: Date(timeIntervalSince1970: 1_756_000_000),
            citation: UnifiedSearch.Citation(
                meetingID: meetingID,
                claimID: source == .claim ? "claim-1" : nil,
                segmentIDs: segmentIDs,
                speaker: "Nadia",
                startMs: 12_000,
                documentTitle: source == .documentChunk ? "Notes" : nil,
                chunkOrdinal: source == .documentChunk ? 0 : nil
            ),
            score: 1
        )
    }

    private func makeSession(
        classifier: AssistantMomentClassifier,
        proposer: AssistantProposer = AssistantProposer(transport: BrainFakeTransport())
    ) -> AssistantSession {
        let modes = AssistantModePolicy(defaults: defaults)
        return AssistantSession(
            modes: modes,
            classifier: classifier,
            proposer: proposer
        )
    }

    private func segment(
        text: String,
        startMs: Int,
        speakerID: String = "You",
        ordinal: Int = 0,
        meetingID: String = "m1"
    ) -> MeetingSegment {
        MeetingSegment(
            segmentID: "partial-" + MeetingSegment.id(meetingID: meetingID, lane: .mic, ordinal: ordinal),
            meetingID: meetingID,
            speakerID: speakerID,
            profileID: nil,
            startMs: startMs,
            endMs: startMs + 500,
            text: text,
            textEdited: nil,
            language: nil,
            sttConfidence: nil,
            diarizationConfidence: nil,
            isPartial: true,
            lane: .mic,
            chunkIndex: 0
        )
    }

    private func waitUntil(timeout: TimeInterval = 1.0, _ condition: @escaping () async -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    // MARK: - 1. Question partial in .answering vs .watching

    func testQuestionPartialInAnsweringProducesBrainCalloutRowWhileWatchingCallsNoTransport() async {
        let classifierTransport = BrainFakeTransport()
        let proposerTransport = BrainFakeTransport()
        await classifierTransport.setCannedResponse("""
        {
          "show": true,
          "kind": "clarification",
          "callout": "Budget deadline is next Friday",
          "propose": false
        }
        """)

        let session = makeSession(
            classifierTransport: classifierTransport,
            proposerTransport: proposerTransport
        )

        // Part A: watching level - no transport call happens
        await session.setLevel(.watching)
        await session.addPartial(segment(text: "When is the budget deadline?", startMs: 0, ordinal: 0))
        try? await Task.sleep(nanoseconds: 50_000_000)

        let callCountInWatching = await classifierTransport.callCount
        XCTAssertEqual(callCountInWatching, 0, "Classifier transport must never be called in watching level")

        let watchingPanel = AssistantPanelBuilder.build(
            modeState: await session.modeState,
            observations: await session.observations,
            answer: nil
        )
        if case .rows(let rows) = watchingPanel {
            let brainRows = rows.filter { $0.kind == .brainCallout }
            XCTAssertTrue(brainRows.isEmpty, "No brainCallout row should exist in watching level")
        }

        // Part B: raising to answering schedules classification and produces .brainCallout row
        await session.setLevel(.answering)
        await waitUntil {
            (await session.observations).brainCallouts.count == 1
        }

        let callCountInAnswering = await classifierTransport.callCount
        XCTAssertEqual(callCountInAnswering, 1, "Classifier transport should be called once in answering level")

        let answeringPanel = AssistantPanelBuilder.build(
            modeState: await session.modeState,
            observations: await session.observations,
            answer: nil
        )
        guard case .rows(let rows) = answeringPanel else {
            XCTFail("Expected rows in answering panel")
            return
        }

        let brainRows = rows.filter { $0.kind == .brainCallout }
        XCTAssertEqual(brainRows.count, 1)
        XCTAssertEqual(brainRows.first?.text, "Budget deadline is next Friday")
        XCTAssertEqual(brainRows.first?.source, "tinyBrain")
        XCTAssertEqual(brainRows.first?.anchorSegmentID, "partial-m1-mic-0000")
        XCTAssertEqual(brainRows.first?.isGuess, false)
    }

    // MARK: - 2. Propose: true leads to proposer call, row upgrades in place with citations filtered

    func testProposeTrueLeadsToProposerCallAndRowUpgradesInPlaceWithCitationsFiltered() async {
        let classifierTransport = BrainFakeTransport()
        let proposerTransport = BrainFakeTransport()

        await classifierTransport.setCannedResponse("""
        {
          "show": true,
          "kind": "clarification",
          "callout": "Initial callout text",
          "propose": true
        }
        """)

        await proposerTransport.setCannedResponse("""
        {
          "text": "Proposed upgrade with answer",
          "citations": ["partial-m1-mic-0000", "hallucinated-segment-id-999"]
        }
        """)

        let session = makeSession(
            classifierTransport: classifierTransport,
            proposerTransport: proposerTransport
        )
        await session.setLevel(.answering)
        await session.addPartial(segment(text: "Where is the budget document?", startMs: 0, ordinal: 0))

        await waitUntil {
            (await session.observations).brainCallouts.first?.isProposal == true
        }

        let proposerCalls = await proposerTransport.callCount
        XCTAssertEqual(proposerCalls, 1, "Proposer should be called when verdict.propose == true")

        let observations = await session.observations
        XCTAssertEqual(observations.brainCallouts.count, 1)

        let callout = observations.brainCallouts[0]
        XCTAssertEqual(callout.text, "Proposed upgrade with answer")
        XCTAssertEqual(callout.isProposal, true)
        XCTAssertEqual(callout.citations, ["partial-m1-mic-0000"], "Hallucinated citation IDs must be filtered out")

        let panel = AssistantPanelBuilder.build(
            modeState: await session.modeState,
            observations: observations,
            answer: nil
        )
        guard case .rows(let rows) = panel else {
            XCTFail("Expected rows in panel")
            return
        }
        let brainRows = rows.filter { $0.kind == .brainCallout }
        XCTAssertEqual(brainRows.count, 1)
        XCTAssertEqual(brainRows[0].text, "Proposed upgrade with answer")
        XCTAssertEqual(brainRows[0].source, "tinyBrain")
        XCTAssertEqual(brainRows[0].anchorSegmentID, "partial-m1-mic-0000")
    }

    // MARK: - 3. setLevel(.watching) mid-proposal cancels (no upgrade lands)

    func testSetLevelWatchingMidProposalCancelsAndNoUpgradeLands() async {
        let classifierTransport = BrainFakeTransport()
        let proposerTransport = BrainFakeTransport()

        await classifierTransport.setCannedResponse("""
        {
          "show": true,
          "kind": "clarification",
          "callout": "Initial callout text",
          "propose": true
        }
        """)
        await proposerTransport.setHanging(true)

        let session = makeSession(
            classifierTransport: classifierTransport,
            proposerTransport: proposerTransport
        )
        await session.setLevel(.answering)
        await session.addPartial(segment(text: "Where is the roadmap?", startMs: 0, ordinal: 0))

        // Wait until classifier lands initial callout and proposer starts
        await waitUntil {
            (await session.observations).brainCallouts.count == 1
        }
        let initialCallout = (await session.observations).brainCallouts.first
        XCTAssertEqual(initialCallout?.text, "Initial callout text")
        await waitUntil {
            await proposerTransport.callCount == 1
        }

        // Mid-proposal: lower level to .watching
        await session.setLevel(.watching)

        // Release the hanging proposer response
        await proposerTransport.releaseHanging(with: """
        {
          "text": "Late proposal text",
          "citations": []
        }
        """)

        try? await Task.sleep(nanoseconds: 50_000_000)

        let observations = await session.observations
        XCTAssertEqual(observations.brainCallouts.count, 1)
        XCTAssertEqual(observations.brainCallouts[0].text, "Initial callout text", "Proposal must not land after cancellation")
        XCTAssertFalse(observations.brainCallouts[0].isProposal)
    }

    // MARK: - 4. Same anchor classified twice keeps newer text in one row

    func testSameAnchorClassifiedTwiceKeepsNewerTextInOneRow() async {
        let classifierTransport = BrainFakeTransport()
        await classifierTransport.setCannedResponse("""
        {
          "show": true,
          "kind": "clarification",
          "callout": "First classification text",
          "propose": false
        }
        """)

        let session = makeSession(classifierTransport: classifierTransport)
        await session.setLevel(.answering)
        await session.addPartial(segment(text: "Where is the report?", startMs: 0, ordinal: 0))

        await waitUntil {
            (await session.observations).brainCallouts.first?.text == "First classification text"
        }
        let firstObservations = await session.observations
        XCTAssertEqual(firstObservations.brainCallouts.count, 1)

        // Revised partial for the same anchor segment ID with updated text
        await classifierTransport.setCannedResponse("""
        {
          "show": true,
          "kind": "clarification",
          "callout": "Second classification text",
          "propose": false
        }
        """)
        await session.addPartial(segment(text: "Where is the annual report?", startMs: 0, ordinal: 0))

        await waitUntil {
            (await session.observations).brainCallouts.first?.text == "Second classification text"
        }

        let observations = await session.observations
        XCTAssertEqual(observations.brainCallouts.count, 1, "Only one callout row must exist for the same anchor")
        XCTAssertEqual(observations.brainCallouts[0].text, "Second classification text")
    }

    func testSameAnchorRevisionThatClassifierHidesRemovesOldCallout() async {
        let classifierTransport = BrainFakeTransport()
        await classifierTransport.setCannedResponse("""
        {"show":true,"kind":"open_question","callout":"Old question","propose":false}
        """)
        let session = makeSession(classifierTransport: classifierTransport)
        await session.setLevel(.answering)
        await session.addPartial(segment(text: "Where is the report?", startMs: 0, ordinal: 0))
        await waitUntil { (await session.observations).brainCallouts.count == 1 }

        await classifierTransport.setCannedResponse("""
        {"show":false,"kind":"clarification","callout":"","propose":false}
        """)
        await session.addPartial(segment(text: "Where is the final report?", startMs: 0, ordinal: 0))
        await waitUntil { await classifierTransport.callCount == 2 }

        let observations = await session.observations
        XCTAssertTrue(observations.brainCallouts.isEmpty)
    }

    // MARK: - 5. Classifier timeout leaves observations without callout and does not delay observer delivery

    func testClassifierTimeoutLeavesObservationsWithoutCalloutAndDoesNotDelayDelivery() async {
        let classifierTransport = BrainFakeTransport()
        await classifierTransport.setHanging(true)

        let classifier = AssistantMomentClassifier(
            transport: classifierTransport,
            debounce: 0.01,
            timeout: 0.08
        )
        let session = makeSession(classifier: classifier)
        await session.setLevel(.answering)

        let expectation = expectation(description: "Observer delivered without waiting for classifier")
        let start = Date()
        await session.setOnObservationsChange { _ in
            expectation.fulfill()
        }

        await session.addPartial(segment(text: "What time is the demo?", startMs: 0, ordinal: 0))

        await fulfillment(of: [expectation], timeout: 0.5)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 0.5, "addPartial observer delivery must not be delayed beyond 0.5s")

        // Wait for classifier timeout (0.08s + small margin)
        try? await Task.sleep(nanoseconds: 150_000_000)

        let observations = await session.observations
        XCTAssertTrue(observations.brainCallouts.isEmpty, "Classifier timeout must leave observations with no callout")
    }

    // MARK: - Live context from earlier meetings

    func testOrdinaryStatementCanProduceCitedPastMeetingCallout() async {
        let classifierTransport = BrainFakeTransport()
        let proposerTransport = BrainFakeTransport()
        await classifierTransport.setCannedResponse("""
        {
          "show": true,
          "kind": "clarification",
          "callout": "Earlier meeting kept Friday as the deadline",
          "propose": true
        }
        """)
        await proposerTransport.setCannedResponse("""
        {"text":"Friday was the earlier deadline","citations":[]}
        """)
        let retriever = BrainFakeRetriever(hits: [
            hit(
                source: .claim,
                text: "Nadia confirmed the Atlas budget deadline for Friday.",
                meetingID: "m-earlier",
                segmentIDs: ["s-earlier-a", "s-earlier-b"]
            )
        ])
        let session = makeSession(
            classifierTransport: classifierTransport,
            proposerTransport: proposerTransport,
            retriever: retriever
        )
        await session.setLevel(.answering)

        let live = segment(
            text: "The Atlas budget deadline still looks like Friday.",
            startMs: 0,
            ordinal: 0,
            meetingID: "m-live"
        )
        await session.addPartial(live)
        await waitUntil { (await session.observations).brainCallouts.first?.isProposal == true }

        let callout = (await session.observations).brainCallouts.first
        let retrievalCalls = await retriever.callCount
        let classifierCalls = await classifierTransport.callCount
        XCTAssertEqual(retrievalCalls, 1)
        XCTAssertEqual(classifierCalls, 1)
        XCTAssertEqual(callout?.anchorSegmentID, live.segmentID)
        XCTAssertEqual(callout?.citations, ["s-earlier-a", "s-earlier-b"])
    }

    func testNonPastMeetingHitsDoNotSpendClassifierCall() async {
        let classifierTransport = BrainFakeTransport()
        await classifierTransport.setCannedResponse("""
        {"show":true,"kind":"clarification","callout":"Must not appear","propose":false}
        """)
        let retriever = BrainFakeRetriever(hits: [
            hit(source: .meetingSegment, text: "Current meeting match", meetingID: "m-live", segmentIDs: ["s-current"]),
            hit(source: .dictation, text: "Dictation match", meetingID: nil, segmentIDs: []),
            hit(source: .documentChunk, text: "Document match", meetingID: nil, segmentIDs: [])
        ])
        let session = makeSession(classifierTransport: classifierTransport, retriever: retriever)
        await session.setLevel(.answering)

        await session.addPartial(segment(
            text: "The Atlas budget deadline still looks like Friday.",
            startMs: 0,
            ordinal: 0,
            meetingID: "m-live"
        ))
        await waitUntil { await retriever.callCount == 1 }
        try? await Task.sleep(nanoseconds: 50_000_000)

        let classifierCalls = await classifierTransport.callCount
        let observations = await session.observations
        XCTAssertEqual(classifierCalls, 0)
        XCTAssertTrue(observations.brainCallouts.isEmpty)
    }

    func testEmptyMemorySearchDoesNotSpendClassifierCall() async {
        let classifierTransport = BrainFakeTransport()
        let retriever = BrainFakeRetriever(hits: [])
        let session = makeSession(classifierTransport: classifierTransport, retriever: retriever)
        await session.setLevel(.answering)

        await session.addPartial(segment(
            text: "The Atlas budget deadline still looks like Friday.",
            startMs: 0,
            ordinal: 0,
            meetingID: "m-live"
        ))
        await waitUntil { await retriever.callCount == 1 }
        try? await Task.sleep(nanoseconds: 50_000_000)

        let classifierCalls = await classifierTransport.callCount
        let observations = await session.observations
        XCTAssertEqual(classifierCalls, 0)
        XCTAssertTrue(observations.brainCallouts.isEmpty)
    }

    func testRevisedSegmentDropsStaleHitAndBoundsBlockedRetrievalGlobally() async {
        let classifierTransport = BrainFakeTransport()
        await classifierTransport.setCannedResponse("""
        {"show":true,"kind":"clarification","callout":"Stale context","propose":false}
        """)
        let retriever = BrainBlockingRetriever(firstHits: [
            hit(
                source: .meetingSegment,
                text: "Old Atlas budget context.",
                meetingID: "m-earlier",
                segmentIDs: ["s-stale"]
            )
        ])
        let session = makeSession(classifierTransport: classifierTransport, retriever: retriever)
        await session.setLevel(.answering)
        await session.addPartial(segment(
            text: "The Atlas budget deadline still looks like Friday.",
            startMs: 0,
            ordinal: 0,
            meetingID: "m-live"
        ))
        await waitUntil { await retriever.isBlocked }

        await session.addPartial(segment(
            text: "The revised Atlas budget plan is final.",
            startMs: 0,
            ordinal: 0,
            meetingID: "m-live"
        ))
        let started = Date()
        for ordinal in 1...20 {
            await session.addPartial(segment(
                text: "Another meaningful Atlas budget statement number \(ordinal).",
                startMs: ordinal * 100,
                ordinal: ordinal,
                meetingID: "m-live"
            ))
        }
        let elapsed = Date().timeIntervalSince(started)
        try? await Task.sleep(nanoseconds: 50_000_000)
        let callsWhileBlocked = await retriever.callCount

        XCTAssertLessThan(elapsed, 0.5)
        XCTAssertEqual(callsWhileBlocked, 1, "Distinct anchors must not accumulate behind one blocked retrieval")

        await retriever.release()
        await waitUntil { await retriever.callCount >= 2 }
        try? await Task.sleep(nanoseconds: 100_000_000)

        let classifierCalls = await classifierTransport.callCount
        let observations = await session.observations
        XCTAssertEqual(classifierCalls, 0, "The stale first hit must not classify after the segment changed")
        XCTAssertTrue(observations.brainCallouts.isEmpty)
    }
}
