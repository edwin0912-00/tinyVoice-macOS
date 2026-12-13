import XCTest
import AVFoundation
@testable import AEDWhisper

/// How much of a take the recorder loses at the start. Holds of about one
/// second on 3 September produced files of 0.34 s and 0.60 s, and the word
/// spoken in them came back as "Major." - the model was given the tail of
/// the word. This measures the start latency directly instead of arguing
/// about it: record for exactly `holdSeconds` of wall clock, read the file.
///
///   TINYVOICE_PROBE=1 swift test --filter RecorderStartLatencyProbeTests
final class RecorderStartLatencyProbeTests: XCTestCase {
    func testStartLatency() async throws {
        guard ProcessInfo.processInfo.environment["TINYVOICE_PROBE"] == "1" else {
            throw XCTSkip("set TINYVOICE_PROBE=1")
        }
        let holdSeconds = 1.0
        var lost: [Double] = []
        for _ in 0..<5 {
            let recorder = AudioRecorder(recordingStore: RecordingStore())
            if ProcessInfo.processInfo.environment["TINYVOICE_WARM"] == "1" {
                recorder.prepareNextTake()
                try await Task.sleep(nanoseconds: 300_000_000)
            }
            let t0 = Date()
            XCTAssertTrue(recorder.startRecording())
            try await Task.sleep(nanoseconds: UInt64(holdSeconds * 1_000_000_000))
            let url: URL? = await withCheckedContinuation { cont in
                recorder.stopRecording { cont.resume(returning: $0) }
            }
            let held = Date().timeIntervalSince(t0)
            guard let url else { XCTFail("no file"); return }
            let file = try AVAudioFile(forReading: url)
            let seconds = Double(file.length) / file.fileFormat.sampleRate
            lost.append(held - seconds)
            print(String(format: "PROBE held=%.3fs  file=%.3fs  lost=%.3fs", held, seconds, held - seconds))
            try? FileManager.default.removeItem(at: url)
        }
        print(String(format: "PROBE lost at start: min=%.3f max=%.3f", lost.min()!, lost.max()!))
    }
}
