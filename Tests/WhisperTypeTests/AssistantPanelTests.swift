import XCTest
@testable import AEDWhisper

/// C3.6: `AssistantPanelView.swift`'s own pure layer -
/// `AssistantPanelBuilder`, `AssistantPanelRow`/`AssistantPanelContent` and
/// `AssistantModeMenuText`. No `NSView` is ever built here - there is no UI
/// test target in this project, the same reason `LiveMeetingWindowControllerTests`
/// and `MeetingWindowControllerTests` both give for staying at the model
/// level (see their own doc comments). Every test either builds its own
/// scratch `UserDefaults` suite (mirroring `AssistantModesTests`) or
/// touches no store at all.
@MainActor
final class AssistantPanelTests: XCTestCase {

    // MARK: - Fixtures

    private func segmentItem(
        speaker: String = "You",
        startMs: Int = 60_000,
        text: String = "hello",
        meetingID: String = "m1",
        segmentID: String = "s1"
    ) -> AssistantContext.SegmentItem {
        AssistantContext.SegmentItem(
            meetingID: meetingID,
            segmentID: segmentID,
            speaker: speaker,
            startMs: startMs,
            text: text
        )
    }

    private let answeringState = AssistantModeState(level: .answering)
    private let watchingState = AssistantModeState(level: .watching)
    private let offState = AssistantModeState.offDefault

    private func makeAnswer(
        shortAnswer: [AssistantAnswer.Statement],
        draft: [AssistantAnswer.Statement]? = nil
    ) -> AssistantAnswer {
        AssistantAnswer(language: .unknown, shortAnswer: shortAnswer, draft: draft)
    }

    // MARK: - 1. Each observation kind renders with its source, distinguishably

    /// A topic, an unanswered question and a contradiction all land as
    /// their own row, each carrying a distinct `kind` and a `source` that
    /// actually says where it came from - a caller (or a person reading
    /// the panel) must be able to tell them apart without inspecting
    /// `text` itself.
    func testRendersEachObservationKindWithItsSource() {
        let topic = AssistantObservations.TopicObservation(
            text: "budget, timeline", source: .rollingSummary, contributingSegmentIDs: []
        )
        let question = AssistantObservations.QuestionObservation(
            segment: segmentItem(speaker: "Alex", startMs: 65_000, text: "who owns this?", segmentID: "s2")
        )
        let contradiction = AssistantObservations.ContradictionObservation(
            recentSegment: segmentItem(speaker: "Bianca", startMs: 70_000, text: "the launch is in March", segmentID: "s3"),
            earlierClaimID: "c1",
            earlierClaimText: "the launch is in April",
            earlierClaimMeetingID: "m0",
            sharedSubjectWords: ["launch"]
        )
        let observations = AssistantObservations(
            topic: topic,
            unansweredQuestions: [question],
            contradictions: [contradiction]
        )

        let content = AssistantPanelBuilder.build(modeState: answeringState, observations: observations, answer: nil)

        guard case .rows(let rows) = content else {
            XCTFail("expected rows, got \(content)")
            return
        }
        XCTAssertEqual(rows.count, 3)

        let kinds = rows.map(\.kind)
        XCTAssertEqual(kinds, [.topic, .unansweredQuestion, .contradiction], "kinds must be distinguishable and in the order the builder produced them")

        let topicRow = rows[0]
        XCTAssertEqual(topicRow.text, "budget, timeline")
        XCTAssertTrue(topicRow.source.contains("rolling summary"), "the topic's source must say where it came from")

        let questionRow = rows[1]
        XCTAssertEqual(questionRow.text, "who owns this?")
        XCTAssertTrue(questionRow.source.contains("Alex"), "the question's source must name who asked it")

        let contradictionRow = rows[2]
        XCTAssertEqual(contradictionRow.text, "the launch is in March")
        XCTAssertTrue(contradictionRow.source.contains("Bianca"), "the contradiction's source must name who said the contradicting thing")
        XCTAssertTrue(contradictionRow.source.contains("the launch is in April"), "the contradiction's source must quote what it disagrees with")

        // No row from an unrelated observation kind is ever marked a guess
        // - see this file's own doc comment, "Guess is marked, and only
        // the answer half is ever a guess".
        XCTAssertTrue(rows.allSatisfy { !$0.isGuess })

        // Sources are themselves all different - three kinds, three
        // distinct sentences, not the same string three times.
        XCTAssertEqual(Set(rows.map(\.source)).count, 3)
    }

