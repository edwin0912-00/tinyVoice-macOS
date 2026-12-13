import XCTest
@testable import AEDWhisper

/// The view itself, not the builder: `AssistantPanelTests` proves what
/// content the builder produces, and nothing proved the view could be
/// constructed. It could not - `init(frame:)` rendered `.empty` and
/// activated a width constraint on a label that was not yet in any view,
/// which throws `NSInternalInconsistencyException`, which the process
/// cannot catch. Every meeting start from build 153 to 179 died there
/// (`LiveMeetingWindowController.buildPanel` constructs one), seven crash
/// reports between 4 and 8 September, and the suite stayed green. An
/// exception here still cannot be caught: the whole test process dies,
/// which is the loud failure this file exists to make.
@MainActor
final class AssistantPanelViewTests: XCTestCase {

    func testTheViewCanBeConstructedAtAll() {
        let view = AssistantPanelView()

        // The audit branch made a fresh panel start as `.off`: nothing is
        // analysed until a session configures it. Either way it is a
        // message label - the construction path that used to crash.
        XCTAssertEqual(view.content, .off, "a fresh panel shows the off message until a session arrives")
        XCTAssertEqual(view.arrangedSubviews.count, 3, "heading, body, ask field")
    }

    func testEveryContentStateRendersWithoutAWindow() {
        let view = AssistantPanelView()
        let empty = AssistantObservations(topic: nil, unansweredQuestions: [], contradictions: [])

        view.update(modeState: .offDefault, observations: empty)
        XCTAssertEqual(view.content, .off)

        view.update(modeState: AssistantModeState(level: .answering), observations: empty)
        XCTAssertEqual(view.content, .empty)

        let topic = AssistantObservations.TopicObservation(
            text: "the launch", source: .rollingSummary, contributingSegmentIDs: []
        )
        view.update(
            modeState: AssistantModeState(level: .answering),
            observations: AssistantObservations(topic: topic, unansweredQuestions: [], contradictions: [])
        )
        guard case .rows(let rows) = view.content else {
            return XCTFail("expected rows, got \(view.content)")
        }
        XCTAssertEqual(rows.count, 1)

        // Back to a message after rows: the message path again, on a body
        // stack that has had children removed - the same path the crash took.
        view.update(modeState: .offDefault, observations: empty)
        XCTAssertEqual(view.content, .off)
    }
}
