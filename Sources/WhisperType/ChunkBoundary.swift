import Foundation

/// Decides where a meeting recording chunk should end - never how, since it
/// touches no audio, no file and no timer. `MeetingRecorder.chunkDuration`
/// today is a plain 30 s `Timer` that rotates the chunk file wherever the
/// clock happens to land, which routinely cuts mid-word: the file boundary
/// is also the transcription boundary, so a clock-cut chunk hands the
/// recognizer a window that starts or ends inside a word, and a truncated
/// window is a well-known cause of a recognizer inventing text to fill it.
///
/// whisperX exists largely to avoid exactly this, and its answer is the one
/// implemented here: never cut on a clock. Prefer a real pause in speech: a
/// run of quiet audio long enough to be a genuine gap, not a breath inside a
/// sentence. Once the recording has run long enough that waiting for a
/// pause any longer risks memory and latency problems of its own, stop
/// waiting and cut at whatever the quietest moment already recorded was -
/// whisperX's "min-cut" - rather than at whatever timestamp the clock has
/// reached. And however that goes, a hard ceiling always cuts, because a
/// rule that can wait forever is a leak.
///
/// ## Why this lives apart from `MeetingRecorder`
///
/// `MeetingRecorder.start()` cannot be exercised by `swift test` at all -
/// `AVAudioRecorder` hangs with no window server session in this harness,
/// a long-standing open question in this project, not something this task
/// resolves. Putting the cut decision here, in a type that touches neither
/// `AVFoundation` nor the filesystem, means the decision itself is fully
/// provable by a test even though the recorder that would act on it is not.
/// `MeetingRecorder` is untouched by this file; whether and how it comes to
/// call this type is a separate decision, made after this type exists and
/// is proven correct on its own.
///
/// ## One instance, one chunk
///
/// A `ChunkBoundary` decides a single chunk's cut and then stops deciding -
/// `record(level:at:)` returns `nil` on every call after its first non-nil
/// answer, so a caller that (by mistake) keeps feeding it samples past a
/// cut cannot get a second, later opinion out of the same instance. The
/// intended lifecycle is the same one `MeetingRecorder.startChunk()`
/// already uses for `AVAudioRecorder` itself: a fresh instance per chunk,
/// not a single instance reset between chunks.
///
/// ## The order the rules are checked in, every time a sample arrives
///
/// 1. Before `minimumChunkDuration` has elapsed, nothing below can fire -
///    the run of quiet audio is still tracked underneath so it is seen in
///    full the moment the floor passes, but no `Decision` is ever handed
///    back this early, no matter how quiet or how long the audio has been.
/// 2. A run of audio under `quietLevelThreshold` that has lasted at least
///    `minimumSilenceDuration`, ending exactly now: cut here, `.silence`.
///    This is checked on every sample, not only up to `targetChunkDuration`
///    - a genuine pause found late is still a better boundary than a
///    manufactured one, so silence keeps first claim on the cut for as
///    long as it can be found at all.
/// 3. Once `targetChunkDuration` has elapsed and no silence has qualified,
///    but the quietest sample seen since the floor was already below
///    `quietLevelThreshold`: cut there, `.minCut` - at that sample's own,
///    possibly much earlier, timestamp, not at the current one. This is
///    whisperX's move: a real (if brief) dip that never lasted long enough
///    to count as rule 2's silence is still a far better seam than the
///    clock's current position.
/// 4. Past `maximumChunkDuration` with neither of the above having fired:
///    cut now, `.ceiling`, unconditionally. This is the backstop, not a
///    preference - it only fires when the audio truly never offered
///    anything better.
///
/// Every threshold below is a choice this task made, not a measurement of
/// this app's own meeting audio (no level is metered on the meeting path
/// today at all - see the implementation report for what `MeetingRecorder`
/// actually has on hand, and why). Each one says, in its own comment, what
/// it would take to move it.
struct ChunkBoundary {