    // MARK: - D-20: anchorSegmentID passes through to the row unchanged

    /// `AssistantPanelBuilder.build` must not re-derive "which segment did
    /// this come from" - it just carries whatever
    /// `AssistantObservationsBuilder` already worked out straight onto the
    /// row, for topic, question and contradiction rows alike.
    func testAnchorSegmentIDPassesThroughFromObservationToRow() {
        let topic = AssistantObservations.TopicObservation(
            text: "budget, timeline", source: .repeatedWords, contributingSegmentIDs: ["s1"], anchorSegmentID: "s1"
        )
        let question = AssistantObservations.QuestionObservation(
            segment: segmentItem(speaker: "Alex", startMs: 65_000, text: "who owns this?", segmentID: "s2"),
            anchorSegmentID: "s2"
        )
        let contradiction = AssistantObservations.ContradictionObservation(
            recentSegment: segmentItem(speaker: "Bianca", startMs: 70_000, text: "the launch is in March", segmentID: "s3"),
            earlierClaimID: "c1",
            earlierClaimText: "the launch is in April",
            earlierClaimMeetingID: "m0",
            sharedSubjectWords: ["launch"],
            anchorSegmentID: "s3"
        )
        let observations = AssistantObservations(
            topic: topic,
            unansweredQuestions: [question],
            contradictions: [contradiction]
        )

        let content = AssistantPanelBuilder.build(modeState: answeringState, observations: observations, answer: nil)

        guard case .rows(let rows) = content else {
            XCTFail("expected rows, got \(content)")
            return
        }
        XCTAssertEqual(rows.map(\.anchorSegmentID), ["s1", "s2", "s3"], "each row must carry the exact anchorSegmentID its observation carried, in order")
    }

    // MARK: - 2. A guess is marked, a citation is not

    /// One `AssistantAnswer.Statement` grounded in a real segment, one that
    /// is a bare guess - the panel must mark the guess as a guess and must
    /// not mark the cited one, and the two rows' source text must read
    /// differently, not just differ in a hidden flag nobody renders.
    func testGuessIsMarkedAndCitationIsNotVisiblyInAnswerRows() {
        let citedStatement = AssistantAnswer.Statement(
            text: "the deadline is Friday",
            grounding: .cited(.segment(meetingID: "m1", segmentID: "s7"))
        )
        let guessStatement = AssistantAnswer.Statement(
            text: "probably next week",
            grounding: .guess
        )
        let answer = makeAnswer(shortAnswer: [citedStatement, guessStatement])

        let content = AssistantPanelBuilder.build(modeState: answeringState, observations: .empty, answer: answer)

        guard case .rows(let rows) = content else {
            XCTFail("expected rows, got \(content)")
            return
        }
        XCTAssertEqual(rows.count, 2)

        let citedRow = rows[0]
        let guessRow = rows[1]

        XCTAssertFalse(citedRow.isGuess, "a resolved citation must never be marked as a guess")
        XCTAssertTrue(guessRow.isGuess, "an unresolved statement must be marked as a guess")

        // The distinction has to be visible in what gets rendered, not
        // only in the boolean - a caller reading `source` alone must be
        // able to tell which is which.
        XCTAssertNotEqual(citedRow.source, guessRow.source)
        XCTAssertTrue(guessRow.source.localizedCaseInsensitiveContains("guess"))
        XCTAssertFalse(citedRow.source.localizedCaseInsensitiveContains("guess"), "a citation's source must never read as a guess")
    }

    // MARK: - 2b. The draft, shown below the short answer (gap closed)

