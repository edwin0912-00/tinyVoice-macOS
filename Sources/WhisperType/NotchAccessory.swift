import AppKit

/// The small things beside and under the notch that belong to no panel
/// state: the button that collapses the panel, and the hint that flashes
/// while it is collapsed.
///
/// The owner's rule, 6 September: whatever the panel's design, there is a
/// button right beside the notch; hovering it reveals the word "hide";
/// pressing it folds the panel away, and from then on only the most
/// important hints may appear, small, for three to six seconds. This is that
/// rule, as two tiny windows of the same clear glass the panel is made of.
@MainActor
final class NotchAccessory {
    /// Where the notch is, in screen coordinates. The same provider the
    /// panel uses, handed in by whoever owns both.
    var apertureProvider: (() -> CGRect?)?
    /// Called with the new collapsed state when the button is pressed.
    var onToggle: ((Bool) -> Void)?

    private(set) var isCollapsed = false

    static let buttonHeight: CGFloat = 22
    static let buttonIdleWidth: CGFloat = 30
    static let buttonHoverWidth: CGFloat = 74
    static let buttonGap: CGFloat = 10
    static let hintHeight: CGFloat = 32
    static let hintMaxWidth: CGFloat = 380
    /// A hint stays between these, by importance: a contradiction with what
    /// was said earlier earns the long end, a passing question the short.
    static let hintSecondsRange: ClosedRange<TimeInterval> = 3...6
    /// The capsules carry a tint the panel does not: they are small, their
    /// text is white, and over a white window clear glass showed nothing at
    /// all (captured 6 September). Dark enough to read on white, light
    /// enough that the material still shows what is behind it.
    static let capsuleTint = NSColor(calibratedRed: 0.02, green: 0.02, blue: 0.05, alpha: 0.42)

    private let buttonPanel: NSPanel
    private let buttonHost: TrackingView
    private let buttonLabel: NSTextField
    private let chevron = CAShapeLayer()

    private let hintPanel: NSPanel
    private let hintLabel: NSTextField
    private var hintTask: Task<Void, Never>?
    private var hintGeneration = 0

