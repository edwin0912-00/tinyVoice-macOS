import XCTest
@testable import AEDWhisper

/// F1 (31 October): a question asked on the call is answered from the
/// owner's notes, meetings and files without him typing it, once per
/// question, and the answer leaves with the question.
final class NotchAnswerKeeperTests: XCTestCase {
    private func question(_ text: String, anchor: String) -> AssistantObservations.QuestionObservation {
        AssistantObservations.QuestionObservation(
            segment: AssistantContext.SegmentItem(meetingID: "m1", segmentID: anchor, speaker: "Оля", startMs: 1_000, text: text),
            anchorSegmentID: anchor
        )
    }

    private func observations(_ questions: [AssistantObservations.QuestionObservation]) -> AssistantObservations {
        AssistantObservations(topic: nil, unansweredQuestions: questions, contradictions: [])
    }

    private let answer = AssistantAnswer(language: .unknown, shortAnswer: [.init(text: "€4 200", grounding: .guess)], draft: nil)

    func testANewQuestionIsAskedOnceAndItsAnswerIsHeld() {
        var keeper = NotchAnswerKeeper()
        let first = observations([question("Скільки коштував редизайн?", anchor: "s1")])
        let request = keeper.observe(first, level: .answering)
        XCTAssertEqual(request, NotchAnswerKeeper.Request(anchor: "s1", question: "Скільки коштував редизайн?"))
        XCTAssertNil(keeper.observe(first, level: .answering), "the same question is not asked twice")
        keeper.record(.answer(answer), for: request!, stillOnCall: first)
        XCTAssertEqual(keeper.current?.question, "Скільки коштував редизайн?")
        XCTAssertEqual(keeper.current?.answer, answer)
        XCTAssertNil(keeper.inFlight)
        XCTAssertNil(keeper.observe(first, level: .answering), "answered: nothing more to ask")
    }

    func testNothingIsAskedBelowTheAnsweringLevel() {
        var keeper = NotchAnswerKeeper()
        let seen = observations([question("Коли запуск?", anchor: "s1")])
        XCTAssertNil(keeper.observe(seen, level: .watching))
        XCTAssertNil(keeper.observe(seen, level: .off))
        XCTAssertNotNil(keeper.observe(seen, level: .answering), "the same question is still unasked")
    }

    func testTheAnswerLeavesWithItsQuestion() {
        var keeper = NotchAnswerKeeper()
        let seen = observations([question("Коли запуск?", anchor: "s1")])
        let request = keeper.observe(seen, level: .answering)!
        keeper.record(.answer(answer), for: request, stillOnCall: seen)
        XCTAssertNotNil(keeper.current)
        _ = keeper.observe(observations([]), level: .answering)
        XCTAssertNil(keeper.current, "the question left the call, so did the answer")
    }

    func testOneAskInFlightAndTheNewestQuestionNext() {
        var keeper = NotchAnswerKeeper()
        let one = observations([question("Перше?", anchor: "s1")])
        let first = keeper.observe(one, level: .answering)!
        let two = observations([question("Перше?", anchor: "s1"), question("Друге?", anchor: "s2"), question("Третє?", anchor: "s3")])
        XCTAssertNil(keeper.observe(two, level: .answering), "one ask at a time")
        keeper.record(.answer(answer), for: first, stillOnCall: two)
        XCTAssertEqual(keeper.current?.anchor, "s1")
        let next = keeper.observe(two, level: .answering)
        XCTAssertEqual(next?.anchor, "s3", "the newest unasked question goes next")
        keeper.record(.answer(answer), for: next!, stillOnCall: two)
        XCTAssertEqual(keeper.current?.anchor, "s3", "the newer answer replaces the older one")
    }

    func testARefusalHoldsNothingAndIsNotRetried() {
        var keeper = NotchAnswerKeeper()
        let seen = observations([question("Коли запуск?", anchor: "s1")])
        let request = keeper.observe(seen, level: .answering)!
        keeper.record(.refused(.modelTimedOut), for: request, stillOnCall: seen)
        XCTAssertNil(keeper.current)
        XCTAssertNil(keeper.inFlight)
        XCTAssertNil(keeper.observe(seen, level: .answering), "no retry loop on a refusal")
    }

    func testAnAnswerForAQuestionThatAlreadyLeftIsDropped() {
        var keeper = NotchAnswerKeeper()
        let seen = observations([question("Коли запуск?", anchor: "s1")])
        let request = keeper.observe(seen, level: .answering)!
        keeper.record(.answer(answer), for: request, stillOnCall: observations([]))
        XCTAssertNil(keeper.current)
    }

    func testResetForgetsEverything() {
        var keeper = NotchAnswerKeeper()
        let seen = observations([question("Коли запуск?", anchor: "s1")])
        let request = keeper.observe(seen, level: .answering)!
        keeper.record(.answer(answer), for: request, stillOnCall: seen)
        keeper.reset()
        XCTAssertNil(keeper.current)
        XCTAssertNotNil(keeper.observe(seen, level: .answering), "a new meeting asks afresh")
    }
}
