import AVFoundation
import CoreAudio
import XCTest
@testable import AEDWhisper

@MainActor
final class MeetingRecorderDeviceTests: XCTestCase {

    private func makeRecorder(
        stored: String?,
        defaultUID: String? = "AirPods-UID",
        builtInUID: String? = "BuiltInMicrophoneDevice",
        devices: [AudioInputDevice]? = nil
    ) -> (MeetingRecorder, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeetingRecorderDeviceTests-\(UUID().uuidString)", isDirectory: true)
        let store = MeetingStore(rootDirectory: root)
        let recorder = MeetingRecorder(store: store)

        recorder.storedPreferenceProvider = { stored }
        recorder.defaultInputUIDProvider = { defaultUID }
        recorder.builtInUIDProvider = { builtInUID }

        let list = devices ?? [
            AudioInputDevice(id: 1, uid: "BuiltInMicrophoneDevice", name: "MacBook Pro Microphone", isBuiltIn: true),
            AudioInputDevice(id: 2, uid: "AirPods-UID", name: "AirPods", isBuiltIn: false),
            AudioInputDevice(id: 3, uid: "USB-Mic-UID", name: "Yeti Stereo Microphone", isBuiltIn: false)
        ]
        recorder.deviceListProvider = { list }
        return (recorder, root)
    }

    /// Test 1: Nil stored preference resolves to built-in mic. When the default
    /// input device differs (e.g. AirPods are connected), it selects `.pinned`
    /// and logs "built-in by default".
    func testResolvePreferenceNilStoredSelectsBuiltInMicrophone() {
        let (recorder, root) = makeRecorder(stored: nil, defaultUID: "AirPods-UID")
        defer { try? FileManager.default.removeItem(at: root) }

        let resolution = recorder.resolveCaptureDevice()
        XCTAssertEqual(resolution.why, "built-in by default")
        XCTAssertEqual(resolution.targetUID, "BuiltInMicrophoneDevice")
        XCTAssertEqual(resolution.path, .pinned(uid: "BuiltInMicrophoneDevice"))
        XCTAssertEqual(resolution.logMessage, "input device: BuiltInMicrophoneDevice (built-in by default)")
    }

    /// Test 2: Stored choice UID selects `.pinned` when default differs,
    /// logging "stored choice <UID>".
    func testResolvePreferenceStoredChoiceUIDSelectsPinnedCapture() {
        let (recorder, root) = makeRecorder(stored: "USB-Mic-UID", defaultUID: "AirPods-UID")
        defer { try? FileManager.default.removeItem(at: root) }

        let resolution = recorder.resolveCaptureDevice()
        XCTAssertEqual(resolution.why, "stored choice USB-Mic-UID")
        XCTAssertEqual(resolution.targetUID, "USB-Mic-UID")
        XCTAssertEqual(resolution.path, .pinned(uid: "USB-Mic-UID"))
        XCTAssertEqual(resolution.logMessage, "input device: USB-Mic-UID (stored choice USB-Mic-UID)")
    }

    /// Test 3: System default chosen by hand (AudioRecorder.systemDefaultUID sentinel)
    /// selects `.default` capture and logs "system default by choice".
    func testResolvePreferenceSystemDefaultUIDSelectsDefaultCapture() {
        let (recorder, root) = makeRecorder(stored: AudioRecorder.systemDefaultUID, defaultUID: "AirPods-UID")
        defer { try? FileManager.default.removeItem(at: root) }

        let resolution = recorder.resolveCaptureDevice()
        XCTAssertEqual(resolution.why, "system default by choice")
        XCTAssertEqual(resolution.targetUID, "AirPods-UID")
        XCTAssertEqual(resolution.path, .default)
        XCTAssertEqual(resolution.logMessage, "input device: AirPods-UID (system default by choice)")
    }

    /// Test 4: Stalled pin times out within bounded duration (halTimeout)
    /// and falls back to default capture, logging the stall.
    func testPinnedCaptureStallFallsBackToDefaultWithinTimeout() {
        let (recorder, root) = makeRecorder(stored: "USB-Mic-UID", defaultUID: "AirPods-UID")
        defer { try? FileManager.default.removeItem(at: root) }

        recorder.halTimeout = 0.1
        recorder.simulatedHALStall = 0.35

        let start = Date()
        let started = recorder.startPinnedCaptureBounded(pinnedUID: "USB-Mic-UID")
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertFalse(started, "stalled pinned capture must return false and fall back")
        XCTAssertLessThan(elapsed, 0.3, "must timeout at ~0.1 s without waiting for 0.35 s stall")
    }

