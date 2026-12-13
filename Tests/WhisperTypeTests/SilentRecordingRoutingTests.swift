import XCTest
@testable import AEDWhisper

/// A silent take must never be handed to a second recogniser.
///
/// The incident this guards: a one-second press recorded silence, Parakeet
/// correctly refused it, the app fell back to Whisper Medium, and Whisper
/// invented "MBC 뉴스 김수근입니다" — a Korean news sign-off — which was then
/// pasted into the user's document as if it had been dictated.
final class SilentRecordingRoutingTests: XCTestCase {

    func testSilentRecordingErrorIsRecognised() {
        XCTAssertTrue(WhisperEngine.isSilentRecordingError(WhisperEngine.silentRecordingError()))
    }

    func testOtherEngineErrorsAreNotTreatedAsSilence() {
        let loadFailure = NSError(
            domain: "WhisperEngine", code: 23,
            userInfo: [NSLocalizedDescriptionKey: "Recorded WAV has no PCM data chunk"])
        XCTAssertFalse(WhisperEngine.isSilentRecordingError(loadFailure))

        let coreAudioFailure = NSError(domain: "com.apple.coreaudio.avfaudio", code: -50)
        XCTAssertFalse(WhisperEngine.isSilentRecordingError(coreAudioFailure))

        let sameCodeOtherDomain = NSError(domain: "SomethingElse", code: 5)
        XCTAssertFalse(WhisperEngine.isSilentRecordingError(sameCodeOtherDomain))
    }

    /// The second shape of the same problem: a take long enough to survive the
    /// tap filter but under Parakeet's own 300 ms floor. The engine's refusal
    /// looked like unavailability, so the app fell back to Whisper on a scrap of
    /// noise — the same road that produced the Korean hallucination.
    func testTooShortTakeIsNothingToTranscribe() {
        let error = WhisperEngine.tooShortRecordingError()
        XCTAssertTrue(WhisperEngine.isNothingToTranscribeError(error))
        XCTAssertFalse(WhisperEngine.isSilentRecordingError(error))
    }

    func testSilenceIsAlsoNothingToTranscribe() {
        XCTAssertTrue(
            WhisperEngine.isNothingToTranscribeError(WhisperEngine.silentRecordingError()))
    }

    func testRealEngineFailuresStillFallBack() {
        let loadFailure = NSError(domain: "WhisperEngine", code: 23)
        XCTAssertFalse(WhisperEngine.isNothingToTranscribeError(loadFailure))
    }

    func testTapFilterCoversEverythingParakeetRefuses() {
        // No gap may exist between "discarded as a tap" and "too short to decode".
        XCTAssertGreaterThanOrEqual(
            RecordingDurationPolicy.minimumSpeechDuration,
            WhisperEngine.minimumDecodableSeconds)
    }

    func testWavDurationIsReadFromTheHeader() throws {
        let rate = 16_000
        let samples = [Int16](repeating: 0, count: rate / 2) // 0.5 s
        var data = Data()
        data.append(contentsOf: Array("RIFF".utf8))
        data.append(contentsOf: withUnsafeBytes(of: UInt32(36 + samples.count * 2).littleEndian, Array.init))
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        data.append(contentsOf: withUnsafeBytes(of: UInt32(16).littleEndian, Array.init))
        data.append(contentsOf: withUnsafeBytes(of: UInt16(1).littleEndian, Array.init))
        data.append(contentsOf: withUnsafeBytes(of: UInt16(1).littleEndian, Array.init))
        data.append(contentsOf: withUnsafeBytes(of: UInt32(rate).littleEndian, Array.init))
        data.append(contentsOf: withUnsafeBytes(of: UInt32(rate * 2).littleEndian, Array.init))
        data.append(contentsOf: withUnsafeBytes(of: UInt16(2).littleEndian, Array.init))
        data.append(contentsOf: withUnsafeBytes(of: UInt16(16).littleEndian, Array.init))
        data.append(contentsOf: Array("data".utf8))
        data.append(contentsOf: withUnsafeBytes(of: UInt32(samples.count * 2).littleEndian, Array.init))
        data.append(Data(count: samples.count * 2))

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("duration-\(UUID().uuidString).wav")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let seconds = try XCTUnwrap(WhisperEngine.audioDurationSeconds(url: url))
        XCTAssertEqual(seconds, 0.5, accuracy: 0.01)
    }

    func testSilenceErrorCarriesAReadableMessage() {
        XCTAssertEqual(
            WhisperEngine.silentRecordingError().localizedDescription,
            "Recording is silent")
    }
}
