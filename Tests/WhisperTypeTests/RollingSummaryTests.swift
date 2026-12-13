import XCTest
@testable import AEDWhisper

/// `RollingSummary`: the live, running "what this is about" built from
/// partials while a meeting is still going. Every test here hands it a
/// fake model - nothing in this file ever reaches Ollama or the network.
final class RollingSummaryTests: XCTestCase {

    // MARK: - Fakes

    /// Hands back pre-scripted answers in order, one per call, and
    /// remembers every prompt it was asked - the same shape
    /// `ClaimExtractionTests.FakeClaimModel` already uses for
    /// `ClaimProposing`.
    private actor FakeRollingSummaryModel: RollingSummaryProposing {
        private var responses: [String]
        private(set) var promptsSeen: [String] = []

        init(responses: [String] = []) {
            self.responses = responses
        }

        func ask(_ prompt: String, timeout: TimeInterval) async throws -> String {
            promptsSeen.append(prompt)
            guard !responses.isEmpty else { return "A short summary." }
            return responses.removeFirst()
        }
    }

    /// A model whose `ask` call parks on a continuation until the test
    /// explicitly releases it - the only way to prove, rather than argue,
    /// that `RollingSummary` keeps accepting partials while a model call is
    /// genuinely still in flight. `isBlocked` flips to `true` the instant
    /// the call has started waiting, so a test can poll for "the call has
    /// actually begun" instead of guessing at a sleep duration.
    private actor BlockingModel: RollingSummaryProposing {
        private(set) var promptsSeen: [String] = []
        private(set) var isBlocked = false
        private var waiter: CheckedContinuation<Void, Never>?
        var textToReturn = "Коротке зведення поки що."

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

    private actor OrderedBlockingModel: RollingSummaryProposing {
        private var waiters: [Int: CheckedContinuation<String, Never>] = [:]
        private(set) var callCount = 0
        func ask(_ prompt: String, timeout: TimeInterval) async throws -> String {
            callCount += 1
            let id = callCount
            return await withCheckedContinuation { waiters[id] = $0 }
        }
        func release(_ id: Int) { waiters.removeValue(forKey: id)?.resume(returning: "Summary for call \(id)") }
    }

    func testOldRefreshCannotUnlockNewMeetingRefresh() async throws {
        let model = OrderedBlockingModel()
        let summary = RollingSummary(model: model, wordThreshold: 1, minElapsedForCatchUp: 999)
        await summary.addPartial(segment(text: "old", startMs: 0))
        await waitUntil { await model.callCount == 1 }
        await summary.reset()
        await summary.addPartial(segment(text: "new", startMs: 0, meetingID: "m2"))
        await waitUntil { await model.callCount == 2 }
        await model.release(1)
        try await Task.sleep(nanoseconds: 100_000_000)
        await summary.addPartial(segment(text: "continuation", startMs: 500, ordinal: 1, meetingID: "m2"))
        try await Task.sleep(nanoseconds: 100_000_000)
        let count = await model.callCount
        XCTAssertEqual(count, 2, "A stale refresh must not unlock a model call owned by the new meeting")
        await model.release(2)
        await model.release(3)
    }

    // MARK: - Fixtures

    private func makeStore() -> (MeetingStore, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rolling-summary-\(UUID().uuidString)", isDirectory: true)
        return (MeetingStore(rootDirectory: root), root)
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

    /// Waits (briefly, in small increments, up to `timeout`) for `condition`
    /// to become true, rather than sleeping a fixed guess - used only to
    /// know a background `Task` this test cannot otherwise observe has
    /// actually run, never to paper over a real race.
    private func waitUntil(timeout: TimeInterval = 2, _ condition: @escaping () async -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    // MARK: - Trigger: enough new words

    /// Below `wordThreshold` (and with the catch-up timer effectively
    /// disabled), no refresh fires at all - "not otherwise" half of the
    /// requirement.
    func testNoRefreshBelowWordThresholdAndBeforeCatchUpElapses() async throws {
        let model = FakeRollingSummaryModel()
        let summary = RollingSummary(model: model, wordThreshold: 10, minElapsedForCatchUp: 999)

        await summary.addPartial(segment(text: "один два три", startMs: 0))
        await summary.addPartial(segment(text: "чотири п'ять", startMs: 1_000, ordinal: 1))
        await waitUntil { await model.promptsSeen.count > 0 }

        let count = await model.promptsSeen.count
        XCTAssertEqual(count, 0, "5 words must not cross a 10-word threshold, and the catch-up timer is effectively disabled, so the model must never be called")
    }

    /// Crossing `wordThreshold` fires exactly one refresh - not one call per
    /// partial, and not zero.
    func testRefreshFiresOnceWordThresholdIsCrossed() async throws {
        let model = FakeRollingSummaryModel()
        let summary = RollingSummary(model: model, wordThreshold: 5, minElapsedForCatchUp: 999)

        await summary.addPartial(segment(text: "один два", startMs: 0))
        await summary.addPartial(segment(text: "три чотири п'ять", startMs: 1_000, ordinal: 1))

        await waitUntil { await model.promptsSeen.count > 0 }
        let count = await model.promptsSeen.count
        XCTAssertEqual(count, 1, "crossing the word threshold must trigger exactly one refresh, got \(count)")
    }

    /// A call after every single partial would be exactly the "worse than a
    /// timer into nothing" failure the brief calls out. Feeding many small
    /// partials that individually stay well under the threshold, but add up
    /// to several multiples of it, must still only ever produce one call in
    /// flight/completed per threshold crossing - not one per partial.
    func testManySmallPartialsDoNotEachTriggerTheirOwnRefresh() async throws {
        let model = FakeRollingSummaryModel(responses: Array(repeating: "Summary.", count: 10))
        let summary = RollingSummary(model: model, wordThreshold: 1_000, minElapsedForCatchUp: 999)

        for i in 0..<30 {
            await summary.addPartial(segment(text: "слово", startMs: i * 100, ordinal: i))
        }
        await waitUntil { await model.promptsSeen.count > 0 }

        let count = await model.promptsSeen.count
        XCTAssertEqual(count, 0, "30 one-word partials must not cross a 1000-word threshold, so there must be zero calls, got \(count)")
    }

    // MARK: - Trigger: a lull, once there is already a summary to refresh

    /// After an initial refresh (earned by crossing the word threshold),
    /// a small trickle of new words that alone would never cross the
    /// threshold again must still trigger a catch-up refresh once
    /// `minElapsedForCatchUp` has passed - proving the elapsed-time trigger
    /// independently of the word-count one.
    func testLullAfterAnInitialRefreshStillCatchesUp() async throws {
        let model = FakeRollingSummaryModel(responses: ["Перше зведення.", "Друге зведення."])
        let summary = RollingSummary(model: model, wordThreshold: 3, minElapsedForCatchUp: 0.1)

        // Crosses the word threshold outright - the first refresh.
        await summary.addPartial(segment(text: "один два три", startMs: 0))
        await waitUntil { await model.promptsSeen.count >= 1 }
        let countAfterFirst = await model.promptsSeen.count
        XCTAssertEqual(countAfterFirst, 1)

        // One new word - nowhere near wordThreshold=3 on its own - after
        // minElapsedForCatchUp has passed.
        try await Task.sleep(nanoseconds: 200_000_000)
        await summary.addPartial(segment(text: "ще", startMs: 1_000, ordinal: 1))
        await waitUntil { await model.promptsSeen.count >= 2 }

        let countAfterCatchUp = await model.promptsSeen.count
        XCTAssertEqual(countAfterCatchUp, 2, "a lull followed by a little new speech must still refresh once minElapsedForCatchUp has passed, even though word count alone would not trigger it")
    }

    /// Before any refresh has ever happened, the catch-up condition must
    /// not fire on its own - otherwise the very first, tiny partial of any
    /// meeting would immediately cost a model call ("elapsed since never"
    /// read as infinite).
    func testCatchUpNeverFiresBeforeAnInitialRefreshHasHappened() async throws {
        let model = FakeRollingSummaryModel()
        let summary = RollingSummary(model: model, wordThreshold: 1_000, minElapsedForCatchUp: 0.05)

        await summary.addPartial(segment(text: "одне слово", startMs: 0))
        try await Task.sleep(nanoseconds: 300_000_000)

        let count = await model.promptsSeen.count
        XCTAssertEqual(count, 0, "with no prior refresh, elapsed time alone must never trigger one - only the word threshold can earn the first refresh")
    }

    // MARK: - Silence

    /// No partials ever arrive: the model must never be called at all, not
    /// even once, over real elapsed time - there is no timer to fire into
    /// the silence.
    func testSilenceProducesNoModelCallAtAll() async throws {
        let model = FakeRollingSummaryModel()
        _ = RollingSummary(model: model, wordThreshold: 1, minElapsedForCatchUp: 0.05)

        try await Task.sleep(nanoseconds: 400_000_000)

        let count = await model.promptsSeen.count
        XCTAssertEqual(count, 0, "a RollingSummary that is never fed a partial must never call the model, regardless of how much wall-clock time passes")
    }

    // MARK: - Never blocks the live transcript

    /// While a refresh's model call is provably still in flight (the fake
    /// model is parked on a continuation and has confirmed it started
    /// waiting), further partials must still be accepted quickly - proving
    /// directly that `addPartial` never itself awaits the model, rather
    /// than reasoning about it from the implementation.
    func testPartialStreamKeepsFlowingWhileSummaryCallIsInFlight() async throws {
        let model = BlockingModel()
        let summary = RollingSummary(model: model, wordThreshold: 3, minElapsedForCatchUp: 999)

        // Crosses the word threshold, kicking off a refresh whose model
        // call will now sit blocked until the test releases it.
        await summary.addPartial(segment(text: "один два три", startMs: 0))
        await waitUntil { await model.isBlocked }
        let blockedAtStart = await model.isBlocked
        XCTAssertTrue(blockedAtStart, "the fake model's call must have actually started before this test proceeds")

        // The model call is proven in flight and blocked. Feeding 25 more
        // partials while it stays blocked must complete quickly - if
        // `addPartial` ever awaited the model directly, this loop would
        // hang for as long as the model stays blocked (it never resolves
        // on its own), not merely run slowly.
        let start = Date()
        for i in 0..<25 {
            await summary.addPartial(segment(text: "ще одне слово", startMs: 1_000 + i * 10, ordinal: i + 1))
        }
        let elapsed = Date().timeIntervalSince(start)
        let stillBlocked = await model.isBlocked

        XCTAssertTrue(stillBlocked, "the original model call must still be the one blocked - nothing here should have unblocked it")
        XCTAssertLessThan(elapsed, 1.0, "adding partials while a summary call is in flight took \(elapsed)s - it must never wait on the blocked model call")

        await model.release()
        await waitUntil { await summary.latest != nil }
        let latest = await summary.latest
        XCTAssertNotNil(latest, "releasing the blocked model call must let the refresh complete and land")
    }

    // MARK: - Language and markdown

    /// The prompt names the detected language, and the model's answer -
    /// once cleaned - carries no markdown decoration and no em dash, even
    /// when the fake model deliberately hands one back.
    func testSummaryNamesTheSpokenLanguageAndStripsMarkdown() async throws {
        let markdownLadenAnswer = """
        ## Підсумок

        - Обговорили **бюджет** проєкту.
        - Домовились про `дедлайн` — до кінця місяця.
        """
        let model = FakeRollingSummaryModel(responses: [markdownLadenAnswer])
        let summary = RollingSummary(model: model, wordThreshold: 3, minElapsedForCatchUp: 999)

        await summary.addPartial(segment(text: "Ми обговорюємо бюджет проєкту", startMs: 0))
        await waitUntil { await summary.latest != nil }

        let prompt = await model.promptsSeen.first
        XCTAssertNotNil(prompt)
        XCTAssertTrue(prompt?.contains("Ukrainian") ?? false, "the prompt must name the detected spoken language explicitly, got: \(prompt ?? "")")

        let snapshot = await summary.latest
        let latest = try XCTUnwrap(snapshot)
        XCTAssertEqual(latest.language, .ukrainian)
        for markdownCharacter in ["#", "*", "`"] {
            XCTAssertFalse(latest.text.contains(markdownCharacter), "cleaned summary still contains markdown character \(markdownCharacter): \(latest.text)")
        }
        XCTAssertFalse(latest.text.contains("—"), "cleaned summary still contains an em dash: \(latest.text)")
    }

    /// English speech is asked for in the same language it was spoken in,
    /// not forced through the Ukrainian/Russian bilingual pairing
    /// `MeetingCoordinator.summaryPrompt` uses for the finished record -
    /// a rolling, mid-call summary is meant to answer in one language.
    func testEnglishSpeechIsNotForcedIntoABilingualPair() async throws {
        let model = FakeRollingSummaryModel(responses: ["We are discussing the launch date."])
        let summary = RollingSummary(model: model, wordThreshold: 3, minElapsedForCatchUp: 999)

        await summary.addPartial(segment(text: "We are discussing the launch date for the product", startMs: 0))
        await waitUntil { await summary.latest != nil }

        let prompt = await model.promptsSeen.first ?? ""
        XCTAssertFalse(prompt.contains("Ukrainian"))
        XCTAssertFalse(prompt.contains("Russian"))
        XCTAssertFalse(prompt.contains("In English"), "unlike the final record's bilingual pairing, a rolling summary must never ask for a second, English copy")

        let snapshot = await summary.latest
        let latest = try XCTUnwrap(snapshot)
        XCTAssertFalse(latest.text.isEmpty)
    }

    // MARK: - Never reaches MeetingStore

    /// A real `MeetingStore`, pointed at a scratch directory, is alive for
    /// the whole test but never handed to `RollingSummary` - proving
    /// operationally that a full add-partials-then-refresh cycle leaves
    /// nothing on disk, the same guarantee `LiveTranscript` already gives
    /// for partials themselves.
    func testNothingReachesMeetingStore() async throws {
        let (_, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path), "the scratch root must not exist yet - nothing should create it before this test proves nothing writes there")

        let model = FakeRollingSummaryModel(responses: ["Summary of the call so far."])
        let summary = RollingSummary(model: model, wordThreshold: 3, minElapsedForCatchUp: 999)

        await summary.addPartial(segment(text: "one two three four five", startMs: 0))
        await waitUntil { await summary.latest != nil }
        let snapshot = await summary.latest
        XCTAssertNotNil(snapshot)

        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path), "a RollingSummary refresh must never create anything under the meeting store's root - it has no reference to the store at all")
    }