    init() {
        func makePanel(size: CGSize) -> NSPanel {
            let p = MenuBarBandPanel(contentRect: CGRect(origin: .zero, size: size),
                                     styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            p.isFloatingPanel = true
            p.hidesOnDeactivate = false
            // Level last: `isFloatingPanel = true` silently resets the level
            // to floating (3), and at 3 the button sat under the menu bar and
            // under everything else - "occluded" in the log while its own
            // capture held 2284 pixels. The same level the panel uses, so the
            // two never disagree about who is on top.
            p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.maximumWindow)))
            return p
        }

        // The button: a clear-glass capsule with a chevron; the word arrives on hover.
        buttonPanel = makePanel(size: CGSize(width: Self.buttonIdleWidth, height: Self.buttonHeight))
        buttonHost = TrackingView(frame: CGRect(origin: .zero, size: buttonPanel.frame.size))
        buttonHost.wantsLayer = true
        let buttonGlass = NotchAssistantPanelController.makeGlass(cornerRadius: Self.buttonHeight / 2, tint: Self.capsuleTint)
        buttonGlass.frame = buttonHost.bounds
        buttonGlass.autoresizingMask = [.width, .height]
        buttonHost.addSubview(buttonGlass)

        chevron.strokeColor = NSColor(calibratedWhite: 1, alpha: 0.92).cgColor
        chevron.fillColor = nil
        chevron.lineWidth = 1.6
        chevron.lineCap = .round
        chevron.lineJoin = .round
        // A view of its own, added after the glass, so it draws above it. A
        // bare sublayer on the host ended up beneath the material.
        let chevronView = NSView(frame: CGRect(x: 0, y: 0, width: 30, height: Self.buttonHeight))
        chevronView.wantsLayer = true
        chevronView.layer?.addSublayer(chevron)
        buttonHost.addSubview(chevronView)

        buttonLabel = NSTextField(labelWithString: "hide")
        buttonLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        buttonLabel.textColor = NSColor(calibratedWhite: 1, alpha: 0.94)
        buttonLabel.alphaValue = 0
        buttonLabel.sizeToFit()
        buttonHost.addSubview(buttonLabel)
        buttonPanel.contentView = buttonHost

        buttonHost.setAccessibilityElement(true)
        buttonHost.setAccessibilityRole(.button)
        buttonHost.setAccessibilityHelp("Hide or show the assistant panel")

        // The hint: a wider capsule of the same glass, one line, no chrome.
        hintPanel = makePanel(size: CGSize(width: 200, height: Self.hintHeight))
        hintPanel.ignoresMouseEvents = true
        let hintHost = NSView(frame: CGRect(origin: .zero, size: hintPanel.frame.size))
        hintHost.wantsLayer = true
        let hintGlass = NotchAssistantPanelController.makeGlass(cornerRadius: Self.hintHeight / 2, tint: Self.capsuleTint)
        hintGlass.frame = hintHost.bounds
        hintGlass.autoresizingMask = [.width, .height]
        hintHost.addSubview(hintGlass)
        hintLabel = NSTextField(labelWithString: "")
        hintLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        hintLabel.textColor = NSColor(calibratedWhite: 1, alpha: 0.96)
        hintLabel.lineBreakMode = .byTruncatingTail
        hintLabel.maximumNumberOfLines = 1
        hintHost.addSubview(hintLabel)
        hintPanel.contentView = hintHost

        buttonHost.onHover = { [weak self] inside in self?.setHover(inside) }
        buttonHost.onClick = { [weak self] in self?.toggle() }
        setCollapsed(false)
    }

    // MARK: - Button

    /// Places the button beside the notch and shows it.
    func show() {
        guard let aperture = apertureProvider?() else { return }
        let width = buttonPanel.frame.width
        let origin = CGPoint(x: aperture.maxX + Self.buttonGap,
                             y: aperture.minY + (aperture.height - Self.buttonHeight) / 2)
        buttonPanel.setFrame(CGRect(origin: origin, size: CGSize(width: width, height: Self.buttonHeight)), display: true)
        buttonPanel.orderFrontRegardless()
        DebugLogger.shared.log(
            "accessory button: aperture \(aperture) frame \(buttonPanel.frame) visible \(buttonPanel.isVisible) "
                + "number \(buttonPanel.windowNumber) occluded \(!buttonPanel.occlusionState.contains(.visible)) "
                + "level \(buttonPanel.level.rawValue) content \(buttonPanel.contentView?.bounds ?? .zero) subviews \(buttonPanel.contentView?.subviews.count ?? -1)",
            source: "NotchPanel"
        )
    }

    func hide() {
        buttonPanel.orderOut(nil)
        hintPanel.orderOut(nil)
        hintTask?.cancel()
    }

    func setCollapsed(_ collapsed: Bool) {
        isCollapsed = collapsed
        buttonLabel.stringValue = collapsed ? "show" : "hide"
        buttonHost.setAccessibilityLabel(collapsed ? "Show assistant panel" : "Hide assistant panel")
        buttonLabel.sizeToFit()
        layoutButton(hover: buttonHost.isHovered)
    }

    private func toggle() {
        setCollapsed(!isCollapsed)
        onToggle?(isCollapsed)
    }

    private func setHover(_ inside: Bool) {
        let target = inside ? Self.buttonHoverWidth : Self.buttonIdleWidth
        var frame = buttonPanel.frame
        // Grows to the right, away from the notch, so the chevron stays put.
        frame.size.width = target
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.22
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.35, 0.0, 0.25, 1.0)
            buttonPanel.animator().setFrame(frame, display: true)
            buttonLabel.animator().alphaValue = inside ? 1 : 0
        }
        layoutButton(hover: inside)
    }

    private func layoutButton(hover: Bool) {
        let h = Self.buttonHeight
        let path = CGMutablePath()
        // A chevron pointing up when the panel is open (press to fold it
        // away), down when it is collapsed (press to bring it back).
        let cx: CGFloat = 15, cy = h / 2
        if isCollapsed {
            path.move(to: CGPoint(x: cx - 4, y: cy + 2)); path.addLine(to: CGPoint(x: cx, y: cy - 2)); path.addLine(to: CGPoint(x: cx + 4, y: cy + 2))
        } else {
            path.move(to: CGPoint(x: cx - 4, y: cy - 2)); path.addLine(to: CGPoint(x: cx, y: cy + 2)); path.addLine(to: CGPoint(x: cx + 4, y: cy - 2))
        }
        chevron.path = path
        chevron.frame = CGRect(x: 0, y: 0, width: 30, height: h)
        buttonLabel.frame = CGRect(x: 28, y: (h - buttonLabel.frame.height) / 2 + 0.5,
                                   width: buttonLabel.frame.width, height: buttonLabel.frame.height)
    }

    /// For the gallery: the button window alone, by window number, so a
    /// window that the screen capture never shows can be told apart from
    /// one that has no pixels.
    func debugCaptureButtonAlone(to url: URL) {
        let id = CGWindowID(buttonPanel.windowNumber)
        guard let image = CGWindowListCreateImage(.null, [.optionIncludingWindow], id, [.bestResolution, .boundsIgnoreFraming]) else {
            DebugLogger.shared.log("accessory button: alone-capture returned nil", source: "NotchPanel"); return
        }
        let rep = NSBitmapImageRep(cgImage: image)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
        DebugLogger.shared.log("accessory button: alone-capture \(image.width)x\(image.height)", source: "NotchPanel")
    }

    /// For the gallery: the hover state without a mouse, and the press.
    func debugSetHover(_ on: Bool) { setHover(on) }
    func debugToggle() { toggle() }
    internal var debugAccessibilityRole: NSAccessibility.Role? { buttonHost.accessibilityRole() }
    internal var debugAccessibilityLabel: String? { buttonHost.accessibilityLabel() }
    @discardableResult
    internal func debugAccessibilityPress() -> Bool { buttonHost.accessibilityPerformPress() }
    var debugButtonFrame: CGRect { buttonPanel.frame }
    var debugHintFrame: CGRect { hintPanel.frame }

    // MARK: - Hint

    /// Shows one line under the notch for 3 to 6 seconds by `importance`
    /// (0...1), then removes it. A newer hint replaces an older one.
    func flashHint(_ text: String, importance: Double) {
        guard let aperture = apertureProvider?() else { return }
        hintTask?.cancel()
        hintGeneration += 1
        let generation = hintGeneration
        hintLabel.stringValue = text
        hintLabel.sizeToFit()
        let width = min(Self.hintMaxWidth, hintLabel.frame.width + 32)
        hintLabel.frame = CGRect(x: 16, y: (Self.hintHeight - hintLabel.frame.height) / 2 + 0.5,
                                 width: width - 32, height: hintLabel.frame.height)
        let frame = CGRect(x: aperture.midX - width / 2, y: aperture.minY - 8 - Self.hintHeight,
                           width: width, height: Self.hintHeight)
        hintPanel.setFrame(frame, display: true)
        hintPanel.alphaValue = 0
        hintPanel.orderFrontRegardless()
        DebugLogger.shared.log("accessory hint: frame \(frame) visible \(hintPanel.isVisible)", source: "NotchPanel")
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.35
            hintPanel.animator().alphaValue = 1
        }
        let clamped = max(0, min(1, importance))
        let seconds = Self.hintSecondsRange.lowerBound
            + (Self.hintSecondsRange.upperBound - Self.hintSecondsRange.lowerBound) * clamped
        hintTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.28
                self.hintPanel.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                guard let self, Self.isCurrentHintGeneration(generation, current: self.hintGeneration) else { return }
                self.hintPanel.orderOut(nil)
            })
        }
    }

    static func isCurrentHintGeneration(_ generation: Int, current: Int) -> Bool {
        generation == current
    }

    /// How long a hint of this importance stays - exposed so it can be tested.
    static func hintSeconds(importance: Double) -> TimeInterval {
        let clamped = max(0, min(1, importance))
        return hintSecondsRange.lowerBound + (hintSecondsRange.upperBound - hintSecondsRange.lowerBound) * clamped
    }
}

/// A panel allowed to sit in the menu bar band, beside the notch.
///
/// Measured 6 September: the button's frame was set at y = 1090, level with
/// the notch, and the window server moved it to y = 1062 - AppKit constrains
/// every window out of the menu bar band, and the button landed under the
/// panel's top edge where the panel then covered it. The notch is in that
/// band; anything that wants to sit beside it has to be allowed in.
final class MenuBarBandPanel: NSPanel {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

/// A view that reports hover, mouse click, and the equivalent AX press.
final class TrackingView: NSView {
    var onHover: ((Bool) -> Void)?
    var onClick: (() -> Void)?
    private(set) var isHovered = false
    private var tracking: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { isHovered = true; onHover?(true) }
    override func mouseExited(with event: NSEvent) { isHovered = false; onHover?(false) }
    override func mouseUp(with event: NSEvent) { onClick?() }

    override func accessibilityPerformPress() -> Bool {
        guard let onClick else { return false }
        onClick()
        return true
    }
}
