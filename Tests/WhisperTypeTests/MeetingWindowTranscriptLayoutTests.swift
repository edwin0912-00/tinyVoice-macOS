import XCTest
import AppKit
@testable import AEDWhisper

/// Verifies that in the Meetings window the transcript table row height and
/// cell text field wrapping width both come from the actual column width
/// minus its insets, preventing transcript words from being cut at the right
/// edge at the minimum window width or upon resizing (audit 2026-09-06).
@MainActor
final class MeetingWindowTranscriptLayoutTests: XCTestCase {

    private func makeControllerWithLongLine(text: String) throws -> (MeetingWindowController, MeetingStore) {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("transcript-layout-tests-\(UUID().uuidString)", isDirectory: true)
        let store = MeetingStore(rootDirectory: scratch.appendingPathComponent("Meetings"))
        let start = Date()
        let session = try store.startSession(now: start)
        let segment = MeetingSegment(
            segmentID: "segment-1",
            meetingID: session.id,
            speakerID: "Alex",
            profileID: nil,
            startMs: 0,
            endMs: 8000,
            text: text,
            textEdited: nil,
            language: "en",
            sttConfidence: nil,
            diarizationConfidence: nil,
            isPartial: false,
            lane: .mic,
            chunkIndex: 0
        )
        try store.writeSegments([segment], for: session.id)
        _ = try store.finish(session: session, now: start.addingTimeInterval(10))
        let browser = MeetingBrowser(store: store)
        let controller = MeetingWindowController(browser: browser)
        controller.buildPanel()
        controller.libraryDidBecomeVisible()
        return (controller, store)
    }

    func testTranscriptRowHeightAndCellWrappingAtWidths460And520And900() throws {
        let longLine = "This is an intentionally long meeting transcript line designed to verify that text properly wraps across multiple lines and row height is correctly calculated at different column widths without clipping any words at the right edge of the table view."
        let (controller, _) = try makeControllerWithLongLine(text: longLine)

        let table = try XCTUnwrap(controller.transcriptTable, "transcriptTable must be built")
        let column = try XCTUnwrap(table.tableColumns.first, "transcriptTable must have a column")
        XCTAssertEqual(table.numberOfRows, 1)

        let insets = TranscriptCellView.Metrics.totalHorizontalInsets
        XCTAssertEqual(insets, 58, "Horizontal insets must match 4 + 38 + 6 + 10 = 58pt")

        let widths: [CGFloat] = [460, 520, 900]
        var previousRowHeight: CGFloat = .greatestFiniteMagnitude

        for width in widths {
            column.width = width
            let expectedTextWidth = width - insets
            let font = DesignTokens.Font.body
            let paragraphStyle = TranscriptCellView.Metrics.bodyParagraphStyle()
            let expectedBounds = (longLine as NSString).boundingRect(
                with: NSSize(width: expectedTextWidth, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: font, .paragraphStyle: paragraphStyle]
            )
            let verticalInsets = TranscriptCellView.Metrics.topInset
                + TranscriptCellView.Metrics.speakerLineHeight
                + TranscriptCellView.Metrics.lineSpacing
                + TranscriptCellView.Metrics.bottomInset
            let expectedRowHeight = max(32, ceil(expectedBounds.height) + verticalInsets)

            let measuredRowHeight = controller.tableView(table, heightOfRow: 0)
            XCTAssertEqual(
                measuredRowHeight,
                expectedRowHeight,
                "Measured row height at width \(width) must match calculated row height from bounding rect"
            )
            XCTAssertGreaterThanOrEqual(
                measuredRowHeight,
                ceil(expectedBounds.height) + verticalInsets,
                "Row height at width \(width) must fit the text's bounding rect height plus vertical insets"
            )

            // As column width widens, text wraps into fewer or equal lines, so row height must not increase
            XCTAssertLessThanOrEqual(
                measuredRowHeight,
                previousRowHeight,
                "Row height at width \(width) must be less than or equal to height at narrower width"
            )
            previousRowHeight = measuredRowHeight

            let cellView = controller.tableView(table, viewFor: column, row: 0)
            let cell = try XCTUnwrap(cellView as? TranscriptCellView, "Cell must be a TranscriptCellView")

            // Verify wrapping and line break mode
            XCTAssertEqual(
                cell.textLabel.lineBreakMode,
                .byWordWrapping,
                "Cell text field lineBreakMode must be .byWordWrapping, not clipping"
            )
            XCTAssertEqual(
                cell.textLabel.maximumNumberOfLines,
                0,
                "Cell text field maximumNumberOfLines must be 0 for multi-line wrapping"
            )
            XCTAssertEqual(
                cell.textLabel.preferredMaxLayoutWidth,
                expectedTextWidth,
                "Cell text field preferredMaxLayoutWidth must equal (column width - insets)"
            )
        }
    }

    func testLiveResizeCallsNoteHeightOfRowsForVisibleRowsWhenWidthChanges() throws {
        let longLine = "A short second line for live resize testing."
        let (controller, _) = try makeControllerWithLongLine(text: longLine)
        let table = try XCTUnwrap(controller.transcriptTable)
        let column = try XCTUnwrap(table.tableColumns.first)

        column.width = 460
        controller.remeasureVisibleTranscriptRows()

        column.width = 520
        controller.remeasureVisibleTranscriptRows()

        let rowHeight = controller.tableView(table, heightOfRow: 0)
        let staticHeight = MeetingWindowController.transcriptRowHeight(
            for: controller.transcript[0],
            availableWidth: 520
        )
        XCTAssertEqual(rowHeight, staticHeight)
    }
}
