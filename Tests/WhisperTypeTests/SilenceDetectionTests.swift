import XCTest
@testable import AEDWhisper

final class SilenceDetectionTests: XCTestCase {

    /// 16 kHz mono PCM16 WAV with a sine burst of `speechSeconds` followed by
    /// `silenceSeconds` of digital silence.
    private func makeWav(speechSeconds: Double, silenceSeconds: Double, amplitudeDB: Double) throws -> URL {
        let rate = 16_000
        let amplitude = pow(10.0, amplitudeDB / 20.0) * 32767.0
        var samples: [Int16] = []
        for i in 0..<Int(Double(rate) * speechSeconds) {
            let phase = 2.0 * Double.pi * 220.0 * Double(i) / Double(rate)
            samples.append(Int16(clamping: Int(sin(phase) * amplitude)))
        }
        samples.append(contentsOf: [Int16](repeating: 0, count: Int(Double(rate) * silenceSeconds)))

        var data = Data()
        let byteCount = samples.count * 2
        data.append(contentsOf: Array("RIFF".utf8))
        data.append(contentsOf: withUnsafeBytes(of: UInt32(36 + byteCount).littleEndian, Array.init))
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        data.append(contentsOf: withUnsafeBytes(of: UInt32(16).littleEndian, Array.init))
        data.append(contentsOf: withUnsafeBytes(of: UInt16(1).littleEndian, Array.init))
        data.append(contentsOf: withUnsafeBytes(of: UInt16(1).littleEndian, Array.init))
        data.append(contentsOf: withUnsafeBytes(of: UInt32(rate).littleEndian, Array.init))
        data.append(contentsOf: withUnsafeBytes(of: UInt32(rate * 2).littleEndian, Array.init))
        data.append(contentsOf: withUnsafeBytes(of: UInt16(2).littleEndian, Array.init))
        data.append(contentsOf: withUnsafeBytes(of: UInt16(16).littleEndian, Array.init))
        data.append(contentsOf: Array("data".utf8))
        data.append(contentsOf: withUnsafeBytes(of: UInt32(byteCount).littleEndian, Array.init))
        for sample in samples {
            data.append(contentsOf: withUnsafeBytes(of: sample.littleEndian, Array.init))
        }

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("silence-test-\(UUID().uuidString).wav")
        try data.write(to: url)
        return url
    }

    /// The regression this replaces: a long take with normal pauses averaged
    /// -44 dB and was declared silent, which skipped Parakeet and fell back to
    /// Whisper Medium on every single dictation.
    func testQuietSpeechWithLongPausesIsNotSilent() throws {
        let url = try makeWav(speechSeconds: 2, silenceSeconds: 24, amplitudeDB: -34)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertFalse(WhisperEngine.isAudioSilent(url: url))
    }

    func testTrueSilenceIsStillDetected() throws {
        let url = try makeWav(speechSeconds: 0, silenceSeconds: 3, amplitudeDB: -90)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertTrue(WhisperEngine.isAudioSilent(url: url))
    }

    func testVeryQuietHissIsSilent() throws {
        let url = try makeWav(speechSeconds: 3, silenceSeconds: 0, amplitudeDB: -55)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertTrue(WhisperEngine.isAudioSilent(url: url))
    }

    func testNormalLoudSpeechIsNotSilent() throws {
        let url = try makeWav(speechSeconds: 1, silenceSeconds: 0, amplitudeDB: -18)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertFalse(WhisperEngine.isAudioSilent(url: url))
    }

    func testShortBurstInsideALongTakeSurvives() throws {
        // Half a second of speech in a 40-second take: averaging buries it,
        // per-frame peak does not.
        let url = try makeWav(speechSeconds: 0.5, silenceSeconds: 40, amplitudeDB: -30)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertFalse(WhisperEngine.isAudioSilent(url: url))
    }
}
