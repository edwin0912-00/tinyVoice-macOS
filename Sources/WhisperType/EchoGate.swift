import Foundation

/// A correlation gate: the second line of defence against a laptop's
/// built-in speakers leaking the other party's voice back into the
/// built-in microphone, where it lands in the mic lane and gets attributed
/// to "You" (see CLAUDE.md, "The two lanes are never mixed" - that rule is
/// what makes the leak a labelling bug and not just noise).
///
/// tinyVoice runs no acoustic echo canceller at all today. This is not one
/// either, and it does not pretend to be: it is the idea behind
/// `project-raven`'s `residualEchoGate.ts` (MIT), whose own header states
/// that WebRTC's AEC3 - a real echo canceller - still leaves a
/// transcribable residual in the mic, and puts a statistical gate behind
/// it to catch what AEC3 missed. tinyVoice has no AEC3 (or anything like
/// it) in front of this gate, so there is no "residual" here to clean up -
/// this gate is working on the raw, unprocessed mic signal, which is a
/// harder job than Raven's: whatever leaked through the speakers arrives
/// at whatever loudness the room and the speaker volume gave it, not
/// attenuated by an echo canceller first. That makes correlation shape,
/// not loudness, the only thing this gate can trust - see
/// `correlationThreshold` below - and it makes the barge-in carve-out
/// (`Decision.bargeIn`) more important here than it was for Raven, not
/// less, because there is no cleaned signal to fall back on if the gate
/// gets it wrong.
///
/// ## Mechanism
///
/// 1. `pushFarEnd` keeps a bounded ring buffer of the last
///    `ringMilliseconds` of raw system-lane audio - raw, not some
///    processed residual, because raw is what actually comes out of the
///    speakers and back into the mic.
/// 2. `pushMic` accumulates mic-lane audio into fixed-size windows
///    (`correlationWindowMilliseconds` each) and, once a window is full,
///    Pearson-correlates it against the far-end ring buffer at every lag
///    the sweep visits (`lagStepMilliseconds` apart). A single lag is not
///    enough: the leak arrives some unknown amount of time after the
///    far-end audio that caused it (room acoustics, output buffering), so
///    checking only lag zero would miss almost every real leak.
/// 3. A peak correlation at or above `correlationThreshold` means this mic
///    window is the speakers, not a person - suppress it, and hold the
///    suppression for `holdoverMilliseconds` past the hit so a fading
///    echo tail does not slip through as "speech" in the gap between one
///    correlated window and the next.
/// 4. Structurally before any of that suppression logic runs, loud mic
///    audio that does not correlate with the far end is barge-in - a
///    person talking over the call - and it is never suppressed, holdover
///    or not. See `decide(micRMS:correlates:holdoverActive:)` for exactly
///    where and why this is a guard clause, not a branch.
///
/// ## What this gate cannot do
///
/// It has no notion of words, voice activity, or speaker identity - only
/// the shape and level of two PCM windows. It cannot tell a quiet person
/// from a quiet echo tail apart from the holdover clock; both are
/// suppressed alike for `holdoverMilliseconds` after a hit, and a person
/// who starts speaking quietly right after the other party stops can be
/// held back for that long. A leak whose true delay falls between two
/// swept lag positions, or one that outlasts `ringMilliseconds` of
/// far-end history, is invisible to it. And it correlates on shape alone,
/// so two different sounds that happen to have a similar envelope over
/// one window can produce a false correlation peak - this is a heuristic,
/// not a proof.
///
/// ## Thresholds
///
/// Every number below is a choice, not a measurement, unless its own
/// comment says otherwise. Several are ported from `project-raven`'s
/// `residualEchoGate.ts` as a reasonable starting point - they were tuned
/// on that project's own hardware and audio path (behind AEC3), not
/// tinyVoice's, and are flagged as such individually.
final class EchoGate {