    /// A draft answer renders below the short answer's own rows, and a
    /// caller can tell the two apart by `kind` alone - not by reading
    /// `text` or `source`. See this task's own brief, decision 1 and
    /// test 1.
    func testDraftRendersBelowShortAnswerAndIsStructurallyDistinguishable() {
        let shortStatement = AssistantAnswer.Statement(text: "short", grounding: .guess)
        let draftStatement = AssistantAnswer.Statement(text: "longer draft text", grounding: .guess)
        let answer = makeAnswer(shortAnswer: [shortStatement], draft: [draftStatement])

        let content = AssistantPanelBuilder.build(modeState: answeringState, observations: .empty, answer: answer)

        guard case .rows(let rows) = content else {
            XCTFail("expected rows, got \(content)")
            return
        }
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(
            rows.map(\.kind),
            [.answerStatement, .draftStatement],
            "the draft row must come after the short answer row, and the two kinds must differ - a caller tells them apart by kind, never by parsing text"
        )
    }

    /// Each draft statement carries its own grounding mark, exactly as the
    /// short answer's own statements do - proved with one cited statement
    /// and one guess inside the draft, mirroring
    /// `testGuessIsMarkedAndCitationIsNotVisiblyInAnswerRows` above for the
    /// draft half. See this task's own brief, decision 3 and test 2.
    func testEachDraftStatementCarriesItsOwnGroundingMark() {
        let citedDraftStatement = AssistantAnswer.Statement(
            text: "confirmed in the draft",
            grounding: .cited(.segment(meetingID: "m1", segmentID: "s9"))
        )
        let guessDraftStatement = AssistantAnswer.Statement(
            text: "an unverified line in the draft",
            grounding: .guess
        )
        let answer = makeAnswer(shortAnswer: [], draft: [citedDraftStatement, guessDraftStatement])

        let content = AssistantPanelBuilder.build(modeState: answeringState, observations: .empty, answer: answer)

        guard case .rows(let rows) = content else {
            XCTFail("expected rows, got \(content)")
            return
        }
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(rows.allSatisfy { $0.kind == .draftStatement })

        let citedRow = rows[0]
        let guessRow = rows[1]
        XCTAssertFalse(citedRow.isGuess, "a resolved citation inside the draft must never be marked as a guess")
        XCTAssertTrue(guessRow.isGuess, "an unresolved statement inside the draft must be marked as a guess")

        XCTAssertNotEqual(citedRow.source, guessRow.source)
        XCTAssertTrue(guessRow.source.localizedCaseInsensitiveContains("guess"))
        XCTAssertFalse(citedRow.source.localizedCaseInsensitiveContains("guess"), "a citation inside the draft must never read as a guess")
    }

    /// With no draft on the answer, no draft row exists at all - absence,
    /// not an empty or disabled placeholder. See this task's own brief,
    /// decision 4 and test 3.
    func testNoDraftSectionExistsWhenTheAnswerHasNoDraft() {
        let answer = makeAnswer(shortAnswer: [AssistantAnswer.Statement(text: "short only", grounding: .guess)])
        XCTAssertNil(answer.draft)

        let content = AssistantPanelBuilder.build(modeState: answeringState, observations: .empty, answer: answer)

        guard case .rows(let rows) = content else {
            XCTFail("expected rows, got \(content)")
            return
        }
        XCTAssertEqual(rows.count, 1, "no draft on the answer means no draft row - not an empty or disabled section")
        XCTAssertTrue(rows.allSatisfy { $0.kind != .draftStatement })
    }

    // MARK: - 3. The empty state is real

    /// With the level permitting but nothing to show, the panel must
    /// produce a distinct, non-blank state - not `.rows([])`, which a view
    /// layer could easily render as an empty box indistinguishable from a
    /// bug.
    func testEmptyStateIsRealNotABlankRowList() {
        let content = AssistantPanelBuilder.build(modeState: watchingState, observations: .empty, answer: nil)

        XCTAssertEqual(content, .empty)
        XCTAssertNotEqual(content, .rows([]), "an empty state must be its own case, not an empty rows array")
        XCTAssertFalse(AssistantPanelBuilder.emptyMessage.isEmpty)
        XCTAssertFalse(AssistantPanelBuilder.emptyMessage == AssistantPanelBuilder.offMessage, "the empty message must say something different from the off message")
    }

    // MARK: - 4. off names the level as the reason, even if handed observations

