import AVFoundation
import CoreAudio
import CoreGraphics

/// Captures **system audio** (what other participants are heard saying) to
/// its own WAV file via a Core Audio process tap. This is entirely separate
/// from the microphone path in `AudioRecorder` / `MeetingRecorder` and must
/// never be mixed with it: the tap reads what the Mac is playing, not what
/// the built-in microphone hears.
///
/// The process tap API (`AudioHardwareCreateProcessTap`) is gated by the
/// same TCC bucket as Screen Recording. There is no supported way to read
/// that permission from the TCC database directly, so `probe()` is the
/// sanctioned way to find out: it asks `CGPreflightScreenCaptureAccess()`
/// (which never prompts) and then, to be certain Core Audio agrees, actually
/// creates and immediately destroys a tap.
///
/// A plain `final class` protected by a lock, not an actor: the IO callback
/// below runs on a Core Audio realtime-ish thread, and hopping onto an
/// actor's executor from there would add unpredictable latency to a
/// real-time audio callback. The lock only guards the small bookkeeping
/// needed to hand the callback a consistent snapshot of its resources.
final class SystemAudioTap {

    /// The outcome of trying to use the process tap API on this machine,
    /// right now, with whatever permission this process currently holds.
    /// Never thrown, never crashes - just a fact to log and act on.
    enum TapAvailability: Equatable {
        case available
        case permissionDenied
        case unsupported(String)
    }

    /// What a finished run of this tap actually produced - the fact `stop()`
    /// could only ever say in a log line before this existed, and the
    /// reason it now exists as readable state at all.
    ///
    /// A tap that delivers frames is not the same claim as a tap that
    /// delivered audio: on 4 September, `scripts/gates/check-capture.sh`
    /// measured a captured file at exactly -inf dB - pure digital silence -
    /// while this tap's own "stopped, captured 48122 frames (3.0s)" line
    /// read as an ordinary success. Frames arriving only proves Core Audio's
    /// IO callback fired; it says nothing about what was inside any of
    /// them. `zeroSignal` is the missing middle case between "nothing
    /// reached this tap at all" and "a real capture" - as loud as, and
    /// never confused with, either neighbour.
    enum CaptureOutcome: Equatable {
        /// No frames were ever written - see the "captured NOTHING" log line.
        case noAudioReachedTap
        /// Frames were written, and every sample in every one of them was
        /// exact digital zero - the specific gap this case exists to close.
        case zeroSignal(frames: AVAudioFramePosition)
        /// Frames were written and at least one sample was non-zero.
        case captured(frames: AVAudioFramePosition)
    }

    enum SystemAudioTapError: Error, LocalizedError {
        case alreadyRunning
        case notRunning
        case fileCreationFailed(String)
        case unsupportedOS
        case permissionDenied
        case tapCreationFailed(OSStatus)
        case aggregateDeviceCreationFailed(OSStatus)
        case formatUnavailable(OSStatus)
        case converterCreationFailed
        case ioProcCreationFailed(OSStatus)
        case deviceStartFailed(OSStatus)

        var errorDescription: String? {
            switch self {
            case .alreadyRunning:
                return "SystemAudioTap is already running"
            case .notRunning:
                return "SystemAudioTap is not running - start() must be called before rotating files"
            case .fileCreationFailed(let reason):
                return "could not create output file: \(reason)"
            case .unsupportedOS:
                return "process tap API requires macOS 14.2 or later"
            case .permissionDenied:
                return "Screen Recording permission is not granted"
            case .tapCreationFailed(let status):
                return "AudioHardwareCreateProcessTap failed (\(status))"
            case .aggregateDeviceCreationFailed(let status):
                return "AudioHardwareCreateAggregateDevice failed (\(status))"
            case .formatUnavailable(let status):
                return "could not read the tap's audio format (\(status))"
            case .converterCreationFailed:
                return "could not build an AVAudioConverter for the tap format"
            case .ioProcCreationFailed(let status):
                return "AudioDeviceCreateIOProcIDWithBlock failed (\(status))"
            case .deviceStartFailed(let status):
                return "AudioDeviceStart failed (\(status))"
            }
        }
    }

