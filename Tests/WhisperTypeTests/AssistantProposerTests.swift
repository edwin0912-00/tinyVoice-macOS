import XCTest
@testable import AEDWhisper

/// Tests for `AssistantProposer` (tier 4 brain proposer, design section 4, D-20).
/// Verifies single in-flight proposal execution, supersede semantics, cancellation,
/// timeout handling, JSON parsing and citation sanitization without contacting Ollama or network.
final class AssistantProposerTests: XCTestCase {

    // MARK: - Fake Transport

    private actor FakeAssistantTransport: AssistantModelTransport {
        final class CancellationBox: @unchecked Sendable {
            var isCancelled: Bool = false
        }

        private var cannedAnswers: [String]
        private(set) var recordedRequests: [AssistantChatRequest] = []
        private var hangCondition: (@Sendable (AssistantChatRequest) -> Bool)?
        private var hungContinuations: [CheckedContinuation<String, Error>] = []
        private var cancellationBoxes: [CancellationBox] = []
        private var errorToThrow: (any Error)?

        init(cannedAnswers: [String] = []) {
            self.cannedAnswers = cannedAnswers
        }

        func setError(_ error: (any Error)?) {
            self.errorToThrow = error
        }

        func setHangCondition(_ condition: (@Sendable (AssistantChatRequest) -> Bool)?) {
            self.hangCondition = condition
        }

        func chat(_ request: AssistantChatRequest) async throws -> String {
            recordedRequests.append(request)

            if let errorToThrow {
                throw errorToThrow
            }

            if let hangCondition, hangCondition(request) {
                let box = CancellationBox()
                cancellationBoxes.append(box)

                return try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { continuation in
                        if Task.isCancelled {
                            box.isCancelled = true
                            continuation.resume(throwing: CancellationError())
                        } else {
                            self.hungContinuations.append(continuation)
                        }
                    }
                } onCancel: {
                    box.isCancelled = true
                }
            }

            if !cannedAnswers.isEmpty {
                return cannedAnswers.removeFirst()
            }
            return "{\"text\": \"Default answer\", \"citations\": []}"
        }

        func releaseAll(with answer: String = "{\"text\": \"Released\", \"citations\": []}") {
            let pending = hungContinuations
            hungContinuations.removeAll()
            for continuation in pending {
                continuation.resume(returning: answer)
            }
        }

        func wasCancelled(at index: Int = 0) -> Bool {
            guard index < cancellationBoxes.count else { return false }
            return cancellationBoxes[index].isCancelled
        }

        func requestsCount() -> Int {
            recordedRequests.count
        }

