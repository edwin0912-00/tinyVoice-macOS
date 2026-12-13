import XCTest
@testable import AEDWhisper

/// Recognisers describe what they hear when they cannot transcribe it. Those
/// descriptions must never reach the document.
///
/// The incident: Whisper answered a take Parakeet had rejected with "[музика]",
/// which was not on the hand-written marker list, so it was pasted as if the user
/// had dictated it.
final class NoiseAnnotationTests: XCTestCase {

    func testBracketedAnnotationsAreNotSpeech() {
        XCTAssertTrue(WhisperEngine.isNoiseAnnotation("[музика]"))
        XCTAssertTrue(WhisperEngine.isNoiseAnnotation("[music]"))
        XCTAssertTrue(WhisperEngine.isNoiseAnnotation("(аплодисменти)"))
        XCTAssertTrue(WhisperEngine.isNoiseAnnotation("*sighs*"))
        XCTAssertTrue(WhisperEngine.isNoiseAnnotation("<inaudible>"))
        XCTAssertTrue(WhisperEngine.isNoiseAnnotation("  [ШУМ]  "))
        XCTAssertTrue(WhisperEngine.isNoiseAnnotation("♪"))
        XCTAssertTrue(WhisperEngine.isNoiseAnnotation("♪ ♪"))
    }

    func testRealSpeechContainingBracketsSurvives() {
        XCTAssertFalse(WhisperEngine.isNoiseAnnotation("Постав це в дужки (ось так) і йди далі."))
        XCTAssertFalse(WhisperEngine.isNoiseAnnotation("Візьми масив [1, 2, 3] і відсортуй."))
        XCTAssertFalse(WhisperEngine.isNoiseAnnotation("(перше) і (друге)"))
        XCTAssertFalse(WhisperEngine.isNoiseAnnotation("Це звичайне речення."))
        XCTAssertFalse(WhisperEngine.isNoiseAnnotation(""))
    }

    func testAnnotationOnlyTranscriptBecomesEmpty() {
        XCTAssertEqual(WhisperEngine.cleanText(["[музика]"]), "")
        XCTAssertEqual(WhisperEngine.cleanText(["♪", "[music]"]), "")
    }

    func testAnnotationsAreStrippedFromAroundRealSpeech() {
        XCTAssertEqual(
            WhisperEngine.cleanText(["[музика]", "Це справжній текст.", "(тиша)"]),
            "Це справжній текст.")
    }
}
