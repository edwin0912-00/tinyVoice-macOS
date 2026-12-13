import AppKit
import XCTest
@testable import AEDWhisper

/// 30 October, the owner: the live meeting window "по стандарту не
/// активовуємо поки що". Closed unless asked for; the Meeting tab carries
/// the switch and a way to open it by hand during a meeting.
final class LiveMeetingWindowSettingsTests: XCTestCase {
    @MainActor
    func testTheWindowStaysClosedByDefaultAndTheSwitchPersists() {
        let defaults = UserDefaults(suiteName: "LiveMeetingWindowSettingsTests-\(UUID().uuidString)")!
        XCTAssertFalse(LiveMeetingWindowSettings.opensWithMeeting(defaults: defaults))
        LiveMeetingWindowSettings.setOpensWithMeeting(true, defaults: defaults)
        XCTAssertTrue(LiveMeetingWindowSettings.opensWithMeeting(defaults: defaults))
        LiveMeetingWindowSettings.setOpensWithMeeting(false, defaults: defaults)
        XCTAssertFalse(LiveMeetingWindowSettings.opensWithMeeting(defaults: defaults))
    }

    @MainActor
    func testTheMeetingTabDrawsTheSwitchWithItsThreeChoices() {
        let appDelegate = AppDelegate()
        let item = appDelegate.liveMeetingWindowMenuItem()
        XCTAssertTrue(item.title.hasPrefix("Meeting window: "), item.title)
        let titles = item.submenu?.items.map(\.title) ?? []
        XCTAssertEqual(titles.filter { !$0.isEmpty }, ["Opens with every meeting", "Stays closed; open it from here", "Open the meeting window now"])
        let openNow = item.submenu?.items.last
        XCTAssertEqual(openNow?.isEnabled, false, "nothing to open without a meeting recording")
    }
}