    /// What the recogniser wants, and what the mic path already records at
    /// (see `AudioRecorder.startRecording()` / `MeetingRecorder.startChunk()`).
    private static let targetSampleRate = 16_000.0
    private static let outputSettings: [String: Any] = [
        AVFormatIDKey: Int(kAudioFormatLinearPCM),
        AVSampleRateKey: targetSampleRate,
        AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false,
        AVLinearPCMIsBigEndianKey: false
    ]

    private let lock = NSLock()

    // Guarded by `lock`. Only ever non-nil together, while a capture is running.
    private var processTapID: AudioObjectID?
    private var aggregateDeviceID: AudioObjectID?
    private var ioProcID: AudioDeviceIOProcID?
    private var tapFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    /// The fixed 16 kHz mono int16 format every output file this tap ever
    /// opens is written in - set once in `startCapture`, unlike `audioFile`
    /// which is nil for the brief gap between `closeCurrentFile` and
    /// `openNextFile`. `consume` needs a format to size its converted
    /// buffer even during that gap, so it reads this instead of
    /// `audioFile.processingFormat`.
    private var pcmOutputFormat: AVAudioFormat?
    private var audioFile: AVAudioFile?
    private var runningFlag = false
    private var loggedWriteFailure = false
    /// How many frames the *current* output file has actually received
    /// since it was opened (by `start()` or, mid-meeting, by
    /// `openNextFile`). Reset on every rotation - see `closeCurrentFile`.
    ///
    /// The tap used to log "started" and "stopped" and nothing in between, so
    /// a capture that received no audio at all was indistinguishable from a
    /// quiet room. On the call of 31 August four chunks came back at exactly
    /// -91 dB - digital zero, not silence with a floor under it - across 28.7
    /// seconds, while the microphone was still recording room tone. Nothing
    /// said so, and the guest simply disappeared from the transcript.
    private var framesWrittenThisFile: AVAudioFramePosition = 0
    /// Cumulative frames this tap has converted since `start()`, across
    /// every rotation this run - not reset by `closeCurrentFile`/
    /// `openNextFile`. Compared against `totalFramesWritten` by
    /// `SystemAudioTapRotationTests` to prove D-2's other half: a chunk
    /// boundary must never drop a frame, only choose which file it lands
    /// in.
    private var totalFramesDelivered: AVAudioFramePosition = 0
    /// Cumulative frames actually landed in a file (the current one, or -
    /// via `pendingCarryOver` - the next one opened) since `start()`.
    private var totalFramesWritten: AVAudioFramePosition = 0
    /// The largest absolute sample magnitude written to a file since
    /// `start()`, across every rotation - run-scoped like `totalFramesWritten`
    /// above, not reset by `closeCurrentFile`/`openNextFile`, and compared
    /// against it at `stop()` to tell "captured N frames" apart from
    /// "captured N frames of exact digital silence". Widened to `Int32` so
    /// `abs(Int16.min)` (which overflows `Int16` itself) never has to be
    /// taken.
    private var peakSampleMagnitude: Int32 = 0
    /// Converted audio produced while no file is open - the brief window
    /// between `closeCurrentFile` and the following `openNextFile` that a
    /// chunk rotation now spans, instead of the full Core Audio teardown
    /// D-2 measured (19 create/destroy cycles in a 3-minute meeting, 28.7s
    /// of the guest's audio lost while the tap rebuilt). `openNextFile`
    /// flushes this, in order, into the file it opens, so nothing
    /// converted during a rotation is ever dropped - only held briefly.
    private var pendingCarryOver: [AVAudioPCMBuffer] = []
    /// How many times this instance has actually called
    /// `AudioHardwareCreateProcessTap` / `AudioHardwareDestroyProcessTap`.
    /// D-2's fix in one number: across a whole meeting of any number of
    /// chunk rotations, this must read 1 after `start()` and stay there
    /// until `stop()` makes it 1 - never once per chunk. See
    /// `SystemAudioTapRotationTests.testTapIsCreatedOnceAndDestroyedOnceAcrossManyRotations`.
    private(set) var tapCreateCount = 0
    private(set) var tapDestroyCount = 0
    /// What the most recent finished run actually produced - see
    /// `CaptureOutcome`'s own doc comment. `nil` until `stop()` has run at
    /// least once; never invented, same as every other "recorded or left
    /// nil" fact in this codebase (see `CLAUDE.md`, "Confidence is recorded
    /// or left nil, never invented" - the same principle applied here).
    private var lastOutcome: CaptureOutcome?

