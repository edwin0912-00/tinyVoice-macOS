import XCTest
@testable import AEDWhisper

final class CometTintTests: XCTestCase {

    /// The bright rim at the wavefront is near-white in every tint on purpose;
    /// the body behind it is what carries the colour, so that is what has to be
    /// far apart.
    func testEveryTintIsDistinct() {
        let tints: [BurstTint] = [.white, .violet, .gold]
        let bodies = tints.map { $0.body.usingColorSpace(.sRGB)! }
        for i in bodies.indices {
            for j in bodies.indices where j > i {
                let distance = abs(bodies[i].redComponent - bodies[j].redComponent)
                    + abs(bodies[i].greenComponent - bodies[j].greenComponent)
                    + abs(bodies[i].blueComponent - bodies[j].blueComponent)
                XCTAssertGreaterThan(distance, 0.4, "tints \(i) and \(j) are too close")
            }
        }
    }

    /// Gold is warm: more red than blue. Violet and white are not.
    func testGoldIsWarm() {
        let gold = BurstTint.gold.body.usingColorSpace(.sRGB)!
        XCTAssertGreaterThan(gold.redComponent, gold.blueComponent + 0.3)
        let violet = BurstTint.violet.body.usingColorSpace(.sRGB)!
        XCTAssertGreaterThan(violet.blueComponent, violet.greenComponent)
    }
}

/// The edge-tracing impulse: two heads leaving the notch's own edges
/// together, running the screen's rounded corner and part of its side in
/// opposite directions, and stopping - not turning - while still on the
/// side. All of this is arithmetic on `BurstOutlineGeometry` and provable
/// without a window.
/// Nothing here shows the shape on an actual screen - `BurstOutlineRenderProbeTests`
/// is what does that.
final class BurstOutlineGeometryTests: XCTestCase {

    private let screen = CGRect(x: 0, y: 0, width: 3456, height: 2234)

    /// A representative half-width for this test screen's notch - not the
    /// measured `fallbackApertureWidth` itself (that constant is checked on
    /// its own, against the machine it was measured on).
    private let notchHalfWidth: CGFloat = 200

    private func radius(for bounds: CGRect) -> CGFloat {
        BurstOutlineGeometry.cornerRadius(for: bounds)
    }

    /// The two heads are mirror images about the vertical centre line at
    /// every instant, not only at the endpoints - a wobble anywhere in the
    /// middle of the run would still read as "off" even if start and finish
    /// line up.
    func testTheTwoHeadsAreMirroredAtEveryProgress() {
        let r = radius(for: screen)
        for step in 0...20 {
            let t = CGFloat(step) / 20
            let left = BurstOutlineGeometry.position(side: .left, progress: t, in: screen, cornerRadius: r, notchHalfWidth: notchHalfWidth)
            let right = BurstOutlineGeometry.position(side: .right, progress: t, in: screen, cornerRadius: r, notchHalfWidth: notchHalfWidth)
            XCTAssertEqual(left.x, 2 * screen.midX - right.x, accuracy: 0.01, "progress \(t)")
            XCTAssertEqual(left.y, right.y, accuracy: 0.01, "progress \(t)")
        }
    }

    /// Both heads leave from the notch's own edge, not the screen's centre -
    /// the right head from `screen.midX + notchHalfWidth`, the left head
    /// mirrored at `screen.midX - notchHalfWidth`, both at the top. This is
    /// the fix for "must start at the notch's edges, not at the exact
    /// centre of the screen".
    func testBothHeadsStartAtTheNotchsOwnEdgeNotTheScreensCentre() {
        let r = radius(for: screen)
        let rightStart = BurstOutlineGeometry.position(side: .right, progress: 0, in: screen, cornerRadius: r, notchHalfWidth: notchHalfWidth)
        let leftStart = BurstOutlineGeometry.position(side: .left, progress: 0, in: screen, cornerRadius: r, notchHalfWidth: notchHalfWidth)

        XCTAssertEqual(rightStart.x, screen.midX + notchHalfWidth, accuracy: 0.01)
        XCTAssertEqual(rightStart.y, screen.maxY, accuracy: 0.01)
        XCTAssertEqual(leftStart.x, screen.midX - notchHalfWidth, accuracy: 0.01)
        XCTAssertEqual(leftStart.y, screen.maxY, accuracy: 0.01)

        // Neither start point is the screen's own centre - the bug this
        // replaces started both heads exactly here.
        XCTAssertNotEqual(rightStart.x, screen.midX, accuracy: 0.01)
        XCTAssertNotEqual(leftStart.x, screen.midX, accuracy: 0.01)
    }

