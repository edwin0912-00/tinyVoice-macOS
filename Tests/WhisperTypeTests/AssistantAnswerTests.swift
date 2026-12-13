import XCTest
@testable import AEDWhisper

/// `AssistantAnswer` / `AssistantAnswerBuilder`: C3's answer half. Every
/// test here hands the builder a fake model - nothing in this file ever
/// reaches Ollama, and every `AssistantContext` fixture is built directly
/// from its own memberwise initializers rather than through
/// `AssistantContextBuilder`, since what matters here is what this file
/// does with a bundle, not how C1 assembled one.
final class AssistantAnswerTests: XCTestCase {

    // MARK: - Fakes

    /// Hands back pre-scripted replies in order, one per call, and
    /// remembers every prompt (and timeout) it was asked with - the same
    /// shape `RollingSummaryTests.FakeRollingSummaryModel` already uses for
    /// `RollingSummaryProposing`.
    private actor FakeAnsweringModel: AssistantAnswering {
        private var responses: [String]
        private(set) var promptsSeen: [String] = []
        private(set) var timeoutsSeen: [TimeInterval] = []

        init(responses: [String] = []) {
            self.responses = responses
        }

        func ask(_ prompt: String, timeout: TimeInterval) async throws -> String {
            promptsSeen.append(prompt)
            timeoutsSeen.append(timeout)
            guard !responses.isEmpty else { return "SHORT ANSWER:\nA short answer." }
            return responses.removeFirst()
        }
    }

    /// A model whose `ask` call parks on a continuation that is never
    /// resumed by the test - the only way to prove, rather than argue,
    /// that a hung model cannot hang `build()`. Mirrors
    /// `RollingSummaryTests.BlockingModel` and `AssistantContextTests
    /// .BlockingRetriever` exactly.
    private actor BlockingAnsweringModel: AssistantAnswering {
        private(set) var promptsSeen: [String] = []
        private var waiter: CheckedContinuation<String, Error>?

        func ask(_ prompt: String, timeout: TimeInterval) async throws -> String {
            promptsSeen.append(prompt)
            return try await withCheckedThrowingContinuation { continuation in
                waiter = continuation
            }
        }

        /// Not needed to prove the timeout property (the test asserts
        /// `build()` returned without this ever resolving), but releasing
        /// it once the assertions are done lets the parked continuation
        /// resolve instead of leaking - tidiness, not part of the proof.
        func release() {
            waiter?.resume(returning: "SHORT ANSWER:\nToo late.")
            waiter = nil
        }
    }

    // MARK: - Fixtures

    /// A minimal bundle with exactly one real, citable item per section -
    /// one segment, one task, one claim, one document chunk - so a test can
    /// address "the only claim" as `[c1]` etc. without needing to know how
    /// `AssistantAnswerBuilder.buildCitableIndex` numbers things beyond
    /// "first item in a section is 1".
    private func contextWithOneOfEach(
        claimID: String = "claim-real",
        taskID: String = "task-real",
        documentTitle: String = "Runbook",
        chunkOrdinal: Int = 3
    ) -> AssistantContext {
        let segmentItem = AssistantContext.SegmentItem(
            meetingID: "m1", segmentID: "m1-mic-0000", speaker: "You", startMs: 0, text: "We discussed the rollout."
        )
        let taskItem = AssistantContext.TaskItem(
            text: "Alex to send the invite", taskID: taskID, ownerPersonID: nil, sourceClaimID: nil, sourceSegmentIDs: []
        )
        let claimItem = AssistantContext.ClaimItem(
            text: "The deploy moved to Friday", claimID: claimID, segmentIDs: ["m1-mic-0000"],
            meetingID: "m1", speaker: "You", score: 1.0
        )
        let chunkItem = AssistantContext.DocumentChunkItem(
            text: "Roll back by restarting the service.", documentTitle: documentTitle, chunkOrdinal: chunkOrdinal, score: 1.0
        )
        return AssistantContext(
            pinnedNote: nil,
            recentSegments: AssistantContext.Section(items: [segmentItem], droppedCount: 0),
            rollingSummary: nil,
            openTasks: AssistantContext.Section(items: [taskItem], droppedCount: 0),
            retrievedClaims: AssistantContext.Section(items: [claimItem], droppedCount: 0),
            retrievedDocumentChunks: AssistantContext.Section(items: [chunkItem], droppedCount: 0),
            personInView: nil,
            projectInView: nil,
            retrievalUnavailableReason: nil
        )
    }