        func lastRequest() -> AssistantChatRequest? {
            recordedRequests.last
        }
    }

    func testDeniedRequestCannotCancelAnAuthorizedProposal() async throws {
        let transport = FakeAssistantTransport()
        await transport.setHangCondition { _ in true }
        let proposer = AssistantProposer(transport: transport)
        let current = Task { await proposer.propose(self.makeSampleRequest()) }
        for _ in 0..<100 {
            if await transport.requestsCount() > 0 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let denied = await proposer.propose(makeSampleRequest(), shouldRun: { false })
        XCTAssertNil(denied)
        await transport.releaseAll()
        let authorized = await current.value
        XCTAssertNotNil(authorized, "A rejected stale request must not tear down the current proposal")
    }

    func testOldScopeCancellationCannotAffectNewerProposal() async throws {
        let transport = FakeAssistantTransport()
        await transport.setHangCondition { _ in true }
        let proposer = AssistantProposer(transport: transport)
        let current = Task { await proposer.propose(self.makeSampleRequest(), scopeSequence: 2) }
        for _ in 0..<100 {
            if await transport.requestsCount() > 0 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        await proposer.cancelAll(through: 1)
        await transport.releaseAll()
        let result = await current.value
        XCTAssertNotNil(result)
        await transport.setHangCondition(nil)
        let stale = await proposer.propose(makeSampleRequest(), scopeSequence: 1)
        XCTAssertNil(stale, "A revoked scope may not start a later transport call")
        let count = await transport.requestsCount()
        XCTAssertEqual(count, 1)
    }

    // MARK: - Test 1: Good Answer & Citation Filtering

    func testGoodAnswerBecomesProposalWithSanitizedCitations() async {
        let canned = """
        {
          "text": "Did we finalize the Friday rollout schedule?",
          "citations": ["seg-2", "seg-unknown", "seg-1", "seg-2", "seg-999"]
        }
        """
        let fake = FakeAssistantTransport(cannedAnswers: [canned])
        let proposer = AssistantProposer(transport: fake)

        let request = AssistantProposalRequest(
            momentID: "moment-101",
            transcriptWindow: "Alex: What about the deploy? You: Friday looks best.",
            callout: "Rollout date",
            kind: "clarification",
            snippets: [
                AssistantProposalSnippet(source: "meeting-1", text: "Targeting Friday", segmentID: "seg-1"),
                AssistantProposalSnippet(source: "meeting-2", text: "Confirmation pending", segmentID: "seg-2")
            ],
            citableSegmentIDs: ["seg-1", "seg-2", "seg-3"]
        )

        let proposal = await proposer.propose(request)
        XCTAssertNotNil(proposal)
        XCTAssertEqual(proposal?.momentID, "moment-101")
        XCTAssertEqual(proposal?.text, "Did we finalize the Friday rollout schedule?")
        // Unknown IDs dropped, order kept, duplicates removed
        XCTAssertEqual(proposal?.citations, ["seg-2", "seg-1"])
    }

    // MARK: - Test 2: JSON Parsing Variations

    func testMalformedJSONReturnsNil() async {
        let fake = FakeAssistantTransport(cannedAnswers: ["this is not json at all"])
        let proposer = AssistantProposer(transport: fake)

        let request = makeSampleRequest()
        let result = await proposer.propose(request)
        XCTAssertNil(result)
    }

    func testFencedJSONParsesCorrectly() async {
        let canned = """
        ```json
        {
          "text": "Should we verify the audio level before recording?",
          "citations": ["seg-1"]
        }
        ```
        """
        let fake = FakeAssistantTransport(cannedAnswers: [canned])
        let proposer = AssistantProposer(transport: fake)

        let request = makeSampleRequest(citableIDs: ["seg-1"])
        let proposal = await proposer.propose(request)
        XCTAssertNotNil(proposal)
        XCTAssertEqual(proposal?.text, "Should we verify the audio level before recording?")
        XCTAssertEqual(proposal?.citations, ["seg-1"])
    }

    func testTextOver40WordsIsCutTo40Words() async {
        let fiftyWords = (1...50).map { "word\($0)" }.joined(separator: " ")
        let canned = """
        {
          "text": "\(fiftyWords)",
          "citations": []
        }
        """
        let fake = FakeAssistantTransport(cannedAnswers: [canned])
        let proposer = AssistantProposer(transport: fake)

        let request = makeSampleRequest()
        let proposal = await proposer.propose(request)
        XCTAssertNotNil(proposal)

        let resultWords = (proposal?.text ?? "").split { $0.isWhitespace }
        XCTAssertEqual(resultWords.count, 40)
        XCTAssertEqual(resultWords.first, "word1")
        XCTAssertEqual(resultWords.last, "word40")
    }

    func testEmptyTextReturnsNil() async {
        let fake = FakeAssistantTransport(cannedAnswers: [
            "{\"text\": \"\", \"citations\": []}",
            "{\"text\": \"    \", \"citations\": []}",
            "{\"text\": \"\\\"\\\"\", \"citations\": []}",
            "{\"citations\": [\"seg-1\"]}"
        ])
        let proposer = AssistantProposer(transport: fake)

        for _ in 0..<4 {
            let result = await proposer.propose(makeSampleRequest())
            XCTAssertNil(result)
        }
    }

    // MARK: - Test 3: Supersede Semantics

    func testSupersedeCancelsOlderProposalAndDeliversNewer() async {
        let fake = FakeAssistantTransport(cannedAnswers: [
            "{\"text\": \"Answer B for moment B\", \"citations\": [\"seg-b\"]}"
        ])
        await fake.setHangCondition { req in
            req.user.contains("Moment A")
        }

        let proposer = AssistantProposer(transport: fake)

        let requestA = makeSampleRequest(momentID: "moment-a", callout: "Moment A")
        let requestB = makeSampleRequest(momentID: "moment-b", callout: "Moment B", citableIDs: ["seg-b"])

        // Start proposal A which hangs on transport
        let taskA = Task {
            await proposer.propose(requestA)
        }

        // Wait until fake transport has received call A
        while await fake.requestsCount() < 1 {
            try? await Task.sleep(for: .milliseconds(5))
        }

        // Now start proposal B - should supersede A immediately
        let proposalB = await proposer.propose(requestB)
        XCTAssertEqual(proposalB?.text, "Answer B for moment B")
        XCTAssertEqual(proposalB?.momentID, "moment-b")

        // A must have returned nil
        let resultA = await taskA.value
        XCTAssertNil(resultA)

        // The fake must have seen A's task cancelled
        let aWasCancelled = await fake.wasCancelled(at: 0)
        XCTAssertTrue(aWasCancelled)

        // Late release of A should never surface
        await fake.releaseAll(with: "{\"text\": \"Late Answer A\", \"citations\": []}")

        // Subsequent proposal works normally
        await fake.setHangCondition(nil)
        let proposalC = await proposer.propose(makeSampleRequest(momentID: "moment-c"))
        XCTAssertNotNil(proposalC)
    }

    // MARK: - Test 4: cancelAll

    func testCancelAllMakesPendingProposalReturnNilAndNextProposeWorks() async {
        let fake = FakeAssistantTransport()
        await fake.setHangCondition { _ in true }

        let proposer = AssistantProposer(transport: fake)
        let request = makeSampleRequest(momentID: "moment-hang")

        let pendingTask = Task {
            await proposer.propose(request)
        }

        while await fake.requestsCount() < 1 {
            try? await Task.sleep(for: .milliseconds(5))
        }

        await proposer.cancelAll()

        let result = await pendingTask.value
        XCTAssertNil(result)

        // Now allow transport to complete normally for the next call
        await fake.setHangCondition(nil)
        let nextProposal = await proposer.propose(makeSampleRequest(momentID: "moment-next"))
        XCTAssertNotNil(nextProposal)
        XCTAssertEqual(nextProposal?.momentID, "moment-next")
    }

    // MARK: - Test 5: Timeout Handling

    func testTimeoutReturnsNilAndLaterProposeWorks() async {
        let fake = FakeAssistantTransport()
        await fake.setHangCondition { _ in true }

        // Inject a sleeper that completes immediately to simulate timeout without wall-clock delay
        let immediateSleep: @Sendable (TimeInterval) async -> Void = { _ in }

        let proposer = AssistantProposer(
            transport: fake,
            timeout: 10,
            sleep: immediateSleep
        )

        let result = await proposer.propose(makeSampleRequest(momentID: "moment-timeout"))
        XCTAssertNil(result)

        // Later proposal with normal sleeper works
        await fake.setHangCondition(nil)
        let normalSleeper: @Sendable (TimeInterval) async -> Void = { duration in
            try? await Task.sleep(for: .seconds(duration))
        }
        let proposer2 = AssistantProposer(
            transport: fake,
            timeout: 10,
            sleep: normalSleeper
        )
        let normalResult = await proposer2.propose(makeSampleRequest(momentID: "moment-normal"))
        XCTAssertNotNil(normalResult)
        XCTAssertEqual(normalResult?.momentID, "moment-normal")
    }

    // MARK: - Test 6: Chat Request Structure & Content

    func testRequestCarriesRequiredHeadersAndUserPrompt() async {
        let fake = FakeAssistantTransport(cannedAnswers: [
            "{\"text\": \"Response with verified fields\", \"citations\": []}"
        ])
        let proposer = AssistantProposer(transport: fake)

        let request = AssistantProposalRequest(
            momentID: "moment-contract",
            transcriptWindow: "Transcript content window of recent turns.",
            callout: "Verify latency",
            kind: "contradiction",
            snippets: [
                AssistantProposalSnippet(source: "archive", text: "Latency was 120ms warm", segmentID: "seg-latency-1")
            ],
            citableSegmentIDs: ["seg-latency-1"]
        )

        let proposal = await proposer.propose(request)
        XCTAssertNotNil(proposal)

        guard let recorded = await fake.lastRequest() else {
            XCTFail("Expected recorded chat request")
            return
        }

        XCTAssertEqual(recorded.model, "gemma4:12b-it-qat")
        XCTAssertEqual(recorded.keepAlive, "10m")
        XCTAssertTrue(recorded.jsonOutput)
        XCTAssertEqual(recorded.maxTokens, 160)

        XCTAssertTrue(recorded.user.contains("Verify latency"))
        XCTAssertTrue(recorded.user.contains("contradiction"))
        XCTAssertTrue(recorded.user.contains("Transcript content window of recent turns."))
        XCTAssertTrue(recorded.user.contains("Latency was 120ms warm"))
        XCTAssertTrue(recorded.user.contains("seg-latency-1"))
    }

    // MARK: - Test 7: Transport Error Handling

    func testTransportErrorReturnsNilWithoutThrowing() async {
        let fake = FakeAssistantTransport()
        await fake.setError(AssistantTransportError.badStatus(500))

        let proposer = AssistantProposer(transport: fake)
        let result = await proposer.propose(makeSampleRequest())
        XCTAssertNil(result)
    }

    // MARK: - Helper

    private func makeSampleRequest(
        momentID: String = "sample-moment",
        callout: String = "Sample callout",
        citableIDs: [String] = []
    ) -> AssistantProposalRequest {
        AssistantProposalRequest(
            momentID: momentID,
            transcriptWindow: "Sample transcript window.",
            callout: callout,
            kind: "open_question",
            snippets: [],
            citableSegmentIDs: citableIDs
        )
    }
}
