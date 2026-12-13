import XCTest
@testable import AEDWhisper

/// A one-word take has no language of its own; the takes before it do.
/// "майже" alone came back as "Major." three times in a row on 3 September.
final class ShortTakeLanguageTests: XCTestCase {

    func testShortLatinTakeIsAtMostThreeLatinWords() {
        XCTAssertTrue(WhisperEngine.isShortLatinTake("Major."))
        XCTAssertTrue(WhisperEngine.isShortLatinTake("My"))
        XCTAssertTrue(WhisperEngine.isShortLatinTake("let us go"))
        XCTAssertFalse(WhisperEngine.isShortLatinTake("let us move the launch"))
        XCTAssertFalse(WhisperEngine.isShortLatinTake("майже"))
        XCTAssertFalse(WhisperEngine.isShortLatinTake(""))
        XCTAssertFalse(WhisperEngine.isShortLatinTake("..."))
    }

    func testNoHistoryFavoursCyrillic() {
        XCTAssertTrue(WhisperEngine.recentTakesFavourCyrillic([]))
    }

    func testHistoryDecidesByMajority() {
        XCTAssertTrue(WhisperEngine.recentTakesFavourCyrillic([true, true, false]))
        XCTAssertTrue(WhisperEngine.recentTakesFavourCyrillic([true, false]))
        XCTAssertFalse(WhisperEngine.recentTakesFavourCyrillic([false, false, true]))
    }
}
