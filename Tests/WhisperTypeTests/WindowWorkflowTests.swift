import XCTest
import AppKit
@testable import AEDWhisper

@MainActor
final class WindowWorkflowTests: XCTestCase {

    func testSettingsPreservesSelectedTabAndScrollAcrossRebuild() throws {
        let controller = SettingsWindowController(window: SettingsWindowController.makeWindow())
        let definitions = [
            SettingsWindowController.TabDefinition(
                identifier: "Dictation", title: "Dictation",
                items: [NSMenuItem(title: "Trigger", action: nil, keyEquivalent: "")]
            ),
            SettingsWindowController.TabDefinition(
                identifier: "Learning", title: "Learning",
                items: (0..<80).map { NSMenuItem(title: "Learning row \($0)", action: nil, keyEquivalent: "") }
            )
        ]

        controller.rebuildTabs(definitions: definitions)
        let firstContent = try XCTUnwrap(controller.window?.contentView)
        let selector = try XCTUnwrap(firstDescendant(NSSegmentedControl.self, in: firstContent))
        let tabs = try XCTUnwrap(firstDescendant(NSTabView.self, in: firstContent))
        selector.setSelected(true, forSegment: 1)
        let target = try XCTUnwrap(selector.target as? NSObject)
        _ = target.perform(try XCTUnwrap(selector.action), with: selector)

        let selectedScroll = try XCTUnwrap(tabs.selectedTabViewItem?.view as? NSScrollView)
        selectedScroll.contentView.setBoundsOrigin(NSPoint(x: 0, y: 42))
        let expectedOrigin = selectedScroll.contentView.bounds.origin

        controller.rebuildTabs(definitions: definitions)

        let rebuiltContent = try XCTUnwrap(controller.window?.contentView)
        let rebuiltTabs = try XCTUnwrap(firstDescendant(NSTabView.self, in: rebuiltContent))
        XCTAssertEqual(rebuiltTabs.selectedTabViewItem?.identifier as? String, "Learning")
        let rebuiltScroll = try XCTUnwrap(rebuiltTabs.selectedTabViewItem?.view as? NSScrollView)
        XCTAssertEqual(rebuiltScroll.contentView.bounds.origin, expectedOrigin)
    }

    func testMeetingAndMemoryMinimumsCoverMeasuredContent() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("window-workflow-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let meeting = MeetingWindowController(
            browser: MeetingBrowser(store: MeetingStore(rootDirectory: root.appendingPathComponent("meetings")))
        )
        meeting.buildPanel()
        let meetingPanel = try XCTUnwrap(meeting.panel)
        let meetingContent = try XCTUnwrap(meetingPanel.contentView)
        XCTAssertGreaterThanOrEqual(meetingPanel.minSize.width, meetingContent.fittingSize.width)
        XCTAssertGreaterThanOrEqual(meetingPanel.minSize.height, meetingContent.fittingSize.height)

        let glossary = TermFixer.Glossary(terms: ["GitHub"], aliases: ["гітхаб": "GitHub"], keep: [])
        let corrector = TextCorrector(termFixer: TermFixer(glossary: glossary))
        let memory = MemoryWindowController(engine: WhisperEngine(), corrector: corrector)
        memory.buildPanel()
        let memoryPanel = try XCTUnwrap(memory.panel)
        let memoryContent = try XCTUnwrap(memoryPanel.contentView)
        XCTAssertGreaterThanOrEqual(memoryPanel.minSize.width, memoryContent.fittingSize.width)
        XCTAssertGreaterThanOrEqual(memoryPanel.minSize.height, memoryContent.fittingSize.height)