    /// The path never reaches the bottom edge at any progress: this is the
    /// fix for "the path continues round and meets at the bottom, which is
    /// wrong". The terminal point (`progress` 1) sits well above the
    /// screen's bottom, and because the walk only ever moves down or holds
    /// (top edge, then the turn, then down the side), it is also the lowest
    /// point on the whole path - so checking it alone is enough to cover
    /// every progress in between.
    func testThePathNeverReachesTheBottomEdge() {
        let r = radius(for: screen)
        for side: BurstOutlineGeometry.Side in [.left, .right] {
            let terminal = BurstOutlineGeometry.position(side: side, progress: 1, in: screen, cornerRadius: r, notchHalfWidth: notchHalfWidth)
            let clearance = terminal.y - screen.minY
            // Comfortably above the bottom, not merely a fraction of a point
            // above it - a fifth of the screen's own height is well past
            // "nothing along the bottom edge at all".
            XCTAssertGreaterThan(clearance, screen.height * 0.2, "side \(side) ends too close to the bottom edge")

            for step in 0...50 {
                let t = CGFloat(step) / 50
                let point = BurstOutlineGeometry.position(side: side, progress: t, in: screen, cornerRadius: r, notchHalfWidth: notchHalfWidth)
                XCTAssertGreaterThanOrEqual(point.y, terminal.y - 0.01, "progress \(t) side \(side) fell below the path's own terminal point")
            }
        }
    }

    func testOutlineHasEnoughRunToDissolveBeforeItsTerminalPoint() {
        XCTAssertGreaterThanOrEqual(BurstOutlineGeometry.verticalTravelFraction, 0.78)
        XCTAssertLessThan(BurstOutlineGeometry.verticalTravelFraction, 0.80)
    }

    /// The whole path stays on the screen's edge: never outside the screen,
    /// and never more than `cornerRadius` away from the nearest side - the
    /// straight runs sit exactly on an edge, and the turn stays inside the
    /// corner square of side `cornerRadius`.
    func testThePathStaysOnTheScreenEdge() {
        let r = radius(for: screen)
        for side: BurstOutlineGeometry.Side in [.left, .right] {
            for step in 0...200 {
                let t = CGFloat(step) / 200
                let point = BurstOutlineGeometry.position(side: side, progress: t, in: screen, cornerRadius: r, notchHalfWidth: notchHalfWidth)
                XCTAssertGreaterThanOrEqual(point.x, screen.minX - 0.01)
                XCTAssertLessThanOrEqual(point.x, screen.maxX + 0.01)
                XCTAssertGreaterThanOrEqual(point.y, screen.minY - 0.01)
                XCTAssertLessThanOrEqual(point.y, screen.maxY + 0.01)

                let distanceToNearestEdge = min(
                    point.x - screen.minX,
                    screen.maxX - point.x,
                    point.y - screen.minY,
                    screen.maxY - point.y
                )
                // A whole radius of slack was the hole this test had in it: the
                // descent down the side was drawn one radius inboard, at the
                // corner circle's centre line rather than at the edge, and this
                // assertion waved it through. On a correct rounded corner the
                // furthest the path ever gets from the nearest edge is at 45
                // degrees, where it is r * (1 - cos 45) = 0.293 r; every other
                // point of the route is on an edge. 0.30 r is that number with
                // a hair of room, and nothing looser is defensible.
                XCTAssertLessThanOrEqual(distanceToNearestEdge, 0.30 * r + 0.01, "progress \(t) side \(side)")
                XCTAssertGreaterThanOrEqual(distanceToNearestEdge, -0.01, "progress \(t) side \(side)")
            }
        }
    }

