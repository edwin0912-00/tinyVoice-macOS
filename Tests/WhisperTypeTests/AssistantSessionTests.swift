import XCTest
@testable import AEDWhisper

/// `AssistantSession`: C3.5, the seam that wires C1/C2/C3 to a live stream
/// of partials. Every test here builds its own scratch `UserDefaults`
/// suite and hands the session a fake model - nothing in this file ever
/// reaches Ollama, `UserDefaults.standard`, or
/// `~/Library/Application Support/AED Whisper`.
final class AssistantSessionTests: XCTestCase {

    // MARK: - Fakes

    /// Hands back pre-scripted replies in order, one per call, and
    /// remembers every prompt it was asked - the same shape
    /// `AssistantAnswerTests.FakeAnsweringModel` and `RollingSummaryTests
    /// .FakeRollingSummaryModel` already use for their own model
    /// protocols.
    private actor FakeAnsweringModel: AssistantAnswering {
        private var responses: [String]
        private(set) var promptsSeen: [String] = []
        private(set) var callCount = 0

        init(responses: [String] = []) {
            self.responses = responses
        }

        func ask(_ prompt: String, timeout: TimeInterval) async throws -> String {
            callCount += 1
            promptsSeen.append(prompt)
            guard !responses.isEmpty else { return "SHORT ANSWER:\nA short answer." }
            return responses.removeFirst()
        }
    }

    /// A model whose `ask` call parks on a continuation until the test
    /// explicitly releases it - the only way to prove, rather than argue,
    /// that a hung `ask(_:)` cannot block `addPartial(_:)`. Mirrors
    /// `RollingSummaryTests.BlockingModel` exactly, including the
    /// `isBlocked` flag a test polls for "the call has actually begun"
    /// rather than guessing at a sleep duration.
    private actor BlockingAnsweringModel: AssistantAnswering {
        private(set) var promptsSeen: [String] = []
        private(set) var isBlocked = false
        private var waiter: CheckedContinuation<Void, Never>?
        var textToReturn = "SHORT ANSWER:\nA short answer."

        func ask(_ prompt: String, timeout: TimeInterval) async throws -> String {
            promptsSeen.append(prompt)
            isBlocked = true
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                waiter = continuation
            }
            isBlocked = false
            return textToReturn
        }