    /// Test 5: Resolution when default input is the built-in mic selects `.default`.
    func testResolvePreferenceNilStoredWhenDefaultIsBuiltInSelectsDefaultCapture() {
        let (recorder, root) = makeRecorder(stored: nil, defaultUID: "BuiltInMicrophoneDevice")
        defer { try? FileManager.default.removeItem(at: root) }

        let resolution = recorder.resolveCaptureDevice()
        XCTAssertEqual(resolution.why, "built-in by default")
        XCTAssertEqual(resolution.targetUID, "BuiltInMicrophoneDevice")
        XCTAssertEqual(resolution.path, .default)
        XCTAssertEqual(resolution.logMessage, "input device: BuiltInMicrophoneDevice (built-in by default)")
    }

    /// Test 6: Stored choice when default matches the stored choice selects `.default`.
    func testResolvePreferenceStoredChoiceMatchingDefaultSelectsDefaultCapture() {
        let (recorder, root) = makeRecorder(stored: "USB-Mic-UID", defaultUID: "USB-Mic-UID")
        defer { try? FileManager.default.removeItem(at: root) }

        let resolution = recorder.resolveCaptureDevice()
        XCTAssertEqual(resolution.why, "stored choice USB-Mic-UID")
        XCTAssertEqual(resolution.targetUID, "USB-Mic-UID")
        XCTAssertEqual(resolution.path, .default)
        XCTAssertEqual(resolution.logMessage, "input device: USB-Mic-UID (stored choice USB-Mic-UID)")
    }

    /// Test 7: When pinned capture is started, AVAudioEngine live mic tap is
    /// NEVER started (decision 106: never touch AirPods).
    func testStartPinnedCaptureBypassesLiveMicEngine() {
        let (recorder, root) = makeRecorder(stored: "USB-Mic-UID", defaultUID: "AirPods-UID")
        defer { try? FileManager.default.removeItem(at: root) }

        recorder.pinnedCaptureStarter = { _ in true }
        recorder.customChunkStarter = { true }

        let started = recorder.start()
        XCTAssertTrue(started)
        XCTAssertTrue(recorder.isRecording)
        XCTAssertTrue(recorder.isPinnedCapture)
        XCTAssertNil(recorder.liveMicEngine, "AVAudioEngine live mic tap must NOT run when pinned capture is active")

        let stoppedSession = recorder.stop()
        XCTAssertNotNil(stoppedSession)
        XCTAssertFalse(recorder.isRecording)
        XCTAssertFalse(recorder.isPinnedCapture)
    }

    /// Test 8: Pinned chunk writing writes audio through PinnedChunkWriter
    /// and finishChunk produces a valid chunk file larger than systemWaveHeaderBytes.
    func testPinnedChunkWritingProducesValidFile() throws {
        let (recorder, root) = makeRecorder(stored: "USB-Mic-UID", defaultUID: "AirPods-UID")
        defer { try? FileManager.default.removeItem(at: root) }

        recorder.pinnedCaptureStarter = { _ in true }

        let started = recorder.start()
        XCTAssertTrue(started)
        XCTAssertTrue(recorder.isRecording)
        XCTAssertTrue(recorder.isPinnedCapture)

        // Synthesize audio buffer and append through pinnedWriter
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800))
        buffer.frameLength = 4_800
        let channelData = try XCTUnwrap(buffer.floatChannelData)
        for i in 0..<4_800 {
            channelData[0][i] = sin(Float(i) * 0.05)
        }

        recorder.pinnedWriter.append(buffer: buffer)

        var finishedChunkURL: URL?
        recorder.onChunkFinished = { _, _, url in
            finishedChunkURL = url
        }

        let session = recorder.stop()
        XCTAssertNotNil(session)
        XCTAssertNotNil(finishedChunkURL)

        if let chunkURL = finishedChunkURL {
            XCTAssertTrue(FileManager.default.fileExists(atPath: chunkURL.path))
            let attributes = try FileManager.default.attributesOfItem(atPath: chunkURL.path)
            let size = try XCTUnwrap(attributes[.size] as? Int)
            XCTAssertGreaterThan(size, MeetingRecorder.systemWaveHeaderBytes)
        }
    }
}