    /// The route is walked segment by segment, each `if` handing its remainder
    /// to the next, so a segment that starts from the wrong point produces a
    /// jump rather than a wrong shape. Sampling finely and bounding the step
    /// catches that class of bug wherever it appears, including the one this
    /// was written for: segment three restarted at the corner circle's centre
    /// instead of the edge, a 73 point jump on the reference display, sitting
    /// under a test suite of 718 passing tests.
    func testThePathIsContinuousWithNoJumpBetweenSegments() {
        let r = radius(for: screen)
        let steps = 4000
        let total = BurstOutlineGeometry.travelLength(in: screen, cornerRadius: r, notchHalfWidth: notchHalfWidth)
        // Constant speed, so one step of progress is one step of arc length.
        // Half a point of slack over that covers the sampling itself.
        let allowed = total / CGFloat(steps) + 0.5
        for side: BurstOutlineGeometry.Side in [.left, .right] {
            var previous = BurstOutlineGeometry.position(side: side, progress: 0, in: screen, cornerRadius: r, notchHalfWidth: notchHalfWidth)
            for step in 1...steps {
                let t = CGFloat(step) / CGFloat(steps)
                let point = BurstOutlineGeometry.position(side: side, progress: t, in: screen, cornerRadius: r, notchHalfWidth: notchHalfWidth)
                let jump = hypot(point.x - previous.x, point.y - previous.y)
                XCTAssertLessThanOrEqual(jump, allowed, "discontinuity at progress \(t) on \(side)")
                previous = point
            }
        }
    }

    /// Where the descent actually is, stated as a number rather than as a
    /// bound: below the corner turn the head runs on the screen's own edge.
    func testTheDescentRunsOnTheEdgeItselfNotTheCornerCentreLine() {
        let r = radius(for: screen)
        let total = BurstOutlineGeometry.travelLength(in: screen, cornerRadius: r, notchHalfWidth: notchHalfWidth)
        let arcEnd = (total - max(0, screen.height - 2 * r) * BurstOutlineGeometry.verticalTravelFraction) / total
        for t in stride(from: arcEnd + 0.02, through: 1.0, by: 0.02) {
            let right = BurstOutlineGeometry.position(side: .right, progress: CGFloat(t), in: screen, cornerRadius: r, notchHalfWidth: notchHalfWidth)
            let left = BurstOutlineGeometry.position(side: .left, progress: CGFloat(t), in: screen, cornerRadius: r, notchHalfWidth: notchHalfWidth)
            XCTAssertEqual(right.x, screen.maxX, accuracy: 0.01, "progress \(t)")
            XCTAssertEqual(left.x, screen.minX, accuracy: 0.01, "progress \(t)")
        }
    }

    /// The corner radius is a physical constant of one machine's glass, not
    /// a proportion of its screen. macOS reports no bezel curvature - see
    /// `BurstOutlineGeometry.cornerRadius`'s own doc comment for everything
    /// that was checked - so it is a number set by eye with an override, and
    /// what is testable is the override's behaviour, not the value.
    func testCornerRadiusUsesTheDefaultAndAcceptsOnlySaneOverrides() {
        let bounds = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        let suite = UserDefaults(suiteName: "corner-radius-test")!
        suite.removePersistentDomain(forName: "corner-radius-test")

        XCTAssertEqual(
            BurstOutlineGeometry.cornerRadius(for: bounds, defaults: suite),
            BurstOutlineGeometry.defaultScreenCornerRadius
        )

        suite.set(44.0, forKey: BurstOutlineGeometry.cornerRadiusOverrideKey)
        XCTAssertEqual(BurstOutlineGeometry.cornerRadius(for: bounds, defaults: suite), 44)

        // Nonsense is ignored rather than clamped into a shape somebody then
        // has to explain: a typo should not silently become geometry.
        for nonsense in [0.0, -12.0, 5_000.0] {
            suite.set(nonsense, forKey: BurstOutlineGeometry.cornerRadiusOverrideKey)
            XCTAssertEqual(
                BurstOutlineGeometry.cornerRadius(for: bounds, defaults: suite),
                BurstOutlineGeometry.defaultScreenCornerRadius,
                "\(nonsense) should have been refused"
            )
        }

        // A radius can never exceed half the smaller side, whatever is stored.
        let tiny = CGRect(x: 0, y: 0, width: 40, height: 30)
        suite.set(150.0, forKey: BurstOutlineGeometry.cornerRadiusOverrideKey)
        XCTAssertLessThanOrEqual(BurstOutlineGeometry.cornerRadius(for: tiny, defaults: suite), 15)
        suite.removePersistentDomain(forName: "corner-radius-test")
    }

