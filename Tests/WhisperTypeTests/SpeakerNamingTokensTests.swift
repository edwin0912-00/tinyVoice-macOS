import XCTest
import AppKit
@testable import AEDWhisper

/// `SpeakerNamingWindowController`'s own DesignTokens contract - the
/// audit's Surface 6 (`loop/evidence/audit-design-20260904.md`): a fixed
/// 150pt Suggestion column that clips text like
/// `"Volodymyr Ivanenko? (82%)"` at 12pt, two different row heights (26
/// and 30) in one window against a third, 44, in
/// `MeetingWindowController`'s visually equivalent tables, and a declared
/// `minSize` (420pt tall) the audit's own hand-summed content height
/// (~638pt) is roughly 52% short of - the worst shortfall the audit found
/// anywhere in the app.
///
/// Follows `DesignTokensTests`' own source-scanning technique for the
/// no-literal check (a fresh copy here, not a call to its private helper,
/// which is private to that file). `reviewTable`/`voicesTable` are private
/// to the controller, so the remaining three tests reach them by walking
/// the panel's content view, the same way
/// `MemoryWindowControllerTests.firstSearchField(in:)` already walks a
/// content view for a private field - `panel` (deliberately
/// `private(set)`) and `buildPanel()` (deliberately not `private`) are the
/// only two seams `SpeakerNamingWindowController.swift` opened for this.
@MainActor
final class SpeakerNamingTokensTests: XCTestCase {

    // MARK: - Fixture

    /// Builds the panel the same way `show()` would, without also running
    /// `show()`'s `makeKeyAndOrderFront`/`NSApp.activate` - ordering a real
    /// window front and stealing focus is not something a unit test
    /// should do, and `buildPanel()` alone needs neither.
    private func makePanel() throws -> NSPanel {
        let controller = SpeakerNamingWindowController(directory: SpeakerDirectory())
        controller.buildPanel()
        return try XCTUnwrap(controller.panel, "buildPanel() must retain the panel it builds")
    }

    private func tableViews(in view: NSView) -> [NSTableView] {
        var found: [NSTableView] = []
        if let table = view as? NSTableView { found.append(table) }
        for subview in view.subviews { found.append(contentsOf: tableViews(in: subview)) }
        return found
    }

    // MARK: - 1. No hardcoded font-size or colour literal survives

    /// Same technique `DesignTokensTests.assertNoHardcodedFontOrColourLiteral`
    /// uses for its own two files: a hardcoded call reads `ofSize: 11` (a
    /// digit right after the label); a token-driven call reads
    /// `ofSize: DesignTokens.Font.captionSize` - never a digit there.
    /// Doc-comment lines are excluded first, for the same reason that
    /// helper excludes them: this class's own doc comment above freely
    /// names both patterns in prose to explain what was removed, which
    /// would fail a scan of itself and prove nothing.
    func testFileHasNoHardcodedFontOrColourLiteral() throws {
        let path = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/WhisperType/SpeakerNamingWindowController.swift")
        let fullSource = try String(contentsOf: path, encoding: .utf8)
        let codeLines = fullSource
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("///") }

        for rawLine in codeLines {
            if let range = rawLine.range(of: "ofSize:") {
                let rest = rawLine[range.upperBound...].drop(while: { $0 == " " })
                if let first = rest.first, first.isNumber {
                    XCTFail("SpeakerNamingWindowController.swift has a hardcoded font size: \(rawLine.trimmingCharacters(in: .whitespaces))")
                }
            }
            XCTAssertFalse(
                rawLine.contains("calibratedRed:"),
                "SpeakerNamingWindowController.swift has a hardcoded colour literal: \(rawLine.trimmingCharacters(in: .whitespaces))"
            )
        }
    }

    // MARK: - 2. minSize is measured, not guessed

    /// Pins `buildPanel()`'s own fix for the audit's "worst calculated
    /// minSize shortfall found in the audit" (Surface 6): the declared
    /// height (420pt) was roughly 52% short of what the two stacked
    /// sections actually need (~638pt, hand-summed). `>=`, not `==`:
    /// `buildPanel()` assigns `minSize` directly from this same
    /// measurement, so equality is what actually happens, but the
    /// invariant the audit cares about - nothing pushed off the window at
    /// minimum - only requires at least as much room as the content needs.
    func testMinSizeHeightCoversTheContentsMeasuredFittingHeight() throws {
        let panel = try makePanel()
        let contentView = try XCTUnwrap(panel.contentView)
        XCTAssertGreaterThanOrEqual(panel.minSize.height, contentView.fittingSize.height)
    }

    // MARK: - 3. The Suggestion column can grow with the window

    /// The audit's own cited overflow: a fixed 150pt Suggestion column
    /// clips `"Volodymyr Ivanenko? (82%)"` at 12pt. `.autoresizingMask` is
    /// what lets the column widen as the window does instead of staying
    /// pinned at whatever width it opened with.
    func testSuggestionColumnResizesWithTheWindow() throws {
        let panel = try makePanel()
        let contentView = try XCTUnwrap(panel.contentView)
        let suggestionColumn = tableViews(in: contentView)
            .compactMap { $0.tableColumn(withIdentifier: .init("suggestion")) }
            .first
        let column = try XCTUnwrap(
            suggestionColumn,
            "expected a Suggestion column reachable from the panel's content view"
        )
        XCTAssertTrue(column.resizingMask.contains(.autoresizingMask))
    }

    // MARK: - 4. One row height for both tables

    /// The audit's own count: two different row heights (26, 30) in one
    /// window, against a third (44) in `MeetingWindowController`'s
    /// visually equivalent tables - three tables, three row heights, no
    /// shared constant anywhere. Both of this file's tables must now
    /// report the same one.
    func testBothTablesReportTheSameRowHeight() throws {
        let panel = try makePanel()
        let contentView = try XCTUnwrap(panel.contentView)
        let tables = tableViews(in: contentView)
        XCTAssertEqual(tables.count, 2, "expected exactly the review table and the voices table")
        let rowHeights = Set(tables.map { $0.rowHeight })
        XCTAssertEqual(rowHeights.count, 1, "both tables must share one row height, found \(rowHeights)")
    }
}