    private let emptyContext = AssistantContext(
        pinnedNote: nil, recentSegments: .empty, rollingSummary: nil, openTasks: .empty,
        retrievedClaims: .empty, retrievedDocumentChunks: .empty,
        personInView: nil, projectInView: nil, retrievalUnavailableReason: nil
    )

    /// Every field of `answer`, recursively, as text - the "whole rendered
    /// value" `testFabricatedCitationBecomesGuessAndIDNeverAppears` and
    /// `testNoEmDashSurvivesAnywhereInTheAnswer` both search, rather than
    /// checking only the one field a value would have landed in if it had
    /// resolved or if a dash had not been folded.
    private func dump(_ answer: AssistantAnswer) -> String {
        String(describing: answer)
    }

    // MARK: - 1. A fabricated citation becomes a guess, and the fake id appears nowhere

    func testFabricatedCitationBecomesGuessAndIDNeverAppears() async throws {
        let context = contextWithOneOfEach(claimID: "claim-real")
        let model = FakeAnsweringModel(responses: [
            "SHORT ANSWER:\nThe deploy moved to Friday. [c99]"
        ])
        let builder = AssistantAnswerBuilder(model: model)

        let outcome = await builder.build(
            question: "What changed about the deploy?",
            context: context, recentSegments: [], rollingSummary: nil,
            modes: AssistantModeState(level: .answering)
        )

        guard case .answer(let answer) = outcome else {
            return XCTFail("expected an answer, got \(outcome)")
        }
        let statement = try XCTUnwrap(answer.shortAnswer.first)
        XCTAssertEqual(statement.grounding, .guess, "an id not present in the bundle must never earn a citation")
        XCTAssertEqual(statement.text, "The deploy moved to Friday.", "the bracket itself must be stripped even when it does not resolve")

        let rendered = dump(answer)
        XCTAssertFalse(rendered.contains("c99"), "a fabricated id must appear nowhere in the built value, got: \(rendered)")
        XCTAssertFalse(rendered.contains("[c99]"), "not even inside a text field, got: \(rendered)")
    }

    // MARK: - 2. A real citation resolves to the bundle item's own provenance

    func testRealCitationResolvesToTheBundleItemsOwnProvenance() async throws {
        let context = contextWithOneOfEach(claimID: "claim-from-the-bundle")
        let model = FakeAnsweringModel(responses: [
            "SHORT ANSWER:\nThe deploy moved to Friday. [c1]"
        ])
        let builder = AssistantAnswerBuilder(model: model)

        let outcome = await builder.build(
            question: "What changed about the deploy?",
            context: context, recentSegments: [], rollingSummary: nil,
            modes: AssistantModeState(level: .answering)
        )

        guard case .answer(let answer) = outcome else {
            return XCTFail("expected an answer, got \(outcome)")
        }
        let statement = try XCTUnwrap(answer.shortAnswer.first)
        XCTAssertEqual(
            statement.grounding,
            .cited(.claim(claimID: "claim-from-the-bundle", segmentIDs: ["m1-mic-0000"])),
            "the resolved citation must match the claim item's own provenance exactly"
        )
        XCTAssertEqual(statement.text, "The deploy moved to Friday.")
    }

    // MARK: - 3. Default is guess

    func testReplyWithNoTagsAtAllProducesOnlyGuesses() async throws {
        let context = contextWithOneOfEach()
        let model = FakeAnsweringModel(responses: [
            "SHORT ANSWER:\nThe rollout is on track.\nNo blockers were raised."
        ])
        let builder = AssistantAnswerBuilder(model: model)

        let outcome = await builder.build(
            question: "How is the rollout going?",
            context: context, recentSegments: [], rollingSummary: nil,
            modes: AssistantModeState(level: .answering)
        )

        guard case .answer(let answer) = outcome else {
            return XCTFail("expected an answer, got \(outcome)")
        }
        XCTAssertEqual(answer.shortAnswer.count, 2)
        for statement in answer.shortAnswer {
            XCTAssertEqual(statement.grounding, .guess, "an untagged statement must never be invented a citation")
        }
    }

