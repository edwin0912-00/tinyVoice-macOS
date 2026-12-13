import XCTest
@testable import AEDWhisper

/// `DocumentIngest` has read PDF, DOCX, Markdown, TXT and CSV since it was
/// built, but no window ever opened a picker that could reach it -
/// `LibraryWindowController`'s "Add document..." button (in its Knowledge
/// section) is that picker's target. There is no UI test target here to
/// drive the button itself (see `LibraryWindowControllerTests`'s doc
/// comment on why), so this exercises the same path the button's handler
/// runs - `DocumentIngest.extract`/`chunk` into
/// `KnowledgeStore.ingest(document:chunks:)` - directly against a fixture
/// file, and pins the one thing that actually matters: the store's document
/// count goes from 0 to 1.
final class LibraryWindowControllerAddDocumentTests: XCTestCase {

    private func scratchDirectory() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("add-document-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @MainActor
    func testAddingAFixtureDocumentTakesTheStoreFromZeroToOne() throws {
        let root = scratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let fixtureURL = root.appendingPathComponent("meeting-notes.md")
        let fixtureText = """
        # Q3 planning

        We agreed to ship the export feature before the end of the quarter,
        and to revisit pricing once usage data comes in.
        """
        try fixtureText.write(to: fixtureURL, atomically: true, encoding: .utf8)

        let store = try KnowledgeStore(databaseURL: root.appendingPathComponent("knowledge.sqlite"))
        XCTAssertEqual(try store.allDocuments().count, 0, "the fixture store must start empty")

        try LibraryWindowController.ingestDocument(at: fixtureURL, into: store)

        let document = try XCTUnwrap(store.allDocuments().first)
        XCTAssertEqual(try store.allDocuments().count, 1, "adding one fixture document must take the store from 0 to 1")
        XCTAssertTrue(
            try store.chunks(documentID: document.id).contains { $0.text.contains("export feature") },
            "the production button path must store the extracted content, not only a document row"
        )
    }
}
