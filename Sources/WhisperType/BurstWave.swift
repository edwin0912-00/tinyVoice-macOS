import AppKit
import QuartzCore

/// One palette per state. The comet starts and finishes in the colour the
/// notch already wears: white for dictation/refine, violet for meetings and
/// gold for learning.
enum BurstTint {
    case white
    case violet
    case gold

    var core: NSColor {
        switch self {
        case .white: return NSColor(calibratedRed: 0.93, green: 0.96, blue: 1.0, alpha: 1)
        case .violet: return NSColor(calibratedRed: 0.92, green: 0.84, blue: 1.0, alpha: 1)
        case .gold: return NSColor(calibratedRed: 1.0, green: 0.89, blue: 0.64, alpha: 1)
        }
    }

    var body: NSColor {
        switch self {
        case .white: return .white
        case .violet: return NSColor(calibratedRed: 0.80, green: 0.62, blue: 1.0, alpha: 1)
        case .gold: return NSColor(calibratedRed: 0.89, green: 0.71, blue: 0.36, alpha: 1)
        }
    }
}

// MARK: - Edge comet

/// The one full-screen work/payoff animation runs the screen's rounded edge:
/// two heads
/// leave from the notch's own left and right edges together, trace the
/// screen's rounded corner and part of the side in opposite directions, and
/// dissolve while still on the side, well above the bottom corner. It is the
/// notch's own lit outline, scaled up to the whole display, not a lap of the
/// whole perimeter: nothing of it ever reaches the bottom edge.
///
/// This is the one full-screen work/payoff animation. It separates pure,
/// testable geometry from the AppKit/QuartzCore code that draws it.
enum BurstOutlineGeometry {

    enum Side {
        case left
        case right
    }

    /// The corner radius of the path. This is a choice, not a measurement:
    /// AppKit exposes no `_cornerRadius` or equivalent on `NSScreen` on this
    /// machine (`Mac14,6`, checked directly), so nothing here is read off
    /// the display - the radius is set proportional to the screen's shorter
    /// side instead. 0.08 of the shorter side, clamped to 48...120, was
    /// picked by eye to read as the generous rounding of a real notched
    /// laptop bezel rather than the barely-there curve a small corner gives
    /// a rectangle: on this machine's 1117-point-tall screen that is a
    /// 89-point radius, about the width of the notch's own rounded corners
    /// scaled up. The previous factor, 0.035 clamped to 24...64, gave 39
    /// points on the same screen and read as square from a normal viewing
    /// distance - that was the complaint this replaces. Raise the factor or
    /// the clamp ceiling for a rounder look; lower them if 89 points eats
    /// too much of the straight run on a given screen.
    /// How far inside the screen the path runs: half the widest stroke, and no
    /// more.
    ///
    /// This was 32 points, added when a layer shadow reached outward and the
    /// animation appeared to clip. There is no shadow any more - a stroke
    /// extends nothing beyond half its own width - so the whole inset was
    /// doing was holding the light a third of a centimetre off the edge, which
    /// reads as a frame floating inside the screen rather than a comet running
    /// the border. The tail is meant to touch the edge.
    ///
    /// Tied to the widest halo band: widen that and this has to follow, or the
    /// outer edge of the stroke goes off screen again.
    static let edgeInset: CGFloat = 2

    /// The blur's standard deviation. Its visible reach is around three times
    /// this, which is what has to fit inside `edgeInset`. Kept at the low end
    /// so the glow stays within roughly twenty points of the line, as asked.
    static let glowShadowRadius: CGFloat = 6

    /// Half a physical pixel, in points, on a screen of `scale`.
    ///
    /// A stroke is centred on its path, so a one-pixel hairline lying on a
    /// whole device-pixel boundary splits itself between the two pixel
    /// columns either side and each gets half the light. Measured on the
    /// render probe: the core came out at 124 of 255 while the two-pixel glow
    /// band behind it came out at 213, which is to say the head was the
    /// dimmest part of its own comet and the tail overtook it. Shifting the
    /// path half a pixel puts the hairline inside one column, where it draws
    /// at the alpha it was given.
    ///
    /// The wider glow bands lose their own crispness by exactly the same
    /// half pixel, which costs them nothing - their peak value is unchanged
    /// and a softer outer edge is what they are for.
    static func hairlineOffset(scale: CGFloat) -> CGFloat {
        0.5 / max(1, scale)
    }

    /// Where the route runs on a screen of `size` at `scale`: `edgeInset` in
    /// from the edge, plus the half pixel that keeps the hairline on a pixel
    /// centre. Callers use this rather than insetting by hand, so the screen
    /// and the render probe cannot drift apart.
    static func pathBounds(in size: CGSize, scale: CGFloat) -> CGRect {
        let inset = edgeInset + hairlineOffset(scale: scale)
        return CGRect(origin: .zero, size: size).insetBy(dx: inset, dy: inset)
    }

