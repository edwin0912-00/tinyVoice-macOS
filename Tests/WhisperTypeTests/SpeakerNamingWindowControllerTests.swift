import XCTest
import AppKit
@testable import AEDWhisper

/// `SpeakerNamingWindowController` also hosts as the library window's
/// "Voices" section (`LibrarySection`). This covers only that seam - the
/// controller has no UI test target to exercise its tables or buttons, the
/// same limit `MeetingWindowControllerTests` notes for its sibling.
final class SpeakerNamingWindowControllerTests: XCTestCase {

    // MARK: - LibrarySection

    /// `libraryContentView()` builds the content view once and hands back
    /// the same instance on every later call - the section is not rebuilt
    /// each time the library sidebar switches back to it, which would lose
    /// a half-typed name or the review table's selection.
    @MainActor
    func testLibraryContentViewReturnsTheSameInstanceOnASecondCall() {
        let controller = SpeakerNamingWindowController()
        let first = controller.libraryContentView()
        let second = controller.libraryContentView()
        XCTAssertTrue(first === second)
    }

    // Whatever `SpeakerAssignmentTests.swift` proves still passes when this
    // controller's content is reached through `libraryContentView()`: nothing
    // to carry forward. Every test there exercises `SpeakerAssignment`
    // directly - `review`, `assign`, `createProfile`, `unassign`, `rename` -
    // none of which touch `SpeakerNamingWindowController`, its tables, or its
    // panel. There was no existing coverage of this controller's content to
    // port; `testLibraryContentViewReturnsTheSameInstanceOnASecondCall` above
    // is new coverage of the seam this task adds, not a port of anything
    // that existed before it.
}
