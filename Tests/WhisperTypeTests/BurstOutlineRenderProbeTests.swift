import XCTest
import AppKit
@testable import AEDWhisper

/// Renders the edge impulse into a PNG so somebody can look at it.
///
/// Six attempts at this animation were made without anybody seeing it, and
/// every one was wrong in a way the description could not close. A layer tree
/// can be drawn into a bitmap without a window, so there is no good reason to
/// keep guessing.
final class BurstOutlineRenderProbeTests: XCTestCase {

    /// One frozen instant of the travel, rendered into `root`. Each band is
    /// disjoint from its neighbours - `BurstTrailWindow.edge` applied to its
    /// own `nearLag` and `farLag` - so freezing them at a shared `progress`
    /// reproduces exactly what `addSegmentTravel` animates towards over
    /// time, not an approximation of it.
    private func renderFrame(
        progress: CGFloat,
        opacity: CGFloat = 1,
        plan: BurstOutlinePlan,
        into root: CALayer,
        scale: CGFloat
    ) {
        for side: BurstOutlineGeometry.Side in [.left, .right] {
            let path = BurstOutlineController.route(side: side, plan: plan)
            for band in BurstTrailBand.glow.reversed() {
                let l = BurstOutlineController.glowLayer(
                    path: path, tint: plan.tint, band: band, bounds: root.bounds, scale: scale
                )
                l.strokeEnd = BurstTrailWindow.edge(lag: band.nearLag, progress: progress)
                l.strokeStart = BurstTrailWindow.edge(lag: band.farLag, progress: progress)
                l.opacity = Float(opacity)
                l.contentsScale = scale
                root.addSublayer(l)
            }
            let core = BurstOutlineController.coreLayer(path: path, tint: plan.tint, scale: scale, bounds: root.bounds)
            core.strokeEnd = BurstTrailWindow.edge(lag: 0, progress: progress)
            core.strokeStart = BurstTrailWindow.edge(lag: BurstTrailBand.nearestLag, progress: progress)
            core.opacity = Float(opacity)
            core.contentsScale = scale
            root.addSublayer(core)
        }
    }