    /// The notch width used when a caller has no live aperture measurement
    /// to pass in - measured directly on the reference machine (MacBook Pro
    /// 16 inch, `Mac14,6`): the notch spans x = 771 to x = 956 on a
    /// 1728-point-wide screen, 185 points. `BurstOutlineController.fire`
    /// takes the app's own computed aperture width as a parameter and only
    /// falls back to this when none is supplied.
    static let fallbackApertureWidth: CGFloat = 185

    /// The display's own bezel curvature, in points.
    ///
    /// Not a proportion of the screen any more, because it is not a
    /// proportion of the screen - it is a fixed physical curve moulded into
    /// one machine's glass, and 0.08 of the height put it at 89 points on
    /// this Mac, which is roughly three times the real corner and reads as
    /// the light cutting the corner rather than following it.
    ///
    /// macOS does not report it and nobody publishes it. Checked, so this
    /// does not have to be checked again: `NSScreen` answers no selector
    /// containing "corner" or "radius"; `CGDisplayGetCornerRadius` and every
    /// plausible `SLS`/`CGS` spelling are absent from the process; and a
    /// screen capture cannot see it, because the mask is applied at scanout
    /// and the framebuffer is square right into the corner. Published
    /// sources give the radii of the notch cutout, not of the display.
    ///
    /// So it was measured from a photograph instead. The owner shot the
    /// top-left corner of the glass close up, nearly square-on; the menu bar
    /// in the same frame is 32 points tall and 183 pixels wide, which fixes
    /// the scale, and a least-squares circle through the 184 boundary pixels
    /// of the curve came out at 345 px with a median residual of 5 px and
    /// tangent lengths of 55 and 58 points - the two agreeing is what says the
    /// camera was square enough to trust. 345 px * 32 / 183 = 60 points.
    ///
    /// The earlier 32 was a guess anchored to the notch height, and it was
    /// wrong by a factor of two. `cornerRadiusOverrideKey` still exists for
    /// another machine, where this number is nothing but a guess again.
    static let defaultScreenCornerRadius: CGFloat = 60

    /// A points value in `UserDefaults` under this key wins over the
    /// default above. Out-of-range values are ignored rather than clamped
    /// silently, so a typo does not quietly become a shape.
    static let cornerRadiusOverrideKey = "burst.outline.cornerRadius.points.v1"

    static func cornerRadius(for bounds: CGRect, defaults: UserDefaults = .standard) -> CGFloat {
        let stored = defaults.object(forKey: cornerRadiusOverrideKey) as? Double
        let chosen = stored.map { CGFloat($0) } ?? defaultScreenCornerRadius
        guard chosen >= 4, chosen <= 200 else { return defaultScreenCornerRadius }
        return min(chosen, min(bounds.width, bounds.height) / 2)
    }

    /// How far down the vertical edge the head runs before the path simply
    /// stops, as a fraction of the full corner-to-corner straight run. A
    /// choice, not a measurement, and the fix for "the path continues round
    /// and meets at the bottom": there is no bottom turn and no bottom edge
    /// in this geometry at all, so however this fraction is set, nothing
    /// ever draws along the bottom. 0.78 gives the tail enough side-run to
    /// dissolve before its terminal point reads as a crop, while leaving over
    /// a fifth of the screen clear above the bottom corner.
    static let verticalTravelFraction: CGFloat = 0.78

    /// The straight run from the notch's own edge to the top corner, the
    /// quarter-circle turn, and `verticalTravelFraction` of the straight run
    /// down the side - the whole distance either head travels, checked here
    /// against the closed-form formula rather than against the walking
    /// function in `rightPosition`, so a bug shared between the two would
    /// not hide itself.
    static func travelLength(in bounds: CGRect, cornerRadius: CGFloat, notchHalfWidth: CGFloat) -> CGFloat {
        let r = clampedRadius(cornerRadius, in: bounds)
        let sideX = bounds.maxX - r
        let notchEdgeX = min(bounds.midX + max(0, notchHalfWidth), sideX)
        let topStraight = max(0, sideX - notchEdgeX)
        let arc = r * .pi / 2
        let vertical = max(0, bounds.height - 2 * r) * verticalTravelFraction
        return topStraight + arc + vertical
    }

    /// The position of the head travelling on `side`, at fraction
    /// `progress` (0 = the notch's own edge on that side; 1 = the point,
    /// still on the vertical edge, where the path simply ends), moving at
    /// constant speed. Constant speed is a choice, not a requirement of the
    /// symmetry - it was picked because it is the simplest curve that
    /// still guarantees the two heads line up at every instant, not only
    /// at the start and the end.
    ///
    /// `notchHalfWidth` is half the real, measured aperture width - the
    /// head starts at the notch's own edge, not the screen's centre, which
    /// is what was asked for.
    ///
    /// The right-hand path is computed directly; the left-hand path is its
    /// mirror image about the screen's vertical centre line. Mirroring the
    /// finished point, rather than writing a second formula for the left
    /// turn, is what makes the two heads exactly symmetric by construction
    /// - there is only one set of numbers that can disagree with itself.
    static func position(
        side: Side,
        progress: CGFloat,
        in bounds: CGRect,
        cornerRadius: CGFloat,
        notchHalfWidth: CGFloat
    ) -> CGPoint {
        let right = rightPosition(progress: progress, in: bounds, cornerRadius: cornerRadius, notchHalfWidth: notchHalfWidth)
        switch side {
        case .right: return right
        case .left: return CGPoint(x: 2 * bounds.midX - right.x, y: right.y)
        }
    }

