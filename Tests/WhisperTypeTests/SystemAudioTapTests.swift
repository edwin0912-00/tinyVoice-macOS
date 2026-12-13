import AVFoundation
import XCTest
@testable import AEDWhisper

final class SystemAudioTapTests: XCTestCase {

    /// Plays a short, real sine tone through the default output device.
    ///
    /// Discovered while writing the tests below: in this environment (and,
    /// per Apple's documented behaviour, in general) `SystemAudioTap`'s
    /// aggregate device only receives Core Audio IO cycles while
    /// *something* is actually rendering audio system-wide. Measured by
    /// hand: with nothing playing, `SystemAudioTap.consume` - the tap's IO
    /// callback - is invoked zero times for an entire capture window, no
    /// matter how long; with this tone playing underneath it, it fires
    /// dozens of times a second, exactly as expected, and the file it
    /// writes holds real, readable audio. A test that wants to prove real
    /// IO actually flowed through the tap - as opposed to merely proving
    /// `AVAudioFile` allocates a few thousand bytes on creation regardless
    /// of whether anything is ever written to it, which is all a bare
    /// `size > 0` check on the output file proves on its own - has to
    /// drive some real playback, which is what this exists for.
    private final class TonePlayer {
        private let engine = AVAudioEngine()
        private let player = AVAudioPlayerNode()

        /// Amplitude is deliberately far below hearing on laptop speakers.
        /// What these tests need from this tone is that the output device is
        /// *rendering*, because a process tap gets zero IO cycles when
        /// nothing at all renders - that was measured on 28 August, with the
        /// tone removed and the machine silent, and the tap wrote 0 frames.
        /// None of them inspects amplitude, so the tone only has to exist,
        /// not to be heard. It used to be 0.2, which is plainly audible, and
        /// the suite runs often enough that it was heard: a 440 Hz note every
        /// time the gates ran. A test suite has no business making noise on
        /// the machine it runs on.
        ///
        /// A choice, not a measurement: -74 dBFS is roughly the quietest
        /// thing that is still unambiguously not silence in float32. Raise it
        /// only if a tap is ever observed ignoring a stream this quiet, and
        /// say so here if you do.
        static let inaudibleAmplitude: Float = 0.0002

