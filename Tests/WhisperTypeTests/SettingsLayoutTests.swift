import AppKit
import XCTest
@testable import AEDWhisper

@MainActor
final class SettingsLayoutTests: XCTestCase {
    func testFormStartsAtTopAndMinimumKeepsRowsReachable() throws {
        let rows = ["Trigger", "Microphone", "Transcription", "Language"].map { title in
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let menu = NSMenu()
            menu.addItem(withTitle: "Automatic", action: nil, keyEquivalent: "")
            item.submenu = menu
            return item
        }
        let controller = SettingsWindowController(window: SettingsWindowController.makeWindow())
        controller.rebuildTabs(definitions: [.init(identifier: "Dictation", title: "Dictation", items: rows)])
        let window = try XCTUnwrap(controller.window)
        defer { window.close() }
        window.layoutIfNeeded()
        let tabs = try XCTUnwrap(WindowChrome.content(in: window)?.subviews.compactMap { $0 as? NSTabView }.first)
        let scroll = try XCTUnwrap(tabs.selectedTabViewItem?.view as? NSScrollView)
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertTrue(document.isFlipped, "A short settings form must start at the top, not the bottom of its viewport")
        XCTAssertGreaterThanOrEqual(window.minSize.height, 250)
        window.setFrame(NSRect(origin: window.frame.origin, size: window.minSize), display: false)
        window.layoutIfNeeded()
        XCTAssertGreaterThan(scroll.contentSize.height, 160)
    }
}