    /// What the gate decided about one mic window, and why.
    enum Decision: Equatable {
        /// Not enough mic audio has accumulated yet to fill a window.
        /// Nothing was suppressed or sent - there is simply no verdict
        /// yet.
        case pending
        /// This window correlates with recent far-end audio above
        /// `correlationThreshold`: judged to be the speakers leaking back
        /// into the mic. Suppress it.
        case leak
        /// This window does not itself correlate with the far end, but a
        /// leak was seen recently enough that the holdover clock is still
        /// running, and this window was not loud enough (or was not
        /// uncorrelated enough) to count as barge-in. Suppress it -
        /// this is the fading tail of an echo, not silence.
        case holdover
        /// This window does not correlate with the far end and arrived
        /// loud enough to be real speech while a holdover from a recent
        /// leak was still active. Sent anyway: suppressing it would mean
        /// cutting a person off mid-sentence because the *previous*
        /// window happened to be an echo, which is a worse failure than
        /// letting a genuine echo tail through. See
        /// `decide(micRMS:correlates:holdoverActive:)`.
        case bargeIn
        /// This window does not correlate with the far end and no
        /// holdover is active. Ordinary speech (or at least: not
        /// detectable echo) - sent.
        case speech
    }

    /// One window's verdict plus the numbers that justify it. A caller
    /// that only sees `.leak` vs `.speech` cannot tell a gate that is
    /// working from one that is quietly suppressing everything - these
    /// numbers are what makes that distinction checkable from the
    /// outside, in a log or a test, without re-deriving them.
    struct Verdict: Equatable {
        let decision: Decision
        /// The highest |Pearson correlation| found anywhere in the lag
        /// sweep for this window. 0 when the window was silent, ring was
        /// silent, or not enough far-end history existed to compare
        /// against (see `correlationAgainstFarEnd`).
        let peakCorrelation: Float
        /// This window's RMS, on the raw Int16 scale (0...32767ish), the
        /// same scale `silenceRMSThreshold` and `bargeInRMSThreshold` are
        /// written in - not normalized to 0...1 the way
        /// `LiveTranscript.rmsLevel` is, because that raw scale is what
        /// project-raven's own threshold values were tuned against, and
        /// porting them here without a unit conversion in between is what
        /// keeps them meaning the same thing they meant there.
        let micRMS: Float
    }

    // MARK: - Configuration

    let sampleRate: Int

    /// How much raw far-end history the ring buffer keeps. Raven's value:
    /// 400 ms. Bounded is not optional - this gate runs for the length of
    /// a whole meeting, potentially hours, and an unbounded history would
    /// mean unbounded memory for a value nobody would ever need to
    /// correlate against (a leak from 20 minutes ago is not this window's
    /// echo). 400 ms was Raven's answer to "how far back could a laptop's
    /// speaker-to-mic acoustic path plausibly delay a sound" on their
    /// hardware - if a real leak here is found to arrive later than that,
    /// this is the number to grow, not `correlationThreshold`.
    let ringMilliseconds: Int

    /// How much mic audio is accumulated before one correlation decision
    /// is made. Raven's value: 100 ms (1600 samples at 16 kHz) - short
    /// enough that a decision does not lag noticeably behind the audio,
    /// long enough that the Pearson correlation has enough samples to be
    /// meaningful rather than noise. A shorter window reacts faster but
    /// trusts a correlation computed over less evidence.
    let correlationWindowMilliseconds: Int

    /// The spacing between lag positions the sweep checks. Raven's value:
    /// 5 ms (80 samples at 16 kHz). Smaller finds a delay more precisely
    /// but costs more correlations per window; this value is a compromise
    /// between the two, not a measurement of any real acoustic delay.
    let lagStepMilliseconds: Int

    /// The |Pearson correlation| a lag position must reach to be called a
    /// leak. Raven's value: 0.32, chosen empirically on their own captured
    /// leak/non-leak audio. Raise it and fewer real leaks are missed by
    /// false negatives shrink; the number of true leaks classified as
    /// speech grows. Lower it and the reverse: more real leaks are caught,
    /// but ordinary speech that happens to share some envelope shape with
    /// the far end starts tripping it too. Never measured on tinyVoice's
    /// own captured audio - this is Raven's number, carried over as a
    /// starting point.
    let correlationThreshold: Float

    /// How long the gate keeps suppressing after a leak hit, once the
    /// window itself stops correlating. Raven's value: 400 ms. This
    /// exists because an echo fades rather than stopping instantly - the
    /// tail after the correlated part can drop below
    /// `correlationThreshold` while still being echo, not a new person
    /// speaking. Too short and that tail leaks through as "speech"; too
    /// long and a person who starts talking quietly right after the echo
    /// ends gets held back longer than necessary (mitigated, not solved,
    /// by the barge-in carve-out - see `Decision.bargeIn`).
    let holdoverMilliseconds: Int