    /// Why a chunk cut: which of the three rules above actually fired.
    /// A caller that cannot tell these apart cannot tell a healthy
    /// recording (finding real pauses) from one where silence is never
    /// found at all (living on `.minCut` and `.ceiling` alone).
    enum Reason: Equatable {
        case silence
        case minCut
        case ceiling
    }

    /// One cut decision: where it lands, and why. `cutAt` is a chunk-local
    /// elapsed time, seconds since the chunk started - the same clock every
    /// `at:` argument to `record(level:at:)` is measured against. For
    /// `.silence` and `.ceiling` this always equals the sample that
    /// triggered it (the decision fires "now"); for `.minCut` it is
    /// whichever earlier sample was the quietest, which is the entire
    /// point of that rule.
    struct Decision: Equatable {
        let cutAt: TimeInterval
        let reason: Reason
    }

    /// The floor. A chunk this short is not "a little early" - it is
    /// mostly overhead: a new wave file, a full transcription round trip
    /// and a new diarization boundary, for perhaps one or two words of
    /// actual speech. 8 s is a choice, not a measurement of that overhead
    /// on this machine; it would shrink if that overhead were shown to be
    /// cheaper than assumed here, or grow if 8 s chunks still turned out to
    /// carry too much of it.
    let minimumChunkDuration: TimeInterval

    /// The chunk length this whole file exists to *not* force, but still
    /// aims for: unchanged from `MeetingRecorder.chunkDuration`'s current
    /// 30 s, on purpose. This task changes *where inside* the window a cut
    /// lands, not how often chunks happen on average - a smaller or larger
    /// target is a different, separate decision.
    let targetChunkDuration: TimeInterval

    /// The ceiling. Memory (the chunk file, the buffered levels) and
    /// transcription latency both grow with chunk length, so something
    /// must always cut regardless of what the audio is doing. 45 s - half
    /// again past target - is a choice: enough room past target for a
    /// pause or a real dip to actually turn up, without leaving a single
    /// long, uninterrupted utterance running arbitrarily far past what the
    /// rest of this app was sized around. It would shrink if long chunks
    /// are shown to cost too much, grow if speech is routinely found still
    /// running here and getting cut mid-sentence anyway.
    let maximumChunkDuration: TimeInterval

    /// The bar a level sample must fall under to count as quiet, on the
    /// same 0...1 normalized scale `AudioRecorder.inputLevel()` already
    /// uses elsewhere in this app (`(power + 55) / 55`, clamped). 0.15 is a
    /// choice, carried over from that existing convention rather than
    /// measured on meeting audio specifically, since nothing meters the
    /// meeting mic today - see the implementation report. It sits above
    /// where that formula puts true silence (near 0) and below where it
    /// puts ordinary speech (commonly 0.3-0.8), which is what "quiet
    /// enough to be a good seam" needs to mean. It would move the day
    /// real meeting levels are measured and this band is found wrong for
    /// them.
    let quietLevelThreshold: Double

    /// How long a run under `quietLevelThreshold` must last before it
    /// counts as a genuine pause rather than a breath inside a sentence.
    /// 0.6 s is a choice: comfortably above a natural in-sentence breath
    /// (commonly well under 300 ms) and comfortably below the length of an
    /// actual sentence-ending pause, so an ordinary breath cannot trigger
    /// rule 2 by accident. It would shrink if real pauses were found
    /// running shorter than this, grow if this were shown to still be
    /// cutting inside natural speech.
    let minimumSilenceDuration: TimeInterval

    private var silenceRunStartedAt: TimeInterval?
    private var eligibleMinimumLevel = Double.infinity
    private var eligibleMinimumLevelAt: TimeInterval = 0
    private var hasDecided = false

