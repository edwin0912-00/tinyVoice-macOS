import AVFoundation
import Foundation

/// Realtime-safe handoff of one running level value from the mic tap's
/// callback thread to whatever polls it off that thread - the same
/// brief-`NSLock` convention `RealtimeSampleBuffer.append` already uses in
/// `LiveAudioSink` (see `LiveTranscript.swift`'s doc comment for why that
/// cost is already paid on this exact callback), applied to a single
/// scalar instead of a sample array, so it is cheaper still. Nothing here
/// is new realtime overhead - it is the same accepted pattern, doing less
/// work than the copy `appendMic` already performs on every buffer.
private final class LevelMeter {
    private let lock = NSLock()
    private var latest: Double = 0

    /// REALTIME-SAFE. Called from the mic `AVAudioEngine` tap's callback,
    /// once per delivered buffer, with one already-normalized `0...1` level.
    func update(_ level: Double) {
        lock.lock()
        latest = level
        lock.unlock()
    }

    /// Not realtime-safe. Reads whatever the tap most recently reported -
    /// `0` (indistinguishable from real silence) before the first buffer
    /// ever arrives, which is exactly the value `ChunkBoundaryGate` below
    /// is built to treat as "nothing observed yet", not "genuine quiet".
    func read() -> Double {
        lock.lock()
        defer { lock.unlock() }
        return latest
    }
}

/// The exact scale `AudioRecorder.inputLevel()` already normalizes dBFS
/// power to (`(power + 55) / 55`, clamped to `0...1`) - duplicated here
/// rather than shared, since `AudioRecorder.swift` is read-only for this
/// change (see the implementation report). Kept as its own pure function,
/// separate from the buffer-to-level pipeline below, specifically so a
/// test can assert this formula directly against the same literals
/// `AudioRecorder.inputLevel()` uses, without needing an `AVAudioPCMBuffer`
/// or a running `AVAudioRecorder` to do it.
func normalizedMeetingLevel(fromPowerDB power: Double) -> Double {
    guard power.isFinite else { return 0 }
    return max(0, min(1, (power + 55) / 55))
}

/// Converts one buffer's RMS to the same dBFS quantity
/// `AVAudioRecorder.averagePower(forChannel:)` reports, so that
/// `normalizedMeetingLevel(fromPowerDB:)` above means the same thing fed
/// from either source. Pure arithmetic, no allocation - safe to call from
/// the realtime thread that hands buffers to `LiveAudioSink.appendMic`
/// right alongside this.
func decibels(fromRMS rms: Double) -> Double {
    guard rms > 0 else { return -.infinity }
    return 20 * log10(rms)
}

/// Computes one chunk-boundary level sample from a live mic buffer, on the
/// same `0...1` scale `ChunkBoundary.quietLevelThreshold` is written
/// against. `AVAudioRecorder.averagePower` has no equivalent on an
/// `AVAudioEngine` tap, so the same quantity is computed by hand: RMS over
/// the buffer's first channel only (this codebase's mono-microphone
/// assumption - see `LiveAudioSink.appendMic`'s own doc comment), then
/// through the same two pure conversions above. Bounded by the buffer's
/// own frame count, no allocation - realtime-safe for the same reason
/// `LiveAudioSink.appendMic` already is, and returns `nil` rather than a
/// number whenever the buffer cannot yield one, so a caller can leave the
/// level path untouched on any failure (safety property 4).
func normalizedMicLevel(of buffer: AVAudioPCMBuffer) -> Double? {
    guard let channelData = buffer.floatChannelData else { return nil }
    let frameCount = Int(buffer.frameLength)
    guard frameCount > 0 else { return nil }
    let samples = channelData[0]
    var sumOfSquares: Double = 0
    for index in 0..<frameCount {
        let sample = Double(samples[index])
        sumOfSquares += sample * sample
    }
    let rms = (sumOfSquares / Double(frameCount)).squareRoot()
    return normalizedMeetingLevel(fromPowerDB: decibels(fromRMS: rms))
}

/// The wiring between a live level sample and `ChunkBoundary`'s pure
/// decision: gates out every sample until the mic tap has actually
/// reported a non-zero level at least once in this chunk, then forwards
/// everything after that unchanged. This is safety property 3 from the
/// implementation report: a dead or disabled meter reports `0` forever,
/// and `0` sits under `ChunkBoundary.quietLevelThreshold` on every single
/// call, so unguarded that reads as one continuous silence run starting
/// at the very first sample - exactly the shape rule 2 is built to cut
/// on, which would rotate a meeting's chunks every few seconds for its
/// entire length rather than merely doing nothing. `ChunkBoundary` itself
/// has no way to tell "the room is quiet" apart from "nothing is plugged
/// in" - that distinction is this type's entire job.
struct ChunkBoundaryGate {
    private(set) var hasObservedNonZeroLevel = false

    /// `level` and `elapsed` pass straight through to `boundary.record`
    /// once (and only once) a non-zero level has been observed - the
    /// sample that first goes non-zero is itself forwarded, not skipped,
    /// since it is the first real evidence the meter is alive, not
    /// something to wait past.
    mutating func record(
        level: Double,
        at elapsed: TimeInterval,
        into boundary: inout ChunkBoundary
    ) -> ChunkBoundary.Decision? {
        if level > 0 {
            hasObservedNonZeroLevel = true
        }
        guard hasObservedNonZeroLevel else { return nil }
        return boundary.record(level: level, at: elapsed)
    }
}

/// Safety property 2 from the implementation report: `ChunkBoundary` may
/// only ever bring a cut forward, never past `ceiling` -
/// `MeetingRecorder.chunkDuration`, the untouched 30 s timer that already
/// rotates every chunk regardless of what this file does. `ChunkBoundary`'s
/// own rules can legitimately produce a `cutAt` at or past `ceiling` (rule
/// 2 keeps checking for silence past `targetChunkDuration`, and its own
/// internal ceiling sits at 45 s, past this app's real one) - a decision
/// like that is not "a little late", it is one the real ceiling timer will
/// already have acted on by the time it could be seen, so acting on it
/// here besides would either double-rotate or, on some future change to
/// either timing, actually delay the cut. Refusing it is what keeps this
/// whole feature additive rather than a second, competing clock.
func mayRotateEarly(for decision: ChunkBoundary.Decision, ceiling: TimeInterval) -> Bool {
    decision.cutAt < ceiling
}

