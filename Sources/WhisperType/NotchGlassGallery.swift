import AppKit
import CoreGraphics

/// Renders the panel's glass on the live compositor, in every state the SDK
/// can put it in, and captures what the screen actually shows.
///
/// Nothing else can do this. `NSGlassEffectView` draws only under a real
/// compositor: rendered into a bitmap it paints an opaque light rectangle
/// (measured 5 September), and any picture of it drawn by hand - CSS, a
/// gradient, a stand-in - proves only that the stand-in was drawn. The owner
/// asked for the real thing, so this runs inside the real app, over the real
/// desktop, and reads the pixels back through screen capture, which the app
/// is already allowed to do for the system-audio tap.
///
/// Launch: `open -a tinyVoice --env TINYVOICE_GLASS_GALLERY=/some/dir`.
/// Writes one PNG per variant and `DONE` when finished. Never runs otherwise.
@MainActor
enum NotchGlassGallery {
    static let environmentKey = "TINYVOICE_GLASS_GALLERY"

    struct Variant {
        let name: String
        let clear: Bool
        let tint: NSColor?
        let dressed: Bool
        var baseFill: Bool = true
        var light: Bool = false
        var brightBackdrop: Bool = false
    }

    /// Every knob the SDK gives: two styles, a tint or none - crossed with
    /// the app's own dressing (feather, rim light, pour) on or off. The last
    /// entry is what ships today.
    static let variants: [Variant] = [
        // Variant 02 as it ships now, and its developments.
        Variant(name: "02a-clear-untinted-desk", clear: true, tint: nil, dressed: true, baseFill: false),
        Variant(name: "02b-clear-untinted-bright", clear: true, tint: nil, dressed: true, baseFill: false, brightBackdrop: true),
        Variant(name: "02c-clear-tint015-bright", clear: true, tint: NSColor(calibratedRed: 0.02, green: 0.02, blue: 0.04, alpha: 0.15), dressed: true, baseFill: false, brightBackdrop: true),
        Variant(name: "02d-clear-tint015-desk", clear: true, tint: NSColor(calibratedRed: 0.02, green: 0.02, blue: 0.04, alpha: 0.15), dressed: true, baseFill: false),
        Variant(name: "02e-clear-tint030-bright", clear: true, tint: NSColor(calibratedRed: 0.02, green: 0.02, blue: 0.04, alpha: 0.30), dressed: true, baseFill: false, brightBackdrop: true),
        Variant(name: "02f-clear-light-appearance-bright", clear: true, tint: nil, dressed: true, baseFill: false, light: true, brightBackdrop: true),
    ]

    static func runIfRequested(panel: NotchAssistantPanelController) {
        guard let dir = ProcessInfo.processInfo.environment[environmentKey], !dir.isEmpty else { return }
        Task { @MainActor in
            await run(into: URL(fileURLWithPath: dir, isDirectory: true), panel: panel)
        }
    }