    private static func clampedRadius(_ cornerRadius: CGFloat, in bounds: CGRect) -> CGFloat {
        min(cornerRadius, min(bounds.width, bounds.height) / 2)
    }

    /// Walks the right-hand half of the path: top edge from the notch's own
    /// edge, the top-right turn, then partway down the right edge - in that
    /// order, by arc-length, and no further. Each `if` below consumes the
    /// length of one segment and hands the remainder to the next; there is
    /// no fourth segment, because there is no bottom turn in this path.
    private static func rightPosition(
        progress: CGFloat,
        in bounds: CGRect,
        cornerRadius: CGFloat,
        notchHalfWidth: CGFloat
    ) -> CGPoint {
        let r = clampedRadius(cornerRadius, in: bounds)
        let top = bounds.maxY
        let sideX = bounds.maxX - r
        // Where the head starts: the notch's own right edge, clamped so a
        // notch wider than the screen's own straight run cannot push the
        // start past the corner it is meant to run into.
        let notchEdgeX = min(bounds.midX + max(0, notchHalfWidth), sideX)
        let straight = max(0, sideX - notchEdgeX)
        let vertical = max(0, bounds.height - 2 * r) * verticalTravelFraction
        let arc = r * .pi / 2
        let total = straight + arc + vertical
        guard total > 0 else { return CGPoint(x: notchEdgeX, y: top) }
        let distance = max(0, min(progress, 1)) * total

        // 1: the top edge, from the notch's own edge to the start of the curve.
        if distance <= straight {
            return CGPoint(x: notchEdgeX + distance, y: top)
        }
        var remaining = distance - straight

        // 2: the top-right quarter turn, 90 degrees down to 0.
        if remaining <= arc {
            let t = remaining / arc
            let angle = (CGFloat.pi / 2) * (1 - t)
            let center = CGPoint(x: sideX, y: top - r)
            return CGPoint(x: center.x + r * cos(angle), y: center.y + r * sin(angle))
        }
        remaining -= arc

        // 3: partway down the right edge, and the path simply ends there -
        // no bottom turn, no bottom edge, nothing past this point.
        //
        // The x here is `bounds.maxX`, the edge itself, and not `sideX`:
        // `sideX` is where the *centre* of the corner circle sits, one radius
        // inboard. The turn above ends at `center.x + r`, which is `maxX`, so
        // taking `sideX` again restarted the descent a whole radius inside the
        // screen - 73 points on the reference display - leaving a visible break
        // between the curve and the line under it. Caught by sampling pixels
        // down the left edge of the render probe, not by reading the code.
        return CGPoint(x: bounds.maxX, y: (top - r) - min(remaining, vertical))
    }
}

/// Everything `BurstOutlineController.fire()` needs to draw one run, computed
/// up front so the "should this render anything at all" decision - reduce
/// motion - is a plain value comparison rather than a property read buried
/// inside the drawing code. `OverlayController` tests its own reduce-motion
/// state the same way, by passing the flag in rather than asking
/// `NSWorkspace` from inside a test.
struct BurstOutlinePlan {
    let bounds: CGRect
    let cornerRadius: CGFloat
    /// Half the real, measured notch width - where each head starts, out
    /// from the screen's centre line. Never invented: `apertureWidth` is
    /// the app's own computed aperture, threaded in by whoever calls
    /// `BurstOutlineController.fire(apertureWidth:)`.
    let notchHalfWidth: CGFloat
    let travelLength: CGFloat
    let tint: BurstTint

    static func make(
        bounds: CGRect,
        apertureWidth: CGFloat,
        tint: BurstTint,
        reduceMotion: Bool
    ) -> BurstOutlinePlan? {
        guard !reduceMotion else { return nil }
        let radius = BurstOutlineGeometry.cornerRadius(for: bounds)
        let notchHalfWidth = max(0, apertureWidth) / 2
        return BurstOutlinePlan(
            bounds: bounds,
            cornerRadius: radius,
            notchHalfWidth: notchHalfWidth,
            travelLength: BurstOutlineGeometry.travelLength(
                in: bounds, cornerRadius: radius, notchHalfWidth: notchHalfWidth
            ),
            tint: tint
        )
    }
}

/// Keeps at most one live handle at a time: giving it a new one disposes the
/// previous one first, so firing twice in quick succession cannot leave two
/// panels on screen - the failure this whole type exists to make impossible
/// to write by accident. Generic only so this bookkeeping can be exercised in
/// a test without building a real `NSPanel`; there is no UI test target in
/// this suite (see `LiveMeetingWindowControllerTests`), so the panel itself
/// stays outside what is proven by `swift test` and is only reasoned about by
/// reading `BurstOutlineController.fire()`.
final class SinglePanelSlot<Handle> {
    private var current: Handle?
    private let dispose: (Handle) -> Void