/// Realtime-safe streaming writer for chunks captured through `PinnedInputUnit`.
/// Buffers from the unit's realtime IO callback are converted to the 16 kHz
/// mono Int16 PCM disk format and written off-thread to the active chunk file.
final class PinnedChunkWriter: @unchecked Sendable {
    private let lock = NSLock()
    private var currentFile: AVAudioFile?
    private var converter: AVAudioConverter?
    private var converterInputFormat: AVAudioFormat?
    private var didLogWriteError = false
    let diskFormat: AVAudioFormat
    private let writeQueue = DispatchQueue(label: "com.aed.whisper.meeting.pinnedWrite", qos: .utility)

    init(diskFormat: AVAudioFormat) {
        self.diskFormat = diskFormat
    }

    func setDestinationFile(_ file: AVAudioFile?) {
        lock.lock()
        currentFile = file
        didLogWriteError = false
        lock.unlock()
    }

    func append(buffer: AVAudioPCMBuffer) {
        lock.lock()
        guard let file = currentFile else {
            lock.unlock()
            return
        }
        let incoming = buffer.format
        if converterInputFormat != incoming {
            converter = AVAudioConverter(from: incoming, to: diskFormat)
            converterInputFormat = incoming
        }
        guard let conv = converter else {
            lock.unlock()
            return
        }
        let ratio = diskFormat.sampleRate / max(incoming.sampleRate, 1)
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 4_096
        guard let converted = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: capacity) else {
            lock.unlock()
            return
        }
        var suppliedInput = false
        var convertError: NSError?
        let status = conv.convert(to: converted, error: &convertError) { _, inputStatus in
            if suppliedInput {
                inputStatus.pointee = .noDataNow
                return nil
            }
            suppliedInput = true
            inputStatus.pointee = .haveData
            return buffer
        }
        lock.unlock()

        guard status != .error, converted.frameLength > 0 else { return }
        writeQueue.async { [weak self, weak file] in
            guard let self, let file else { return }
            do {
                try file.write(from: converted)
            } catch {
                self.lock.lock()
                let shouldLog = !self.didLogWriteError
                self.didLogWriteError = true
                self.lock.unlock()
                if shouldLog {
                    DebugLogger.shared.log("pinned chunk write failed: \(error.localizedDescription)", source: "Meeting")
                }
            }
        }
    }

    func flushAndWait() {
        writeQueue.sync {}
    }
}

@MainActor
final class MeetingRecorder: NSObject {
    static let chunkDuration: TimeInterval = 30

    private let store: MeetingStore
    private let systemTap: SystemAudioTap
    /// Consecutive chunk failures on the system lane. Reset by any success.
    private var systemLaneFailures = 0
    /// Three chunks in a row is a minute and a half of trying; past that the
    /// lane is not coming back on its own within this same run of failures -
    /// see `systemLaneGaveUp` below for what happens next, which used to be
    /// nothing.
    private static let maximumSystemLaneFailures = 3
    /// Probed once per meeting, in `start()`, not once per chunk: the
    /// underlying check briefly creates and destroys a real Core Audio tap,
    /// which is fine on a 30 s chunk cadence but wasteful (and would spam
    /// the log) if repeated every rotation. The permission does not change
    /// mid-meeting in practice.
    ///
    /// Not `private`: a give-up used to be permanent for the rest of the
    /// meeting with nothing to prove it either way in a test, since
    /// exercising the real failure path needs either a live Core Audio
    /// permission flip or a fake tap this class has no seam for (see
    /// `startSystemLane`'s own doc comment on why that method is `internal`
    /// for the same reason). `MeetingRecorderSystemLaneRecoveryTests` sets
    /// this directly to arrange "the lane was working when the meeting
    /// started" without going through `start()`, which hangs in this
    /// sandboxed test environment (see `MeetingRecorderTests`'s own doc
    /// comment on `AVAudioRecorder.record()`).
    var systemAudioAvailable = false
    /// Set exactly when `startSystemLane` gives up after
    /// `maximumSystemLaneFailures` consecutive failures, and cleared the
    /// moment a retry succeeds. Distinguishes "this meeting's lane was
    /// probed unavailable at `start()` and was never going to work at all"
    /// (no permission, unsupported OS - `systemAudioAvailable == false` but
    /// this stays `false` too, and `startSystemLane` never retries, exactly
    /// as before) from "the lane worked, then failed enough times to give
    /// up" (this becomes `true`, and `startSystemLane` retries on a later
    /// chunk boundary - see `systemLaneRetryCountdown`). Without this second
    /// flag the two states are the same bit (`systemAudioAvailable == false`)
    /// and cannot be told apart, which would mean either retrying a
    /// permission that was never granted at all (spamming the log exactly
    /// as `probeSystemAudioLane`'s own doc comment already says not to), or
    /// never retrying a real mid-meeting failure - the very bug this exists
    /// to fix.
    private var systemLaneGaveUp = false
    /// Chunk boundaries left to skip before the system lane, once given up,
    /// tries again. Meaningless while `systemLaneGaveUp` is `false`. Counted
    /// in chunk boundaries, not seconds, because that is the only clock
    /// `startSystemLane` is ever called on - a meeting's own 30 s cadence
    /// already gives a transient Core Audio error room to clear before the
    /// next attempt.
    private var systemLaneRetryCountdown = 0
    /// How many chunks the *next* give-up will wait before its first retry -
    /// starts at `systemLaneInitialRetryChunks` and widens (doubles, capped
    /// at `systemLaneMaximumRetryChunks`) every time a retry itself fails,
    /// so a lane that is genuinely gone for the meeting is knocked on less
    /// and less often, rather than filling the log on every chunk the way a
    /// flat retry-every-N would once N stopped being enough.
    private var systemLaneRetryBackoff = MeetingRecorder.systemLaneInitialRetryChunks
    /// The first wait, in chunks, after a give-up - roughly two minutes at
    /// the 30 s chunk cadence. Not `private`: read by
    /// `MeetingRecorderSystemLaneRecoveryTests` so the test does not
    /// hard-code a number that could quietly drift out of sync with this one.
    static let systemLaneInitialRetryChunks = 4
    /// The widening in `systemLaneRetryBackoff` stops doubling here - about
    /// eight minutes at the 30 s chunk cadence - so a lane that is truly
    /// gone for the meeting still checks itself roughly this often instead
    /// of backing off forever.
    static let systemLaneMaximumRetryChunks = 16
    private var recorder: AVAudioRecorder?
    /// Set only while the current chunk's system-audio lane is actually
    /// running, so `finishChunk()` knows whether there is a second file to
    /// close out and hand to the manifest.
    private var systemChunkURL: URL?
    private var timer: Timer?
    private var chunkStartedAt: Date?
    /// This chunk's own cut decision - fresh (`ChunkBoundary()`) every time
    /// `startChunk()` succeeds, per `ChunkBoundary`'s own documented "one
    /// instance, one chunk" lifecycle. `nil` whenever no chunk is running,
    /// which is also what keeps `pollChunkBoundary()` inert before the
    /// first chunk of a meeting has started.
    private var chunkBoundary: ChunkBoundary?
    /// Safety property 3's guard for the chunk currently in progress - see
    /// `ChunkBoundaryGate`'s own doc comment. Reset alongside `chunkBoundary`
    /// on every new chunk, since "has this chunk's meter shown any signal
    /// yet" only ever means *this* chunk.
    private var chunkBoundaryGate = ChunkBoundaryGate()
    /// How often the level path is polled to feed `ChunkBoundary` - a
    /// choice, not a measurement: five samples across `ChunkBoundary`'s
    /// default 0.6 s `minimumSilenceDuration` is enough granularity to
    /// land a real pause close to when it actually completes, without
    /// running the main actor any more often than the mic tap itself
    /// already delivers buffers (roughly every 40 ms). It would shrink if
    /// pauses were found consistently cut too late by this margin, grow if
    /// this were shown to cost anything measurable over an hours-long
    /// meeting.
    private static let levelPollInterval: TimeInterval = 0.2
    private var levelPollTimer: Timer?
    /// The realtime-safe destination the mic tap's callback writes a fresh
    /// level into on every delivered buffer - see `LevelMeter`'s own doc
    /// comment. `nonisolated` for the same reason `liveAudioSink` below is:
    /// it must be writable from that callback, which never runs on this
    /// class's own main actor.
    private nonisolated let levelMeter = LevelMeter()
    private(set) var session: MeetingSession?
    private(set) var isRecording = false

