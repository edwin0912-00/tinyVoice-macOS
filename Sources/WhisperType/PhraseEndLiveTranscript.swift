import AVFoundation
import Foundation
import NaturalLanguage

/// The narrow surface `PhraseEndLiveTranscript` needs from a recogniser to turn one
/// already-finished chunk of audio into text. Its own protocol, deliberately
/// not `MeetingCoordinator`'s `MeetingTranscribing`: this file has no
/// compile-time dependency on `MeetingCoordinator.swift` at all, so tests
/// hand it a fake and nothing here ever loads Whisper or Parakeet. (The
/// shapes happen to match, so `WhisperEngine` conforms to both for free if
/// it is ever wired in for real.)
protocol LivePartialRecognizing {
    func prepareForLiveMeeting() async
    /// Transcribes one chunk of already-recorded audio and returns the text
    /// heard in it, or throws. Empty (after trimming) is read as silence,
    /// exactly like the final pass already treats it - nothing is invented
    /// for a chunk that had no words.
    ///
    /// `language` is the meeting's locked language code when there is one
    /// (`LiveLanguageLock`), or nil for the recogniser's own guess.
    func transcribePartial(audioURL: URL, language: String?) async throws -> String
}

extension LivePartialRecognizing {
    func prepareForLiveMeeting() async {}
}

/// The only way `PhraseEndLiveTranscript`'s streaming path fails without throwing
/// all the way up to a caller: building the small in-memory buffer/format
/// pair needed to write one streamed window to a temp WAV. Always handled
/// the same way as a window that turned out to be silent - see
/// `PhraseEndLiveTranscript.drainAndEmit` and `resampleMicToStreamRate` - never
/// surfaced to `onPartial`.
enum LiveTranscriptStreamingError: Error {
    case bufferCreationFailed
}

/// A small, fixed-capacity, single-producer/single-consumer handoff buffer
/// from a realtime audio thread to whatever periodically drains it off that
/// thread. Generic only so `LiveAudioSink` can hold one for `Float` samples
/// (the mic lane, captured at its native rate) and one for `Int16` samples
/// (the system lane, already 16 kHz mono) without duplicating this type -
/// there is no numeric work done on `Sample` here, only bulk memory copies,
/// so no arithmetic protocol conformance is required.
///
/// `append` is the realtime-safe half: after `init` it never allocates,
/// never resizes, and its only synchronization is one short `NSLock`
/// critical section around a bounded-size `memcpy`-equivalent - the same
/// cost `SystemAudioTap.consume` already pays every IO cycle for its own
/// resource snapshot (see that type's doc comment), so this is not a new
/// category of realtime overhead, just the same one applied to a second
/// piece of state. If the buffer is already full - the consumer has fallen
/// behind - new samples are dropped rather than shifting the existing ones
/// out to make room: a `memmove` is not something a realtime thread should
/// ever be asked to do for a producer that is, by design, drained roughly
/// once a second (see `PhraseEndLiveTranscript.pollInterval`), so under normal
/// operation this never happens; `droppedSampleCount` exists so a caller
/// *can* notice if it ever does, without the append path itself paying for
/// anything beyond a counter increment.
private final class RealtimeSampleBuffer<Sample> {
    private var storage: [Sample]
    private var count = 0
    private let capacity: Int
    private let lock = NSLock()
    private var droppedSamples = 0
    var droppedSampleCount: Int {
        lock.lock(); defer { lock.unlock() }
        return droppedSamples
    }

    init(capacity: Int, zero: Sample) {
        self.capacity = capacity
        storage = [Sample](repeating: zero, count: capacity)
    }

    /// REALTIME-SAFE. Call only from the single realtime thread that owns
    /// this instance's producer side.
    func append(_ samples: UnsafeBufferPointer<Sample>) {
        guard let base = samples.baseAddress, samples.count > 0 else { return }
        lock.lock()
        let room = capacity - count
        let toCopy = min(room, samples.count)
        if toCopy > 0 {
            storage.withUnsafeMutableBufferPointer { destination in
                (destination.baseAddress! + count).update(from: base, count: toCopy)
            }
            count += toCopy
        }
        if toCopy < samples.count {
            droppedSamples += samples.count - toCopy
        }
        lock.unlock()
    }

    /// Not realtime-safe - called from the drain/tick path, off the audio
    /// thread. Removes and returns everything currently buffered; an empty
    /// buffer returns `[]` rather than nil, since "nothing accumulated yet"
    /// and "silence accumulated" are both legitimately empty results here.
    func drain() -> [Sample] {
        lock.lock()
        defer { lock.unlock() }
        guard count > 0 else { return [] }
        let result = Array(storage[0..<count])
        count = 0
        return result
    }
}

/// The realtime-thread-safe surface both audio lanes hand live buffers to:
/// `SystemAudioTap.onBuffer` for the system lane, and the `AVAudioEngine`
/// input tap `MeetingRecorder.startLiveMicTap` installs alongside the
/// per-chunk `AVAudioRecorder` for the mic lane (see
/// `MeetingRecorder.liveAudioSink`). A plain class, not an actor, for the
/// same reason `SystemAudioTap` itself is not one: its `append*` methods
/// are called directly from Core Audio realtime threads, and hopping onto
/// an actor's executor from there is exactly the latency this design
/// avoids. Every method here is realtime-safe to call from its documented
/// producer thread; `PhraseEndLiveTranscript` (an actor) only ever calls the
/// `drain*`/`current*` methods, from its own polling loop, never from a
/// realtime thread.
///
/// The mic lane is kept at its *native* sample rate in this buffer (48 kHz
/// Float32 on every Mac this was tested on) rather than resampled to
/// 16 kHz on the way in: resampling means running an `AVAudioConverter`,
/// and doing that inside the `AVAudioEngine` tap callback would be exactly
/// the kind of avoidable realtime work this design is built to keep off
/// that thread. The system lane needs no such choice - `SystemAudioTap`
/// already hands `onBuffer` a converted 16 kHz mono buffer, so it is
/// copied in as-is.
final class LiveAudioSink {
    /// ~4 s of headroom at 48 kHz mono - `PhraseEndLiveTranscript` drains every
    /// 0.5-2 s, so under normal operation this is never more than half
    /// full; the margin exists only to absorb one slow tick, not for
    /// sustained storage.
    private let mic = RealtimeSampleBuffer<Float>(capacity: 48_000 * 4, zero: 0)
    /// ~4 s of headroom at the system lane's fixed 16 kHz.
    private let system = RealtimeSampleBuffer<Int16>(capacity: 16_000 * 4, zero: 0)

    private let rateLock = NSLock()
    private var micRate: Double = 48_000

    /// REALTIME-SAFE. Call from the mic `AVAudioEngine` input tap's
    /// callback block, once per delivered buffer. Reads channel 0 only -
    /// every capture path in this codebase assumes a mono microphone (see
    /// `AudioRecorder`, `MeetingRecorder.startChunk`, `SystemAudioTap`), so
    /// a stereo input device is read as its first channel rather than
    /// mixed, matching that existing assumption rather than inventing a
    /// new one here.
    func appendMic(_ buffer: AVAudioPCMBuffer) {
        guard let channelData = buffer.floatChannelData else { return }
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return }
        mic.append(UnsafeBufferPointer(start: channelData[0], count: frameCount))
    }

    /// REALTIME-SAFE. Call from `SystemAudioTap.onBuffer`, once per IO
    /// cycle. `buffer` is assumed already 16 kHz mono Int16 - true of
    /// every buffer `SystemAudioTap` itself ever produces.
    func appendSystem(_ buffer: AVAudioPCMBuffer) {
        guard let channelData = buffer.int16ChannelData else { return }
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return }
        system.append(UnsafeBufferPointer(start: channelData[0], count: frameCount))
    }

    /// Records the mic lane's actual native sample rate, read once from
    /// the `AVAudioEngine` input node's format when the tap is installed
    /// (`MeetingRecorder.startLiveMicTap`) - not realtime-safe, called
    /// before the tap starts delivering buffers, never from inside one.
    func setMicSampleRate(_ rate: Double) {
        rateLock.lock()
        micRate = rate
        rateLock.unlock()
    }

    func currentMicSampleRate() -> Double {
        rateLock.lock()
        defer { rateLock.unlock() }
        return micRate
    }

    /// Not realtime-safe. Returns and clears everything accumulated for
    /// the mic lane since the last drain.
    func drainMic() -> [Float] { mic.drain() }

    /// Not realtime-safe. Returns and clears everything accumulated for
    /// the system lane since the last drain.
    func drainSystem() -> [Int16] { system.drain() }
    var droppedSampleCounts: (mic: Int, system: Int) {
        (mic.droppedSampleCount, system.droppedSampleCount)
    }

}

