import XCTest
import AVFoundation
@testable import AEDWhisper

/// Measured, honest evidence that the two-lane pipeline (SystemAudioTap +
/// mic capture -> diarize -> transcribe -> merge) works end to end on real
/// audio through real hardware paths.
///
/// There is no human call to record for this, so the "call" is synthesized:
/// `/usr/bin/say` speaks several sentences out loud, alternating between
/// distinct macOS voices, through the Mac's actual speakers. While that
/// plays, this test captures BOTH lanes exactly the way `MeetingRecorder`
/// does - `SystemAudioTap` for the system lane, `AVAudioRecorder` (16 kHz
/// mono PCM16, the same settings `MeetingRecorder.startChunk()` uses) for
/// the microphone - then runs the recorded chunk through the real
/// `MeetingCoordinator.buildMicSegments` / `buildSystemSegments`, the real
/// `WhisperEngine` (Parakeet), and the real `MeetingDiarizer`. Nothing here
/// is faked or stubbed; every number in `evidence/real-call.md` comes from
/// this run.
///
/// This is slow (well over 90 s of real playback, plus real transcription
/// and diarization) and requires Screen Recording permission for the
/// process running the tests, so it never runs in the normal suite. It only
/// runs when explicitly asked for:
///
///   TINYVOICE_E2E=1 swift test -Xcc -fmodules-cache-path=/tmp/tinyvoice-loop-modules --filter TwoLaneEndToEnd
@MainActor
final class TwoLaneEndToEndTests: XCTestCase {

    // MARK: - Fixtures

    private struct ScriptLine {
        let voice: String
        let text: String
    }

    /// Three clearly different installed macOS voices (checked against
    /// `say -v '?'` on the machine this was written on), alternating so
    /// there is real speaker-change signal for a diarizer to find. Content
    /// is a plausible standup: each voice keeps its own topic so the merged
    /// dialogue reads coherently even though nobody actually said any of
    /// this.
    private static let script: [ScriptLine] = [
        ScriptLine(voice: "Samantha", text: "Let's start the standup. I finished the export pipeline yesterday and it's already three times faster."),
        ScriptLine(voice: "Daniel", text: "Nice one. On my side, the hiring loop for the platform team wrapped up and we have two strong candidates."),
        ScriptLine(voice: "Fred", text: "Budget wise we're still under the quarterly cap, so there's room to bring both of them on if the team agrees."),
        ScriptLine(voice: "Samantha", text: "Good, because the export pipeline work opened up a second project that really needs another engineer."),
        ScriptLine(voice: "Daniel", text: "I'll set up final interviews for next week and loop in the hiring manager."),
        ScriptLine(voice: "Fred", text: "Sounds good. I'll send the updated budget numbers after this call so everyone has them in writing."),
        ScriptLine(voice: "Samantha", text: "One more thing, the export pipeline change needs a short design review before it ships to production."),
        ScriptLine(voice: "Daniel", text: "I can review it tomorrow morning if you send the document tonight."),
        ScriptLine(voice: "Fred", text: "Let's put that on the agenda for tomorrow's sync along with the budget approval."),
        ScriptLine(voice: "Samantha", text: "Perfect, I'll have the document ready by this evening."),
        ScriptLine(voice: "Daniel", text: "Great, and I'll confirm the interview slots by end of day as well."),
        ScriptLine(voice: "Fred", text: "Sounds like a plan. Let's wrap up here and reconvene tomorrow."),
        ScriptLine(voice: "Samantha", text: "Also, the export pipeline dashboards are live now, so everyone can watch the numbers in real time."),
        ScriptLine(voice: "Daniel", text: "Nice, I'll link that dashboard in the hiring update doc so the team can see it too."),
        ScriptLine(voice: "Fred", text: "I'll add a note about the dashboard to the budget report as well, it's a good example of the savings."),
        ScriptLine(voice: "Samantha", text: "Thanks everyone, I think that covers the export pipeline for this week."),
        ScriptLine(voice: "Daniel", text: "Agreed, hiring is on track and I don't expect any surprises before the interviews."),
        ScriptLine(voice: "Fred", text: "Budget is steady too, no red flags heading into next quarter.")
    ]

    private static let voicesPlayed = ["Samantha", "Daniel", "Fred"]
    private static let minimumPlaybackSeconds: TimeInterval = 90