    private static func run(into dir: URL, panel: NotchAssistantPanelController) async {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        DebugLogger.shared.log("glass gallery: starting into \(dir.path)", source: "Gallery")
        // Let the overlay measure the notch and the desktop settle.
        try? await Task.sleep(nanoseconds: 2_000_000_000)

        panel.present(.transcript([
            NotchTranscriptRow(speaker: "Надя", text: "давай перенесемо запуск на пʼятницю"),
            NotchTranscriptRow(speaker: "You", text: "іменування зроблю до четверга"),
            NotchTranscriptRow(speaker: "Надя", text: "а клієнтам показуємо коли?")
        ]))
        try? await Task.sleep(nanoseconds: 1_200_000_000)

        let backdrop = makeBrightBackdrop(under: panel.debugScreenFrame)
        for variant in variants {
            if variant.brightBackdrop { backdrop.orderFront(nil) } else { backdrop.orderOut(nil) }
            panel.debugSetAppearance(light: variant.light)
            panel.debugSetGlass(clear: variant.clear, tint: variant.tint)
            panel.debugSetDressing(variant.dressed)
            panel.debugSetBaseFill(variant.baseFill)
            try? await Task.sleep(nanoseconds: 900_000_000)
            capture(around: panel.debugScreenFrame, to: dir.appendingPathComponent("\(variant.name).png"))
        }

        // Back to what ships, then the button and the hints.
        panel.debugSetAppearance(light: false)
        panel.debugSetGlass(clear: true, tint: nil)
        panel.debugSetDressing(true)
        panel.debugSetBaseFill(false)
        // The button and the hints over the real desktop - the app as it is.
        backdrop.orderOut(nil)
        try? await Task.sleep(nanoseconds: 700_000_000)
        // The notch and its neighbourhood: the button beside it, the hint
        // under it, the top of the panel. Not the panel's whole frame - when
        // the panel is collapsed its frame is nowhere useful.
        func aroundAll() -> CGRect {
            guard let notch = panel.resolvedAperture() else { return panel.debugScreenFrame }
            return CGRect(x: notch.minX - 260, y: notch.minY - 150, width: notch.width + 520, height: notch.height + 158)
        }
        capture(around: aroundAll(), to: dir.appendingPathComponent("03a-button-idle.png"))
        panel.accessory.debugCaptureButtonAlone(to: dir.appendingPathComponent("03a-button-alone.png"))
        panel.accessory.debugSetHover(true)
        try? await Task.sleep(nanoseconds: 600_000_000)
        capture(around: aroundAll(), to: dir.appendingPathComponent("03b-button-hover-hide.png"))
        panel.accessory.debugToggle()
        try? await Task.sleep(nanoseconds: 900_000_000)
        panel.flashHint("Ти казав 27 серпня: спершу внутрішньо", importance: 1.0)
        try? await Task.sleep(nanoseconds: 700_000_000)
        capture(around: aroundAll(), to: dir.appendingPathComponent("03c-collapsed-with-hint.png"))
        panel.accessory.debugSetHover(false)
        try? await Task.sleep(nanoseconds: 3_500_000_000)
        capture(around: aroundAll(), to: dir.appendingPathComponent("03d-collapsed-quiet.png"))
        panel.accessory.debugSetHover(true)
        try? await Task.sleep(nanoseconds: 500_000_000)
        capture(around: aroundAll(), to: dir.appendingPathComponent("03e-button-hover-show.png"))
        panel.accessory.debugToggle()
        panel.accessory.debugSetHover(false)
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        capture(around: aroundAll(), to: dir.appendingPathComponent("03f-restored.png"))
        // One wide frame of the top of the screen, panel open and the button
        // beside the notch, so the menu bar's own items are in the picture.
        if let notch = panel.resolvedAperture(), let screen = NotchAssistantPanelController.notchScreen() {
            let top = CGRect(x: screen.frame.minX, y: notch.minY - 240, width: screen.frame.width, height: 240 + notch.height)
            capture(around: top, to: dir.appendingPathComponent("04-top-of-screen.png"))
        }
        backdrop.orderOut(nil)
        // The one thing only the container can show: two glass shapes that
        // merge into one as they approach. Spacing is the container's own
        // knob; the distance is walked from apart to touching.
        await captureMerge(near: panel.debugScreenFrame, into: dir)

        panel.present(.hidden)
        try? "done\n".write(to: dir.appendingPathComponent("DONE"), atomically: true, encoding: .utf8)
        DebugLogger.shared.log("glass gallery: finished", source: "Gallery")
    }

    // MARK: - A bright backdrop

