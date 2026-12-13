import XCTest
@testable import AEDWhisper

/// A meeting line has to be cleaned the way a dictated line is.
///
/// It was not. Dictation ran Parakeet, then `TextCorrector.correct`, which is
/// the glossary and the correction ladder; a meeting ran Parakeet and wrote
/// the result straight to disk. Same recogniser, same microphone, same voice,
/// and visibly worse text - which is what the owner said on reading the first
/// real call back, and they were right about the cause before anyone looked.
@MainActor
final class MeetingTextPolishTests: XCTestCase {

    private struct StubEngine: MeetingTranscribing {
        let text: String
        func transcribeMeeting(audioURL: URL) async throws -> String { text }
    }

    private struct StubSummarizer: MeetingSummarizing {
        func ask(_ prompt: String, timeout: TimeInterval) async throws -> String { "" }
    }

    /// Records what it was asked to clean, so the test can prove the line
    /// actually went through rather than only that the output looks different.
    private final class SpyPolisher: MeetingTextPolishing, @unchecked Sendable {
        private(set) var seen: [String] = []
        var transform: (String) -> String = { $0 }
        func correct(_ text: String, language: String?) async -> String {
            seen.append(text)
            return transform(text)
        }
    }

    /// Hands back nothing, which a model stage can do.
    private struct EmptyPolisher: MeetingTextPolishing {
        func correct(_ text: String, language: String?) async -> String { "   " }
    }

    private func makeChunk(index: Int, in directory: URL, named name: String) throws -> MeetingChunk {
        let url = directory.appendingPathComponent(name)
        try Data([0x00]).write(to: url)
        return MeetingChunk(
            index: index,
            fileName: name,
            startedAt: Date(timeIntervalSince1970: 0),
            endedAt: Date(timeIntervalSince1970: 8),
            systemFileName: nil
        )
    }

    private func makeStore() throws -> (MeetingStore, URL) {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("meeting-polish-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return (MeetingStore(rootDirectory: root), root)
    }

    func testMicSegmentsGoThroughTheSameCleanupDictationUses() async throws {
        let (store, _) = try makeStore()
        let spy = SpyPolisher()
        spy.transform = { $0.replacingOccurrences(of: "паракіт", with: "Parakeet") }

        let coordinator = MeetingCoordinator(
            engine: StubEngine(text: "  ми говоримо про паракіт  "),
            corrector: StubSummarizer(),
            store: store,
            polisher: spy
        )

        let meetingID = "meeting-polish-mic"
        let directory = store.directory(forMeetingID: meetingID)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let chunk = try makeChunk(index: 0, in: directory, named: "0001.wav")

        let segments = await coordinator.buildMicSegments(
            chunks: [chunk], meetingID: meetingID, sessionStartedAt: Date(timeIntervalSince1970: 0)
        )

        XCTAssertEqual(spy.seen, ["ми говоримо про паракіт"], "the line has to reach the cleanup, trimmed")
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments.first?.text, "ми говоримо про Parakeet", "the cleaned line is what gets written")
    }

    /// A cleanup that returns nothing must not delete the line. A rough
    /// sentence in the transcript is worth more than a missing one.
    func testAnEmptyCleanupKeepsTheRecognisedLine() async throws {
        let (store, _) = try makeStore()
        let coordinator = MeetingCoordinator(
            engine: StubEngine(text: "це має лишитись"),
            corrector: StubSummarizer(),
            store: store,
            polisher: EmptyPolisher()
        )

        let meetingID = "meeting-polish-empty"
        let directory = store.directory(forMeetingID: meetingID)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let chunk = try makeChunk(index: 0, in: directory, named: "0001.wav")

        let segments = await coordinator.buildMicSegments(
            chunks: [chunk], meetingID: meetingID, sessionStartedAt: Date(timeIntervalSince1970: 0)
        )
        XCTAssertEqual(segments.first?.text, "це має лишитись")
    }

    /// The default wiring: `AppDelegate` passes one `TextCorrector` as the
    /// summariser, and that same object is the polisher unless one is named.
    /// This is what makes the fix reach the running app rather than only the
    /// tests, so it is asserted rather than assumed.
    func testTheSummariserIsUsedAsThePolisherWhenNoneIsGiven() async throws {
        let (store, _) = try makeStore()

        /// Conforms to both roles, exactly as `TextCorrector` does.
        final class Both: MeetingSummarizing, MeetingTextPolishing, @unchecked Sendable {
            private(set) var polished = false
            func ask(_ prompt: String, timeout: TimeInterval) async throws -> String { "" }
            func correct(_ text: String, language: String?) async -> String {
                polished = true
                return text.uppercased()
            }
        }

        let both = Both()
        let coordinator = MeetingCoordinator(
            engine: StubEngine(text: "hello"), corrector: both, store: store
        )

        let meetingID = "meeting-polish-default"
        let directory = store.directory(forMeetingID: meetingID)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let chunk = try makeChunk(index: 0, in: directory, named: "0001.wav")

        let segments = await coordinator.buildMicSegments(
            chunks: [chunk], meetingID: meetingID, sessionStartedAt: Date(timeIntervalSince1970: 0)
        )
        XCTAssertTrue(both.polished, "the summariser doubles as the polisher, and nothing wired it")
        XCTAssertEqual(segments.first?.text, "HELLO")
    }
}
