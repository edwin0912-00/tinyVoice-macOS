import XCTest
@testable import AEDWhisper

final class RecordingStartGateTests: XCTestCase {
    func testReleaseDuringCleanWindowCancelsPendingStart() {
        var gate = RecordingStartGate()
        let token = gate.begin()

        XCTAssertNotNil(token)
        XCTAssertTrue(gate.isPending)
        XCTAssertEqual(gate.release(), .cancelPending)
        XCTAssertFalse(gate.isPending)
        XCTAssertFalse(gate.startIfPending(token!))
    }

    func testReleaseAfterRecorderStartsRequestsStop() {
        var gate = RecordingStartGate()
        let token = gate.begin()!

        XCTAssertTrue(gate.startIfPending(token))
        XCTAssertEqual(gate.release(), .stopRecording)
        XCTAssertEqual(gate.release(), .none)
    }

    func testDuplicateBeginIsIgnoredUntilCurrentSequenceEnds() {
        var gate = RecordingStartGate()

        XCTAssertNotNil(gate.begin())
        XCTAssertNil(gate.begin())
        XCTAssertEqual(gate.release(), .cancelPending)
        XCTAssertNotNil(gate.begin())
    }
}