    // MARK: - 4. A mixed reply splits correctly

    func testMixedReplySplitsCitedAndGuessedStatementsCorrectly() async throws {
        let context = contextWithOneOfEach(claimID: "claim-mixed", taskID: "task-mixed")
        let model = FakeAnsweringModel(responses: [
            """
            SHORT ANSWER:
            Alex owns the migration. [t1]
            This is my own inference with no support.
            The deploy moved to Friday. [c1]
            Someone mentioned a budget change. [c404]
            """
        ])
        let builder = AssistantAnswerBuilder(model: model)

        let outcome = await builder.build(
            question: "Summarize the open items.",
            context: context, recentSegments: [], rollingSummary: nil,
            modes: AssistantModeState(level: .answering)
        )

        guard case .answer(let answer) = outcome else {
            return XCTFail("expected an answer, got \(outcome)")
        }
        XCTAssertEqual(answer.shortAnswer.count, 4)

        XCTAssertEqual(answer.shortAnswer[0].text, "Alex owns the migration.")
        XCTAssertEqual(answer.shortAnswer[0].grounding, .cited(.task(taskID: "task-mixed")))

        XCTAssertEqual(answer.shortAnswer[1].text, "This is my own inference with no support.")
        XCTAssertEqual(answer.shortAnswer[1].grounding, .guess)

        XCTAssertEqual(answer.shortAnswer[2].text, "The deploy moved to Friday.")
        XCTAssertEqual(answer.shortAnswer[2].grounding, .cited(.claim(claimID: "claim-mixed", segmentIDs: ["m1-mic-0000"])))

        XCTAssertEqual(answer.shortAnswer[3].text, "Someone mentioned a budget change.")
        XCTAssertEqual(answer.shortAnswer[3].grounding, .guess, "an unresolved tag (c404 was never listed) must fall back to a guess")
    }

    // MARK: - 5. Modes refuse cleanly

    func testAnswerWhenAskedNotPermittedRefusesWithoutCallingTheModel() async throws {
        let model = FakeAnsweringModel()
        let builder = AssistantAnswerBuilder(model: model)

        let outcome = await builder.build(
            question: "Anything?",
            context: emptyContext, recentSegments: [], rollingSummary: nil,
            modes: .offDefault
        )

        XCTAssertEqual(outcome, .refused(.notPermitted(.answerWhenAsked)))
        let prompts = await model.promptsSeen
        XCTAssertTrue(prompts.isEmpty, "a refused request must never even reach the model")
    }

    /// Under the old ladder, `assist` permitted asking without permitting
    /// `writeDraft` - that needed the separate `draft` extra, and a test
    /// used to build exactly that combination by hand. With the extras
    /// gone, `answering` permits both together, always: `AssistantModeState
    /// .permits(_:)` maps both `.answerWhenAsked` and `.writeDraft` to the
    /// same threshold now, so there is no `AssistantModeState` a caller
    /// could construct where one is true and the other is false. `watching`
    /// is the only level below `answering`, and it refuses asking
    /// altogether (see `testWatchingRefusesAskingEntirelyRatherThanAnsweringWithoutADraft`
    /// below) - there is no level left where a question could be answered
    /// but a draft could not.
    func testAnsweringAlwaysPermitsTheDraftTogetherWithTheShortAnswer() async throws {
        let context = contextWithOneOfEach()
        let model = FakeAnsweringModel(responses: [
            """
            SHORT ANSWER:
            The rollout is on track.

            DRAFT:
            A longer version of the same answer, with more detail.
            """
        ])
        let builder = AssistantAnswerBuilder(model: model)

        let outcome = await builder.build(
            question: "How is the rollout going?",
            context: context, recentSegments: [], rollingSummary: nil,
            modes: AssistantModeState(level: .answering)
        )

        guard case .answer(let answer) = outcome else {
            return XCTFail("expected an answer, got \(outcome)")
        }
        XCTAssertFalse(answer.shortAnswer.isEmpty, "the short answer must still be produced")
        XCTAssertNotNil(answer.draft, "answering must always permit the draft alongside the short answer - there is no longer a level that permits one without the other")
    }

