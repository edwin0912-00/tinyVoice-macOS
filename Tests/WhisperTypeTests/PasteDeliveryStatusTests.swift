import XCTest
@testable import AEDWhisper

final class PasteDeliveryStatusTests: XCTestCase {
    func testALandedPasteClearsTheClipboardMark() {
        XCTAssertEqual(
            PasteDeliveryStatus.outcome(for: .posted),
            .init(pendingOnClipboard: false, message: nil)
        )
    }

    func testTextLeftOnTheClipboardIsSaid() {
        XCTAssertEqual(
            PasteDeliveryStatus.outcome(for: .focusChanged),
            .init(pendingOnClipboard: true, message: "Text is on the clipboard - focus changed before paste")
        )
        XCTAssertEqual(
            PasteDeliveryStatus.outcome(for: .keyEventUnavailable),
            .init(pendingOnClipboard: true, message: "Text is on the clipboard - paste shortcut unavailable")
        )
    }

    func testAFailureThatLeftNothingOnTheClipboardIsSaidWithoutTheMark() {
        for result in [TextPaster.DeliveryResult.clipboardUnavailable, .superseded] {
            let outcome = PasteDeliveryStatus.outcome(for: result)
            XCTAssertFalse(outcome.pendingOnClipboard)
            XCTAssertNotNil(outcome.message)
        }
    }

    func testTheRePasteReadsTheSameTableAndRefreshesTheMenuBar() throws {
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/WhisperType/AppDelegate.swift"))
        let start = try XCTUnwrap(source.range(of: "private func pasteLastTranscriptAgain()"))
        let end = try XCTUnwrap(source.range(of: "overlayController.hide()", range: start.upperBound..<source.endIndex))
        let body = source[start.upperBound..<end.lowerBound]
        XCTAssertTrue(body.contains("PasteDeliveryStatus.outcome(for: result)"))
        XCTAssertTrue(body.contains("self.updateStatusAppearance()"))
        XCTAssertTrue(body.contains("self.rebuildMenu()"))
    }

    func testAHoldDuringTranscriptionIsAnsweredNotDropped() {
        XCTAssertEqual(RecordingStartPolicy.decision(isRecording: false, isProcessing: false), .start)
        XCTAssertEqual(RecordingStartPolicy.decision(isRecording: false, isProcessing: true), .sayBusy)
        XCTAssertEqual(RecordingStartPolicy.decision(isRecording: true, isProcessing: false), .ignore)
        XCTAssertEqual(RecordingStartPolicy.decision(isRecording: true, isProcessing: true), .ignore)
    }
}
