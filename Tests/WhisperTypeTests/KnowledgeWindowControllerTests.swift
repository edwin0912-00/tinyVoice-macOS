import XCTest
import AppKit
@testable import AEDWhisper

/// `KnowledgeWindowController` splits building its content from building its
/// standalone panel so it can also be hosted as a `LibrarySection` inside
/// `LibraryWindowController` - see that file's protocol doc comment.
/// `KnowledgeBrowserTests` covers the model behind this window and says up
/// front it never touches the window itself; these two tests are the
/// coverage that split introduced, limited to exactly the two properties a
/// hosted controller must keep: `libraryContentView()` is the same instance
/// on a second call, and the `openMeeting` callback set from outside still
/// fires when the content is reached through that path instead of `show()`.
@MainActor
final class KnowledgeWindowControllerTests: XCTestCase {

    // MARK: - Fixtures (mirrors KnowledgeBrowserTests - never the real
    // `~/Library/Application Support/AED Whisper`)

    private func scratchDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("knowledge-window-\(UUID().uuidString)", isDirectory: true)
    }

    private func makeMeetingStore() -> (store: MeetingStore, root: URL) {
        let root = scratchDirectory()
        return (MeetingStore(rootDirectory: root), root)
    }

    private func makeKnowledgeStore() throws -> (store: KnowledgeStore, root: URL) {
        let root = scratchDirectory()
        let store = try KnowledgeStore(databaseURL: root.appendingPathComponent("knowledge.sqlite"))
        return (store, root)
    }

    private func segment(id: String, meetingID: String, startMs: Int, text: String) -> MeetingSegment {
        MeetingSegment(
            segmentID: id,
            meetingID: meetingID,
            speakerID: "Speaker 1",
            profileID: nil,
            startMs: startMs,
            endMs: startMs + 1_000,
            text: text,
            textEdited: nil,
            language: "uk",
            sttConfidence: nil,
            diarizationConfidence: nil,
            isPartial: false,
            lane: .mic,
            chunkIndex: 0
        )
    }

    @discardableResult
    private func addMeeting(to store: MeetingStore, startedAt: Date, segments: [MeetingSegment]) throws -> String {
        let session = try store.startSession(now: startedAt)
        if !segments.isEmpty {
            try store.writeSegments(segments, for: session.id)
        }
        return session.id
    }

    // MARK: - View tree helpers

    // There is no UI test target in this project (see
    // `MeetingWindowControllerTests`'s doc comment) - these walk the plain
    // `NSView` tree `libraryContentView()` hands back, which needs no window
    // server, to reach the one control and the one gesture recognizer the
    // second test cares about.

    private func firstDescendant<T: NSView>(of type: T.Type, in view: NSView, where predicate: (T) -> Bool = { _ in true }) -> T? {
        if let match = view as? T, predicate(match) { return match }
        for subview in view.subviews {
            if let found = firstDescendant(of: type, in: subview, where: predicate) { return found }
        }
        return nil
    }

    private func firstDoubleClickRecognizer(in view: NSView) -> NSClickGestureRecognizer? {
        if let match = view.gestureRecognizers.first(where: { ($0 as? NSClickGestureRecognizer)?.numberOfClicksRequired == 2 }) as? NSClickGestureRecognizer {
            return match
        }
        for subview in view.subviews {
            if let found = firstDoubleClickRecognizer(in: subview) { return found }
        }
        return nil
    }

    /// Each page is a vertical stack whose first arranged view is an 18pt
    /// semibold heading ("Inbox", "People", ...), and `select(_:)` toggles
    /// `isHidden` on that stack itself - so the heading's direct superview
    /// is the one view whose visibility says whether this page is the one
    /// showing.
    private func isPageVisible(_ heading: String, in view: NSView) -> Bool? {
        guard let label = firstDescendant(of: NSTextField.self, in: view, where: {
            $0.stringValue == heading && $0.font?.pointSize == 18
        }) else { return nil }
        return !(label.superview?.isHidden ?? true)
    }

    // MARK: - Tests

    func testLibraryContentViewReturnsSameInstanceOnSecondCall() throws {
        let (knowledgeStore, root) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = KnowledgeWindowController(browser: KnowledgeBrowser(store: knowledgeStore))

        let first = controller.libraryContentView()
        let second = controller.libraryContentView()
        XCTAssertTrue(first === second)
    }

    func testOpenMeetingCallbackFiresThroughLibraryContentView() throws {
        let (meetingStore, meetingRoot) = makeMeetingStore()
        defer { try? FileManager.default.removeItem(at: meetingRoot) }
        let (knowledgeStore, knowledgeRoot) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: knowledgeRoot) }

        let meetingID = try addMeeting(to: meetingStore, startedAt: Date(timeIntervalSince1970: 1_700_000_000), segments: [])
        let seg = segment(id: "\(meetingID)-mic-0000", meetingID: meetingID, startMs: 0, text: "Бюджет обговорили детально")
        try meetingStore.overwriteSegments([seg], for: meetingID)
        _ = try knowledgeStore.importMeetings(from: meetingStore)

        let controller = KnowledgeWindowController(browser: KnowledgeBrowser(store: knowledgeStore))
        var openedMeetingID: String?
        controller.openMeeting = { openedMeetingID = $0 }

        // The same calls `LibraryWindowController` makes when Knowledge
        // becomes visible on its Search child - never `show()`, which this
        // path is meant to replace.
        let content = controller.libraryContentView()
        controller.libraryDidBecomeVisible(child: "search")

        let searchField = try XCTUnwrap(firstDescendant(of: NSTextField.self, in: content) {
            $0.placeholderString == "Search meetings, claims, documents…"
        })
        searchField.stringValue = "Бюджет"
        _ = searchField.sendAction(searchField.action, to: searchField.target)

        let openButton = try XCTUnwrap(firstDescendant(of: NSButton.self, in: content) {
            $0.accessibilityIdentifier() == "knowledge.search.openMeeting"
        })
        openButton.performClick(nil)
        XCTAssertEqual(openedMeetingID, meetingID, "a search result must open its meeting from one click")

        let recognizer = try XCTUnwrap(firstDoubleClickRecognizer(in: content))
        let action = try XCTUnwrap(recognizer.action)
        _ = recognizer.target?.perform(action, with: recognizer)

        XCTAssertEqual(openedMeetingID, meetingID)
    }

    // MARK: - Nesting under the library's own sidebar

    /// The four rows `LibraryWindowController` nests under Knowledge - see
    /// that file's `LibrarySection.libraryChildren`. Order matters: it is
    /// the order the rows appear in the sidebar.
    func testLibraryChildrenAreTheFourPagesInOrder() throws {
        let (knowledgeStore, root) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = KnowledgeWindowController(browser: KnowledgeBrowser(store: knowledgeStore))

        XCTAssertEqual(controller.libraryChildren, [
            LibraryChild(id: "inbox", title: "Inbox"),
            LibraryChild(id: "people", title: "People"),
            LibraryChild(id: "projects", title: "Projects"),
            LibraryChild(id: "search", title: "Search")
        ])
    }

    /// `libraryDidBecomeVisible(child:)` is what `LibraryWindowController`
    /// calls whenever Knowledge is entered fresh - from another section, a
    /// remembered launch state, or a cross-link. A named child lands on
    /// that page; nil, or an id that names nothing, still lands on Inbox,
    /// exactly as this window always has.
    func testLibraryDidBecomeVisibleSelectsRequestedChildOrDefaultsToInbox() throws {
        let (knowledgeStore, root) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = KnowledgeWindowController(browser: KnowledgeBrowser(store: knowledgeStore))
        let content = controller.libraryContentView()

        controller.libraryDidBecomeVisible(child: "projects")
        XCTAssertEqual(controller.libraryCurrentChild, "projects")
        XCTAssertEqual(isPageVisible("Projects", in: content), true)
        XCTAssertEqual(isPageVisible("Inbox", in: content), false)

        controller.libraryDidBecomeVisible(child: nil)
        XCTAssertEqual(controller.libraryCurrentChild, "inbox")
        XCTAssertEqual(isPageVisible("Inbox", in: content), true)
        XCTAssertEqual(isPageVisible("Projects", in: content), false)

        controller.libraryDidBecomeVisible(child: "not-a-real-page")
        XCTAssertEqual(controller.libraryCurrentChild, "inbox", "an id that names nothing must still land on Inbox")
    }

    /// `librarySelectChild` is the cheap path: a child row clicked while
    /// Knowledge was already showing. It must still switch the visible page
    /// and report itself back through `libraryCurrentChild`, and an unknown
    /// id must be a no-op rather than blanking the page.
    func testLibrarySelectChildSwitchesPage() throws {
        let (knowledgeStore, root) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = KnowledgeWindowController(browser: KnowledgeBrowser(store: knowledgeStore))
        let content = controller.libraryContentView()
        controller.libraryDidBecomeVisible(child: nil)

        controller.librarySelectChild("search")
        XCTAssertEqual(controller.libraryCurrentChild, "search")
        XCTAssertEqual(isPageVisible("Search", in: content), true)
        XCTAssertEqual(isPageVisible("Inbox", in: content), false)

        controller.librarySelectChild("bogus")
        XCTAssertEqual(controller.libraryCurrentChild, "search", "an unknown id must not move the page")
    }
}