        memoryPanel.layoutIfNeeded()
        memoryContent.layoutSubtreeIfNeeded()
        let selector = try XCTUnwrap(firstDescendant(NSSegmentedControl.self, in: memoryContent))
        XCTAssertGreaterThan(selector.frame.width, 0, "the native mode selector must have a real width")
        XCTAssertGreaterThan(selector.frame.height, 0, "the native mode selector must have a real height")
    }

    func testKnowledgeDefaultPageHasRealGeometryWithoutOverlappingPages() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("knowledge-geometry-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let database = try KnowledgeStore(databaseURL: root.appendingPathComponent("knowledge.sqlite"))
        let controller = KnowledgeWindowController(browser: KnowledgeBrowser(store: database))
        controller.buildPanel()
        let panel = try XCTUnwrap(controller.panel)
        let content = try XCTUnwrap(WindowChrome.content(in: panel))
        panel.layoutIfNeeded()
        content.layoutSubtreeIfNeeded()

        let headings = ["Inbox", "People", "Projects", "Search"].compactMap { title in
            firstDescendant(NSTextField.self, in: content) { $0.stringValue == title }
        }
        XCTAssertEqual(headings.count, 4)
        let visible = headings.filter { isVisible($0) }
        XCTAssertEqual(visible.map(\.stringValue), ["Inbox"])

        let visibleHeading = try XCTUnwrap(visible.first)
        let frame = visibleHeading.convert(visibleHeading.bounds, to: content)
        XCTAssertGreaterThan(frame.width, 0)
        XCTAssertGreaterThan(frame.height, 0)
        XCTAssertGreaterThanOrEqual(frame.minX, 0)
        XCTAssertGreaterThanOrEqual(frame.minY, 0)
    }

    func testVoicesConstructionDisablesActionsAndShowsEmptyState() throws {
        let controller = SpeakerNamingWindowController(directory: SpeakerDirectory())
        controller.buildPanel()
        let panel = try XCTUnwrap(controller.panel)
        let content = try XCTUnwrap(WindowChrome.content(in: panel))
        panel.layoutIfNeeded()
        content.layoutSubtreeIfNeeded()

        let actionTitles = ["Assign", "Use suggestion", "Create person", "Leave Unknown", "Forget this voice"]
        let buttons = descendants(of: NSButton.self, in: content)
        for title in actionTitles {
            let button = try XCTUnwrap(buttons.first { $0.title == title })
            XCTAssertFalse(button.isEnabled, "\(title) must start disabled without a selection")
        }
        XCTAssertNotNil(firstDescendant(NSTextField.self, in: content) {
            $0.stringValue == "No saved voices yet. Name a speaker after a meeting."
        })
    }

    func testMeetingSelectionPrefersAnExistingIDAndFallsBackToNewest() {
        let now = Date()
        let rows = [
            MeetingSummaryRow(
                meetingID: "new", startedAt: now, duration: 60,
                segmentCount: 1, speakerCount: 1, hasSummary: false, hasSystemLane: false
            ),
            MeetingSummaryRow(
                meetingID: "old", startedAt: now.addingTimeInterval(-60), duration: 60,
                segmentCount: 1, speakerCount: 1, hasSummary: false, hasSystemLane: false
            )
        ]

        XCTAssertEqual(MeetingWindowController.preferredMeetingID(previousID: "old", meetings: rows), "old")
        XCTAssertEqual(MeetingWindowController.preferredMeetingID(previousID: "missing", meetings: rows), "new")
        XCTAssertNil(MeetingWindowController.preferredMeetingID(previousID: nil, meetings: []))
    }

    private func firstDescendant<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        firstDescendant(type, in: view) { _ in true }
    }

    private func firstDescendant<T: NSView>(_ type: T.Type, in view: NSView, where predicate: (T) -> Bool) -> T? {
        if let match = view as? T, predicate(match) { return match }
        for subview in view.subviews {
            if let match = firstDescendant(type, in: subview, where: predicate) { return match }
        }
        return nil
    }

    private func descendants<T: NSView>(of type: T.Type, in view: NSView) -> [T] {
        var matches: [T] = []
        if let match = view as? T { matches.append(match) }
        for subview in view.subviews {
            matches.append(contentsOf: descendants(of: type, in: subview))
        }
        return matches
    }

    private func isVisible(_ view: NSView) -> Bool {
        var current: NSView? = view
        while let candidate = current {
            if candidate.isHidden { return false }
            current = candidate.superview
        }
        return true
    }
}