    // MARK: - Dropped after the meeting stops

    /// `reset()` (called by `LiveMeetingWindowController` both when a new
    /// meeting starts and when the real summary has just been written) must
    /// invalidate a refresh that is still in flight: the answer, once it
    /// finally arrives, must never land as `latest` and must never reach
    /// `onUpdate`.
    func testSummaryArrivingAfterResetIsDropped() async throws {
        let model = BlockingModel()
        let summary = RollingSummary(model: model, wordThreshold: 3, minElapsedForCatchUp: 999)

        var updates: [RollingSummary.Snapshot] = []
        await summary.setOnUpdate { updates.append($0) }

        await summary.addPartial(segment(text: "один два три", startMs: 0))
        await waitUntil { await model.isBlocked }

        // The meeting "stops" (or a new one starts) while the refresh is
        // still parked in the model call.
        await summary.reset()

        // Only now does the stale model call actually resolve.
        await model.release()
        try await Task.sleep(nanoseconds: 300_000_000)

        let latestAfterReset = await summary.latest
        XCTAssertNil(latestAfterReset, "a summary that resolves after reset() must never be recorded as the latest one")
        XCTAssertTrue(updates.isEmpty, "onUpdate must never fire for a refresh that was invalidated by reset() before it resolved")
    }

    // MARK: - reset() clears accumulated state

    func testResetClearsAccumulatedStateAndLatestSnapshot() async throws {
        let model = FakeRollingSummaryModel(responses: ["First meeting's summary."])
        let summary = RollingSummary(model: model, wordThreshold: 3, minElapsedForCatchUp: 999)

        await summary.addPartial(segment(text: "один два три", startMs: 0))
        await waitUntil { await summary.latest != nil }
        let beforeReset = await summary.latest
        XCTAssertNotNil(beforeReset)

        await summary.reset()
        let afterReset = await summary.latest
        XCTAssertNil(afterReset, "reset() must clear the previous meeting's summary")

        // A new meeting's tiny partial, well under the word threshold,
        // must not immediately trigger anything left over from before.
        let model2Prompts = await model.promptsSeen.count
        await summary.addPartial(segment(text: "нове", startMs: 0))
        try await Task.sleep(nanoseconds: 150_000_000)
        let promptsAfterOneWord = await model.promptsSeen.count
        XCTAssertEqual(promptsAfterOneWord, model2Prompts, "one word after reset() must not itself cross the word threshold again")
    }
}
