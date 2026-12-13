import AppKit
import XCTest
@testable import AEDWhisper

@MainActor
final class LibraryNavigationIntegrationTests: XCTestCase {
    func testKnowledgeLinkSelectsItsMeetingAfterOpeningTheArchive() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("navigation-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(rootDirectory: root.appendingPathComponent("meetings"))
        let older = try store.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))
        _ = try store.startSession(now: Date(timeIntervalSince1970: 1_700_100_000))
        let meetings = MeetingWindowController(browser: MeetingBrowser(store: store))
        let database = try KnowledgeStore(databaseURL: root.appendingPathComponent("knowledge.sqlite"))
        let knowledge = KnowledgeWindowController(browser: KnowledgeBrowser(store: database))
        var openedArchive = false
        AppDelegate.wireMeetingNavigation(knowledge: knowledge, meetings: meetings) {
            openedArchive = true
            _ = meetings.libraryContentView()
            meetings.libraryDidBecomeVisible()
        }
        knowledge.openMeeting?(older.id)
        XCTAssertTrue(openedArchive)
        XCTAssertEqual(meetings.selectedMeetingID, older.id, "A citation must not open the newest unrelated meeting")
    }
}