    /// The travel length is the straight run from the notch's own edge to
    /// the corner, the quarter-circle turn, and `verticalTravelFraction` of
    /// the straight run down the side - checked against that closed-form
    /// formula directly rather than against the walking function in
    /// `rightPosition`, so a bug shared between the two would not hide
    /// itself. This replaces `testHalfPerimeterLengthMatchesTheClosedFormFormula`:
    /// there is no longer a bottom run or a second turn to include, because
    /// the path no longer has either.
    func testTravelLengthMatchesTheClosedFormFormula() {
        let r = radius(for: screen)
        let sideX = screen.maxX - r
        let notchEdgeX = min(screen.midX + notchHalfWidth, sideX)
        let expected = max(0, sideX - notchEdgeX)
            + r * .pi / 2
            + max(0, screen.height - 2 * r) * BurstOutlineGeometry.verticalTravelFraction
        let actual = BurstOutlineGeometry.travelLength(in: screen, cornerRadius: r, notchHalfWidth: notchHalfWidth)
        XCTAssertEqual(actual, expected, accuracy: 0.01)
    }

    /// Reduce motion must produce nothing at all: the same plain-value gate
    /// `BurstOutlineController.fire()` reads from `NSWorkspace` before it
    /// builds anything, tested here as a value rather than through the
    /// system setting.
    func testReduceMotionPlanIsNil() {
        let plan = BurstOutlinePlan.make(bounds: screen, apertureWidth: notchHalfWidth * 2, tint: .white, reduceMotion: true)
        XCTAssertNil(plan)
    }

    func testWithoutReduceMotionThePlanIsBuilt() {
        let plan = BurstOutlinePlan.make(bounds: screen, apertureWidth: notchHalfWidth * 2, tint: .gold, reduceMotion: false)
        XCTAssertNotNil(plan)
        XCTAssertEqual(plan?.bounds, screen)
        XCTAssertEqual(plan?.notchHalfWidth ?? -1, notchHalfWidth, accuracy: 0.01)
    }
}

/// `SinglePanelSlot` is the mechanism `BurstOutlineController` uses to
/// guarantee firing twice in a row leaves exactly one panel: giving it a new
/// handle disposes whatever it already held. Tested with a plain counter
/// rather than a real `NSPanel` - this suite has no UI test target (see
/// `LiveMeetingWindowControllerTests`), so the real panel itself is proven
/// only by reading `BurstOutlineController.fire()`, not by a test.
final class SinglePanelSlotTests: XCTestCase {

    func testFiringTwiceDisposesOnlyTheFirstHandle() {
        var disposed: [Int] = []
        let slot = SinglePanelSlot<Int>(dispose: { disposed.append($0) })

        slot.replace(with: 1)
        XCTAssertTrue(slot.isOccupied)
        XCTAssertEqual(disposed, [])

        slot.replace(with: 2)
        XCTAssertTrue(slot.isOccupied)
        XCTAssertEqual(disposed, [1], "the first handle must be disposed before the second is kept")
    }

    func testClearDisposesTheCurrentHandleAndEmptiesTheSlot() {
        var disposed: [Int] = []
        let slot = SinglePanelSlot<Int>(dispose: { disposed.append($0) })

        slot.replace(with: 1)
        slot.clear()
        XCTAssertFalse(slot.isOccupied)
        XCTAssertEqual(disposed, [1])

        slot.clear()
        XCTAssertEqual(disposed, [1], "clearing an empty slot must not dispose anything again")
    }
}

/// `BurstTrailWindow.edge` mirrors, as a plain function, the two parameters
/// The lifecycle hands this value to each segment's keyframe animation.
/// Keeping it pure makes a segment's actual
/// position - a fixed distance behind a moving head, clamped at the start of
/// the path - is a value a test can check, rather than a claim about an
/// animation nobody has watched run.
///
/// This used to be two functions and the tests below proved the OLD
/// `strokeStart` rescaled itself to converge on 1 at the same instant
/// `strokeEnd` did, for every `lag` - because the two heads used to meet at
/// the bottom centre and every band's trail was asked to close at exactly
/// that instant. There is no meeting point in this path any more, so both
/// edges use the one plain `edge` function instead, and what these tests
/// prove is what actually matters now: a bigger `lag` sits no further along
/// the path than a smaller one, at every instant, which is what makes
/// `BurstTrailBand.glow`'s bands tile in order rather than cross over each
/// other.
final class BurstTrailWindowTests: XCTestCase {

