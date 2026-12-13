import XCTest
import AVFoundation
@testable import AEDWhisper

/// The guest coming back out of the speakers must not be labelled "You"
/// while the meeting is still running.
///
/// `EchoGate` was written, tested and then wired into the final pass only.
/// During a call every microphone window was stamped "You" regardless, so a
/// person watching the live transcript without headphones saw their own name
/// against the other side's words, and the correction arrived minutes later
/// with the finished meeting. These tests drive the decision itself rather
/// than a whole streaming pass, because the decision is the part that was
/// missing.
final class LiveEchoGateTests: XCTestCase {

    /// A tone, as the system lane would carry it.
    private func tone(count: Int, amplitude: Int16, phase: Double = 0) -> [Int16] {
        (0..<count).map { Int16(Double(amplitude) * sin(Double($0) * 0.15 + phase)) }
    }

    /// Noise that shares nothing with the far end.
    private func unrelated(count: Int, amplitude: Int16) -> [Int16] {
        (0..<count).map { i in
            let value = sin(Double(i) * 0.037) * cos(Double(i) * 0.011)
            return Int16(Double(amplitude) * value)
        }
    }

    func testAMicWindowThatRepeatsTheSystemLaneIsCalledALeak() {
        let gate = EchoGate(sampleRate: 16_000)
        let played = tone(count: 16_000, amplitude: 6_000)
        gate.pushFarEnd(played)
        XCTAssertTrue(
            LiveTranscript.windowIsLeak(gate: gate, samples: played),
            "the same audio the speakers just played is exactly what a leak sounds like"
        )
    }

    func testTheOwnersOwnVoiceIsNotCalledALeak() {
        let gate = EchoGate(sampleRate: 16_000)
        gate.pushFarEnd(tone(count: 16_000, amplitude: 6_000))
        XCTAssertFalse(
            LiveTranscript.windowIsLeak(gate: gate, samples: unrelated(count: 16_000, amplitude: 6_000)),
            "speech that does not correlate with the far end must reach the transcript"
        )
    }

    func testWithNothingPlayingNothingIsALeak() {
        let gate = EchoGate(sampleRate: 16_000)
        XCTAssertFalse(
            LiveTranscript.windowIsLeak(gate: gate, samples: tone(count: 16_000, amplitude: 6_000)),
            "an empty far end cannot explain anything the microphone heard"
        )
    }

    /// The whole window is judged, not just its first tenth of a second.
    /// `EchoGate.pushMic` answers one correlation window at a time and keeps
    /// the rest, so a caller handing it three seconds in one call would get a
    /// verdict about the first 100 ms and silently discard the question about
    /// the other 2.9 s.
    func testALeakLateInTheWindowIsStillFound() {
        let gate = EchoGate(sampleRate: 16_000)
        let played = tone(count: 16_000, amplitude: 6_000)
        gate.pushFarEnd(played)
        var micWindow = unrelated(count: 8_000, amplitude: 6_000)
        micWindow.append(contentsOf: Array(played.suffix(8_000)))
        XCTAssertTrue(
            LiveTranscript.windowIsLeak(gate: gate, samples: micWindow),
            "a leak in the second half of the window counts as a leak"
        )
    }
}