    /// Below this RMS (raw Int16 scale), a window is treated as silence:
    /// too quiet for a correlation to mean anything, and too quiet to
    /// ever be barge-in. Raven's value: 50. This is a noise-floor guess,
    /// not a measurement of tinyVoice's own microphone noise floor - a
    /// noisier room or a noisier mic would want this raised so ambient
    /// hiss does not masquerade as a correlated (or barge-in) signal.
    let silenceRMSThreshold: Float

    /// The RMS (raw Int16 scale) a window must reach, while *not*
    /// correlating with the far end, to be called barge-in rather than
    /// holdover. Raven's value: 80 - but flagged here as the single
    /// number in this file least safe to copy over unexamined. Raven
    /// measured it against an *AEC-cleaned* signal, where their own
    /// comment says leaked echo residual sits around RMS 6-8 and real
    /// barge-in measured near 411 - 80 sits comfortably between those
    /// because AEC had already knocked the echo's loudness down close to
    /// the noise floor before this check ever saw it. tinyVoice has no
    /// AEC: whatever leaks through the speakers arrives at whatever
    /// loudness the room and the volume knob gave it, which can be far
    /// louder than a post-AEC residual while still being pure echo. The
    /// correlation check is what actually protects against that (a loud
    /// echo still correlates and never reaches this check), but if real
    /// tinyVoice audio shows loud, weakly-correlated leaks being called
    /// barge-in, this is the number to raise, measured on tinyVoice's own
    /// captured leak audio - not assumed from Raven's.
    let bargeInRMSThreshold: Float

    private let windowSamples: Int
    private let ringCapacitySamples: Int
    private let lagStepSamples: Int
    private let holdoverSamples: Int

    private var ring: [Int16]
    private var ringWrite = 0
    private var ringFilled = 0

    private var pendingMic: [Int16] = []
    private var holdoverSamplesRemaining = 0

    init(
        sampleRate: Int = 16_000,
        ringMilliseconds: Int = 400,
        correlationWindowMilliseconds: Int = 100,
        lagStepMilliseconds: Int = 5,
        correlationThreshold: Float = 0.32,
        holdoverMilliseconds: Int = 400,
        silenceRMSThreshold: Float = 50,
        bargeInRMSThreshold: Float = 80
    ) {
        self.sampleRate = sampleRate
        self.ringMilliseconds = ringMilliseconds
        self.correlationWindowMilliseconds = correlationWindowMilliseconds
        self.lagStepMilliseconds = lagStepMilliseconds
        self.correlationThreshold = correlationThreshold
        self.holdoverMilliseconds = holdoverMilliseconds
        self.silenceRMSThreshold = silenceRMSThreshold
        self.bargeInRMSThreshold = bargeInRMSThreshold

        let samplesPerMs = Double(sampleRate) / 1000.0
        windowSamples = max(1, Int((Double(correlationWindowMilliseconds) * samplesPerMs).rounded()))
        ringCapacitySamples = max(windowSamples, Int((Double(ringMilliseconds) * samplesPerMs).rounded()))
        lagStepSamples = max(1, Int((Double(lagStepMilliseconds) * samplesPerMs).rounded()))
        holdoverSamples = max(0, Int((Double(holdoverMilliseconds) * samplesPerMs).rounded()))

        ring = [Int16](repeating: 0, count: ringCapacitySamples)
    }

    /// Test-only introspection: the ring's actual backing storage size.
    /// It must equal `ringCapacitySamples` no matter how much far-end
    /// audio has ever been pushed - proving the ring is a genuinely
    /// fixed-size buffer overwritten in place, not an array that quietly
    /// grows and gets trimmed after the fact (which would still "work"
    /// until memory became the problem this bound exists to avoid).
    var ringStorageCount: Int { ring.count }

    // MARK: - Far end (system lane)

    /// REALTIME-UNSAFE in the sense that nothing here is realtime-safe -
    /// this whole type is pure computation meant to be driven from
    /// whatever already-off-the-realtime-thread loop drains the system
    /// lane (see the report on where this would be wired in). Writes
    /// `samples` into the ring buffer, oldest data falling out the far
    /// side once the ring is full. Raw system-lane PCM, at `sampleRate` -
    /// deliberately not resampled or otherwise processed here, since raw
    /// is what actually leaked.
    func pushFarEnd(_ samples: [Int16]) {
        guard !samples.isEmpty, ringCapacitySamples > 0 else { return }
        for sample in samples {
            ring[ringWrite] = sample
            ringWrite = (ringWrite + 1) % ringCapacitySamples
            if ringFilled < ringCapacitySamples { ringFilled += 1 }
        }
    }

