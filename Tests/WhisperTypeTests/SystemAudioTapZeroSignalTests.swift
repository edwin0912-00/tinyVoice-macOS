import AVFoundation
import XCTest
@testable import AEDWhisper

/// A tap that delivers frames but only exact digital silence used to be
/// reported exactly like a working capture: "captured 48122 frames (3.0s)"
/// was logged for a file `scripts/gates/check-capture.sh` measured at
/// exactly -inf dB on 4 September. `SystemAudioTap.CaptureOutcome` exists to
/// make that gap a distinct, readable, loudly-logged outcome - these tests
/// drive `writeOrCarryOver` directly with synthetic buffers, the same
/// technique `SystemAudioTapRotationTests` already uses to prove D-2's
/// file-swap bookkeeping without needing a real Core Audio signal. A tap
/// still has to be `start()`ed once to reach the running state
/// `writeOrCarryOver` requires, so every test here skips wherever Screen
/// Recording is not granted, exactly like the rest of this suite's
/// real-capture tests.
final class SystemAudioTapZeroSignalTests: XCTestCase {

    private func makeFormat() throws -> AVAudioFormat {
        try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true
        ))
    }

    /// Zero-initialized by `AVAudioPCMBuffer`'s own allocation - true
    /// digital silence, the same fact `MeetingRecorderTests
    /// .testNormalizedMicLevelOfSilentBufferIsZero` already relies on for
    /// the mic side of this codebase.
    private func makeSilentBuffer(frames: AVAudioFrameCount, format: AVAudioFormat) -> AVAudioPCMBuffer {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        return buffer
    }

    private func makeAudibleBuffer(frames: AVAudioFrameCount, format: AVAudioFormat) -> AVAudioPCMBuffer {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        let samples = buffer.int16ChannelData![0]
        for index in 0..<Int(frames) {
            samples[index] = 1_000
        }
        return buffer
    }

    /// `start()`s a real tap against a scratch file - skipping, not
    /// faking, wherever this machine cannot actually do that - so
    /// `writeOrCarryOver` below has the running state it requires.
    private func startedTap() throws -> (tap: SystemAudioTap, url: URL) {
        try RealAudio.required("a real process tap")
        guard case .available = SystemAudioTap.probe() else {
            throw XCTSkip("system audio tap not available on this machine")
        }
        let tap = SystemAudioTap()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("system-audio-tap-zero-signal-\(UUID().uuidString).wav")
        try tap.start(writingTo: url)
        return (tap, url)
    }

    /// The exact bug: frames arrive (`totalFramesWrittenThisRun > 0`), but
    /// every one of them is exact digital zero. This must be reported as
    /// its own outcome - not folded into an ordinary `.captured` success,
    /// and not confused with `.noAudioReachedTap` either, since frames
    /// genuinely did arrive.
    func testZeroSignalOutcomeWhenFramesArriveButEverySampleIsZero() throws {
        let (tap, url) = try startedTap()
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try makeFormat()

        for _ in 0..<5 {
            tap.writeOrCarryOver(makeSilentBuffer(frames: 320, format: format))
        }
        let framesWritten = tap.totalFramesWrittenThisRun
        XCTAssertGreaterThan(framesWritten, 0, "the test itself must have delivered frames for this to be a meaningful check")

        tap.stop()

        XCTAssertEqual(tap.capturedPeakMagnitude, 0, "every sample handed to the tap was exact digital silence")
        XCTAssertEqual(tap.lastCaptureOutcome, .zeroSignal(frames: framesWritten))
        if case .captured = tap.lastCaptureOutcome {
            XCTFail("frames of exact digital silence must never be reported as an ordinary capture")
        }
    }

    /// The neighbouring, still-correct case: at least one non-zero sample
    /// among otherwise-silent ones must still read as a real capture, not
    /// accidentally caught by whatever makes the zero-signal case above true.
    func testCapturedOutcomeWhenAtLeastOneSampleIsNonZero() throws {
        let (tap, url) = try startedTap()
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try makeFormat()

        tap.writeOrCarryOver(makeSilentBuffer(frames: 320, format: format))
        tap.writeOrCarryOver(makeAudibleBuffer(frames: 320, format: format))
        tap.writeOrCarryOver(makeSilentBuffer(frames: 320, format: format))
        let framesWritten = tap.totalFramesWrittenThisRun

        tap.stop()

        XCTAssertGreaterThan(tap.capturedPeakMagnitude, 0)
        XCTAssertEqual(tap.lastCaptureOutcome, .captured(frames: framesWritten))
    }

    /// The pre-existing neighbour outcome, still distinct from the new one:
    /// nothing written at all is not the same claim as frames of silence.
    func testNoAudioReachedTapOutcomeWhenNothingWasEverWritten() throws {
        let (tap, url) = try startedTap()
        defer { try? FileManager.default.removeItem(at: url) }

        tap.stop()

        XCTAssertEqual(tap.lastCaptureOutcome, .noAudioReachedTap)
        XCTAssertEqual(tap.capturedPeakMagnitude, 0)
    }

    /// Never invented: before any run has actually stopped, there is
    /// nothing yet to report - the same "recorded or left nil" discipline
    /// CLAUDE.md already states for `sttConfidence`/`diarizationConfidence`.
    func testLastCaptureOutcomeIsNilBeforeAnyStop() {
        let tap = SystemAudioTap()
        XCTAssertNil(tap.lastCaptureOutcome)
        XCTAssertEqual(tap.capturedPeakMagnitude, 0)
    }
}