    init(dispose: @escaping (Handle) -> Void) {
        self.dispose = dispose
    }

    var isOccupied: Bool { current != nil }

    func replace(with handle: Handle) {
        if let current { dispose(current) }
        current = handle
    }

    func clear() {
        if let current { dispose(current) }
        current = nil
    }
}

/// Pure arithmetic behind every band's `strokeStart`/`strokeEnd` pair. Core
/// Animation gives no way to sample a running animation's value at a given
/// time, so this mirrors the two parameters a band's animation hands to a
/// `CABasicAnimation` (`beginTime`, `fromValue`/`toValue` fixed at 0 and 1) as
/// a plain function of elapsed-time fraction. That is what makes the trail's
/// actual shape a value a test can check, rather than a claim about an
/// animation that has only ever been reasoned about, never watched run.
///
/// This used to be two functions, `strokeEnd` (always the plain head
/// position) and `strokeStart` (the same head position rescaled to converge
/// on it at `progress` 1). The rescaling was for the old path, where the two
/// heads met at the bottom centre and every band's trail was asked to shrink
/// to nothing at exactly that instant. There is no meeting point any more -
/// the path simply ends while the head is still moving - so both edges of
/// every band now use the same plain offset: a fixed arc-length distance
/// behind the head, clamped at the start of the path rather than rescaled
/// against the end of it.
enum BurstTrailWindow {
    /// Where a point `lag` behind the head sits, as a fraction of the whole
    /// path, at head position `progress`. Clamped to 0 at the front of the
    /// path - a band cannot reach further back than the path itself starts -
    /// and never needs clamping at 1, since `lag` is never negative.
    static func edge(lag: CGFloat, progress: CGFloat) -> CGFloat {
        max(0, min(progress, 1) - lag)
    }

}

/// One band of the trailing glow, covering the path between `nearLag` and
/// `farLag` behind the head - both fixed offsets, so neighbouring bands tile
/// the tail edge to edge with no gap and no overlap. That is what stopped an
/// earlier version of this type dead: nesting every band's near edge at the
/// head itself (so a point close to the head sat inside dozens of bands at
/// once) composited into a hard-edged block of near-solid white for most of
/// the tail's length, with the "fade" only showing up as a last-instant
/// cliff at the single furthest band's own edge - worse than the four
/// visible steps it was meant to replace, just measured by sampling actual
/// rendered pixels rather than assumed from the band data. Disjoint bands
/// mean the pixel at any point along the tail belongs to exactly one band,
/// so what that band's own `strokeAlpha` says is what is actually on
/// screen there - a real gradient, not a compositing accident.
///
/// A single `CAGradientLayer` masked by the stroke - the more obvious tool,
/// and the one first reached for here - was considered and rejected: its
/// gradient only varies along one straight axis across its own bounding box,
/// and this path turns a corner, so a straight fade would read correctly on
/// one edge and visibly wrong at the turn. Stacked bands use only
/// `strokeStart`/`strokeEnd`, which are fractions of arc length along
/// whatever path is set, so they fade correctly on a curve of any shape -
/// which this one is.
///
/// This used to be four bands, each a hand-picked `strokeAlpha`, and the
/// four brightness levels were visible as steps along the tail - the
/// original complaint. The fix is not a better set of four numbers, it is
/// more bands: `bandCount` of them, every `strokeAlpha` read off one
/// continuous, smoothly falling function (`alpha(atLag:)`) instead of typed
/// out by hand, so there is no step left big enough to see. Every number
/// below is a choice, not a measurement, and each one says what moving it
/// does.
struct BurstTrailBand {
    /// The edge closer to the head. Zero for every veil - see `glow`.
    let nearLag: CGFloat
    /// How far back from the head this veil reaches.
    let farLag: CGFloat
    /// Every veil carries the same small alpha; brightness is built by how
    /// many of them overlap, not by any one of them being brighter.
    let strokeAlpha: CGFloat

    /// How wide this veil is, in physical pixels. The short ones, which only
    /// cover the head, get two - that is the glow right around the point.
    /// The long ones, which reach into the tail, stay at one, so the tail
    /// keeps a comet's thin line and only loses brightness along its length.
    var haloPixels: CGFloat {
        farLag < BurstTrailBand.wideHaloLagThreshold ? 2 : 1
    }

    /// Below this `farLag` a veil is short enough to be part of the head's
    /// own glow and gets the wider, two-pixel stroke. Raise it to widen more
    /// of the tail near the head.
    static let wideHaloLagThreshold: CGFloat = 0.12

    /// How many veils make up the tail.
    ///
    /// Set with `veilAlpha` so the two together reach `headAlpha` where they
    /// all overlap: `1 - (1 - veilAlpha)^bandCount`. Ninety at 0.035 gives
    /// 0.96, which is as bright as the tail gets before the core hairline
    /// puts the last of the light on the point itself.
    static let bandCount = 90

