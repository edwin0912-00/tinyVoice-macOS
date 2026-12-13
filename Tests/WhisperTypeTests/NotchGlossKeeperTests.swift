import XCTest
@testable import AEDWhisper

/// F6 (31 October): "Гість питає англійською: другий рядок дає суть
/// питання українською."
final class NotchGlossKeeperTests: XCTestCase {
    private func question(_ text: String, anchor: String) -> AssistantObservations.QuestionObservation {
        AssistantObservations.QuestionObservation(
            segment: AssistantContext.SegmentItem(meetingID: "m1", segmentID: anchor, speaker: "Guest", startMs: 1_000, text: text),
            anchorSegmentID: anchor
        )
    }

    private func observations(_ questions: [AssistantObservations.QuestionObservation]) -> AssistantObservations {
        AssistantObservations(topic: nil, unansweredQuestions: questions, contradictions: [])
    }

    func testTheTargetFollowsTheMeetingLanguageAndDefaultsToUkrainian() {
        XCTAssertEqual(NotchGlossKeeper.target(meetingLanguageCode: nil), "uk")
        XCTAssertEqual(NotchGlossKeeper.target(meetingLanguageCode: "uk"), "uk")
        XCTAssertEqual(NotchGlossKeeper.target(meetingLanguageCode: "ru"), "ru")
        XCTAssertEqual(NotchGlossKeeper.target(meetingLanguageCode: "en"), "en")
    }

    func testOnlyTheOtherScriptNeedsAGloss() {
        XCTAssertTrue(NotchGlossKeeper.needsGloss("How much did the redesign cost?", target: "uk"))
        XCTAssertFalse(NotchGlossKeeper.needsGloss("Скільки коштував редизайн?", target: "uk"))
        XCTAssertFalse(NotchGlossKeeper.needsGloss("Сколько стоил редизайн?", target: "uk"))
        XCTAssertFalse(NotchGlossKeeper.needsGloss("...?", target: "uk"))
        XCTAssertTrue(NotchGlossKeeper.needsGloss("Скільки коштував редизайн?", target: "en"))
        XCTAssertFalse(NotchGlossKeeper.needsGloss("How much?", target: "en"))
    }

    func testTheNewestForeignQuestionIsTranslatedOnceAndTheGlossLeavesWithIt() {
        var keeper = NotchGlossKeeper()
        let seen = observations([
            question("Скільки коштував редизайн?", anchor: "s1"),
            question("When do we launch?", anchor: "s2"),
            question("Who writes the copy?", anchor: "s3"),
        ])
        let request = keeper.observe(seen, level: .watching, target: "uk")
        XCTAssertEqual(request, NotchGlossKeeper.Request(anchor: "s3", text: "Who writes the copy?", target: "uk"))
        XCTAssertNil(keeper.observe(seen, level: .watching, target: "uk"), "one translation in flight")
        keeper.record("Хто пише копі?", for: request!, stillOnCall: seen)
        XCTAssertEqual(keeper.glosses, ["s3": "Хто пише копі?"])
        let next = keeper.observe(seen, level: .watching, target: "uk")
        XCTAssertEqual(next?.anchor, "s2", "the older foreign question is next; the Ukrainian one never")
        keeper.record("  ", for: next!, stillOnCall: seen)
        XCTAssertEqual(keeper.glosses.count, 1, "an empty answer stores nothing")
        XCTAssertNil(keeper.observe(seen, level: .watching, target: "uk"), "s2 is not retried")
        _ = keeper.observe(observations([question("Скільки?", anchor: "s1")]), level: .watching, target: "uk")
        XCTAssertEqual(keeper.glosses, [:], "the question left the call, so did its gloss")
    }

    func testNothingBelowWatchingAndThePromptNamesTheLanguage() {
        var keeper = NotchGlossKeeper()
        let seen = observations([question("When do we launch?", anchor: "s2")])
        XCTAssertNil(keeper.observe(seen, level: .off, target: "uk"))
        let request = keeper.observe(seen, level: .answering, target: "uk")!
        let prompt = NotchGlossKeeper.prompt(for: request)
        XCTAssertTrue(prompt.contains("into Ukrainian"))
        XCTAssertTrue(prompt.hasSuffix("When do we launch?"))
        keeper.reset()
        XCTAssertNotNil(keeper.observe(seen, level: .watching, target: "uk"), "a new meeting asks afresh")
    }
}