    /// Called when capture stops for a reason nobody asked for. The session is
    /// passed through so the coordinator can run the same finalization path as
    /// an explicit stop. Never called on a normal `stop()`.
    var onCaptureStopped: ((MeetingSession, String) -> Void)?
    var onChunkFinished: ((MeetingSession, MeetingChunk, URL) -> Void)?

    /// The realtime-safe surface both audio lanes feed live buffers into
    /// for whatever wants sub-chunk cadence - see `LiveTranscript.swift`'s
    /// `LiveAudioSink` and its own doc comment for the full contract.
    /// `nonisolated` (not merely `let`, though it is also that) because it
    /// must be readable from the mic engine tap's callback block, which
    /// runs on a Core Audio realtime thread, never on this class's own
    /// main actor - `LiveAudioSink` itself is internally thread-safe, so
    /// handing out a plain reference to it, never reassigned after `init`,
    /// needs no additional synchronization here. `SystemAudioTap.onBuffer`
    /// is pointed at it once, in `init` below, and stays pointed at it for
    /// this recorder's whole lifetime - the system tap is started and
    /// stopped once per chunk, but the same `SystemAudioTap` instance (and
    /// so the same `onBuffer` closure) is reused across every chunk.
    nonisolated let liveAudioSink = LiveAudioSink()

    /// The second, independent reader of the microphone - an
    /// `AVAudioEngine` input tap, alongside the per-chunk
    /// `AVAudioRecorder` - that feeds `liveAudioSink`'s mic lane. Kept
    /// running for the whole meeting, started in `start()` and stopped in
    /// `stop()`, entirely independent of the 30 s chunk rotation
    /// `startChunk()`/`rotateChunk()` do to `recorder`: the engine has no
    /// notion of chunk boundaries, and a continuously rolling live window
    /// needs none. `nil` whenever no meeting is recording, or when a
    /// meeting is recording but the live mic tap itself failed to start
    /// (see `startLiveMicTap`) - either way, `stopLiveMicTap()` is a safe
    /// no-op.
    private(set) var liveMicEngine: AVAudioEngine?
    private(set) var pinnedUnit: PinnedInputUnit?
    private(set) var isPinnedCapture = false
    private var pinnedChunkURL: URL?
    private var pinnedFile: AVAudioFile?
    nonisolated let pinnedWriter: PinnedChunkWriter
    private(set) var lastDeviceResolution: DeviceResolution?

    var storedPreferenceProvider: () -> String?
    var defaultInputUIDProvider: () -> String?
    var builtInUIDProvider: () -> String?
    var deviceListProvider: () -> [AudioInputDevice]
    var pinnedCaptureStarter: (@MainActor (String) -> Bool)?
    var customChunkStarter: (@MainActor () -> Bool)?
    var halTimeout: TimeInterval = 2.0
    var simulatedHALStall: TimeInterval = 0.0

    static let preferredInputDeviceUIDKey = "audio.input.pinnedDeviceUID.v1"
    static let systemDefaultUID = "system-default"

