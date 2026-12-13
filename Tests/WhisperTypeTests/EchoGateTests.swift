import XCTest
@testable import AEDWhisper

/// Pure arithmetic on synthetic Int16 arrays - no audio files, no
/// AVFoundation, nothing that touches a real microphone or speaker. Each
/// test is built to fail if the property it names actually breaks, not
/// just to exercise the code once.
///
/// Far-end "audio" in these tests is a deterministic pseudo-random Int16
/// sequence, not a sine tone. A pure tone is periodic within one
/// correlation window, so a delayed copy of it correlates strongly at
/// many lags including lag zero - exactly the case the lag sweep is
/// supposed to matter for, and a test built on a tone could pass by
/// accident at lag zero even with a broken sweep. Pseudo-random noise only
/// correlates strongly with a copy of itself at the lag that copy was
/// actually taken from.
final class EchoGateTests: XCTestCase {

    // MARK: - Synthetic signal generation

    /// A deterministic, full-range pseudo-random Int16 sequence. Two
    /// sequences generated from different seeds are, for a window this
    /// size, statistically independent - their Pearson correlation sits
    /// close to 0 (expected magnitude on the order of 1/sqrt(n)), which is
    /// what lets a "these two are unrelated" test rely on arithmetic
    /// rather than luck.
    private func noise(count: Int, seed: UInt64) -> [Int16] {
        var state = seed == 0 ? 0xdeadbeef : seed
        var out = [Int16]()
        out.reserveCapacity(count)
        for _ in 0..<count {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let bits = UInt16(truncatingIfNeeded: state >> 48)
            out.append(Int16(bitPattern: bits))
        }
        return out
    }

    /// Scales a sample array by `factor`, used to prove correlation
    /// survives an amplitude change (Pearson correlation is invariant to
    /// positive linear scaling).
    private func scaled(_ samples: [Int16], by factor: Double) -> [Int16] {
        samples.map { sample in
            let scaled = Double(sample) * factor
            let clamped = max(Double(Int16.min), min(Double(Int16.max), scaled))
            return Int16(clamped)
        }
    }

    // MARK: - 1. Delayed copy is found by the sweep, not just lag zero

    func testDelayedCopyOfSystemAudioIsCalledLeak() {
        let gate = EchoGate(
            sampleRate: 16_000,
            ringMilliseconds: 400,
            correlationWindowMilliseconds: 100,
            lagStepMilliseconds: 5,
            correlationThreshold: 0.32,
            holdoverMilliseconds: 400,
            silenceRMSThreshold: 50,
            bargeInRMSThreshold: 80
        )

        // Enough far-end history to fill the ring before the mic window
        // arrives - far-end audio always leads the leak in a real system.
        let farEnd = noise(count: 6_400, seed: 1)
        gate.pushFarEnd(farEnd)

        // Take the mic window from the *middle* of the far-end history,
        // not the tail - lag zero (the most recent samples) would be a
        // different slice entirely, so a sweep that only checked lag
        // zero would find nothing here and this test would fail.
        let windowLength = 1_600
        let delaySamples = 2_000 // 125 ms - well past a single lag step
        let start = farEnd.count - delaySamples - windowLength
        XCTAssertGreaterThanOrEqual(start, 0, "test setup: delay does not fit in the far-end history")
        let micWindow = Array(farEnd[start..<(start + windowLength)])

        let verdict = gate.pushMic(micWindow)
        XCTAssertEqual(verdict.decision, .leak, "a delayed copy of the far end must be caught by the lag sweep")
        XCTAssertGreaterThanOrEqual(verdict.peakCorrelation, 0.32)
    }

    // MARK: - 2. Uncorrelated speech-level mic audio is called speech

    func testUncorrelatedSpeechLevelMicAudioIsCalledSpeech() {
        let gate = EchoGate()

        let farEnd = noise(count: 6_400, seed: 2)
        gate.pushFarEnd(farEnd)

        // A completely different pseudo-random stream, at a loud
        // (well above both silence and barge-in thresholds) level - a
        // person talking, never having played through the far end at all.
        let micWindow = noise(count: 1_600, seed: 99)

        let verdict = gate.pushMic(micWindow)
        XCTAssertEqual(verdict.decision, .speech)
        XCTAssertLessThan(verdict.peakCorrelation, 0.32)
    }

    // MARK: - 3. Barge-in during an active holdover is sent, not suppressed

    /// This is the test that matters most. It deliberately drives the
    /// gate into an active holdover first (a genuine leak hit), then
    /// feeds loud, uncorrelated mic audio into the very next window and
    /// asserts it is sent. If the barge-in guard in
    /// `EchoGate.decide(micRMS:correlates:holdoverActive:bargeInRMSThreshold:)`
    /// is ever reordered below the holdover check, this window would come
    /// back `.holdover` instead of `.bargeIn`, and this assertion fails.
    func testBargeInDuringActiveHoldoverIsSentNotSuppressed() {
        let gate = EchoGate()

        let farEnd = noise(count: 6_400, seed: 3)
        gate.pushFarEnd(farEnd)

        // First window: a genuine echo, to arm the holdover clock.
        let windowLength = 1_600
        let echoWindow = Array(farEnd[(farEnd.count - windowLength)...])
        let armed = gate.pushMic(echoWindow)
        XCTAssertEqual(armed.decision, .leak, "test setup: holdover must actually be armed by a real leak")

        // Second window, immediately after: loud, uncorrelated with the
        // far end at all - a person talking over the call, mid-holdover.
        let bargeIn = noise(count: windowLength, seed: 777)
        let verdict = gate.pushMic(bargeIn)

        XCTAssertEqual(verdict.decision, .bargeIn, "loud uncorrelated mic audio must never be suppressed, holdover or not")
        XCTAssertLessThan(verdict.peakCorrelation, 0.32)
    }

