import XCTest
@testable import AEDWhisper

/// The real meetings already on this Mac, read through the new code.
/// A fixture proves the code is self-consistent; the meetings a person
/// actually recorded prove it did not break their history.
final class OldMeetingCompatibilityTests: XCTestCase {
    func testEveryOldMeetingOnDiskStillReads() throws {
        guard ProcessInfo.processInfo.environment["TINYVOICE_PROBE"] == "1" else {
            throw XCTSkip("set TINYVOICE_PROBE=1")
        }
        let store = MeetingStore()
        let ids = store.allMeetingIDs()
        guard !ids.isEmpty else { throw XCTSkip("no meetings on this machine") }
        print("OLD meetings on disk: \(ids.count)")

        var readable = 0
        for id in ids {
            // None of these may throw or trap on a pre-segments meeting.
            let segments = store.transcript(for: id)
            let prints = store.voicePrints(for: id)
            let session = store.session(forMeetingID: id)
            if session != nil { readable += 1 }
            print("OLD   \(id): segments=\(segments.count) prints=\(prints.count) manifest=\(session != nil)")
        }
        print("OLD readable manifests: \(readable)/\(ids.count)")
        XCTAssertEqual(readable, ids.count, "an old meeting stopped being readable")
    }
}
