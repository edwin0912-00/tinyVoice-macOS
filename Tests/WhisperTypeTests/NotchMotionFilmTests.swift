import XCTest
import AppKit
@testable import AEDWhisper

/// Renders the panel's motion as frames, so it can be watched rather than
/// described.
///
///   TINYVOICE_PROBE=1 TINYVOICE_FILM_OUT=/path/frames swift test --filter NotchMotionFilmTests
@MainActor
final class NotchMotionFilmTests: XCTestCase {

    private let notchWidth: CGFloat = 185
    private let notchHeight: CGFloat = 32
    private let pad: CGFloat = 40

    private func stage(_ controller: NotchAssistantPanelController,
                       height: CGFloat,
                       frame: (CGContext) -> CGSize,
                       to path: String) throws {
        let probe = CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let full = controller.debugRenderContent(into: probe, notchWidth: notchWidth)
        let stageSize = CGSize(width: NotchAssistantPanelController.width + pad * 2,
                               height: full.height + pad * 2 + notchHeight)
        let scale: CGFloat = 2
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(stageSize.width * scale), pixelsHigh: Int(stageSize.height * scale),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let gc = NSGraphicsContext(bitmapImageRep: rep) else { XCTFail("no bitmap"); return }
        let ctx = gc.cgContext
        ctx.scaleBy(x: scale, y: scale)
        // The desktop behind it, and the notch itself.
        ctx.setFillColor(NSColor(calibratedWhite: 0.55, alpha: 1).cgColor)
        ctx.fill(CGRect(origin: .zero, size: stageSize))
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.fill(CGRect(x: (stageSize.width - notchWidth) / 2, y: stageSize.height - notchHeight,
                        width: notchWidth, height: notchHeight))
        ctx.saveGState()
        // CoreGraphics counts upward, so the panel's own origin is its
        // bottom-left corner: the notch's bottom edge minus this frame's
        // height. Getting this wrong drew the panel upward, off the stage.
        ctx.translateBy(x: pad, y: stageSize.height - notchHeight - height)
        _ = frame(ctx)
        ctx.restoreGState()
        try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
    }

    private func makeWatches() -> NotchAssistantPanelController {
        let c = NotchAssistantPanelController()
        c.apertureProvider = { CGRect(x: 771, y: 1085, width: 185, height: 32) }
        c.present(.transcript([
            NotchTranscriptRow(speaker: "Надя", text: "давай перенесемо запуск на пʼятницю"),
            NotchTranscriptRow(speaker: "You", text: "іменування зроблю до четверга"),
            NotchTranscriptRow(speaker: "Надя", text: "а клієнтам показуємо коли?")
        ]))
        // The OS material cannot render offscreen and paints over everything
        // when asked to - see `debugHideMaterial`. What is left is the panel's
        // own base fill, its shape, its text and its motion.
        c.debugHideMaterial()
        return c
    }

    func testRenderMotionFilm() throws {
        guard ProcessInfo.processInfo.environment["TINYVOICE_PROBE"] == "1",
              let out = ProcessInfo.processInfo.environment["TINYVOICE_FILM_OUT"] else {
            throw XCTSkip("set TINYVOICE_PROBE=1 and TINYVOICE_FILM_OUT=<directory>")
        }
        try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
        let frames = 36
        let sizingProbe = CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let fullHeight = makeWatches().debugRenderContent(into: sizingProbe, notchWidth: notchWidth).height

        // 1. The panel opening out of the notch.
        for i in 0...frames {
            let p = CGFloat(i) / CGFloat(frames)
            let c = makeWatches()
            let openHeight = max(1, fullHeight * NotchAssistantPanelController.debugEase(p, curve: NotchAssistantPanelController.revealCurve))
            try stage(c, height: openHeight, frame: { ctx in
                c.debugRenderRevealFrame(into: ctx, notchWidth: notchWidth, progress: p)
            }, to: String(format: "%@/reveal-%03d.png", out, i))
        }

        // 2. A new line arriving from the left.
        for i in 0...frames {
            let p = CGFloat(i) / CGFloat(frames)
            let c = makeWatches()
            try stage(c, height: fullHeight, frame: { ctx in
                c.debugRenderArrivalFrame(into: ctx, notchWidth: notchWidth, progress: p, from: .left)
            }, to: String(format: "%@/arrive-left-%03d.png", out, i))
        }

        // 3. A revised partial arriving from the right.
        for i in 0...frames {
            let p = CGFloat(i) / CGFloat(frames)
            let c = makeWatches()
            try stage(c, height: fullHeight, frame: { ctx in
                c.debugRenderArrivalFrame(into: ctx, notchWidth: notchWidth, progress: p, from: .right)
            }, to: String(format: "%@/arrive-right-%03d.png", out, i))
        }
        print("FILM WRITTEN \(out)")
    }
}
