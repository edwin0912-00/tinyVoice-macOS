import XCTest
@testable import AEDWhisper

final class RecordingDurationPolicyTests: XCTestCase {

    func testStrayTapIsDiscarded() {
        // The two real incidents: a same-second press and a one-second press
        // that produced 4 KB of silence and an empty transcript.
        XCTAssertTrue(RecordingDurationPolicy.isStrayTap(duration: 0))
        XCTAssertTrue(RecordingDurationPolicy.isStrayTap(duration: 0.12))
    }

    func testShortButDeliberatePressIsTranscribed() {
        XCTAssertFalse(RecordingDurationPolicy.isStrayTap(duration: 0.35))
        XCTAssertFalse(RecordingDurationPolicy.isStrayTap(duration: 0.9))
        XCTAssertFalse(RecordingDurationPolicy.isStrayTap(duration: 47))
    }

    /// Anything the recogniser itself refuses must be filtered out here first.
    func testTakesBelowTheEngineFloorAreTaps() {
        XCTAssertTrue(RecordingDurationPolicy.isStrayTap(duration: 0.25))
        XCTAssertTrue(RecordingDurationPolicy.isStrayTap(duration: 0.29))
    }

    func testEmptyTranscriptIsExpectedOnlyForBriefTakes() {
        XCTAssertTrue(RecordingDurationPolicy.emptyTranscriptIsExpected(duration: 1.0))
        XCTAssertFalse(RecordingDurationPolicy.emptyTranscriptIsExpected(duration: 1.5))
        // A long take that returns nothing is a real failure and must keep Retry.
        XCTAssertFalse(RecordingDurationPolicy.emptyTranscriptIsExpected(duration: 47))
    }

    func testTwoQuickTapsCountAsADoubleTap() {
        XCTAssertTrue(RecordingDurationPolicy.isDoubleTap(gapSincePreviousTap: 0.15))
        XCTAssertTrue(RecordingDurationPolicy.isDoubleTap(gapSincePreviousTap: 0.6))
    }

    func testTapsFurtherApartAreTwoSeparateAccidents() {
        XCTAssertFalse(RecordingDurationPolicy.isDoubleTap(gapSincePreviousTap: 0.9))
        XCTAssertFalse(RecordingDurationPolicy.isDoubleTap(gapSincePreviousTap: 30))
    }

    func testDefaultDurationKeepsRetryForUnknownLength() {
        // processRecording() is also called from Retry, where no duration is known.
        XCTAssertFalse(
            RecordingDurationPolicy.emptyTranscriptIsExpected(duration: .greatestFiniteMagnitude))
    }
}
