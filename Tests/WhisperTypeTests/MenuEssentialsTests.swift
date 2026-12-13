import XCTest
import AppKit
@testable import AEDWhisper

/// The short menu, 20 October (DECISIONS.md): three actions, five essentials,
/// housekeeping - in that order, with no section headers and no control
/// shown twice. Everything else lives in Settings, built by the same
/// builders. Before this the idle menu had 38 rows.
final class MenuEssentialsTests: XCTestCase {

    @MainActor
    func testTheIdleMenuReadsActionsEssentialsHousekeepingInOrder() throws {
        let appDelegate = AppDelegate()
        appDelegate.rebuildMenu()
        let menu = try XCTUnwrap(appDelegate.statusMenu)
        let titles = menu.items.map(\.title)
        let expected = [
            "Start meeting", "Library…", "Learn from dictation now",
            "Language: ", "Polish: ", "Input device: ", "Assistant: ", "Show under the notch",
            "Settings…", "About tinyVoice", "Check for Updates…",
            "Start at login", "Restart the app", "Quit tinyVoice"
        ]
        var last = -1
        for prefix in expected {
            let index = try XCTUnwrap(titles.firstIndex { $0.hasPrefix(prefix) }, "\(prefix) is missing from the menu")
            XCTAssertGreaterThan(index, last, "\(prefix) is out of order")
            last = index
        }
        XCTAssertLessThanOrEqual(menu.items.count, 24, "the idle menu has \(menu.items.count) rows; it was 38 before 20 October")
    }

    @MainActor
    func testNoSectionHeadersAndNoControlShownTwice() throws {
        let appDelegate = AppDelegate()
        appDelegate.rebuildMenu()
        let menu = try XCTUnwrap(appDelegate.statusMenu)
        let titles = menu.items.map(\.title)
        XCTAssertFalse(titles.contains { ["MEETING", "DICTATION", "APPEARANCE"].contains($0.uppercased()) })
        for prefix in ["Language: ", "Polish: ", "Input device: ", "Assistant: "] {
            XCTAssertEqual(titles.filter { $0.hasPrefix(prefix) }.count, 1, "\(prefix) appears exactly once")
        }
        XCTAssertEqual(appDelegate.essentialMenuItems().count, 5)
    }
}
