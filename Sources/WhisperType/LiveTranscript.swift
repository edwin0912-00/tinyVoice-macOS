import AVFoundation
import Foundation
import NaturalLanguage

// Beta streaming implementation, retained for the default-off phrase-end switch.
actor LiveTranscript {

    /// The system lane, live, has no diarizer run against it - diarizing
    /// needs the whole joined system-audio stream and produces a turn order
    /// only once that stream is complete (see
    /// `MeetingCoordinator.buildSystemSegments`), which is exactly the kind
    /// of multi-chunk, end-of-meeting work `LiveTranscript` cannot do while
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
    /// How many live mic windows this pass dropped as leaked system audio.
    private var liveEchoDropped = 0
    private var onPartial: ((MeetingSegment) -> Void)?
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

    private var streamingSession: MeetingSession?
    private var streamingSink: LiveAudioSink?
    private var pollTask: Task<Void, Never>?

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
    /// are) must clear this to be treated as speech rather than silence.
    /// This is the "use the level the buffers already carry" the brief
    /// asks for - no separate VAD model, just the energy already present
    /// in the samples. Roughly -40 dBFS: quiet enough that ordinary speech
    /// clears it with room to spare, loud enough that room tone, fan noise
    /// and a muted line's residual hiss do not.
    static let silenceRMSThreshold: Float = 0.01

    private static let streamSampleRate = 16_000.0
    private static let streamOutputSettings: [String: Any] = [
        AVFormatIDKey: Int(kAudioFormatLinearPCM),
        AVSampleRateKey: streamSampleRate,
        AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false,
        AVLinearPCMIsBigEndianKey: false
    ]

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
    private var productionTurnDetector: TurnDetector?

    var isTurnDetectionActive: Bool {
        endOfTurn != nil || Self.turnDetectionEnabled
    }

    private func checkTurnComplete(_ samples16k: [Float]) -> Bool {
        if let customEndOfTurn = endOfTurn {
            return customEndOfTurn(samples16k)
        }
        guard Self.turnDetectionEnabled else { return false }
        if productionTurnDetector == nil {
            productionTurnDetector = TurnDetector()
        }
        return productionTurnDetector?.isTurnComplete(samples16k) ?? false
    }

    private struct LaneStreamState {
        var accumulatedSamples: [Int16] = []
        var recentSamples16k: [Float] = []
        var accumulatedDuration: Double = 0
        var hasSpeech: Bool = false
        var silenceDurationAfterSpeech: Double = 0
        var lastTurnCheckTime: Double = -1
        var windowStartSeconds: Double = 0

        mutating func resetWindow(at elapsed: Double) {
            accumulatedSamples.removeAll(keepingCapacity: true)
            accumulatedDuration = 0
            hasSpeech = false
            silenceDurationAfterSpeech = 0
            lastTurnCheckTime = -1
            windowStartSeconds = elapsed
        }
    }

    private var micStreamState = LaneStreamState()
    private var systemStreamState = LaneStreamState()

    init(
        recognizer: LivePartialRecognizing,
        pollInterval: TimeInterval = LiveTranscript.productionPollInterval,
        languageSetting: @escaping @Sendable () -> String? = { MeetingLanguageSettings.choice().explicitCode },
        endOfTurn: (@Sendable (_ samples16k: [Float]) -> Bool)? = nil
    ) {
        self.recognizer = recognizer
        self.pollInterval = pollInterval
        self.languageSetting = languageSetting
        self.languageLock = LiveLanguageLock(explicit: languageSetting())
        self.endOfTurn = endOfTurn
    }

    /// The language currently pinned for the recogniser - an explicit
    /// choice, Auto's current vote-formed lock, or nil when Auto has none
    /// yet (including right after a break, while it re-votes).
    var lockedLanguage: String? { languageLock.current }

    /// Registers where partial segments go. Not a constructor argument so a
    /// caller can attach/detach a live view without rebuilding
    /// `LiveTranscript` (and losing its ordinal bookkeeping) each time.
    func setOnPartial(_ handler: @escaping (MeetingSegment) -> Void) {
        onPartial = handler
    }

    /// Ends the current live pass: invalidates any recognitions already in
    /// flight (their results, once they arrive, are silently dropped - see
    /// `generation` above) and clears per-lane ordinal counters. Call this
    /// when a meeting stops (the final pass is about to make these partials
    /// obsolete) or before reusing one `LiveTranscript` for a new meeting.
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

    // MARK: - Streaming (0.5-2 s cadence)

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
        streamingSession = session
        streamingSink = sink
        languageLock = LiveLanguageLock(explicit: languageSetting())
        micElapsedSeconds = 0
        systemElapsedSeconds = 0
        micStreamIndex = 0
        systemStreamIndex = 0
        cachedMicConverter = nil
        echoGate = EchoGate(sampleRate: Int(Self.streamSampleRate))
        liveEchoDropped = 0
        micStreamState = LaneStreamState()
        systemStreamState = LaneStreamState()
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
        pollTask?.cancel()
        pollTask = nil
        streamingSession = nil
        streamingSink = nil
        echoGate = nil
        micStreamState = LaneStreamState()
        systemStreamState = LaneStreamState()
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
        await drainAndEmit(lane: .mic, session: session, sink: sink, generationAtStart: generationAtStart)
    }

    /// One lane's half of one tick: drains whatever `sink` accumulated for
    /// `lane` since the last drain, advances that lane's elapsed-time clock
    /// by the drained window's real duration (always - see
    /// `micElapsedSeconds`'s doc comment), and - only if the window's level
    /// says there was speech in it - writes it to a short-lived temp WAV
    /// and runs it through the exact same `emitPartial` the chunk-based
    /// path uses, wrapped in a synthetic `MeetingChunk` whose
    /// `startedAt`/`endedAt` are this window's real meeting-relative
    /// bounds. The temp file is removed once `emitPartial` returns,
    /// whether or not it emitted anything - streamed windows are audio
    /// scratch work, never meeting-owned files the way chunk WAVs are.
    private func drainAndEmit(
        lane: Lane,
        session: MeetingSession,
        sink: LiveAudioSink,
        generationAtStart: Int
    ) async {
        let sliceDuration: Double
        let samples16k: [Int16]
        let isSpeech: Bool

        switch lane {
        case .mic:
            let raw = sink.drainMic()
            guard !raw.isEmpty else { return }
            let nativeRate = max(sink.currentMicSampleRate(), 1)
            sliceDuration = Double(raw.count) / nativeRate
            micElapsedSeconds += sliceDuration
            isSpeech = Self.rmsLevel(raw) >= Self.silenceRMSThreshold
            samples16k = resampleMicToStreamRate(raw, nativeRate: nativeRate)
        case .system:
            let raw = sink.drainSystem()
            guard !raw.isEmpty else { return }
            sliceDuration = Double(raw.count) / Self.streamSampleRate
            systemElapsedSeconds += sliceDuration
            echoGate?.pushFarEnd(raw)
            isSpeech = Self.rmsLevel(raw) >= Self.silenceRMSThreshold
            samples16k = raw
        }

        guard !samples16k.isEmpty else { return }

        let float16k = samples16k.map { Float($0) / 32_768.0 }
        let currentElapsed = lane == .mic ? micElapsedSeconds : systemElapsedSeconds

        let shouldEmit: Bool
        let samplesToEmit: [Int16]
        let windowStart: Double
        let windowEnd: Double
        let index: Int

        switch lane {
        case .mic:
            micStreamState.accumulatedSamples.append(contentsOf: samples16k)
            micStreamState.recentSamples16k.append(contentsOf: float16k)
            if micStreamState.recentSamples16k.count > TurnDetector.windowSamples {
                micStreamState.recentSamples16k.removeFirst(micStreamState.recentSamples16k.count - TurnDetector.windowSamples)
            }
            micStreamState.accumulatedDuration += sliceDuration
            if isSpeech {
                micStreamState.hasSpeech = true
                micStreamState.silenceDurationAfterSpeech = 0
            } else if micStreamState.hasSpeech {
                micStreamState.silenceDurationAfterSpeech += sliceDuration
            }

            var emitNow = false
            if isTurnDetectionActive, micStreamState.hasSpeech, micStreamState.silenceDurationAfterSpeech >= 0.299 {
                if micStreamState.lastTurnCheckTime < 0 || (currentElapsed - micStreamState.lastTurnCheckTime) >= 0.299 {
                    micStreamState.lastTurnCheckTime = currentElapsed
                    if checkTurnComplete(micStreamState.recentSamples16k) {
                        emitNow = true
                    }
                }
            }

            if !emitNow, micStreamState.accumulatedDuration >= pollInterval {
                if micStreamState.hasSpeech {
                    emitNow = true
                } else {
                    micStreamState.resetWindow(at: currentElapsed)
                    return
                }
            }

            guard emitNow else { return }

            shouldEmit = true
            samplesToEmit = micStreamState.accumulatedSamples
            windowStart = micStreamState.windowStartSeconds
            windowEnd = windowStart + micStreamState.accumulatedDuration
            index = micStreamIndex
            micStreamIndex += 1
            micStreamState.resetWindow(at: currentElapsed)

        case .system:
            systemStreamState.accumulatedSamples.append(contentsOf: samples16k)
            systemStreamState.recentSamples16k.append(contentsOf: float16k)
            if systemStreamState.recentSamples16k.count > TurnDetector.windowSamples {
                systemStreamState.recentSamples16k.removeFirst(systemStreamState.recentSamples16k.count - TurnDetector.windowSamples)
            }
            systemStreamState.accumulatedDuration += sliceDuration
            if isSpeech {
                systemStreamState.hasSpeech = true
                systemStreamState.silenceDurationAfterSpeech = 0
            } else if systemStreamState.hasSpeech {
                systemStreamState.silenceDurationAfterSpeech += sliceDuration
            }

            var emitNow = false
            if isTurnDetectionActive, systemStreamState.hasSpeech, systemStreamState.silenceDurationAfterSpeech >= 0.299 {
                if systemStreamState.lastTurnCheckTime < 0 || (currentElapsed - systemStreamState.lastTurnCheckTime) >= 0.299 {
                    systemStreamState.lastTurnCheckTime = currentElapsed
                    if checkTurnComplete(systemStreamState.recentSamples16k) {
                        emitNow = true
                    }
                }
            }

            if !emitNow, systemStreamState.accumulatedDuration >= pollInterval {
                if systemStreamState.hasSpeech {
                    emitNow = true
                } else {
                    systemStreamState.resetWindow(at: currentElapsed)
                    return
                }
            }

            guard emitNow else { return }

            shouldEmit = true
            samplesToEmit = systemStreamState.accumulatedSamples
            windowStart = systemStreamState.windowStartSeconds
            windowEnd = windowStart + systemStreamState.accumulatedDuration
            index = systemStreamIndex
            systemStreamIndex += 1
            systemStreamState.resetWindow(at: currentElapsed)
        }

        guard shouldEmit, !samplesToEmit.isEmpty else { return }

        if lane == .mic, let gate = echoGate, Self.windowIsLeak(gate: gate, samples: samplesToEmit) {
            liveEchoDropped += 1
            DebugLogger.shared.log(
                "live mic window dropped as system-audio leak (\(liveEchoDropped) this meeting)",
                source: "LiveTranscript"
            )
            return
        }

        let windowURL: URL
        do {
            windowURL = try writeTemporaryWAV(int16Samples: samplesToEmit)
        } catch {
            DebugLogger.shared.log(
                "live streaming window write failed (\(lane.rawValue)): \(error.localizedDescription)",
                source: "LiveTranscript"
            )
            return
        }
        defer { try? FileManager.default.removeItem(at: windowURL) }

        let syntheticChunk = MeetingChunk(
            index: index,
            fileName: "live-\(lane.rawValue)-\(index).wav",
            startedAt: session.startedAt.addingTimeInterval(windowStart),
            endedAt: session.startedAt.addingTimeInterval(windowEnd)
        )

        await emitPartial(
            audioURL: windowURL,
            lane: lane,
            speakerID: lane == .mic ? "You" : Self.systemLaneLabel,
            session: session,
            chunk: syntheticChunk,
            generationAtStart: generationAtStart
        )
    }

    /// Whether any correlation-sized slice of this mic window reads as the
    /// system lane coming back through the microphone.
    ///
    /// `EchoGate.pushMic` answers for one correlation window at a time and
    /// keeps the remainder, so handing it a whole three-second window would
    /// return a verdict about its first tenth of a second and quietly hold
    /// the rest. The slices are walked here instead, and one leak anywhere in
    /// the window condemns it - the same shape
    /// `MeetingCoordinator.audioEchoCorrelates` already uses for the finished
    /// meeting, so the live decision and the final one cannot disagree about
    /// what counts as a leak.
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

    /// Writes one streamed window to a short-lived temp WAV in the exact
    /// format the chunk-based path already uses (16 kHz mono PCM16), so
    /// `LivePartialRecognizing.transcribePartial` sees the same shape of
    /// input regardless of which path produced the URL.
    private func writeTemporaryWAV(int16Samples: [Int16]) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("live-transcript-window-\(UUID().uuidString).wav")
        let file = try AVAudioFile(
            forWriting: url, settings: Self.streamOutputSettings,
            commonFormat: .pcmFormatInt16, interleaved: true
        )
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: Self.streamSampleRate, channels: 1, interleaved: true
        ), let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(int16Samples.count)),
        let channelData = buffer.int16ChannelData else {
            throw LiveTranscriptStreamingError.bufferCreationFailed
        }
        buffer.frameLength = AVAudioFrameCount(int16Samples.count)
        int16Samples.withUnsafeBufferPointer { source in
            guard let base = source.baseAddress else { return }
            channelData[0].update(from: base, count: source.count)
        }
        try file.write(from: buffer)
        return url
    }

    private static func rmsLevel(_ samples: [Int16]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sumSquares: Float = 0
        for sample in samples {
            let normalized = Float(sample) / 32_768.0
            sumSquares += normalized * normalized
        }
        return (sumSquares / Float(samples.count)).squareRoot()
    }

    private static func rmsLevel(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sumSquares: Float = 0
        for sample in samples {
            sumSquares += sample * sample
        }
        return (sumSquares / Float(samples.count)).squareRoot()
    }

    /// One finished chunk landed - the same event
    /// `MeetingRecorder.onChunkFinished` fires, in the shape that callback
    /// already carries: `session` and `chunk` are `MeetingStore`'s own
    /// value types, `micURL` is the mic lane's file for this chunk exactly
    /// as the callback hands it over, and `systemURL` is the paired
    /// system-lane file for the same chunk when one was recorded (resolved
    /// by the caller from `chunk.systemFileName`, since `LiveTranscript`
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
        generationAtStart: Int
    ) async {
        let text: String
        let wasLocked = languageLock.current
        do {
            text = try await recognizer.transcribePartial(audioURL: audioURL, language: wasLocked)
        } catch {
            DebugLogger.shared.log(
                "live partial failed for chunk \(chunk.index) (\(lane.rawValue)): \(error.localizedDescription)",
                source: "LiveTranscript"
            )
            return
        }

        // A chunk that resolved after `stop()` invalidated this pass is
        // stale - dropped, never delivered. See `generation`'s doc comment.
        guard generation == generationAtStart else { return }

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

        let segment = MeetingSegment(
            // Prefixed so a partial's id can never collide with a stored,
            // final segment's id - not even by coincidence of matching
            // meeting/lane/ordinal, since a final segment's id never starts
            // with "partial-".
            segmentID: "partial-" + MeetingSegment.id(meetingID: session.id, lane: lane, ordinal: ordinal),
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
