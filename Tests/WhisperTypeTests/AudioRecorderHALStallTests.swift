import XCTest
@testable import AEDWhisper

/// A stalled Core Audio call must not hang the app. On 4 September the main
/// thread waited over two minutes inside the pinned input's engine bring-up
/// and the key release was never seen; this pins the bound.
final class AudioRecorderHALStallTests: XCTestCase {

    func testAStalledPinnedInputGivesUpWithinTheTimeout() throws {
        try RealAudio.required("the real microphone")
        let name = "recorder-hal-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        defer { defaults.removePersistentDomain(forName: name) }
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let recorder = AudioRecorder(recordingStore: RecordingStore(directory: scratch), defaults: defaults)
        recorder.preferredInputDeviceUID = "BuiltInMicrophoneDevice"
        recorder.simulatedHALStall = 10

        let t0 = Date()
        _ = recorder.startRecording()
        let elapsed = Date().timeIntervalSince(t0)
        // The pinned path gave up at the timeout; whatever the default path
        // did afterwards, the call returned promptly instead of hanging.
        // Two bounded attempts, not one: the pinned path gives up at
        // `halTimeout`, then the default path's own `prepareToRecord` and
        // `record` are bounded by the same figure. Measured 5 September:
        // 4.16 s on this machine. What matters is that it is bounded at all -
        // it was twelve minutes before both halves were closed.
        XCTAssertLessThan(elapsed, AudioRecorder.halTimeout * 2 + 1.5, "startRecording blocked for \(elapsed) s")
        XCTAssertGreaterThanOrEqual(elapsed, AudioRecorder.halTimeout - 0.2)
        recorder.stopRecording { _ in }
    }
}

/// The pinned path is warmed too. It was not, and the cost showed up as
/// 1.38 s of a take lost after an idle spell (4 September).
extension AudioRecorderHALStallTests {
    func testPreparingWarmsThePinnedPathAsWell() throws {
        try RealAudio.required("the real microphone")
        let name = "recorder-warm-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        defer { defaults.removePersistentDomain(forName: name) }
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let recorder = AudioRecorder(recordingStore: RecordingStore(directory: scratch), defaults: defaults)
        recorder.preferredInputDeviceUID = "BuiltInMicrophoneDevice"
        recorder.prepareNextTake()
        let warmed = expectation(description: "warm-up ran")
        DispatchQueue.global().asyncAfter(deadline: .now() + AudioRecorder.halTimeout * 2) {
            if recorder.pinnedWarmUpCount >= 1 { warmed.fulfill() }
        }
        wait(for: [warmed], timeout: AudioRecorder.halTimeout * 3 + 2)
    }
}

/// A pin that names the system's own default input needs no engine: the
/// engine path is for the AirPods case only. Measured 5 September: 34.6% CPU
/// at idle from an abandoned, spinning `inputNode` call on a pin that was the
/// default device all along.
extension AudioRecorderHALStallTests {
    func testAPinOnTheDefaultDeviceNeedsNoEngine() {
        XCTAssertFalse(AudioRecorder.pinNeedsEngine(pinnedUID: "BuiltInMicrophoneDevice", defaultInputUID: "BuiltInMicrophoneDevice"))
        XCTAssertTrue(AudioRecorder.pinNeedsEngine(pinnedUID: "BuiltInMicrophoneDevice", defaultInputUID: "AirPods-UID"))
        XCTAssertTrue(AudioRecorder.pinNeedsEngine(pinnedUID: "BuiltInMicrophoneDevice", defaultInputUID: nil),
                      "an unreadable default is treated as different, never as a reason to skip the pin")
    }
}

/// The key press never asks Core Audio which device is the default: it reads
/// a cache filled on the HAL queue. A provider that hangs must not delay
/// `startRecording` at all (judge-1's third blocking item, 5 September).
extension AudioRecorderHALStallTests {
    func testAHangingDefaultDeviceLookupNeverDelaysTheKeyPress() {
        let name = "recorder-default-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        defer { defaults.removePersistentDomain(forName: name) }
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let recorder = AudioRecorder(recordingStore: RecordingStore(directory: scratch), defaults: defaults)
        recorder.defaultInputUIDProvider = { Thread.sleep(forTimeInterval: 30); return "never" }
        recorder.preferredInputDeviceUID = "BuiltInMicrophoneDevice"
        recorder.simulatedHALStall = 0
        let t0 = Date()
        recorder.refreshDefaultInputUID()
        _ = recorder.pinNeedsEngineForTesting
        XCTAssertLessThan(Date().timeIntervalSince(t0), 1.0, "reading the decision must not wait on the provider")
        recorder.stopRecording { _ in }
    }
}

/// The Mac's own microphone is the input unless a person picks another by
/// hand; "Automatic" is itself a hand-picked choice. Owner's rule, 5 September.
extension AudioRecorderHALStallTests {
    func testNothingStoredMeansTheBuiltInMicrophone() {
        XCTAssertEqual(AudioRecorder.resolvePreference(stored: nil, builtIn: "BuiltInMicrophoneDevice"), "BuiltInMicrophoneDevice")
        XCTAssertNil(AudioRecorder.resolvePreference(stored: AudioRecorder.systemDefaultUID, builtIn: "BuiltInMicrophoneDevice"),
                     "Automatic, chosen by hand, follows the system default")
        XCTAssertEqual(AudioRecorder.resolvePreference(stored: "AirPods-UID", builtIn: "BuiltInMicrophoneDevice"), "AirPods-UID")
        XCTAssertNil(AudioRecorder.resolvePreference(stored: nil, builtIn: nil), "before the built-in mic is known there is nothing to pin yet")
    }

    func testTheMenuSelectsTheBuiltInMicrophoneWhenNothingIsStored() {
        let devices = [
            AudioInputDevice(id: 1, uid: "AirPods-UID", name: "AirPods"),
            AudioInputDevice(id: 2, uid: "BuiltInMicrophoneDevice", name: "MacBook Pro Microphone", isBuiltIn: true)
        ]
        let rows = AudioInputDeviceMenuBuilder.rows(pinnedUID: nil, available: devices)
        XCTAssertEqual(rows.first?.name, "Automatic")
        XCTAssertFalse(rows.first!.isSelected)
        XCTAssertTrue(rows.first { $0.uid == "BuiltInMicrophoneDevice" }!.isSelected)
        let automatic = AudioInputDeviceMenuBuilder.rows(pinnedUID: AudioRecorder.systemDefaultUID, available: devices)
        XCTAssertTrue(automatic.first!.isSelected, "Automatic chosen by hand is shown as chosen")
    }
}
