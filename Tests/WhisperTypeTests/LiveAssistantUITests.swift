import AppKit
import XCTest
@testable import AEDWhisper

private actor ControlledAskingSession: AssistantAsking {
    private(set) var prompts: [String] = []
    private var continuations: [String: CheckedContinuation<AssistantAnswerOutcome, Never>] = [:]
    private let scriptedOutcome: AssistantAnswerOutcome?

    init(scriptedOutcome: AssistantAnswerOutcome? = nil) {
        self.scriptedOutcome = scriptedOutcome
    }

    func ask(_ question: String) async -> AssistantAnswerOutcome {
        prompts.append(question)
        if let scriptedOutcome { return scriptedOutcome }
        return await withCheckedContinuation { (continuation: CheckedContinuation<AssistantAnswerOutcome, Never>) in
            continuations[question] = continuation
        }
    }

    func hasPrompt(_ question: String) -> Bool {
        prompts.contains(question)
    }

    func resolve(_ question: String, with outcome: AssistantAnswerOutcome) {
        continuations.removeValue(forKey: question)?.resume(returning: outcome)
    }
}

@MainActor
final class LiveAssistantUITests: XCTestCase {

    private let answeringState = AssistantModeState(level: .answering)

    func testConstructingTheOffPanelHasAValidViewHierarchy() {
        let panel = AssistantPanelView(frame: NSRect(x: 0, y: 0, width: 420, height: 220))
        panel.layoutSubtreeIfNeeded()
        XCTAssertEqual(panel.content, .off)
        XCTAssertFalse(panel.previewBodyStack.arrangedSubviews.isEmpty)
        XCTAssertTrue(panel.previewBodyStack.arrangedSubviews.allSatisfy { $0.superview != nil })
    }

    private func observations(count: Int) -> AssistantObservations {
        let questions = (0..<count).map { index in
            AssistantObservations.QuestionObservation(
                segment: AssistantContext.SegmentItem(
                    meetingID: "preview-meeting",
                    segmentID: "preview-\(index)",
                    speaker: "You",
                    startMs: index * 1_000,
                    text: "Question \(index): what should we do next?"
                ),
                anchorSegmentID: "preview-\(index)"
            )
        }
        return AssistantObservations(topic: nil, unansweredQuestions: questions, contradictions: [])
    }

    private func waitUntil(timeout: TimeInterval = 1, _ condition: @escaping () async -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func testPreviewBuildsLiveWindowWithoutMeetingLifecycleAndKeepsControlsReachable() throws {
        let controller = LiveMeetingWindowController()
        controller.buildPanel()
        let window = try XCTUnwrap(controller.panel)
        defer { window.close() }

        let contentView = try XCTUnwrap(window.contentView)
        contentView.layoutSubtreeIfNeeded()
        let measured = contentView.fittingSize
        XCTAssertGreaterThanOrEqual(window.minSize.width, measured.width)
        XCTAssertGreaterThanOrEqual(window.minSize.height, measured.height)

        let longAnswer = AssistantAnswer(
            language: .unknown,
            shortAnswer: [
                AssistantAnswer.Statement(
                    text: String(repeating: "This answer remains readable inside the bounded assistant area. ", count: 12),
                    grounding: .guess
                )
            ],
            draft: nil
        )
        controller.updateAssistantPreview(
            modeState: answeringState,
            observations: observations(count: 20),
            answer: longAnswer
        )
        contentView.layoutSubtreeIfNeeded()

        let assistant = try XCTUnwrap(controller.previewAssistantPanel)
        assistant.layoutSubtreeIfNeeded()
        XCTAssertTrue(assistant.previewBodyScrollView.hasVerticalScroller)
        XCTAssertTrue(assistant.previewBodyStack.isFlipped, "A new answer must begin at its first line, not its tail")
        XCTAssertGreaterThan(
            assistant.previewBodyStack.fittingSize.height,
            assistant.previewBodyScrollView.contentView.bounds.height,
            "long assistant content must overflow into its bounded scroll area"
        )

        let questionRect = assistant.previewQuestionField.convert(assistant.previewQuestionField.bounds, to: contentView)
        XCTAssertGreaterThanOrEqual(questionRect.minY, 0)
        XCTAssertLessThanOrEqual(questionRect.maxY, contentView.bounds.height)
        let stopButton = try XCTUnwrap(controller.previewStopButton)
        let stopRect = stopButton.convert(stopButton.bounds, to: contentView)
        XCTAssertLessThanOrEqual(stopRect.maxY, contentView.bounds.height)
        XCTAssertNotNil(assistant.previewSendButton.image)
        XCTAssertNotNil(assistant.previewCancelButton.image)
        XCTAssertEqual(assistant.previewSendButton.toolTip, "Send question")
        XCTAssertEqual(assistant.previewCancelButton.toolTip, "Cancel answer")
    }

    func testStopButtonInvokesTheInjectedRootAction() throws {
        let controller = LiveMeetingWindowController()
        var stopCount = 0
        controller.onStopMeeting = { stopCount += 1 }
        controller.buildPanel()
        let stopButton = try XCTUnwrap(controller.previewStopButton)

        XCTAssertTrue(stopButton.isEnabled)
        stopButton.performClick(nil)
        XCTAssertEqual(stopCount, 1)
    }

    func testRefusalKeepsQuestionDraftForRetry() async {
        let session = ControlledAskingSession(scriptedOutcome: .refused(.modelCallFailed))
        let controller = AssistantAskController(session: session)
        let panel = AssistantPanelView(frame: NSRect(x: 0, y: 0, width: 420, height: 220))
        panel.configureAskForTesting(controller: controller)
        panel.update(modeState: answeringState, observations: .empty)
        await Task.yield()

        panel.previewSetQuestion("retry this question")
        panel.previewSubmitQuestion()
        await waitUntil { controller.state == .refused(.modelCallFailed) }

        XCTAssertEqual(panel.previewQuestionField.stringValue, "retry this question")
        XCTAssertTrue(panel.previewSendButton.isEnabled)
        XCTAssertFalse(panel.previewCancelButton.isEnabled)
    }

    func testCancelKeepsQuestionDraftAndFencesLateAnswer() async {
        let session = ControlledAskingSession()
        let controller = AssistantAskController(session: session)
        let panel = AssistantPanelView(frame: NSRect(x: 0, y: 0, width: 420, height: 220))
        panel.configureAskForTesting(controller: controller)
        panel.update(modeState: answeringState, observations: .empty)
        await Task.yield()

        panel.previewSetQuestion("keep this draft")
        panel.previewSubmitQuestion()
        await waitUntil { await session.hasPrompt("keep this draft") }
        await waitUntil { panel.previewCancelButton.isEnabled }

        panel.previewCancelQuestion()
        XCTAssertEqual(panel.previewQuestionField.stringValue, "keep this draft")
        XCTAssertFalse(panel.previewCancelButton.isEnabled)

        let lateAnswer = AssistantAnswer(
            language: .unknown,
            shortAnswer: [AssistantAnswer.Statement(text: "late", grounding: .guess)],
            draft: nil
        )
        await session.resolve("keep this draft", with: .answer(lateAnswer))
        try? await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(panel.content, .empty, "cancelling must keep a late answer out of the panel")
        XCTAssertEqual(panel.previewQuestionField.stringValue, "keep this draft")
    }
}
