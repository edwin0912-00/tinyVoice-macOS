import AppKit
import XCTest
@testable import AEDWhisper

final class MeetingPhraseEndSettingsTests: XCTestCase {
    private func withDefaults(_ body: (UserDefaults) -> Void) {
        let name = "tinyvoice-phrase-end-switch-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        body(defaults)
    }

    func testDefaultIsOffAndOtherOptInsDoNotEnableIt() {
        withDefaults { defaults in
            defaults.set(true, forKey: "meeting.polish.enabled")
            LivePhraseSemanticSettings.setChoice(.codex, defaults: defaults)
            XCTAssertFalse(MeetingPhraseEndSettings.enabled(defaults: defaults))
            XCTAssertNil(defaults.object(forKey: MeetingPhraseEndSettings.key))
            MeetingPhraseEndSettings.setEnabled(true, defaults: defaults)
            XCTAssertTrue(MeetingPhraseEndSettings.enabled(defaults: defaults))
            MeetingPhraseEndSettings.setEnabled(false, defaults: defaults)
            XCTAssertFalse(MeetingPhraseEndSettings.enabled(defaults: defaults))
        }
    }

    @MainActor
    func testSwitchReflectsExplicitChoiceAndStaysOutOfEssentials() {
        withDefaults { defaults in
            let app = AppDelegate()
            XCTAssertEqual(app.phraseEndMenuItem(defaults: defaults).state, .off)
            MeetingPhraseEndSettings.setEnabled(true, defaults: defaults)
            XCTAssertEqual(app.phraseEndMenuItem(defaults: defaults).state, .on)
            XCTAssertFalse(app.essentialMenuItems().contains { $0.title.contains("Phrase-end") })
        }
    }
}
