import XCTest
import AppKit
@testable import AEDWhisper

/// `ScreenDimmer` covering every screen, not just the one under the
/// cursor - `loop/evidence/audit-function-20260904.md`, finding 4: `dim()`
/// used to call `activeScreen()` and create exactly one `NSWindow`, so on
/// any multi-display Mac every screen but the one under the mouse stayed
/// fully lit during dictation, the opposite of PROJECT.md's own
/// documented "dims ALL screens". `screenFrames` is injected (see
/// `ScreenDimmer.swift`'s own doc comment on that property, and why it is
/// frames rather than `NSScreen` instances - `NSScreen` has no public
/// initializer a test could use) so these tests can simulate 1 and 3
/// monitors with no real hardware.
final class ScreenDimmerTests: XCTestCase {

    /// `dimEnabled` reads `UserDefaults.standard` directly
    /// (`ScreenDimmer.swift`'s own "Persisted settings" section) with no
    /// injection point - out of scope for this pass, which only injects
    /// the screen list. Saving and restoring the one key these tests
    /// write keeps them from leaking a value into the shared defaults
    /// domain or depending on whatever an earlier run left there.
    private var savedDimEnabledObject: Any?

    override func setUpWithError() throws {
        savedDimEnabledObject = UserDefaults.standard.object(forKey: "dim.enabled")
    }

    override func tearDownWithError() throws {
        if let saved = savedDimEnabledObject {
            UserDefaults.standard.set(saved, forKey: "dim.enabled")
        } else {
            UserDefaults.standard.removeObject(forKey: "dim.enabled")
        }
    }

    private func makeFrames(_ count: Int) -> [CGRect] {
        (0..<count).map { CGRect(x: CGFloat($0) * 1920, y: 0, width: 1920, height: 1080) }
    }

    // MARK: - dim() creates one panel per screen

    func testDimCreatesOnePanelForASingleScreen() {
        let dimmer = ScreenDimmer()
        dimmer.dimEnabled = true
        dimmer.screenFrames = { self.makeFrames(1) }

        dimmer.dim()

        XCTAssertEqual(dimmer.overlayWindowCount, 1)
    }

    func testDimCreatesOnePanelPerScreenAcrossThreeScreens() {
        let dimmer = ScreenDimmer()
        dimmer.dimEnabled = true
        dimmer.screenFrames = { self.makeFrames(3) }

        dimmer.dim()

        XCTAssertEqual(dimmer.overlayWindowCount, 3)
    }

    // MARK: - undim() tears every panel down

    func testUndimLeavesZeroPanels() {
        let dimmer = ScreenDimmer()
        dimmer.dimEnabled = true
        dimmer.screenFrames = { self.makeFrames(3) }
        dimmer.dim()
        XCTAssertEqual(dimmer.overlayWindowCount, 3, "sanity check before undim")

        dimmer.undim()

        XCTAssertEqual(dimmer.overlayWindowCount, 0)
    }

    // MARK: - dim() does not accumulate

    /// `dim()` calls `removeAllOverlaysImmediately()` before creating new
    /// panels (its own body), specifically so a second `dim()` while the
    /// first is still up replaces rather than accumulates - a rapid
    /// double call (a stuck hotkey, a double-tap) must never leave two
    /// stacked panels per screen.
    func testCallingDimTwiceDoesNotDoubleUpPanels() {
        let dimmer = ScreenDimmer()
        dimmer.dimEnabled = true
        dimmer.screenFrames = { self.makeFrames(3) }

        dimmer.dim()
        dimmer.dim()

        XCTAssertEqual(dimmer.overlayWindowCount, 3)
    }
}
