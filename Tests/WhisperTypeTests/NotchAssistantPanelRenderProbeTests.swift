import XCTest
import AppKit
@testable import AEDWhisper

/// Renders the panel under the notch to a PNG so somebody can look at it.
///
/// The same reason the comet has a render probe: six blind attempts at an
/// animation were each wrong in a way a description could not close. A
/// panel that is only ever seen live during a real meeting is a panel that
/// nobody has actually looked at before shipping it.
///
///   TINYVOICE_PROBE=1 TINYVOICE_RENDER_OUT=/path/notch.png swift test --filter NotchAssistantPanelRenderProbeTests
@MainActor
final class NotchAssistantPanelRenderProbeTests: XCTestCase {

    /// Composes the picture by hand: a mid-grey stage, a black notch, then
    /// the panel's own layer tree rendered straight from its window. Three
    /// earlier versions of this each showed less than the last - text on
    /// nothing, then bare grey - because a view moved out of its window has
    /// no layers to render. The panel renders itself now.
    private func write(_ controller: NotchAssistantPanelController, to path: String) throws {
        let notchWidth: CGFloat = 185, notchHeight: CGFloat = 32, pad: CGFloat = 40
        let panelWidth = NotchAssistantPanelController.width
        // Probe the size first with a throwaway context.
        let probe = CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let size = controller.debugRenderContent(into: probe, notchWidth: notchWidth)

        let calloutPlacement = controller.debugCalloutPlacement()
        let contentMinY = min(0, calloutPlacement?.minY ?? 0)
        let contentMaxY = max(size.height, calloutPlacement?.maxY ?? size.height)
        let mainY = pad - contentMinY
        let stage = CGSize(
            width: max(panelWidth, calloutPlacement?.maxX ?? panelWidth) + pad * 2,
            height: max(mainY + size.height + notchHeight, pad + contentMaxY - contentMinY) + pad
        )
        let scale: CGFloat = 2
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(stage.width * scale), pixelsHigh: Int(stage.height * scale),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let gc = NSGraphicsContext(bitmapImageRep: rep) else { XCTFail("no bitmap"); return }
        let ctx = gc.cgContext
        ctx.scaleBy(x: scale, y: scale)
        // stage
        ctx.setFillColor(NSColor(calibratedWhite: 0.62, alpha: 1).cgColor)
        ctx.fill(CGRect(origin: .zero, size: stage))
        // notch, top centre (CG y grows upward)
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.fill(CGRect(x: pad + (panelWidth - notchWidth) / 2, y: mainY + size.height, width: notchWidth, height: notchHeight))
        // panel, flush under the notch
        ctx.saveGState()
        ctx.translateBy(x: pad, y: mainY)
        controller.debugRenderContent(into: ctx, notchWidth: notchWidth)
        ctx.restoreGState()
        if let calloutPlacement {
            ctx.saveGState()
            ctx.translateBy(x: pad + calloutPlacement.minX, y: mainY + calloutPlacement.minY)
            controller.debugRenderCallout(into: ctx)
            ctx.restoreGState()
        }
        try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
        print("RENDERED \(path) \(Int(size.width))x\(Int(size.height))")
    }