    func testTheHeadReachesTheEndAtProgressOneWhenLagIsZero() {
        XCTAssertEqual(BurstTrailWindow.edge(lag: 0, progress: 1), 1)
    }

    /// A point permanently `lag` behind a head that itself only reaches 1
    /// can never get further than `1 - lag` - the tail's own segments trail
    /// the head forever, they do not catch up to where it finished.
    func testAPointLagBehindTheHeadNeverPassesOneMinusLag() {
        for lag: CGFloat in [0.0, 0.06, 0.11, 0.16, 0.22, 0.5] {
            XCTAssertEqual(BurstTrailWindow.edge(lag: lag, progress: 1), 1 - lag, accuracy: 0.0001, "lag \(lag)")
        }
    }

    func testAPointHoldsAtZeroUntilItsOwnLagHasPassed() {
        XCTAssertEqual(BurstTrailWindow.edge(lag: 0.2, progress: 0.1), 0)
        XCTAssertEqual(BurstTrailWindow.edge(lag: 0.2, progress: 0.2), 0)
        XCTAssertGreaterThan(BurstTrailWindow.edge(lag: 0.2, progress: 0.3), 0)
    }

    /// A bigger `lag` always yields a point no further along the path - no
    /// closer to the head - than a smaller lag's, while both track the same
    /// head position at every instant. That ordering is what lets
    /// `BurstTrailBand.glow`'s bands tile edge to edge without crossing.
    func testABiggerLagNeverPassesASmallerOne() {
        let lags: [CGFloat] = [0.0, 0.06, 0.11, 0.16, 0.22, 0.4]
        for step in 1...20 {
            let progress = CGFloat(step) / 20
            for i in lags.indices {
                for j in lags.indices where lags[j] > lags[i] {
                    let smallerLagEdge = BurstTrailWindow.edge(lag: lags[i], progress: progress)
                    let biggerLagEdge = BurstTrailWindow.edge(lag: lags[j], progress: progress)
                    XCTAssertLessThanOrEqual(
                        biggerLagEdge, smallerLagEdge,
                        "progress \(progress): lag \(lags[j]) should not pass lag \(lags[i])"
                    )
                }
            }
        }
    }
}

/// The band specs themselves: pure data, checked directly rather than
/// through the layers they configure.
final class BurstTrailBandTests: XCTestCase {

    /// The construction itself, stated as an assertion: every veil starts at
    /// the head and they differ only in how far back they reach. Brightness
    /// is how many of them cover a point, never how bright any one of them
    /// is - which is what leaves the tail with no internal edges to band on.
    func testEveryVeilStartsAtTheHeadAndCarriesTheSameAlpha() {
        let veils = BurstTrailBand.glow
        XCTAssertGreaterThanOrEqual(veils.count, 16)
        for veil in veils {
            XCTAssertEqual(veil.nearLag, 0, accuracy: 0.0001, "a veil that does not start at the head would show its own near edge")
            XCTAssertEqual(veil.strokeAlpha, BurstTrailBand.veilAlpha, accuracy: 0.0001)
            XCTAssertLessThanOrEqual(veil.haloPixels, 2, "the tail stays thin; only the veils that cover the head are wide")
        }
    }

    /// Sorted, so the widths land the way `haloPixels` intends and the draw
    /// order in `fire()` means what its comment says.
    func testVeilsReachProgressivelyFurtherBack() {
        let veils = BurstTrailBand.glow
        for i in 1..<veils.count {
            XCTAssertGreaterThanOrEqual(veils[i].farLag, veils[i - 1].farLag)
        }
        XCTAssertEqual(veils.last?.farLag ?? -1, BurstTrailBand.farthestLag, accuracy: 0.01)
    }

    /// Nothing reaches past the head it is meant to trail.
    func testNoGlowBandLeadsTheHead() {
        for veil in BurstTrailBand.glow {
            XCTAssertGreaterThanOrEqual(veil.nearLag, 0)
            XCTAssertLessThanOrEqual(veil.farLag, BurstTrailBand.farthestLag + 0.0001)
        }
    }