    // MARK: - Mic lane

    /// Accumulates `samples` into the current mic window and, once a full
    /// window (`correlationWindowMilliseconds`) has arrived, evaluates it
    /// and returns the verdict. Returns `.pending` (with zero
    /// correlation/RMS) while still accumulating - a caller feeding this
    /// in small realtime-sized chunks will see several `.pending` results
    /// before the first real verdict, exactly as `ResidualEchoGate`'s
    /// `takeMicForStt` does for the same reason (Mac helper chunks arrive
    /// far smaller than one correlation window).
    @discardableResult
    func pushMic(_ samples: [Int16]) -> Verdict {
        guard !samples.isEmpty else {
            return Verdict(decision: .pending, peakCorrelation: 0, micRMS: 0)
        }
        pendingMic.append(contentsOf: samples)
        guard pendingMic.count >= windowSamples else {
            return Verdict(decision: .pending, peakCorrelation: 0, micRMS: 0)
        }
        let window = Array(pendingMic.prefix(windowSamples))
        pendingMic.removeFirst(windowSamples)
        return evaluate(window: window)
    }

    /// Drops any partially-accumulated mic window and the holdover clock.
    /// Not needed for a single continuous meeting, but a clean point for
    /// a caller that wants to start a fresh session without building a
    /// new `EchoGate`.
    func reset() {
        pendingMic.removeAll()
        holdoverSamplesRemaining = 0
        ring = [Int16](repeating: 0, count: ringCapacitySamples)
        ringWrite = 0
        ringFilled = 0
    }

    // MARK: - Evaluation

    private func evaluate(window: [Int16]) -> Verdict {
        let micRMS = Self.rms(window)
        let peakCorrelation = correlationAgainstFarEnd(window)
        let correlates = peakCorrelation >= correlationThreshold
        let holdoverActive = holdoverSamplesRemaining > 0

        let decision = Self.decide(
            micRMS: micRMS,
            correlates: correlates,
            holdoverActive: holdoverActive,
            bargeInRMSThreshold: bargeInRMSThreshold
        )

        switch decision {
        case .leak:
            holdoverSamplesRemaining = holdoverSamples
        case .holdover:
            holdoverSamplesRemaining = max(0, holdoverSamplesRemaining - window.count)
        case .bargeIn:
            // Matches Raven's own choice (`holdSamples = 0` on a
            // confirmed near-end send): once a loud, uncorrelated voice
            // has been heard, the leak's tail is no longer trusted to
            // still be isolated in the audio that follows. Carried over
            // as-is, not verified against tinyVoice's own captured
            // audio - a real leak whose tail resumes right after a short
            // interruption would slip through under this choice.
            holdoverSamplesRemaining = 0
        case .speech, .pending:
            break
        }

        return Verdict(decision: decision, peakCorrelation: peakCorrelation, micRMS: micRMS)
    }

    /// The one decision this whole file exists to get right, isolated
    /// into a pure function precisely so it can be tested and read on its
    /// own, with no ring buffer or holdover-clock bookkeeping around it to
    /// obscure what it does.
    ///
    /// The barge-in check is a guard clause, first, unconditionally. That
    /// is not a style preference: it means there is no code path in this
    /// function that reaches `.leak` or `.holdover` while `micRMS` is loud
    /// and uncorrelated with the far end - reaching either of those
    /// returns *requires* the guard to have already failed, i.e. requires
    /// the barge-in condition to be false. A future edit that wants to
    /// change how `.leak` or `.holdover` are decided can freely rewrite
    /// everything below the guard without ever being able to make a loud,
    /// uncorrelated window suppressible again - the only way to break
    /// that property is to touch the guard itself, which is exactly the
    /// change `EchoGateTests` is written to catch (see the barge-in test,
    /// deliberately built so it fails if the guard is ever moved below
    /// the holdover check).
    ///
    /// Why this is the property most worth protecting, ahead of catching
    /// every echo: suppressing a real person mid-sentence because a
    /// holdover clock happened to still be running is a worse failure
    /// than letting some echo tail through unsuppressed. An unsuppressed
    /// echo is a wrong label on a few words that can be corrected; a
    /// suppressed person is words that never got heard at all.
    static func decide(
        micRMS: Float,
        correlates: Bool,
        holdoverActive: Bool,
        bargeInRMSThreshold: Float
    ) -> Decision {
        let isLoudAndUncorrelated = micRMS >= bargeInRMSThreshold && !correlates
        guard !isLoudAndUncorrelated else {
            return holdoverActive ? .bargeIn : .speech
        }
        if correlates {
            return .leak
        }
        if holdoverActive {
            return .holdover
        }
        return .speech
    }