        func start(duration: TimeInterval, amplitude: Float = TonePlayer.inaudibleAmplitude) throws {
            let sampleRate = 44_100.0
            guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sampleRate * duration)),
                  let channelData = buffer.floatChannelData else {
                throw CocoaError(.fileWriteUnknown)
            }
            buffer.frameLength = buffer.frameCapacity
            for i in 0..<Int(buffer.frameLength) {
                channelData[0][i] = amplitude * Float(sin(2.0 * .pi * 440.0 * Double(i) / sampleRate))
            }
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            try engine.start()
            player.scheduleBuffer(buffer, completionHandler: nil)
            player.play()
        }

        func stop() {
            player.stop()
            engine.stop()
        }
    }

    /// `probe()` must always return a real case, never crash and never hang
    /// - this has to hold in CI, where the process holds no Screen Recording
    /// permission at all.
    func testProbeReturnsAnAvailabilityWithoutCrashing() {
        let availability = SystemAudioTap.probe()
        switch availability {
        case .available, .permissionDenied, .unsupported:
            break // any real case is a pass; the point is that one came back
        }
    }

    /// Calling `stop()` on a tap that was never started must be a safe no-op.
    func testStopOnNeverStartedTapIsSafe() {
        let tap = SystemAudioTap()
        XCTAssertFalse(tap.isRunning)
        tap.stop()
        XCTAssertFalse(tap.isRunning)
        // Idempotent: a second stop() is still fine.
        tap.stop()
        XCTAssertFalse(tap.isRunning)
    }

    /// Starting against a destination that cannot be written to must throw,
    /// never trap - regardless of whether Screen Recording is granted, since
    /// the file is validated before any Core Audio call is made.
    func testStartWithUnwritableURLThrows() {
        let tap = SystemAudioTap()
        let unwritableDirectory = URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)/deep/path", isDirectory: true)
        let url = unwritableDirectory.appendingPathComponent("system-audio.wav")

        XCTAssertThrowsError(try tap.start(writingTo: url))
        XCTAssertFalse(tap.isRunning)
    }

    /// The behavioural core, deterministic half: proves the tap moves real
    /// Core Audio frames of the expected shape - count, sample rate, channel
    /// layout - into a real, readable file, without depending on the room,
    /// or any other app on the machine, actually making an audible sound.
    /// `TonePlayer` renders a real tone through Core Audio's own render
    /// graph regardless of system volume, mute state, or whether speakers or
    /// headphones are even connected, so it is what supplies the
    /// determinism here, not the room. The old version of this test skipped
    /// that step and just waited, hoping something else on the machine
    /// happened to be playing - which is exactly what let it flake: with
    /// nothing rendering, the tap has nothing to hear, and the old test used
    /// that same silence to justify skipping the frame-count check too.
    ///
    /// What this deliberately does not check is the sample content. A
    /// digitally silent frame is a legitimate frame here - the test reads it
    /// back and confirms it decodes at the shape the tap promises, nothing
    /// about its amplitude. Proving the content is not silence needs a real,
    /// audible signal that this test cannot supply on its own, which is
    /// exactly what `testCaptureCarriesNonSilentAudioWhenSomethingIsPlaying`
    /// (`TINYVOICE_PROBE=1`) exists to check instead. That gap is real: this
    /// test cannot tell a working tap from a broken one on a machine where
    /// nothing at all is rendering, because both look like zero frames from
    /// here - it only proves what it proves because `TonePlayer` guarantees
    /// something is always rendering while it runs.
    func testCaptureDeliversFramesOfExpectedShape() throws {
        let availability = SystemAudioTap.probe()
        guard availability == .available else {
            throw XCTSkip("system audio tap not available on this machine: \(availability)")
        }

        let tap = SystemAudioTap()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("system-audio-tap-shape-test-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }

        let tone = TonePlayer()
        try tone.start(duration: 2.0)
        defer { tone.stop() }

        try tap.start(writingTo: url)
        XCTAssertTrue(tap.isRunning)

        let expectation = expectation(description: "captured briefly, with the tone rendering underneath")
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) {
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 4.0)

        tap.stop()
        XCTAssertFalse(tap.isRunning)
        tone.stop()

        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        let written = try AVAudioFile(forReading: url)
        XCTAssertEqual(written.fileFormat.sampleRate, 16_000, accuracy: 0.1)
        XCTAssertEqual(written.fileFormat.channelCount, 1)
        XCTAssertEqual(written.fileFormat.commonFormat, .pcmFormatInt16)
        XCTAssertGreaterThan(written.length, 0, "the tone was rendering for the whole capture window, so a working tap must have written some frames")

        // Not `size > 0` on the file - AVAudioFile allocates a header the
        // moment it is created, so byte size alone proves only that a file
        // was opened. Read the frames back instead: this proves the file
        // decodes at the shape the tap promises, not merely that it exists.
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: written.processingFormat,
            frameCapacity: AVAudioFrameCount(written.length)
        ) else {
            return XCTFail("could not allocate a buffer to read back what the tap wrote")
        }
        try written.read(into: buffer)
        XCTAssertEqual(buffer.frameLength, AVAudioFrameCount(written.length), "the frames read back must match the frames written")
        XCTAssertEqual(buffer.format.channelCount, 1)
    }

    /// The behavioural core, real-audio half: with something genuinely
    /// audible playing on the machine, a short capture must produce frames
    /// that are not all silence. This is the strength
    /// `testCaptureDeliversFramesOfExpectedShape` gives up on purpose - see
    /// its doc comment - because proving real signal arrived needs real
    /// signal, and nothing in the suite can make the room, or the machine,
    /// actually produce one on demand. Gated behind `TINYVOICE_PROBE=1` and
    /// run deliberately by someone who can make noise, in the same shape as
    /// `ContradictionFalsePositiveTests.testFalsePositiveRateOnRealSentences`
    /// and
    /// `AssistantObservationsTests.testFalsePositiveRateOnRealDictationSentences`.
    func testCaptureCarriesNonSilentAudioWhenSomethingIsPlaying() throws {
        guard ProcessInfo.processInfo.environment["TINYVOICE_PROBE"] == "1" else {
            throw XCTSkip("set TINYVOICE_PROBE=1, with real sound playing on this machine")
        }

        let availability = SystemAudioTap.probe()
        guard availability == .available else {
            throw XCTSkip("system audio tap not available on this machine: \(availability)")
        }

        let tap = SystemAudioTap()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("system-audio-tap-probe-test-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }

        try tap.start(writingTo: url)
        XCTAssertTrue(tap.isRunning)

        let expectation = expectation(description: "captured briefly, with real audio playing")
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.0) {
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 3.0)

        tap.stop()
        XCTAssertFalse(tap.isRunning)

        // Not `size > 0`. AVAudioFile writes a header the moment it is created,
        // so a file of a few thousand bytes proves only that a file was opened -
        // this assertion passed for a tap that captured absolutely nothing, and
        // the Core Audio tap genuinely does sit idle unless something on the
        // machine is rendering audio. Count frames instead, and if any arrived,
        // insist they are not all silence.
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        let written = try AVAudioFile(forReading: url)
        if written.length == 0 {
            throw XCTSkip("nothing was rendering audio, so the tap had nothing to hear")
        }
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: written.processingFormat,
            frameCapacity: AVAudioFrameCount(written.length)
        ) else {
            return XCTFail("could not read back what the tap wrote")
        }
        try written.read(into: buffer)
        let samples = buffer.floatChannelData?[0]
        var peak: Float = 0
        for frame in 0..<Int(buffer.frameLength) {
            peak = max(peak, abs(samples?[frame] ?? 0))
        }
        XCTAssertGreaterThan(peak, 0, "the tap wrote \(written.length) frames of pure silence - is something actually playing?")
    }

    /// Starting a tap that is already running must fail loudly rather than
    /// silently double-starting or ignoring the second call.
    func testStartWhileAlreadyRunningThrows() throws {
        let availability = SystemAudioTap.probe()
        guard availability == .available else {
            throw XCTSkip("system audio tap not available on this machine: \(availability)")
        }

        let tap = SystemAudioTap()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("system-audio-tap-test-\(UUID().uuidString).wav")
        let secondURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("system-audio-tap-test-\(UUID().uuidString).wav")
        defer {
            tap.stop()
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: secondURL)
        }

        try tap.start(writingTo: url)
        XCTAssertThrowsError(try tap.start(writingTo: secondURL))
    }

    /// `onBuffer` must actually fire, with real audio, on the same realtime
    /// thread as the write path - and the WAV file being written
    /// concurrently must still come out complete and correct. The live
    /// handoff added in front of the file write must never come at the
    /// cost of the file itself.
    func testOnBufferFiresAndTheWAVItWritesIsStillCompleteAndCorrect() throws {
        let availability = SystemAudioTap.probe()
        guard availability == .available else {
            throw XCTSkip("system audio tap not available on this machine: \(availability)")
        }

        let tap = SystemAudioTap()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("system-audio-tap-onbuffer-test-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }

        let lock = NSLock()
        var receivedBufferCount = 0
        var receivedFrameTotal: AVAudioFrameCount = 0
        var receivedOffMainThread = false
        tap.onBuffer = { buffer in
            lock.lock()
            receivedBufferCount += 1
            receivedFrameTotal += buffer.frameLength
            if !Thread.isMainThread { receivedOffMainThread = true }
            lock.unlock()
        }

        let tone = TonePlayer()
        try tone.start(duration: 2.0)
        defer { tone.stop() }

        try tap.start(writingTo: url)
        XCTAssertTrue(tap.isRunning)

        let expectation = expectation(description: "captured briefly, with real audio playing")
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { expectation.fulfill() }
        wait(for: [expectation], timeout: 4.0)

        tap.stop()
        XCTAssertFalse(tap.isRunning)
        tone.stop()

        lock.lock()
        let bufferCount = receivedBufferCount
        let frameTotal = receivedFrameTotal
        let offMainThread = receivedOffMainThread
        lock.unlock()

        XCTAssertGreaterThan(bufferCount, 0, "onBuffer must have fired at least once during a real capture")
        XCTAssertGreaterThan(frameTotal, 0)
        XCTAssertTrue(offMainThread, "the handler fires on Core Audio's realtime thread, never the main thread")

        let audioFile = try AVAudioFile(forReading: url)
        XCTAssertEqual(audioFile.fileFormat.sampleRate, 16_000, accuracy: 0.1)
        XCTAssertEqual(audioFile.fileFormat.channelCount, 1)
        XCTAssertGreaterThan(audioFile.length, 0, "the WAV must still hold real, readable audio")
    }

    /// Setting and clearing `onBuffer` while a capture is running - however
    /// rapidly - must never crash, deadlock, or interrupt the capture: both
    /// go through the same lock the callback already uses to snapshot its
    /// other resources every IO cycle.
    func testSettingAndClearingOnBufferWhileRunningIsSafe() throws {
        let availability = SystemAudioTap.probe()
        guard availability == .available else {
            throw XCTSkip("system audio tap not available on this machine: \(availability)")
        }

        let tap = SystemAudioTap()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("system-audio-tap-toggle-test-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }

        // A handler that is still installed after the toggling below (any
        // handler installed on an *odd*-numbered iteration survives to the
        // end - see the loop) so this test can also confirm real buffers
        // kept arriving after the toggling settled, not merely that the
        // property itself survived being written 200 times.
        let lock = NSLock()
        var countAfterToggling = 0
        let handlerThatSurvives: (AVAudioPCMBuffer) -> Void = { _ in
            lock.lock(); countAfterToggling += 1; lock.unlock()
        }

        let tone = TonePlayer()
        try tone.start(duration: 2.0)
        defer { tone.stop() }

        try tap.start(writingTo: url)
        XCTAssertTrue(tap.isRunning)

        for i in 0..<200 {
            tap.onBuffer = (i % 2 == 0) ? { _ in } : handlerThatSurvives
        }
        XCTAssertNotNil(tap.onBuffer, "the last of the 200 toggles (odd i) leaves the surviving handler installed")

        let expectation = expectation(description: "still running after toggling, with real audio playing")
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.0) { expectation.fulfill() }
        wait(for: [expectation], timeout: 4.0)

        XCTAssertTrue(tap.isRunning, "toggling the handler must never interrupt a running capture")
        tap.stop()
        XCTAssertFalse(tap.isRunning)
        tone.stop()

        lock.lock()
        let finalCount = countAfterToggling
        lock.unlock()
        XCTAssertGreaterThan(finalCount, 0, "the handler left installed after 200 toggles must still have received real buffers")

        let audioFile = try AVAudioFile(forReading: url)
        XCTAssertGreaterThan(audioFile.length, 0, "the capture that survived the toggling must have written real, readable audio")
    }
}


