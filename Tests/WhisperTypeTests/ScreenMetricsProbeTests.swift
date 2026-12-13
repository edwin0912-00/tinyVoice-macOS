import XCTest
import AppKit

/// Prints the real geometry of the screen this runs on, so an animation that
/// traces the display's edge can be built from measurements rather than from
/// numbers somebody liked the look of.
final class ScreenMetricsProbeTests: XCTestCase {
    func testPrintScreenMetrics() throws {
        guard ProcessInfo.processInfo.environment["TINYVOICE_PROBE"] == "1" else {
            throw XCTSkip("set TINYVOICE_PROBE=1")
        }
        for screen in NSScreen.screens {
            print("SCREEN name=\(screen.localizedName)")
            print("SCREEN frame=\(screen.frame) scale=\(screen.backingScaleFactor)")
            print("SCREEN safeAreaInsets top=\(screen.safeAreaInsets.top) left=\(screen.safeAreaInsets.left) right=\(screen.safeAreaInsets.right) bottom=\(screen.safeAreaInsets.bottom)")
            print("SCREEN auxTopLeft=\(String(describing: screen.auxiliaryTopLeftArea))")
            print("SCREEN auxTopRight=\(String(describing: screen.auxiliaryTopRightArea))")
            // Not public API, but it is what the system itself uses to round
            // the display, and reading it is how this stops being a guess.
            let sel = NSSelectorFromString("_cornerRadius")
            if screen.responds(to: sel) {
                let value = (screen as AnyObject).value(forKey: "_cornerRadius")
                print("SCREEN cornerRadius=\(String(describing: value))")
            } else {
                print("SCREEN cornerRadius=unavailable")
            }
        }
    }
}