    private func write(root: CALayer, size: CGSize, scale: CGFloat, to out: String) throws {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        )!
        let ctx = NSGraphicsContext(bitmapImageRep: rep)!
        ctx.cgContext.scaleBy(x: scale, y: scale)
        root.render(in: ctx.cgContext)
        try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
        print("RENDERED \(out)")
    }

    /// Renders the single instant the six earlier attempts were each judged
    /// (or not judged) on, to the exact path asked for.
    func testRenderOutlineToPNG() throws {
        guard ProcessInfo.processInfo.environment["TINYVOICE_PROBE"] == "1",
              let out = ProcessInfo.processInfo.environment["TINYVOICE_RENDER_OUT"] else {
            throw XCTSkip("set TINYVOICE_PROBE=1 and TINYVOICE_RENDER_OUT=<path.png>")
        }
        let size = CGSize(width: 1728, height: 1117)  // the reference display, measured
        let full = CGRect(origin: .zero, size: size)
        let inset = BurstOutlineGeometry.pathBounds(in: size, scale: 2)
        let radius = BurstOutlineGeometry.cornerRadius(for: inset)
        let plan = BurstOutlinePlan(
            bounds: inset,
            cornerRadius: radius,
            notchHalfWidth: BurstOutlineGeometry.fallbackApertureWidth / 2,
            travelLength: BurstOutlineGeometry.travelLength(
                in: inset, cornerRadius: radius, notchHalfWidth: BurstOutlineGeometry.fallbackApertureWidth / 2
            ),
            tint: .white
        )

        let root = CALayer()
        root.frame = full
        root.backgroundColor = NSColor.black.cgColor
        root.contentsScale = 2
        renderFrame(progress: 0.55, plan: plan, into: root, scale: 2)
        try write(root: root, size: size, scale: 2, to: out)
    }

    /// The single frame above is one instant; motion is only judged across
    /// several of them. This writes one PNG per progress value alongside the
    /// path from `TINYVOICE_RENDER_OUT`, each with its own `_pNN` suffix, so
    /// the run from the notch's edge to the point where it fades out can be
    /// read frame by frame rather than guessed at from a single freeze.
    func testRenderOutlineProgressionToPNGs() throws {
        guard ProcessInfo.processInfo.environment["TINYVOICE_PROBE"] == "1",
              let out = ProcessInfo.processInfo.environment["TINYVOICE_RENDER_OUT"] else {
            throw XCTSkip("set TINYVOICE_PROBE=1 and TINYVOICE_RENDER_OUT=<path.png>")
        }
        let size = CGSize(width: 1728, height: 1117)  // the reference display, measured
        let full = CGRect(origin: .zero, size: size)
        let inset = BurstOutlineGeometry.pathBounds(in: size, scale: 2)
        let radius = BurstOutlineGeometry.cornerRadius(for: inset)
        let plan = BurstOutlinePlan(
            bounds: inset,
            cornerRadius: radius,
            notchHalfWidth: BurstOutlineGeometry.fallbackApertureWidth / 2,
            travelLength: BurstOutlineGeometry.travelLength(
                in: inset, cornerRadius: radius, notchHalfWidth: BurstOutlineGeometry.fallbackApertureWidth / 2
            ),
            tint: .white
        )

        let url = URL(fileURLWithPath: out)
        let stem = url.deletingPathExtension().path
        let ext = url.pathExtension.isEmpty ? "png" : url.pathExtension

        for progress: CGFloat in [0.02, 0.15, 0.35, 0.55, 0.75, 0.92, 1.0] {
            let root = CALayer()
            root.frame = full
            root.backgroundColor = NSColor.black.cgColor
            root.contentsScale = 2
            renderFrame(progress: progress, plan: plan, into: root, scale: 2)
            let tag = Int((progress * 100).rounded())
            try write(root: root, size: size, scale: 2, to: "\(stem)_p\(tag)." + ext)
        }
    }

    func testRenderCometTintsToPNGs() throws {
        guard ProcessInfo.processInfo.environment["TINYVOICE_PROBE"] == "1",
              let out = ProcessInfo.processInfo.environment["TINYVOICE_RENDER_OUT"] else {
            throw XCTSkip("set TINYVOICE_PROBE=1 and TINYVOICE_RENDER_OUT=<path.png>")
        }
        let size = CGSize(width: 1728, height: 1117)
        let full = CGRect(origin: .zero, size: size)
        let inset = BurstOutlineGeometry.pathBounds(in: size, scale: 2)
        let radius = BurstOutlineGeometry.cornerRadius(for: inset)
        let url = URL(fileURLWithPath: out)
        let stem = url.deletingPathExtension().path
        let ext = url.pathExtension.isEmpty ? "png" : url.pathExtension

        for (name, tint): (String, BurstTint) in [
            ("white", .white), ("violet", .violet), ("gold", .gold)
        ] {
            let plan = BurstOutlinePlan(
                bounds: inset,
                cornerRadius: radius,
                notchHalfWidth: BurstOutlineGeometry.fallbackApertureWidth / 2,
                travelLength: BurstOutlineGeometry.travelLength(
                    in: inset,
                    cornerRadius: radius,
                    notchHalfWidth: BurstOutlineGeometry.fallbackApertureWidth / 2
                ),
                tint: tint
            )
            let root = CALayer()
            root.frame = full
            root.backgroundColor = NSColor.black.cgColor
            root.contentsScale = 2
            renderFrame(progress: 0.55, plan: plan, into: root, scale: 2)
            try write(root: root, size: size, scale: 2, to: "\(stem)_\(name)." + ext)
        }
    }

    func testRenderCometLifecycleFrames() throws {
        guard ProcessInfo.processInfo.environment["TINYVOICE_PROBE"] == "1",
              let out = ProcessInfo.processInfo.environment["TINYVOICE_RENDER_OUT"] else {
            throw XCTSkip("set TINYVOICE_PROBE=1 and TINYVOICE_RENDER_OUT=<path.png>")
        }
        let size = CGSize(width: 1728, height: 1117)
        let full = CGRect(origin: .zero, size: size)
        let inset = BurstOutlineGeometry.pathBounds(in: size, scale: 1)
        let radius = BurstOutlineGeometry.cornerRadius(for: inset)
        let plan = BurstOutlinePlan(
            bounds: inset,
            cornerRadius: radius,
            notchHalfWidth: BurstOutlineGeometry.fallbackApertureWidth / 2,
            travelLength: BurstOutlineGeometry.travelLength(
                in: inset,
                cornerRadius: radius,
                notchHalfWidth: BurstOutlineGeometry.fallbackApertureWidth / 2
            ),
            tint: .white
        )
        let url = URL(fileURLWithPath: out)
        let stem = url.deletingPathExtension().path
        let ext = url.pathExtension.isEmpty ? "png" : url.pathExtension
        let thinking = (0..<45).map {
            BurstOutlineController.thinkingProgress(elapsed: Double($0) / 10)
        }
        let finish = BurstOutlineController.finishProgressValues(from: thinking.last ?? 0)
        let frames: [(CGFloat, CGFloat)] = thinking.map { ($0, 1) }
            + finish.enumerated().map { index, progress in
                let t = CGFloat(index) / CGFloat(max(1, finish.count - 1))
                return (progress, 1 - t * t)
            }

        for (index, frame) in frames.enumerated() {
            let root = CALayer()
            root.frame = full
            root.backgroundColor = NSColor.black.cgColor
            root.contentsScale = 1
            renderFrame(progress: frame.0, opacity: frame.1, plan: plan, into: root, scale: 1)
            try write(
                root: root,
                size: size,
                scale: 1,
                to: String(format: "%@_frame%03d.%@", stem, index, ext)
            )
        }
    }

}