    // Also guarded by `lock` - see `onBuffer` below.
    private var bufferHandler: ((AVAudioPCMBuffer) -> Void)?

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return runningFlag
    }

    /// Frames written to the file currently open, or the last one that was -
    /// zero after a capture that received nothing, or right after a
    /// rotation. See `framesWrittenThisFile`. Unchanged in meaning by the
    /// D-2 fix: `SystemAudioTapCaptureCountTests` still exercises this
    /// against a single start/stop with no rotation.
    var capturedFrames: AVAudioFramePosition {
        lock.lock()
        defer { lock.unlock() }
        return framesWrittenThisFile
    }

    /// Frames converted, and frames actually landed in a file, across the
    /// whole run - every rotation included. The two must always be equal:
    /// that equality is D-2's "never dropped" half, and is exactly what
    /// `SystemAudioTapRotationTests` asserts.
    var totalFramesDeliveredThisRun: AVAudioFramePosition {
        lock.lock()
        defer { lock.unlock() }
        return totalFramesDelivered
    }

    var totalFramesWrittenThisRun: AVAudioFramePosition {
        lock.lock()
        defer { lock.unlock() }
        return totalFramesWritten
    }

    /// The largest absolute sample value written since `start()`, across
    /// every rotation - zero only when every frame written so far has been
    /// exact digital silence. See `peakSampleMagnitude`'s own doc comment.
    var capturedPeakMagnitude: Int32 {
        lock.lock()
        defer { lock.unlock() }
        return peakSampleMagnitude
    }

    /// What the most recently finished run actually produced - see
    /// `CaptureOutcome`. `nil` before `stop()` has ever run.
    var lastCaptureOutcome: CaptureOutcome? {
        lock.lock()
        defer { lock.unlock() }
        return lastOutcome
    }

    /// Exposes each already-converted, already-16 kHz-mono buffer this tap
    /// produces, at the exact moment it is handed to the WAV writer in
    /// `consume(inputData:sourceFormat:)` - a second reader of the same
    /// data for a live consumer (`LiveTranscript`'s `LiveAudioSink`, see
    /// `LiveTranscript.swift`), never a replacement for the file write:
    /// the WAV keeps being written exactly as before, whether or not
    /// anything is listening here.
    ///
    /// Deliberately just `(AVAudioPCMBuffer) -> Void`, not also an
    /// `AVAudioTime` - the one thing an `AVAudioTime` would buy a live
    /// consumer is wall-clock/host-time correlation, and `LiveTranscript`
    /// does not need that: it derives each streamed window's
    /// meeting-relative timing purely from sample counts (buffer size
    /// divided by this tap's fixed 16 kHz target rate - see
    /// `LiveTranscript.drainAndEmit`), which is simpler, has no
    /// wall-clock/host-time drift to reason about, and keeps this
    /// realtime callback's signature - and the one extra thing it must
    /// marshal per call - as small as it can be.
    ///
    /// Settable and clearable at any time, including while a capture is
    /// running: both the getter and setter take the same `lock` that
    /// already guards every other piece of running state, so a buffer in
    /// flight either sees the handler installed before its IO cycle
    /// started or the one installed after - never a torn read - and
    /// clearing it needs no teardown, because the handler owns nothing of
    /// the tap's.
    ///
    /// REALTIME-SAFE CONTRACT: invoked on the same Core Audio realtime
    /// thread as the rest of `consume`. Reading/writing this property costs
    /// one short, uncontended `NSLock` critical section - the same cost the
    /// callback already pays every IO cycle to snapshot `converter`/
    /// `audioFile` (this handler is fetched in that very same snapshot, not
    /// a second lock acquisition) - so installing a handler adds no new
    /// *kind* of overhead to the callback, only one more optional to call.
    /// Whatever the handler itself does must keep the same realtime
    /// discipline this file already follows for the write path: no
    /// allocation it can avoid, no locks held across the call outward, no
    /// file or network I/O, and no hopping onto Swift concurrency (no
    /// `await`, no `Task {}`) - exactly what keeps this whole class a plain
    /// `final class` and not an actor (see the type's own doc comment). A
    /// handler that wants to do real work off this thread needs its own
    /// realtime-safe handoff, the way `LiveTranscript.LiveAudioSink` is one
    /// (a fixed-capacity ring buffer behind a similarly brief lock).
    var onBuffer: ((AVAudioPCMBuffer) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return bufferHandler
        }
        set {
            lock.lock()
            bufferHandler = newValue
            lock.unlock()
        }
    }

    // MARK: - Probe

    /// Finds out, without side effects on the caller and without ever
    /// prompting, whether this process can actually use the process tap API
    /// right now. Safe to call at any time, including with no audio hardware
    /// or no permission - it always returns, never throws, never crashes.
    static func probe() -> TapAvailability {
        guard #available(macOS 14.2, *) else {
            return .unsupported("process tap API requires macOS 14.2 or later")
        }
        guard CGPreflightScreenCaptureAccess() else {
            return .permissionDenied
        }
        // Screen Recording looks granted. Confirm Core Audio agrees by
        // actually creating a tap - the only way `AudioHardwareCreateProcessTap`
        // itself reports the permission - then immediately tear it down.
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        description.uuid = UUID()
        description.isPrivate = true
        var tapID: AudioObjectID = kAudioObjectUnknown
        let status = AudioHardwareCreateProcessTap(description, &tapID)
        guard status == noErr else {
            return .unsupported("Core Audio refused the tap despite Screen Recording access (OSStatus \(status))")
        }
        AudioHardwareDestroyProcessTap(tapID)
        return .available
    }

    // MARK: - Start / stop

    /// Begins capturing system audio to `url` as a 16 kHz mono PCM WAV file,
    /// converting down from whatever format the tap hands back (typically
    /// 44.1/48 kHz stereo float). Throws rather than crashing on every
    /// failure mode: an unwritable destination, an unsupported OS, missing
    /// permission, or any Core Audio call refusing to cooperate. Never
    /// silently succeeds without real audio flowing.
    func start(writingTo url: URL) throws {
        lock.lock()
        let alreadyRunning = runningFlag
        lock.unlock()
        guard !alreadyRunning else {
            throw SystemAudioTapError.alreadyRunning
        }

        // Fail fast on a destination we cannot write to, before touching any
        // system audio hardware, so a bad URL never leaves a half-built tap
        // or aggregate device behind.
        let file: AVAudioFile
        do {
            file = try AVAudioFile(
                forWriting: url,
                settings: Self.outputSettings,
                commonFormat: .pcmFormatInt16,
                interleaved: true
            )
        } catch {
            DebugLogger.shared.log(
                "start failed, cannot write \(url.lastPathComponent): \(error.localizedDescription)",
                source: "SystemAudioTap"
            )
            throw SystemAudioTapError.fileCreationFailed(error.localizedDescription)
        }

        guard #available(macOS 14.2, *) else {
            try? FileManager.default.removeItem(at: url)
            DebugLogger.shared.log("start failed: \(SystemAudioTapError.unsupportedOS.localizedDescription)", source: "SystemAudioTap")
            throw SystemAudioTapError.unsupportedOS
        }
        guard CGPreflightScreenCaptureAccess() else {
            try? FileManager.default.removeItem(at: url)
            DebugLogger.shared.log("start failed: Screen Recording permission not granted", source: "SystemAudioTap")
            throw SystemAudioTapError.permissionDenied
        }

        do {
            try startCapture(writingTo: file)
            DebugLogger.shared.log("started, writing to \(url.lastPathComponent)", source: "SystemAudioTap")
        } catch {
            try? FileManager.default.removeItem(at: url)
            DebugLogger.shared.log("start failed: \(error.localizedDescription)", source: "SystemAudioTap")
            throw error
        }
    }

    @available(macOS 14.2, *)
    private func startCapture(writingTo file: AVAudioFile) throws {
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        description.uuid = UUID()
        description.isPrivate = true
        description.muteBehavior = .unmuted

        var tapID: AudioObjectID = kAudioObjectUnknown
        let tapStatus = AudioHardwareCreateProcessTap(description, &tapID)
        guard tapStatus == noErr else {
            throw SystemAudioTapError.tapCreationFailed(tapStatus)
        }

        let subTapDict: [String: Any] = [
            kAudioSubTapUIDKey: description.uuid.uuidString,
            kAudioSubTapDriftCompensationKey: true
        ]
        let aggregateDict: [String: Any] = [
            kAudioAggregateDeviceNameKey: "tinyVoice-SystemAudioTap-\(description.uuid.uuidString)",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapListKey: [subTapDict],
            kAudioAggregateDeviceTapAutoStartKey: true
        ]
        var aggregateID: AudioObjectID = kAudioObjectUnknown
        let aggregateStatus = AudioHardwareCreateAggregateDevice(aggregateDict as CFDictionary, &aggregateID)
        guard aggregateStatus == noErr else {
            AudioHardwareDestroyProcessTap(tapID)
            throw SystemAudioTapError.aggregateDeviceCreationFailed(aggregateStatus)
        }

        var asbd = AudioStreamBasicDescription()
        var formatAddress = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let formatStatus = withUnsafeMutablePointer(to: &asbd) { pointer in
            AudioObjectGetPropertyData(tapID, &formatAddress, 0, nil, &asbdSize, pointer)
        }
        guard formatStatus == noErr, let sourceFormat = AVAudioFormat(streamDescription: &asbd) else {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            AudioHardwareDestroyProcessTap(tapID)
            throw SystemAudioTapError.formatUnavailable(formatStatus)
        }

        guard let outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Self.targetSampleRate,
            channels: 1,
            interleaved: true
        ), let converter = AVAudioConverter(from: sourceFormat, to: outputFormat) else {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            AudioHardwareDestroyProcessTap(tapID)
            throw SystemAudioTapError.converterCreationFailed
        }

        var ioProcID: AudioDeviceIOProcID?
        let ioBlock: AudioDeviceIOBlock = { [weak self] _, inInputData, _, _, _ in
            self?.consume(inputData: inInputData, sourceFormat: sourceFormat)
        }
        let ioProcStatus = AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateID, nil, ioBlock)
        guard ioProcStatus == noErr, let ioProcID else {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            AudioHardwareDestroyProcessTap(tapID)
            throw SystemAudioTapError.ioProcCreationFailed(ioProcStatus)
        }

        let startStatus = AudioDeviceStart(aggregateID, ioProcID)
        guard startStatus == noErr else {
            AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
            AudioHardwareDestroyAggregateDevice(aggregateID)
            AudioHardwareDestroyProcessTap(tapID)
            throw SystemAudioTapError.deviceStartFailed(startStatus)
        }

        lock.lock()
        self.processTapID = tapID
        self.aggregateDeviceID = aggregateID
        self.ioProcID = ioProcID
        self.tapFormat = sourceFormat
        self.converter = converter
        self.pcmOutputFormat = outputFormat
        self.audioFile = file
        self.loggedWriteFailure = false
        self.framesWrittenThisFile = 0
        self.totalFramesDelivered = 0
        self.totalFramesWritten = 0
        self.peakSampleMagnitude = 0
        self.pendingCarryOver.removeAll()
        self.runningFlag = true
        self.tapCreateCount += 1
        lock.unlock()
    }

    /// Stops capture and tears down every Core Audio object this tap
    /// created. Safe to call on a tap that was never started, or twice in a
    /// row - it is a no-op unless a capture is actually running.
    func stop() {
        lock.lock()
        guard runningFlag else {
            lock.unlock()
            return
        }
        runningFlag = false
        // Reported per whole run, not just the file that happened to be
        // open when `stop()` was called - since D-2, one run can span many
        // rotations, and "what did this meeting's tap actually capture" is
        // the total, not whatever fragment of it landed in the last file.
        let frames = totalFramesWritten
        let peak = peakSampleMagnitude
        let aggregateID = aggregateDeviceID
        let procID = ioProcID
        let tapID = processTapID
        processTapID = nil
        aggregateDeviceID = nil
        ioProcID = nil
        tapFormat = nil
        converter = nil
        pcmOutputFormat = nil
        audioFile = nil
        pendingCarryOver.removeAll()
        lock.unlock()

        if let aggregateID, let procID {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
        }
        if let aggregateID {
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if let tapID {
            // `processTapID` is only ever set from `startCapture`, which is
            // itself `@available(macOS 14.2, *)` - reachable here only on
            // 14.2+ at runtime, but the compiler cannot see that across the
            // stored-property boundary, so it is checked again explicitly.
            if #available(macOS 14.2, *) {
                AudioHardwareDestroyProcessTap(tapID)
            }
            lock.lock()
            tapDestroyCount += 1
            lock.unlock()
        }
        // What it actually captured, every time, and loudly when that is
        // nothing - or, since 4 September, when it is frames of nothing.
        // Both a tap that delivered no audio at all and a tap that
        // delivered frames of exact digital silence read exactly like a
        // quiet room in a WAV file, so the only place either difference can
        // be stated is here, at the moment the tap knows it. See
        // `CaptureOutcome`'s own doc comment for the measurement that made
        // this a three-way outcome instead of two.
        let seconds = Double(frames) / Self.targetSampleRate
        let outcome: CaptureOutcome
        if frames == 0 {
            outcome = .noAudioReachedTap
            DebugLogger.shared.log(
                "stopped having captured NOTHING - no audio reached this tap at all, "
                + "which is not the same as a quiet room and is never expected",
                source: "SystemAudioTap"
            )
        } else if peak == 0 {
            outcome = .zeroSignal(frames: frames)
            DebugLogger.shared.log(
                String(
                    format: "stopped having captured %d frames (%.1fs) of ZERO SIGNAL - every "
                        + "sample was exact digital silence, which is not the same as a working "
                        + "capture and is never expected",
                    frames, seconds
                ),
                source: "SystemAudioTap"
            )
        } else {
            outcome = .captured(frames: frames)
            DebugLogger.shared.log(
                String(format: "stopped, captured %d frames (%.1fs)", frames, seconds),
                source: "SystemAudioTap"
            )
        }
        lock.lock()
        lastOutcome = outcome
        lock.unlock()
    }

    deinit {
        // `stop()` cannot run here (it touches `lock` and issues Core Audio
        // calls that assume a live instance) - by the time deinit runs there
        // must be no capture in flight, since `stop()` is the only supported
        // way to end one and callers are expected to call it.
    }

    // MARK: - IO callback

    /// Called on a Core Audio realtime thread for every IO cycle. Converts
    /// the tap's native format down to the target 16 kHz mono PCM and
    /// appends it to the WAV file. Takes a private snapshot of its
    /// resources under the lock so it can never race with `stop()` clearing
    /// them out from under it.
    private func consume(inputData: UnsafePointer<AudioBufferList>, sourceFormat: AVAudioFormat) {
        lock.lock()
        // `audioFile` is deliberately not required here, unlike before D-2:
        // a chunk boundary now closes it (`closeCurrentFile`) before
        // opening the next one (`openNextFile`), and an IO cycle landing in
        // that gap must still be converted and kept, not discarded - see
        // `writeOrCarryOver`. Only the converter and the fixed output
        // format are required to do the conversion at all.
        let snapshot: (AVAudioConverter, AVAudioFormat, ((AVAudioPCMBuffer) -> Void)?)?
        if runningFlag, let converter, let pcmOutputFormat {
            snapshot = (converter, pcmOutputFormat, bufferHandler)
        } else {
            snapshot = nil
        }
        lock.unlock()
        guard let (converter, pcmOutputFormat, bufferHandler) = snapshot else { return }

        guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, bufferListNoCopy: inputData),
              inputBuffer.frameLength > 0 else { return }

        let ratio = Self.targetSampleRate / max(sourceFormat.sampleRate, 1)
        let capacity = AVAudioFrameCount(Double(inputBuffer.frameLength) * ratio) + 4_096
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: pcmOutputFormat, frameCapacity: capacity) else { return }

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

        guard status != .error else {
            logWriteFailureOnce(convertError?.localizedDescription ?? "unknown conversion error")
            return
        }
        guard outputBuffer.frameLength > 0 else { return }

        // The live handoff happens before the write, and outside any lock -
        // see `onBuffer`'s doc comment. `outputBuffer` is a fresh allocation
        // made a few lines above, never reused across IO cycles, so handing
        // it to `bufferHandler` and then also writing it below is two reads
        // of the same immutable data, not a race.
        bufferHandler?(outputBuffer)

        lock.lock()
        totalFramesDelivered += AVAudioFramePosition(outputBuffer.frameLength)
        lock.unlock()

        writeOrCarryOver(outputBuffer)
    }

    /// Writes one already-converted buffer to whichever file is currently
    /// open, or - if none is, because a rotation is between
    /// `closeCurrentFile` and `openNextFile` - holds it in
    /// `pendingCarryOver` to be flushed into the next file the moment it
    /// opens. This is the D-2 fix's "never dropped" half: internal rather
    /// than `private` so `SystemAudioTapRotationTests` can drive it
    /// directly with synthetic buffers, without needing a real Core Audio
    /// tap (and the Screen Recording permission that requires) just to
    /// prove the file-swap bookkeeping never loses a frame.
    func writeOrCarryOver(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        guard runningFlag else {
            lock.unlock()
            return
        }
        guard let audioFile else {
            pendingCarryOver.append(buffer)
            lock.unlock()
            return
        }
        lock.unlock()

        do {
            try audioFile.write(from: buffer)
            let magnitude = Self.peakMagnitude(of: buffer)
            lock.lock()
            framesWrittenThisFile += AVAudioFramePosition(buffer.frameLength)
            totalFramesWritten += AVAudioFramePosition(buffer.frameLength)
            if magnitude > peakSampleMagnitude { peakSampleMagnitude = magnitude }
            lock.unlock()
        } catch {
            logWriteFailureOnce(error.localizedDescription)
        }
    }

    /// The largest absolute sample magnitude in one already-converted
    /// output buffer - realtime-safe (bounded by the buffer already in
    /// hand, no allocation), the same cost `normalizedMicLevel` in
    /// `MeetingRecorder.swift` already pays on the mic side for the same
    /// reason. `pcmOutputFormat` is always mono, so `int16ChannelData`'s
    /// single channel already holds every sample regardless of whether the
    /// format is marked interleaved. Widened to `Int32` before `abs` so
    /// `Int16.min` (-32768) never overflows the type it came from.
    private static func peakMagnitude(of buffer: AVAudioPCMBuffer) -> Int32 {
        guard let samples = buffer.int16ChannelData?[0] else { return 0 }
        var peak: Int32 = 0
        let frameCount = Int(buffer.frameLength)
        for index in 0..<frameCount {
            let magnitude = abs(Int32(samples[index]))
            if magnitude > peak { peak = magnitude }
        }
        return peak
    }

    // MARK: - Chunk rotation (D-2)

    /// Closes the file currently being written, without touching the tap
    /// or the aggregate device. This is one half of the D-2 fix: a chunk
    /// boundary used to tear down and rebuild the whole process tap (19
    /// times in a 3-minute meeting), and the guest's audio lane read
    /// exactly -91 dB - digital zero, not a quiet room - for 28.7s while
    /// Core Audio rebuilt it. Now a boundary is just this plus
    /// `openNextFile`: the tap and aggregate device are created once, in
    /// `start()`, and destroyed once, in `stop()`.
    ///
    /// Setting `audioFile` to `nil` drops this method's only strong
    /// reference to the previous `AVAudioFile`; its `deinit` closes the
    /// underlying file handle and finalizes the WAV header synchronously,
    /// so by the time this call returns the file on disk is already
    /// complete and its final byte size is stable - a caller (see
    /// `MeetingRecorder.finishChunk`) can stat and validate it immediately,
    /// with no wait and no race against a background flush.
    ///
    /// Any audio the IO callback converts after this call and before the
    /// matching `openNextFile` is not discarded - see `writeOrCarryOver`.
    @discardableResult
    func closeCurrentFile() throws -> AVAudioFramePosition {
        lock.lock()
        guard runningFlag else {
            lock.unlock()
            throw SystemAudioTapError.notRunning
        }
        let frames = framesWrittenThisFile
        audioFile = nil
        framesWrittenThisFile = 0
        lock.unlock()
        return frames
    }

    /// Opens `url` as the file subsequent IO cycles write to - the other
    /// half of the D-2 fix (see `closeCurrentFile`). Any buffers converted
    /// while no file was open are flushed into `url` first, in the order
    /// they arrived, before this returns - so a rotation, however it is
    /// timed, never loses a frame between the file it closes and the one
    /// it opens.
    func openNextFile(_ url: URL) throws {
        let file: AVAudioFile
        do {
            file = try AVAudioFile(
                forWriting: url,
                settings: Self.outputSettings,
                commonFormat: .pcmFormatInt16,
                interleaved: true
            )
        } catch {
            throw SystemAudioTapError.fileCreationFailed(error.localizedDescription)
        }

        lock.lock()
        guard runningFlag else {
            lock.unlock()
            throw SystemAudioTapError.notRunning
        }
        let carried = pendingCarryOver
        pendingCarryOver.removeAll()
        audioFile = file
        lock.unlock()

        // Flushed through the same counting path a live IO cycle would use,
        // so a buffer that arrived mid-rotation is indistinguishable, in
        // the file and in the counters, from one that arrived a moment
        // earlier or later.
        for buffer in carried {
            writeOrCarryOver(buffer)
        }
    }

    /// The IO callback fires many times a second; a failing disk write
    /// should not flood the log at that rate, so only the first is reported.
    private func logWriteFailureOnce(_ message: String) {
        lock.lock()
        let alreadyLogged = loggedWriteFailure
        loggedWriteFailure = true
        lock.unlock()
        guard !alreadyLogged else { return }
        DebugLogger.shared.log("write error: \(message)", source: "SystemAudioTap")
    }
}