    init(
        minimumChunkDuration: TimeInterval = 8,
        targetChunkDuration: TimeInterval = 30,
        maximumChunkDuration: TimeInterval = 45,
        quietLevelThreshold: Double = 0.15,
        minimumSilenceDuration: TimeInterval = 0.6
    ) {
        self.minimumChunkDuration = minimumChunkDuration
        self.targetChunkDuration = targetChunkDuration
        self.maximumChunkDuration = maximumChunkDuration
        self.quietLevelThreshold = quietLevelThreshold
        self.minimumSilenceDuration = minimumSilenceDuration
    }

    /// Records an end-of-turn detected at `elapsed` seconds into this chunk.
    /// Weighted as the quietest possible level so min-cut prefers a moment where
    /// a speaker turn ended over a merely quiet level dip, while preserving the
    /// hard ceiling and the one-decision-per-instance property.
    mutating func noteEndOfTurn(at elapsed: TimeInterval) {
        guard !hasDecided else { return }
        guard elapsed >= minimumChunkDuration else { return }
        let endOfTurnLevel = -1.0
        if endOfTurnLevel <= eligibleMinimumLevel {
            eligibleMinimumLevel = endOfTurnLevel
            eligibleMinimumLevelAt = elapsed
        }
    }

    /// Feeds one more level sample into the decision. `level` is expected
    /// on the same 0...1 normalized scale `quietLevelThreshold` is defined
    /// against; `elapsed` is chunk-local seconds since this chunk's own
    /// start, and callers are expected to hand samples in non-decreasing
    /// `elapsed` order, the same way they actually arrive live. Returns the
    /// cut decision the instant one of the four rules above fires, and
    /// `nil` on every call before that - including, once a decision has
    /// been returned once, every call afterward, so a caller that keeps
    /// feeding samples past a cut by mistake gets silence back rather than
    /// a second, contradictory answer.
    mutating func record(level: Double, at elapsed: TimeInterval) -> Decision? {
        guard !hasDecided else { return nil }

        // Tracked unconditionally, floor or no floor, so a run of quiet
        // audio that began before the floor is recognised in full the
        // moment the floor passes - rule 1 gates the *decision*, not
        // whether the run underneath it is being watched.
        updateSilenceRun(level: level, at: elapsed)

        guard elapsed >= minimumChunkDuration else {
            // Rule 1. Never before the floor, whatever the audio is doing.
            return nil
        }

        if level < quietLevelThreshold, level < eligibleMinimumLevel {
            eligibleMinimumLevel = level
            eligibleMinimumLevelAt = elapsed
        }

        if let silenceRunStartedAt, elapsed - silenceRunStartedAt >= minimumSilenceDuration {
            // Rule 2. Checked before rule 3 on every sample, past the
            // target as much as before it: a real pause outranks a
            // manufactured seam for as long as one can still be found.
            hasDecided = true
            return Decision(cutAt: elapsed, reason: .silence)
        }

        if elapsed >= targetChunkDuration, eligibleMinimumLevel < quietLevelThreshold {
            // Rule 3. `eligibleMinimumLevelAt` is whichever sample, since
            // the floor, was actually the quietest - not the first one
            // that dipped under the threshold, and not "now".
            hasDecided = true
            return Decision(cutAt: eligibleMinimumLevelAt, reason: .minCut)
        }

        if elapsed >= maximumChunkDuration {
            // Rule 4. The backstop: fires only once neither rule above
            // ever found anything better to cut on.
            hasDecided = true
            return Decision(cutAt: elapsed, reason: .ceiling)
        }

        return nil
    }

    /// Maintains the current run of consecutive quiet samples: starts it
    /// the instant a sample drops under `quietLevelThreshold`, ends it the
    /// instant one does not. A run's *length* is only ever read at the call
    /// site above (`elapsed - silenceRunStartedAt`), never stored, so there
    /// is exactly one place that decides whether a run is long enough.
    private mutating func updateSilenceRun(level: Double, at elapsed: TimeInterval) {
        if level < quietLevelThreshold {
            if silenceRunStartedAt == nil {
                silenceRunStartedAt = elapsed
            }
        } else {
            silenceRunStartedAt = nil
        }
    }
}
