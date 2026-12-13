import AppKit

class ScreenDimmer {

    /// Screen frames `dim()` covers, injected so a test can simulate 1 or
    /// 3 monitors with no real hardware - a frames provider rather than
    /// `() -> [NSScreen]` directly, because `NSScreen` has no public
    /// initializer a test could use to fabricate one (`NSScreen()` - the
    /// bare `NSObject` init - typechecks but crashes the moment any
    /// property on it is read; confirmed by actually running it). Defaults
    /// to the live monitor list's own frames. PROJECT.md documents "dims
    /// ALL screens", but `dim()` used to call only `activeScreen()`
    /// (below) - the one screen under the cursor - and create exactly one
    /// `NSWindow` (`loop/evidence/audit-function-20260904.md`, finding 4:
    /// on any multi-display Mac every other screen stayed fully lit during
    /// dictation, the opposite of the documented behaviour).
    var screenFrames: () -> [CGRect] = { NSScreen.screens.map(\.frame) }

    private var overlayWindows: [NSWindow] = []

    /// How many dim panels are on screen right now - `overlayWindows.count`
    /// exposed read-only so a test can assert "one panel per screen" and
    /// "zero after undim" without reaching into private storage.
    var overlayWindowCount: Int { overlayWindows.count }

    // MARK: - Persisted settings

    /// Dim opacity (0.0 – 1.0). Defaults to 0.12 (subtle) when unset.
    var dimOpacity: Double {
        get {
            UserDefaults.standard.object(forKey: "dim.opacity") == nil
                ? 0.12
                : UserDefaults.standard.double(forKey: "dim.opacity")
        }
        set { UserDefaults.standard.set(newValue, forKey: "dim.opacity") }
    }

    /// Whether screen dimming is active. Defaults to true when unset.
    var dimEnabled: Bool {
        get {
            UserDefaults.standard.object(forKey: "dim.enabled") == nil
                ? true
                : UserDefaults.standard.bool(forKey: "dim.enabled")
        }
        set { UserDefaults.standard.set(newValue, forKey: "dim.enabled") }
    }

    // MARK: - Helpers

    private func activeScreen() -> NSScreen? {
        let mouseLoc = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouseLoc, $0.frame, false) }
            ?? NSScreen.main
    }

    /// Remove all overlay windows immediately, without animation.
    /// Used inside dim() to prevent race conditions when called rapidly.
    private func removeAllOverlaysImmediately() {
        let wins = overlayWindows
        overlayWindows = []
        wins.forEach { $0.orderOut(nil) }
    }

    // MARK: - Public API

    /// Dim every screen in `screenFrames()` with a translucent black
    /// overlay - one panel per screen, so a multi-display Mac goes dark
    /// everywhere dictation starts, not only on whichever screen the
    /// cursor happens to be over (see `screenFrames`'s own doc comment
    /// for the audit finding this replaces).
    func dim() {
        guard dimEnabled else { return }
        removeAllOverlaysImmediately()

        for frame in screenFrames() {
            let win = NSWindow(
                contentRect: frame,
                styleMask:   [.borderless],
                backing:     .buffered,
                defer:       false
            )
            win.isOpaque         = false
            win.backgroundColor  = NSColor(white: 0, alpha: CGFloat(dimOpacity))
            win.level            = NSWindow.Level(
                rawValue: Int(CGWindowLevelForKey(.maximumWindow)) - 1
            )
            win.ignoresMouseEvents   = true
            win.collectionBehavior   = [.canJoinAllSpaces, .fullScreenAuxiliary]
            win.alphaValue           = 0
            win.orderFront(nil)

            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.30
                win.animator().alphaValue = 1.0
            }
            overlayWindows.append(win)
        }
    }

    /// Live preview while the slider is being dragged.
    ///
    /// The overlay is created once and then only its colour changes, so dragging
    /// does not flicker. The dim sits above the menu on purpose: the point is to
    /// see the actual darkness, and the window ignores mouse events, so the
    /// slider underneath keeps working.
    func previewOpacity(_ value: Double) {
        let alpha = CGFloat(min(1, max(0, value)))
        if overlayWindows.isEmpty {
            guard let screen = activeScreen() else { return }
            let win = NSWindow(
                contentRect: screen.frame,
                styleMask:   [.borderless],
                backing:     .buffered,
                defer:       false
            )
            win.isOpaque       = false
            win.level          = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.maximumWindow)) - 1)
            win.ignoresMouseEvents = true
            win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            win.alphaValue     = 1
            win.orderFront(nil)
            overlayWindows.append(win)
        }
        overlayWindows.forEach { $0.backgroundColor = NSColor(white: 0, alpha: alpha) }
    }

    func endPreview() {
        undim()
    }

    /// Remove all dim overlays with a fade-out.
    func undim() {
        let wins = overlayWindows
        overlayWindows = []
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.22
            wins.forEach { $0.animator().alphaValue = 0 }
        }) {
            wins.forEach { $0.orderOut(nil) }
        }
    }
}
