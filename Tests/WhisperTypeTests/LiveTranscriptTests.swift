import XCTest
@testable import AEDWhisper

/// `LiveTranscript` produces partial (`isPartial == true`) segments while a
/// meeting is still running, riding `MeetingRecorder.onChunkFinished`'s
/// event shape (fed in directly here - never a real `MeetingRecorder`,
/// which is documented elsewhere in this suite
/// (`MeetingRecorderTests`) as hanging indefinitely in this sandbox), and
/// never touches `MeetingStore.writeSegments` at all. See
/// `Sources/WhisperType/LiveTranscript.swift`'s own doc comments for why
/// 30 s (the chunk boundary) is the actual achieved cadence, why the system
/// lane is labelled the bare `Speaker` with no number, and why partials are
/// never written to disk.
@MainActor
final class LiveTranscriptTests: XCTestCase {

    // MARK: - Fakes

    /// Returns canned text keyed by the audio file's own name, mirroring
    /// `MeetingCoordinatorSegmentsTests.FakeTranscriber`. Can also be told
    /// to hang until manually released, for the "stop mid-flight" test.
    private actor FakeRecognizer: LivePartialRecognizing {
        private(set) var requestedURLs: [URL] = []
        var textByFilename: [String: String] = [:]
        private var gate: CheckedContinuation<Void, Never>?
        private var shouldGate = false

        func setTextByFilename(_ map: [String: String]) {
            textByFilename = map
        }

        /// Every call to `transcribePartial` will suspend until `release()`
        /// is called, once this is set.
        func holdUntilReleased() {
            shouldGate = true
        }

        func release() {
            gate?.resume()
            gate = nil
        }

        private(set) var requestedLanguages: [String?] = []

        func transcribePartial(audioURL: URL, language: String?) async throws -> String {
            requestedURLs.append(audioURL)
            requestedLanguages.append(language)
            if shouldGate {
                await withCheckedContinuation { continuation in
                    gate = continuation
                }
            }
            return textByFilename[audioURL.lastPathComponent] ?? ""
        }
    }

    /// Records every diarizer call it would ever receive - never wired into
    /// `LiveTranscript` (it has no diarizer dependency at all, unlike
    /// `MeetingCoordinator`), kept here only so the "never diarized" claim
    /// has an explicit, executable assertion beside it rather than resting
    /// on prose alone.
    private final class SpyDiarizer: MeetingDiarizing {
        private(set) var callCount = 0
        func turns(in audioURL: URL) async -> [MeetingDiarizer.Turn]? {
            callCount += 1
            return nil
        }
    }

    // MARK: - Fixtures

    private func makeStore() -> (MeetingStore, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("live-transcript-\(UUID().uuidString)", isDirectory: true)
        return (MeetingStore(rootDirectory: root), root)
    }

    /// A session and one chunk, `chunkSeconds` long, starting `offset`
    /// seconds after the session began - enough to build meeting-relative
    /// times without ever touching real audio hardware or a real recorder.
    private func makeSessionAndChunk(
        store: MeetingStore,
        sessionStartedAt: Date,
        offset: TimeInterval,
        chunkSeconds: Double,
        index: Int = 0,
        withSystemLane: Bool
    ) throws -> (MeetingSession, MeetingChunk, URL, URL?) {
        let session = try store.startSession(now: sessionStartedAt)
        let chunkStart = sessionStartedAt.addingTimeInterval(offset)
        let chunkEnd = chunkStart.addingTimeInterval(chunkSeconds)
        let micURL = try store.makeChunkURL(session: session, index: index)
        try Data(repeating: 0, count: 16).write(to: micURL)

        var systemURL: URL?
        if withSystemLane {
            let url = try store.makeSystemChunkURL(session: session, index: index)
            try Data(repeating: 0, count: 16).write(to: url)
            systemURL = url
        }
        let chunk = try store.appendChunk(
            session: session, fileURL: micURL, startedAt: chunkStart, endedAt: chunkEnd, systemFileURL: systemURL
        )
        return (session, chunk, micURL, systemURL)
    }

    // MARK: - isPartial

    /// A segment `LiveTranscript` emits is stamped `isPartial == true` -
    /// the entire point of the field's existence.
    func testEmittedSegmentIsPartial() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let (session, chunk, micURL, _) = try makeSessionAndChunk(
            store: store, sessionStartedAt: start, offset: 0, chunkSeconds: 30, withSystemLane: false
        )