    /// At `off` the panel must say so and show nothing else - even
    /// when it is handed a full house of observations and an answer, the
    /// same defensive posture `AssistantObservationsBuilder`'s own callers
    /// already have to take, per this file's own doc comment.
    func testOffNamesTheLevelAsReasonAndShowsNoObservationsEvenWhenHandedSome() {
        let topic = AssistantObservations.TopicObservation(text: "anything", source: .rollingSummary, contributingSegmentIDs: [])
        let question = AssistantObservations.QuestionObservation(segment: segmentItem())
        let contradiction = AssistantObservations.ContradictionObservation(
            recentSegment: segmentItem(),
            earlierClaimID: "c1",
            earlierClaimText: "anything else",
            earlierClaimMeetingID: "m0",
            sharedSubjectWords: []
        )
        let observations = AssistantObservations(
            topic: topic,
            unansweredQuestions: [question],
            contradictions: [contradiction]
        )
        let answer = makeAnswer(shortAnswer: [
            AssistantAnswer.Statement(text: "something", grounding: .guess)
        ])

        let content = AssistantPanelBuilder.build(modeState: offState, observations: observations, answer: answer)

        XCTAssertEqual(content, .off)
        XCTAssertFalse(AssistantPanelBuilder.offMessage.isEmpty)
        // The message names the level, not a generic "nothing here" - a
        // person reading it must understand the level is the reason.
        XCTAssertTrue(AssistantPanelBuilder.offMessage.localizedCaseInsensitiveContains("off"))
    }

    /// The same check with the level exactly at the boundary - `watching`,
    /// which does permit `.showObservations` - must show the rows, so
    /// this is not merely "any non-default level shows something", it is
    /// specifically the permission being checked.
    func testWatchingLevelDoesShowObservations() {
        let observations = AssistantObservations(
            topic: AssistantObservations.TopicObservation(text: "anything", source: .rollingSummary, contributingSegmentIDs: []),
            unansweredQuestions: [],
            contradictions: []
        )
        let content = AssistantPanelBuilder.build(modeState: watchingState, observations: observations, answer: nil)
        guard case .rows(let rows) = content else {
            XCTFail("watching permits showObservations, expected rows")
            return
        }
        XCTAssertEqual(rows.count, 1)
    }

    // MARK: - 5. AssistantModeMenuText never leaks a raw identifier

    /// See `AssistantModes.swift`, "No user-facing strings". There is no
    /// more "refused mode change" case to test here: `setLevel(_:)` always
    /// succeeds now (see `AssistantModes.swift`'s own doc comment, "Raising
    /// is explicit, taking away is not a separate mechanism") - the old
    /// `enableExtra` refusal this section used to prove was a consequence
    /// of extras that no longer exist. `AssistantAnswerBuilder.build`'s own
    /// `.notPermitted` refusal (proved below, under "The ask affordance")
    /// is the one refusal path that remains.
    func testModeMenuTextNeverLeaksARawIdentifier() {
        for level in AssistantLevel.allCases {
            XCTAssertNotEqual(AssistantModeMenuText.levelLabel(level), level.rawValue)
        }
    }

    // MARK: - 6. The panel never polls

    /// `AssistantPanelBuilder.build` is a pure function of its arguments -
    /// called twice, independently, with the same input, it must return
    /// the same value. This is what makes "never polls" true structurally:
    /// nothing inside this function can change what it returns between two
    /// calls except the arguments themselves.
    func testBuilderIsPureGivenTheSameArgumentsTwice() {
        let observations = AssistantObservations(
            topic: AssistantObservations.TopicObservation(text: "budget", source: .repeatedWords, contributingSegmentIDs: ["s1"]),
            unansweredQuestions: [AssistantObservations.QuestionObservation(segment: segmentItem())],
            contradictions: []
        )

        let first = AssistantPanelBuilder.build(modeState: answeringState, observations: observations, answer: nil)
        let second = AssistantPanelBuilder.build(modeState: answeringState, observations: observations, answer: nil)

        XCTAssertEqual(first, second)
    }

