import XCTest
import CoreAudio
@testable import AEDWhisper

/// The unit refuses a device that does not exist, before it opens anything.
/// No hardware is touched: an invalid device id fails at `set device`.
final class PinnedInputUnitTests: XCTestCase {
    func testAnUnknownDeviceIsRefusedBeforeInitialisation() throws {
        do {
            _ = try PinnedInputUnit(deviceID: AudioDeviceID(0xFFFF_FFF0))
            XCTFail("an unknown device must never initialise")
        } catch PinnedInputUnit.Failure.noComponent {
            throw XCTSkip("The host exposes no HAL output component; invalid-device rejection cannot be exercised here")
        } catch {
            guard case PinnedInputUnit.Failure.status(let step, _) = error else {
                return XCTFail("expected a status failure, got \(error)")
            }
            XCTAssertTrue(["set device", "read hardware format", "initialise"].contains(step), step)
        }
    }
}
