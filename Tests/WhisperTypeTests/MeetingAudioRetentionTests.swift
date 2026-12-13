import AppKit
import XCTest
@testable import AEDWhisper

/// 31 October, the owner: "гігієна за автоочищенням, з вижимкою ...
/// видаленням аудіозаписів через місяць, чи два, чи три. Додання
/// лаштування"; his pick, three months. The digest stays; only `audio/` of
/// a finished, transcribed meeting older than the setting goes, and it goes
/// to the Trash under the meeting's name.
final class MeetingAudioRetentionTests: XCTestCase {
    private let iso = ISO8601DateFormatter()
    private var now: Date { iso.date(from: "2026-10-31T00:00:00Z")! }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("retention-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private enum Digest { case segments, dialogueSummary, placeholder, none }

    @discardableResult
    private func makeMeeting(in store: MeetingStore, startedAt: String, finished: Bool, digest: Digest, chunks: Int = 2) throws -> MeetingSession {
        let started = iso.date(from: startedAt)!
        var session = try store.startSession(now: started)
        for index in 0..<chunks {
            let url = try store.makeChunkURL(session: session, index: index)
            try Data(repeating: 0, count: 4_096).write(to: url)
        }
        let directory = store.directory(for: session)
        switch digest {
        case .segments:
            try "{\"id\":\"s1\"}\n".write(to: directory.appendingPathComponent("segments.jsonl"), atomically: true, encoding: .utf8)
            try "Summary\n\n- one decision\n".write(to: directory.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
        case .dialogueSummary:
            try "Local model unavailable.\n\nDialogue\n\n[21:09:17] You: Привіт\n"
                .write(to: directory.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
        case .placeholder:
            try "No speech was transcribed.\n".write(to: directory.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
        case .none:
            break
        }
        if finished { session = try store.finish(session: session, now: started.addingTimeInterval(600)) }
        return session
    }

    /// A stand-in for the Trash: moves the folder into `bin` and records it.
    private func binRetire(_ bin: URL, log: inout [URL]) -> (URL) throws -> Void {
        var records = log
        let closure: (URL) throws -> Void = { url in
            try FileManager.default.moveItem(at: url, to: bin.appendingPathComponent(url.lastPathComponent))
            records.append(url)
        }
        log = records
        return closure
    }

    func testDefaultIsThreeMonthsAndTheChoicesRoundTrip() {
        let defaults = UserDefaults(suiteName: "MeetingAudioRetentionTests-\(UUID().uuidString)")!
        XCTAssertEqual(MeetingAudioRetentionSettings.months(defaults: defaults), 3)
        MeetingAudioRetentionSettings.setMonths(1, defaults: defaults)
        XCTAssertEqual(MeetingAudioRetentionSettings.months(defaults: defaults), 1)
        MeetingAudioRetentionSettings.setMonths(nil, defaults: defaults)
        XCTAssertNil(MeetingAudioRetentionSettings.months(defaults: defaults))
        XCTAssertEqual(MeetingAudioRetentionSettings.label(for: 1), "1 month")
        XCTAssertEqual(MeetingAudioRetentionSettings.label(for: 3), "3 months")
        XCTAssertEqual(MeetingAudioRetentionSettings.label(for: nil), "forever")
        XCTAssertEqual(MeetingAudioRetentionSettings.choices, [1, 2, 3])
    }

    func testTheCutoffIsWholeMonthsBack() {
        XCTAssertEqual(MeetingAudioRetention.cutoff(months: 3, now: now), iso.date(from: "2026-07-31T00:00:00Z"))
        // One month back from 31 October is the last day September has.
        XCTAssertEqual(MeetingAudioRetention.cutoff(months: 1, now: now), iso.date(from: "2026-09-30T00:00:00Z"))
    }

    func testAnOldFinishedMeetingLosesOnlyItsAudio() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let bin = root.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let store = MeetingStore(rootDirectory: root.appendingPathComponent("Meetings", isDirectory: true))
        let old = try makeMeeting(in: store, startedAt: "2026-06-15T10:00:00Z", finished: true, digest: .segments)
        var retired: [URL] = []

        let report = MeetingAudioRetention.sweep(store: store, months: 3, now: now) { url in
            try FileManager.default.moveItem(at: url, to: bin.appendingPathComponent(url.lastPathComponent))
            retired.append(url)
        }

        XCTAssertEqual(report.retired, [old.id])
        XCTAssertEqual(report.retiredBytes, 8_192)
        XCTAssertEqual(report.failed, [])
        XCTAssertEqual(retired.map(\.lastPathComponent), ["\(old.id)-audio"])
        let directory = store.directory(for: old)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("audio").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: bin.appendingPathComponent("\(old.id)-audio/0001.wav").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("segments.jsonl").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("summary.md").path))
        XCTAssertNotNil(store.session(forMeetingID: old.id), "the manifest is part of the digest")
        let marker = try JSONSerialization.jsonObject(with: Data(contentsOf: directory.appendingPathComponent("audio-retired.json"))) as? [String: Any]
        XCTAssertEqual(marker?["months"] as? Int, 3)
        XCTAssertEqual(marker?["bytes"] as? Int, 8_192)
        XCTAssertEqual(marker?["retiredAt"] as? String, "2026-10-31T00:00:00Z")
        XCTAssertEqual(report.summary, "3 months: retired 1 meetings, 0 MB to the Trash; kept 0 fresh, 0 unfinished, 0 without a transcript; 0 failed")
    }

    func testFreshUnfinishedAndUndigestedMeetingsKeepTheirAudio() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(rootDirectory: root)
        let fresh = try makeMeeting(in: store, startedAt: "2026-10-20T10:00:00Z", finished: true, digest: .segments)
        let unfinished = try makeMeeting(in: store, startedAt: "2026-06-01T10:00:00Z", finished: false, digest: .segments)
        let placeholder = try makeMeeting(in: store, startedAt: "2026-06-02T10:00:00Z", finished: true, digest: .placeholder)
        let bare = try makeMeeting(in: store, startedAt: "2026-06-03T10:00:00Z", finished: true, digest: .none)
        var calls = 0

        let report = MeetingAudioRetention.sweep(store: store, months: 3, now: now) { _ in calls += 1 }

        XCTAssertEqual(calls, 0)
        XCTAssertEqual(report.retired, [])
        XCTAssertEqual(report.fresh, 1)
        XCTAssertEqual(report.unfinished, [unfinished.id])
        XCTAssertEqual(Set(report.noDigest), [placeholder.id, bare.id])
        for session in [fresh, unfinished, placeholder, bare] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: store.directory(for: session).appendingPathComponent("audio/0001.wav").path), session.id)
        }
    }

    func testASummaryWithDialogueCountsAsADigest() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(rootDirectory: root)
        let old = try makeMeeting(in: store, startedAt: "2026-05-15T10:00:00Z", finished: true, digest: .dialogueSummary)
        var retired: [String] = []

        let report = MeetingAudioRetention.sweep(store: store, months: 3, now: now) { retired.append($0.lastPathComponent) }

        XCTAssertEqual(report.retired, [old.id])
        XCTAssertEqual(retired, ["\(old.id)-audio"])
    }

    func testAFailedTrashIsRetriedByTheNextSweep() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(rootDirectory: root)
        let old = try makeMeeting(in: store, startedAt: "2026-06-15T10:00:00Z", finished: true, digest: .segments)
        struct TrashRefused: Error {}

        let first = MeetingAudioRetention.sweep(store: store, months: 3, now: now) { _ in throw TrashRefused() }
        XCTAssertEqual(first.retired, [])
        XCTAssertEqual(first.failed.count, 1)
        let directory = store.directory(for: old)
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("\(old.id)-audio/0001.wav").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("audio-retired.json").path))

        var retired: [String] = []
        let second = MeetingAudioRetention.sweep(store: store, months: 3, now: now) { retired.append($0.lastPathComponent) }
        XCTAssertEqual(second.retired, [old.id])
        XCTAssertEqual(retired, ["\(old.id)-audio"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("audio-retired.json").path))
    }

    func testTheActiveMeetingIsNeverTouched() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(rootDirectory: root)
        let old = try makeMeeting(in: store, startedAt: "2026-06-15T10:00:00Z", finished: true, digest: .segments)
        var calls = 0
        let report = MeetingAudioRetention.sweep(store: store, months: 3, now: now, activeMeetingID: old.id) { _ in calls += 1 }
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(report.retired, [])
    }

    @MainActor
    func testTheMeetingTabOffersThreeMonthsAndForever() throws {
        let suiteName = "MeetingAudioRetentionTests.menu.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let appDelegate = AppDelegate()

        let item = appDelegate.meetingAudioRetentionMenuItem(defaults: defaults)
        XCTAssertEqual(item.title, "Keep recordings: 3 months")
        let titles = item.submenu?.items.map(\.title)
        XCTAssertEqual(titles, ["1 month", "2 months", "3 months", "Forever"])
        XCTAssertEqual(item.submenu?.items.map(\.state), [.off, .off, .on, .off])

        MeetingAudioRetentionSettings.setMonths(nil, defaults: defaults)
        let forever = appDelegate.meetingAudioRetentionMenuItem(defaults: defaults)
        XCTAssertEqual(forever.title, "Keep recordings: forever")
        XCTAssertEqual(forever.submenu?.items.map(\.state), [.off, .off, .off, .on])
    }
}