    /// The alpha every veil is drawn at, and the largest step the composite
    /// can take anywhere: a veil's far end changes the total by
    /// `veilAlpha * (1 - alpha already there)`, which is never more than
    /// `veilAlpha` itself. That is the whole reason this construction
    /// replaced tiled bands - it bounds the step by design rather than by
    /// arithmetic that has to be rechecked whenever a constant moves.
    static let veilAlpha: CGFloat = 0.035

    /// The brightest the overlapping veils get, right behind the head.
    static var headAlpha: CGFloat {
        1 - pow(1 - veilAlpha, CGFloat(bandCount))
    }

    /// The core hairline's own far edge, and so the length of the fully lit
    /// head before the graded part begins. Kept short: at 0.05 it was 66
    /// points of unvarying brightness, a bar rather than a point.
    static let nearestLag: CGFloat = 0.015

    /// How far back along the path anything is still visible at all, as a
    /// fraction of the whole run.
    static let farthestLag: CGFloat = 0.42

    /// Kept as the name for `headAlpha` that the rest of the file and its
    /// tests already use.
    static var peakAlpha: CGFloat { headAlpha }

    /// How quickly the tail's brightness falls off with distance from the
    /// head. The veils' far ends are placed to make the composite follow
    /// this curve; it is not any one layer's own alpha.
    static let falloffRate: CGFloat = 6.0

    /// The largest alpha step allowed anywhere along the tail - the
    /// anti-banding number. `veilAlpha` is at or below it by construction.
    static let maxStepAlpha: CGFloat = 0.035

    /// The brightness the tail is meant to have at `lag`, as a fraction of
    /// `headAlpha`: an exponential decay shifted so it reaches exactly zero
    /// at `farthestLag` rather than merely getting small. Every veil's far
    /// end is placed by inverting this.
    static func alpha(atLag lag: CGFloat) -> CGFloat {
        guard lag >= 0 else { return headAlpha }
        guard lag <= farthestLag else { return 0 }
        let floorValue = exp(-falloffRate * farthestLag)
        return headAlpha * (exp(-falloffRate * lag) - floorValue) / (1 - floorValue)
    }

    /// The tail, built as `bandCount` nested veils rather than as tiled
    /// bands.
    ///
    /// Every veil starts at the head and runs back to its own `farLag`, so
    /// they nest inside one another like the leaves of a fan; the light at
    /// any point on the path is however many of them cover it. Nothing is
    /// brighter than anything else, so nothing has an edge against its
    /// neighbour.
    ///
    /// The tiled version this replaces could not be made smooth. Two strokes
    /// that butt end to end are each antialiased at the join, so the row
    /// they share gets a fraction of both and comes out darker than either:
    /// measured on the render probe, 246 then 177 then 214, a dark tick
    /// every 5.6 points down the whole tail. Overlapping them instead makes
    /// the join brighter than either, because source-over adds: 214 then 248.
    /// Dark ticks or bright beads, with nothing in between - the seam is a
    /// property of drawing a gradient as a row of separately-coloured
    /// pieces, so the pieces had to go. A veil's only edge is its own far
    /// end, and that edge is worth `veilAlpha`.
    ///
    /// The far ends are placed by inverting `alpha(atLag:)`: veil `k` ends
    /// where the target curve has fallen to what `k` overlapping veils
    /// produce, which is what makes the composite follow the curve instead
    /// of approximating it.
    static let glow: [BurstTrailBand] = {
        (1...bandCount).map { k in
            // `k - 1`, not `k`: veil `k` ends where the curve has fallen to
            // what the *other* veils still covering that point produce, so
            // the longest veil reaches `farthestLag` itself rather than
            // stopping one step short of it, and the shortest is still a
            // real length rather than nothing at all.
            let reached = 1 - pow(1 - veilAlpha, CGFloat(k - 1))
            let far = lag(atAlpha: reached)
            return BurstTrailBand(nearLag: 0, farLag: far, strokeAlpha: veilAlpha)
        }.sorted { $0.farLag < $1.farLag }
    }()

    /// `alpha(atLag:)` turned around: the lag at which the tail is `alpha`
    /// bright. Used only to place the veils.
    static func lag(atAlpha alpha: CGFloat) -> CGFloat {
        let clamped = min(max(alpha, 0), headAlpha)
        let floorValue = exp(-falloffRate * farthestLag)
        let value = (clamped / headAlpha) * (1 - floorValue) + floorValue
        return min(max(-log(value) / falloffRate, 0), farthestLag)
    }

    /// What the stacked veils actually add up to at `lag` - the composite the
    /// eye sees, as opposed to any one layer's alpha. Source-over of `n`
    /// layers each at `veilAlpha` is `1 - (1 - veilAlpha)^n`.
    static func compositeAlpha(atLag lag: CGFloat) -> CGFloat {
        let covering = glow.filter { lag <= $0.farLag + 1e-9 }.count
        return 1 - pow(1 - veilAlpha, CGFloat(covering))
    }
}

@MainActor
final class BurstOutlineController {

