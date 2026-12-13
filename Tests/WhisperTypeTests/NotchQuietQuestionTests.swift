import XCTest
@testable import AEDWhisper

/// F2 (31 October): "Під час дзвінка тримаєш кнопку диктовки і шепочеш
/// питання. Відповідь іде в стрічку, не в текст."
final class NotchQuietQuestionTests: XCTestCase {
    private func segment(_ id: String, lane: Lane, startMs: Int, endMs: Int, text: String, partial: Bool = false) -> MeetingSegment {
        MeetingSegment(
            segmentID: id, meetingID: "m", speakerID: lane == .mic ? "You" : "Speaker 1", profileID: nil,
            startMs: startMs, endMs: endMs, text: text, textEdited: nil, language: "uk",
            sttConfidence: nil, diarizationConfidence: nil, isPartial: partial, lane: lane, chunkIndex: 0
        )
    }

    func testOnlyTheOwnersSpeechInsideTheWindowCounts() {
        var question = NotchQuietQuestion(startedAtMs: 10_000)
        question.offer(segment("old", lane: .mic, startMs: 2_000, endMs: 5_000, text: "давно сказане"))
        question.offer(segment("lead", lane: .mic, startMs: 9_000, endMs: 9_800, text: "що ми"))
        question.offer(segment("guest", lane: .system, startMs: 10_100, endMs: 12_000, text: "guest talking"))
        question.offer(segment("q", lane: .mic, startMs: 10_200, endMs: 13_000, text: "домовились з Олею?"))
        question.end(atMs: 13_200)
        question.offer(segment("late", lane: .mic, startMs: 13_500, endMs: 14_000, text: "ще в хвості"))
        question.offer(segment("much later", lane: .mic, startMs: 20_000, endMs: 21_000, text: "вже інша розмова"))
        XCTAssertEqual(question.text, "що ми домовились з Олею? ще в хвості")
    }

    func testAFinalPhraseReplacesThePartialsItCovers() {
        var question = NotchQuietQuestion(startedAtMs: 0)
        question.offer(segment("p1", lane: .mic, startMs: 100, endMs: 900, text: "що ми домо", partial: true))
        question.offer(segment("p1", lane: .mic, startMs: 100, endMs: 1_400, text: "що ми домовились", partial: true))
        question.offer(segment("f1", lane: .mic, startMs: 100, endMs: 2_000, text: "Що ми домовились з Олею?"))
        question.offer(segment("p2", lane: .mic, startMs: 2_200, endMs: 2_600, text: "і коли", partial: true))
        XCTAssertEqual(question.text, "Що ми домовились з Олею? і коли")
        XCTAssertEqual(NotchQuietQuestion(startedAtMs: 0).text, "")
    }

    func testThePinnedAnswerStaysUntilUnpinnedAndBlocksAutoAsks() {
        var keeper = NotchAnswerKeeper()
        let answer = AssistantAnswer(language: .unknown, shortAnswer: [.init(text: "€4 200", grounding: .guess)], draft: nil)
        keeper.pin(question: "Що ми домовились з Олею?", answer: answer)
        XCTAssertTrue(keeper.pinned)
        XCTAssertEqual(keeper.current?.question, "Що ми домовились з Олею?")
        let question = AssistantObservations.QuestionObservation(
            segment: AssistantContext.SegmentItem(meetingID: "m", segmentID: "s1", speaker: "Оля", startMs: 0, text: "Коли?"),
            anchorSegmentID: "s1"
        )
        let seen = AssistantObservations(topic: nil, unansweredQuestions: [question], contradictions: [])
        XCTAssertNil(keeper.observe(seen, level: .answering), "no asks on his behalf while his own answer is pinned")
        XCTAssertNotNil(keeper.current, "the pinned answer survives an observation update without its anchor")
        keeper.unpin()
        XCTAssertNil(keeper.current)
        XCTAssertNotNil(keeper.observe(seen, level: .answering), "auto asks resume")
    }

    func testTheWordingFollowsTheMeetingLanguage() {
        XCTAssertEqual(NotchQuietQuestionWording.listening(nil), "слухаю питання…")
        XCTAssertEqual(NotchQuietQuestionWording.listening("en"), "listening for your question…")
        XCTAssertEqual(NotchQuietQuestionWording.nothingHeard("ru"), "вопрос не услышал")
    }
}