    static let diskFormat: AVAudioFormat = {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true
        ) else {
            fatalError("Could not create disk format")
        }
        return format
    }()

    enum CapturePath: Equatable {
        case `default`
        case pinned(uid: String)
    }

    struct DeviceResolution: Equatable {
        let targetUID: String?
        let why: String
        let path: CapturePath
        let logMessage: String
    }

    init(
        store: MeetingStore = MeetingStore(),
        systemTap: SystemAudioTap = SystemAudioTap(),
        defaults: UserDefaults = .standard
    ) {
        self.store = store
        self.systemTap = systemTap
        self.pinnedWriter = PinnedChunkWriter(diskFormat: Self.diskFormat)
        self.storedPreferenceProvider = { defaults.string(forKey: Self.preferredInputDeviceUIDKey) }
        self.defaultInputUIDProvider = { AudioRecorder.currentDefaultInputUID() }
        self.builtInUIDProvider = { AudioInputDeviceLister.builtInMicrophone()?.uid }
        self.deviceListProvider = { AudioInputDeviceLister.listInputDevices() }
        super.init()
        let sink = liveAudioSink
        systemTap.onBuffer = { buffer in sink.appendSystem(buffer) }
    }

    func resolveCaptureDevice() -> DeviceResolution {
        let stored = storedPreferenceProvider()
        let defaultUID = defaultInputUIDProvider()
        let builtInUID = builtInUIDProvider()

        let why: String
        let targetUID: String?

        if let stored {
            if stored == Self.systemDefaultUID {
                why = "system default by choice"
                targetUID = defaultUID
            } else {
                why = "stored choice \(stored)"
                targetUID = stored
            }
        } else {
            why = "built-in by default"
            targetUID = builtInUID ?? defaultUID
        }

        let deviceLabel = targetUID ?? defaultUID ?? "default"
        let logMessage = "input device: \(deviceLabel) (\(why))"

        let path: CapturePath
        if stored == Self.systemDefaultUID {
            path = .default
        } else if let targetUID, let defaultUID, targetUID != defaultUID {
            path = .pinned(uid: targetUID)
        } else {
            path = .default
        }

        return DeviceResolution(
            targetUID: targetUID,
            why: why,
            path: path,
            logMessage: logMessage
        )
    }

    private final class PinnedBox: @unchecked Sendable {
        var unit: PinnedInputUnit?
        var abandoned = false
        let lock = NSLock()
    }

    func startPinnedCaptureBounded(pinnedUID: String) -> Bool {
        if let customStarter = pinnedCaptureStarter {
            return customStarter(pinnedUID)
        }
        let box = PinnedBox()
        let done = DispatchSemaphore(value: 0)
        let stall = simulatedHALStall
        let available = deviceListProvider()
        let timeout = halTimeout

        Self.halQueue.async {
            if stall > 0 { Thread.sleep(forTimeInterval: stall) }
            var created: PinnedInputUnit?
            if let device = AudioInputDeviceResolver.resolve(pinnedUID: pinnedUID, available: available) {
                created = try? PinnedInputUnit(deviceID: device.id)
            }
            box.lock.lock()
            if box.abandoned {
                box.lock.unlock()
                created?.stop()
                done.signal()
                return
            }
            box.unit = created
            box.lock.unlock()
            done.signal()
        }

        if done.wait(timeout: .now() + timeout) == .timedOut {
            box.lock.lock()
            box.abandoned = true
            box.lock.unlock()
            DebugLogger.shared.log(
                "pinned input stalled in Core Audio for \(timeout) s; fell back to the default input",
                source: "Meeting"
            )
            return false
        }

        guard let unit = box.unit else {
            DebugLogger.shared.log(
                "pinned input unit failed to initialize; fell back to the default input",
                source: "Meeting"
            )
            return false
        }

        let sink = liveAudioSink
        let meter = levelMeter
        let writer = pinnedWriter
        sink.setMicSampleRate(unit.clientFormat.sampleRate)
        do {
            try unit.start { buffer in
                sink.appendMic(buffer)
                if let level = normalizedMicLevel(of: buffer) {
                    meter.update(level)
                }
                writer.append(buffer: buffer)
            }
            pinnedUnit = unit
            return true
        } catch {
            unit.stop()
            DebugLogger.shared.log(
                "pinned input start failed: \(error.localizedDescription); fell back to the default input",
                source: "Meeting"
            )
            return false
        }
    }

    private func stopPinnedCaptureQuietly() {
        pinnedUnit?.stop()
        pinnedUnit = nil
        pinnedWriter.setDestinationFile(nil)
        pinnedWriter.flushAndWait()
        pinnedFile = nil
        if let url = pinnedChunkURL {
            try? FileManager.default.removeItem(at: url)
            pinnedChunkURL = nil
        }
        isPinnedCapture = false
    }

    @discardableResult
    func start() -> Bool {
        guard !isRecording else { return true }
        do {
            let session = try store.startSession()
            self.session = session
            systemAudioAvailable = probeSystemAudioLane()
            // Fresh per meeting, same as `systemAudioAvailable` right above -
            // `MeetingRecorder` is one long-lived instance reused across
            // every meeting (see `MeetingCoordinator.init`), so a give-up or
            // an armed retry countdown left over from the last meeting must
            // never leak into this one.
            systemLaneFailures = 0
            systemLaneGaveUp = false
            systemLaneRetryCountdown = 0
            systemLaneRetryBackoff = Self.systemLaneInitialRetryChunks

            let resolution = resolveCaptureDevice()
            lastDeviceResolution = resolution
            DebugLogger.shared.log(resolution.logMessage, source: "Meeting")

            isPinnedCapture = false
            if case .pinned(let uid) = resolution.path {
                if startPinnedCaptureBounded(pinnedUID: uid) {
                    isPinnedCapture = true
                }
            }

            guard startChunk() else {
                if isPinnedCapture {
                    stopPinnedCaptureQuietly()
                }
                self.session = nil
                return false
            }
            if !isPinnedCapture {
                startLiveMicTap()
            }
            isRecording = true
            timer = Timer.scheduledTimer(withTimeInterval: Self.chunkDuration, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.rotateChunk() }
            }
            if let timer { RunLoop.main.add(timer, forMode: .common) }
            // Additive, and never a replacement for the timer above: see
            // `pollChunkBoundary()`'s own doc comment for what runs here
            // and every guard that keeps it from being able to do
            // anything the ceiling timer does not already do on its own.
            levelPollTimer = Timer.scheduledTimer(withTimeInterval: Self.levelPollInterval, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.pollChunkBoundary() }
            }
            if let levelPollTimer { RunLoop.main.add(levelPollTimer, forMode: .common) }
            return true
        } catch {
            DebugLogger.shared.log("meeting start error: \(error.localizedDescription)", source: "Meeting")
            return false
        }
    }

    func stop() -> MeetingSession? {
        guard isRecording, let session else { return nil }
        isRecording = false
        timer?.invalidate()
        timer = nil
        levelPollTimer?.invalidate()
        levelPollTimer = nil
        if isPinnedCapture {
            pinnedUnit?.stop()
            pinnedUnit = nil
            pinnedWriter.setDestinationFile(nil)
            pinnedWriter.flushAndWait()
            isPinnedCapture = false
        } else {
            stopLiveMicTap()
        }
        finishChunk()
        // D-2: `finishChunk()` only closes the last chunk's system-audio
        // file now (see `startSystemLane`) - the tap and aggregate device
        // it opened once in `start()` are still running. The meeting is
        // actually over, so this is where they are torn down, exactly
        // once, for the whole meeting.
        if systemTap.isRunning {
            systemTap.stop()
        }
        self.session = nil
        do {
            return try store.finish(session: session)
        } catch {
            DebugLogger.shared.log(
                "meeting manifest finish failed: \(error.localizedDescription)",
                source: "Meeting"
            )
            return session
        }
    }

    var rootDirectory: URL { store.rootDirectory }

    /// Missing Screen Recording permission (or an unsupported OS, or Core
    /// Audio simply refusing the tap) is not a recording failure - it is the
    /// expected state on most machines until the user grants it. Reported
    /// once, here, so a meeting that cannot capture system audio still
    /// starts and still records the microphone exactly as it always has.
    private func probeSystemAudioLane() -> Bool {
        let availability = SystemAudioTap.probe()
        guard availability == .available else {
            DebugLogger.shared.log(
                "system audio lane unavailable, recording mic only (\(availability))",
                source: "Meeting"
            )
            return false
        }
        return true
    }

    /// Installs the mic lane's live tap: a second, independent reader of
    /// the same input device the per-chunk `AVAudioRecorder` is also
    /// reading. Two readers of one input device were confirmed - by hand,
    /// on this machine, both as a standalone probe and inside this exact
    /// `swift test` harness - to coexist without disturbing either one:
    /// the `AVAudioRecorder`-written chunk file's size and duration were
    /// unaffected by an `AVAudioEngine` tap running concurrently against
    /// the same microphone. See the implementation report for the
    /// measurements; see `MeetingRecorderTests` for the executable version
    /// of that same claim.
    ///
    /// Never allowed to fail the meeting: if the engine cannot start (no
    /// input device, a permission problem, anything else Core Audio can
    /// throw at this), the meeting simply runs with no live mic partials -
    /// exactly as if this method were never called - while `recorder`
    /// keeps writing the chunk file completely unaffected, because nothing
    /// here touches it or any of its state.
    /// Every Core Audio call here runs on `halQueue` and the caller waits at
    /// most `halTimeout`.
    ///
    /// Measured 5 September: `MeetingRecorderTests
    /// .testLiveMicTapAlongsideRecorderProducesAValidUnaffectedChunkFile`
    /// took 738 seconds - twelve minutes inside `AVAudioEngine.inputNode`
    /// asking the HAL for the input format. That is the same stall
    /// `AudioRecorder.startPinnedRecordingBounded` was bounded for on
    /// 4 September, and it sits on the meeting's start path, where it would
    /// freeze the app with the meeting apparently starting. A meeting that
    /// runs without live partials is a small loss; a frozen app is not.
    private static let halQueue = DispatchQueue(label: "com.aed.whisper.meeting.hal", qos: .userInitiated, attributes: .concurrent)
    static let halTimeout: TimeInterval = 2.0

    /// Runs `work` on the HAL queue and waits at most `halTimeout`. Returns
    /// `nil` when it did not answer in time - the caller decides what a
    /// silent device means for it.
    nonisolated static func withHALTimeout<T>(timeout: TimeInterval = halTimeout, _ work: @escaping @Sendable () -> T) -> T? {
        let box = TimedResultBox<T>()
        let done = DispatchSemaphore(value: 0)
        halQueue.async {
            let value = work()
            box.set(value)
            done.signal()
        }
        guard done.wait(timeout: .now() + timeout) == .success else { return nil }
        return box.value
    }

    private func startLiveMicTap() {
        var built: (engine: AVAudioEngine, input: AVAudioInputNode, format: AVAudioFormat)?
        let done = DispatchSemaphore(value: 0)
        Self.halQueue.async {
            let engine = AVAudioEngine()
            let input = engine.inputNode
            built = (engine, input, input.outputFormat(forBus: 0))
            done.signal()
        }
        guard done.wait(timeout: .now() + halTimeout) == .success, let built else {
            DebugLogger.shared.log(
                "live mic tap unavailable: Core Audio did not answer in \(halTimeout) s; the meeting records without live partials",
                source: "Meeting"
            )
            return
        }
        let engine = built.engine
        let input = built.input
        let format = built.format
        guard format.sampleRate > 0, format.channelCount > 0 else {
            DebugLogger.shared.log("live mic tap unavailable: no input format", source: "Meeting")
            return
        }
        let sink = liveAudioSink
        let meter = levelMeter
        sink.setMicSampleRate(format.sampleRate)
        input.installTap(onBus: 0, bufferSize: 2_048, format: format) { buffer, _ in
            sink.appendMic(buffer)
            if let level = normalizedMicLevel(of: buffer) {
                meter.update(level)
            }
        }
        do {
            try engine.start()
            liveMicEngine = engine
        } catch {
            input.removeTap(onBus: 0)
            DebugLogger.shared.log("live mic tap failed to start: \(error.localizedDescription)", source: "Meeting")
        }
    }

    /// Tears down the live mic tap, if one is running. Safe to call when
    /// none is (a meeting whose tap never started, or a second call) -
    /// a no-op in that case, exactly like `SystemAudioTap.stop()`'s own
    /// idempotence.
    private func stopLiveMicTap() {
        guard let engine = liveMicEngine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        liveMicEngine = nil
    }

    private func startChunk() -> Bool {
        if let customChunkStarter {
            return customChunkStarter()
        }
        guard let session else { return false }
        let startedAt = Date()
        do {
            let index = store.nextChunkIndex(session: session)
            let url = try store.makeChunkURL(session: session, index: index)
            if isPinnedCapture {
                pinnedChunkURL = url
                let file = try AVAudioFile(
                    forWriting: url,
                    settings: Self.diskFormat.settings,
                    commonFormat: .pcmFormatInt16,
                    interleaved: true
                )
                pinnedFile = file
                pinnedWriter.setDestinationFile(file)
            } else {
                let settings: [String: Any] = [
                    AVFormatIDKey: Int(kAudioFormatLinearPCM),
                    AVSampleRateKey: 16_000.0,
                    AVNumberOfChannelsKey: 1,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false
                ]
                let recorder = try AVAudioRecorder(url: url, settings: settings)
                recorder.delegate = self
                guard Self.withHALTimeout(timeout: halTimeout, { recorder.prepareToRecord() }) == true else {
                    DebugLogger.shared.log("meeting chunk refused: the recorder would not prepare", source: "Meeting")
                    try? FileManager.default.removeItem(at: url)
                    return false
                }
                let started = Self.withHALTimeout(timeout: halTimeout) { recorder.record() }
                guard started == true else {
                    DebugLogger.shared.log(
                        started == nil
                            ? "meeting chunk refused: Core Audio did not start recording within \(halTimeout) s"
                            : "meeting chunk refused: the recorder would not start",
                        source: "Meeting"
                    )
                    try? FileManager.default.removeItem(at: url)
                    return false
                }
                self.recorder = recorder
            }
            do {
                try store.beginChunk(session: session, fileURL: url, startedAt: startedAt)
            } catch {
                DebugLogger.shared.log("meeting manifest error: \(error.localizedDescription)", source: "Meeting")
            }
            chunkStartedAt = startedAt
            chunkBoundary = ChunkBoundary()
            chunkBoundaryGate = ChunkBoundaryGate()
            startSystemLane(session: session, index: index)
            return true
        } catch {
            DebugLogger.shared.log("meeting chunk error: \(error.localizedDescription)", source: "Meeting")
            return false
        }
    }

    /// Starts, or - after the first chunk of the meeting - rotates, the
    /// system-audio lane for the chunk that just began on the mic lane.
    ///
    /// D-2: this used to call `systemTap.start(writingTo:)` on every
    /// single chunk, which tears down and rebuilds the whole process tap
    /// and its aggregate device - measured at 19 create/destroy cycles in
    /// a 3-minute meeting, with the guest's audio lane reading exactly
    /// -91 dB (digital zero, not a quiet room) for 28.7s while Core Audio
    /// rebuilt it. Now the tap is created once, the first time this runs
    /// for a meeting (`!systemTap.isRunning`), and every chunk after that
    /// only rotates its output file (`SystemAudioTap.openNextFile`) - the
    /// tap and aggregate device never move. Full teardown happens once,
    /// in `stop()`.
    ///
    /// Never allowed to fail the chunk: if the tap cannot start, or a
    /// rotation cannot open the next file - a permission revoked
    /// mid-meeting, a transient Core Audio or disk error - the lane is
    /// simply dropped for this chunk and the meeting keeps recording
    /// mic-only, exactly as if the tap had never been available.
    ///
    /// Giving up used to be permanent: `systemAudioAvailable` was set
    /// `false` here and nothing in this file ever read it back to `true`,
    /// so a transient error early in an hour-long call cost every remaining
    /// minute of the guest's audio to save a handful of retries. Now a
    /// give-up arms `systemLaneRetryCountdown` (`systemLaneGaveUp` records
    /// that this *is* a give-up worth retrying, as opposed to the lane
    /// never having been available at all - see that flag's own doc
    /// comment): once the countdown reaches zero, this same method attempts
    /// the lane again exactly as it would on any ordinary chunk, and says so
    /// either way. A retry that fails widens the wait
    /// (`systemLaneRetryBackoff`, doubled and capped at
    /// `systemLaneMaximumRetryChunks`) rather than trying again next chunk,
    /// so a lane that is genuinely gone for the meeting is knocked on less
    /// and less often instead of filling the log every 30 seconds.
    ///
    /// Not `private`: exercising either half of this - three real
    /// consecutive Core Audio failures, then a real recovery - needs either
    /// a permission this process does not control or a fake tap this class
    /// has no seam for (`systemTap` is a concrete `SystemAudioTap`, not a
    /// protocol - see this project's own rule against a protocol with one
    /// implementation). `MeetingRecorderSystemLaneRecoveryTests` instead
    /// drives this method directly, the same way `SystemAudioTapRotationTests`
    /// drives `SystemAudioTap.writeOrCarryOver` directly instead of a real
    /// capture, and forces deterministic, permission-independent failures by
    /// blocking `store`'s own `audio/` directory with a plain file rather
    /// than a real Core Audio error this environment cannot manufacture on
    /// demand.
    func startSystemLane(session: MeetingSession, index: Int) {
        if !systemAudioAvailable {
            guard systemLaneGaveUp else {
                // Probe said this lane was never available for this meeting
                // at all (no permission, unsupported OS, Core Audio outright
                // refused) - see `probeSystemAudioLane()`. That does not
                // change mid-meeting, so unlike a real give-up below, there
                // is nothing here to retry.
                systemChunkURL = nil
                return
            }
            guard systemLaneRetryCountdown <= 0 else {
                systemLaneRetryCountdown -= 1
                systemChunkURL = nil
                return
            }
            DebugLogger.shared.log(
                "system lane retrying at chunk \(index) after giving up earlier this meeting",
                source: "Meeting"
            )
        }

        do {
            let url = try store.makeSystemChunkURL(session: session, index: index)
            if systemTap.isRunning {
                try systemTap.openNextFile(url)
            } else {
                try systemTap.start(writingTo: url)
            }
            systemChunkURL = url
            let wasRetrying = systemLaneGaveUp
            systemAudioAvailable = true
            systemLaneGaveUp = false
            systemLaneFailures = 0
            systemLaneRetryBackoff = Self.systemLaneInitialRetryChunks
            if wasRetrying {
                DebugLogger.shared.log(
                    "system lane retry succeeded at chunk \(index); capturing the other side of the call again",
                    source: "Meeting"
                )
            }
        } catch {
            // `SystemAudioTap.start`/`openNextFile` already log the
            // failure themselves.
            systemChunkURL = nil

            if systemLaneGaveUp {
                // This attempt was itself a retry, against whatever caused
                // the earlier give-up - widen the wait and log the outcome
                // as its own line, distinct from the original give-up.
                systemLaneRetryBackoff = min(systemLaneRetryBackoff * 2, Self.systemLaneMaximumRetryChunks)
                systemLaneRetryCountdown = systemLaneRetryBackoff
                DebugLogger.shared.log(
                    "system lane retry failed at chunk \(index), waiting \(systemLaneRetryBackoff) "
                        + "more chunks before trying again: \(error.localizedDescription)",
                    source: "Meeting"
                )
                return
            }

            // One failed chunk does not end the lane. Giving up permanently
            // costs every remaining participant for the rest of the meeting,
            // which can be an hour, in exchange for avoiding a few retries -
            // a bad trade when the failure may be a moment of disk contention.
            // Consecutive failures are a different story: after this many the
            // lane is genuinely gone for now, and trying again next chunk
            // only fills the log - it is retried later instead, see above.
            systemLaneFailures += 1
            if systemLaneFailures >= Self.maximumSystemLaneFailures {
                systemAudioAvailable = false
                systemLaneGaveUp = true
                systemLaneRetryCountdown = systemLaneRetryBackoff
                // The tap may still be running with no file open (a
                // rotation attempt that failed) - stopping it here, rather
                // than leaving it to buffer converted audio it will never
                // get to write, is what makes "microphone only until the
                // retry" actually true rather than a tap idling and holding
                // Core Audio resources for nothing.
                if systemTap.isRunning {
                    systemTap.stop()
                }
                DebugLogger.shared.log(
                    "system lane gave up after \(systemLaneFailures) consecutive failures; "
                        + "microphone only for now, retrying in \(systemLaneRetryBackoff) chunks",
                    source: "Meeting"
                )
            }
        }
    }

    /// Runs every `levelPollInterval`, feeding the mic tap's latest level
    /// (via `levelMeter`) into `ChunkBoundary` - behind `chunkBoundaryGate`,
    /// safety property 3 - and acting on whatever it decides - behind
    /// `mayRotateEarly`, safety property 2. Deliberately built so that
    /// every guard below simply returns and leaves the existing
    /// `chunkDuration` timer to do exactly what it already does today:
    /// nothing here can stop or delay a rotation, only bring one forward,
    /// and every optional read is guarded rather than force-unwrapped, so
    /// nothing here can throw or crash either - safety property 4. This
    /// method never runs before the first chunk of a meeting has started
    /// (`chunkBoundary` is `nil` until then) and calls the very same
    /// `rotateChunk()` the ceiling timer itself already calls, so it adds
    /// no new way for a rotation to fail - only a new way for one to
    /// happen sooner.
    private func pollChunkBoundary() {
        guard isRecording, let chunkStartedAt, var boundary = chunkBoundary else { return }
        let level = levelMeter.read()
        guard level.isFinite else { return }
        let elapsed = Date().timeIntervalSince(chunkStartedAt)
        guard elapsed >= 0 else { return }

        guard let decision = chunkBoundaryGate.record(level: level, at: elapsed, into: &boundary) else {
            chunkBoundary = boundary
            return
        }
        chunkBoundary = boundary

        guard mayRotateEarly(for: decision, ceiling: Self.chunkDuration) else { return }
        rotateChunk()
    }

    /// Ends the current chunk and begins the next.
    ///
    /// A failed start used to be discarded. That is the worst failure this
    /// type has: every chunk already written stays safe on disk, but capture
    /// stops while `isRecording` keeps saying it is running, so the app goes
    /// on showing a meeting in progress and recording nothing. A person only
    /// finds out afterwards, from a transcript that ends mid-sentence.
    ///
    /// One retry, because the usual cause is transient - a file the store was
    /// still finishing with, a device that reappeared a moment later. If the
    /// second attempt fails too, the truth is that capture has stopped, and
    /// this says so rather than pretending.
    private func rotateChunk() {
        guard isRecording else { return }
        finishChunk()
        if startChunk() { return }
        if startChunk() { return }
        captureStopped(reason: "could not start the next chunk")
    }

    /// Capture has stopped for a reason the recorder cannot recover from.
    /// The session remains a real, finishable meeting, so pass its identity to
    /// the coordinator before releasing the recorder's active-session slot.
    private func captureStopped(reason: String) {
        guard let session else { return }
        isRecording = false
        timer?.invalidate()
        timer = nil
        levelPollTimer?.invalidate()
        levelPollTimer = nil
        if isPinnedCapture {
            pinnedUnit?.stop()
            pinnedUnit = nil
            pinnedWriter.setDestinationFile(nil)
            pinnedWriter.flushAndWait()
            isPinnedCapture = false
        } else {
            stopLiveMicTap()
        }
        if systemTap.isRunning {
            systemTap.stop()
        }
        self.session = nil
        DebugLogger.shared.log("meeting capture stopped: \(reason)", source: "Meeting")
        onCaptureStopped?(session, reason)
    }

    /// A wave file only becomes readable when the recorder writes its length
    /// fields on stop. Handing a chunk to the transcriber before that produces a
    /// file that decodes as zero frames - the audio is on disk and the words are
    /// silently lost. So a chunk is only announced once it has real audio in it.
    ///
    /// Not `private`: `MeetingRecovery.orphans(in:)` reuses this exact
    /// threshold to decide whether a file the manifest does not know about
    /// is worth trying to repair, rather than keeping a second copy of the
    /// same number that could drift from this one. `nonisolated` because
    /// that caller is plain file I/O with no reason to be `@MainActor`
    /// itself (see that type's own "pure and testable" doc comment) - a
    /// numeric constant is safe to read from anywhere regardless of which
    /// actor the enclosing class runs on.
    nonisolated static let waveHeaderBytes = 4_096

    /// `AVAudioFile` (used by `SystemAudioTap`, unlike `AVAudioRecorder`'s
    /// own file) writes a standard fixed-size WAV header immediately, so the
    /// bar for "has real audio" is just that header plus at least one frame,
    /// not the much larger pre-allocated slack `AVAudioRecorder` leaves.
    ///
    /// Not `private`, for the same reason `waveHeaderBytes` above is not:
    /// `MeetingRecovery.orphans(in:)` reuses it as its own cheap size gate
    /// for a system-lane file the manifest never recorded. That file may
    /// still be carrying `AVAudioRecorder`-style reserved slack rather than
    /// this clean 44-byte layout - it was never closed, which is the whole
    /// reason it needs recovering - so this constant only screens out the
    /// unrecoverable case where an orphan is not even this many bytes; the
    /// real proof either way is `PartialWaveFile.repaired` actually finding
    /// a positive-length payload, same as it is here. `nonisolated` for the
    /// same reason `waveHeaderBytes` above is.
    nonisolated static let systemWaveHeaderBytes = 44

    private func finishChunk() {
        guard let session, let startedAt = chunkStartedAt else { return }
        let url: URL
        let isPinned = isPinnedCapture || pinnedChunkURL != nil
        if isPinned {
            guard let pURL = pinnedChunkURL else { return }
            url = pURL
            pinnedWriter.setDestinationFile(nil)
            pinnedWriter.flushAndWait()
            pinnedFile = nil
            pinnedChunkURL = nil
        } else if let rec = recorder {
            url = rec.url
            rec.stop()
            self.recorder = nil
        } else {
            return
        }
        chunkStartedAt = nil

        let systemURL = systemChunkURL
        systemChunkURL = nil
        // D-2: a chunk boundary only closes the current output file now -
        // it never tears down the tap or aggregate device. `closeCurrentFile`
        // drops this object's only strong reference to the `AVAudioFile`,
        // whose `deinit` closes and finalizes it synchronously, so the size
        // check just below sees the file's real, final byte count with no
        // wait - exactly as it did when `systemTap.stop()` closed it here.
        // The tap itself keeps running (or, if it was never running for
        // this chunk, this is a no-op) until `stop()` or `captureStopped()`
        // tears it down once, for the whole meeting.
        if systemTap.isRunning {
            try? systemTap.closeCurrentFile()
        }

        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? nil
        let threshold = isPinned ? Self.systemWaveHeaderBytes : Self.waveHeaderBytes
        guard let size, size > threshold else {
            DebugLogger.shared.log(
                "meeting chunk discarded: \(url.lastPathComponent) holds no audio (\(size ?? 0) bytes)",
                source: "Meeting"
            )
            try? FileManager.default.removeItem(at: url)
            if let systemURL { try? FileManager.default.removeItem(at: systemURL) }
            // `beginChunk` registered this same file the moment it opened -
            // the file is gone now, so the placeholder must go with it, or
            // the manifest is left citing a chunk that no longer exists.
            try? store.discardOpenChunk(session: session, fileURL: url)
            return
        }

        // The system lane is only handed to the manifest if it actually
        // produced audio; an empty or missing file (tap started but nothing
        // played, or it failed partway through) is silently treated as
        // "mic-only for this chunk" rather than recorded as a broken lane.
        let validSystemURL = systemURL.flatMap { candidate -> URL? in
            let systemSize = (try? FileManager.default.attributesOfItem(atPath: candidate.path)[.size] as? Int) ?? nil
            guard let systemSize, systemSize > Self.systemWaveHeaderBytes else {
                try? FileManager.default.removeItem(at: candidate)
                return nil
            }
            return candidate
        }

        do {
            let chunk = try store.appendChunk(
                session: session,
                fileURL: url,
                startedAt: startedAt,
                endedAt: Date(),
                systemFileURL: validSystemURL
            )
            DebugLogger.shared.log(
                "meeting chunk \(chunk.index) ready, \(size) bytes\(validSystemURL != nil ? " (+system)" : "")",
                source: "Meeting"
            )
            onChunkFinished?(session, chunk, url)
        } catch {
            DebugLogger.shared.log("meeting manifest error: \(error.localizedDescription)", source: "Meeting")
        }
    }
}

extension MeetingRecorder: AVAudioRecorderDelegate {}

/// A result handed back from another queue, with a lock so neither side
/// races the other. Small enough to live here rather than in a file of its
/// own; used to bound a Core Audio call that can sit for minutes.
final class TimedResultBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T?
    func set(_ value: T) { lock.lock(); stored = value; lock.unlock() }
    var value: T? { lock.lock(); defer { lock.unlock() }; return stored }
}
