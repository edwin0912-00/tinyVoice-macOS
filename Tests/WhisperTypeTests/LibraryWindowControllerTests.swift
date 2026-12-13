import XCTest
import AppKit
@testable import AEDWhisper

/// `LibraryWindowController` nests Knowledge's four pages as child rows
/// under Knowledge in its own sidebar - the fix for two source lists sitting
/// side by side (see that file's type doc comment). These tests exercise the
/// tree and its selection through `NSOutlineViewDataSource`/`NSOutlineViewDelegate`
/// and through `select(_:child:)`/`selectRemembered()` directly, never
/// through `show()`: there is no UI test target in this project (see
/// `MemoryWindowControllerTests`'s doc comment), and `select`/`ensureShell`
/// are split from `build()` for exactly this reason - a real `NSWindow` is
/// never required to check the tree or its selection.
///
/// Meetings, Memory and Voices are stood in for with a bare fake, since none
/// of their real behaviour is what is under test here - only that they carry
/// no children and are otherwise untouched. Knowledge is the real
/// `KnowledgeWindowController` over a scratch store, the same fixture
/// `KnowledgeWindowControllerTests` uses, so the one section that does have
/// children is proven against production code, not a stand-in.
@MainActor
final class LibraryWindowControllerTests: XCTestCase {