    /// Sweeps every lag position the ring buffer offers, in
    /// `lagStepSamples` steps, and returns the highest |Pearson
    /// correlation| found between `window` and a same-length slice of the
    /// far-end ring at that lag. Returns 0 (never a false peak) when the
    /// window is silent, when not enough far-end history exists yet to
    /// compare against, or when every far-end slice checked was itself
    /// silent - silence correlates with anything by coincidence, so it is
    /// excluded rather than trusted.
    private func correlationAgainstFarEnd(_ window: [Int16]) -> Float {
        guard ringFilled >= window.count else { return 0 }
        guard Self.rms(window) >= silenceRMSThreshold else { return 0 }

        let maxLag = ringFilled - window.count
        var peak: Float = 0
        var lag = 0
        while lag <= maxLag {
            if let far = ringSlice(lagSamples: lag, length: window.count),
               Self.rms(far) >= silenceRMSThreshold {
                let corr = abs(Self.pearson(window, far))
                if corr > peak { peak = corr }
                if peak >= correlationThreshold { break }
            }
            lag += lagStepSamples
        }
        return peak
    }

    /// Reads a `length`-sample slice of the ring, ending `lagSamples`
    /// samples before the most recently written sample - i.e. "the
    /// far-end audio that arrived `lagSamples` samples ago". `nil` when
    /// the ring does not yet hold that much history.
    private func ringSlice(lagSamples: Int, length: Int) -> [Int16]? {
        guard lagSamples + length <= ringFilled else { return nil }
        var out = [Int16](repeating: 0, count: length)
        var start = ringWrite - lagSamples - length
        while start < 0 { start += ringCapacitySamples }
        for i in 0..<length {
            out[i] = ring[(start + i) % ringCapacitySamples]
        }
        return out
    }

    // MARK: - Arithmetic

    /// RMS on the raw Int16 scale - see `Verdict.micRMS` for why this is
    /// not normalized to 0...1. Accumulates in `Double` because a 1600+
    /// sample window of near-full-scale Int16 values squared and summed
    /// can exceed `Float`'s precision well before it exceeds its range.
    private static func rms(_ samples: [Int16]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sumSquares: Double = 0
        for sample in samples {
            let value = Double(sample)
            sumSquares += value * value
        }
        return Float((sumSquares / Double(samples.count)).squareRoot())
    }

    /// Pearson correlation coefficient of two equal-length Int16 windows,
    /// ported directly from `residualEchoGate.ts`'s `pearson` - the same
    /// single-pass sum-of-products formulation, computed in `Double` for
    /// the same overflow/precision reason as `rms` above. Returns 0 (not
    /// NaN) when either window has essentially no variance - a flat or
    /// silent window has no shape to correlate, and reporting that as "no
    /// match" rather than a divide-by-zero is the same choice Raven made.
    private static func pearson(_ a: [Int16], _ b: [Int16]) -> Float {
        let n = a.count
        guard n > 0, n == b.count else { return 0 }
        var sumA: Double = 0
        var sumB: Double = 0
        var sumAB: Double = 0
        var sumA2: Double = 0
        var sumB2: Double = 0
        for i in 0..<n {
            let x = Double(a[i])
            let y = Double(b[i])
            sumA += x
            sumB += y
            sumAB += x * y
            sumA2 += x * x
            sumB2 += y * y
        }
        let count = Double(n)
        let covariance = sumAB - (sumA * sumB) / count
        let varianceA = sumA2 - (sumA * sumA) / count
        let varianceB = sumB2 - (sumB * sumB) / count
        guard varianceA >= 1e-6, varianceB >= 1e-6 else { return 0 }
        return Float(covariance / (varianceA * varianceB).squareRoot())
    }
}
