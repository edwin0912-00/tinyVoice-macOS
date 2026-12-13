import XCTest
@testable import AEDWhisper

/// What is proven here, and what is not.
///
/// `AudioInputDeviceLister.listInputDevices()` calls real Core Audio
/// (`kAudioHardwarePropertyDevices`) and is never called from this suite for
/// that reason - a test that called it would be proving something about
/// whatever hardware happens to be attached to the machine running the
/// suite, not about this code. Everything below exercises the pure parts
/// instead: `AudioInputDeviceResolver.resolve`, which decides whether a
/// pinned device is still connected, and `AudioInputDeviceMenuBuilder.rows`,
/// which turns a device list - including an empty one - into menu rows
/// without ever touching Core Audio.
///
/// Not proven anywhere in this project: that pinning a device through
/// `AudioRecorder.startPinnedRecording(deviceID:)` actually redirects
/// capture away from the system default. That needs a second real input
/// device plugged into whatever Mac runs the app - nobody has verified it
/// against real hardware.
final class AudioInputDevicesTests: XCTestCase {

    private let builtIn = AudioInputDevice(id: 1, uid: "built-in-mic", name: "Built-in Microphone")
    private let airpods = AudioInputDevice(id: 2, uid: "airpods-uid", name: "Viktor's AirPods Pro")

    // MARK: - Resolver

    func testResolveIsAutomaticWhenNothingIsPinned() {
        XCTAssertNil(AudioInputDeviceResolver.resolve(pinnedUID: nil, available: [builtIn, airpods]))
    }

    func testResolveIsAutomaticWhenPinnedUIDIsEmpty() {
        XCTAssertNil(AudioInputDeviceResolver.resolve(pinnedUID: "", available: [builtIn, airpods]))
    }

    func testResolveFindsThePinnedDeviceWhenItIsStillConnected() {
        XCTAssertEqual(
            AudioInputDeviceResolver.resolve(pinnedUID: airpods.uid, available: [builtIn, airpods]),
            airpods
        )
    }

    /// The requirement this whole feature exists to satisfy: a pinned device
    /// id that no longer exists must resolve to the system default (`nil`),
    /// not to nothing found and a broken recording.
    func testAPinnedDeviceThatNoLongerExistsResolvesToTheSystemDefault() {
        XCTAssertNil(AudioInputDeviceResolver.resolve(pinnedUID: "unplugged-usb-mic", available: [builtIn]))
    }

    func testResolveAgainstAnEmptyDeviceListIsAutomaticNotACrash() {
        XCTAssertNil(AudioInputDeviceResolver.resolve(pinnedUID: airpods.uid, available: []))
        XCTAssertNil(AudioInputDeviceResolver.resolve(pinnedUID: nil, available: []))
    }

    // MARK: - Menu rows (the pure part of enumeration)

    /// The device list Core Audio hands back can be empty - no microphone
    /// attached, every input muted at the OS level, a sandboxed machine with
    /// no audio hardware at all - and that must never be treated as a fault.
    /// "Automatic" alone, selected, is the sane answer.
    func testRowsWithAnEmptyDeviceListIsJustAutomaticSelected() {
        let rows = AudioInputDeviceMenuBuilder.rows(pinnedUID: nil, available: [])
        XCTAssertEqual(rows, [AudioInputDeviceMenuBuilder.Row(uid: AudioRecorder.systemDefaultUID, name: "Automatic", isSelected: true)])
    }

    func testRowsWithAnEmptyDeviceListAndAStalePinIsStillJustAutomaticSelected() {
        let rows = AudioInputDeviceMenuBuilder.rows(pinnedUID: "anything", available: [])
        XCTAssertEqual(rows, [AudioInputDeviceMenuBuilder.Row(uid: AudioRecorder.systemDefaultUID, name: "Automatic", isSelected: true)])
    }

    func testRowsListsAutomaticFirstThenEveryDeviceInOrder() {
        let rows = AudioInputDeviceMenuBuilder.rows(pinnedUID: nil, available: [builtIn, airpods])
        XCTAssertEqual(rows.map(\.name), ["Automatic", builtIn.name, airpods.name])
        XCTAssertTrue(rows[0].isSelected)
        XCTAssertFalse(rows[1].isSelected)
        XCTAssertFalse(rows[2].isSelected)
    }

    func testRowsMarksThePinnedDeviceSelectedAndNothingElse() {
        let rows = AudioInputDeviceMenuBuilder.rows(pinnedUID: airpods.uid, available: [builtIn, airpods])
        XCTAssertEqual(rows.filter(\.isSelected).map(\.name), [airpods.name])
    }
}