    @MainActor
    private final class FakeSection: LibrarySection {
        let view = NSView()
        func libraryContentView() -> NSView { view }
    }

    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        suiteName = "AEDWhisper.LibraryWindowControllerTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
    }

    // MARK: - Fixtures

    private func scratchDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("library-window-\(UUID().uuidString)", isDirectory: true)
    }

    /// A controller wired exactly like `AppDelegate.showLibrary(section:)`
    /// wires the real one, except Meetings/Memory/Voices are fakes - see the
    /// type doc comment on why that is enough here.
    private func makeController() throws -> (controller: LibraryWindowController, knowledgeRoot: URL) {
        let root = scratchDirectory()
        let store = try KnowledgeStore(databaseURL: root.appendingPathComponent("knowledge.sqlite"))
        let knowledge = KnowledgeWindowController(browser: KnowledgeBrowser(store: store))
        let controller = LibraryWindowController(
            sections: [
                .meetings: FakeSection(),
                .knowledge: knowledge,
                .memory: FakeSection(),
                .voices: FakeSection()
            ],
            defaults: defaults,
            knowledgeDatabaseURL: root.appendingPathComponent("knowledge.sqlite")
        )
        return (controller, root)
    }

    func testKnowledgeToolbarStaysNearTheTopOfItsWindow() throws {
        let (controller, root) = try makeController()
        defer { try? FileManager.default.removeItem(at: root) }
        controller.build()
        defer { controller.window?.close() }
        controller.select(.knowledge, child: "inbox")

        let content = try XCTUnwrap(controller.window?.contentView)
        content.layoutSubtreeIfNeeded()
        func button(in view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.title == "Add document..." { return button }
            return view.subviews.lazy.compactMap(button(in:)).first
        }
        let addButton = try XCTUnwrap(button(in: content))
        let frame = addButton.convert(addButton.bounds, to: content)
        XCTAssertLessThan(content.bounds.maxY - frame.maxY, 100,
                          "Knowledge actions must remain near the top, not below a stretched toolbar")
    }

    // MARK: - 1. Four top-level rows, only Knowledge has children

    func testTreeHasFourTopLevelRowsAndOnlyKnowledgeHasChildren() throws {
        let (controller, root) = try makeController()
        defer { try? FileManager.default.removeItem(at: root) }
        let outline = NSOutlineView()

        XCTAssertEqual(controller.outlineView(outline, numberOfChildrenOfItem: nil), 4)

        for section in LibraryWindowController.Section.allCases {
            let item = section.rawValue
            let childCount = controller.outlineView(outline, numberOfChildrenOfItem: item)
            let expandable = controller.outlineView(outline, isItemExpandable: item)
            if section == .knowledge {
                XCTAssertEqual(childCount, 4, "Knowledge must carry its four pages")
                XCTAssertTrue(expandable, "Knowledge must be the one expandable row")
            } else {
                XCTAssertEqual(childCount, 0, "\(section) must have no children")
                XCTAssertFalse(expandable, "\(section) must not be expandable")
            }
        }

        let knowledgeChildren = (0..<4).map { controller.outlineView(outline, child: $0, ofItem: Section.knowledge.rawValue) as! String }
        XCTAssertEqual(knowledgeChildren, [
            "knowledge/inbox", "knowledge/people", "knowledge/projects", "knowledge/search"
        ])
    }

    // MARK: - 2. Selecting a child selects that page, top level stays consistent

    func testSelectingAChildSelectsThatPageAndLeavesTopLevelSelectionConsistent() throws {
        let (controller, root) = try makeController()
        defer { try? FileManager.default.removeItem(at: root) }

        controller.select(.knowledge, child: "people")

        let outline = controller.sidebar!
        let selectedRows = outline.selectedRowIndexes
        XCTAssertEqual(selectedRows.count, 1, "exactly one row must be highlighted")
        let selectedItem = outline.item(atRow: outline.selectedRow) as? String
        XCTAssertEqual(selectedItem, "knowledge/people", "the sidebar must highlight the child that is actually showing")

        // Re-deriving the same row from the tree must agree with what is
        // selected - the top-level and the child selection can never point
        // at two different things.
        let parentRow = outline.row(forItem: Section.knowledge.rawValue)
        XCTAssertGreaterThanOrEqual(parentRow, 0)
        XCTAssertFalse(outline.isRowSelected(parentRow), "the parent row itself must not also read as selected")
    }

    // MARK: - 3. The remembered section survives a round trip, including a child

    func testRememberedSectionSurvivesARoundTripIncludingAChild() throws {
        let (first, root) = try makeController()
        defer { try? FileManager.default.removeItem(at: root) }
        first.select(.knowledge, child: "people")

        XCTAssertEqual(defaults.string(forKey: "library.lastSection"), "knowledge/people")

        // A second controller, over the same defaults suite and a fresh
        // Knowledge store - standing in for the next launch.
        let secondRoot = scratchDirectory()
        defer { try? FileManager.default.removeItem(at: secondRoot) }
        let secondStore = try KnowledgeStore(databaseURL: secondRoot.appendingPathComponent("knowledge.sqlite"))
        let second = LibraryWindowController(
            sections: [
                .meetings: FakeSection(),
                .knowledge: KnowledgeWindowController(browser: KnowledgeBrowser(store: secondStore)),
                .memory: FakeSection(),
                .voices: FakeSection()
            ],
            defaults: defaults,
            knowledgeDatabaseURL: secondRoot.appendingPathComponent("knowledge.sqlite")
        )

        second.selectRemembered()

        let outline = second.sidebar!
        let selectedItem = outline.item(atRow: outline.selectedRow) as? String
        XCTAssertEqual(selectedItem, "knowledge/people", "the remembered child must be restored, not just the section")
    }

    /// A plain, childless remembered section (the format every save before
    /// children existed) must still resolve exactly as before.
    func testRememberedSectionWithNoChildStillResolves() throws {
        let (first, root) = try makeController()
        defer { try? FileManager.default.removeItem(at: root) }
        first.select(.voices)

        XCTAssertEqual(defaults.string(forKey: "library.lastSection"), "voices")

        let (second, secondRoot) = try makeController()
        defer { try? FileManager.default.removeItem(at: secondRoot) }
        second.selectRemembered()

        let outline = second.sidebar!
        let selectedItem = outline.item(atRow: outline.selectedRow) as? String
        XCTAssertEqual(selectedItem, "voices")
    }

    // MARK: - 4. No forbidden dash reaches a title or subtitle

    /// The exact list `ModelTextSanitizer.normalizeDashes` folds and
    /// `AssistantAnswerTests.testNoEmDashSurvivesAnywhereInTheAnswer` checks
    /// against - kept identical so this file is held to the same bar as the
    /// rest of the app's user-facing text.
    private static let forbiddenDashes = ["—", "–", "‒", "―", "−"]

    func testNoForbiddenDashInAnySectionTitleSubtitleOrWindowTitle() {
        for section in LibraryWindowController.Section.allCases {
            for candidate in [section.title, section.subtitle, LibraryWindowController.windowTitleText(for: section)] {
                for dash in Self.forbiddenDashes {
                    XCTAssertFalse(
                        candidate.contains(dash),
                        "found a forbidden dash (\(dash)) in \"\(candidate)\" for \(section)"
                    )
                }
            }
        }
    }
}

private typealias Section = LibraryWindowController.Section