    /// Historical comparison for the rejected masked design. Production now
    /// uses the system glass with no custom mask; its approved evidence is the
    /// live screenshot, not this headless image.
    func testRenderShapeAndFeather() throws {
        guard ProcessInfo.processInfo.environment["TINYVOICE_PROBE"] == "1",
              let out = ProcessInfo.processInfo.environment["TINYVOICE_RENDER_OUT"] else {
            throw XCTSkip("set TINYVOICE_PROBE=1 and TINYVOICE_RENDER_OUT=<path.png>")
        }
        let stem = (out as NSString).deletingPathExtension
        let notchWidth: CGFloat = 185, notchHeight: CGFloat = 32, pad: CGFloat = 40
        let size = CGSize(width: NotchAssistantPanelController.width, height: 138)
        let stage = CGSize(width: size.width + pad * 2, height: size.height + pad * 2 + notchHeight)

        let root = CALayer()
        root.frame = CGRect(origin: .zero, size: stage)
        root.backgroundColor = NSColor(calibratedWhite: 0.62, alpha: 1).cgColor
        let notch = CALayer()
        notch.frame = CGRect(x: (stage.width - notchWidth) / 2, y: stage.height - notchHeight, width: notchWidth, height: notchHeight)
        notch.backgroundColor = NSColor.black.cgColor
        root.addSublayer(notch)

        // The panel: base fill in the panel's own colour, cut by the outline,
        // and the outline itself faded by the feather - rendered flat rather
        // than as nested masks, which is the same picture without the
        // renderer's blind spot.
        let outline = NotchAssistantPanelController.outlinePath(size: size, notchWidth: notchWidth)
        let fill = CAShapeLayer()
        fill.frame = CGRect(x: pad, y: stage.height - notchHeight - size.height, width: size.width, height: size.height)
        fill.path = outline
        fill.fillColor = NSColor(calibratedRed: 0.02, green: 0.02, blue: 0.03, alpha: 0.82).cgColor
        // The feather, applied as a gradient *fill* over the shape rather than
        // as a mask: grey (the stage) fading in from the bottom over the same
        // fraction, clipped to the outline.
        let feather = CAGradientLayer()
        feather.frame = fill.bounds
        feather.colors = [NSColor.clear.cgColor, NSColor.clear.cgColor, NSColor(calibratedWhite: 0.62, alpha: 1).cgColor]
        feather.locations = [0, NSNumber(value: Double(1 - NotchAssistantPanelController.featherFraction)), 1]
        feather.startPoint = CGPoint(x: 0.5, y: 1); feather.endPoint = CGPoint(x: 0.5, y: 0)
        let clip = CAShapeLayer(); clip.path = outline; clip.frame = fill.bounds
        feather.mask = clip
        fill.addSublayer(feather)
        root.addSublayer(fill)

        let scale: CGFloat = 2
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(stage.width * scale), pixelsHigh: Int(stage.height * scale),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let gc = NSGraphicsContext(bitmapImageRep: rep) else { XCTFail("no bitmap"); return }
        gc.cgContext.scaleBy(x: scale, y: scale)
        root.render(in: gc.cgContext)
        let path = stem + "-shape.png"
        try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
        print("RENDERED \(path)")
    }

    func testRenderTranscriptAndObservations() throws {
        guard ProcessInfo.processInfo.environment["TINYVOICE_PROBE"] == "1",
              let out = ProcessInfo.processInfo.environment["TINYVOICE_RENDER_OUT"] else {
            throw XCTSkip("set TINYVOICE_PROBE=1 and TINYVOICE_RENDER_OUT=<path.png>")
        }
        let stem = (out as NSString).deletingPathExtension

        let transcript = NotchAssistantPanelController()
        transcript.apertureProvider = { CGRect(x: 771, y: 1085, width: 185, height: 32) }
        transcript.present(.transcript([
            NotchTranscriptRow(speaker: "Надя", text: "давай перенесемо запуск на пʼятницю"),
            NotchTranscriptRow(speaker: "You", text: "іменування зроблю до четверга"),
            NotchTranscriptRow(speaker: "Надя", text: "а клієнтам показуємо коли?")
        ]))
        try write(transcript, to: stem + "-transcript.png")

        let observations = NotchAssistantPanelController()
        observations.apertureProvider = { CGRect(x: 771, y: 1085, width: 185, height: 32) }
        let answerState = NotchAssistantPanelModel.previewState()
        observations.present(answerState)
        try write(observations, to: stem + "-observations.png")

        // Answers with nothing to say yet - the state that used to be
        // indistinguishable from Watches.
        let listening = NotchAssistantPanelController()
        listening.apertureProvider = { CGRect(x: 771, y: 1085, width: 185, height: 32) }
        guard case .answers(let answerTranscript, _) = answerState else { return XCTFail("preview is not Answers") }
        listening.present(.answers(transcript: answerTranscript, callouts: []))
        try write(listening, to: stem + "-answers-empty.png")
    }
}