    // MARK: - 4. Quiet uncorrelated mic during a holdover stays suppressed

    func testQuietUncorrelatedMicDuringHoldoverStaysSuppressed() {
        let gate = EchoGate()

        let farEnd = noise(count: 6_400, seed: 4)
        gate.pushFarEnd(farEnd)

        let windowLength = 1_600
        let echoWindow = Array(farEnd[(farEnd.count - windowLength)...])
        let armed = gate.pushMic(echoWindow)
        XCTAssertEqual(armed.decision, .leak, "test setup: holdover must actually be armed by a real leak")

        // Uncorrelated, but quiet - above the silence floor, well under
        // the barge-in bar. The holdover must not be defeated just
        // because *some* uncorrelated input arrived.
        let quietNoise = scaled(noise(count: windowLength, seed: 888), by: 1.0 / 300.0)
        let quietRMS = sqrt(quietNoise.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(quietNoise.count))
        XCTAssertGreaterThan(quietRMS, 50, "test setup: window must be above the silence floor")
        XCTAssertLessThan(quietRMS, 80, "test setup: window must be below the barge-in bar")

        let verdict = gate.pushMic(quietNoise)
        XCTAssertEqual(verdict.decision, .holdover, "quiet uncorrelated input must not defeat an active holdover")
    }

    // MARK: - 5. A leak is found regardless of amplitude

    func testLeakIsFoundAtADifferentAmplitudeThanItsSource() {
        let gate = EchoGate()

        let farEnd = noise(count: 6_400, seed: 5)
        gate.pushFarEnd(farEnd)

        let windowLength = 1_600
        let originalSlice = Array(farEnd[(farEnd.count - windowLength)...])
        // A quarter the amplitude of the far end that produced it - still
        // well above the silence floor, but a different loudness
        // entirely. Correlation is about shape, not level, so this must
        // still trip the gate.
        let quieterCopy = scaled(originalSlice, by: 0.25)

        let verdict = gate.pushMic(quieterCopy)
        XCTAssertEqual(verdict.decision, .leak, "correlation must not depend on matching amplitude")
        XCTAssertGreaterThanOrEqual(verdict.peakCorrelation, 0.32)
    }

    // MARK: - 6. The ring buffer is bounded and genuinely forgets old audio

    func testRingBufferIsBoundedAndForgetsOldAudio() {
        let gate = EchoGate(ringMilliseconds: 400) // 6,400 samples at 16 kHz
        let ringCapacity = gate.ringStorageCount

        let original = noise(count: ringCapacity, seed: 6)
        gate.pushFarEnd(original)
        XCTAssertEqual(gate.ringStorageCount, ringCapacity, "the ring must not grow just because it was filled")

        // A delayed copy of the original far end correlates now, proving
        // the original audio really is in the ring before it gets evicted.
        let windowLength = 1_600
        let copyOfOriginal = Array(original[(original.count - windowLength)...])
        let beforeEviction = EchoGate(ringMilliseconds: 400)
        beforeEviction.pushFarEnd(original)
        let stillPresent = beforeEviction.pushMic(copyOfOriginal)
        XCTAssertEqual(stillPresent.decision, .leak, "test setup: the original audio must be findable before eviction")

        // Flood the same gate with far more of a *different* pseudo-random
        // stream than the ring can hold - ten times its capacity.
        let flood = noise(count: ringCapacity * 10, seed: 60)
        gate.pushFarEnd(flood)
        XCTAssertEqual(gate.ringStorageCount, ringCapacity, "the ring's backing storage must stay a fixed size no matter how much audio is pushed")

        // The same "copy of the original" mic window must no longer be
        // found - the ring holds only recent (flood) audio now, and the
        // original pattern has been genuinely overwritten, not merely
        // uncounted.
        let afterEviction = gate.pushMic(copyOfOriginal)
        XCTAssertNotEqual(afterEviction.decision, .leak, "old far-end audio must be truly evicted, not just past some counter")
        XCTAssertLessThan(afterEviction.peakCorrelation, 0.32)
    }

    // MARK: - The decision function in isolation

    /// Exercises `EchoGate.decide` directly, independent of any ring
    /// buffer or holdover bookkeeping, as a second, narrower proof of the
    /// same structural property test 3 proves end to end: there is no
    /// combination of inputs where a loud, uncorrelated window comes back
    /// `.leak` or `.holdover`.
    func testDecideNeverSuppressesLoudUncorrelatedAudio() {
        for holdoverActive in [false, true] {
            let decision = EchoGate.decide(
                micRMS: 500,
                correlates: false,
                holdoverActive: holdoverActive,
                bargeInRMSThreshold: 80
            )
            XCTAssertNotEqual(decision, .leak)
            XCTAssertNotEqual(decision, .holdover)
        }
    }

    func testPendingBeforeAWindowFills() {
        let gate = EchoGate()
        let verdict = gate.pushMic(noise(count: 10, seed: 42))
        XCTAssertEqual(verdict.decision, .pending)
    }
}
