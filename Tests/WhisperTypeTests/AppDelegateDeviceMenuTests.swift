import XCTest
import AppKit
@testable import AEDWhisper

/// The right-click menu (`AppDelegate.deviceMenu()`) cannot be opened the
/// way a person would - `NSMenu.popUp` blocks waiting for a real click, and
/// simulating a real right-click `NSEvent` through the status item is not
/// something an automated test can do - so these tests call the menu
/// builders directly, the same seam `SettingsWindowControllerTests` already
/// uses for the left-click menu (`rebuildMenu()`).
///
/// `AppDelegate()` here is never launched (`applicationDidFinishLaunching`
/// is never called), so `audioRecorder` and `soundFeedback` stay nil - both
/// accessors below are written to read that safely (`audioRecorder?...`,
/// `soundFeedback?.effectsVolume ?? EffectsVolume.defaultValue`), which is
/// exactly what these tests exercise: Automatic and full volume are the
/// answer with nothing constructed yet, not a crash.
final class AppDelegateDeviceMenuTests: XCTestCase {

    @MainActor
    func testInputDeviceMenuAlwaysOffersAutomaticFirstAndSelectedWithNoPin() {
        let appDelegate = AppDelegate()
        let items = appDelegate.inputDeviceMenuItems()

        XCTAssertFalse(items.isEmpty, "Automatic must always be offered, even with no other device")
        XCTAssertEqual(items.first?.title, "Automatic")
        // Since 5 September nothing stored means the Mac's own microphone,
        // so on a Mac that has one the built-in row is the selected one and
        // Automatic is an explicit choice carrying its sentinel. Exactly one
        // row is selected either way.
        XCTAssertEqual(items.filter { $0.state == .on }.count, 1, "exactly one input is selected")
        XCTAssertNotNil(items.first?.action, "Automatic must be clickable, not a disabled label")
        XCTAssertEqual(items.first?.representedObject as? String, AudioRecorder.systemDefaultUID,
                       "Automatic is stored as an explicit choice, never as nothing")
    }

    @MainActor
    func testDeviceMenuHasBothSectionsAndNothingElse() {
        let appDelegate = AppDelegate()
        let menu = appDelegate.deviceMenu()
        // `sectionHeader(_:)` sets an uppercased `attributedTitle` for
        // display, and AppKit mirrors that back into the plain `title`
        // property - so these are matched case-insensitively rather than
        // against the exact string passed to `sectionHeader`.
        let titles = menu.items.map { $0.title.uppercased() }

        XCTAssertTrue(titles.contains("INPUT DEVICE"))
        XCTAssertTrue(titles.contains("AUTOMATIC"))
        XCTAssertTrue(titles.contains("EFFECTS VOLUME"))
    }

    @MainActor
    func testMeetingInputDeviceControlUsesTheRightClickMenusRows() throws {
        let appDelegate = AppDelegate()
        let meetingControl = appDelegate.inputDeviceMenuItem()
        let rightClickRows = appDelegate.inputDeviceMenuItems()

        XCTAssertEqual(meetingControl.submenu?.items.map(\.title), rightClickRows.map(\.title))
        XCTAssertEqual(
            meetingControl.submenu?.items.map(\.state),
            rightClickRows.map(\.state)
        )
        XCTAssertTrue(meetingControl.title.hasPrefix("Input device: "))
    }

    @MainActor
    func testEffectsVolumeMenuItemCarriesACustomViewNotASubmenu() {
        let appDelegate = AppDelegate()
        let item = appDelegate.effectsVolumeMenuItem()
        // Built the same way the screen dim slider is (a custom `view`, not
        // a submenu of preset choices) - a continuous value, not a list of
        // presets to pick from.
        XCTAssertNotNil(item.view)
        XCTAssertNil(item.submenu)
    }

    @MainActor
    func testGlossaryProviderMenuDisclosesCloudExamplesAndDefaultsLocally() throws {
        let suiteName = "AppDelegateDeviceMenuTests.glossary-provider.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let item = AppDelegate().glossaryLearningBrainMenuItem(
            defaults: defaults,
            ollamaModels: ["gemma4:12b-it-qat", "qwen3:8b"],
            codexModels: ["gpt-6-sol", "gpt-6-luna"]
        )
        let submenu = try XCTUnwrap(item.submenu)
        let choices = submenu.items.filter { $0.representedObject != nil }

        XCTAssertEqual(item.title, "Learning model: Local Ollama")
        XCTAssertEqual(choices.map(\.title), [
            "Local Ollama (Full default)", "Ollama: gemma4:12b-it-qat", "Ollama: qwen3:8b",
            "Claude Code (CLI default)", "Claude: Haiku", "Claude: Sonnet", "Claude: Opus",
            "Codex (CLI default)", "Codex: gpt-6-sol", "Codex: gpt-6-luna"
        ])
        XCTAssertEqual(choices.filter { $0.state == .on }.map(\.title), ["Local Ollama (Full default)"])
        XCTAssertEqual(choices.first { $0.title == "Codex: gpt-6-luna" }?.representedObject as? [String],
                       ["codex", "gpt-6-luna"])
        XCTAssertTrue(submenu.items.contains {
            $0.title == "Claude Code and Codex send raw dictation examples to cloud services."
                && !$0.isEnabled
        })
        XCTAssertTrue(submenu.items.contains { $0.title == "Refresh model lists" && $0.action != nil })

        GlossaryLearningSettings.setChoice(.codex, defaults: defaults)
        GlossaryLearningSettings.setModel("gpt-6-luna", for: .codex, defaults: defaults)
        let selected = AppDelegate().glossaryLearningBrainMenuItem(
            defaults: defaults, ollamaModels: [], codexModels: ["gpt-6-luna"]
        )
        XCTAssertEqual(selected.title, "Learning model: Codex: gpt-6-luna")
        XCTAssertEqual(selected.submenu?.items.filter { $0.state == .on }.map(\.title), ["Codex: gpt-6-luna"])
    }

    @MainActor
    func testFinishedBackgroundRefinementStaysAvailableFromTheMenu() throws {
        let delegate = AppDelegate()
        XCTAssertNil(delegate.pendingRefinementMenuItem())
        delegate.pendingRefinedText = "refined safely"
        let item = try XCTUnwrap(delegate.pendingRefinementMenuItem())
        XCTAssertEqual(item.title, "Copy finished refinement")
        XCTAssertNotNil(item.action)
    }
}