    /// A window behind the panel with hard edges and saturated colour, so
    /// the material has something to bend. A dark movie frame - the desktop
    /// on the first run - made every variant look like the same smoke.
    private static func makeBrightBackdrop(under frame: CGRect) -> NSWindow {
        let rect = frame.insetBy(dx: -120, dy: -120)
        let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        window.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue - 1)
        window.isOpaque = true
        window.backgroundColor = .white
        let content = NSView(frame: CGRect(origin: .zero, size: rect.size))
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor.white.cgColor
        let colours: [NSColor] = [
            NSColor(calibratedRed: 0.10, green: 0.45, blue: 0.95, alpha: 1),
            NSColor(calibratedRed: 0.95, green: 0.30, blue: 0.25, alpha: 1),
            NSColor(calibratedRed: 0.98, green: 0.80, blue: 0.10, alpha: 1),
            NSColor(calibratedRed: 0.15, green: 0.75, blue: 0.45, alpha: 1)
        ]
        let stripe = rect.width / CGFloat(colours.count * 2)
        for (index, colour) in colours.enumerated() {
            let bar = NSView(frame: CGRect(x: CGFloat(index * 2) * stripe + stripe * 0.5, y: 0, width: stripe, height: rect.height))
            bar.wantsLayer = true
            bar.layer?.backgroundColor = colour.cgColor
            content.addSubview(bar)
        }
        let text = NSTextField(labelWithString: "Liquid Glass · macOS 26 · tinyVoice · Liquid Glass · macOS 26")
        text.font = NSFont.systemFont(ofSize: 34, weight: .heavy)
        text.textColor = .black
        text.frame = CGRect(x: 20, y: rect.height * 0.55, width: rect.width - 40, height: 48)
        content.addSubview(text)
        window.contentView = content
        return window
    }

    // MARK: - The merge demo

    private static func captureMerge(near frame: CGRect, into dir: URL) async {
        guard #available(macOS 26.0, *) else { return }
        let window = NSPanel(contentRect: CGRect(x: frame.minX, y: frame.minY - 140, width: frame.width, height: 110),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.level = .statusBar
        let container = NSGlassEffectContainerView(frame: CGRect(origin: .zero, size: window.frame.size))
        container.spacing = 40
        let host = NSView(frame: container.bounds)
        container.contentView = host
        window.contentView = container

        func capsule(_ text: String, colour: NSColor, x: CGFloat, width: CGFloat) -> NSGlassEffectView {
            let glass = NSGlassEffectView(frame: CGRect(x: x, y: 30, width: width, height: 44))
            glass.cornerRadius = 22
            glass.tintColor = NSColor(calibratedRed: 0.05, green: 0.05, blue: 0.07, alpha: 0.16)
            let label = NSTextField(labelWithString: text)
            label.font = NSFont.systemFont(ofSize: 14.5, weight: .medium)
            label.textColor = NSColor(calibratedWhite: 1, alpha: 0.96)
            label.frame = CGRect(x: 18, y: 12, width: width - 36, height: 20)
            let dot = NSView(frame: CGRect(x: 8, y: 19, width: 6, height: 6))
            dot.wantsLayer = true
            dot.layer?.backgroundColor = colour.cgColor
            dot.layer?.cornerRadius = 3
            let content = NSView(frame: glass.bounds)
            content.addSubview(dot)
            content.addSubview(label)
            glass.contentView = content
            return glass
        }
        let a = capsule("іменування зроблю до четверга", colour: NotchAssistantPanelController.youColour, x: 0, width: 250)
        let b = capsule("а клієнтам показуємо коли?", colour: NotchAssistantPanelController.guestColour, x: 0, width: 230)
        host.addSubview(a); host.addSubview(b)
        window.orderFrontRegardless()

        for (index, gap) in [80.0, 40.0, 16.0, 4.0].enumerated() {
            let total = a.frame.width + gap + b.frame.width
            let startX = (window.frame.width - total) / 2
            a.frame.origin.x = startX
            b.frame.origin.x = startX + a.frame.width + gap
            try? await Task.sleep(nanoseconds: 900_000_000)
            capture(around: window.frame, to: dir.appendingPathComponent(String(format: "1%d-merge-gap-%02d.png", index + 1, Int(gap))))
        }
        window.orderOut(nil)
    }

    // MARK: - Capture

    /// Reads the screen around `frame` (AppKit coordinates, bottom-left
    /// origin) through the window server, with a margin so the notch and the
    /// desktop around the panel are in the picture.
    private static func capture(around frame: CGRect, to url: URL) {
        guard let screen = NSScreen.screens.first(where: { $0.frame.intersects(frame) }) ?? NSScreen.main else { return }
        let margin: CGFloat = 70
        let region = frame.insetBy(dx: -margin, dy: -margin).intersection(screen.frame)
        // CoreGraphics counts from the top-left of the main display.
        let mainHeight = NSScreen.screens[0].frame.height
        let cgRect = CGRect(x: region.minX, y: mainHeight - region.maxY, width: region.width, height: region.height)
        guard let image = CGWindowListCreateImage(cgRect, [.optionOnScreenOnly], kCGNullWindowID, [.bestResolution]) else {
            DebugLogger.shared.log("glass gallery: capture failed for \(url.lastPathComponent)", source: "Gallery")
            return
        }
        let rep = NSBitmapImageRep(cgImage: image)
        guard let png = rep.representation(using: .png, properties: [:]) else { return }
        try? png.write(to: url)
        DebugLogger.shared.log("glass gallery: wrote \(url.lastPathComponent) \(image.width)x\(image.height)", source: "Gallery")
    }
}