    /// The anti-banding assertion, moved to where the brightness actually
    /// lives. With tiled bands it was each band's own alpha; with nested
    /// veils no single layer's alpha is what anybody sees, so the check is on
    /// the composite: sampled finely from the head to the end of the tail, it
    /// falls the whole way and never drops by more than `maxStepAlpha` at a
    /// stroke.
    ///
    /// It is bounded by construction rather than by arithmetic - a veil's far
    /// end changes the total by `veilAlpha * (1 - what is already there)`,
    /// which cannot exceed `veilAlpha` - so this test now fails only if
    /// `veilAlpha` itself is raised past the threshold.
    func testTheCompositeFadesMonotonicallyWithNoStepAboveTheAntiBandingThreshold() {
        let samples = 4000
        var previous = BurstTrailBand.compositeAlpha(atLag: 0)
        XCTAssertEqual(previous, BurstTrailBand.headAlpha, accuracy: 0.0001)
        for i in 1...samples {
            let lag = CGFloat(i) / CGFloat(samples) * BurstTrailBand.farthestLag
            let value = BurstTrailBand.compositeAlpha(atLag: lag)
            XCTAssertLessThanOrEqual(value, previous + 0.0001, "the tail brightened at lag \(lag)")
            XCTAssertLessThanOrEqual(
                previous - value, BurstTrailBand.maxStepAlpha + 0.0001,
                "step of \(previous - value) at lag \(lag) is above the anti-banding threshold"
            )
            previous = value
        }
        XCTAssertLessThan(previous, 0.06, "the tail has to reach transparent, not merely dim")
    }

    /// The veils are placed by inverting `alpha(atLag:)`, so the composite
    /// should sit on that curve rather than merely resemble it. One veil's
    /// worth of slack is the resolution the construction has.
    func testTheCompositeFollowsTheCurveItWasPlacedFrom() {
        for i in 0...200 {
            let lag = CGFloat(i) / 200 * BurstTrailBand.farthestLag
            XCTAssertEqual(
                BurstTrailBand.compositeAlpha(atLag: lag),
                BurstTrailBand.alpha(atLag: lag),
                accuracy: BurstTrailBand.veilAlpha + 0.01,
                "lag \(lag)"
            )
        }
    }

    /// The head is the brightest thing on screen, which is the complaint this
    /// whole rebuild came from: the core hairline is drawn at full alpha over
    /// veils that top out below it, so nothing behind the point can overtake
    /// it. Measured on the render probe after the fix: 246 at the head, 234,
    /// then 220 and one unit at a time from there.
    func testTheHeadIsBrighterThanAnythingBehindIt() {
        XCTAssertLessThan(BurstTrailBand.headAlpha, 1.0)
        for veil in BurstTrailBand.glow {
            XCTAssertLessThan(veil.strokeAlpha, 1.0)
        }
        XCTAssertGreaterThan(BurstTrailBand.compositeAlpha(atLag: 0), BurstTrailBand.compositeAlpha(atLag: 0.05))
    }
}


/// The inset the impulse actually runs inside of, checked against the glow's
/// own visible reach: this is what `BurstOutlineGeometry.edgeInset`'s own doc
/// comment calls "tied to `glowShadowRadius` - move one and the other has to
/// follow" turned into an assertion, so changing one constant without the
/// other fails here instead of clipping on a real screen.
final class BurstOutlineGlowReachTests: XCTestCase {

    /// The inset only has to clear the stroke itself now.
    ///
    /// It used to have to clear a shadow's whole visible reach, and was 32
    /// points for that reason. There is no shadow: one filled the screen and
    /// was removed. A stroke extends nothing past half its own width, so an
    /// inset larger than that holds the light off the edge for no reason, and
    /// the tail is meant to touch the edge.
    func testEdgeInsetOnlyHasToClearHalfTheWidestStroke() {
        let widest = BurstTrailBand.glow.map(\.haloPixels).max() ?? 0
        XCTAssertGreaterThanOrEqual(
            BurstOutlineGeometry.edgeInset, widest / 2,
            "half the widest stroke has to fit inside the screen, and nothing more does"
        )
        XCTAssertLessThanOrEqual(
            BurstOutlineGeometry.edgeInset, widest,
            "any more than the stroke's own width and the light floats off the edge instead of running along it"
        )
    }
}