        func release() {
            waiter?.resume()
            waiter = nil
        }
    }

    /// Hands back a fixed list of claims and counts how many times it was
    /// actually asked - the fake this file's new tests use to prove a
    /// claims reader is called when it should be and, just as importantly,
    /// never called when it should not be (`testNothingIsGatheredAtOff`).
    private actor FakeClaimsReader: AssistantClaimsReading {
        private let claims: [Claim]
        private(set) var callCount = 0

        init(claims: [Claim] = []) {
            self.claims = claims
        }

        func earlierClaims() async throws -> [Claim] {
            callCount += 1
            return claims
        }
    }

    /// A claims reader whose `earlierClaims()` parks on a continuation
    /// until the test explicitly releases it - the claims-side twin of
    /// `BlockingAnsweringModel` above, proving (rather than arguing) that a
    /// hung claims read cannot block `addPartial(_:)`.
    private actor BlockingClaimsReader: AssistantClaimsReading {
        private(set) var callCount = 0
        private(set) var isBlocked = false
        private var waiter: CheckedContinuation<Void, Never>?

        func earlierClaims() async throws -> [Claim] {
            callCount += 1
            isBlocked = true
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                waiter = continuation
            }
            isBlocked = false
            return []
        }

        func release() {
            waiter?.resume()
            waiter = nil
        }
    }

    /// Hands back a fixed list of hits and counts how many times it was
    /// actually asked - `ask(_:)`'s retrieval-side counterpart to
    /// `FakeClaimsReader` above.
    private actor FakeRetriever: AssistantRetrieving {
        private let hits: [UnifiedSearch.UnifiedHit]
        private(set) var callCount = 0

        init(hits: [UnifiedSearch.UnifiedHit] = []) {
            self.hits = hits
        }

        func retrieve(_ query: String, limit: Int) async -> [UnifiedSearch.UnifiedHit] {
            callCount += 1
            return hits
        }
    }

    private actor BlockingRetriever: AssistantRetrieving {
        private let hits: [UnifiedSearch.UnifiedHit]
        private(set) var isBlocked = false
        private var waiter: CheckedContinuation<Void, Never>?

        init(hits: [UnifiedSearch.UnifiedHit]) {
            self.hits = hits
        }

        func retrieve(_ query: String, limit: Int) async -> [UnifiedSearch.UnifiedHit] {
            isBlocked = true
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                waiter = continuation
            }
            isBlocked = false
            return hits
        }

        func release() {
            waiter?.resume()
            waiter = nil
        }
    }

    // MARK: - Fixtures

    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        suiteName = "AEDWhisper.AssistantSessionTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
    }

    private func session(
        model: AssistantAnswering = FakeAnsweringModel(),
        maxRetainedSegments: Int = 300,
        claimsReader: AssistantClaimsReading? = nil,
        claimsRefreshInterval: TimeInterval = 15,
        retriever: AssistantRetrieving? = nil,
        knowledgeReader: AssistantKnowledgeReading? = nil
    ) -> AssistantSession {
        AssistantSession(
            modes: AssistantModePolicy(defaults: defaults),
            answerBuilder: AssistantAnswerBuilder(model: model, timeout: 30),
            maxRetainedSegments: maxRetainedSegments,
            claimsReader: claimsReader,
            claimsRefreshInterval: claimsRefreshInterval,
            retriever: retriever,
            knowledgeReader: knowledgeReader
        )
    }

    /// A claim built directly with `rehydrating:`, the same way
    /// `AssistantObservationsTests` builds one - lets a test set `status`
    /// and `meetingID` directly without a real store's propose/confirm
    /// round trip.
    private func claim(
        id: String,
        text: String,
        meetingID: String?,
        status: ClaimStatus
    ) -> Claim {
        Claim(
            rehydrating: id,
            text: text,
            meetingID: meetingID,
            segmentIDs: ["some-segment"],
            chunkIDs: [],
            speakerID: nil,
            personID: nil,
            extractedAt: Date(),
            confidence: nil,
            status: status,
            supersedesID: nil,
            lastEditedAt: nil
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

    /// Waits (briefly, in small increments, up to `timeout`) for
    /// `condition` to become true, rather than sleeping a fixed guess -
    /// the same helper `RollingSummaryTests.waitUntil` already uses, for
    /// the same reason: to know a background `Task` this test cannot
    /// otherwise observe has actually run.
    private func waitUntil(timeout: TimeInterval = 2, _ condition: @escaping () async -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private actor OrderedClaimsReader: AssistantClaimsReading {
        private var waiters: [Int: CheckedContinuation<[Claim], Never>] = [:]
        private(set) var callCount = 0
        func earlierClaims() async throws -> [Claim] {
            callCount += 1
            let id = callCount
            return await withCheckedContinuation { waiters[id] = $0 }
        }
        func release(_ id: Int) { waiters.removeValue(forKey: id)?.resume(returning: []) }
    }

    func testOldClaimsReadCannotUnlockNewReadAfterPermissionReset() async throws {
        let reader = OrderedClaimsReader()
        let live = session(claimsReader: reader, claimsRefreshInterval: 0)
        await live.setLevel(.watching)
        await live.addPartial(segment(text: "old", startMs: 0))
        await waitUntil { await reader.callCount == 1 }
        await live.setLevel(.off)
        await live.setLevel(.watching)
        await live.addPartial(segment(text: "new", startMs: 0))
        await waitUntil { await reader.callCount == 2 }
        await reader.release(1)
        try await Task.sleep(nanoseconds: 100_000_000)
        await live.addPartial(segment(text: "next", startMs: 500, ordinal: 1))
        try await Task.sleep(nanoseconds: 100_000_000)
        let count = await reader.callCount
        XCTAssertEqual(count, 2, "Stale reads must not unlock the current generation's in-flight work")
        await reader.release(2)
        await reader.release(3)
    }

    func testNewMeetingDiscardsPreviousLiveContext() async throws {
        let live = session()
        await live.setLevel(.watching)
        await live.addPartial(segment(text: "previous private meeting", startMs: 0, meetingID: "old"))
        await live.addPartial(segment(text: "new meeting", startMs: 0, meetingID: "new"))
        let retained = await live.recentSpeech
        XCTAssertEqual(retained.map(\.meetingID), ["new"], "Live context must not mix two meetings")
    }

    // MARK: - 1. off retains nothing

    func testOffRetainsNothingAndComputesNoObservations() async throws {
        let model = FakeAnsweringModel()
        let session = session(model: model)
        // The default is already off - see `AssistantModeState
        // .offDefault` - so nothing else needs to set it here.

        for i in 0..<100 {
            await session.addPartial(segment(text: "слово номер \(i) про проєкт", startMs: i * 100, ordinal: i))
        }

        let recentSpeech = await session.recentSpeech
        let observations = await session.observations
        XCTAssertTrue(recentSpeech.isEmpty, "off must retain no segment text anywhere a caller can reach")
        XCTAssertEqual(observations, .empty, "off must never compute observations from speech it never retained")

        let callCount = await model.callCount
        XCTAssertEqual(callCount, 0, "off must never reach the model either")
    }

    // MARK: - 2. Raising the level starts retention from that moment, not retroactively

    func testRaisingTheLevelStartsRetentionFromThatMomentNotRetroactively() async throws {
        let session = session()

        await session.addPartial(segment(text: "це сказано до дозволу", startMs: 0, ordinal: 0))
        await session.addPartial(segment(text: "і це теж до дозволу", startMs: 100, ordinal: 1))
        let recentSpeechWhileOff = await session.recentSpeech
        XCTAssertTrue(recentSpeechWhileOff.isEmpty, "nothing must be retained while still off")

        await session.setLevel(.answering)
        await session.addPartial(segment(text: "перше після дозволу", startMs: 200, ordinal: 2))
        await session.addPartial(segment(text: "друге після дозволу", startMs: 300, ordinal: 3))

        let recentSpeech = await session.recentSpeech
        XCTAssertEqual(recentSpeech.count, 2, "only the two partials fed after raising the level must be retained")
        XCTAssertEqual(recentSpeech.map(\.text), ["перше після дозволу", "друге після дозволу"])
    }

    // MARK: - 3. Lowering the level discards what was held

    func testLoweringTheLevelDiscardsWhatWasHeldAndDoesNotComeBackOnRaise() async throws {
        let session = session()
        await session.setLevel(.answering)

        await session.addPartial(segment(text: "старе слово про проєкт", startMs: 0, ordinal: 0))
        await session.addPartial(segment(text: "ще старе слово про проєкт", startMs: 100, ordinal: 1))
        let recentSpeechAtAnswering = await session.recentSpeech
        let observationsAtAnswering = await session.observations
        XCTAssertFalse(recentSpeechAtAnswering.isEmpty, "speech must actually be retained at answering before this test proceeds")
        XCTAssertNotEqual(observationsAtAnswering, .empty, "observations must actually exist before this test proceeds")

        await session.setLevel(.off)
        let recentSpeechAfterDrop = await session.recentSpeech
        let observationsAfterDrop = await session.observations
        XCTAssertTrue(recentSpeechAfterDrop.isEmpty, "dropping to off must discard everything retained, not merely stop adding to it")
        XCTAssertEqual(observationsAfterDrop, .empty, "dropping to off must discard the observations built from what was retained")

        await session.setLevel(.answering)
        let recentSpeechAfterRaise = await session.recentSpeech
        let observationsAfterRaise = await session.observations
        XCTAssertTrue(recentSpeechAfterRaise.isEmpty, "raising the level back up must not bring the old speech back - there is nothing left to restore it from")
        XCTAssertEqual(observationsAfterRaise, .empty)
    }

    // MARK: - 4. Observations refresh on new speech and never call a model

    func testObservationsRefreshOnNewSpeechAndNeverCallAModel() async throws {
        let model = FakeAnsweringModel()
        let session = session(model: model)
        await session.setLevel(.answering)

        await session.addPartial(segment(text: "обговорюємо план міграції сьогодні", startMs: 0, ordinal: 0))
        await session.addPartial(segment(text: "термін міграції треба переглянути", startMs: 100, speakerID: "Alex", ordinal: 1))

        let observations = await session.observations
        XCTAssertNotNil(observations.topic, "enough repeated speech must produce a topic observation")
        XCTAssertEqual(observations.topic?.source, .repeatedWords, "this session supplies no rolling summary, so the topic must always come from the repeated-words fallback")

        let callCount = await model.callCount
        XCTAssertEqual(callCount, 0, "recomputing observations must never call the model")
    }

    // MARK: - 5. A hung model does not block the live lane

    func testHungModelDoesNotBlockTheLiveLane() async throws {
        let model = BlockingAnsweringModel()
        let session = session(model: model)
        await session.setLevel(.answering)
        await session.addPartial(segment(text: "обговорюємо план міграції сьогодні", startMs: 0, ordinal: 0))

        let askTask = Task { await session.ask("Про що ми говоримо?") }
        await waitUntil { await model.isBlocked }
        let blockedAtStart = await model.isBlocked
        XCTAssertTrue(blockedAtStart, "the fake model's call must have actually started before this test proceeds")

        let start = Date()
        for i in 0..<25 {
            await session.addPartial(segment(text: "термін міграції треба переглянути", startMs: 1_000 + i * 10, speakerID: "Alex", ordinal: i + 1))
        }
        let elapsed = Date().timeIntervalSince(start)
        let stillBlocked = await model.isBlocked

        XCTAssertTrue(stillBlocked, "the original model call must still be the one blocked - nothing here should have unblocked it")
        XCTAssertLessThan(elapsed, 1.0, "adding partials while ask() is in flight took \(elapsed)s - it must never wait on the blocked model call")

        let observationsWhileBlocked = await session.observations
        XCTAssertNotNil(observationsWhileBlocked.topic, "observations must keep updating from the partials fed while ask() is still in flight")

        await model.release()
        let outcome = await askTask.value
        guard case .answer = outcome else {
            XCTFail("releasing the blocked model must let ask() land an answer, got \(outcome)")
            return
        }
    }

    // MARK: - 6. ask refuses cleanly when the mode does not permit it

    func testAskRefusesCleanlyWhenModeDoesNotPermitAndDoesNotDisturbState() async throws {
        let model = FakeAnsweringModel()
        let session = session(model: model)
        await session.setLevel(.watching)
        await session.addPartial(segment(text: "щось було сказано", startMs: 0, ordinal: 0))

        let recentSpeechBefore = await session.recentSpeech
        let observationsBefore = await session.observations

        let outcome = await session.ask("Що ми обговорювали?")
        guard case .refused(let reason) = outcome else {
            XCTFail("watching does not permit answerWhenAsked, expected a refusal, got \(outcome)")
            return
        }
        XCTAssertEqual(reason, .notPermitted(.answerWhenAsked))

        let callCount = await model.callCount
        XCTAssertEqual(callCount, 0, "a refused ask must never reach the model")

        let recentSpeechAfter = await session.recentSpeech
        let observationsAfter = await session.observations
        XCTAssertEqual(recentSpeechAfter, recentSpeechBefore, "a refusal must not disturb retained speech")
        XCTAssertEqual(observationsAfter, observationsBefore, "a refusal must not disturb observations")
    }

    // MARK: - 7. Nothing can send

    func testFileNamesNoSendCapableSymbol() throws {
        let path = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/WhisperType/AssistantSession.swift")
        let fullSource = try String(contentsOf: path, encoding: .utf8)

        // This file's own doc comment names every one of these symbols on
        // purpose, to explain the rule - scanning that prose back against
        // itself would fail regardless of what the code does, and prove
        // nothing. Only code lines are checked; `///` doc-comment lines
        // are excluded from the scan. This test states its own limit
        // exactly as `AssistantModesTests.testFileNamesNoSendCapableSymbol`
        // and `AssistantAnswerTests.testFileNamesNoSendCapableSymbol`
        // already do: it proves this file has no direct reference to a way
        // of sending something, not that a caller could never hand it one.
        let source = fullSource
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("///") }
            .joined(separator: "\n")

        let forbidden = [
            "NSPasteboard",
            "FocusedTextReplacer",
            "URLSession",
            "CGEvent",
            "NSWorkspace",
            "Process",
            "NSSharingService",
            "write(to:",
            "Data(contentsOf:",
        ]
        for symbol in forbidden {
            XCTAssertFalse(source.contains(symbol), "AssistantSession.swift must not reference \(symbol)")
        }
    }

    // MARK: - 8. A bounded window really is bounded

    func testWindowIsBoundedAndKeepsTheNewest() async throws {
        let cap = 10
        let session = session(maxRetainedSegments: cap)
        await session.setLevel(.answering)

        for i in 0..<(cap * 3) {
            await session.addPartial(segment(text: "слово \(i)", startMs: i * 10, ordinal: i))
        }

        let recentSpeech = await session.recentSpeech
        XCTAssertEqual(recentSpeech.count, cap, "the retained window must sit exactly at the cap, not grow past it")

        let expectedNewest = (cap * 2..<cap * 3).map { "слово \($0)" }
        XCTAssertEqual(recentSpeech.map(\.text), expectedNewest, "the survivors must be the newest partials fed, oldest dropped first")
    }

    // MARK: - Extra coverage: the callback contract this file adds

    func testObservationsChangeCallbackFiresOnUpdateAndOnLevelDrop() async throws {
        let session = session()
        await session.setLevel(.answering)

        actor Recorder {
            private(set) var received: [AssistantObservations] = []
            func record(_ observations: AssistantObservations) { received.append(observations) }
        }
        let recorder = Recorder()
        await session.setOnObservationsChange { observations in
            Task { await recorder.record(observations) }
        }

        await session.addPartial(segment(text: "обговорюємо план міграції сьогодні", startMs: 0, ordinal: 0))
        await session.addPartial(segment(text: "термін міграції треба переглянути", startMs: 100, speakerID: "Alex", ordinal: 1))
        await waitUntil { await recorder.received.count >= 2 }

        await session.setLevel(.off)
        await waitUntil { await recorder.received.count >= 3 }

        let received = await recorder.received
        XCTAssertGreaterThanOrEqual(received.count, 3, "the callback must fire on every recompute, including the one a level drop produces")
        XCTAssertEqual(received.last, .empty, "the callback must report the empty result a level drop produces, not just silently clear internal state")
    }

    // MARK: - New coverage: a confirmed earlier claim contradicts through the session

    /// The headline property this revision exists to prove: with a claims
    /// reader actually wired in, a contradiction against a confirmed claim
    /// from an earlier meeting fires through `AssistantSession`, not just
    /// through `AssistantObservationsBuilder.build` called directly (which
    /// `AssistantObservationsTests
    /// .testContradictionAgainstConfirmedClaimFromEarlierMeeting` already
    /// proves - this test reuses the identical proven fixture text, through
    /// the session's own seam instead of the builder's).
    func testContradictionFiresThroughTheSession() async throws {
        let earlierClaim = claim(
            id: "claim-42",
            text: "Бюджет проєкту команда затверджено.",
            meetingID: "m-earlier",
            status: .confirmed
        )
        let claimsReader = FakeClaimsReader(claims: [earlierClaim])
        let session = session(claimsReader: claimsReader)
        await session.setLevel(.answering)

        await session.addPartial(segment(
            text: "Бюджет проєкту команда ще не затверджено.",
            startMs: 0, ordinal: 0, meetingID: "m-live"
        ))

        // The claims cache refreshes off the live lane (see
        // `AssistantSession.swift`'s own doc comment, "Claims") - the
        // contradiction only appears once that background read lands, not
        // necessarily on the very partial that triggered it.
        await waitUntil { await session.observations.contradictions.isEmpty == false }

        let observations = await session.observations
        XCTAssertEqual(observations.contradictions.count, 1)
        let found = try XCTUnwrap(observations.contradictions.first)
        XCTAssertEqual(found.earlierClaimID, "claim-42")
        XCTAssertEqual(found.earlierClaimText, earlierClaim.text)
        XCTAssertEqual(found.earlierClaimMeetingID, "m-earlier")
        XCTAssertEqual(found.recentSegment.meetingID, "m-live")
        XCTAssertFalse(found.sharedSubjectWords.isEmpty)

        let callCount = await claimsReader.callCount
        XCTAssertGreaterThanOrEqual(callCount, 1, "the claims reader must actually have been asked for this to be real, not coincidental")
    }

    // MARK: - New coverage: a proposed claim still yields nothing through the session

    func testProposedClaimStillYieldsNoContradictionThroughTheSession() async throws {
        let proposedClaim = claim(
            id: "claim-99",
            text: "Бюджет проєкту команда затверджено.",
            meetingID: "m-earlier",
            status: .proposed
        )
        let claimsReader = FakeClaimsReader(claims: [proposedClaim])
        let session = session(claimsReader: claimsReader)
        await session.setLevel(.answering)

        await session.addPartial(segment(
            text: "Бюджет проєкту команда ще не затверджено.",
            startMs: 0, ordinal: 0, meetingID: "m-live"
        ))

        // Prove the plumbing actually ran (the reader was asked) rather
        // than the assertion below passing only because nothing happened
        // yet.
        await waitUntil { await claimsReader.callCount >= 1 }

        let observations = await session.observations
        XCTAssertTrue(
            observations.contradictions.isEmpty,
            "a proposed claim is the extraction's own unread guess, not an earlier decision - it must never produce a contradiction through this session either, the same rule AssistantObservationsTests.testProposedClaimIsNeverTreatedAsADecision already pins at the builder level"
        )
    }

    // MARK: - New coverage: the topic becomes summary-derived once a summary is supplied

    func testTopicBecomesSummaryDerivedWhenASummaryIsSupplied() async throws {
        // Without a summary: the fallback fires, exactly as
        // `testObservationsRefreshOnNewSpeechAndNeverCallAModel` above
        // already pins.
        let withoutSummary = session()
        await withoutSummary.setLevel(.answering)
        await withoutSummary.addPartial(segment(text: "обговорюємо план міграції сьогодні", startMs: 0, ordinal: 0))
        await withoutSummary.addPartial(segment(text: "термін міграції треба переглянути", startMs: 100, speakerID: "Alex", ordinal: 1))
        let fallbackTopic = await withoutSummary.observations.topic
        XCTAssertEqual(fallbackTopic?.source, .repeatedWords)

        // With a summary pushed in through `updateRollingSummary(_:)`: the
        // same builder must now prefer it, and say so - the distinction C3
        // built (`AssistantObservations.TopicObservation.source`) is
        // finally reachable through this seam.
        let withSummary = session()
        await withSummary.setLevel(.answering)
        let snapshot = RollingSummary.Snapshot(
            text: "Команда обговорює дедлайн релізу і бюджет проєкту.",
            language: .unknown,
            generatedAt: Date()
        )
        await withSummary.updateRollingSummary(snapshot)
        let summaryTopic = await withSummary.observations.topic
        XCTAssertEqual(summaryTopic?.source, .rollingSummary)
        XCTAssertEqual(summaryTopic?.text, snapshot.text)

        XCTAssertNotEqual(
            fallbackTopic?.source, summaryTopic?.source,
            "a caller must be able to tell the two derivations apart, not just see different text"
        )
    }

    // MARK: - New coverage: an answer can cite something that is not a segment

    func testAnswerCanCiteSomethingThatIsNotASegment() async throws {
        let hit = UnifiedSearch.UnifiedHit(
            source: .claim,
            text: "Розгортання перенесено на наступний тиждень.",
            when: Date(),
            citation: UnifiedSearch.Citation(
                meetingID: "m-earlier", claimID: "claim-1", segmentIDs: ["s-earlier"],
                speaker: "Alex", startMs: nil, documentTitle: nil, chunkOrdinal: nil
            ),
            score: 1.0
        )
        let retriever = FakeRetriever(hits: [hit])
        let model = FakeAnsweringModel(responses: ["SHORT ANSWER:\nРозгортання перенесено. [c1]"])
        let session = session(model: model, retriever: retriever)
        await session.setLevel(.answering)
        await session.addPartial(segment(text: "коли буде розгортання", startMs: 0, ordinal: 0))

        let outcome = await session.ask("Коли розгортання?")
        guard case .answer(let answer) = outcome else {
            XCTFail("expected an answer, got \(outcome)")
            return
        }
        let citedTheClaim = answer.shortAnswer.contains { statement in
            if case .cited(.claim(let claimID, _)) = statement.grounding {
                return claimID == "claim-1"
            }
            return false
        }
        XCTAssertTrue(
            citedTheClaim,
            "an answer must be able to cite a retrieved claim, not just a recent segment, once this session is handed a retriever"
        )

        let retrieverCallCount = await retriever.callCount
        XCTAssertGreaterThanOrEqual(retrieverCallCount, 1, "the retriever must actually have been asked for this citation to be real")
    }

    // MARK: - New coverage: nothing is gathered at off

    /// Not "produced nothing" - proves the claims reader and the retriever
    /// were never even called, the property the brief this file closes
    /// specifically asks for.
    func testNothingIsGatheredAtOff() async throws {
        let claimsReader = FakeClaimsReader(claims: [])
        let retriever = FakeRetriever(hits: [])
        let session = session(claimsReader: claimsReader, retriever: retriever)
        // The default level is already off - see `AssistantModeState
        // .offDefault` - so nothing else needs to set it here.

        for i in 0..<20 {
            await session.addPartial(segment(text: "слово номер \(i) про проєкт", startMs: i * 100, ordinal: i))
        }
        // A generous grace period for any background work `addPartial`
        // should never have spawned in the first place - this proves
        // "never called", not merely "not yet called".
        try? await Task.sleep(nanoseconds: 100_000_000)

        let claimsCallCount = await claimsReader.callCount
        let retrieverCallCount = await retriever.callCount
        XCTAssertEqual(claimsCallCount, 0, "off must never read claims, not merely produce no contradictions from them")
        XCTAssertEqual(retrieverCallCount, 0, "off must never retrieve, not merely produce no retrieved claims or chunks")
    }

    // MARK: - New coverage: a slow claims store does not block the live lane

    func testSlowClaimsStoreDoesNotBlockTheLiveLane() async throws {
        let claimsReader = BlockingClaimsReader()
        let session = session(claimsReader: claimsReader)
        await session.setLevel(.answering)

        await session.addPartial(segment(text: "перший партіал запускає оновлення claims", startMs: 0, ordinal: 0))
        await waitUntil { await claimsReader.isBlocked }
        let blockedAtStart = await claimsReader.isBlocked
        XCTAssertTrue(blockedAtStart, "the fake claims reader's call must have actually started before this test proceeds")

        let start = Date()
        for i in 0..<25 {
            await session.addPartial(segment(text: "ще один партіал \(i)", startMs: 1_000 + i * 10, ordinal: i + 1))
        }
        let elapsed = Date().timeIntervalSince(start)
        let stillBlocked = await claimsReader.isBlocked

        XCTAssertTrue(stillBlocked, "the original claims read must still be the one blocked - nothing here should have unblocked it")
        XCTAssertLessThan(elapsed, 1.0, "adding partials while a claims read is in flight took \(elapsed)s - it must never wait on the blocked store")

        let recentSpeech = await session.recentSpeech
        XCTAssertEqual(recentSpeech.count, 26, "every partial must still have been retained while the claims read stayed blocked")

        await claimsReader.release()
    }

    // MARK: - D-20 tier 2: memory retrieval attaches to the observation it belongs to

    /// The headline property this revision adds: an unanswered question
    /// tier 1 already found gets a tier-2 snippet attached, through the
    /// same `retriever: AssistantRetrieving?` seam `ask(_:)` already uses -
    /// see `AssistantSession.swift`'s own doc comment, "Tier 2: memory
    /// retrieval, off the live lane". No model runs anywhere in this
    /// test - `FakeRetriever` hands back a scripted hit exactly the shape
    /// `UnifiedSearch.search` would.
    func testMomentRetrievalAttachesASnippetFromASeededStore() async throws {
        let when = Date(timeIntervalSince1970: 1_756_000_000) // 2026-08-24
        let hit = UnifiedSearch.UnifiedHit(
            source: .meetingSegment,
            text: "Бюджет узгодили двадцять сьомого серпня.",
            when: when,
            citation: UnifiedSearch.Citation(
                meetingID: "m-earlier", claimID: nil, segmentIDs: ["s-earlier"],
                speaker: "Надя", startMs: 12_000, documentTitle: nil, chunkOrdinal: nil
            ),
            score: 1.0
        )
        let retriever = FakeRetriever(hits: [hit])
        let session = session(retriever: retriever)
        await session.setLevel(.answering)

        let question = segment(text: "А хто взагалі відповідає за бюджет?", startMs: 0, ordinal: 0)
        await session.addPartial(question)

        await waitUntil { await session.observations.unansweredQuestions.first?.retrievedSource.isEmpty == false }

        let observations = await session.observations
        XCTAssertEqual(observations.unansweredQuestions.count, 1)
        let found = try XCTUnwrap(observations.unansweredQuestions.first)
        XCTAssertEqual(found.anchorSegmentID, question.segmentID)
        XCTAssertEqual(found.retrievedSource.count, 1)
        let snippet = try XCTUnwrap(found.retrievedSource.first)
        XCTAssertTrue(snippet.contains("Надя"), "the snippet must name who said it, not just what")
        XCTAssertTrue(snippet.contains(hit.text), "the snippet must carry the retrieved text itself")

        let callCount = await retriever.callCount
        XCTAssertGreaterThanOrEqual(callCount, 1, "the retriever must actually have been asked for this to be real, not coincidental")
    }

    /// Debounce: two partials that both land on the very same
    /// `segmentID` (the boundary case `scheduleMomentRetrievals`' own key
    /// check exists for) must never fire a second retrieval for it.
    /// `addPartial(_:)` itself always advances `segmentID`, so this drives
    /// the debounce directly rather than depending on that never
    /// happening in practice.
    func testRetrievalDoesNotRefireForTheSameCausingSegment() async throws {
        let hit = UnifiedSearch.UnifiedHit(
            source: .dictation,
            text: "щось із памʼяті",
            when: Date(),
            citation: .none,
            score: 1.0
        )
        let retriever = FakeRetriever(hits: [hit])
        let session = session(retriever: retriever)
        await session.setLevel(.answering)

        let question = segment(text: "Коли ми домовимось про дедлайн?", startMs: 0, ordinal: 0)
        await session.addPartial(question)
        await session.addPartial(question)
        await session.addPartial(question)

        await waitUntil { await session.observations.unansweredQuestions.first?.retrievedSource.isEmpty == false }
        // A generous grace period for any extra retrieval this debounce
        // should never have spawned in the first place.
        try? await Task.sleep(nanoseconds: 100_000_000)

        let callCount = await retriever.callCount
        XCTAssertEqual(callCount, 1, "three partials with the identical segmentID must produce exactly one retrieval, not one per partial")
    }

    /// off must never retrieve either - `scheduleMomentRetrievals` sits
    /// behind `addPartial(_:)`'s own early return, the same gate
    /// `testNothingIsGatheredAtOff` already proves for the claims reader.
    /// This test adds the tier-2 half explicitly: a question-shaped
    /// partial, fed while off, must not even reach the debounce check.
    func testMomentRetrievalNeverRunsAtOff() async throws {
        let retriever = FakeRetriever(hits: [])
        let session = session(retriever: retriever)
        // Default level is already off.

        await session.addPartial(segment(text: "Хто відповідає за бюджет?", startMs: 0, ordinal: 0))
        try? await Task.sleep(nanoseconds: 100_000_000)

        let callCount = await retriever.callCount
        XCTAssertEqual(callCount, 0, "off must never retrieve for a candidate moment, not merely produce no observations from it")
    }

    func testContradictionCreatedByClaimsRefreshGetsItsOwnRetrieval() async throws {
        let earlierClaim = claim(
            id: "claim-tier-2",
            text: "Бюджет проєкту команда затверджено.",
            meetingID: "m-earlier",
            status: .confirmed
        )
        let hit = UnifiedSearch.UnifiedHit(
            source: .claim,
            text: earlierClaim.text,
            when: Date(timeIntervalSince1970: 1_756_000_000),
            citation: UnifiedSearch.Citation(
                meetingID: "m-earlier", claimID: earlierClaim.id,
                segmentIDs: ["some-segment"], speaker: nil, startMs: nil,
                documentTitle: nil, chunkOrdinal: nil
            ),
            score: 1
        )
        let retriever = FakeRetriever(hits: [hit])
        let session = session(
            claimsReader: FakeClaimsReader(claims: [earlierClaim]),
            retriever: retriever
        )
        await session.setLevel(.answering)

        await session.addPartial(segment(
            text: "Бюджет проєкту команда ще не затверджено.",
            startMs: 0, ordinal: 0, meetingID: "m-live"
        ))

        await waitUntil { await session.observations.contradictions.first?.retrievedSource.isEmpty == false }
        let observations = await session.observations
        let contradiction = try XCTUnwrap(observations.contradictions.first)
        XCTAssertEqual(contradiction.anchorSegmentID, "partial-" + MeetingSegment.id(meetingID: "m-live", lane: .mic, ordinal: 0))
        XCTAssertEqual(contradiction.retrievedSource.count, 1)
    }

    func testLateRetrievalCannotResurrectAnAnsweredQuestion() async throws {
        let hit = UnifiedSearch.UnifiedHit(
            source: .dictation,
            text: "Надя відповідає за бюджет.",
            when: Date(timeIntervalSince1970: 1_756_000_000),
            citation: .none,
            score: 1
        )
        let retriever = BlockingRetriever(hits: [hit])
        let session = session(retriever: retriever)
        await session.setLevel(.answering)
        await session.addPartial(segment(
            text: "Хто відповідає за бюджет?", startMs: 0, ordinal: 0
        ))
        await waitUntil { await retriever.isBlocked }

        await session.addPartial(segment(
            text: "Надя відповідає за бюджет сьогодні.",
            startMs: 1_000, speakerID: "Alex", ordinal: 1
        ))
        let afterAnswer = await session.observations
        XCTAssertTrue(afterAnswer.unansweredQuestions.isEmpty)

        await retriever.release()
        await waitUntil { await retriever.isBlocked == false }
        try? await Task.sleep(nanoseconds: 50_000_000)

        let afterLateRetrieval = await session.observations
        XCTAssertTrue(
            afterLateRetrieval.unansweredQuestions.isEmpty,
            "a stale lookup must not restore the question a later segment already answered"
        )
    }

    func testRetrievedSourceSurvivesTheNextObservationRebuild() async throws {
        let hit = UnifiedSearch.UnifiedHit(
            source: .dictation,
            text: "Бюджет обговорювали минулого тижня.",
            when: Date(timeIntervalSince1970: 1_756_000_000),
            citation: .none,
            score: 1
        )
        let session = session(retriever: FakeRetriever(hits: [hit]))
        await session.setLevel(.answering)
        await session.addPartial(segment(
            text: "Хто відповідає за бюджет?", startMs: 0, ordinal: 0
        ))
        await waitUntil { await session.observations.unansweredQuestions.first?.retrievedSource.isEmpty == false }

        await session.addPartial(segment(
            text: "Я ще думаю про це.", startMs: 1_000, ordinal: 1
        ))

        let rebuilt = await session.observations
        XCTAssertEqual(rebuilt.unansweredQuestions.first?.retrievedSource.count, 1)
    }
}