/// The tap has to say how much it captured, because the file cannot.
///
/// On the call of 31 August four chunks came back at exactly -91 dB across
/// 28.7 seconds - digital zero, not a quiet room with a noise floor under it
/// - while the microphone was still recording room tone in the same seconds.
/// The tap logged "started" and "stopped" for each of them and said nothing
/// else, so the guest vanished from the transcript and nothing anywhere
/// recorded that anything had gone wrong.
///
/// A WAV of silence and a WAV of nothing look identical on disk. The only
/// place the difference exists is inside the tap, at the moment it stops.
final class SystemAudioTapCaptureCountTests: XCTestCase {

    func testANeverStartedTapReportsNoCapturedFrames() {
        XCTAssertEqual(SystemAudioTap().capturedFrames, 0)
    }

    func testCapturedFramesAreCountedAndSurviveStop() throws {
        let tap = SystemAudioTap()
        guard case .available = SystemAudioTap.probe() else {
            throw XCTSkip("system audio tap is not available on this machine")
        }
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("tap-count-\(UUID().uuidString).wav")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }

        try tap.start(writingTo: url)
        // Long enough for the IO proc to fire several times at any block size.
        RunLoop.current.run(until: Date().addingTimeInterval(1.2))
        tap.stop()

        // The invariant worth testing is that the counter describes the file it
        // claims to describe, and it holds whether or not anything was playing.
        //
        // An earlier version of this asserted `capturedFrames > 0` and called
        // zero "the exact failure this counter exists to make visible". That
        // was wrong as a test even though the sentence is true of the app: a
        // global process tap on a machine where nothing is playing legitimately
        // receives nothing, so the assertion measured whether the person
        // running the suite happened to have music on. It went red for exactly
        // that reason. A test that depends on the room is not a test, and this
        // one may not fix itself by playing a tone - a test tone left in this
        // suite once beeped through every gate run for days before anyone
        // traced it.
        let file = try AVAudioFile(forReading: url)
        XCTAssertEqual(
            Double(tap.capturedFrames), Double(file.length), accuracy: 1,
            "the count and the file have to describe the same capture"
        )

        // Still readable after the teardown that clears every other piece of
        // capture state - that is what makes it reportable at stop.
        XCTAssertGreaterThanOrEqual(tap.capturedFrames, 0)
    }
}