/// Produces partial, in-progress transcript segments *during* a meeting,
/// riding the one heartbeat a meeting already has while it is running: the
/// finished-chunk event `MeetingRecorder.onChunkFinished` fires every
/// `MeetingRecorder.chunkDuration` (30 s) once a chunk's audio is safely on
/// disk. `PhraseEndLiveTranscript` does not depend on `MeetingRecorder` itself (that
/// file is read-only for this change) - it is fed the same information the
/// callback already carries, one call per finished chunk:
///
/// ```swift
/// // Application-layer wiring (outside this change's scope - see the
/// // implementation report for why the app is not wired up here):
/// recorder.onChunkFinished = { session, chunk, micURL in
///     let systemURL = chunk.systemFileName.map {
///         store.directory(for: session).appendingPathComponent($0)
///     }
///     Task { await liveTranscript.chunkFinished(session: session, chunk: chunk, micURL: micURL, systemURL: systemURL) }
/// }
/// ```
///
/// ## Two cadences: `chunkFinished` (30 s) and streaming (0.5-2 s)
///
/// A previous pass at this file was scoped to read-only access to
/// `MeetingRecorder`/`SystemAudioTap` and, for exactly the reasons below,
/// could only reach one partial per finished 30 s chunk. That boundary has
/// since been lifted for those two files specifically, and both now expose
/// what a live consumer actually needs:
///
/// - `SystemAudioTap.onBuffer` fires, on the tap's own realtime thread,
///   with each already-16 kHz-mono buffer the moment it is produced - see
///   that property's doc comment for the realtime-safety contract it
///   carries.
/// - `MeetingRecorder.liveAudioSink` is a second, independent reader of the
///   microphone: an `AVAudioEngine` input tap installed alongside the
///   per-chunk `AVAudioRecorder` (see `MeetingRecorder.startLiveMicTap`),
///   feeding the same kind of realtime buffer into this file's
///   `LiveAudioSink`.
///
/// `LiveAudioSink` (below) is the realtime-safe handoff both of those feed:
/// a fixed-capacity ring buffer per lane behind a brief lock, drained by
/// `PhraseEndLiveTranscript`'s own polling loop (`beginStreaming`/`pollLoop`/`tick`)
/// every `pollInterval` (production default 3.0 s, or 50 ms while turn
/// evidence is active). Each tick appends PCM to an open per-lane phrase and
/// tracks 10 ms RMS frames. At the first pause, it freezes two Smart Turn
/// inputs ending at the last voiced frame and at that frame plus 100 ms. ASR
/// and semantic checks run on immutable snapshots off the drain loop. Audio
/// stays attached to the phrase until resumed speech invalidates the
/// candidate or both acoustic and semantic evidence accept it.
///
/// The original `chunkFinished` path above is left entirely in place - it
/// still works exactly as documented, and remains what a caller with only
/// `MeetingRecorder.onChunkFinished` (not the live sink) can use. Which of
/// the two an application layer actually wires up (or both) is outside this
/// file's concern, same as `chunkFinished`'s own doc comment already notes
/// for its wiring.
///
/// Capture continues while recognition and verification run. Preview updates
/// and accepted-thought callbacks are separate; provider latency is measured
/// independently and only accepted thoughts can drive automatic work.
///
/// ## Why an actor, not `@MainActor`
///
/// The work here is calling into an (eventually real, model-backed)
/// recogniser, which should never block the main thread the way
/// `MeetingRecorder`/`MeetingCoordinator` (both `@MainActor`, for
/// `AVAudioRecorderDelegate` and UI state respectively) are allowed to.
/// `PhraseEndLiveTranscript` touches no AppKit/UI state itself - a consumer that
/// wants updates on the main thread hops there inside its own callback, the
/// same way any other background-produced update would.
///
/// ## Why a callback, not `AsyncStream`
///
/// Every comparable hook already in this codebase -
/// `MeetingRecorder.onChunkFinished`, `MeetingCoordinator.onStateChange`,
/// `MeetingCoordinator.onMeetingIngestible` - is a plain closure. Matching
/// that is a smaller surface for a caller already familiar with the rest of
/// the meeting pipeline than introducing the one `AsyncStream` in it.
///
/// ## Partials are never persisted
///
/// `PhraseEndLiveTranscript` has no dependency on `MeetingStore` at all - not even a
/// read-only one. It cannot reach `writeSegments` or `overwriteSegments`
/// because it never holds a reference to anything that could call them.
/// That is the chosen answer to "how do partials get replaced, given
/// `writeSegments` is append-only": there is nothing on disk to replace,
/// because a partial is never written to begin with. `MeetingCoordinator`'s
/// existing `finishIfReady()` pass is the only thing that ever calls
/// `writeSegments`, and it always writes final (`isPartial == false`)
/// segments. A live view holds `PhraseEndLiveTranscript`'s callback output only in
/// memory and discards it once the real segments are ready - which is what
/// `stop()` below is for.
actor PhraseEndLiveTranscript {

    /// The system lane, live, has no diarizer run against it - diarizing
    /// needs the whole joined system-audio stream and produces a turn order
    /// only once that stream is complete (see
    /// `MeetingCoordinator.buildSystemSegments`), which is exactly the kind
    /// of multi-chunk, end-of-meeting work `PhraseEndLiveTranscript` cannot do while
    /// the meeting is still running. Labelling a live system segment
    /// "Speaker 1" would be a number invented with no diarizer behind it,
    /// and the final pass's real diarizer is free to number turns
    /// differently (or find three voices, not one) - the brief is explicit
    /// that a live guess must never contradict that later, authoritative
    /// pass. So every live system-lane segment carries the same
    /// undifferentiated `Speaker` label, with no number, regardless of how
    /// many distinct voices might actually be present. Only the final,
    /// diarized pass ever writes "Speaker 1", "Speaker 2", etc.
    static let systemLaneLabel = "Speaker"

    private let recognizer: LivePartialRecognizing
    private var semanticVerifier: LivePhraseSemanticVerifying
    private let semanticVerifierFactory: (@Sendable () -> any LivePhraseSemanticVerifying)?
    private let audioDirectory: URL
    private let speechActivityFactory: (@Sendable () -> any LiveSpeechActivityDetecting)?
    private var recognizerPreparationTask: Task<Void, Never>?
    private var speechActivity: (any LiveSpeechActivityDetecting)?
    private var micActivitySampleCount = 0
    private var systemActivitySampleCount = 0
    private var micActivityTail: Task<LiveSpeechActivitySnapshot, Error>?
    private var systemActivityTail: Task<LiveSpeechActivitySnapshot, Error>?
    /// Reads the meeting language setting at the start of each pass;
    /// injected so tests can pin or free it without touching defaults.
    private let languageSetting: @Sendable () -> String?
    /// The meeting's language pin for this pass: an explicit choice locks
    /// immediately and unconditionally; Auto accumulates votes from
    /// recognised text and locks once they agree, breaking again if a real
    /// run of later windows disagrees - see `LiveLanguageLock`.
    private var languageLock = LiveLanguageLock(explicit: nil)
    /// The live echo gate, one per streaming pass. Until 5 September the gate
    /// existed but ran only in the final pass, so during a call every mic
    /// window was stamped "You" even while the microphone was hearing the
    /// guest come back out of the laptop speakers - the transcript on screen
    /// said the owner had spoken the other person's words, and only the
    /// finished meeting, minutes later, corrected it. Nil when no streaming
    /// pass is running.
    private var echoGate: EchoGate?
    private var onPartial: ((MeetingSegment) -> Void)?
    private var onCompletedPhrase: ((MeetingSegment) -> Void)?
    // Two plain counters, not `[Lane: Int]`: `Lane` (declared in the
    // read-only `MeetingSegment.swift`) conforms to `Equatable` but not
    // `Hashable`, so it cannot be a dictionary key without editing that
    // file. There are only ever two lanes, so two counters are no less
    // clear anyway.
    private var micOrdinal = 0
    private var systemOrdinal = 0

    /// Bumped by `stop()`. A `chunkFinished` call captures the generation it
    /// started with and checks it again after `await`ing the recogniser;
    /// if `stop()` ran in between, the result is dropped rather than
    /// delivered late - see "stopping mid-stream leaves nothing
    /// half-written" below.
    private var generation = 0

    // MARK: - Streaming state (see `beginStreaming`)

    /// How often `tick()` drains each lane's `LiveAudioSink` ring buffer
    /// and, if it heard speech, asks the recogniser. Fixed at `init` time
    /// (not a `var`) so a running poll loop's cadence never changes out
    /// from under itself mid-meeting; production callers get the default
    /// (1.0 s - the midpoint of the requested 0.5-2 s band: short enough
    /// that a viewer's own words land in well under two seconds, long
    /// enough that the recogniser gets a whole second of audio per call
    /// rather than slivers). Tests pass a smaller value so the suite does
    /// not have to sit through real seconds of wall-clock time to measure
    /// real cadence - see `LiveTranscriptStreamingTests`.
    private let pollInterval: TimeInterval
    /// Measured 4 September on a 26 s real take, scored against the whole
    /// take: 1 s windows gave a word error rate of 0.71 (0.69 with the
    /// language pinned - the pin was not the problem); 3 s windows gave
    /// 0.05; the whole take through the meeting call gave 0.00. A second of
    /// audio cuts words in half and gives the recogniser nothing to hold on
    /// to. Three seconds of delay is the price of readable live text.
    static let productionPollInterval: TimeInterval = 3.0
    /// Maximum pause that nominates fallback preview/verification work. This
    /// pause alone is never acoustic support for a commit.
    static let turnConfirmationWindow: TimeInterval = 1.55

    private var streamingSession: MeetingSession?
    private var streamingSink: LiveAudioSink?
    private var pollTask: Task<Void, Never>?
    private var streamingEpoch = 0
    private var verifierPreparationTask: Task<Void, Never>?
    private var verifierPreparationEpoch: Int?
    private struct PendingPhrase {
        let audioURL: URL
        let lane: Lane
        let session: MeetingSession
        let chunk: MeetingChunk
        let generation: Int
        let epoch: Int
        let phraseID: UUID
        let speechRevision: Int
        let candidateID: UUID?
        let prefixSampleCount: Int
        let acousticSupportAtSnapshot: Bool
        let kind: PendingPhraseKind
    }
    private enum PendingPhraseKind {
        case preview
        case candidate(source: CandidateSource)

        var isCandidate: Bool {
            if case .candidate = self { return true }
            return false
        }
    }
    private enum CandidateSource: Equatable {
        case smartTurn
        case pauseFallback
    }
    private var pendingPhrases: [PendingPhrase] = []
    private var recognitionTask: Task<Void, Never>?


    /// Elapsed real seconds of audio consumed so far for each lane, since
    /// `beginStreaming` - the streaming path's clock. Advanced by every
    /// drained window's duration regardless of whether that window held
    /// speech, so a later window's timing is never thrown off by an
    /// earlier silent one being skipped - "times stay meeting-relative"
    /// holds for streamed partials exactly as it does for chunk-based ones.
    private var micElapsedSeconds: Double = 0
    private var systemElapsedSeconds: Double = 0

    /// Per-lane ordinal used only for the synthetic `MeetingChunk.index`
    /// (and the id logging derived from it) a streamed window is wrapped
    /// in before going through the shared `emitPartial` - see
    /// `drainAndEmit`. Distinct from `micOrdinal`/`systemOrdinal` above,
    /// which number the *segments* actually emitted (skipping silent
    /// windows); this numbers every window drained, spoken or not, so two
    /// different streamed windows never share a synthetic chunk index.
    private var micStreamIndex = 0
    private var systemStreamIndex = 0

    /// Building an `AVAudioConverter` involves real setup work, so the mic
    /// lane's native-rate-to-16kHz converter is built once (the first time
    /// a window is actually resampled) and reused every tick after, rather
    /// than rebuilt every second. Rebuilt only if the mic's native rate
    /// itself ever changes mid-session, which does not happen in practice
    /// (the rate is read once when the tap starts - see
    /// `MeetingRecorder.startLiveMicTap`) but is handled rather than
    /// assumed away.
    private var cachedMicConverter: (rate: Double, sourceFormat: AVAudioFormat, converter: AVAudioConverter)?

    /// A window's RMS (root-mean-square, normalized to -1...1 the way both
    /// `Float` mic samples and rescaled `Int16` system samples already
    /// are) must clear this for the broad live-speech gate. Endpoint voice
    /// alignment uses a lower floor because quiet spoken tails can fall below
    /// this level while remaining audible.
    static let silenceRMSThreshold: Float = 0.01
    static let endpointSpeechRMSThreshold: Float = 0.005

    private static let streamSampleRate = 16_000.0
    /// Turns on turn-based partial flushing when Smart Turn model is available.
    /// Default true in production only when TurnDetector is available and prepared;
    /// false in tests unless injected.
    static var turnDetectionEnabled: Bool = {
        guard !DebugLogger.isRunningUnderXCTest else { return false }
        guard let url = TurnDetector.resourceURL() else { return false }
        let detector = TurnDetector(modelURL: url)
        do {
            try detector.prepare()
            return true
        } catch {
            return false
        }
    }()

    private let endOfTurn: (@Sendable (_ samples16k: [Float]) -> Bool)?
    private let turnProbability: (@Sendable (_ samples16k: [Float]) -> Float)?
    private var productionTurnDetector: TurnDetector?
    private var acousticCheckIDs: Set<UUID> = []

    private var turnInputHistorySamples: Int {
        let collectorInterval = isTurnDetectionActive ? min(pollInterval, 0.05) : pollInterval
        let drainSlack = max(0, collectorInterval) + 0.3
        return TurnDetector.windowSamples + Int(drainSlack * Self.streamSampleRate)
    }

    var isTurnDetectionActive: Bool {
        endOfTurn != nil || turnProbability != nil || Self.turnDetectionEnabled
    }

    private struct FrozenTurnInputs: Sendable {
        let atVoiceEnd: [Float]
        let after100ms: [Float]
        var atVADVoiceEnd: [Float]? = nil
        var afterVAD100ms: [Float]? = nil
        var requiresNoiseConsensus = false
    }

    private struct PendingConfirmedPrefix {
        let candidateID: UUID
        let phaseID: UUID
        let speechRevision: Int
        let sampleCount: Int
        let startSeconds: Double
        let endSeconds: Double
        var continuationSpeechStarted = false
    }

    private struct LaneStreamState {
        private let audioDirectory: URL
        var audio: LivePhraseAudio
        var phraseID = UUID()
        var speechRevision = 0
        var candidateActive = false
        var candidateID: UUID?
        var pendingConfirmedPrefix: PendingConfirmedPrefix?
        var lastAttemptedCandidateRevision: Int?
        var lastPreviewDuration: Double = 0
        var frozenTurnInputs: FrozenTurnInputs?
        var acousticSupport: Bool?
        var acousticCheckID: UUID?
        // Keep sub-window mic PCM until EchoGate can judge the complete
        // correlation window. These samples retain stream alignment across
        // phrase resets; only the phrase audio and its timing reset.
        var pendingEchoSamples16k: [Int16] = []
        var completedContext = ""
        var recentSamples16k: [Float] = []
        var recentSampleStartOffset = 0
        var accumulatedDuration: Double = 0
        var hasSpeech: Bool = false
        var hasPotentialSpeech = false
        var silenceDurationAfterSpeech: Double = 0
        var silenceSamplesAfterSpeech = 0
        var awaitingSpeechContinuation = false
        var windowStartSeconds: Double = 0
        var activitySampleCount = 0
        var activityAnalyzedSampleCount = 0
        var activityVoiceEndSample: Int?
        var vadVoiceEndOffset: Int?
        var backgroundNoisePower: Float?
        var activityFailed = false
        var activityNeedsQuietBoundary = false

        init(audioDirectory: URL = FileManager.default.temporaryDirectory) {
            self.audioDirectory = audioDirectory
            audio = LivePhraseAudio(directory: audioDirectory)
        }

        /// Timing and voice-end placement are based on 10 ms frames, so the
        /// answer is independent of how much audio a collector drain batches.
        mutating func noteSpeechActivity(_ samples: [Int16]) {
            for start in stride(from: 0, to: samples.count, by: 160) {
                let end = min(start + 160, samples.count)
                var energy: Float = 0
                for index in start..<end {
                    let value = Float(samples[index]) / 32_768
                    energy += value * value
                }
                if (energy / Float(end - start)).squareRoot() >= PhraseEndLiveTranscript.endpointSpeechRMSThreshold {
                    if candidateActive || awaitingSpeechContinuation || frozenTurnInputs != nil {
                        speechRevision += 1
                        candidateActive = false
                        candidateID = nil
                        frozenTurnInputs = nil
                        acousticSupport = nil
                        acousticCheckID = nil
                        if pendingConfirmedPrefix != nil {
                            pendingConfirmedPrefix?.continuationSpeechStarted = true
                        }
                    }
                    hasSpeech = true
                    silenceDurationAfterSpeech = 0
                    silenceSamplesAfterSpeech = 0
                    awaitingSpeechContinuation = false
                } else if hasSpeech {
                    silenceSamplesAfterSpeech += end - start
                    silenceDurationAfterSpeech = Double(silenceSamplesAfterSpeech) / PhraseEndLiveTranscript.streamSampleRate
                    if silenceDurationAfterSpeech > PhraseEndLiveTranscript.turnConfirmationWindow {
                        awaitingSpeechContinuation = true
                    }
                }
            }
        }

        mutating func resetWindow(at elapsed: Double) {
            audio = LivePhraseAudio(directory: audioDirectory)
            phraseID = UUID()
            speechRevision = 0
            candidateActive = false
            candidateID = nil
            pendingConfirmedPrefix = nil
            lastAttemptedCandidateRevision = nil
            lastPreviewDuration = 0
            frozenTurnInputs = nil
            acousticSupport = nil
            acousticCheckID = nil
            accumulatedDuration = 0
            hasSpeech = false
            hasPotentialSpeech = false
            silenceDurationAfterSpeech = 0
            silenceSamplesAfterSpeech = 0
            // Keep bounded acoustic context; it never grants speech evidence to a new window.
            recentSampleStartOffset = -recentSamples16k.count
            awaitingSpeechContinuation = false
            windowStartSeconds = elapsed - Double(pendingEchoSamples16k.count) / PhraseEndLiveTranscript.streamSampleRate
            vadVoiceEndOffset = nil
            backgroundNoisePower = nil
            activityVoiceEndSample = nil
        }
    }

    private var micStreamState = LaneStreamState()
    private var systemStreamState = LaneStreamState()
    var bufferedAudioSampleCounts: (mic: Int, system: Int) {
        (micStreamState.audio.bufferedSampleCount, systemStreamState.audio.bufferedSampleCount)
    }
    var openPhraseSampleCountsForTesting: (mic: Int, system: Int) {
        (micStreamState.audio.sampleCount, systemStreamState.audio.sampleCount)
    }
    var queuedCandidateCountForTesting: Int {
        pendingPhrases.reduce(into: 0) { count, phrase in
            if case .candidate = phrase.kind { count += 1 }
        }
    }


    init(
        recognizer: LivePartialRecognizing,
        pollInterval: TimeInterval = PhraseEndLiveTranscript.productionPollInterval,
        languageSetting: @escaping @Sendable () -> String? = { MeetingLanguageSettings.choice().explicitCode },
        endOfTurn: (@Sendable (_ samples16k: [Float]) -> Bool)? = nil,
        semanticVerifier: LivePhraseSemanticVerifying = OllamaLivePhraseSemanticVerifier(),
        semanticVerifierFactory: (@Sendable () -> any LivePhraseSemanticVerifying)? = nil,
        turnProbability: (@Sendable (_ samples16k: [Float]) -> Float)? = nil,
        audioDirectory: URL = FileManager.default.temporaryDirectory,
        speechActivityFactory: (@Sendable () -> any LiveSpeechActivityDetecting)? = LiveSpeechActivityDetector.productionFactory()
    ) {
        self.recognizer = recognizer
        self.semanticVerifier = semanticVerifier
        self.semanticVerifierFactory = semanticVerifierFactory
        self.pollInterval = pollInterval
        self.languageSetting = languageSetting
        self.languageLock = LiveLanguageLock(explicit: languageSetting())
        self.endOfTurn = endOfTurn
        self.turnProbability = turnProbability
        self.speechActivityFactory = speechActivityFactory
        self.audioDirectory = audioDirectory
    }

    /// The language currently pinned for the recogniser - an explicit
    /// choice, Auto's current vote-formed lock, or nil when Auto has none
    /// yet (including right after a break, while it re-votes).
    var lockedLanguage: String? { languageLock.current }

    /// Registers where partial segments go. Not a constructor argument so a
    /// caller can attach/detach a live view without rebuilding
    /// `PhraseEndLiveTranscript` (and losing its ordinal bookkeeping) each time.
    /// Automatic agent work may only consume current candidates accepted by
    /// both frozen acoustic support and the local semantic verifier;
    /// `onPartial` remains a live preview surface.
    func setOnCompletedPhrase(_ handler: @escaping (MeetingSegment) -> Void) {
        onCompletedPhrase = handler
    }

    func setOnPartial(_ handler: @escaping (MeetingSegment) -> Void) {
        onPartial = handler
    }

    /// Ends the current live pass: invalidates any recognitions already in
    /// flight (their results, once they arrive, are silently dropped - see
    /// `generation` above) and clears per-lane ordinal counters. Call this
    /// when a meeting stops (the final pass is about to make these partials
    /// obsolete) or before reusing one `PhraseEndLiveTranscript` for a new meeting.
    ///
    /// This is what makes "stopping mid-stream leaves nothing half-written"
    /// true: there is nothing to leave half-written on disk (partials are
    /// never written there - see above), and nothing half-finished reaches
    /// even the in-memory callback either, because a recognition that
    /// resolves after `stop()` never calls `onPartial`.
    func stop() {
        generation += 1
        micOrdinal = 0
        systemOrdinal = 0
        languageLock = LiveLanguageLock(explicit: languageSetting())
        endStreaming()
    }

    // MARK: - Streaming and phrase boundaries

    /// Starts (or restarts) the streaming pass: from now on, `pollTask`
    /// wakes up every `pollInterval` and drains `sink` for both lanes
    /// (`tick()`/`drainAndEmit`), turning whatever audio accumulated since
    /// the last drain into a partial through the same `emitPartial` the
    /// chunk-based path uses - same speaker labelling, same "never
    /// diarized", same meeting-relative timing rules, same never-touches-
    /// `MeetingStore` guarantee.
    ///
    /// Calling this while a previous streaming pass is still running
    /// restarts it cleanly (`endStreaming()` first) rather than running two
    /// poll loops against two different sessions at once.
    ///
    /// Not wired to any real audio source by this file - that is the same
    /// "outside this change's scope" application-layer wiring
    /// `chunkFinished`'s own doc comment already calls out; a caller feeds
    /// this a `LiveAudioSink` fed in turn by `SystemAudioTap.onBuffer` and
    /// `MeetingRecorder.liveAudioSink`'s mic tap.
    func beginStreaming(session: MeetingSession, sink: LiveAudioSink) {
        endStreaming()
        if let semanticVerifierFactory { semanticVerifier = semanticVerifierFactory() }
        streamingSession = session
        streamingSink = sink
        languageLock = LiveLanguageLock(explicit: languageSetting())
        micElapsedSeconds = 0
        systemElapsedSeconds = 0
        micStreamIndex = 0
        systemStreamIndex = 0
        cachedMicConverter = nil
        echoGate = EchoGate(sampleRate: Int(Self.streamSampleRate))
        micStreamState = LaneStreamState(audioDirectory: audioDirectory)
        systemStreamState = LaneStreamState(audioDirectory: audioDirectory)
        micActivitySampleCount = 0
        systemActivitySampleCount = 0
        speechActivity = isTurnDetectionActive ? speechActivityFactory?() : nil
        let recognizer = self.recognizer
        recognizerPreparationTask = Task { await recognizer.prepareForLiveMeeting() }
        if isTurnDetectionActive {
            let verifier = semanticVerifier
            let epoch = streamingEpoch
            verifierPreparationEpoch = epoch
            verifierPreparationTask = Task.detached(priority: .utility) {
                await verifier.prepare()
            }
        }
        let myGeneration = generation
        pollTask = Task { [weak self] in
            await self?.pollLoop(generation: myGeneration)
        }
    }

    /// Stops the streaming pass without touching the chunk-based counters
    /// `stop()` also resets (`micOrdinal`/`systemOrdinal`/`generation`) -
    /// called from `stop()`, but also usable on its own by a caller that
    /// wants to end streaming mid-meeting while chunk-based partials keep
    /// going. Cancelling `pollTask` stops `Task.sleep` in `pollLoop`
    /// promptly; any `tick()` already in flight still finishes, but its
    /// `emitPartial` call carries the generation captured when streaming
    /// began, so if `stop()` (not just `endStreaming()`) is what triggered
    /// this, that in-flight result is dropped exactly like a late
    /// chunk-based one would be.
    func endStreaming() {
        if streamingSession != nil {
            let oldVerifier = semanticVerifier
            Task { await oldVerifier.stop() }
        }
        recognizerPreparationTask?.cancel()
        recognizerPreparationTask = nil
        verifierPreparationTask?.cancel()
        verifierPreparationTask = nil
        verifierPreparationEpoch = nil
        streamingEpoch += 1
        for phrase in pendingPhrases { try? FileManager.default.removeItem(at: phrase.audioURL) }
        pendingPhrases.removeAll()
        pollTask?.cancel()
        pollTask = nil
        streamingSession = nil
        streamingSink = nil
        speechActivity = nil
        micActivityTail?.cancel()
        systemActivityTail?.cancel()
        micActivityTail = nil
        systemActivityTail = nil
        echoGate = nil
        micStreamState = LaneStreamState(audioDirectory: audioDirectory)
        systemStreamState = LaneStreamState(audioDirectory: audioDirectory)
    }

    private func pollLoop(generation myGeneration: Int) async {
        while !Task.isCancelled {
            let sleepInterval = isTurnDetectionActive ? min(pollInterval, 0.05) : pollInterval
            try? await Task.sleep(nanoseconds: UInt64(max(sleepInterval, 0.01) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await tick(generation: myGeneration)
        }
    }

    private func tick(generation generationAtStart: Int) async {
        guard let session = streamingSession, let sink = streamingSink else { return }
        guard generation == generationAtStart else { return }
        // System first, then the microphone. The echo gate compares a mic
        // window against the system audio playing around it, so the far end
        // has to be in the ring before the mic window is judged; draining the
        // mic first would judge every window against the previous tick's
        // audio and miss the leak the gate exists to catch. Each lane keeps
        // its own clock and ordinals, so the order changes nothing about what
        // a partial claims.
        await drainAndEmit(lane: .system, session: session, sink: sink, generationAtStart: generationAtStart)
        guard !Task.isCancelled else { return }
        await drainAndEmit(lane: .mic, session: session, sink: sink, generationAtStart: generationAtStart)
    }

    /// One lane's half of one tick. Drains its ring, advances the lane clock,
    /// appends PCM to the open phrase, and freezes endpoint inputs once after
    /// a pause. Candidate and preview snapshots are owned by the serialized
    /// ASR worker and removed when their work finishes.
    private func drainAndEmit(
        lane: Lane,
        session: MeetingSession,
        sink: LiveAudioSink,
        generationAtStart: Int
    ) async {
        let sliceDuration: Double
        let samples16k: [Int16]

        switch lane {
        case .mic:
            let raw = sink.drainMic()
            guard !raw.isEmpty else { return }
            let nativeRate = max(sink.currentMicSampleRate(), 1)
            sliceDuration = Double(raw.count) / nativeRate
            micElapsedSeconds += sliceDuration
            samples16k = resampleMicToStreamRate(raw, nativeRate: nativeRate)
        case .system:
            let raw = sink.drainSystem()
            guard !raw.isEmpty else { return }
            sliceDuration = Double(raw.count) / Self.streamSampleRate
            systemElapsedSeconds += sliceDuration
            echoGate?.pushFarEnd(raw)
            samples16k = raw
        }

        guard !samples16k.isEmpty else { return }
        if lane == .mic ? micStreamState.activityFailed : systemStreamState.activityFailed {
            return
        }

        var phraseSamples16k = samples16k
        var phraseSliceDuration = sliceDuration
        if lane == .mic, let gate = echoGate {
            micStreamState.pendingEchoSamples16k.append(contentsOf: samples16k)
            let samplesPerMs = Self.streamSampleRate / 1000.0
            let sliceSize = max(1, Int((Double(gate.correlationWindowMilliseconds) * samplesPerMs).rounded()))
            let completeSampleCount = micStreamState.pendingEchoSamples16k.count / sliceSize * sliceSize
            guard completeSampleCount > 0 else { return }

            let completeSamples = Array(micStreamState.pendingEchoSamples16k.prefix(completeSampleCount))
            micStreamState.pendingEchoSamples16k.removeFirst(completeSampleCount)
            let filtered = Self.filterEchoSlices(gate: gate, samples: completeSamples)
            phraseSamples16k = filtered.audioSamples
            phraseSliceDuration = Double(completeSampleCount) / Self.streamSampleRate
        }

        let float16k = phraseSamples16k.map { Float($0) / 32_768.0 }
        let currentElapsed = lane == .mic ? micElapsedSeconds : systemElapsedSeconds

        if lane == .mic ? micStreamState.activityNeedsQuietBoundary : systemStreamState.activityNeedsQuietBoundary {
            if lane == .mic { micActivitySampleCount += phraseSamples16k.count }
            else { systemActivitySampleCount += phraseSamples16k.count }
            await refreshSpeechActivity(phraseSamples16k, lane: lane, generation: generationAtStart)
            return
        }

        switch lane {
        case .mic:
            do { try micStreamState.audio.append(phraseSamples16k) }
            catch {
                logPhraseStorageFailure(error, lane: lane)
                micStreamState.resetWindow(at: currentElapsed)
                micStreamState.activityFailed = true
                return
            }
            micStreamState.recentSamples16k.append(contentsOf: float16k)
            if micStreamState.recentSamples16k.count > turnInputHistorySamples {
                micStreamState.recentSamples16k.removeFirst(micStreamState.recentSamples16k.count - turnInputHistorySamples)
            }
            micStreamState.recentSampleStartOffset = micStreamState.audio.sampleCount - micStreamState.recentSamples16k.count
            micStreamState.accumulatedDuration += phraseSliceDuration
            micActivitySampleCount += phraseSamples16k.count
            // Filtered echo occupies zero-filled time: it cannot start speech,
            // but after real speech it is valid elapsed silence for endpointing.
            if speechActivity == nil { micStreamState.noteSpeechActivity(phraseSamples16k) }

        case .system:
            do { try systemStreamState.audio.append(samples16k) }
            catch {
                logPhraseStorageFailure(error, lane: lane)
                systemStreamState.resetWindow(at: currentElapsed)
                systemStreamState.activityFailed = true
                return
            }
            systemStreamState.recentSamples16k.append(contentsOf: float16k)
            if systemStreamState.recentSamples16k.count > turnInputHistorySamples {
                systemStreamState.recentSamples16k.removeFirst(systemStreamState.recentSamples16k.count - turnInputHistorySamples)
            }
            systemStreamState.recentSampleStartOffset = systemStreamState.audio.sampleCount - systemStreamState.recentSamples16k.count
            systemStreamState.accumulatedDuration += sliceDuration
            systemActivitySampleCount += samples16k.count
            if speechActivity == nil { systemStreamState.noteSpeechActivity(samples16k) }
        }
        if speechActivity != nil {
            await refreshSpeechActivity(phraseSamples16k, lane: lane, generation: generationAtStart)
        } else {
            evaluateCurrentActivity(lane: lane, session: session, generation: generationAtStart, elapsed: currentElapsed)
        }
    }

    private func evaluateCurrentActivity(lane: Lane, session: MeetingSession, generation: Int, elapsed: Double) {
        var state = lane == .mic ? micStreamState : systemStreamState
        let frozen = evaluateCandidate(lane: lane, session: session, generationAtStart: generation,
                                       state: &state, elapsed: elapsed)
        if lane == .mic { micStreamState = state } else { systemStreamState = state }
        if let frozen {
            scheduleAcousticSupport(frozen, lane: lane, generation: generation,
                                    phraseID: state.phraseID, speechRevision: state.speechRevision)
        }
    }

    private func refreshSpeechActivity(_ samples: [Int16], lane: Lane, generation: Int) async {
        guard let detector = speechActivity, let session = streamingSession else { return }
        let epoch = streamingEpoch
        do {
            let predecessor = lane == .mic ? micActivityTail : systemActivityTail
            let operation = Task {
                _ = try? await predecessor?.value
                try Task.checkCancellation()
                return try await detector.append(samples, lane: lane)
            }
            if lane == .mic { micActivityTail = operation } else { systemActivityTail = operation }
            let activity = try await operation.value
            guard self.generation == generation, streamingEpoch == epoch else { return }
            let received = lane == .mic ? micActivitySampleCount : systemActivitySampleCount
            // A later drain may already be queued while the detector is awaiting CoreML.
            guard activity.sampleCount == received else { return }
            var state = lane == .mic ? micStreamState : systemStreamState
            guard !state.activityFailed else { return }
            if state.activityNeedsQuietBoundary {
                let lastVoice = max(activity.lastEnergySpeechSample ?? 0, activity.lastVADSpeechSample ?? 0)
                let quietSamples = activity.analyzedSampleCount - lastVoice
                if activity.noisePower != nil,
                   quietSamples >= Int(Self.turnConfirmationWindow * Self.streamSampleRate) {
                    state.activityNeedsQuietBoundary = false
                    DebugLogger.shared.log("live speech activity recovered at calibrated silence (\(lane.rawValue))",
                                           source: "PhraseEndLiveTranscript")
                }
                // Unknown audio is recorder-owned; only future speech after this boundary is eligible.
                let elapsed = lane == .mic ? micElapsedSeconds : systemElapsedSeconds
                state.resetWindow(at: elapsed)
                state.activitySampleCount = activity.sampleCount
                state.activityAnalyzedSampleCount = activity.analyzedSampleCount
                if lane == .mic { micStreamState = state } else { systemStreamState = state }
                return
            }
            applySpeechActivity(activity, to: &state)
            if lane == .mic { micStreamState = state } else { systemStreamState = state }
            let elapsed = lane == .mic ? micElapsedSeconds : systemElapsedSeconds
            evaluateCurrentActivity(lane: lane, session: session, generation: generation, elapsed: elapsed)
        } catch {
            guard self.generation == generation, streamingEpoch == epoch else { return }
            var state = lane == .mic ? micStreamState : systemStreamState
            if !state.activityFailed {
                DebugLogger.shared.log("live speech activity unavailable (\(lane.rawValue)): \(error.localizedDescription)",
                                       source: "PhraseEndLiveTranscript")
            }
            let elapsed = lane == .mic ? micElapsedSeconds : systemElapsedSeconds
            state.resetWindow(at: elapsed)
            state.activityFailed = true
            if lane == .mic { micStreamState = state } else { systemStreamState = state }
        }
    }

    private func applySpeechActivity(_ activity: LiveSpeechActivitySnapshot, to state: inout LaneStreamState) {
        let windowBase = activity.sampleCount - state.audio.sampleCount
        let voiceEnd = activity.lastEnergySpeechSample ?? windowBase
        let vadEnd = activity.lastVADSpeechSample ?? windowBase
        let hasSpeech = voiceEnd > windowBase && vadEnd > windowBase
        let lastConfirmedVoice = max(voiceEnd, vadEnd)
        let newSpeech = hasSpeech && lastConfirmedVoice > state.activitySampleCount
        let alignedVoiceEnd = max(0, min(state.audio.sampleCount, voiceEnd - windowBase))
        let alignmentChanged = hasSpeech && state.activityVoiceEndSample != nil
            && voiceEnd != state.activityVoiceEndSample
        let policyStrengthened = state.frozenTurnInputs?.requiresNoiseConsensus == false
            && (activity.noisePower ?? 0) >= Self.endpointSpeechRMSThreshold * Self.endpointSpeechRMSThreshold
        if (newSpeech || alignmentChanged || policyStrengthened),
           state.candidateActive || state.awaitingSpeechContinuation || state.frozenTurnInputs != nil {
            state.speechRevision += 1
            state.candidateActive = false
            state.candidateID = nil
            state.frozenTurnInputs = nil
            state.acousticSupport = nil
            state.acousticCheckID = nil
            if policyStrengthened {
                state.pendingConfirmedPrefix = nil
            } else if newSpeech, state.pendingConfirmedPrefix != nil {
                state.pendingConfirmedPrefix?.continuationSpeechStarted = true
            } else if alignmentChanged {
                state.pendingConfirmedPrefix = nil
            }
        }
        state.activitySampleCount = activity.sampleCount
        state.activityAnalyzedSampleCount = activity.analyzedSampleCount
        state.activityVoiceEndSample = hasSpeech ? voiceEnd : nil
        state.backgroundNoisePower = activity.noisePower
        state.vadVoiceEndOffset = vadEnd > windowBase ? vadEnd - windowBase : nil
        state.hasSpeech = hasSpeech
        state.hasPotentialSpeech = voiceEnd > windowBase || vadEnd > windowBase
        state.silenceSamplesAfterSpeech = hasSpeech ? state.audio.sampleCount - alignedVoiceEnd : 0
        // Low-energy words can still be voiced; both detectors must have gone quiet.
        state.silenceDurationAfterSpeech = Double(max(0, activity.sampleCount - lastConfirmedVoice)) / Self.streamSampleRate
        state.awaitingSpeechContinuation = state.silenceDurationAfterSpeech > Self.turnConfirmationWindow
    }

    /// The detector is a candidate signal, not permission to reset audio or
    /// start agent work. Long pauses also nominate a candidate so a missed
    /// detector endpoint still reaches ASR and the semantic gate.
    private func evaluateCandidate(
        lane: Lane,
        session: MeetingSession,
        generationAtStart: Int,
        state: inout LaneStreamState,
        elapsed: Double
    ) -> FrozenTurnInputs? {
        guard state.accumulatedDuration > 0, !state.activityFailed else { return nil }
        if speechActivity != nil, !state.hasSpeech, state.vadVoiceEndOffset == nil,
           state.audio.sampleCount > 2 * TurnDetector.windowSamples {
            // The recorder owns the original audio; never certify a shortened unknown phrase.
            DebugLogger.shared.log("live speech activity unconfirmed for 16 seconds (\(lane.rawValue)); waiting for calibrated silence",
                                   source: "PhraseEndLiveTranscript")
            state.resetWindow(at: elapsed)
            state.activityNeedsQuietBoundary = true
            return nil
        }
        if !state.hasSpeech {
            // A pending VAD block must not erase an energy-confirmed word onset.
            if speechActivity != nil,
               state.hasPotentialSpeech || state.backgroundNoisePower == nil
                || state.activityAnalyzedSampleCount < state.activitySampleCount { return nil }
            if state.accumulatedDuration >= pollInterval { state.resetWindow(at: elapsed) }
            return nil
        }

        var frozenForScoring: FrozenTurnInputs?
        if state.frozenTurnInputs == nil, state.silenceDurationAfterSpeech >= 0.299 {
            let trailingSilence = min(state.silenceSamplesAfterSpeech, state.recentSamples16k.count)
            let voiceEnd = Array(state.recentSamples16k.prefix(state.recentSamples16k.count - trailingSilence))
            let pauseSamples = Int(0.1 * Self.streamSampleRate)
            let after100ms = Array(state.recentSamples16k.prefix(min(state.recentSamples16k.count, voiceEnd.count + pauseSamples)))
            // Unmeasured background takes the stronger path, never clean-room support.
            let needsConsensus = state.backgroundNoisePower.map {
                $0 >= Self.endpointSpeechRMSThreshold * Self.endpointSpeechRMSThreshold
            } ?? (speechActivity != nil)
            let vadEnd = state.vadVoiceEndOffset.map { $0 - state.recentSampleStartOffset }
            let vadVoiceEnd = vadEnd.flatMap { end in
                end > 0 && end <= state.recentSamples16k.count
                    ? Array(state.recentSamples16k.prefix(end)) : nil
            }
            let vadAfter100ms = vadEnd.flatMap { end in
                end > 0 && end + pauseSamples <= state.recentSamples16k.count
                    ? Array(state.recentSamples16k.prefix(end + pauseSamples)) : nil
            }
            let frozen = FrozenTurnInputs(atVoiceEnd: voiceEnd, after100ms: after100ms,
                                          atVADVoiceEnd: vadVoiceEnd, afterVAD100ms: vadAfter100ms,
                                          requiresNoiseConsensus: needsConsensus)
            state.frozenTurnInputs = frozen
            frozenForScoring = frozen
        }

        // A confirmed prefix already owns the lane's ASR slot. Continue
        // collecting and scoring later speech, but do not queue a whole-phrase
        // snapshot that would repeat that confirmed prefix.
        if state.pendingConfirmedPrefix != nil { return frozenForScoring }

        var candidateSource: CandidateSource? = state.acousticSupport == true ? .smartTurn : nil
        if state.silenceDurationAfterSpeech >= Self.turnConfirmationWindow {
            state.awaitingSpeechContinuation = true
            candidateSource = candidateSource ?? .pauseFallback
        }

        if let candidateSource, !state.candidateActive {
            state.candidateActive = true
            if state.lastAttemptedCandidateRevision != state.speechRevision {
                state.lastAttemptedCandidateRevision = state.speechRevision
                let candidateID = UUID()
                state.candidateID = candidateID
                let acousticallySupported = state.acousticSupport == true
                let queued = enqueueSnapshot(
                    state.audio, lane: lane, session: session,
                    start: state.windowStartSeconds, duration: state.accumulatedDuration,
                    generation: generationAtStart, phraseID: state.phraseID,
                    speechRevision: state.speechRevision,
                    kind: .candidate(source: candidateSource),
                    candidateID: candidateID, acousticallySupported: acousticallySupported
                )
                state.activityFailed = !queued
                if queued, acousticallySupported {
                    state.pendingConfirmedPrefix = PendingConfirmedPrefix(
                        candidateID: candidateID, phaseID: state.phraseID,
                        speechRevision: state.speechRevision, sampleCount: state.audio.sampleCount,
                        startSeconds: state.windowStartSeconds,
                        endSeconds: state.windowStartSeconds + state.accumulatedDuration
                    )
                }
            }
            return frozenForScoring
        }

        // Keep the live preview cadence when Smart Turn is unavailable. This
        // snapshot leaves the full phrase open for a later candidate check.
        if !isTurnDetectionActive, !state.candidateActive, state.accumulatedDuration - state.lastPreviewDuration >= pollInterval,
           recognitionTask == nil, pendingPhrases.isEmpty {
            state.lastPreviewDuration = state.accumulatedDuration
            let queued = enqueueSnapshot(
                state.audio, lane: lane, session: session,
                start: state.windowStartSeconds, duration: state.accumulatedDuration,
                generation: generationAtStart, phraseID: state.phraseID,
                speechRevision: state.speechRevision, kind: .preview
            )
            state.activityFailed = !queued
        }
        return frozenForScoring
    }

    private func scheduleAcousticSupport(
        _ inputs: FrozenTurnInputs,
        lane: Lane,
        generation: Int,
        phraseID: UUID,
        speechRevision: Int
    ) {
        guard let scorer = acousticSupportScorer() else { return }
        let checkID = UUID()
        switch lane {
        case .mic: micStreamState.acousticCheckID = checkID
        case .system: systemStreamState.acousticCheckID = checkID
        }
        acousticCheckIDs.insert(checkID)
        let epoch = streamingEpoch
        let laneIsMic = lane == .mic

        Task.detached(priority: .userInitiated) { [weak self] in
            let supported = scorer(inputs)
            await self?.acousticSupportResolved(
                supported, laneIsMic: laneIsMic, generation: generation, epoch: epoch,
                phraseID: phraseID, speechRevision: speechRevision, checkID: checkID
            )
        }
    }

    private func acousticSupportScorer() -> (@Sendable (FrozenTurnInputs) -> Bool?)? {
        if let turnProbability {
            return { inputs in Self.scoreFrozenInputs(inputs, probability: turnProbability) }
        }
        if let endOfTurn {
            return { inputs in
                guard endOfTurn(inputs.atVoiceEnd) else { return false }
                if !inputs.requiresNoiseConsensus { return true }
                guard let vad = inputs.atVADVoiceEnd else { return false }
                return endOfTurn(vad)
            }
        }
        guard Self.turnDetectionEnabled else { return nil }
        if productionTurnDetector == nil { productionTurnDetector = TurnDetector() }
        guard let detector = productionTurnDetector else { return nil }
        return { inputs in
            Self.scoreFrozenInputs(inputs) { (try? detector.endOfTurnProbability($0)) ?? -1 }
        }
    }

    private static func scoreFrozenInputs(
        _ inputs: FrozenTurnInputs,
        probability: ([Float]) -> Float
    ) -> Bool {
        let voiceEnd = probability(inputs.atVoiceEnd)
        let observedPause = probability(inputs.after100ms)
        guard (0...1).contains(voiceEnd), (0...1).contains(observedPause) else { return false }
        if !inputs.requiresNoiseConsensus { return max(voiceEnd, observedPause) > TurnDetector.threshold }
        // Both views must agree using the recorded pause, never fabricated clean silence.
        guard max(voiceEnd, observedPause) > TurnDetector.threshold,
              let vad = inputs.atVADVoiceEnd, let vadPause = inputs.afterVAD100ms else { return false }
        let vadEnd = probability(vad)
        let vadObservedPause = probability(vadPause)
        guard (0...1).contains(vadEnd), (0...1).contains(vadObservedPause) else { return false }
        return max(vadEnd, vadObservedPause) > TurnDetector.threshold
    }

    private func acousticSupportResolved(
        _ supported: Bool?,
        laneIsMic: Bool,
        generation: Int,
        epoch: Int,
        phraseID: UUID,
        speechRevision: Int,
        checkID: UUID
    ) {
        acousticCheckIDs.remove(checkID)
        guard generation == self.generation, epoch == streamingEpoch else { return }
        guard let session = streamingSession else { return }
        let lane: Lane = laneIsMic ? .mic : .system

        switch lane {
        case .mic:
            guard micStreamState.phraseID == phraseID,
                  micStreamState.speechRevision == speechRevision,
                  micStreamState.acousticCheckID == checkID else { return }
            micStreamState.acousticCheckID = nil
            micStreamState.acousticSupport = supported
            if supported == true { nominateAcousticCandidate(lane: lane, session: session, generation: generation) }
        case .system:
            guard systemStreamState.phraseID == phraseID,
                  systemStreamState.speechRevision == speechRevision,
                  systemStreamState.acousticCheckID == checkID else { return }
            systemStreamState.acousticCheckID = nil
            systemStreamState.acousticSupport = supported
            if supported == true { nominateAcousticCandidate(lane: lane, session: session, generation: generation) }
        }
    }

    private func nominateAcousticCandidate(lane: Lane, session: MeetingSession, generation: Int) {
        switch lane {
        case .mic:
            guard micStreamState.pendingConfirmedPrefix == nil,
                  !micStreamState.candidateActive else { return }
            micStreamState.candidateActive = true
            guard micStreamState.lastAttemptedCandidateRevision != micStreamState.speechRevision else { return }
            micStreamState.lastAttemptedCandidateRevision = micStreamState.speechRevision
            let candidateID = UUID()
            micStreamState.candidateID = candidateID
            let prefixSampleCount = micStreamState.audio.sampleCount
            let startSeconds = micStreamState.windowStartSeconds
            let endSeconds = startSeconds + micStreamState.accumulatedDuration
            let queued = enqueueSnapshot(
                micStreamState.audio, lane: lane, session: session,
                start: startSeconds, duration: micStreamState.accumulatedDuration,
                generation: generation, phraseID: micStreamState.phraseID,
                speechRevision: micStreamState.speechRevision, kind: .candidate(source: .smartTurn),
                candidateID: candidateID, acousticallySupported: true
            )
            micStreamState.activityFailed = !queued
            if queued {
                micStreamState.pendingConfirmedPrefix = PendingConfirmedPrefix(
                    candidateID: candidateID, phaseID: micStreamState.phraseID,
                    speechRevision: micStreamState.speechRevision, sampleCount: prefixSampleCount,
                    startSeconds: startSeconds, endSeconds: endSeconds
                )
            }
        case .system:
            guard systemStreamState.pendingConfirmedPrefix == nil,
                  !systemStreamState.candidateActive else { return }
            systemStreamState.candidateActive = true
            guard systemStreamState.lastAttemptedCandidateRevision != systemStreamState.speechRevision else { return }
            systemStreamState.lastAttemptedCandidateRevision = systemStreamState.speechRevision
            let candidateID = UUID()
            systemStreamState.candidateID = candidateID
            let prefixSampleCount = systemStreamState.audio.sampleCount
            let startSeconds = systemStreamState.windowStartSeconds
            let endSeconds = startSeconds + systemStreamState.accumulatedDuration
            let queued = enqueueSnapshot(
                systemStreamState.audio, lane: lane, session: session,
                start: startSeconds, duration: systemStreamState.accumulatedDuration,
                generation: generation, phraseID: systemStreamState.phraseID,
                speechRevision: systemStreamState.speechRevision, kind: .candidate(source: .smartTurn),
                candidateID: candidateID, acousticallySupported: true
            )
            systemStreamState.activityFailed = !queued
            if queued {
                systemStreamState.pendingConfirmedPrefix = PendingConfirmedPrefix(
                    candidateID: candidateID, phaseID: systemStreamState.phraseID,
                    speechRevision: systemStreamState.speechRevision, sampleCount: prefixSampleCount,
                    startSeconds: startSeconds, endSeconds: endSeconds
                )
            }
        }
    }

    private func enqueueSnapshot(
        _ audio: LivePhraseAudio,
        lane: Lane,
        session: MeetingSession,
        start: Double,
        duration: Double,
        generation: Int,
        phraseID: UUID,
        speechRevision: Int,
        kind: PendingPhraseKind,
        candidateID: UUID? = nil,
        acousticallySupported: Bool = false
    ) -> Bool {
        guard audio.sampleCount > 0 else { return false }
        let prefixSampleCount = kind.isCandidate ? audio.sampleCount : 0
        if kind.isCandidate {
            discardSupersededCandidates(lane: lane, epoch: streamingEpoch,
                                        phraseID: phraseID, speechRevision: speechRevision)
        }
        do {
            let url = try audio.snapshot()
            let index: Int
            switch lane {
            case .mic:
                index = micStreamIndex
                micStreamIndex += 1
            case .system:
                index = systemStreamIndex
                systemStreamIndex += 1
            }
            let chunk = MeetingChunk(
                index: index,
                fileName: "live-\(lane.rawValue)-\(index).wav",
                startedAt: session.startedAt.addingTimeInterval(start),
                endedAt: session.startedAt.addingTimeInterval(start + duration)
            )
            pendingPhrases.append(PendingPhrase(
                audioURL: url, lane: lane, session: session, chunk: chunk,
                generation: generation, epoch: streamingEpoch, phraseID: phraseID,
                speechRevision: speechRevision, candidateID: candidateID,
                prefixSampleCount: prefixSampleCount,
                acousticSupportAtSnapshot: acousticallySupported, kind: kind
            ))
            if recognitionTask == nil {
                recognitionTask = Task { [weak self] in await self?.recognizePendingPhrases() }
            }
            return true
        } catch {
            DebugLogger.shared.log(
                "live phrase snapshot failed (\(lane.rawValue)): \(error.localizedDescription)",
                source: "PhraseEndLiveTranscript"
            )
            return false
        }
    }

    private func discardSupersededCandidates(
        lane: Lane,
        epoch: Int,
        phraseID: UUID,
        speechRevision: Int
    ) {
        var retained: [PendingPhrase] = []
        retained.reserveCapacity(pendingPhrases.count)
        for phrase in pendingPhrases {
            let isCandidate: Bool
            if case .candidate = phrase.kind { isCandidate = true } else { isCandidate = false }
            if isCandidate, phrase.lane == lane,
               (phrase.epoch != epoch || phrase.phraseID != phraseID || phrase.speechRevision != speechRevision) {
                try? FileManager.default.removeItem(at: phrase.audioURL)
            } else {
                retained.append(phrase)
            }
        }
        pendingPhrases = retained
    }

    /// ASR is serialized, while the collector keeps draining both audio lanes.
    private func recognizePendingPhrases() async {
        defer { recognitionTask = nil }
        while !pendingPhrases.isEmpty {
            let phrase = pendingPhrases.removeFirst()
            defer { try? FileManager.default.removeItem(at: phrase.audioURL) }
            guard isCurrent(phrase) else { continue }

            let text: String
            do {
                text = try await recognizer.transcribePartial(audioURL: phrase.audioURL, language: languageLock.current)
            } catch {
                DebugLogger.shared.log(
                    "live candidate ASR failed for \(phrase.chunk.index) (\(phrase.lane.rawValue)): \(error.localizedDescription)",
                    source: "PhraseEndLiveTranscript"
                )
                if phrase.kind.isCandidate { rejectCandidate(phrase) }
                continue
            }
            guard isCurrent(phrase) else { continue }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                if phrase.kind.isCandidate { rejectCandidate(phrase) }
                continue
            }

            var phraseComplete = false
            if case .candidate(let source) = phrase.kind {
                let acousticSupport = await currentAcousticSupport(for: phrase)
                guard isCurrent(phrase) else { continue }
                if acousticSupport == true, !confirmCandidatePrefix(phrase) { continue }

                // Audio may already be in the sink but not yet visited by the
                // periodic collector. Drain before either previewing this
                // snapshot or asking the semantic model to judge it.
                await drainCurrentStreamingAudio(generationAtStart: phrase.generation)
                guard isCurrent(phrase) else { continue }

                if acousticSupport == true {
                    await awaitVerifierPreparation(for: phrase)
                    guard isCurrent(phrase) else { continue }
                    let context = phrase.lane == .mic ? micStreamState.completedContext : systemStreamState.completedContext
                    let verdict = await semanticVerifier.verify(text: trimmed,
                        previousCompletedThought: context.isEmpty ? nil : context)
                    guard isCurrent(phrase) else { continue }

                    // Apply buffered activity and any stronger noise policy before
                    // committing. A supported prefix can still survive later speech.
                    await drainCurrentStreamingAudio(generationAtStart: phrase.generation)
                    guard isCurrent(phrase) else { continue }

                    if verdict == .complete {
                        phraseComplete = acceptCandidate(phrase)
                        if phraseComplete {
                            let acceptedContext = String((context + "\n" + trimmed).suffix(2048))
                            if phrase.lane == .mic { micStreamState.completedContext = acceptedContext }
                            else { systemStreamState.completedContext = acceptedContext }
                        }
                    } else {
                        rejectCandidate(phrase)
                        let sourceName = source == .smartTurn ? "smart-turn" : "pause-fallback"
                        DebugLogger.shared.log(
                            "live phrase held after \(sourceName) candidate (\(phrase.lane.rawValue)): \(verdict.rawValue)",
                            source: "PhraseEndLiveTranscript"
                        )
                    }
                } else {
                    let sourceName = source == .smartTurn ? "smart-turn" : "pause-fallback"
                    let acousticName = acousticSupport.map { $0 ? "supported" : "negative" } ?? "unavailable"
                    DebugLogger.shared.log(
                        "live phrase preview after \(sourceName) candidate (\(phrase.lane.rawValue)): acoustic=\(acousticName)",
                        source: "PhraseEndLiveTranscript"
                    )
                }
            }

            deliverRecognizedPartial(
                trimmed, lane: phrase.lane,
                speakerID: phrase.lane == .mic ? "You" : Self.systemLaneLabel,
                session: phrase.session, chunk: phrase.chunk,
                generationAtStart: phrase.generation,
                phraseComplete: phraseComplete, expectedStreamingEpoch: phrase.epoch
            )
        }
    }

    private func isCurrent(_ phrase: PendingPhrase) -> Bool {
        guard !Task.isCancelled, generation == phrase.generation, streamingEpoch == phrase.epoch else { return false }
        let state = phrase.lane == .mic ? micStreamState : systemStreamState
        guard !state.activityFailed, state.phraseID == phrase.phraseID else { return false }
        if phrase.kind.isCandidate,
           let prefix = state.pendingConfirmedPrefix,
           prefix.candidateID == phrase.candidateID {
            return state.pendingConfirmedPrefix?.candidateID == phrase.candidateID
                && state.pendingConfirmedPrefix?.phaseID == phrase.phraseID
                && state.pendingConfirmedPrefix?.sampleCount == phrase.prefixSampleCount
        }
        return state.speechRevision == phrase.speechRevision
            && (!phrase.kind.isCandidate || state.candidateID == phrase.candidateID)
    }

    private func currentAcousticSupport(for phrase: PendingPhrase) async -> Bool? {
        if hasConfirmedPrefix(phrase) { return true }
        if phrase.acousticSupportAtSnapshot { return isCurrent(phrase) ? true : nil }
        while true {
            guard generation == phrase.generation, streamingEpoch == phrase.epoch else { return nil }
            let state = phrase.lane == .mic ? micStreamState : systemStreamState
            if state.pendingConfirmedPrefix?.candidateID == phrase.candidateID { return true }
            guard state.phraseID == phrase.phraseID, state.speechRevision == phrase.speechRevision else { return nil }
            if state.acousticCheckID == nil { return state.acousticSupport }
            await Task.yield()
        }
    }

    private func hasConfirmedPrefix(_ phrase: PendingPhrase) -> Bool {
        let state = phrase.lane == .mic ? micStreamState : systemStreamState
        return state.phraseID == phrase.phraseID
            && state.pendingConfirmedPrefix?.candidateID == phrase.candidateID
            && state.pendingConfirmedPrefix?.sampleCount == phrase.prefixSampleCount
    }

    private func confirmCandidatePrefix(_ phrase: PendingPhrase) -> Bool {
        guard phrase.kind.isCandidate, let candidateID = phrase.candidateID,
              generation == phrase.generation, streamingEpoch == phrase.epoch else { return false }
        let startSeconds = phrase.chunk.startedAt.timeIntervalSince(phrase.session.startedAt)
        let endSeconds = phrase.chunk.endedAt.timeIntervalSince(phrase.session.startedAt)
        switch phrase.lane {
        case .mic:
            guard micStreamState.phraseID == phrase.phraseID,
                  micStreamState.speechRevision == phrase.speechRevision,
                  micStreamState.candidateID == candidateID else {
                return micStreamState.pendingConfirmedPrefix?.candidateID == candidateID
            }
            if micStreamState.pendingConfirmedPrefix == nil {
                micStreamState.pendingConfirmedPrefix = PendingConfirmedPrefix(
                    candidateID: candidateID, phaseID: phrase.phraseID,
                    speechRevision: phrase.speechRevision, sampleCount: phrase.prefixSampleCount,
                    startSeconds: startSeconds, endSeconds: endSeconds
                )
            }
            return micStreamState.pendingConfirmedPrefix?.candidateID == candidateID
        case .system:
            guard systemStreamState.phraseID == phrase.phraseID,
                  systemStreamState.speechRevision == phrase.speechRevision,
                  systemStreamState.candidateID == candidateID else {
                return systemStreamState.pendingConfirmedPrefix?.candidateID == candidateID
            }
            if systemStreamState.pendingConfirmedPrefix == nil {
                systemStreamState.pendingConfirmedPrefix = PendingConfirmedPrefix(
                    candidateID: candidateID, phaseID: phrase.phraseID,
                    speechRevision: phrase.speechRevision, sampleCount: phrase.prefixSampleCount,
                    startSeconds: startSeconds, endSeconds: endSeconds
                )
            }
            return systemStreamState.pendingConfirmedPrefix?.candidateID == candidateID
        }
    }

    private func awaitVerifierPreparation(for phrase: PendingPhrase) async {
        guard isCurrent(phrase), verifierPreparationEpoch == phrase.epoch,
              let preparation = verifierPreparationTask else { return }
        await preparation.value
    }

    private func rejectCandidate(_ phrase: PendingPhrase) {
        guard phrase.kind.isCandidate, let candidateID = phrase.candidateID else { return }
        var continuationReady = false

        switch phrase.lane {
        case .mic:
            guard micStreamState.phraseID == phrase.phraseID else { return }
            if let prefix = micStreamState.pendingConfirmedPrefix, prefix.candidateID == candidateID {
                micStreamState.pendingConfirmedPrefix = nil
                micStreamState.candidateID = nil
                if prefix.continuationSpeechStarted {
                    micStreamState.candidateActive = false
                    continuationReady = true
                } else {
                    micStreamState.candidateActive = true
                    micStreamState.lastAttemptedCandidateRevision = micStreamState.speechRevision
                }
            } else if micStreamState.speechRevision == phrase.speechRevision,
                      micStreamState.candidateID == candidateID {
                micStreamState.candidateID = nil
                micStreamState.candidateActive = true
                micStreamState.lastAttemptedCandidateRevision = micStreamState.speechRevision
            }
        case .system:
            guard systemStreamState.phraseID == phrase.phraseID else { return }
            if let prefix = systemStreamState.pendingConfirmedPrefix, prefix.candidateID == candidateID {
                systemStreamState.pendingConfirmedPrefix = nil
                systemStreamState.candidateID = nil
                if prefix.continuationSpeechStarted {
                    systemStreamState.candidateActive = false
                    continuationReady = true
                } else {
                    systemStreamState.candidateActive = true
                    systemStreamState.lastAttemptedCandidateRevision = systemStreamState.speechRevision
                }
            } else if systemStreamState.speechRevision == phrase.speechRevision,
                      systemStreamState.candidateID == candidateID {
                systemStreamState.candidateID = nil
                systemStreamState.candidateActive = true
                systemStreamState.lastAttemptedCandidateRevision = systemStreamState.speechRevision
            }
        }

        if continuationReady {
            reevaluateCurrentPhrase(lane: phrase.lane, session: phrase.session, generation: phrase.generation)
        }
    }

    private func reevaluateCurrentPhrase(lane: Lane, session: MeetingSession, generation: Int) {
        let elapsed = lane == .mic ? micElapsedSeconds : systemElapsedSeconds
        switch lane {
        case .mic:
            var state = micStreamState
            let frozen = evaluateCandidate(lane: lane, session: session, generationAtStart: generation,
                                           state: &state, elapsed: elapsed)
            micStreamState = state
            if let frozen {
                scheduleAcousticSupport(frozen, lane: lane, generation: generation,
                                        phraseID: state.phraseID, speechRevision: state.speechRevision)
            }
        case .system:
            var state = systemStreamState
            let frozen = evaluateCandidate(lane: lane, session: session, generationAtStart: generation,
                                           state: &state, elapsed: elapsed)
            systemStreamState = state
            if let frozen {
                scheduleAcousticSupport(frozen, lane: lane, generation: generation,
                                        phraseID: state.phraseID, speechRevision: state.speechRevision)
            }
        }
    }

    private func acceptCandidate(_ phrase: PendingPhrase) -> Bool {
        let elapsed = phrase.lane == .mic ? micElapsedSeconds : systemElapsedSeconds
        switch phrase.lane {
        case .mic:
            guard micStreamState.phraseID == phrase.phraseID,
                  let prefix = micStreamState.pendingConfirmedPrefix,
                  prefix.candidateID == phrase.candidateID,
                  prefix.sampleCount == phrase.prefixSampleCount else { return false }
            do { try micStreamState.audio.consumePrefix(sampleCount: prefix.sampleCount) }
            catch {
                micStreamState.activityFailed = true
                DebugLogger.shared.log("live phrase prefix consume failed (mic): \(error.localizedDescription)",
                                       source: "PhraseEndLiveTranscript")
                rejectCandidate(phrase)
                return false
            }
            finishConsumedPrefix(prefix, in: &micStreamState, elapsed: elapsed)
        case .system:
            guard systemStreamState.phraseID == phrase.phraseID,
                  let prefix = systemStreamState.pendingConfirmedPrefix,
                  prefix.candidateID == phrase.candidateID,
                  prefix.sampleCount == phrase.prefixSampleCount else { return false }
            do { try systemStreamState.audio.consumePrefix(sampleCount: prefix.sampleCount) }
            catch {
                systemStreamState.activityFailed = true
                DebugLogger.shared.log("live phrase prefix consume failed (system): \(error.localizedDescription)",
                                       source: "PhraseEndLiveTranscript")
                rejectCandidate(phrase)
                return false
            }
            finishConsumedPrefix(prefix, in: &systemStreamState, elapsed: elapsed)
        }
        if phrase.lane == .mic ? micStreamState.hasSpeech : systemStreamState.hasSpeech {
            reevaluateCurrentPhrase(lane: phrase.lane, session: phrase.session, generation: phrase.generation)
        }
        return true
    }

    private func finishConsumedPrefix(_ prefix: PendingConfirmedPrefix, in state: inout LaneStreamState, elapsed: Double) {
        // ASR owns only the suffix; Smart Turn may hear the preceding accepted thought.
        state.recentSampleStartOffset = state.audio.sampleCount - state.recentSamples16k.count
        state.vadVoiceEndOffset = state.vadVoiceEndOffset.flatMap {
            $0 > prefix.sampleCount ? $0 - prefix.sampleCount : nil
        }
        if speechActivity != nil {
            let windowBase = state.activitySampleCount - state.audio.sampleCount
            state.hasSpeech = state.vadVoiceEndOffset != nil
                && (state.activityVoiceEndSample ?? windowBase) > windowBase
        }
        state.pendingConfirmedPrefix = nil
        state.candidateID = nil
        state.candidateActive = false

        // The next word may still be in the detector's partial VAD block.
        // Absence of speech evidence is not a quiet boundary until that PCM
        // has actually been analyzed. Keep it without certifying it as speech.
        let hasPendingActivity = speechActivity != nil
            && state.activityAnalyzedSampleCount < state.activitySampleCount
        guard prefix.continuationSpeechStarted || hasPendingActivity, state.audio.sampleCount > 0 else {
            state.resetWindow(at: elapsed)
            return
        }

        state.phraseID = UUID()
        state.lastAttemptedCandidateRevision = nil
        state.lastPreviewDuration = 0
        state.frozenTurnInputs = nil
        state.acousticSupport = nil
        state.acousticCheckID = nil
        state.windowStartSeconds = prefix.endSeconds
        state.accumulatedDuration = Double(state.audio.sampleCount) / Self.streamSampleRate
    }

    private func drainCurrentStreamingAudio(generationAtStart: Int) async {
        guard let session = streamingSession, let sink = streamingSink,
              generation == generationAtStart else { return }
        let epoch = streamingEpoch
        await drainAndEmit(lane: .system, session: session, sink: sink, generationAtStart: generationAtStart)
        await drainAndEmit(lane: .mic, session: session, sink: sink, generationAtStart: generationAtStart)
        // Join activity work already submitted by another drain before using its verdict.
        for lane in [Lane.system, Lane.mic] {
            while speechActivity != nil, generation == generationAtStart, streamingEpoch == epoch {
                await refreshSpeechActivity([], lane: lane, generation: generationAtStart)
                let state = lane == .mic ? micStreamState : systemStreamState
                let received = lane == .mic ? micActivitySampleCount : systemActivitySampleCount
                if state.activityFailed || state.activitySampleCount == received { break }
            }
        }
    }

    /// Test/replay synchronization point. It drains audio currently in both
    /// capture rings and waits for already nominated ASR/verifier work. It
    /// neither forces a candidate nor commits an unverified phrase.
    func settleStreamingForTesting() async {
        guard streamingSession != nil, streamingSink != nil else { return }
        await tick(generation: generation)
        while recognitionTask != nil || !pendingPhrases.isEmpty || !acousticCheckIDs.isEmpty {
            if recognitionTask == nil, !pendingPhrases.isEmpty {
                recognitionTask = Task { [weak self] in await self?.recognizePendingPhrases() }
            }
            await Task.yield()
        }
        // A verifier may have yielded while later audio arrived. Drain that
        // input too, then wait for any newly nominated work without forcing it.
        await drainCurrentStreamingAudio(generationAtStart: generation)
        while recognitionTask != nil || !pendingPhrases.isEmpty || !acousticCheckIDs.isEmpty { await Task.yield() }
    }

    struct EchoFilteredMicSlices {
        /// Phrase PCM keeps its original duration. Suppressed slices are zeroed.
        let audioSamples: [Int16]
        let suppressedSliceCount: Int
    }

    /// Zeroes leaked correlation windows while preserving all other PCM.
    /// Production passes complete, correlation-aligned windows; incomplete
    /// input stays in `LaneStreamState.pendingEchoSamples16k` until it can be
    /// judged without losing the samples that preceded the verdict.
    static func filterEchoSlices(gate: EchoGate, samples: [Int16]) -> EchoFilteredMicSlices {
        let samplesPerMs = Self.streamSampleRate / 1000.0
        let sliceSize = max(1, Int((Double(gate.correlationWindowMilliseconds) * samplesPerMs).rounded()))
        precondition(samples.count.isMultiple(of: sliceSize), "echo filtering requires complete correlation windows")

        var audioSamples: [Int16] = []
        audioSamples.reserveCapacity(samples.count)
        var suppressedSliceCount = 0
        var index = 0
        while index < samples.count {
            let end = index + sliceSize
            let slice = Array(samples[index..<end])
            let verdict = gate.pushMic(slice)
            switch verdict.decision {
            case .leak, .holdover:
                audioSamples.append(contentsOf: repeatElement(0, count: slice.count))
                suppressedSliceCount += 1
            case .pending, .bargeIn, .speech:
                audioSamples.append(contentsOf: slice)
            }
            index = end
        }
        return EchoFilteredMicSlices(
            audioSamples: audioSamples,
            suppressedSliceCount: suppressedSliceCount
        )
    }

    /// Diagnostic decision retained for callers that need to know whether
    /// any correlation-sized slice of a mic window reads as a leak.
    static func windowIsLeak(gate: EchoGate, samples: [Int16]) -> Bool {
        let samplesPerMs = Self.streamSampleRate / 1000.0
        let sliceSize = max(1, Int((Double(gate.correlationWindowMilliseconds) * samplesPerMs).rounded()))
        var index = 0
        var leaked = false
        while index < samples.count {
            let end = min(index + sliceSize, samples.count)
            if gate.pushMic(Array(samples[index..<end])).decision == .leak { leaked = true }
            index = end
        }
        return leaked
    }

    /// Resamples the mic lane's native-rate `Float` window down to the
    /// streaming target (16 kHz mono `Int16`), off the realtime thread -
    /// see `LiveAudioSink`'s doc comment for why this conversion is done
    /// here, at drain time, rather than inside the realtime tap callback.
    /// Returns `[]` (never throws) on any setup failure, which
    /// `drainAndEmit` already treats as "nothing to emit", the same as a
    /// window that turned out to be silent.
    private func resampleMicToStreamRate(_ floatSamples: [Float], nativeRate: Double) -> [Int16] {
        // At the target rate there is nothing to resample. AVAudioConverter's
        // priming otherwise delays speech into the next silence window.
        if nativeRate == Self.streamSampleRate {
            return floatSamples.map { sample in
                guard sample.isFinite else { return 0 }
                return Int16(min(32_767, max(-32_768, sample * 32_768)).rounded())
            }
        }
        let converter: AVAudioConverter
        let sourceFormat: AVAudioFormat
        if let cached = cachedMicConverter, cached.rate == nativeRate {
            converter = cached.converter
            sourceFormat = cached.sourceFormat
        } else {
            guard let newSourceFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: nativeRate, channels: 1, interleaved: false
            ), let targetFormat = AVAudioFormat(
                commonFormat: .pcmFormatInt16, sampleRate: Self.streamSampleRate, channels: 1, interleaved: true
            ), let newConverter = AVAudioConverter(from: newSourceFormat, to: targetFormat) else {
                return []
            }
            converter = newConverter
            sourceFormat = newSourceFormat
            cachedMicConverter = (nativeRate, newSourceFormat, newConverter)
        }

        guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: AVAudioFrameCount(floatSamples.count)),
              let inputChannelData = inputBuffer.floatChannelData else {
            return []
        }
        inputBuffer.frameLength = AVAudioFrameCount(floatSamples.count)
        floatSamples.withUnsafeBufferPointer { source in
            guard let base = source.baseAddress else { return }
            inputChannelData[0].update(from: base, count: source.count)
        }

        let ratio = Self.streamSampleRate / nativeRate
        let capacity = AVAudioFrameCount(Double(floatSamples.count) * ratio) + 4_096
        guard let outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: Self.streamSampleRate, channels: 1, interleaved: true
        ), let outputBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
            return []
        }

        var suppliedInput = false
        var convertError: NSError?
        let status = converter.convert(to: outputBuffer, error: &convertError) { _, inputStatus in
            if suppliedInput {
                inputStatus.pointee = .noDataNow
                return nil
            }
            suppliedInput = true
            inputStatus.pointee = .haveData
            return inputBuffer
        }
        guard status != .error, outputBuffer.frameLength > 0, let outputChannelData = outputBuffer.int16ChannelData else {
            return []
        }
        return Array(UnsafeBufferPointer(start: outputChannelData[0], count: Int(outputBuffer.frameLength)))
    }

    private func logPhraseStorageFailure(_ error: Error, lane: Lane) {
        DebugLogger.shared.log("live phrase storage failed (\(lane.rawValue)): \(error.localizedDescription)",
                               source: "PhraseEndLiveTranscript")
    }

    /// One finished chunk landed - the same event
    /// `MeetingRecorder.onChunkFinished` fires, in the shape that callback
    /// already carries: `session` and `chunk` are `MeetingStore`'s own
    /// value types, `micURL` is the mic lane's file for this chunk exactly
    /// as the callback hands it over, and `systemURL` is the paired
    /// system-lane file for the same chunk when one was recorded (resolved
    /// by the caller from `chunk.systemFileName`, since `PhraseEndLiveTranscript`
    /// has no `MeetingStore` to resolve it with itself).
    ///
    /// Transcribes the mic lane (always - it is the only lane every chunk
    /// has) and, if present, the system lane, and emits one partial segment
    /// per lane that actually produced non-empty text.
    func chunkFinished(
        session: MeetingSession,
        chunk: MeetingChunk,
        micURL: URL,
        systemURL: URL? = nil
    ) async {
        let generationAtStart = generation

        await emitPartial(
            audioURL: micURL,
            lane: .mic,
            speakerID: "You",
            session: session,
            chunk: chunk,
            generationAtStart: generationAtStart
        )

        if let systemURL {
            await emitPartial(
                audioURL: systemURL,
                lane: .system,
                speakerID: Self.systemLaneLabel,
                session: session,
                chunk: chunk,
                generationAtStart: generationAtStart
            )
        }
    }

    private func emitPartial(
        audioURL: URL,
        lane: Lane,
        speakerID: String,
        session: MeetingSession,
        chunk: MeetingChunk,
        generationAtStart: Int,
        phraseComplete: Bool = false,
        expectedStreamingEpoch: Int? = nil
    ) async {
        let text: String
        let wasLocked = languageLock.current
        do {
            text = try await recognizer.transcribePartial(audioURL: audioURL, language: wasLocked)
        } catch {
            DebugLogger.shared.log(
                "live partial failed for chunk \(chunk.index) (\(lane.rawValue)): \(error.localizedDescription)",
                source: "PhraseEndLiveTranscript"
            )
            return
        }

        // A chunk that resolved after `stop()` invalidated this pass is
        // stale - dropped, never delivered. See `generation`'s doc comment.
        guard !Task.isCancelled, generation == generationAtStart else { return }
        if let expectedStreamingEpoch, expectedStreamingEpoch != streamingEpoch { return }

        deliverRecognizedPartial(
            text, lane: lane, speakerID: speakerID, session: session, chunk: chunk,
            generationAtStart: generationAtStart, phraseComplete: phraseComplete,
            expectedStreamingEpoch: expectedStreamingEpoch
        )
    }

    private func deliverRecognizedPartial(
        _ text: String,
        lane: Lane,
        speakerID: String,
        session: MeetingSession,
        chunk: MeetingChunk,
        generationAtStart: Int,
        phraseComplete: Bool,
        expectedStreamingEpoch: Int?
    ) {
        guard !Task.isCancelled, generation == generationAtStart else { return }
        if let expectedStreamingEpoch, expectedStreamingEpoch != streamingEpoch { return }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Silence: no words, no partial. A live view that repaints silence
        // is worse than one that simply waits - matching exactly the
        // "empty text = nothing to report" rule the final pass already
        // uses in `MeetingCoordinator.buildMicSegments`/`buildSystemSegments`.
        guard !trimmed.isEmpty else { return }

        // Auto's lock is built and broken from what windows actually say,
        // never from the code they were asked for - see `LiveLanguageLock`.
        // Both lanes vote into the one meeting-wide lock; a no-op under an
        // explicit choice.
        languageLock.castVote(recognizedText: trimmed)

        let ordinal: Int
        switch lane {
        case .mic:
            ordinal = micOrdinal
            micOrdinal += 1
        case .system:
            ordinal = systemOrdinal
            systemOrdinal += 1
        }

        // Meeting-relative times use the identical rounding
        // `MeetingCoordinator.milliseconds(from:to:)` uses
        // (`Int((interval * 1_000).rounded())`) - not called directly only
        // because that static func is `@MainActor`-isolated (it lives on
        // `MeetingCoordinator`, a `@MainActor` class) and this is a plain
        // actor, so calling it would mean hopping to the main thread for
        // pure arithmetic on every chunk. `LiveTranscriptTests` cross-checks
        // this formula against `MeetingCoordinator.buildMicSegments`'s real
        // output for the same chunk and asserts they are exactly equal, so
        // agreement is proven empirically rather than merely assumed from
        // reading two copies of the same one-liner.
        //
        // The mic lane's window is exactly the chunk's own start/end, which
        // is exactly what `buildMicSegments` uses too, so a mic partial's
        // times equal what the final mic segment for that same chunk will
        // carry - not just close, equal. The system lane has no live
        // diarizer to give it a sub-chunk turn boundary, so its partial
        // spans the whole chunk window instead; the final, diarized pass
        // narrows that to the actual turn - both are anchored on the same
        // `session.startedAt` clock, so the live guess is always a superset
        // of, and consistent with, whatever the final pass narrows it to,
        // never off-clock.
        let startMs = Self.milliseconds(from: session.startedAt, to: chunk.startedAt)
        let endMs = Self.milliseconds(from: session.startedAt, to: chunk.endedAt)

        // Revisions of an open streaming phrase replace one UI row; a consumed prefix starts a new identity.
        let segmentID = expectedStreamingEpoch == nil
            ? "partial-" + MeetingSegment.id(meetingID: session.id, lane: lane, ordinal: ordinal)
            : "partial-live-" + MeetingSegment.id(meetingID: session.id, lane: lane, ordinal: startMs)
        let segment = MeetingSegment(
            // Prefixed so a partial's id can never collide with a stored,
            // final segment's id - not even by coincidence of matching
            // meeting/lane/ordinal, since a final segment's id never starts
            // with "partial-".
            segmentID: segmentID,
            meetingID: session.id,
            speakerID: speakerID,
            profileID: nil,
            startMs: startMs,
            endMs: endMs,
            text: trimmed,
            textEdited: nil,
            language: Self.detectedLanguage(for: trimmed),
            sttConfidence: nil,
            diarizationConfidence: nil,
            isPartial: true,
            lane: lane,
            chunkIndex: chunk.index
        )
        onPartial?(segment)
        if phraseComplete { onCompletedPhrase?(segment) }
    }

    /// Identical to `MeetingCoordinator.milliseconds(from:to:)` (which is
    /// `@MainActor`-isolated and so cannot be called synchronously from a
    /// plain actor). See the call site above for why this is a deliberate,
    /// tested duplication of one line rather than a hop to the main thread.
    private static func milliseconds(from start: Date, to date: Date) -> Int {
        Int((date.timeIntervalSince(start) * 1_000).rounded())
    }

    /// Identical to `MeetingCoordinator.detectedLanguage(for:)`, for the
    /// same `@MainActor`-isolation reason as `milliseconds` above.
    private static func detectedLanguage(for text: String) -> String? {
        NLLanguageRecognizer.dominantLanguage(for: text)?.rawValue
    }
}
