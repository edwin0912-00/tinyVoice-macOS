import XCTest
@testable import AEDWhisper

/// Retained takes are what make "transcribe that one again" possible.
///
/// Deleting audio the moment a paste succeeded meant the one case the user
/// actually hits — the transcript came back wrong, so it counted as a success —
/// had nothing left to re-run.
final class RecordingRetentionTests: XCTestCase {

    private var directory: URL!
    private var defaults: UserDefaults!
    private var store: RecordingStore!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("recordings-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defaults = UserDefaults(suiteName: "whispertype.tests.\(UUID().uuidString)")
        store = RecordingStore(directory: directory, defaults: defaults)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    @discardableResult
    private func makeTake(_ name: String, minutesAgo: Double) throws -> URL {
        let url = directory.appendingPathComponent("\(name).wav")
        try Data(repeating: 0, count: 128).write(to: url)
        let date = Date().addingTimeInterval(-minutesAgo * 60)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        return url
    }

    func testSuccessKeepsTheAudioForAnotherAttempt() throws {
        let url = try makeTake("take", minutesAgo: 0)
        store.markSucceeded(url)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(store.lastRecordingURL?.lastPathComponent, "take.wav")
    }

    func testLastRecordingIsTheNewestOne() throws {
        try makeTake("older", minutesAgo: 30)
        try makeTake("newest", minutesAgo: 1)
        try makeTake("oldest", minutesAgo: 120)
        XCTAssertEqual(store.lastRecordingURL?.lastPathComponent, "newest.wav")
    }

    func testRetentionIsBounded() throws {
        for index in 0..<14 {
            try makeTake("take-\(index)", minutesAgo: Double(14 - index))
        }
        store.pruneRecent(keepLast: 10)
        XCTAssertEqual(store.recordingsByNewestFirst().count, 10)
        // The newest survive, the oldest go.
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent("take-13.wav").path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent("take-0.wav").path))
    }

    func testPruningNeverDropsTheFailedTake() throws {
        let failed = try makeTake("failed-long-ago", minutesAgo: 999)
        for index in 0..<12 {
            try makeTake("take-\(index)", minutesAgo: Double(12 - index))
        }
        store.markFailed(failed)
        store.pruneRecent(keepLast: 5)
        XCTAssertTrue(FileManager.default.fileExists(atPath: failed.path))
        XCTAssertEqual(store.lastFailedRecordingURL?.lastPathComponent, "failed-long-ago.wav")
    }

    func testDiscardRemovesTheFileAndClearsTheSlot() throws {
        let url = try makeTake("junk", minutesAgo: 0)
        store.markFailed(url)
        store.discard(url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertNil(store.lastFailedRecordingURL)
    }
}