    /// Reads `AssistantPanelView.swift`'s own source and checks it for a
    /// timer or run-loop symbol - the same source-scanning technique
    /// `AssistantSessionTests.testFileNamesNoSendCapableSymbol` already
    /// uses for its own file. This proves the file defines no such
    /// mechanism today; it cannot prove one is never added later - see
    /// this file's own doc comment, "Never polls", for that limit stated
    /// plainly rather than implied.
    func testFileContainsNoPollingMechanism() throws {
        let path = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/WhisperType/AssistantPanelView.swift")
        let fullSource = try String(contentsOf: path, encoding: .utf8)

        // Doc-comment lines are excluded from the scan - this file's own
        // prose names some of these symbols to explain the rule, which
        // would fail a scan of itself and prove nothing, exactly the
        // reasoning `AssistantSessionTests.testFileNamesNoSendCapableSymbol`
        // already states for its own scan.
        let source = fullSource
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("///") }
            .joined(separator: "\n")

        let forbidden = ["Timer(", "scheduledTimer", "RunLoop", "asyncAfter", "DispatchSourceTimer", "CADisplayLink"]
        for symbol in forbidden {
            XCTAssertFalse(source.contains(symbol), "AssistantPanelView.swift must never poll - found \(symbol)")
        }
    }

    // MARK: - 7. The "ask" affordance - AssistantAskController

    /// A spy standing in for a live `AssistantSession` - records every
    /// prompt it is asked and lets a test control exactly what (and when)
    /// it answers, the same actor-fake shape `AssistantSessionTests`' own
    /// `BlockingAnsweringModel`/`FakeAnsweringModel` already use for their
    /// own single-method protocols. With no `scriptedOutcome`, `ask(_:)`
    /// parks on a continuation per question - a test releases it by name
    /// with `resolve(_:with:)`, so two questions in flight can be resolved
    /// in either order.
    private actor SpyAskingSession: AssistantAsking {
        private(set) var promptsSeen: [String] = []
        private var continuations: [String: CheckedContinuation<AssistantAnswerOutcome, Never>] = [:]
        private let scriptedOutcome: AssistantAnswerOutcome?

        init(scriptedOutcome: AssistantAnswerOutcome? = nil) {
            self.scriptedOutcome = scriptedOutcome
        }

        var callCount: Int { promptsSeen.count }

        func ask(_ question: String) async -> AssistantAnswerOutcome {
            promptsSeen.append(question)
            if let scriptedOutcome { return scriptedOutcome }
            return await withCheckedContinuation { (continuation: CheckedContinuation<AssistantAnswerOutcome, Never>) in
                continuations[question] = continuation
            }
        }

        func hasReceived(_ question: String) -> Bool {
            promptsSeen.contains(question)
        }

        func resolve(_ question: String, with outcome: AssistantAnswerOutcome) {
            continuations[question]?.resume(returning: outcome)
            continuations.removeValue(forKey: question)
        }
    }

    /// A model whose `ask` call parks on a continuation until the test
    /// explicitly releases it - mirrors `AssistantSessionTests
    /// .BlockingAnsweringModel` exactly, including the `isBlocked` flag a
    /// test polls for "the call has actually begun" rather than guessing
    /// at a sleep duration. Used only by the "observations keep updating
    /// while an answer is in flight" test below, which needs a real
    /// `AssistantSession` (not a spy) so real `addPartial` observations
    /// flow through it.
    private actor BlockingAnsweringModel: AssistantAnswering {
        private(set) var isBlocked = false
        private var waiter: CheckedContinuation<Void, Never>?

        func ask(_ prompt: String, timeout: TimeInterval) async throws -> String {
            isBlocked = true
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                waiter = continuation
            }
            isBlocked = false
            return "SHORT ANSWER:\nA short answer."
        }

        func release() {
            waiter?.resume()
            waiter = nil
        }
    }

    /// Waits (briefly, in small increments) for `condition` to become
    /// true, rather than sleeping a fixed guess - the same technique
    /// `RollingSummaryTests.waitUntil` already uses for the identical
    /// reason: proving a background `Task` this test cannot otherwise
    /// observe has actually run.
    private func waitUntil(timeout: TimeInterval = 2, _ condition: @escaping () async -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func meetingSegment(text: String = "hello", startMs: Int = 0) -> MeetingSegment {
        MeetingSegment(
            segmentID: "partial-ask-test-\(startMs)",
            meetingID: "m1",
            speakerID: "You",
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

    /// An empty question, and a whitespace-only one, must never reach the
    /// session at all - not one call with an empty string, zero calls.
    /// See this task's own brief, decision 6.
    func testEmptyOrWhitespaceQuestionIsNeverDispatched() async {
        let spy = SpyAskingSession()
        let controller = AssistantAskController(session: spy)

        await controller.ask("", modeState: answeringState)
        await controller.ask("   \n\t  ", modeState: answeringState)

        let callCount = await spy.callCount
        let state = await controller.state
        XCTAssertEqual(callCount, 0, "an empty or whitespace-only question must never reach the session")
        XCTAssertEqual(state, .idle, "no call means no spinner and no state change either")
    }

    /// A refusal reaches the panel as text a person can read, not a raw
    /// case name and not a silent no-op. See this task's own brief,
    /// decision 3.
    func testRefusalReachesThePanelAsReadableText() async {
        let spy = SpyAskingSession(scriptedOutcome: .refused(.modelTimedOut))
        let controller = AssistantAskController(session: spy)

        await controller.ask("what's next?", modeState: answeringState)
        await waitUntil {
            if case .refused = await controller.state { return true }
            return false
        }

        guard case .refused(let refusal) = await controller.state else {
            XCTFail("expected a refused state")
            return
        }
        let message = AssistantPanelBuilder.askStatusMessage(for: .refused(refusal))
        XCTAssertNotNil(message)
        XCTAssertFalse(message!.isEmpty)
        XCTAssertFalse(message!.contains("modelTimedOut"), "a refusal must never leak its raw case name to a person")
    }

    /// `AssistantModeMenuText.askRefusalMessage` names the level for
    /// `.notPermitted` - see this task's own brief, decision 3.
    func testAskRefusalMessageNamesTheLevelForNotPermitted() {
        let message = AssistantModeMenuText.askRefusalMessage(.notPermitted(.answerWhenAsked))
        XCTAssertFalse(message.isEmpty)
        XCTAssertTrue(message.contains(AssistantModeMenuText.levelLabel(.answering)))
    }

    /// "Asked, waiting" must read distinctly from "never asked" and from
    /// "answered" - a caller (or a test) must be able to tell all three
    /// apart. See this task's own brief, "the in-flight state is
    /// visible".
    func testInFlightStateIsDistinguishableFromIdleAndAnswered() async {
        let spy = SpyAskingSession()
        let controller = AssistantAskController(session: spy)

        let idle = await controller.state
        XCTAssertEqual(idle, .idle)

        await controller.ask("anything?", modeState: answeringState)
        await waitUntil { await spy.hasReceived("anything?") }
        let waiting = await controller.state
        XCTAssertEqual(waiting, .waiting)
        XCTAssertNotEqual(waiting, idle)

        let answer = makeAnswer(shortAnswer: [AssistantAnswer.Statement(text: "done", grounding: .guess)])
        await spy.resolve("anything?", with: .answer(answer))
        await waitUntil {
            if case .answered = await controller.state { return true }
            return false
        }
        let answered = await controller.state
        XCTAssertEqual(answered, .answered(answer))
        XCTAssertNotEqual(answered, waiting)
        XCTAssertNotEqual(answered, idle)
    }

    /// The test that matters most, per this task's own brief: with two
    /// questions in flight and the *first* one resolving *last*, the
    /// controller must end up showing the second one's answer and never
    /// the first's - proving the generation check, not merely asserting
    /// the happy path where replies land in the order they were asked.
    func testNewestQuestionWinsEvenWhenTheOlderOneResolvesLast() async {
        let spy = SpyAskingSession()
        let controller = AssistantAskController(session: spy)

        await controller.ask("first?", modeState: answeringState)
        await waitUntil { await spy.hasReceived("first?") }

        await controller.ask("second?", modeState: answeringState)
        await waitUntil { await spy.hasReceived("second?") }

        let firstAnswer = makeAnswer(shortAnswer: [AssistantAnswer.Statement(text: "FIRST", grounding: .guess)])
        let secondAnswer = makeAnswer(shortAnswer: [AssistantAnswer.Statement(text: "SECOND", grounding: .guess)])

        // The newer question resolves first; the older one is released
        // only afterwards, deliberately the reverse of arrival order -
        // exactly the ordering a missing generation check would get
        // wrong.
        await spy.resolve("second?", with: .answer(secondAnswer))
        await waitUntil {
            if case .answered(let a) = await controller.state { return a == secondAnswer }
            return false
        }

        await spy.resolve("first?", with: .answer(firstAnswer))
        // Give the stale reply every chance to land if nothing were
        // stopping it - this checks an absence, not a condition to poll
        // for, so a fixed pause (not `waitUntil`) is the honest tool here.
        try? await Task.sleep(nanoseconds: 200_000_000)

        let finalState = await controller.state
        XCTAssertEqual(finalState, .answered(secondAnswer), "the older question's late answer must never overwrite the newer one already shown")
    }

    func testInvalidatingPendingAskDropsItsLateAnswer() async {
        let spy = SpyAskingSession()
        let controller = AssistantAskController(session: spy)

        await controller.ask("old question", modeState: answeringState)
        await waitUntil { await spy.hasReceived("old question") }
        let waitingState = await controller.state
        XCTAssertEqual(waitingState, .waiting)

        await controller.invalidatePendingAsk()
        let idleState = await controller.state
        XCTAssertEqual(idleState, .idle)

        let lateAnswer = makeAnswer(shortAnswer: [AssistantAnswer.Statement(text: "late", grounding: .guess)])
        await spy.resolve("old question", with: .answer(lateAnswer))
        try? await Task.sleep(nanoseconds: 100_000_000)

        let finalState = await controller.state
        XCTAssertEqual(finalState, .idle, "a cancelled or replaced request must not deliver its late answer")
    }

    /// Live observations must keep updating while `ask(_:)` is genuinely
    /// still in flight - proven, not argued, with a session whose model
    /// call is parked on a `CheckedContinuation`, the fixture shape
    /// `RollingSummaryTests`, `AssistantContextTests` and
    /// `AssistantSessionTests` all already use. See this task's own
    /// brief, decision 4 and decision 5.
    func testLiveObservationsKeepUpdatingWhileAnAnswerIsInFlight() async throws {
        let suiteName = "AEDWhisper.AssistantPanelTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let blockingModel = BlockingAnsweringModel()
        let session = AssistantSession(
            modes: AssistantModePolicy(defaults: defaults),
            answerBuilder: AssistantAnswerBuilder(model: blockingModel, timeout: 30)
        )
        await session.setLevel(.answering)

        actor Recorder {
            private(set) var received: [AssistantObservations] = []
            func record(_ observations: AssistantObservations) { received.append(observations) }
        }
        let recorder = Recorder()
        await session.setOnObservationsChange { observations in
            Task { await recorder.record(observations) }
        }

        let controller = AssistantAskController(session: session)
        await controller.ask("what happened?", modeState: answeringState)
        await waitUntil { await blockingModel.isBlocked }
        let blockedAtStart = await blockingModel.isBlocked
        XCTAssertTrue(blockedAtStart, "the model call must have actually started before this test proceeds")

        // The answer is proven in flight and blocked. Live speech arriving
        // now must still update observations - if `ask(_:)` blocked the
        // window, this would hang for as long as the model stays blocked,
        // not merely run slowly.
        let start = Date()
        await session.addPartial(meetingSegment(text: "щось відбувається зараз", startMs: 0))
        await waitUntil { await recorder.received.count >= 1 }
        let elapsed = Date().timeIntervalSince(start)
        let receivedCount = await recorder.received.count

        XCTAssertGreaterThanOrEqual(receivedCount, 1, "observations must keep updating while ask(_:) is in flight")
        XCTAssertLessThan(elapsed, 1.0, "a partial arriving while ask(_:) is in flight took \(elapsed)s - it must never wait on the blocked model call")

        await blockingModel.release()
        await waitUntil {
            if case .answered = await controller.state { return true }
            return false
        }
    }

    /// With the level not permitting `.answerWhenAsked`, the panel's own
    /// disabled message names the level, and asking anyway dispatches
    /// nothing - a spy session records zero calls. See this task's own
    /// brief, decisions 2 and 6.
    func testAskDisabledMessageNamesTheLevelAndAskingAnywayDispatchesNothing() async {
        XCTAssertFalse(AssistantPanelBuilder.askDisabledMessage.isEmpty)
        XCTAssertTrue(
            AssistantPanelBuilder.askDisabledMessage.contains(AssistantModeMenuText.levelLabel(.answering)),
            "the disabled message must name the level asking actually needs"
        )

        let spy = SpyAskingSession()
        let controller = AssistantAskController(session: spy)

        await controller.ask("can you hear me?", modeState: watchingState)

        let callCount = await spy.callCount
        let state = await controller.state
        XCTAssertEqual(callCount, 0, "asking while the level does not permit it must dispatch nothing")
        XCTAssertEqual(state, .idle)
    }

    // MARK: - 8. The question text goes nowhere but the session

    /// Reads `AssistantPanelView.swift`'s own source and checks it for any
    /// of the symbols that could send the typed question somewhere else -
    /// the same list, and the same doc-comment-excluding technique,
    /// `AssistantModesTests.testFileNamesNoSendCapableSymbol` already uses
    /// for its own file. This proves the file has no direct reference to
    /// any of them today; it cannot prove one is never added later, since
    /// a caller could always pass a capable object in from outside - the
    /// same honest limit that test's own doc comment states for its own
    /// scan. See this task's own brief, decision 7.
    func testFileNamesNoSendCapableSymbol() throws {
        let path = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/WhisperType/AssistantPanelView.swift")
        let fullSource = try String(contentsOf: path, encoding: .utf8)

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
            XCTAssertFalse(source.contains(symbol), "AssistantPanelView.swift must not reference \(symbol)")
        }
    }

    // MARK: - F1 (31 October): the answer rows say which question they answer

    func testAnswerRowsCarryTheQuestionTheyAnswerAndOtherRowsDoNot() {
        let question = AssistantObservations.QuestionObservation(
            segment: segmentItem(speaker: "Alex", startMs: 65_000, text: "who owns this?", segmentID: "s2"),
            anchorSegmentID: "s2"
        )
        let observations = AssistantObservations(topic: nil, unansweredQuestions: [question], contradictions: [])
        let answer = makeAnswer(
            shortAnswer: [.init(text: "Maya owns it.", grounding: .guess)],
            draft: [.init(text: "Maya, can you confirm?", grounding: .guess)]
        )
        guard case .rows(let rows) = AssistantPanelBuilder.build(
            modeState: answeringState, observations: observations, answer: answer, question: "who owns this?"
        ) else { return XCTFail("rows expected") }
        XCTAssertEqual(rows.filter { $0.kind == .answerStatement }.map(\.question), ["who owns this?"])
        XCTAssertEqual(rows.filter { $0.kind == .draftStatement }.map(\.question), ["who owns this?"])
        XCTAssertEqual(rows.filter { $0.kind == .unansweredQuestion }.map(\.question), [nil])
        guard case .rows(let unlabelled) = AssistantPanelBuilder.build(
            modeState: answeringState, observations: observations, answer: answer
        ) else { return XCTFail("rows expected") }
        XCTAssertEqual(unlabelled.filter { $0.kind == .answerStatement }.map(\.question), [nil])
    }

    func testAQuestionRowCarriesItsGlossWhenOneIsKnown() {
        let question = AssistantObservations.QuestionObservation(
            segment: segmentItem(speaker: "Alex", startMs: 65_000, text: "who owns this?", segmentID: "s2"),
            anchorSegmentID: "s2"
        )
        let observations = AssistantObservations(topic: nil, unansweredQuestions: [question], contradictions: [])
        guard case .rows(let rows) = AssistantPanelBuilder.build(
            modeState: watchingState, observations: observations, answer: nil, glosses: ["s2": "хто за це відповідає?"]
        ) else { return XCTFail("rows expected") }
        XCTAssertEqual(rows.map(\.gloss), ["хто за це відповідає?"])
        guard case .rows(let plain) = AssistantPanelBuilder.build(modeState: watchingState, observations: observations, answer: nil)
        else { return XCTFail("rows expected") }
        XCTAssertEqual(plain.map(\.gloss), [nil])
    }
}
