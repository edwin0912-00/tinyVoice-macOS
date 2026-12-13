import AVFoundation
import XCTest
@testable import AEDWhisper

final class MeetingRecorderTests: XCTestCase {

    /// A side-effect-free read of the microphone's TCC status, mirroring
    /// `SystemAudioTap.probe()`'s own no-prompt check for Screen Recording -
    /// this never asks for permission, it only reports what has already
    /// been decided, so it is safe to call at the top of a test.
    private static var microphoneAvailable: Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    /// `stop()` on a recorder that was never started must be a safe no-op:
    /// no session, no crash, nothing to tear down. This path never touches
    /// `AVAudioRecorder`, so it is safe to run unconditionally.
    @MainActor
    func testStopOnNeverStartedRecorderIsSafe() {
        let recorder = MeetingRecorder(store: MeetingStore())
        XCTAssertFalse(recorder.isRecording)
        XCTAssertNil(recorder.session)
        XCTAssertNil(recorder.stop())
        XCTAssertFalse(recorder.isRecording)
    }

    /// The behavioural core of dual-lane capture: a chunk of mic audio and
    /// the matching chunk of system audio must cover the same wall-clock
    /// window and be distinctly named, both recorded.
    ///
    /// `MeetingRecorder.start()` itself is not exercised here:
    /// `AVAudioRecorder.record()` was confirmed (by hand, with a hard
    /// process-level timeout) to hang indefinitely in this sandboxed test
    /// environment - there is no audio session for it to attach to and
    /// nothing to answer whatever permission check it is waiting on. No
    /// test in this suite calls it. Instead this test drives the same two
    /// primitives `MeetingRecorder` composes - `MeetingStore`'s chunk
    /// bookkeeping and a real `SystemAudioTap` capture - to prove the
    /// pairing contract end to end wherever real capture is actually
    /// possible, and skips cleanly everywhere else.
    func testMicAndSystemChunksOfOneIndexShareAClockAndAreDistinctFiles() throws {
        try RealAudio.required("the real microphone")
        let availability = SystemAudioTap.probe()
        guard availability == .available else {
            throw XCTSkip("system audio tap not available on this machine: \(availability)")
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(rootDirectory: root)
        let session = try store.startSession()

        let index = store.nextChunkIndex(session: session)
        let micURL = try store.makeChunkURL(session: session, index: index)
        let systemURL = try store.makeSystemChunkURL(session: session, index: index)

        // A stand-in for the mic lane - real mic capture is the one thing
        // this test deliberately avoids (see the doc comment above). What
        // matters here is that both lanes of chunk `index` end up in the
        // manifest sharing one clock, which is independent of what wrote
        // either file.
        try Data(repeating: 0, count: 64).write(to: micURL)

        let startedAt = Date()
        let tap = SystemAudioTap()
        try tap.start(writingTo: systemURL)
        XCTAssertTrue(tap.isRunning)

        let expectation = expectation(description: "captured briefly")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { expectation.fulfill() }
        wait(for: [expectation], timeout: 3.0)

        tap.stop()
        let endedAt = Date()

        let chunk = try store.appendChunk(
            session: session,
            fileURL: micURL,
            startedAt: startedAt,
            endedAt: endedAt,
            systemFileURL: systemURL
        )

        // Same clock: one startedAt/endedAt pair covers both lanes of this chunk.
        XCTAssertEqual(chunk.startedAt, startedAt)
        XCTAssertEqual(chunk.endedAt, endedAt)

        // Distinct files, both actually on disk.
        XCTAssertNotEqual(chunk.fileName, chunk.systemFileName)
        let meetingDirectory = store.directory(for: session)
        XCTAssertTrue(FileManager.default.fileExists(atPath: meetingDirectory.appendingPathComponent(chunk.fileName).path))
        let systemFileName = try XCTUnwrap(chunk.systemFileName)
        let systemAttributes = try FileManager.default.attributesOfItem(atPath: meetingDirectory.appendingPathComponent(systemFileName).path)
        XCTAssertGreaterThan(systemAttributes[.size] as? Int ?? 0, 0)
    }

    /// The mic lane's live tap (`MeetingRecorder.startLiveMicTap`) is a
    /// second, independent `AVAudioEngine` reader of the same input device
    /// the per-chunk `AVAudioRecorder` also reads. Verified by hand (see
    /// the implementation report) that the two coexist on this machine
    /// without disturbing either one; this is the executable version of
    /// that same claim, using the real `MeetingRecorder.start()`/`stop()`
    /// for the first time in this suite now that both have been confirmed
    /// safe to call here (every other test in this file deliberately
    /// avoids them - see `testMicAndSystemChunksOfOneIndexShareAClockAndAreDistinctFiles`'s
    /// doc comment). Skips cleanly wherever microphone access is not
    /// already granted, exactly like the system-audio tests skip wherever
    /// Screen Recording is not granted.
    @MainActor
    func testLiveMicTapAlongsideRecorderProducesAValidUnaffectedChunkFile() throws {
        try RealAudio.required("the real microphone")
        guard Self.microphoneAvailable else {
            throw XCTSkip("microphone access not granted in this environment")
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(rootDirectory: root)
        let recorder = MeetingRecorder(store: store, systemTap: SystemAudioTap())

        // Authorisation is not the same as being able to open the device.
        // Measured 5 September: this host reports `.authorized` and yet
        // `AVAudioRecorder.record()` sat inside AudioToolbox for twelve
        // minutes (sampled: `AudioQueueStartWithFlags` ->
        // `MEDeviceStreamClient.AddRunningClient`). The product now gives up
        // after `MeetingRecorder.halTimeout`, and here that honest refusal
        // means the environment cannot host this test, not that the code is
        // wrong - so it skips, loudly, rather than failing or hanging.
        guard recorder.start() else {
            throw XCTSkip("the recorder could not open the microphone in this environment (Core Audio did not start within \(MeetingRecorder.halTimeout) s)")
        }

        let expectation = expectation(description: "recorded briefly with the live tap installed")
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { expectation.fulfill() }
        wait(for: [expectation], timeout: 5.0)

        // Proof the live tap actually delivered real samples while the
        // chunk recorder was also running - not just that a file exists
        // afterwards.
        let micSamplesDelivered = recorder.liveAudioSink.drainMic().count

        let session = try XCTUnwrap(recorder.stop())

        XCTAssertGreaterThan(micSamplesDelivered, 0, "the live mic tap must have delivered real samples while MeetingRecorder was recording")

        let chunks = store.chunks(session: session)
        let chunk = try XCTUnwrap(chunks.first)
        let chunkURL = store.directory(for: session).appendingPathComponent(chunk.fileName)

        // Same format `MeetingRecorder.startChunk()` has always asked for -
        // unaffected by the live tap running alongside it.
        let audioFile = try AVAudioFile(forReading: chunkURL)
        XCTAssertEqual(audioFile.fileFormat.sampleRate, 16_000, accuracy: 0.1)
        XCTAssertEqual(audioFile.fileFormat.channelCount, 1)

        let durationSeconds = Double(audioFile.length) / audioFile.fileFormat.sampleRate
        XCTAssertGreaterThan(durationSeconds, 0.5, "the chunk must hold real recorded audio spanning roughly the time the meeting actually ran, not a near-empty file")
    }

    // MARK: - ChunkBoundary wiring
    //
    // `MeetingRecorder.start()` cannot be exercised here (see the doc
    // comment on `testMicAndSystemChunksOfOneIndexShareAClockAndAreDistinctFiles`
    // above), so `pollChunkBoundary()` itself - the private method that
    // actually reads the mic tap's level and rotates a chunk early - is
    // never called by any test in this file. What follows instead proves
    // the two pieces that method is built from, each reachable with no
    // `AVAudioRecorder`, no session and no main-actor recorder instance at
    // all: `ChunkBoundaryGate` (safety property 3) and `mayRotateEarly`
    // (safety property 2), plus the level-normalization formula
    // (`normalizedMeetingLevel`/`normalizedMicLevel`) `pollChunkBoundary`
    // feeds through unchanged. That `pollChunkBoundary` itself wires these
    // together correctly is confirmed by reading it, not by a test - see
    // the implementation report.

    /// Safety property 3. A dead or disabled meter reports `0` on every
    /// buffer, forever; fed straight into `ChunkBoundary` that reads as one
    /// continuous silence run from the very first sample, which
    /// `ChunkBoundaryTests.testMutedMicStillCutsAndDoesNotStall` shows cuts
    /// almost immediately once the floor passes. `ChunkBoundaryGate` exists
    /// to stop exactly that: as long as nothing but `0` ever arrives, no
    /// decision may ever be produced, no matter how long the chunk runs.
    func testChunkBoundaryGateNeverDecidesOnAnAllZeroLevelSeries() {
        var boundary = ChunkBoundary(
            minimumChunkDuration: 1,
            targetChunkDuration: 3,
            maximumChunkDuration: 5,
            quietLevelThreshold: 0.1,
            minimumSilenceDuration: 0.5
        )
        var gate = ChunkBoundaryGate()

        for elapsed in stride(from: 0.0, through: 10.0, by: 0.25) {
            let decision = gate.record(level: 0, at: elapsed, into: &boundary)
            XCTAssertNil(decision, "a dead meter must never produce a cut, no matter how long it runs")
        }
        XCTAssertFalse(gate.hasObservedNonZeroLevel)
    }

    /// Safety property 3, the other half: once the meter has reported a
    /// real, non-zero level at least once, the gate steps out of the way
    /// entirely and `ChunkBoundary` decides exactly as it would if fed
    /// directly - proving the gate only ever suppresses a dead meter, it
    /// never permanently disables the feature once real audio shows up.
    func testChunkBoundaryGatePassesThroughOnceMeterComesAlive() {
        var boundary = ChunkBoundary(
            minimumChunkDuration: 1,
            targetChunkDuration: 3,
            maximumChunkDuration: 5,
            quietLevelThreshold: 0.1,
            minimumSilenceDuration: 0.5
        )
        var gate = ChunkBoundaryGate()

        // Dead for the first second - every one of these must be
        // suppressed, and the gate must say so.
        for elapsed in stride(from: 0.0, through: 0.75, by: 0.25) {
            XCTAssertNil(gate.record(level: 0, at: elapsed, into: &boundary))
        }
        XCTAssertFalse(gate.hasObservedNonZeroLevel)

        // The meter comes alive with real, loud speech, straight through
        // the floor.
        for elapsed in stride(from: 1.0, through: 1.5, by: 0.25) {
            XCTAssertNil(gate.record(level: 0.6, at: elapsed, into: &boundary))
        }
        XCTAssertTrue(gate.hasObservedNonZeroLevel)

        // A genuine pause after the floor still cuts, exactly as bare
        // `ChunkBoundary` would once fed directly.
        var decision: ChunkBoundary.Decision?
        for elapsed in stride(from: 1.75, through: 2.5, by: 0.25) {
            if let found = gate.record(level: 0.02, at: elapsed, into: &boundary) {
                decision = found
                break
            }
        }
        XCTAssertEqual(decision?.reason, .silence)
    }

    /// Safety property 2. `ChunkBoundary`'s own rules can legitimately
    /// produce a `cutAt` at or past the real ceiling (rule 2 keeps
    /// checking for silence past `targetChunkDuration`; its own internal
    /// ceiling sits at 45 s, past `MeetingRecorder.chunkDuration`'s 30 s) -
    /// `mayRotateEarly` is what refuses to act on any of those, so a
    /// decision arriving after the real ceiling has already fired changes
    /// nothing.
    func testMayRotateEarlyRefusesAnythingAtOrPastTheCeiling() {
        let wellBeforeCeiling = ChunkBoundary.Decision(cutAt: 12, reason: .silence)
        let justBeforeCeiling = ChunkBoundary.Decision(cutAt: 29.9, reason: .minCut)
        let exactlyAtCeiling = ChunkBoundary.Decision(cutAt: 30, reason: .minCut)
        let pastCeiling = ChunkBoundary.Decision(cutAt: 42, reason: .silence)

        XCTAssertTrue(mayRotateEarly(for: wellBeforeCeiling, ceiling: 30))
        XCTAssertTrue(mayRotateEarly(for: justBeforeCeiling, ceiling: 30))
        XCTAssertFalse(mayRotateEarly(for: exactlyAtCeiling, ceiling: 30), "at the ceiling is not earlier than the ceiling")
        XCTAssertFalse(mayRotateEarly(for: pastCeiling, ceiling: 30))
    }

    /// The scale `ChunkBoundary.quietLevelThreshold` is written against:
    /// the exact same `(power + 55) / 55` clamp `AudioRecorder.inputLevel()`
    /// already applies to `AVAudioRecorder.averagePower(forChannel:)`.
    /// Asserted here against the same literals so the two cannot silently
    /// drift apart - `AudioRecorder.swift` is read-only for this change,
    /// so this formula is necessarily a duplicate, not a shared call, and a
    /// duplicate is only as good as a test that keeps it honest.
    func testNormalizedMeetingLevelMatchesAudioRecordersOwnFormula() {
        XCTAssertEqual(normalizedMeetingLevel(fromPowerDB: -55), 0, accuracy: 0.0001)
        XCTAssertEqual(normalizedMeetingLevel(fromPowerDB: 0), 1, accuracy: 0.0001)
        XCTAssertEqual(normalizedMeetingLevel(fromPowerDB: -27.5), 0.5, accuracy: 0.0001)
        XCTAssertEqual(normalizedMeetingLevel(fromPowerDB: -100), 0, "clamped below zero exactly like AudioRecorder.inputLevel()")
        XCTAssertEqual(normalizedMeetingLevel(fromPowerDB: 20), 1, "clamped above one exactly like AudioRecorder.inputLevel()")
        XCTAssertEqual(normalizedMeetingLevel(fromPowerDB: .infinity), 0, "a non-finite power reads as silence, exactly like AudioRecorder.inputLevel()'s own guard")
    }

    /// The full buffer-to-level pipeline `pollChunkBoundary` actually
    /// relies on, exercised with synthetic `AVAudioPCMBuffer`s rather than
    /// a real microphone - true silence must normalize to exactly the
    /// floor of the scale above.
    func testNormalizedMicLevelOfSilentBufferIsZero() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
        buffer.frameLength = 480
        // Left zero-initialized by AVAudioPCMBuffer's own allocation - true silence.
        XCTAssertEqual(normalizedMicLevel(of: buffer), 0)
    }

    /// A full-scale constant signal (RMS 1.0, 0 dBFS) must normalize to
    /// exactly the ceiling of the scale above, the same clamp
    /// `AudioRecorder.inputLevel()` applies.
    func testNormalizedMicLevelOfFullScaleBufferIsOne() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
        buffer.frameLength = 480
        let samples = try XCTUnwrap(buffer.floatChannelData)[0]
        for index in 0..<480 { samples[index] = 1.0 }

        let level = try XCTUnwrap(normalizedMicLevel(of: buffer))
        XCTAssertEqual(level, 1.0, accuracy: 0.0001)
    }
}
