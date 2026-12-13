import XCTest
@testable import AEDWhisper

/// What is proven here, and what is not.
///
/// This only proves that `preferredInputDeviceUID` persists through an
/// injected `UserDefaults` suite - never `.standard` - the same round trip
/// `SoundFeedbackTests` proves for the sound theme and effects volume.
///
/// Actually starting a recording (`startRecording()` / `stopRecording(_:)`)
/// is not exercised anywhere in this suite: the default path opens a real
/// microphone through `AVAudioRecorder`, and the pinned path
/// (`startPinnedRecording(deviceID:)`) opens a real `AVAudioEngine` against a
/// real Core Audio device id. Both need real audio hardware and real
/// microphone permission to do anything meaningful, which this project's
/// tests must not depend on - nobody has verified either recording path, or
/// the fallback from a pinned device to the default one, against a running
/// app. `AudioInputDeviceResolverTests`-equivalent coverage for "a pinned id
/// that no longer exists resolves to the system default" lives in
/// `AudioInputDevicesTests`, at the pure level that logic actually runs at.
final class AudioRecorderTests: XCTestCase {

    func testPreferredInputDeviceUIDRoundTripsThroughAnInjectedSuiteAndDefaultsToAutomatic() throws {
        let suiteName = "WhisperType.AudioRecorderTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }

        let tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AudioRecorderTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDirectory) }
        let store = RecordingStore(directory: tempDirectory, defaults: suite)

        let recorder = AudioRecorder(recordingStore: store, defaults: suite)

        // Automatic (nil) until something is pinned - today's unchanged
        // behaviour.
        XCTAssertNil(recorder.preferredInputDeviceUID)

        recorder.preferredInputDeviceUID = "some-usb-microphone-uid"
        XCTAssertEqual(recorder.preferredInputDeviceUID, "some-usb-microphone-uid")
        XCTAssertEqual(suite.string(forKey: "audio.input.pinnedDeviceUID.v1"), "some-usb-microphone-uid")

        // A second recorder reading the same suite sees the identical pin -
        // this is the round trip, not just an in-memory echo.
        let reopened = AudioRecorder(recordingStore: store, defaults: suite)
        XCTAssertEqual(reopened.preferredInputDeviceUID, "some-usb-microphone-uid")

        // Clearing the pin (choosing "Automatic" again) removes it.
        recorder.preferredInputDeviceUID = nil
        XCTAssertNil(recorder.preferredInputDeviceUID)
        XCTAssertNil(suite.string(forKey: "audio.input.pinnedDeviceUID.v1"))
    }
}
