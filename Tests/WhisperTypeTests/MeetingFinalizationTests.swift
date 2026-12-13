import XCTest
@testable import AEDWhisper

@MainActor
final class MeetingFinalizationTests: XCTestCase {

    private actor Transcriber: MeetingTranscribing {
        var text = "a final line"
        var blocked = false
        private var waiter: CheckedContinuation<String, Never>?

        init(text: String = "a final line") {
            self.text = text
        }

        func block() { blocked = true }

        func release() {
            blocked = false
            waiter?.resume(returning: text)
            waiter = nil
        }

        func transcribeMeeting(audioURL: URL) async throws -> String {
            if blocked {
                return await withCheckedContinuation { waiter = $0 }
            }
            return text
        }
    }

    private struct Summarizer: MeetingSummarizing {
        var text = "summary"

        func ask(_ prompt: String, timeout: TimeInterval) async throws -> String {
            text
        }
    }

    private actor CapturingSummarizer: MeetingSummarizing {
        private(set) var prompts: [String] = []

        func ask(_ prompt: String, timeout: TimeInterval) async throws -> String {
            prompts.append(prompt)
            return "summary"
        }

        func firstPrompt() -> String? { prompts.first }
    }

    private actor HoldingSummarizer: MeetingSummarizing {
        struct FirstSummaryFailure: Error {}

        private(set) var prompts: [String] = []
        private let failFirst: Bool
        private var firstSummaryReleased = false
        private var firstSummaryWaiter: CheckedContinuation<Void, Never>?

        init(failFirst: Bool = true) {
            self.failFirst = failFirst
        }

        func ask(_ prompt: String, timeout: TimeInterval) async throws -> String {
            prompts.append(prompt)
            if prompts.count == 1, !firstSummaryReleased {
                await withCheckedContinuation { firstSummaryWaiter = $0 }
                if failFirst { throw FirstSummaryFailure() }
            }
            return "summary"
        }

        func promptCount() -> Int { prompts.count }

        func releaseFirstSummary() {
            firstSummaryReleased = true
            firstSummaryWaiter?.resume()
            firstSummaryWaiter = nil
        }
    }

    private struct FailingSummarizer: MeetingSummarizing {
        struct Failure: Error {}

        func ask(_ prompt: String, timeout: TimeInterval) async throws -> String {
            throw Failure()
        }
    }

    private struct SilentDiarizer: MeetingDiarizing {
        func turns(in audioURL: URL) async -> [MeetingDiarizer.Turn]? { nil }
    }

    private actor LaneErrorTranscriber: MeetingTranscribing {
        struct MicFailure: Error {}

        func transcribeMeeting(audioURL: URL) async throws -> String {
            if audioURL.lastPathComponent == "0001.wav" {
                throw MicFailure()
            }
            return "guest speech survived"
        }
    }

    private func makeStore() -> (MeetingStore, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("meeting-finalization-\(UUID().uuidString)", isDirectory: true)
        return (MeetingStore(rootDirectory: root), root)
    }

    private func makeSession(
        store: MeetingStore,
        startedAt start: Date = Date(timeIntervalSince1970: 1_700_000_000)
    ) throws -> (MeetingSession, MeetingChunk) {
        let session = try store.startSession(now: start)
        let url = try store.makeChunkURL(session: session, index: 0)
        try Data(repeating: 0, count: 64).write(to: url)
        let chunk = try store.appendChunk(
            session: session,
            fileURL: url,
            startedAt: start,
            endedAt: start.addingTimeInterval(2)
        )
        return (session, chunk)
    }

