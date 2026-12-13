import XCTest
import AppKit
@testable import AEDWhisper

/// The two rows at the top of the menu that are allowed to be loud, and the
/// one rule they both obey: a row that starts something long, runs on its own
/// and lights the notch up wears that state's colour in the menu too.
///
/// Meeting is violet and was grey whenever a meeting was not already running -
/// which is the only state in which anyone reads the menu looking for it.
/// Teaching is gold and was two levels down, inside a submenu under Dictation.
/// Both were fixed in the same pass, so both are pinned here together.
final class MenuProminentRowsTests: XCTestCase {

    /// The action block: the run of rows around Meeting, bounded by the
    /// separators either side of it. Taken this way rather than as "the rows
    /// before the first separator", because `appendAlert` puts a permission
    /// warning and its own separator above everything when Accessibility has
    /// not been granted - which is the state a test machine is always in.
    @MainActor
    private func actionRows(_ menu: NSMenu) throws -> [NSMenuItem] {
        let anchor = try XCTUnwrap(menu.items.firstIndex { $0.title.hasPrefix("Start meeting") },
                                   "the meeting row is not in the menu at all")
        let start = menu.items[..<anchor].lastIndex { $0.isSeparatorItem }.map { $0 + 1 } ?? 0
        let end = menu.items[anchor...].firstIndex { $0.isSeparatorItem } ?? menu.items.endIndex
        return Array(menu.items[start..<end])
    }

    @MainActor
    private func colour(of item: NSMenuItem) throws -> NSColor {
        let attributed = try XCTUnwrap(item.attributedTitle, "\(item.title) has no attributed title")
        let raw = attributed.attribute(.foregroundColor, at: 0, effectiveRange: nil)
        return try XCTUnwrap(raw as? NSColor, "\(item.title) has no foreground colour")
    }

    @MainActor
    func testTheTeachingPassIsTheThirdActionAndWearsTheTeachingGold() throws {
        let appDelegate = AppDelegate()
        appDelegate.rebuildMenu()
        let menu = try XCTUnwrap(appDelegate.statusMenu)
        let rows = try actionRows(menu)

        let meeting = try XCTUnwrap(rows.firstIndex { $0.title.hasPrefix("Start meeting") },
                                    "the meeting row is not in the action block")
        let library = try XCTUnwrap(rows.firstIndex { $0.title == "Library…" })
        let learn = try XCTUnwrap(rows.firstIndex { $0.title == "Learn from dictation now" },
                                  "the teaching pass is not in the action block")

        XCTAssertEqual(library, meeting + 1)
        XCTAssertEqual(learn, library + 1, "the teaching pass is the third action, after Meeting and Library")

        XCTAssertEqual(try colour(of: rows[learn]), DesignTokens.Color.accentTeaching)
        XCTAssertNotNil(rows[learn].image, "the gold row has no glyph")
        XCTAssertTrue(rows[learn].isEnabled)
    }

    /// Not "violet while recording": violet, full stop. The grey version was
    /// the bug.
    @MainActor
    func testMeetingWearsItsVioletWithNoMeetingRunning() throws {
        let appDelegate = AppDelegate()
        appDelegate.rebuildMenu()
        let menu = try XCTUnwrap(appDelegate.statusMenu)
        let rows = try actionRows(menu)

        let meeting = try XCTUnwrap(rows.first { $0.title.hasPrefix("Start meeting") })
        XCTAssertEqual(try colour(of: meeting), DesignTokens.Color.accentIdentity)
        XCTAssertNotNil(meeting.image)
    }

    /// One builder, two surfaces - the submenu copy is the same row, plain,
    /// exactly as `learnNowMenuItem(prominent:)` promises.
    @MainActor
    func testTheSubmenuCopyIsTheSameRowWithoutTheGold() throws {
        let appDelegate = AppDelegate()
        let plain = appDelegate.learnNowMenuItem(prominent: false)
        XCTAssertEqual(plain.title, "Learn from dictation now")
        XCTAssertNil(plain.attributedTitle)
        XCTAssertNil(plain.image)
    }
}
