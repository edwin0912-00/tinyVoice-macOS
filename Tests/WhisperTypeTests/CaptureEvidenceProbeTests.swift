import AVFoundation
import XCTest
@testable import AEDWhisper

/// Produces the two files `scripts/gates/check-capture.sh` measures:
/// `loop/evidence/capture-mic.wav` (3s from the default microphone, via
/// `AudioRecorder`) and `loop/evidence/capture-system.wav` (3s from system
/// audio, via `SystemAudioTap`). The gate used to pass a run whose own
/// capture call had already torn its audio session down - two files that
/// existed and were long enough, but neither was ever proven to hold real
/// signal. This is how a person produces real evidence for that gate with
/// one command, instead of hand-wiring a capture:
///
///   TINYVOICE_PROBE=1 swift test -Xcc -fmodules-cache-path=/tmp/aed-modules \
///     --filter CaptureEvidenceProbeTests
///
/// Deliberately does not assert on peak amplitude itself - that assertion
/// belongs to `check-capture.sh`, which is the thing this test's whole
/// purpose is to hand real files to. Run it, then run the gate.
final class CaptureEvidenceProbeTests: XCTestCase {

    private var evidenceDirectory: URL {
        // #filePath is .../Tests/WhisperTypeTests/CaptureEvidenceProbeTests.swift,
        // so climbing two levels lands on the repo root, matching how the
        // gate itself locates loop/evidence relative to its own location.
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("loop/evidence")
    }

    func testRecordsBothEvidenceLanes() async throws {
        guard ProcessInfo.processInfo.environment["TINYVOICE_PROBE"] == "1" else {
            throw XCTSkip("set TINYVOICE_PROBE=1 - this records real audio for 3s+3s")
        }

        try FileManager.default.createDirectory(at: evidenceDirectory, withIntermediateDirectories: true)
        let micDestination = evidenceDirectory.appendingPathComponent("capture-mic.wav")
        let systemDestination = evidenceDirectory.appendingPathComponent("capture-system.wav")

        // --- Mic lane: AudioRecorder into a scratch directory, then copied
        // to the evidence path - AudioRecorder always names its own files
        // (RecordingStore.makeRecordingURL), so it cannot write directly to
        // capture-mic.wav.
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("capture-evidence-probe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let recorder = AudioRecorder(recordingStore: RecordingStore(directory: scratch))
        XCTAssertTrue(recorder.startRecording(), "mic recording failed to start - check microphone permission")
        try await Task.sleep(nanoseconds: 3_000_000_000)
        let recordedURL: URL? = await withCheckedContinuation { cont in
            recorder.stopRecording { cont.resume(returning: $0) }
        }
        guard let recordedURL else {
            XCTFail("AudioRecorder produced no file - mic capture failed")
            return
        }
        try? FileManager.default.removeItem(at: micDestination)
        try FileManager.default.copyItem(at: recordedURL, to: micDestination)
        print("CaptureEvidenceProbeTests: wrote \(micDestination.path)")

        // --- System lane: SystemAudioTap writes straight to the evidence
        // path, same as production use.
        let availability = SystemAudioTap.probe()
        guard availability == .available else {
            XCTFail("system audio tap not available on this machine: \(availability) - grant Screen Recording and retry")
            return
        }
        let tap = SystemAudioTap()
        try? FileManager.default.removeItem(at: systemDestination)
        try tap.start(writingTo: systemDestination)
        XCTAssertTrue(tap.isRunning)
        try await Task.sleep(nanoseconds: 3_000_000_000)
        tap.stop()
        XCTAssertFalse(tap.isRunning)
        print("CaptureEvidenceProbeTests: wrote \(systemDestination.path)")

        XCTAssertTrue(FileManager.default.fileExists(atPath: micDestination.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: systemDestination.path))
    }
}