    /// The mirror case: at `watching`, asking is refused wholesale, before
    /// `writeDraft` is ever even consulted - proving the coupling above is
    /// not a coincidence of `answering` always saying yes to both, but a
    /// consequence of there being no level in between.
    func testWatchingRefusesAskingEntirelyRatherThanAnsweringWithoutADraft() async throws {
        let context = contextWithOneOfEach()
        let model = FakeAnsweringModel()
        let builder = AssistantAnswerBuilder(model: model)

        let outcome = await builder.build(
            question: "How is the rollout going?",
            context: context, recentSegments: [], rollingSummary: nil,
            modes: AssistantModeState(level: .watching)
        )

        XCTAssertEqual(outcome, .refused(.notPermitted(.answerWhenAsked)))
        let prompts = await model.promptsSeen
        XCTAssertTrue(prompts.isEmpty, "watching must never reach the model to ask a question at all")
    }

    // MARK: - 6. No em dash survives

    func testNoEmDashSurvivesAnywhereInTheAnswer() async throws {
        let context = contextWithOneOfEach()
        let model = FakeAnsweringModel(responses: [
            "SHORT ANSWER:\nThe deploy — originally Thursday — moved to Friday.\nThe team said “great — let's go”."
        ])
        let builder = AssistantAnswerBuilder(model: model)

        let outcome = await builder.build(
            question: "What changed?",
            context: context, recentSegments: [], rollingSummary: nil,
            modes: AssistantModeState(level: .answering)
        )

        guard case .answer(let answer) = outcome else {
            return XCTFail("expected an answer, got \(outcome)")
        }
        let rendered = dump(answer)
        for dash in ["—", "–", "‒", "―", "−"] {
            XCTAssertFalse(rendered.contains(dash), "no long dash may survive into an AssistantAnswer, found \(dash) in: \(rendered)")
        }
    }

    // MARK: - 7. Nothing can send

    /// This reads `AssistantAnswer.swift` from disk and checks that none of
    /// the symbols capable of putting text or data outside this file
    /// appear in its source - the identical proof, and the identical
    /// honesty about its own limit, that `AssistantModesTests
    /// .testFileNamesNoSendCapableSymbol` already states for
    /// `AssistantModes.swift`. Stated again here: this proves the file has
    /// no *direct reference* to any of them. It cannot prove anything about
    /// a type this file might one day be handed by a caller and could call
    /// itself - that is a limit of what a source-text scan can show, not a
    /// gap this test is pretending to close.
    func testFileNamesNoSendCapableSymbol() throws {
        let path = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/WhisperType/AssistantAnswer.swift")
        let fullSource = try String(contentsOf: path, encoding: .utf8)

        // This file's own doc comment names every one of these symbols on
        // purpose, to explain the rule - scanning that prose back against
        // itself would fail regardless of what the code does, and prove
        // nothing. Only code lines are checked; `///` doc-comment lines
        // are excluded from the scan.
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
            XCTAssertFalse(source.contains(symbol), "AssistantAnswer.swift must not reference \(symbol)")
        }
    }

    // MARK: - 8. A hung model does not hang the caller

    func testHungModelDoesNotHangBuildAndRecordsTimeout() async throws {
        let context = contextWithOneOfEach()
        let model = BlockingAnsweringModel()
        let timeout: TimeInterval = 0.3
        let builder = AssistantAnswerBuilder(model: model, timeout: timeout)

        let start = Date()
        let outcome = await builder.build(
            question: "Anything new?",
            context: context, recentSegments: [], rollingSummary: nil,
            modes: AssistantModeState(level: .answering)
        )
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertLessThan(elapsed, timeout + 2.0, "a hung model must not hang build() well past its own timeout, took \(elapsed)s")
        XCTAssertEqual(outcome, .refused(.modelTimedOut))

        let prompts = await model.promptsSeen
        XCTAssertEqual(prompts.count, 1, "the model must actually have been called before it hung")

        await model.release()
    }
}
