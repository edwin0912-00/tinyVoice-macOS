import AppKit

@MainActor
final class TopAlignedStackView: NSStackView {
    override var isFlipped: Bool { true }
}

/// One native material per standalone window. Library sections keep plain content.
@MainActor
enum WindowChrome {
    static func install(content: NSView, in window: NSWindow) {
        window.titlebarAppearsTransparent = true
        window.backgroundColor = .clear
        window.contentView = WindowSurface(content: content)
    }

    static func content(in window: NSWindow) -> NSView? {
        (window.contentView as? WindowSurface)?.content ?? window.contentView
    }
}

@MainActor
final class WindowSurface: NSView {
    let content: NSView
    private let opaqueOverride: Bool?
    private var material: NSView?
    private var usesOpaqueSurface: Bool?
    private var accessibilityObserver: NSObjectProtocol?

    init(content: NSView, reduceTransparency: Bool? = nil) {
        self.content = content
        self.opaqueOverride = reduceTransparency
        super.init(frame: content.frame)
        wantsLayer = true
        identifier = NSUserInterfaceItemIdentifier("tinyvoice.window-surface")
        updateMaterial()
        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateMaterial() }
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    deinit {
        if let accessibilityObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(accessibilityObserver)
        }
    }

    override var isOpaque: Bool { usesOpaqueSurface == true }
    override var fittingSize: NSSize { content.fittingSize }

    override func layout() {
        super.layout()
        material?.frame = bounds
        content.frame = bounds
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if usesOpaqueSurface == true { layer?.backgroundColor = DesignTokens.Surface.window.cgColor }
    }

    private func updateMaterial() {
        let opaque = opaqueOverride ?? NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        guard usesOpaqueSurface != opaque else { return }
        usesOpaqueSurface = opaque
        content.removeFromSuperview()
        material?.removeFromSuperview()
        material = nil
        layer?.backgroundColor = opaque ? DesignTokens.Surface.window.cgColor : NSColor.clear.cgColor
        content.translatesAutoresizingMaskIntoConstraints = true
        content.autoresizingMask = [.width, .height]

        if opaque {
            addSubview(content)
        } else if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: bounds)
            glass.style = .regular
            glass.cornerRadius = 0 // The native window owns its outer contour.
            glass.contentView = content
            addSubview(glass)
            material = glass
        } else {
            let vibrancy = NSVisualEffectView(frame: bounds)
            vibrancy.material = .underWindowBackground
            vibrancy.blendingMode = .behindWindow
            vibrancy.state = .followsWindowActiveState
            vibrancy.addSubview(content)
            addSubview(vibrancy)
            material = vibrancy
        }
        needsLayout = true
    }
}
