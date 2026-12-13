import AppKit
import XCTest
@testable import AEDWhisper

/// F5 (31 October): "Конспект готовий: 3 задачі, 2 відкритих. Клік відкриває
/// конспект" - one line under the notch when the summary lands.
final class NotchCardTests: XCTestCase {
    func testTheSlavicPluralsAndTheEnglishOnes() {
        let cases: [(Int, String)] = [(0, "0 задач"), (1, "1 задача"), (2, "2 задачі"), (4, "4 задачі"), (5, "5 задач"),
                                      (11, "11 задач"), (14, "14 задач"), (21, "21 задача"), (22, "22 задачі"), (25, "25 задач")]
        for (n, expected) in cases {
            XCTAssertEqual(NotchCardWording.count(n, "задача", "задачі", "задач"), expected)
        }
        XCTAssertEqual(NotchCardWording.countEnglish(1, "task"), "1 task")
        XCTAssertEqual(NotchCardWording.countEnglish(0, "open question"), "0 open questions")
    }

    func testTheLinesFollowTheMeetingLanguage() {
        let ukrainian = NotchCardWording.lines(for: NotchCard(meetingID: "m", tasks: 3, openQuestions: 2, language: .ukrainian))
        XCTAssertEqual(ukrainian.primary, "Конспект готовий: 3 задачі · 2 відкриті питання")
        XCTAssertEqual(ukrainian.secondary, "клік відкриває конспект")
        let english = NotchCardWording.lines(for: NotchCard(meetingID: "m", tasks: 1, openQuestions: 0, language: .unknown))
        XCTAssertEqual(english.primary, "Summary ready: 1 task · 0 open questions")
        XCTAssertEqual(english.secondary, "click to open it")
        let russian = NotchCardWording.lines(for: NotchCard(meetingID: "m", tasks: 5, openQuestions: 1, language: .russian))
        XCTAssertEqual(russian.primary, "Конспект готов: 5 задач · 1 открытый вопрос")
    }

    @MainActor
    func testTheDrawnCardSaysWhatLandedAndAClickOpensTheMeeting() throws {
        let controller = NotchAssistantPanelController()
        var opened: [String] = []
        controller.onCardOpened = { opened.append($0) }
        let card = NotchCard(meetingID: "meeting-2026-10-31-010203", tasks: 3, openQuestions: 2, language: .ukrainian)
        controller.present(.card(card))
        defer { controller.present(.hidden) }
        let view = try XCTUnwrap(controller.contentViewForTesting)
        let texts = Self.textFields(in: view).map { field -> String in
            field.attributedStringValue.string.isEmpty ? field.stringValue : field.attributedStringValue.string
        }
        XCTAssertTrue(texts.contains { $0.hasSuffix("Конспект готовий: 3 задачі · 2 відкриті питання") }, "\(texts)")
        XCTAssertTrue(texts.contains("клік відкриває конспект"), "\(texts)")
        XCTAssertTrue(texts.contains { $0.hasPrefix("конспект  ") }, "the summary tone label opens the line")
        controller.openCardForTesting()
        XCTAssertEqual(opened, ["meeting-2026-10-31-010203"])
        controller.present(.hidden)
        controller.openCardForTesting()
        XCTAssertEqual(opened.count, 1, "nothing opens once the card is gone")
    }

    private static func textFields(in view: NSView) -> [NSTextField] {
        ([view] + view.subviews.flatMap { allViews(in: $0) }).compactMap { $0 as? NSTextField }
    }

    private static func allViews(in view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { allViews(in: $0) }
    }
}