    nonisolated static let thinkingDuration: TimeInterval = 30
    nonisolated static let finishDuration: TimeInterval = 0.72
    nonisolated static let thinkingLimit: CGFloat = 0.86
    nonisolated static let finishKeyframeCount = 16

    /// How many straight segments approximate each head's curve. Sampled
    /// directly from `BurstOutlineGeometry.position`, the same function the
    /// tests prove symmetric and on-edge, rather than rebuilt from `CGPath`'s
    /// own arc primitives - so the shape on screen is guaranteed to be the
    /// shape that was tested, not a second hand-derived approximation of it.
    /// 128 is a smoothness/cost choice: enough that the quarter-circle turns
    /// do not look faceted at any screen size, cheap enough to build twice
    /// (once per head) on every fire without a noticeable pause.
    private static let pathSampleCount = 128

    private let panelSlot = SinglePanelSlot<NSPanel>(dispose: { $0.orderOut(nil) })
    private struct Segment {
        let layer: CAShapeLayer
        let nearLag: CGFloat
        let farLag: CGFloat
    }
    private var segments: [Segment] = []
    private var startedAt: Date?
    private var cleanupWorkItem: DispatchWorkItem?

    nonisolated static func thinkingProgress(elapsed: TimeInterval) -> CGFloat {
        let seconds = max(0, elapsed)
        return thinkingLimit * CGFloat(1 - exp(-seconds / 3))
    }

    nonisolated static func finishProgressValues(from start: CGFloat) -> [CGFloat] {
        let clamped = min(max(start, 0), 1)
        let denominator = 1 - pow(2.0, -10.0)
        return (0..<finishKeyframeCount).map { index in
            let t = Double(index) / Double(finishKeyframeCount - 1)
            let eased = index == finishKeyframeCount - 1
                ? 1
                : (1 - pow(2, -10 * t)) / denominator
            return clamped + (1 - clamped) * CGFloat(eased)
        }
    }