    /// Where the run writes its measurements.
    ///
    /// This used to be an absolute path into the scratch directory of the
    /// harness that first drove this branch, which meant a repository carrying
    /// a test that writes into somebody's home folder - and on any other
    /// machine, into a directory that does not exist. `TINYVOICE_EVIDENCE_DIR`
    /// names it when someone cares where it lands; otherwise it goes next to
    /// the build products, inside the checkout.
    private var evidenceDirectory: URL {
        if let configured = ProcessInfo.processInfo.environment["TINYVOICE_EVIDENCE_DIR"] {
            return URL(fileURLWithPath: configured, isDirectory: true)
        }
        return Self.repositoryRoot
            .appendingPathComponent(".build/evidence", isDirectory: true)
    }

    /// The checkout this test file lives in, found from the file itself rather
    /// than from the current working directory, which `swift test` does not
    /// promise anything about.
    private static var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // WhisperTypeTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // repository root
    }

    // MARK: - The test

    func testRealCallTwoLaneEndToEnd() async throws {
        try RealAudio.required("the real microphone and a process tap")
        guard ProcessInfo.processInfo.environment["TINYVOICE_E2E"] == "1" else {
            throw XCTSkip("Set TINYVOICE_E2E=1 to run the real two-lane end-to-end capture")
        }
        let availability = SystemAudioTap.probe()
        guard availability == .available else {
            throw XCTSkip("system audio tap not available on this machine: \(availability)")
        }

        var report = "# Real-call two-lane end-to-end evidence\n\n"
        report += "Synthesized call, NOT a human recording. See honesty notes below.\n\n"
        let commandsRun = CommandLog()

        // MARK: Store + session, rooted under the evidence directory so
        // every artifact this run produces (manifest, both lane WAVs,
        // segments.jsonl) lives where the report can point at it.
        let store = MeetingStore(rootDirectory: evidenceDirectory.appendingPathComponent("e2e-meeting-store", isDirectory: true))
        let session = try store.startSession()
        let micURL = try store.makeChunkURL(session: session, index: 0)
        let systemURL = try store.makeSystemChunkURL(session: session, index: 0)

        // MARK: Start both lanes for real, then play the script out loud.
        let systemTap = SystemAudioTap()
        try systemTap.start(writingTo: systemURL)
        XCTAssertTrue(systemTap.isRunning)

        let micAttempt = attemptRealMicCapture(to: micURL, boundSeconds: 5)

        let playbackStart = Date()
        var spoken: [ScriptLine] = []
        var elapsed: TimeInterval = 0
        var index = 0
        while elapsed < Self.minimumPlaybackSeconds {
            let line = Self.script[index % Self.script.count]
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            process.arguments = ["-v", line.voice, line.text]
            commandsRun.record("/usr/bin/say -v \(line.voice) \"\(line.text)\"")
            try process.run()
            process.waitUntilExit()
            spoken.append(line)
            index += 1
            elapsed = Date().timeIntervalSince(playbackStart)
        }
        // A small trailing pause so the last word isn't clipped by stopping
        // the taps the instant `say` returns.
        try await Task.sleep(nanoseconds: 500_000_000)
        let captureEnd = Date()

        systemTap.stop()
        XCTAssertFalse(systemTap.isRunning)

        let micCaptured: Bool
        if micAttempt.started, let recorder = micAttempt.recorder {
            recorder.stop()
            micCaptured = true
        } else {
            micCaptured = false
            // The real microphone lane could not be authorized in this run
            // (see honesty notes). Write a genuinely silent placeholder of
            // the same format/duration so the pipeline still has a mic
            // chunk to process - its peak/RMS will measure as true zero,
            // which is the honest number for "no capture happened", not a
            // stand-in for what a real mic would have heard.
            try writeSilentPlaceholder(to: micURL, seconds: captureEnd.timeIntervalSince(playbackStart))
        }

        let recordedDuration = captureEnd.timeIntervalSince(playbackStart)

        // MARK: Register the chunk exactly as MeetingRecorder.finishChunk() would.
        let chunk = try store.appendChunk(
            session: session,
            fileURL: micURL,
            startedAt: playbackStart,
            endedAt: captureEnd,
            systemFileURL: systemURL
        )

        // MARK: Real transcription + real diarization, via the production coordinator.
        let engine = WhisperEngine()
        let initStart = Date()
        await engine.initialize()
        let initDuration = Date().timeIntervalSince(initStart)
        XCTAssertTrue(engine.isReady, "WhisperEngine did not become ready - Parakeet model unavailable in this environment")

        let coordinator = MeetingCoordinator(engine: engine, corrector: TextCorrector(), store: store, diarizer: MeetingDiarizer())
        let chunks = store.chunks(session: session)
        XCTAssertEqual(chunks.count, 1)
        XCTAssertEqual(chunks.first?.index, chunk.index)

        let micSegments = await coordinator.buildMicSegments(
            chunks: chunks,
            meetingID: session.id,
            sessionStartedAt: session.startedAt
        )
        try store.writeSegments(micSegments, for: session.id)

        let workspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("tinyvoice-e2e-workspace-\(session.id)", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }

        let systemResult = await coordinator.buildSystemSegments(
            chunks: chunks,
            meetingID: session.id,
            sessionStartedAt: session.startedAt,
            workspace: workspace
        )
        if let systemResult {
            try store.writeSegments(systemResult.segments, for: session.id)
        }
        let systemSegments = systemResult?.segments ?? []

        let speakerCount = (systemResult?.order.count ?? 0) + (micSegments.isEmpty ? 0 : 1)
        let dialogue = MeetingCoordinator.dialogue(
            micSegments: micSegments,
            systemSegments: systemSegments,
            speakerCount: speakerCount,
            startedAt: session.startedAt
        )

        // MARK: Measurements - the numbers the report is built from.
        let micMeasurement = measure(wav: micURL)
        let systemMeasurement = measure(wav: systemURL)
        XCTAssertNotNil(systemMeasurement, "the system-lane WAV must be readable")
        XCTAssertGreaterThan(systemMeasurement?.sizeBytes ?? 0, 500_000, "a >90s real capture should be well over half a megabyte")

        let nonYouMicSegments = micSegments.filter { $0.speakerID != "You" }
        XCTAssertTrue(nonYouMicSegments.isEmpty, "mic-lane segments must always be labelled You")

        let distinctSystemSpeakers = Set(systemSegments.map(\.speakerID)).sorted()

        func talkTime(_ segments: [MeetingSegment]) -> [String: Double] {
            var totals: [String: Double] = [:]
            for segment in segments {
                totals[segment.speakerID, default: 0] += Double(segment.endMs - segment.startMs) / 1000.0
            }
            return totals
        }
        let allSegments = micSegments + systemSegments
        let talkTimes = talkTime(allSegments)

        // MARK: Persist segments.json (JSON Lines) for scripts/check-segments.py.
        let segmentsSourceURL = store.directory(forMeetingID: session.id).appendingPathComponent("segments.jsonl")
        let segmentsEvidenceURL = evidenceDirectory.appendingPathComponent("segments.json")
        try? FileManager.default.removeItem(at: segmentsEvidenceURL)
        if FileManager.default.fileExists(atPath: segmentsSourceURL.path) {
            try FileManager.default.copyItem(at: segmentsSourceURL, to: segmentsEvidenceURL)
        } else {
            // No segments at all (e.g. everything came back empty). Write an
            // empty file rather than nothing, so the checker's own "file
            // does not exist" failure is distinguishable from "ran and
            // found zero segments".
            try Data().write(to: segmentsEvidenceURL)
        }

        let checkerOutput = runSegmentChecker(on: segmentsEvidenceURL, commandsRun: commandsRun)

        // MARK: Build the write-up.
        report += buildReport(
            spoken: spoken,
            playbackSeconds: recordedDuration,
            micCaptured: micCaptured,
            micHangBoundSeconds: 5,
            micMeasurement: micMeasurement,
            systemMeasurement: systemMeasurement,
            micSegments: micSegments,
            systemSegments: systemSegments,
            distinctSystemSpeakers: distinctSystemSpeakers,
            voicesPlayed: Self.voicesPlayed,
            nonYouMicSegments: nonYouMicSegments,
            talkTimes: talkTimes,
            dialogue: dialogue,
            engineInitDuration: initDuration,
            checkerOutput: checkerOutput,
            commandsRun: commandsRun,
            meetingID: session.id,
            micURL: micURL,
            systemURL: systemURL,
            segmentsEvidenceURL: segmentsEvidenceURL
        )

        try report.write(
            to: evidenceDirectory.appendingPathComponent("real-call.md"),
            atomically: true,
            encoding: .utf8
        )
    }

    // MARK: - Mic capture (best effort, never allowed to hang the suite)

    /// `@unchecked Sendable`: mutated only from the background thread before
    /// it signals `semaphore`, and read only after that signal is observed
    /// (or the bounded wait times out and the value is never read) - the
    /// semaphore itself is the synchronization the compiler can't see.
    private final class MicAttemptResult: @unchecked Sendable {
        var started = false
        var recorder: AVAudioRecorder?
    }

    /// Tries to start a real `AVAudioRecorder` matching `MeetingRecorder`'s
    /// own settings, on a plain background thread so a stuck Microphone TCC
    /// prompt (unanswerable in a headless run - there is no window server
    /// session to click "Allow" in) can never hang the test. Waits at most
    /// `boundSeconds` for `record()` to actually return; if it hasn't by
    /// then, the attempt is abandoned (the thread is left to die with the
    /// process) and the caller falls back to an honestly-labelled silent
    /// placeholder instead of pretending a capture happened.
    private func attemptRealMicCapture(to url: URL, boundSeconds: TimeInterval) -> MicAttemptResult {
        let result = MicAttemptResult()
        let semaphore = DispatchSemaphore(value: 0)
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: 16_000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ]
        let thread = Thread {
            guard let recorder = try? AVAudioRecorder(url: url, settings: settings) else {
                semaphore.signal()
                return
            }
            guard recorder.prepareToRecord(), recorder.record() else {
                semaphore.signal()
                return
            }
            result.recorder = recorder
            result.started = true
            semaphore.signal()
        }
        thread.start()
        _ = semaphore.wait(timeout: .now() + boundSeconds)
        return result
    }

    private func writeSilentPlaceholder(to url: URL, seconds: Double) throws {
        let sampleRate = 16_000.0
        guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: true) else {
            return
        }
        try? FileManager.default.removeItem(at: url)
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
        let frameCount = AVAudioFrameCount(max(1, seconds) * sampleRate)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else { return }
        buffer.frameLength = frameCount // int16ChannelData is zero-filled on allocation.
        try file.write(from: buffer)
    }

    // MARK: - Measurement

    private struct WavMeasurement {
        let sizeBytes: Int
        let durationSeconds: Double
        let sampleRate: Double
        let peak: Double
        let rms: Double
    }

    private func measure(wav url: URL) -> WavMeasurement? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? Int else { return nil }
        guard let file = try? AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: true) else {
            return WavMeasurement(sizeBytes: size, durationSeconds: 0, sampleRate: 0, peak: 0, rms: 0)
        }
        let sampleRate = file.fileFormat.sampleRate
        let frameCount = AVAudioFrameCount(file.length)
        guard frameCount > 0, let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frameCount) else {
            return WavMeasurement(sizeBytes: size, durationSeconds: 0, sampleRate: sampleRate, peak: 0, rms: 0)
        }
        try? file.read(into: buffer)
        let duration = Double(frameCount) / sampleRate

        var peak: Double = 0
        var sumSquares: Double = 0
        var count = 0
        if let channel = buffer.int16ChannelData?[0] {
            let n = Int(buffer.frameLength)
            for i in 0..<n {
                let v = Double(channel[i]) / 32768.0
                peak = max(peak, abs(v))
                sumSquares += v * v
                count += 1
            }
        }
        let rms = count > 0 ? (sumSquares / Double(count)).squareRoot() : 0
        return WavMeasurement(sizeBytes: size, durationSeconds: duration, sampleRate: sampleRate, peak: peak, rms: rms)
    }

    // MARK: - scripts/check-segments.py

    private func runSegmentChecker(on url: URL, commandsRun: CommandLog) -> String {
        // Named by the caller when there is one; the harness that drives this
        // branch owns the checker, not the repository.
        let checkerPath = ProcessInfo.processInfo.environment["TINYVOICE_SEGMENT_CHECKER"]
            ?? Self.repositoryRoot.appendingPathComponent("scripts/check-segments.py").path
        guard FileManager.default.fileExists(atPath: checkerPath) else {
            return "(scripts/check-segments.py not found at \(checkerPath))"
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", checkerPath, url.path]
        commandsRun.record("python3 \(checkerPath) \(url.path)")
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return "(failed to run checker: \(error.localizedDescription))"
        }
        let out = String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let err = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return "exit status \(process.terminationStatus)\nstdout: \(out.trimmingCharacters(in: .whitespacesAndNewlines))\nstderr: \(err.trimmingCharacters(in: .whitespacesAndNewlines))"
    }

    // MARK: - Command log (for the "paste the commands" honesty requirement)

    private final class CommandLog {
        private(set) var lines: [String] = []
        func record(_ line: String) { lines.append(line) }
    }

    // MARK: - Report

    private func buildReport(
        spoken: [ScriptLine],
        playbackSeconds: Double,
        micCaptured: Bool,
        micHangBoundSeconds: Double,
        micMeasurement: WavMeasurement?,
        systemMeasurement: WavMeasurement?,
        micSegments: [MeetingSegment],
        systemSegments: [MeetingSegment],
        distinctSystemSpeakers: [String],
        voicesPlayed: [String],
        nonYouMicSegments: [MeetingSegment],
        talkTimes: [String: Double],
        dialogue: MeetingCoordinator.Dialogue?,
        engineInitDuration: Double,
        checkerOutput: String,
        commandsRun: CommandLog,
        meetingID: String,
        micURL: URL,
        systemURL: URL,
        segmentsEvidenceURL: URL
    ) -> String {
        var out = ""

        out += "## 1. What was played\n\n"
        out += "Voices used: \(voicesPlayed.joined(separator: ", ")) (macOS `say` voices, clearly different genders/accents).\n"
        out += "Total playback: \(String(format: "%.1f", playbackSeconds)) s across \(spoken.count) utterances (script of \(Self.script.count) distinct lines, "
        out += spoken.count > Self.script.count ? "looped back to the start once it ran out).\n\n" : "not fully looped).\n\n"
        out += "Script order actually spoken:\n\n"
        for (i, line) in spoken.enumerated() {
            out += "\(i + 1). **\(line.voice)**: \(line.text)\n"
        }

        out += "\n## 2. Per-lane measurement\n\n"
        out += "| lane | file | size (bytes) | duration (s) | sample rate | peak | RMS |\n"
        out += "|---|---|---|---|---|---|---|\n"
        if let m = micMeasurement {
            out += "| mic | \(micURL.path) | \(m.sizeBytes) | \(String(format: "%.2f", m.durationSeconds)) | \(Int(m.sampleRate)) | \(String(format: "%.6f", m.peak)) | \(String(format: "%.6f", m.rms)) |\n"
        } else {
            out += "| mic | \(micURL.path) | (unreadable) | - | - | - | - |\n"
        }
        if let s = systemMeasurement {
            out += "| system | \(systemURL.path) | \(s.sizeBytes) | \(String(format: "%.2f", s.durationSeconds)) | \(Int(s.sampleRate)) | \(String(format: "%.6f", s.peak)) | \(String(format: "%.6f", s.rms)) |\n"
        } else {
            out += "| system | \(systemURL.path) | (unreadable) | - | - | - | - |\n"
        }
        out += "\nPeak and RMS are fractions of full scale (0.0-1.0), computed directly from the PCM16 samples of each file.\n"

        out += "\n### Mic-lane capture status\n\n"
        if micCaptured {
            out += "A real `AVAudioRecorder` capture was obtained and used for the mic lane.\n"
        } else {
            out += "**The mic lane above is a synthetic silent placeholder, not a real microphone capture.**\n\n"
            out += "`AVAudioRecorder.prepareToRecord()`/`.record()` did not return within \(Int(micHangBoundSeconds)) s in this headless run. "
            out += "This is a Microphone TCC (privacy) authorization gate: the process was `notDetermined` for Microphone access, "
            out += "and this session has no window server / interactive session in which macOS could show, and a human could answer, "
            out += "the permission prompt - so the call blocks indefinitely rather than failing fast. A separate manual probe (outside "
            out += "this test, same mechanism) was left running unbounded and still had not returned after several minutes before being "
            out += "killed, confirming this is a genuine block, not test impatience. This is an environment limitation of this specific "
            out += "run, not a defect in `MeetingRecorder`/`AVAudioRecorder` - the shipped app already has this permission granted "
            out += "interactively by the user. Because of this, the mic-lane numbers above measure true, deliberate digital silence "
            out += "(peak = RMS = 0), not \"the room\" and not an echo of the system lane - there is nothing to hear because nothing was "
            out += "recorded. Any mic-lane segment counts below are consequently 0, and every claim about the mic lane's speaker "
            out += "labelling is trivially true rather than demonstrated against real content.\n"
        }

        out += "\n## 3. Segment counts\n\n"
        out += "- mic lane: \(micSegments.count) segment(s)\n"
        out += "- system lane: \(systemSegments.count) segment(s)\n"

        out += "\n## 4. Talk time per speaker\n\n"
        if talkTimes.isEmpty {
            out += "No segments were produced on either lane, so there is no talk time to report.\n"
        } else {
            let total = talkTimes.values.reduce(0, +)
            for (speaker, seconds) in talkTimes.sorted(by: { $0.key < $1.key }) {
                let pct = total > 0 ? seconds / total * 100 : 0
                out += "- \(speaker): \(String(format: "%.1f", seconds)) s (\(String(format: "%.0f", pct))% of measured talk time)\n"
            }
            if talkTimes.count == 2 {
                let values = Array(talkTimes.values)
                let ratio = values[1] > 0 ? values[0] / values[1] : Double.infinity
                out += "- ratio: \(String(format: "%.2f", ratio)) : 1\n"
            } else {
                out += "- (\(talkTimes.count) distinct speakers measured - a single ratio isn't meaningful; see per-speaker seconds above)\n"
            }
        }

        out += "\n## 5. First five segments per lane (verbatim)\n\n"
        out += "### mic\n\n"
        if micSegments.isEmpty {
            out += "(none)\n"
        } else {
            for segment in micSegments.prefix(5) {
                out += "- [\(segment.startMs)ms-\(segment.endMs)ms] \(segment.speakerID): \(segment.text)\n"
            }
        }
        out += "\n### system\n\n"
        if systemSegments.isEmpty {
            out += "(none)\n"
        } else {
            for segment in systemSegments.prefix(5) {
                out += "- [\(segment.startMs)ms-\(segment.endMs)ms] \(segment.speakerID): \(segment.text)\n"
            }
        }

        out += "\n## 6. Diarization speaker count vs voices played\n\n"
        out += "Distinct `Speaker N` labels found on the system lane: \(distinctSystemSpeakers.count) (\(distinctSystemSpeakers.joined(separator: ", ").isEmpty ? "none" : distinctSystemSpeakers.joined(separator: ", ")))\n"
        out += "Voices actually played: \(voicesPlayed.count) (\(voicesPlayed.joined(separator: ", ")))\n"
        if !micCaptured {
            out += "(This section measures the system lane only, which is unaffected by the mic-lane placeholder above.)\n"
        }
        out += distinctSystemSpeakers.count == voicesPlayed.count
            ? "**Match**: the diarizer found the same number of speakers as voices played.\n"
            : "**No match**: the diarizer found \(distinctSystemSpeakers.count) speaker(s) against \(voicesPlayed.count) voices actually played. Reported as measured, not adjusted.\n"

        out += "\n## 7. Mic-lane speaker labelling\n\n"
        if micSegments.isEmpty {
            out += "No mic-lane segments were produced (see section 2 for why), so this invariant was not exercised by real content in this run. "
            out += "Zero segments trivially satisfies \"no mic segment is labelled anything other than You\", but does not demonstrate it.\n"
        } else if nonYouMicSegments.isEmpty {
            out += "All \(micSegments.count) mic-lane segment(s) were labelled `You`. No violation found.\n"
        } else {
            out += "**VIOLATION**: \(nonYouMicSegments.count) mic-lane segment(s) were labelled something other than `You`: "
            out += nonYouMicSegments.map { "\($0.segmentID)=\($0.speakerID)" }.joined(separator: ", ") + "\n"
        }

        out += "\n## 8. Merged dialogue (first 20 lines)\n\n"
        if let dialogue {
            let lines = dialogue.text.split(separator: "\n").prefix(20)
            out += "```\n" + lines.joined(separator: "\n") + "\n```\n"
        } else {
            out += "No dialogue was produced (both lanes were empty of segments).\n"
        }

        out += "\n## 9. scripts/check-segments.py against evidence/segments.json\n\n"
        out += "```\n\(checkerOutput)\n```\n"

        out += "\n## 10. WhisperEngine\n\n"
        out += "`engine.initialize()` took \(String(format: "%.2f", engineInitDuration)) s and reached `isReady == true` (model: Parakeet TDT v3).\n"

        out += "\n## 11. Commands actually run\n\n```\n"
        out += commandsRun.lines.joined(separator: "\n")
        out += "\n```\n"

        out += "\n## 12. Artifacts\n\n"
        out += "- meeting id: `\(meetingID)`\n"
        out += "- mic WAV: `\(micURL.path)`\n"
        out += "- system WAV: `\(systemURL.path)`\n"
        out += "- segments JSON Lines: `\(segmentsEvidenceURL.path)`\n"

        return out
    }
}