    private func waitUntilAsync(
        timeout: TimeInterval = 2,
        _ condition: @escaping () async -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !(await condition()), Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func writeSpeechWav(to url: URL) throws {
        let sampleRate = 16_000
        let samples = sampleRate
        let byteCount = samples * 2
        var data = Data("RIFF".utf8)
        data.append(contentsOf: withUnsafeBytes(of: UInt32(36 + byteCount).littleEndian, Array.init))
        data.append(contentsOf: Data("WAVEfmt ".utf8))
        data.append(contentsOf: withUnsafeBytes(of: UInt32(16).littleEndian, Array.init))
        data.append(contentsOf: withUnsafeBytes(of: UInt16(1).littleEndian, Array.init))
        data.append(contentsOf: withUnsafeBytes(of: UInt16(1).littleEndian, Array.init))
        data.append(contentsOf: withUnsafeBytes(of: UInt32(sampleRate).littleEndian, Array.init))
        data.append(contentsOf: withUnsafeBytes(of: UInt32(sampleRate * 2).littleEndian, Array.init))
        data.append(contentsOf: withUnsafeBytes(of: UInt16(2).littleEndian, Array.init))
        data.append(contentsOf: withUnsafeBytes(of: UInt16(16).littleEndian, Array.init))
        data.append(contentsOf: Data("data".utf8))
        data.append(contentsOf: withUnsafeBytes(of: UInt32(byteCount).littleEndian, Array.init))
        for index in 0..<samples {
            let sample = Int16((sin(Double(index) * 0.2) * 8_000).rounded()).littleEndian
            data.append(contentsOf: withUnsafeBytes(of: sample, Array.init))
        }
        try data.write(to: url)
    }

    private func waitUntil(
        timeout: TimeInterval = 2,
        _ condition: @escaping () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func testAbnormalStopHandlerFinalizesRetainedSessionAndNotifiesOnce() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let (session, chunk) = try makeSession(store: store)
        try store.appendTranscript(
            MeetingTranscript(
                chunkIndex: chunk.index,
                startedAt: chunk.startedAt,
                endedAt: chunk.endedAt,
                text: "already transcribed"
            ),
            session: session
        )
        let coordinator = MeetingCoordinator(
            engine: Transcriber(),
            corrector: Summarizer(),
            store: store,
            recognitionTimeout: 0.2,
            diarizationTimeout: 0.2,
            summaryTimeout: 0.2
        )
        var callbacks: [(String, String?)] = []
        coordinator.onFinalizationFinished = { callbacks.append(($0, $1)) }

        coordinator.handleCaptureStopped(session: session, reason: "next chunk failed")
        await waitUntil { !coordinator.isFinalizing && !callbacks.isEmpty }

        XCTAssertEqual(callbacks.count, 1)
        XCTAssertEqual(callbacks.first?.0, session.id)
        XCTAssertNil(callbacks.first?.1)
        XCTAssertFalse(coordinator.isFinalizing)
        XCTAssertFalse(store.transcript(for: session.id).isEmpty)
    }

    func testWriteFailureThenRetryIsIdempotentAndReportsTerminalError() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let (session, _) = try makeSession(store: store)
        let corruptPath = store.directory(forMeetingID: session.id)
            .appendingPathComponent("segments.jsonl")
        try FileManager.default.createDirectory(at: corruptPath, withIntermediateDirectories: true)

        let coordinator = MeetingCoordinator(
            engine: Transcriber(),
            corrector: Summarizer(),
            store: store,
            recognitionTimeout: 0.2,
            diarizationTimeout: 0.2,
            summaryTimeout: 0.2
        )
        var callbacks: [(String, String?)] = []
        coordinator.onFinalizationFinished = { callbacks.append(($0, $1)) }

        XCTAssertTrue(coordinator.reprocess(meetingID: session.id))
        await waitUntil { !coordinator.isFinalizing && !callbacks.isEmpty }
        XCTAssertEqual(callbacks.count, 1)
        XCTAssertNotNil(callbacks.first?.1)
        XCTAssertNotNil(coordinator.lastError)
        XCTAssertTrue(coordinator.canRetryFinalization)

        try FileManager.default.removeItem(at: corruptPath)
        XCTAssertTrue(coordinator.retryFinalization())
        await waitUntil(timeout: 3) { !coordinator.isFinalizing && callbacks.count == 2 }

        XCTAssertEqual(callbacks.count, 2)
        XCTAssertNil(callbacks.last?.1)
        let ids = store.transcript(for: session.id).map(\.segmentID)
        XCTAssertEqual(ids.count, Set(ids).count)
    }