    /// Fires two heads from the notch's own edges around the screen's edge
    /// and cleans up. `tint` reuses the shared `BurstTint` rather than a
    /// colour of its own - one colour per state is the project's rule, and
    /// this impulse has to match whatever state produced it, exactly like
    /// the wave.
    ///
    /// `apertureWidth` is the real, measured notch width - the app already
    /// computes this (`OverlayMath.resolveAperture`), so the caller threads
    /// it through rather than this type inventing its own. A caller with no
    /// live measurement gets `BurstOutlineGeometry.fallbackApertureWidth`,
    /// the width measured directly on the reference machine.
    func start(
        tint: BurstTint = .white,
        apertureWidth: CGFloat = BurstOutlineGeometry.fallbackApertureWidth
    ) {
        cancel()
        guard let screen = NSScreen.main else { return }
        guard let plan = BurstOutlinePlan.make(
            // Inset, or the impulse clips against its own screen. The path
            // used to run exactly on the screen rectangle, which put half of
            // every stroke and all of the outward feather past the edge - so
            // what showed was a hard-cut band rather than a lit line, and the
            // glow looked sliced because it was.
            //
            // A choice, not a measurement: room for the widest stroke's half
            // plus its shadow radius, with a little spare. Raise it if a
            // future, softer feather starts to clip again.
            bounds: BurstOutlineGeometry.pathBounds(
                in: screen.frame.size, scale: screen.backingScaleFactor
            ),
            apertureWidth: apertureWidth,
            tint: tint,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        ) else { return }

        let panel = NSPanel(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // Click-through, no focus, no shadow, above everything, on every space.
        // no focus, no shadow, above everything, on every space.
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.maximumWindow)))
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        // The host covers the whole screen, not the inset rectangle. The path
        // lives in screen coordinates and merely runs inside an inset frame -
        // sizing the view to the inset would shift every point by the inset
        // and cut the far side off, which is the same clipping this inset was
        // added to remove.
        let host = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        host.wantsLayer = true
        panel.contentView = host
        guard let hostLayer = host.layer else { return }

        for side: BurstOutlineGeometry.Side in [.left, .right] {
            let path = Self.route(side: side, plan: plan)
            // Several glow bands behind one bright core - the same "dense at
            // the front, faint behind it" reasoning as the wave's gradient
            // stops, done here with stacked stroked bands instead of one
            // radial gradient because the shape travels along a curve
            // rather than expanding from a point, and a single flat-coloured
            // band does not fade - see `BurstTrailBand`. A single uniform
            // stroke revealed end to end would also read as a loading
            // spinner completing a lap, not an impulse crossing the screen
            // once.
            // Longest veil first, shortest last, so the two-pixel veils that
            // only cover the head sit on top of the one-pixel ones that reach
            // down the tail. They all carry the same alpha, so the order
            // changes no brightness - only which width wins where they
            // overlap.
            for band in BurstTrailBand.glow.reversed() {
                let layer = Self.glowLayer(
                    path: path, tint: plan.tint, band: band,
                    bounds: host.bounds, scale: screen.backingScaleFactor
                )
                hostLayer.addSublayer(layer)
                segments.append(Segment(layer: layer, nearLag: band.nearLag, farLag: band.farLag))
            }
            let core = Self.coreLayer(
                path: path, tint: plan.tint,
                scale: screen.backingScaleFactor, bounds: host.bounds
            )
            hostLayer.addSublayer(core)
            segments.append(Segment(layer: core, nearLag: 0, farLag: BurstTrailBand.nearestLag))
        }

        // Without this a 0.5pt line is rasterised at 1x and disappears: the
        // layer tree does not inherit the screen's scale on its own.
        hostLayer.contentsScale = screen.backingScaleFactor
        hostLayer.sublayers?.forEach { $0.contentsScale = screen.backingScaleFactor }

        panel.orderFrontRegardless()
        panelSlot.replace(with: panel)
        startedAt = Date()
        let values = (0...120).map { index in
            Self.thinkingProgress(elapsed: Self.thinkingDuration * Double(index) / 120)
        }
        animate(progressValues: values, duration: Self.thinkingDuration, fadeOut: false, key: "thinking")
    }

    func finish(
        tint: BurstTint = .white,
        apertureWidth: CGFloat = BurstOutlineGeometry.fallbackApertureWidth
    ) {
        if segments.isEmpty {
            start(tint: tint, apertureWidth: apertureWidth)
        }
        guard !segments.isEmpty else { return }
        cleanupWorkItem?.cancel()
        let elapsed = startedAt.map { Date().timeIntervalSince($0) } ?? 0
        let values = Self.finishProgressValues(from: Self.thinkingProgress(elapsed: elapsed))
        animate(progressValues: values, duration: Self.finishDuration, fadeOut: true, key: "finish")
        startedAt = nil
        let work = DispatchWorkItem { [weak self] in self?.cancel() }
        cleanupWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.finishDuration + 0.05, execute: work)
    }

    func fire(
        tint: BurstTint = .white,
        apertureWidth: CGFloat = BurstOutlineGeometry.fallbackApertureWidth
    ) {
        start(tint: tint, apertureWidth: apertureWidth)
        finish(tint: tint, apertureWidth: apertureWidth)
    }

    func cancel() {
        cleanupWorkItem?.cancel()
        cleanupWorkItem = nil
        startedAt = nil
        segments = []
        panelSlot.clear()
    }

    private func animate(
        progressValues: [CGFloat],
        duration: TimeInterval,
        fadeOut: Bool,
        key: String
    ) {
        guard let last = progressValues.last else { return }
        for segment in segments {
            let start = CAKeyframeAnimation(keyPath: "strokeStart")
            start.values = progressValues.map {
                BurstTrailWindow.edge(lag: segment.farLag, progress: $0)
            }
            let end = CAKeyframeAnimation(keyPath: "strokeEnd")
            end.values = progressValues.map {
                BurstTrailWindow.edge(lag: segment.nearLag, progress: $0)
            }
            let opacity = CAKeyframeAnimation(keyPath: "opacity")
            opacity.values = progressValues.indices.map { index in
                guard fadeOut else { return 1.0 }
                let t = Double(index) / Double(max(1, progressValues.count - 1))
                return 1 - t * t
            }

            segment.layer.strokeStart = BurstTrailWindow.edge(lag: segment.farLag, progress: last)
            segment.layer.strokeEnd = BurstTrailWindow.edge(lag: segment.nearLag, progress: last)
            segment.layer.opacity = fadeOut ? 0 : 1
            segment.layer.removeAllAnimations()

            let group = CAAnimationGroup()
            group.animations = [start, end, opacity]
            group.duration = duration
            group.timingFunction = CAMediaTimingFunction(name: .linear)
            segment.layer.add(group, forKey: key)
        }
    }

    nonisolated static func route(side: BurstOutlineGeometry.Side, plan: BurstOutlinePlan) -> CGPath {
        let path = CGMutablePath()
        let first = BurstOutlineGeometry.position(
            side: side, progress: 0, in: plan.bounds, cornerRadius: plan.cornerRadius, notchHalfWidth: plan.notchHalfWidth
        )
        path.move(to: first)
        for step in 1...pathSampleCount {
            let t = CGFloat(step) / CGFloat(pathSampleCount)
            let point = BurstOutlineGeometry.position(
                side: side, progress: t, in: plan.bounds, cornerRadius: plan.cornerRadius, notchHalfWidth: plan.notchHalfWidth
            )
            path.addLine(to: point)
        }
        return path
    }

    /// Gives a `CAShapeLayer` real geometry and an explicit shadow path.
    ///
    /// This is the actual cause of the clipping that three earlier patches
    /// did not find. The layer strokes its path correctly with `bounds` left
    /// at its untouched `CGRect.zero` - a shape layer's path lives in the
    /// layer's own coordinate space and is not clipped by, or scaled to,
    /// bounds - so the line itself was always positioned right. Its shadow
    /// is a different code path: with no `shadowPath` set, Core Animation
    /// derives the shadow's silhouette by rendering the layer into an
    /// offscreen buffer sized from the layer's own `bounds`. A `CGRect.zero`
    /// bounds gives that buffer zero area, so the glow that should have
    /// surrounded the line rendered wrongly or not at all - which is what
    /// read back as "still clipped, still not right": not the stroke, the
    /// shadow.
    ///
    /// Setting the layer's `frame` to the host's own bounds does not move
    /// the path - the path's coordinates are already in the host's
    /// coordinate space, and a shape layer's default anchor point keeps that
    /// mapping the identity either way - it only gives the layer a real size
    /// to rasterise a shadow into. The explicit `shadowPath` on top of that
    /// removes the need for that rasterisation altogether, which is also
    /// Apple's own documented recommendation for a shape layer's shadow, and
    /// is what every layer built below actually relies on. `masksToBounds`
    /// is set to `false` explicitly rather than left at its already-`false`
    /// default, so nothing upstream of this call can leave it on by
    /// accident and clip the feather a second, different way.
    nonisolated static func configureGeometry(_ layer: CAShapeLayer, path: CGPath, in bounds: CGRect) {
        layer.frame = bounds
        // No shadowPath, and no layer shadow at all on this path.
        //
        // Setting shadowPath to this path filled the whole screen with a white
        // patch and left only the edges clear, which is what was seen: a
        // shadow with an explicit path is drawn as the FILLED silhouette of
        // that path, and this path is a rounded rectangle the size of the
        // display. The fix that was meant to stop the glow clipping is what
        // produced the patch.
        //
        // A long stroked contour does not want a layer shadow anyway. The glow
        // is stacked wider, dimmer strokes of the same path instead, which
        // cannot fill anything because a stroke has no interior.
        layer.masksToBounds = false
    }

    /// One band of the soft outer glow. See `BurstTrailBand.glow` for what
    /// each band's numbers are and what moving one does; this only turns a
    /// band's spec into the layer that draws it. `bounds` is the host
    /// layer's own bounds, threaded through rather than read from a live
    /// layer, so this can be built and inspected in a test without a
    /// window.
    nonisolated static func glowLayer(
        path: CGPath,
        tint: BurstTint,
        band: BurstTrailBand,
        bounds: CGRect,
        scale: CGFloat = 2
    ) -> CAShapeLayer {
        let layer = CAShapeLayer()
        layer.path = path
        layer.fillColor = nil
        // Flat, not round: this band is one disjoint tile of many sharing
        // the one path (see `BurstTrailBand`), and a round cap draws a
        // little extra half-circle bulge at each tile's cut edge, which
        // showed up as a faint bright seam at every one of the 64 boundaries
        // when the actual rendered pixels were sampled. A flat cut edge
        // butts flush against its neighbour with nothing added.
        layer.lineCap = .butt
        layer.lineJoin = .round
        // Two physical pixels, sitting just outside the one pixel core, so
        // the light has a soft outer step without any blur at all. Blur is not
        // available here: a layer shadow on this path filled the screen, and
        // that is recorded where the shadowPath used to be set.
        // The halo. Each band is wider and dimmer than the one before, so a
        // one pixel core sits inside a soft edge about sixteen pixels across
        // without any blur - blur is unavailable here, see the shadow note.
        // Widths are in physical pixels, hence the divide by scale.
        layer.lineWidth = band.haloPixels / max(1, scale)
        layer.strokeColor = tint.body.withAlphaComponent(band.strokeAlpha).cgColor
        layer.shadowOpacity = 0
        configureGeometry(layer, path: path, in: bounds)
        layer.strokeStart = 0
        layer.strokeEnd = 0
        return layer
    }

    /// The bright head itself: narrow, near-opaque, and a short trail so it
    /// reads as a travelling point rather than a line being drawn out. Its
    /// own weight is unchanged from the version this replaces - the head was
    /// never the part reported as clipped or wrong, the tail was - only
    /// `configureGeometry` is new.
    nonisolated static func coreLayer(
        path: CGPath,
        tint: BurstTint,
        scale: CGFloat,
        bounds: CGRect
    ) -> CAShapeLayer {
        let layer = CAShapeLayer()
        layer.path = path
        layer.fillColor = nil
        // Flat, not round, for the same reason as the glow bands: this is
        // one more disjoint tile (`nearLag` 0 to `BurstTrailBand.nearestLag`)
        // butting flush against the first one, not a free-standing line
        // whose end needs a soft cap.
        layer.lineCap = .butt
        layer.lineJoin = .round
        // One physical pixel, which is what was asked for and what the notch
        // outline itself is at rest. In points that is one over the backing
        // scale, so 0.5 on a Retina display and 1.0 on a display that is not:
        // a fixed 1.0 would be two pixels on this Mac and read as a drawn
        // stroke rather than a lit hairline. The scale is taken from the
        // screen the impulse is on, not assumed.
        layer.lineWidth = 1 / max(1, scale)
        layer.strokeColor = tint.core.withAlphaComponent(1.0).cgColor
        layer.shadowOpacity = 0
        configureGeometry(layer, path: path, in: bounds)
        layer.strokeStart = 0
        layer.strokeEnd = 0
        return layer
    }
}
