import XCTest
@testable import AEDWhisper

final class MemoryTimelineTests: XCTestCase {

    func testCentersOnTheRequestedRow() {
        let timeline = MemoryTimeline(count: 50, matches: [12], centeredOn: 12)
        XCTAssertEqual(timeline.centerIndex, 12)
    }

    /// Three rows of context each way, and empty space rather than a shifted
    /// centre line when history runs out.
    func testShowsThreeRowsEachSideAndPadsTheEnds() {
        let middle = MemoryTimeline(count: 50, centeredOn: 20)
        XCTAssertEqual(middle.visibleIndices, [17, 18, 19, 20, 21, 22, 23])

        let start = MemoryTimeline(count: 50, centeredOn: 1)
        XCTAssertEqual(start.visibleIndices, [nil, nil, 0, 1, 2, 3, 4])

        let end = MemoryTimeline(count: 5, centeredOn: 4)
        XCTAssertEqual(end.visibleIndices, [1, 2, 3, 4, nil, nil, nil])
    }

    /// The tick is the whole point of the gesture: it fires once per row that
    /// crosses the line, never on the movement in between.
    func testTicksOncePerRowCrossed() {
        var timeline = MemoryTimeline(count: 50, centeredOn: 20)
        XCTAssertFalse(timeline.scroll(by: MemoryTimeline.pointsPerRow * 0.2))
        XCTAssertEqual(timeline.centerIndex, 20)

        XCTAssertTrue(timeline.scroll(by: MemoryTimeline.pointsPerRow * 0.5))
        XCTAssertEqual(timeline.centerIndex, 21)

        XCTAssertFalse(timeline.scroll(by: MemoryTimeline.pointsPerRow * 0.1))
        XCTAssertEqual(timeline.centerIndex, 21)
    }

    /// History has ends. Scrolling past them stops instead of wrapping, so the
    /// reader never loses track of where the present is.
    func testScrollingStopsAtBothEnds() {
        var timeline = MemoryTimeline(count: 10, centeredOn: 0)
        timeline.scroll(by: -MemoryTimeline.pointsPerRow * 40)
        XCTAssertEqual(timeline.centerIndex, 0)

        timeline.scroll(by: MemoryTimeline.pointsPerRow * 400)
        XCTAssertEqual(timeline.centerIndex, 9)
    }

    func testJumpsBetweenMatchesInBothDirections() {
        let timeline = MemoryTimeline(count: 100, matches: [4, 40, 90], centeredOn: 40)
        XCTAssertEqual(timeline.match(after: 40, forward: true), 90)
        XCTAssertEqual(timeline.match(after: 40, forward: false), 4)
        XCTAssertNil(timeline.match(after: 90, forward: true))
        XCTAssertNil(timeline.match(after: 4, forward: false))
    }

    func testAnEmptyHistoryIsHarmless() {
        var timeline = MemoryTimeline(count: 0)
        XCTAssertFalse(timeline.scroll(by: 500))
        XCTAssertEqual(timeline.centerIndex, 0)
        XCTAssertEqual(timeline.visibleIndices.compactMap { $0 }, [])
    }

    // MARK: - Settling on a row boundary
    //
    // `MemoryTimelineView` snaps by calling `center(on: centerIndex)` once a
    // trackpad gesture is at rest. These tests cover that same arithmetic
    // directly against the model - no view, no NSEvent - the way
    // `LiveMeetingWindowControllerTests` tests its model apart from AppKit.
    // Rows in this timeline are uniform (`pointsPerRow`), so the boundary is
    // always the single rounding step `centerIndex` performs; there is no
    // per-row height table to walk.

    /// A rest position past the midpoint of a row settles on the boundary
    /// ahead of it - "snapping down" the fractional remainder to zero without
    /// moving to a different row.
    func testRestingInsideARowSnapsDownToItsOwnBoundary() {
        var timeline = MemoryTimeline(count: 50, centeredOn: 20)
        // Lands short of the halfway point to the next row, so centerIndex
        // does not advance - only the fractional remainder is left behind.
        XCTAssertFalse(timeline.scroll(by: MemoryTimeline.pointsPerRow * 0.3))
        XCTAssertEqual(timeline.centerIndex, 20)
        XCTAssertNotEqual(timeline.fractionalDrift, 0)

        timeline.center(on: timeline.centerIndex)

        XCTAssertEqual(timeline.centerIndex, 20)
        XCTAssertEqual(timeline.fractionalDrift, 0)
    }

    /// A rest position short of the midpoint settles on the boundary behind
    /// it - "snapping up" the other direction, exercised separately because a
    /// fix that only rounds one way would still cut a row on the other side.
    func testRestingInsideARowSnapsUpToItsOwnBoundary() {
        var timeline = MemoryTimeline(count: 50, centeredOn: 20)
        XCTAssertFalse(timeline.scroll(by: -MemoryTimeline.pointsPerRow * 0.3))
        XCTAssertEqual(timeline.centerIndex, 20)
        XCTAssertNotEqual(timeline.fractionalDrift, 0)

        timeline.center(on: timeline.centerIndex)

        XCTAssertEqual(timeline.centerIndex, 20)
        XCTAssertEqual(timeline.fractionalDrift, 0)
    }

    /// Resting exactly on a boundary already must not move. A snap that
    /// nudges an aligned list is itself a bug - the list would drift under a
    /// user who never touched it.
    func testRestingExactlyOnABoundaryDoesNotMove() {
        var timeline = MemoryTimeline(count: 50, centeredOn: 20)
        XCTAssertEqual(timeline.fractionalDrift, 0)

        let changed = timeline.center(on: timeline.centerIndex)

        XCTAssertFalse(changed, "snapping an already-aligned row must not report a change")
        XCTAssertEqual(timeline.centerIndex, 20)
        XCTAssertEqual(timeline.fractionalDrift, 0)
    }

    /// The first row is a boundary too: a rest position near the start
    /// cannot snap past it into negative territory.
    func testSnappingCannotPassTheFirstRow() {
        var timeline = MemoryTimeline(count: 50, centeredOn: 0)
        XCTAssertFalse(timeline.scroll(by: MemoryTimeline.pointsPerRow * 0.4))
        XCTAssertEqual(timeline.centerIndex, 0)

        timeline.center(on: timeline.centerIndex)

        XCTAssertEqual(timeline.centerIndex, 0)
        XCTAssertEqual(timeline.fractionalDrift, 0)
    }

    /// The last row must stay reachable and fully settle, rather than being
    /// pushed out of range by a snap that overshoots the end of history.
    func testLastRowRemainsReachableAndSettlesFully() {
        var timeline = MemoryTimeline(count: 10, centeredOn: 9)
        XCTAssertFalse(timeline.scroll(by: -MemoryTimeline.pointsPerRow * 0.4))
        XCTAssertEqual(timeline.centerIndex, 9)

        timeline.center(on: timeline.centerIndex)

        XCTAssertEqual(timeline.centerIndex, 9)
        XCTAssertEqual(timeline.fractionalDrift, 0)
    }
}
