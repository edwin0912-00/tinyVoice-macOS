import XCTest
import AppKit
@testable import AEDWhisper

/// `MemoryWindowController` as a `LibrarySection`: `libraryContentView()` must
/// build the content once and hand back that same view every time, or the
/// shared library window loses a typed query and the timeline's scroll
/// position on every section switch. This never reaches `show()`/`buildPanel()`
/// - those build an `NSPanel`, which is the standalone window's own concern
/// and untouched by this refactor - only the content view itself, which is
/// plain `NSView`/`NSTextField`/`NSSearchField` construction and needs
/// nothing from `TranscriptLog` or any file on disk.
@MainActor
final class MemoryWindowControllerTests: XCTestCase {

    private func makeController() -> MemoryWindowController {
        MemoryWindowController(engine: WhisperEngine(), corrector: TextCorrector())
    }

    /// `queryField` is private to the controller, so the test finds it the
    /// same way the shared library window would encounter it: by walking the
    /// view the controller actually handed over.
    private func firstSearchField(in view: NSView) -> NSSearchField? {
        if let field = view as? NSSearchField { return field }
        for subview in view.subviews {
            if let found = firstSearchField(in: subview) { return found }
        }
        return nil
    }

    func testLibraryContentViewReturnsTheSameInstanceTwice() {
        let controller = makeController()
        let first = controller.libraryContentView()
        let second = controller.libraryContentView()
        XCTAssertTrue(first === second, "a second call must hand back the same view, not a fresh build")
    }

    func testATypedQuerySurvivesASectionSwitch() {
        let controller = makeController()
        let content = controller.libraryContentView()
        guard let field = firstSearchField(in: content) else {
            return XCTFail("expected the query field to be reachable from the content view")
        }
        field.stringValue = "invoice numbers"

        // Standing in for the library window discarding this section's view
        // and later showing it again - the section itself never rebuilds.
        let again = controller.libraryContentView()
        let fieldAgain = firstSearchField(in: again)
        XCTAssertEqual(fieldAgain?.stringValue, "invoice numbers")
    }
}