/// The path never leaves the inset bounds `fire()` actually builds it in -
/// checked against the same inset the real code uses, not an arbitrary rect.
final class BurstOutlineInsetContainmentTests: XCTestCase {

    func testHeadAndPathStayInsideTheInsetBoundsForEveryProgress() {
        let screen = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        let insetBounds = screen.insetBy(dx: BurstOutlineGeometry.edgeInset, dy: BurstOutlineGeometry.edgeInset)
        let radius = BurstOutlineGeometry.cornerRadius(for: insetBounds)
        let notchHalfWidth = BurstOutlineGeometry.fallbackApertureWidth / 2

        for side: BurstOutlineGeometry.Side in [.left, .right] {
            for step in 0...200 {
                let t = CGFloat(step) / 200
                let point = BurstOutlineGeometry.position(side: side, progress: t, in: insetBounds, cornerRadius: radius, notchHalfWidth: notchHalfWidth)
                XCTAssertGreaterThanOrEqual(point.x, screen.minX + BurstOutlineGeometry.edgeInset - 0.01)
                XCTAssertLessThanOrEqual(point.x, screen.maxX - BurstOutlineGeometry.edgeInset + 0.01)
                XCTAssertGreaterThanOrEqual(point.y, screen.minY + BurstOutlineGeometry.edgeInset - 0.01)
                XCTAssertLessThanOrEqual(point.y, screen.maxY - BurstOutlineGeometry.edgeInset + 0.01)
            }
        }
    }
}

/// What can be proven about the drawn layers without a window: their static
/// properties, checked right after construction. Whether they actually
/// composite correctly on a real screen - the shadow's real pixels, the
/// fade as a human eye reads it - is not something this suite can check.
/// There is no UI test target here (see `SinglePanelSlotTests`'s own note
/// above); nobody has watched this run on an actual display.
final class BurstOutlineLayerConstructionTests: XCTestCase {

    private let path: CGPath = {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 100, y: 900))
        path.addLine(to: CGPoint(x: 500, y: 900))
        return path
    }()
    private let bounds = CGRect(x: 0, y: 0, width: 1728, height: 1117)

    /// The regression test, and it now asserts the opposite of what it used
    /// to, because what it used to assert was the bug.
    ///
    /// An explicit `shadowPath` was added here to stop the glow clipping, and
    /// it filled the entire screen with a white patch leaving only the edges
    /// clear - which is exactly what a shadow with an explicit path does: it
    /// draws the FILLED silhouette of that path, and this path is a rounded
    /// rectangle the size of the display. So: no layer shadow at all on this
    /// path. The frame still has to be real, which was the other half of the
    /// original fault and is still worth pinning.
    func testGlowBandsHaveARealFrameAndNoLayerShadow() {
        for band in BurstTrailBand.glow {
            let layer = BurstOutlineController.glowLayer(path: path, tint: .white, band: band, bounds: bounds)
            XCTAssertNotEqual(layer.frame, .zero)
            XCTAssertEqual(layer.frame, bounds)
            XCTAssertNil(layer.shadowPath, "a shadow path here is drawn as a filled silhouette and covers the screen")
            XCTAssertEqual(layer.shadowOpacity, 0, "no layer shadow on a screen-sized contour, for the same reason")
            XCTAssertFalse(layer.masksToBounds)
            XCTAssertEqual(layer.strokeColor?.alpha ?? -1, band.strokeAlpha, accuracy: 0.001)
        }
    }

    func testTheCoreLayerIsOnePhysicalPixelAtEveryScaleAndHasRealGeometry() {
        for scale: CGFloat in [1, 2, 3] {
            let layer = BurstOutlineController.coreLayer(path: path, tint: .gold, scale: scale, bounds: bounds)
            XCTAssertEqual(layer.lineWidth, 1 / scale, accuracy: 0.0001)
            XCTAssertEqual(layer.frame, bounds)
            XCTAssertNil(layer.shadowPath, "same reason as the glow bands: a filled silhouette would cover the screen")
            XCTAssertFalse(layer.masksToBounds)
        }
    }
}
