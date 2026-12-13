import XCTest
@testable import AEDWhisper

/// Launch recovery hands a meeting to `finalizeRecoveredAndWait` and must
/// get an answer for every meeting, including one whose only chunk cannot
/// be transcribed at all. It used to wait for `segments.jsonl` to appear -
/// which such a meeting never writes - so nine dead meetings on 7 September
/// each cost the full patience, eleven minutes with the status icon busy.
@MainActor
final class MeetingCoordinatorRecoveryFinishTests: XCTestCase {

    private final class RefusingTranscriber: MeetingTranscribing {
        func transcribeMeeting(audioURL: URL) async throws -> String {
            throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "no speech"])
        }
    }

    private final class InstantSummarizer: MeetingSummarizing {
        func ask(_ prompt: String, timeout: TimeInterval) async throws -> String { "summary" }
    }

    func testAMeetingWhoseOnlyChunkFailsStillComesBackAsFinished() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("recovery-finish-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(rootDirectory: root)

        let started = Date()
        let session = try store.startSession(now: started)
        let chunkURL = try store.makeChunkURL(session: session, index: 0)
        // Not a WAV at all - the recogniser refuses it, the way a silent
        // or truncated chunk is refused on a real launch.
        try Data(repeating: 0, count: 64).write(to: chunkURL)
        _ = try store.appendChunk(
            session: session,
            fileURL: chunkURL,
            startedAt: started,
            endedAt: started.addingTimeInterval(2),
            systemFileURL: nil
        )

        let coordinator = MeetingCoordinator(
            engine: RefusingTranscriber(), corrector: InstantSummarizer(), store: store
        )
        let chunks = store.chunks(session: session)

        // The wait must end on its own; a hang here is exactly the launch
        // loop stuck behind a dead meeting.
        let waiter = Task { await coordinator.finalizeRecoveredAndWait(session: session, chunks: chunks) }
        let watchdog = Task { try await Task.sleep(nanoseconds: 15_000_000_000); waiter.cancel() }
        let result = await waiter.value
        watchdog.cancel()

        XCTAssertEqual(result.meetingID, session.id)
        XCTAssertTrue(result.accepted, "an idle coordinator accepts a recovered meeting")
        let transcript = store.directory(for: session).appendingPathComponent("segments.jsonl")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: transcript.path),
            "no transcript was written - exactly the file the old loop waited five minutes for"
        )
    }
}