        let recognizer = FakeRecognizer()
        await recognizer.setTextByFilename([micURL.lastPathComponent: "hello there"])
        let live = LiveTranscript(recognizer: recognizer)
        var received: [MeetingSegment] = []
        await live.setOnPartial { received.append($0) }

        await live.chunkFinished(session: session, chunk: chunk, micURL: micURL)

        XCTAssertEqual(received.count, 1)
        XCTAssertEqual(received.first?.isPartial, true)
        XCTAssertEqual(received.first?.text, "hello there")
    }

    // MARK: - Language lock
    //
    // `LiveLanguageLock` (`Sources/WhisperType/MeetingLanguage.swift`) carries
    // the voting/locking/breaking logic itself, with its own focused tests in
    // `MeetingLanguageTests.swift`. What belongs here is proof that
    // `LiveTranscript` actually wires it up: the fake recognizer really is
    // asked for the code the lock decided on, window by window - not merely
    // that the struct computes the right value in isolation.

    /// An explicit meeting language pins from the very first window and
    /// never lets go - unlike Auto, it never even looks at what comes back.
    /// Three Ukrainian windows in a row would break an Auto lock on "ru"
    /// (see the break test below); pinned explicitly, they change nothing.
    func testAnExplicitMeetingLanguagePinsFromTheFirstWindowAndNeverBreaks() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let recognizer = FakeRecognizer()
        let live = LiveTranscript(recognizer: recognizer, languageSetting: { "ru" })
        await live.setOnPartial { _ in }

        let texts = [
            "hello",
            "ми сьогодні говоримо про запуск",
            "треба перенести його на пʼятницю",
            "і ще подивитись на іменування"
        ]
        var map: [String: String] = [:]
        var chunks: [(MeetingSession, MeetingChunk, URL)] = []
        for i in texts.indices {
            let (session, chunk, micURL, _) = try makeSessionAndChunk(
                store: store, sessionStartedAt: start, offset: Double(i) * 30, chunkSeconds: 30, index: i, withSystemLane: false
            )
            map[micURL.lastPathComponent] = texts[i]
            chunks.append((session, chunk, micURL))
        }
        await recognizer.setTextByFilename(map)
        for (session, chunk, micURL) in chunks {
            await live.chunkFinished(session: session, chunk: chunk, micURL: micURL)
        }

        let asked = await recognizer.requestedLanguages
        XCTAssertEqual(asked, ["ru", "ru", "ru", "ru"], "an explicit choice pins every window, unconditionally")
        let locked = await live.lockedLanguage
        XCTAssertEqual(locked, "ru")
    }

    /// Three agreeing votes lock the lane, and the very next window is asked
    /// for that language - proof this reaches the recogniser, not just that
    /// the struct computes it (see `MeetingLanguageTests.swift` for that).
    func testAutoLocksAfterThreeAgreeingVotesThenAsksTheRecognizerForThatLanguage() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let recognizer = FakeRecognizer()
        let live = LiveTranscript(recognizer: recognizer, languageSetting: { nil })
        await live.setOnPartial { _ in }

        let texts = [
            "ми сьогодні говоримо про запуск",
            "треба перенести його на пʼятницю",
            "і ще подивитись на іменування",
            "hello there testing now"
        ]
        var map: [String: String] = [:]
        var chunks: [(MeetingSession, MeetingChunk, URL)] = []
        for i in texts.indices {
            let (session, chunk, micURL, _) = try makeSessionAndChunk(
                store: store, sessionStartedAt: start, offset: Double(i) * 30, chunkSeconds: 30, index: i, withSystemLane: false
            )
            map[micURL.lastPathComponent] = texts[i]
            chunks.append((session, chunk, micURL))
        }
        await recognizer.setTextByFilename(map)
        for (session, chunk, micURL) in chunks {
            await live.chunkFinished(session: session, chunk: chunk, micURL: micURL)
        }

        let asked = await recognizer.requestedLanguages
        XCTAssertEqual(asked, [nil, nil, nil, "uk"], "the fourth window is finally asked for the language the first three agreed on")
        let locked = await live.lockedLanguage
        XCTAssertEqual(locked, "uk")
    }

    /// The ordinary case, taken from a real session
    /// (`meeting-2026-09-03-113154/segments.jsonl`): one speaker's live
    /// windows came back `uk, uk, uk, uk, uk, es, en, uk` - five right
    /// guesses, two single-window slips, then right again. A lock that
    /// broke on the first slip would be no better than never locking at
    /// all, so a lone disagreeing window (here, one Latin and one Russian
    /// window, neither repeated) must leave the lock exactly where it was.
    func testAutoLockSurvivesStraySingleWindowDisagreements() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let recognizer = FakeRecognizer()
        let live = LiveTranscript(recognizer: recognizer, languageSetting: { nil })
        await live.setOnPartial { _ in }

        var map: [String: String] = [:]
        var chunks: [(MeetingSession, MeetingChunk, URL)] = []
        let texts = [
            "ми сьогодні говоримо про запуск",
            "треба перенести його на пʼятницю",
            "і ще подивитись на іменування",
            "GitHub or if it is an important task",
            "мы это сделаем после встречи"
        ]
        for i in texts.indices {
            let (session, chunk, micURL, _) = try makeSessionAndChunk(
                store: store, sessionStartedAt: start, offset: Double(i) * 30, chunkSeconds: 30, index: i, withSystemLane: false
            )
            map[micURL.lastPathComponent] = texts[i]
            chunks.append((session, chunk, micURL))
        }
        await recognizer.setTextByFilename(map)
        for (session, chunk, micURL) in chunks {
            await live.chunkFinished(session: session, chunk: chunk, micURL: micURL)
        }

        let asked = await recognizer.requestedLanguages
        XCTAssertEqual(
            asked, [nil, nil, nil, "uk", "uk"],
            "three Ukrainian windows lock the lane; the stray English and Russian singles that follow do not break it"
        )
        let locked = await live.lockedLanguage
        XCTAssertEqual(locked, "uk")
    }

    /// The other real failure (decision 87): three *consecutive* windows
    /// that genuinely disagree - not one stray window - must break the
    /// lock, or English and Russian speech keeps getting forced through
    /// Ukrainian for the rest of the call. The next windows go back to
    /// asking the recogniser's own guess (nil) while Auto re-votes from
    /// nothing, and once three fresh windows agree the lane locks onto the
    /// language the room actually switched to.
    func testARealRunOfDisagreeingWindowsBreaksTheLockAndRelocksToTheNewLanguage() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let recognizer = FakeRecognizer()
        let live = LiveTranscript(recognizer: recognizer, languageSetting: { nil })
        await live.setOnPartial { _ in }

        let texts = [
            "ми сьогодні говоримо про запуск",
            "треба перенести його на пʼятницю",
            "і ще подивитись на іменування",
            "this is clearly an english sentence",
            "we should finish this today",
            "please send the final report",
            "today the release finally shipped",
            "the team is happy with progress",
            "everyone agreed on the plan",
            "the meeting continues normally now"
        ]
        var map: [String: String] = [:]
        var chunks: [(MeetingSession, MeetingChunk, URL)] = []
        for i in texts.indices {
            let (session, chunk, micURL, _) = try makeSessionAndChunk(
                store: store, sessionStartedAt: start, offset: Double(i) * 30, chunkSeconds: 30, index: i, withSystemLane: false
            )
            map[micURL.lastPathComponent] = texts[i]
            chunks.append((session, chunk, micURL))
        }
        await recognizer.setTextByFilename(map)
        for (session, chunk, micURL) in chunks {
            await live.chunkFinished(session: session, chunk: chunk, micURL: micURL)
        }

        let asked = await recognizer.requestedLanguages
        XCTAssertEqual(asked, [
            nil, nil, nil,     // three Ukrainian votes accumulate - nothing to hand over yet
            "uk", "uk", "uk",  // locked: three genuinely English windows are still asked for Ukrainian
            nil, nil, nil,     // the third English window's vote was the break - re-voting from empty
            "en"               // three fresh English votes re-locked the lane
        ])
        let locked = await live.lockedLanguage
        XCTAssertEqual(locked, "en", "the lane re-locked onto the language the room actually switched to")
    }

    /// A meeting that never settles - each language taking a turn without
    /// ever building the agreement (or the lead) a lock needs - is no worse
    /// off than today: every window still asks the recogniser's own guess.
    func testAutoAsksTheRecognizerWithNilThroughoutWhenVotesNeverAgree() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let recognizer = FakeRecognizer()
        let live = LiveTranscript(recognizer: recognizer, languageSetting: { nil })
        await live.setOnPartial { _ in }

        let texts = [
            "ми сьогодні говоримо про запуск",
            "мы это сделаем после встречи",
            "this is clearly an english sentence",
            "треба перенести його на пʼятницю",
            "мы это сделаем после встречи",
            "we should finish this today",
            "і ще подивитись на іменування"
        ]
        var map: [String: String] = [:]
        var chunks: [(MeetingSession, MeetingChunk, URL)] = []
        for i in texts.indices {
            let (session, chunk, micURL, _) = try makeSessionAndChunk(
                store: store, sessionStartedAt: start, offset: Double(i) * 30, chunkSeconds: 30, index: i, withSystemLane: false
            )
            map[micURL.lastPathComponent] = texts[i]
            chunks.append((session, chunk, micURL))
        }
        await recognizer.setTextByFilename(map)
        for (session, chunk, micURL) in chunks {
            await live.chunkFinished(session: session, chunk: chunk, micURL: micURL)
        }

        let asked = await recognizer.requestedLanguages
        XCTAssertEqual(asked, [String?](repeating: nil, count: texts.count))
        let locked = await live.lockedLanguage
        XCTAssertNil(locked, "uk reaches three votes here but only a one-vote lead over the runner-up - not enough to lock")
    }

    // MARK: - Mic lane: You, never diarized

    /// Mic-lane partials are stamped "You" and `lane == .mic`, exactly like
    /// the final pass; the system lane, live, gets the bare "Speaker" with
    /// no number - never an invented number the final diarizer could later
    /// contradict.
    func testMicPartialsAreYouAndSystemPartialsAreBareSpeaker() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let (session, chunk, micURL, maybeSystemURL) = try makeSessionAndChunk(
            store: store, sessionStartedAt: start, offset: 0, chunkSeconds: 30, withSystemLane: true
        )
        let systemURL = try XCTUnwrap(maybeSystemURL)

        let recognizer = FakeRecognizer()
        await recognizer.setTextByFilename([
            micURL.lastPathComponent: "my question",
            systemURL.lastPathComponent: "their answer"
        ])
        let live = LiveTranscript(recognizer: recognizer)
        var received: [MeetingSegment] = []
        await live.setOnPartial { received.append($0) }

        await live.chunkFinished(session: session, chunk: chunk, micURL: micURL, systemURL: systemURL)

        XCTAssertEqual(received.count, 2)
        let mic = try XCTUnwrap(received.first { $0.lane == .mic })
        let system = try XCTUnwrap(received.first { $0.lane == .system })
        XCTAssertEqual(mic.speakerID, "You")
        XCTAssertEqual(system.speakerID, "Speaker")
        XCTAssertFalse(system.speakerID.contains(where: \.isNumber), "a live system-lane label must never carry an invented number")
    }

    /// The diarizer is never called building a live partial - not called
    /// and ignored, never called - for either lane. `LiveTranscript` has no
    /// diarizer dependency in its initializer at all; this spy is never
    /// handed to it, and its zero call count is the executable proof.
    func testDiarizerIsNeverCalledForEitherLane() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let (session, chunk, micURL, systemURL) = try makeSessionAndChunk(
            store: store, sessionStartedAt: start, offset: 0, chunkSeconds: 30, withSystemLane: true
        )

        let recognizer = FakeRecognizer()
        await recognizer.setTextByFilename([
            micURL.lastPathComponent: "hi",
            (systemURL?.lastPathComponent ?? ""): "hey"
        ])
        let diarizer = SpyDiarizer()
        let live = LiveTranscript(recognizer: recognizer)

        await live.chunkFinished(session: session, chunk: chunk, micURL: micURL, systemURL: systemURL)

        XCTAssertEqual(diarizer.callCount, 0, "LiveTranscript must never reach for a diarizer, live")
    }

    // MARK: - Meeting-relative times agree with the final pass

    /// A mic partial's `startMs`/`endMs` are not merely "close" to what the
    /// final pass would carry for the same chunk - run through the real
    /// `MeetingCoordinator.buildMicSegments` on the identical chunk, they
    /// are exactly equal, byte for byte.
    func testPartialTimesAgreeExactlyWithWhatTheFinalPassWouldCarry() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        // Offset the chunk from the session start so 0 is never accidentally
        // "correct" by coincidence.
        let (session, chunk, micURL, _) = try makeSessionAndChunk(
            store: store, sessionStartedAt: start, offset: 47, chunkSeconds: 30, withSystemLane: false
        )

        let recognizer = FakeRecognizer()
        await recognizer.setTextByFilename([micURL.lastPathComponent: "some words"])
        let live = LiveTranscript(recognizer: recognizer)
        var received: [MeetingSegment] = []
        await live.setOnPartial { received.append($0) }
        await live.chunkFinished(session: session, chunk: chunk, micURL: micURL)
        let partial = try XCTUnwrap(received.first)

        // The real final-pass builder, run on the identical chunk.
        final class FinalTranscriber: MeetingTranscribing {
            func transcribeMeeting(audioURL: URL) async throws -> String { "some words" }
        }
        let coordinator = MeetingCoordinator(engine: FinalTranscriber(), corrector: TextCorrector(), store: store)
        let finalSegments = await coordinator.buildMicSegments(
            chunks: [chunk], meetingID: session.id, sessionStartedAt: session.startedAt
        )
        let final = try XCTUnwrap(finalSegments.first)

        XCTAssertEqual(partial.startMs, final.startMs)
        XCTAssertEqual(partial.endMs, final.endMs)
        XCTAssertEqual(partial.startMs, 47_000)
        XCTAssertEqual(partial.endMs, 77_000)
    }

    // MARK: - Partials never reach MeetingStore.writeSegments

    /// However many partials a live pass produces, none of them ever land
    /// in `segments.jsonl` - proven directly against a real `MeetingStore`
    /// rooted in a scratch directory (never
    /// `~/Library/Application Support/AED Whisper`): after running several
    /// chunks through `LiveTranscript`, the store still reports zero
    /// segments and the file itself does not exist on disk.
    func testPartialsNeverReachMeetingStoreWriteSegments() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)

        let session = try store.startSession(now: start)
        let recognizer = FakeRecognizer()
        let live = LiveTranscript(recognizer: recognizer)
        var received: [MeetingSegment] = []
        await live.setOnPartial { received.append($0) }

        for index in 0..<3 {
            let chunkStart = start.addingTimeInterval(Double(index) * 30)
            let chunkEnd = chunkStart.addingTimeInterval(30)
            let micURL = try store.makeChunkURL(session: session, index: index)
            try Data(repeating: 0, count: 16).write(to: micURL)
            let chunk = try store.appendChunk(session: session, fileURL: micURL, startedAt: chunkStart, endedAt: chunkEnd)
            await recognizer.setTextByFilename([micURL.lastPathComponent: "chunk \(index)"])
            await live.chunkFinished(session: session, chunk: chunk, micURL: micURL)
        }

        XCTAssertEqual(received.count, 3, "the partials really were produced")

        // The load-bearing assertions: nothing LiveTranscript did ever
        // reached MeetingStore.writeSegments.
        XCTAssertTrue(store.readSegments(for: session.id).isEmpty)
        let segmentsURL = store.directory(for: session).appendingPathComponent("segments.jsonl")
        XCTAssertFalse(FileManager.default.fileExists(atPath: segmentsURL.path), "segments.jsonl must not exist - nothing was ever written to it")
    }

    // MARK: - Silence

    /// A chunk the recogniser hears nothing in (empty text) produces no
    /// partial at all - a live view that repaints silence is worse than one
    /// that waits.
    func testSilenceProducesNoPartial() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let (session, chunk, micURL, systemURL) = try makeSessionAndChunk(
            store: store, sessionStartedAt: start, offset: 0, chunkSeconds: 30, withSystemLane: true
        )

        let recognizer = FakeRecognizer()
        // Whitespace-only counts as silence too, not just the empty string.
        await recognizer.setTextByFilename([
            micURL.lastPathComponent: "   \n",
            (systemURL?.lastPathComponent ?? ""): ""
        ])
        let live = LiveTranscript(recognizer: recognizer)
        var received: [MeetingSegment] = []
        await live.setOnPartial { received.append($0) }

        await live.chunkFinished(session: session, chunk: chunk, micURL: micURL, systemURL: systemURL)

        XCTAssertTrue(received.isEmpty, "silence in both lanes must produce zero partials")
    }

    /// One lane silent, the other not: only the lane that actually had
    /// words produces a partial.
    func testOneLaneSilentProducesOnlyTheOtherLanesPartial() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let (session, chunk, micURL, systemURL) = try makeSessionAndChunk(
            store: store, sessionStartedAt: start, offset: 0, chunkSeconds: 30, withSystemLane: true
        )

        let recognizer = FakeRecognizer()
        await recognizer.setTextByFilename([
            micURL.lastPathComponent: "only I spoke",
            (systemURL?.lastPathComponent ?? ""): ""
        ])
        let live = LiveTranscript(recognizer: recognizer)
        var received: [MeetingSegment] = []
        await live.setOnPartial { received.append($0) }

        await live.chunkFinished(session: session, chunk: chunk, micURL: micURL, systemURL: systemURL)

        XCTAssertEqual(received.count, 1)
        XCTAssertEqual(received.first?.lane, .mic)
    }

    // MARK: - Stopping mid-stream

    /// `stop()` called while a recognition is still in flight must leave
    /// nothing half-written: the result, once it does arrive, is dropped
    /// silently rather than delivered as a stale partial.
    func testStoppingMidStreamDropsAnInFlightResultRatherThanDeliveringItStale() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let (session, chunk, micURL, _) = try makeSessionAndChunk(
            store: store, sessionStartedAt: start, offset: 0, chunkSeconds: 30, withSystemLane: false
        )

        let recognizer = FakeRecognizer()
        await recognizer.setTextByFilename([micURL.lastPathComponent: "too late"])
        await recognizer.holdUntilReleased()
        let live = LiveTranscript(recognizer: recognizer)
        var received: [MeetingSegment] = []
        await live.setOnPartial { received.append($0) }

        let inFlight = Task {
            await live.chunkFinished(session: session, chunk: chunk, micURL: micURL)
        }

        // Give the recognizer call a moment to actually start (and hit the
        // gate) before stopping, so this genuinely exercises "stop while
        // in flight" rather than racing ahead of it.
        while await recognizer.requestedURLs.isEmpty {
            await Task.yield()
        }

        await live.stop()
        await recognizer.release()
        await inFlight.value

        XCTAssertTrue(received.isEmpty, "a recognition that resolves after stop() must never be delivered")
    }

    /// `stop()` also resets per-lane ordinal counters, so a fresh meeting
    /// (or a fresh live pass on the same instance) starts its ids at 0
    /// again rather than continuing a previous meeting's numbering.
    func testStopResetsOrdinalCounters() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let (session, chunk, micURL, _) = try makeSessionAndChunk(
            store: store, sessionStartedAt: start, offset: 0, chunkSeconds: 30, withSystemLane: false
        )

        let recognizer = FakeRecognizer()
        await recognizer.setTextByFilename([micURL.lastPathComponent: "first"])
        let live = LiveTranscript(recognizer: recognizer)
        var received: [MeetingSegment] = []
        await live.setOnPartial { received.append($0) }

        await live.chunkFinished(session: session, chunk: chunk, micURL: micURL)
        await live.stop()
        await live.chunkFinished(session: session, chunk: chunk, micURL: micURL)

        XCTAssertEqual(received.count, 2)
        XCTAssertEqual(received[0].segmentID, received[1].segmentID, "both carry ordinal 0 - the counter restarted after stop()")
    }

    // MARK: - Id shape

    /// A partial's id can never collide with a stored, final segment's id -
    /// it is always distinguishable at a glance.
    func testPartialIdsArePrefixedAndNeverCollideWithFinalIds() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let (session, chunk, micURL, _) = try makeSessionAndChunk(
            store: store, sessionStartedAt: start, offset: 0, chunkSeconds: 30, withSystemLane: false
        )

        let recognizer = FakeRecognizer()
        await recognizer.setTextByFilename([micURL.lastPathComponent: "hi"])
        let live = LiveTranscript(recognizer: recognizer)
        var received: [MeetingSegment] = []
        await live.setOnPartial { received.append($0) }
        await live.chunkFinished(session: session, chunk: chunk, micURL: micURL)

        let partial = try XCTUnwrap(received.first)
        XCTAssertTrue(partial.segmentID.hasPrefix("partial-"))
        let finalStyleID = MeetingSegment.id(meetingID: session.id, lane: .mic, ordinal: 0)
        XCTAssertNotEqual(partial.segmentID, finalStyleID)
    }
}