    func testRetryIsRefusedWhileCaptureOrFinalizationIsActive() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let (session, _) = try makeSession(store: store)
        let transcriber = Transcriber()
        await transcriber.block()
        let coordinator = MeetingCoordinator(
            engine: transcriber,
            corrector: Summarizer(),
            store: store,
            recognitionTimeout: 0.02,
            diarizationTimeout: 0.02,
            summaryTimeout: 0.02
        )

        XCTAssertTrue(coordinator.reprocess(meetingID: session.id))
        XCTAssertFalse(coordinator.retryFinalization())
        XCTAssertTrue(coordinator.isFinalizing)
    }

    func testLateCompletionAfterTimeoutStaysFencedUntilOperationReturns() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let (session, _) = try makeSession(store: store)
        let transcriber = Transcriber()
        await transcriber.block()
        let coordinator = MeetingCoordinator(
            engine: transcriber,
            corrector: Summarizer(),
            store: store,
            recognitionTimeout: 0.02,
            diarizationTimeout: 0.02,
            summaryTimeout: 0.02
        )
        var callbacks: [(String, String?)] = []
        coordinator.onFinalizationFinished = { callbacks.append(($0, $1)) }

        XCTAssertTrue(coordinator.reprocess(meetingID: session.id))
        await waitUntil { coordinator.lastError != nil }
        XCTAssertTrue(coordinator.isFinalizing)
        XCTAssertTrue(callbacks.isEmpty)

        await transcriber.release()
        await waitUntil(timeout: 3) { !coordinator.isFinalizing && callbacks.count == 1 }
        XCTAssertEqual(callbacks.count, 1)
        XCTAssertNotNil(callbacks.first?.1)
    }

    func testCorruptSegmentEvidencePreventsSuccessAndRemainsReadable() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try store.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))
        let path = store.directory(forMeetingID: session.id).appendingPathComponent("segments.jsonl")
        try Data("{not-json}\n".utf8).write(to: path)

        let report = store.readSegmentsReport(for: session.id)
        XCTAssertTrue(report.isCorrupt)
        XCTAssertEqual(report.corruptLines, [Data("{not-json}".utf8)])
        XCTAssertEqual(store.readSegments(for: session.id), [])
    }

    func testMicSourceErrorDoesNotDiscardSpeechFromTheSystemLane() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let session = try store.startSession(now: start)
        let micURL = try store.makeChunkURL(session: session, index: 0)
        try Data(repeating: 0, count: 64).write(to: micURL)
        let systemURL = try store.makeSystemChunkURL(session: session, index: 0)
        try writeSpeechWav(to: systemURL)
        let chunk = try store.appendChunk(
            session: session,
            fileURL: micURL,
            startedAt: start,
            endedAt: start.addingTimeInterval(1),
            systemFileURL: systemURL
        )
        let coordinator = MeetingCoordinator(
            engine: LaneErrorTranscriber(),
            corrector: Summarizer(),
            store: store,
            diarizer: SilentDiarizer(),
            recognitionTimeout: 0.2,
            diarizationTimeout: 0.2,
            summaryTimeout: 0.2
        )
        var callbacks: [(String, String?)] = []
        coordinator.onFinalizationFinished = { callbacks.append(($0, $1)) }

        XCTAssertTrue(coordinator.finalizeRecovered(session: session, chunks: [chunk]))
        await waitUntil(timeout: 3) { !coordinator.isFinalizing && callbacks.count == 1 }

        XCTAssertNil(callbacks.first?.1)
        XCTAssertTrue(
            store.transcript(for: session.id).contains { $0.lane == .system && $0.text.contains("guest speech survived") }
        )
    }

    func testTerminalCallbackWaitsForQueuedChunksAndPersistence() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let (session, first) = try makeSession(store: store)
        let secondURL = try store.makeChunkURL(session: session, index: 1)
        try Data(repeating: 0, count: 64).write(to: secondURL)
        let second = try store.appendChunk(
            session: session,
            fileURL: secondURL,
            startedAt: session.startedAt.addingTimeInterval(2),
            endedAt: session.startedAt.addingTimeInterval(4)
        )
        let transcriber = Transcriber()
        await transcriber.block()
        let coordinator = MeetingCoordinator(
            engine: transcriber,
            corrector: Summarizer(),
            store: store,
            recognitionTimeout: 0.2,
            diarizationTimeout: 0.2,
            summaryTimeout: 0.2
        )
        var callbacks: [(String, String?)] = []
        coordinator.onFinalizationFinished = { callbacks.append(($0, $1)) }

        XCTAssertTrue(coordinator.finalizeRecovered(session: session, chunks: [first, second]))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(callbacks.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: store.directory(forMeetingID: session.id).appendingPathComponent("summary.md").path
        ))

        await transcriber.release()
        await waitUntil(timeout: 3) { callbacks.count == 1 && !coordinator.isFinalizing }
        XCTAssertNil(callbacks.first?.1)
        XCTAssertFalse(store.transcript(for: session.id).isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: store.directory(forMeetingID: session.id).appendingPathComponent("summary.md").path
        ))
    }

    func testSummaryModelFailureRetainsSegmentsButDoesNotReportSuccess() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let (session, _) = try makeSession(store: store)
        let coordinator = MeetingCoordinator(
            engine: Transcriber(),
            corrector: FailingSummarizer(),
            store: store,
            recognitionTimeout: 0.2,
            diarizationTimeout: 0.2,
            summaryTimeout: 0.2
        )
        var callbacks: [(String, String?)] = []
        coordinator.onFinalizationFinished = { callbacks.append(($0, $1)) }

        XCTAssertTrue(coordinator.reprocess(meetingID: session.id))
        await waitUntil(timeout: 3) { callbacks.count == 1 && !coordinator.isFinalizing }
        XCTAssertNotNil(callbacks.first?.1)
        XCTAssertFalse(store.transcript(for: session.id).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: store.directory(forMeetingID: session.id).appendingPathComponent("summary.md").path
        ))
    }

    func testFinalizationSummaryUsesPersistedEditedSegmentText() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let (session, chunk) = try makeSession(store: store)
        let persisted = MeetingSegment(
            segmentID: MeetingSegment.id(meetingID: session.id, lane: .mic, ordinal: 0),
            meetingID: session.id,
            speakerID: "You",
            profileID: nil,
            startMs: 0,
            endMs: 2_000,
            text: "recognizer original phrase",
            textEdited: "human edited phrase",
            language: "en",
            sttConfidence: nil,
            diarizationConfidence: nil,
            isPartial: false,
            lane: .mic,
            chunkIndex: chunk.index
        )
        try store.writeSegments([persisted], for: session.id)
        let summarizer = CapturingSummarizer()
        let coordinator = MeetingCoordinator(
            engine: Transcriber(text: "recognizer original phrase"),
            corrector: summarizer,
            store: store,
            diarizer: SilentDiarizer(),
            recognitionTimeout: 0.2,
            diarizationTimeout: 0.2,
            summaryTimeout: 0.2
        )
        var callbacks: [(String, String?)] = []
        coordinator.onFinalizationFinished = { callbacks.append(($0, $1)) }

        XCTAssertTrue(coordinator.reprocess(meetingID: session.id))
        await waitUntil(timeout: 3) { callbacks.count == 1 && !coordinator.isFinalizing }

        XCTAssertNil(callbacks.first?.1)
        let prompt = await summarizer.firstPrompt()
        XCTAssertTrue(prompt?.contains("human edited phrase") == true)
        XCTAssertFalse(prompt?.contains("recognizer original phrase") == true)
    }

    func testFailedHeldFirstRecoveryDoesNotSilentlyDiscardSecondMeeting() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let (firstSession, firstChunk) = try makeSession(store: store)
        let (secondSession, secondChunk) = try makeSession(
            store: store,
            startedAt: firstSession.startedAt.addingTimeInterval(60)
        )
        let summarizer = HoldingSummarizer()
        let coordinator = MeetingCoordinator(
            engine: Transcriber(),
            corrector: summarizer,
            store: store,
            diarizer: SilentDiarizer(),
            recognitionTimeout: 0.2,
            diarizationTimeout: 0.2,
            summaryTimeout: 0.2
        )
        var callbacks: [(String, String?)] = []
        coordinator.onFinalizationFinished = { callbacks.append(($0, $1)) }

        XCTAssertTrue(coordinator.finalizeRecovered(session: firstSession, chunks: [firstChunk]))
        await waitUntilAsync { await summarizer.promptCount() == 1 }
        XCTAssertFalse(coordinator.finalizeRecovered(session: secondSession, chunks: [secondChunk]))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: store.directory(forMeetingID: secondSession.id).appendingPathComponent("summary.md").path
        ))

        await summarizer.releaseFirstSummary()
        await waitUntil(timeout: 3) { callbacks.count == 1 && !coordinator.isFinalizing }
        XCTAssertEqual(callbacks.first?.0, firstSession.id)
        XCTAssertNotNil(callbacks.first?.1)

        XCTAssertTrue(coordinator.finalizeRecovered(session: secondSession, chunks: [secondChunk]))
        await waitUntil(timeout: 3) { callbacks.count == 2 && !coordinator.isFinalizing }
        XCTAssertEqual(callbacks.last?.0, secondSession.id)
        XCTAssertNil(callbacks.last?.1)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: store.directory(forMeetingID: secondSession.id).appendingPathComponent("summary.md").path
        ))
    }

    func testHeldFirstRecoveryCompletesBeforeSecondRecovery() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let (firstSession, firstChunk) = try makeSession(store: store)
        let (secondSession, secondChunk) = try makeSession(
            store: store,
            startedAt: firstSession.startedAt.addingTimeInterval(60)
        )
        let summarizer = HoldingSummarizer(failFirst: false)
        let coordinator = MeetingCoordinator(
            engine: Transcriber(),
            corrector: summarizer,
            store: store,
            diarizer: SilentDiarizer(),
            recognitionTimeout: 0.2,
            diarizationTimeout: 0.2,
            summaryTimeout: 0.2
        )
        var callbacks: [(String, String?)] = []
        coordinator.onFinalizationFinished = { callbacks.append(($0, $1)) }

        XCTAssertTrue(coordinator.finalizeRecovered(session: firstSession, chunks: [firstChunk]))
        await waitUntilAsync { await summarizer.promptCount() == 1 }
        XCTAssertFalse(coordinator.finalizeRecovered(session: secondSession, chunks: [secondChunk]))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: store.directory(forMeetingID: secondSession.id).appendingPathComponent("summary.md").path
        ))

        await summarizer.releaseFirstSummary()
        await waitUntil(timeout: 3) { callbacks.count == 1 && !coordinator.isFinalizing }
        XCTAssertEqual(callbacks.first?.0, firstSession.id)
        XCTAssertNil(callbacks.first?.1)

        XCTAssertTrue(coordinator.finalizeRecovered(session: secondSession, chunks: [secondChunk]))
        await waitUntil(timeout: 3) { callbacks.count == 2 && !coordinator.isFinalizing }
        XCTAssertEqual(callbacks.last?.0, secondSession.id)
        XCTAssertNil(callbacks.last?.1)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: store.directory(forMeetingID: firstSession.id).appendingPathComponent("summary.md").path
        ))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: store.directory(forMeetingID: secondSession.id).appendingPathComponent("summary.md").path
        ))
    }
}
