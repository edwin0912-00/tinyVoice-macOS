import AppKit
import XCTest
@testable import AEDWhisper

/// Native view layout only. Refraction needs a live compositor and is not
/// simulated here; snapshots deliberately exercise Reduce Transparency.
@MainActor
final class WindowAuditRenderProbeTests: XCTestCase {
    private final class NoModel: RollingSummaryProposing {
        func ask(_ prompt: String, timeout: TimeInterval) async throws -> String { "" }
    }

    func testRenderEveryWindowInBothAppearancesAndAtItsMinimum() throws {
        guard let directory = ProcessInfo.processInfo.environment["TINYVOICE_WINDOW_AUDIT_OUT"] else {
            throw XCTSkip("Set TINYVOICE_WINDOW_AUDIT_OUT for synthetic native-window renders")
        }
        let output = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("ui-audit-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let store = MeetingStore(rootDirectory: scratch.appendingPathComponent("Meetings"))
        let start = Date(timeIntervalSince1970: 1_788_681_600)
        let session = try store.startSession(now: start)
        let segments = (0..<12).map { index in
            MeetingSegment(
                segmentID: "audit-\(index)", meetingID: session.id,
                speakerID: index.isMultiple(of: 2) ? "You" : "Speaker 1", profileID: nil,
                startMs: index * 8_000, endMs: index * 8_000 + 7_000,
                text: index.isMultiple(of: 2)
                    ? "Review the GitHub release notes and keep the Ukrainian transcript unchanged."
                    : "Погоджено. Після перевірки підготуємо короткий список наступних задач.",
                textEdited: nil, language: nil, sttConfidence: nil, diarizationConfidence: nil,
                isPartial: false, lane: index.isMultiple(of: 2) ? .mic : .system, chunkIndex: index
            )
        }
        try store.writeSegments(segments, for: session.id)
        _ = try store.finish(session: session, now: start.addingTimeInterval(120))
        _ = try store.writeSummary("Release review\n\nCheck the release notes, preserve the original languages, and prepare the next tasks.", session: session)
        let database = try KnowledgeStore(databaseURL: scratch.appendingPathComponent("knowledge.sqlite"))
        _ = try database.importMeetings(from: store)
        let settings = SettingsWindowController(window: SettingsWindowController.makeWindow())
        settings.rebuildTabs(definitions: settingsFixture())
        let meetings = MeetingWindowController(browser: MeetingBrowser(store: store))
        meetings.buildPanel()
        meetings.libraryDidBecomeVisible()
        let memory = MemoryWindowController(engine: WhisperEngine(), corrector: TextCorrector(termFixer: TermFixer(glossary: .init(terms: [], aliases: [:]))))
        memory.buildPanel()
        let knowledge = KnowledgeWindowController(browser: KnowledgeBrowser(store: database))
        knowledge.buildPanel()
        let voices = SpeakerNamingWindowController(directory: SpeakerDirectory())
        voices.buildPanel()
        let live = LiveMeetingWindowController(browser: MeetingBrowser(store: store), rollingSummaryModel: NoModel())
        live.buildPanel()
        let questions = (0..<20).map { index in
            AssistantObservations.QuestionObservation(
                segment: AssistantContext.SegmentItem(meetingID: session.id, segmentID: "audit-\(index)",
                    speaker: "You", startMs: index * 1_000,
                    text: "Which release check should we finish next?"), anchorSegmentID: "audit-\(index)"
            )
        }
        live.updateAssistantPreview(modeState: AssistantModeState(level: .answering),
            observations: AssistantObservations(topic: nil, unansweredQuestions: questions, contradictions: []))
        let about = AboutWindowController()
        let fixtureBundleURL = scratch.appendingPathComponent("Audit.bundle")
        try FileManager.default.createDirectory(at: fixtureBundleURL, withIntermediateDirectories: true)
        let fixtureInfo = ["CFBundleDisplayName": "tinyVoice", "CFBundleShortVersionString": "audit",
                           "CFBundleVersion": "not installed", "CFBundleIdentifier": "tinyvoice.audit.fixture"]
        try PropertyListSerialization.data(fromPropertyList: fixtureInfo, format: .xml, options: 0)
            .write(to: fixtureBundleURL.appendingPathComponent("Info.plist"))
        let fixtureBundle = try XCTUnwrap(Bundle(url: fixtureBundleURL))
        let brand = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/Brand/15-waiting.png")
        if let window = about.window {
            WindowChrome.install(content: AboutWindowController.buildContentView(brandImage: NSImage(contentsOf: brand), bundle: fixtureBundle), in: window)
        }
        let suiteName = "tinyvoice.ui-audit.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let libraryMeetings = MeetingWindowController(browser: MeetingBrowser(store: store))
        let library = LibraryWindowController(sections: [.meetings: libraryMeetings], defaults: defaults,
            knowledgeDatabaseURL: scratch.appendingPathComponent("knowledge.sqlite"))
        library.build()
        library.select(.meetings)

        let windows: [(String, NSWindow?)] = [
            ("settings", settings.window), ("library", library.window),
            ("meetings", meetings.panel), ("memory", memory.panel),
            ("knowledge", knowledge.panel), ("voices", voices.panel),
            ("live-agent", live.panel), ("about", about.window)
        ]
        defer { windows.forEach { $0.1?.close() } }
        for (name, optionalWindow) in windows {
            let window = try XCTUnwrap(optionalWindow, "Missing \(name) window")
            let content = try XCTUnwrap(WindowChrome.content(in: window))
            window.contentView = WindowSurface(content: content, reduceTransparency: true)
            let originalSize = window.frame.size
            for (sizeName, size) in [("default", originalSize), ("minimum", window.minSize)] {
                if size.width > 0, size.height > 0 {
                    window.setFrame(NSRect(origin: window.frame.origin, size: size), display: false)
                }
                for (appearanceName, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                    window.appearance = NSAppearance(named: appearance)
                    window.layoutIfNeeded()
                    window.contentView?.layoutSubtreeIfNeeded()
                    let root = try XCTUnwrap(window.contentView)
                    XCTAssertGreaterThan(root.bounds.width, 100)
                    XCTAssertGreaterThan(root.bounds.height, 100)
                    let image = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: root.bounds))
                    root.cacheDisplay(in: root.bounds, to: image)
                    let png = try XCTUnwrap(image.representation(using: .png, properties: [:]))
                    let url = output.appendingPathComponent("\(name)-\(sizeName)-\(appearanceName)-opaque-layout.png")
                    try png.write(to: url)
                    print("WINDOW_AUDIT \(name) \(sizeName) \(appearanceName) \(image.pixelsWide)x\(image.pixelsHigh)")
                }
            }
        }
        withExtendedLifetime([settings, meetings, memory, knowledge, voices, live, about, library] as [AnyObject]) {}
    }

    private func settingsFixture() -> [SettingsWindowController.TabDefinition] {
        func choice(_ title: String, _ values: [String]) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let menu = NSMenu()
            for (index, value) in values.enumerated() {
                let option = NSMenuItem(title: value, action: nil, keyEquivalent: "")
                option.state = index == 0 ? .on : .off
                menu.addItem(option)
            }
            item.submenu = menu
            return item
        }
        let rows = [choice("Trigger key", ["Left Control", "Choose another key"]),
                    choice("Microphone", ["MacBook Microphone", "Automatic"]),
                    choice("Transcription", ["Fast local", "Whisper Medium"]),
                    choice("Language", ["Auto (multilingual)", "Українська", "English", "Русский"])]
        return SettingsWindowController.tabTitles.map { title in
            SettingsWindowController.TabDefinition(identifier: title, title: title, items: rows.map { $0.copy() as! NSMenuItem })
        }
    }
}
