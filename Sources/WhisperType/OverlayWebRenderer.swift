import AppKit
import WebKit

private final class OverlayFallbackView: NSView {
    private var overlayState = OverlayNativeState(
        styleID: OverlayStyle.defaultStyle.rawValue,
        stateID: OverlayState.recording.rendererID,
        rawLevel: 0,
        quantizedLevel: 0,
        apertureWidth: 112,
        apertureHeight: 0,
        visible: false,
        message: nil,
        reduceMotion: false,
        burstToken: 0
    )

    override var isOpaque: Bool { false }

    func apply(state: OverlayNativeState) {
        overlayState = state
        needsDisplay = true
    }

    /// The same four palettes the canvas renderer uses, at their resting end.
    ///
    /// This view is what is on screen for the first fraction of a second of the
    /// session, before the web renderer reports ready - and it used to draw the
    /// dictation grey for every state, so a meeting or a refine that started
    /// early came up in the wrong colour, or in none. Whatever is drawn here has
    /// to be the right colour or the state is a lie.
    private static func palette(for stateID: String, energy: CGFloat) -> NSColor {
        func ramp(_ from: (CGFloat, CGFloat, CGFloat), _ to: (CGFloat, CGFloat, CGFloat)) -> NSColor {
            NSColor(
                srgbRed: (from.0 + (to.0 - from.0) * energy) / 255,
                green: (from.1 + (to.1 - from.1) * energy) / 255,
                blue: (from.2 + (to.2 - from.2) * energy) / 255,
                alpha: 0.72
            )
        }
        switch stateID {
        case "refining": return ramp((214, 226, 245), (255, 255, 255))
        case "meeting": return ramp((150, 96, 238), (214, 122, 255))
        case "meeting_summarizing": return ramp((188, 150, 255), (236, 214, 255))
        case "learning": return ramp((206, 152, 60), (255, 208, 116))
        default: return ramp((168, 104, 132), (255, 42, 104))
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard overlayState.visible, let context = NSGraphicsContext.current?.cgContext else { return }

        context.clear(bounds)
        context.setAllowsAntialiasing(true)
        context.setShouldAntialias(true)

        // A notch-only state carries no microphone level, so resting energy is
        // what it is: half-lit, not black.
        let isNotchOnly = ["refining", "meeting", "meeting_summarizing", "learning"]
            .contains(overlayState.stateID)
        let energy = isNotchOnly ? 0.5 : CGFloat(overlayState.quantizedLevel) / 15
        let color = Self.palette(for: overlayState.stateID, energy: energy)

        let midY = bounds.maxY - max(10, bounds.height * 0.18)
        context.saveGState()
        context.setShadow(offset: .zero, blur: 12, color: color.withAlphaComponent(0.45).cgColor)
        context.setStrokeColor(color.cgColor)
        context.setLineWidth(1.2)
        context.beginPath()
        context.move(to: CGPoint(x: 24, y: midY))
        context.addCurve(
            to: CGPoint(x: bounds.width - 24, y: midY),
            control1: CGPoint(x: bounds.width * 0.34, y: midY + 2.4),
            control2: CGPoint(x: bounds.width * 0.66, y: midY + 2.4)
        )
        context.strokePath()
        context.restoreGState()

        guard let message = overlayState.message, !message.isEmpty else { return }
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.alignment = .center
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: NSColor.white.withAlphaComponent(0.92),
            .paragraphStyle: paragraphStyle,
        ]
        NSAttributedString(string: message, attributes: attributes).draw(
            with: CGRect(x: 18, y: 10, width: bounds.width - 36, height: 24),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
    }
}

internal final class OverlayWebRendererView: NSView {
    private let fallbackView = OverlayFallbackView(frame: .zero)
    private var webView: WKWebView
    private let jsonEncoder = JSONEncoder()

    private var pendingState: OverlayNativeState?
    private var applyScheduled = false
    private var isRendererReady = false
    private var rendererDirectoryURL: URL?
    /// Why the animation "vanished again" on 9 September, and before: every
    /// road out of the web renderer used to end at `showFallback()` for good
    /// - a second web-process termination, one failed navigation, or ONE
    /// failed `evaluateJavaScript` - and nothing ever brought the web view
    /// back until the app was restarted. Over a twelve-hour run macOS retires
    /// the web process of a hidden view more than once, and not one of those
    /// roads wrote a line to the log. Now every failure is logged, the
    /// fallback view is only ever the interim, and the renderer is reloaded:
    /// at most `reloadBudget` times per `reloadWindow`, so a renderer that
    /// dies on every load cannot spin, and again on the next `apply` once
    /// the window has passed.
    private var reloadTimestamps: [Date] = []
    private var isLoadingRenderer = false
    private var currentNavigation: WKNavigation?
    private var readyTimeoutWorkItem: DispatchWorkItem?
    private var budgetRetryWorkItem: DispatchWorkItem?
    private static let reloadBudget = 6
    private static let reloadWindow: TimeInterval = 60
    private static let readyTimeout: TimeInterval = 4
    /// Tests: how many times the renderer page was (re)loaded, the prewarm
    /// included.
    private(set) var rendererLoadCountForTesting = 0
    /// Tests: whether the native fallback view is what is on screen.
    var isShowingFallbackForTesting: Bool { !fallbackView.isHidden && webView.isHidden }
    var hasScheduledRetryForTesting: Bool { budgetRetryWorkItem != nil }
    var hasScheduledReadyTimeoutForTesting: Bool { readyTimeoutWorkItem != nil }

    override var isOpaque: Bool { false }

    override init(frame frameRect: NSRect) {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.preferredContentMode = .desktop
        configuration.preferences.inactiveSchedulingPolicy = .none
        configuration.mediaTypesRequiringUserActionForPlayback = []
        webView = WKWebView(frame: frameRect, configuration: configuration)
        super.init(frame: frameRect)

        wantsLayer = true
        layer = CALayer()
        layer?.backgroundColor = NSColor.clear.cgColor

        configureWebView()
        configureFallbackView()
        prewarm()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func apply(state: OverlayNativeState) {
        pendingState = state
        lastApplyAt = Date()
        fallbackView.apply(state: state)
        updateHealthProbe(visible: state.visible)
        if !state.visible {
            readyTimeoutWorkItem?.cancel()
            readyTimeoutWorkItem = nil
        }
        // A renderer that is neither ready nor loading is one that gave up
        // earlier; the next state to draw is the moment to try again.
        if state.visible, !isRendererReady, !isLoadingRenderer {
            recoverRenderer(reason: "state applied while the renderer was not ready")
        } else if state.visible, !isRendererReady, isLoadingRenderer {
            scheduleReadyTimeout(forLoad: rendererLoadCountForTesting)
        }
        scheduleApply()
    }

    override func layout() {
        super.layout()
        webView.frame = bounds
        fallbackView.frame = bounds
    }

    private func configureWebView() {
        webView.setValue(false, forKey: "drawsBackground")
        webView.navigationDelegate = self
        webView.autoresizingMask = [.width, .height]
        addSubview(webView)
    }

    private func configureFallbackView() {
        fallbackView.autoresizingMask = [.width, .height]
        fallbackView.isHidden = true
        addSubview(fallbackView)
    }

    private func prewarm() {
        loadRenderer()
    }

    private func loadRenderer() {
        guard
            let runtimeHTMLURL = OverlayRendererAssets.runtimeHTMLURL(),
            let directoryURL = OverlayRendererAssets.directoryURL()
        else {
            showFallback()
            return
        }

        rendererDirectoryURL = directoryURL
        isRendererReady = false
        isLoadingRenderer = true
        rendererLoadCountForTesting += 1
        webView.isHidden = true
        fallbackView.isHidden = false
        currentNavigation = webView.loadFileURL(runtimeHTMLURL, allowingReadAccessTo: directoryURL)
        scheduleReadyTimeout(forLoad: rendererLoadCountForTesting)
    }

    private func isCurrentNavigation(_ navigation: WKNavigation?) -> Bool {
        guard let navigation else { return true }
        return navigation === currentNavigation
    }

    private func showFallback() {
        webView.isHidden = true
        fallbackView.isHidden = false
    }

    /// The one road out of every renderer failure: log it, show the fallback
    /// for now, and reload the page unless the budget says the page itself
    /// is what keeps failing.
    private func recoverRenderer(reason: String, at now: Date = Date()) {
        outstandingProbe = nil
        lastHealthFrameCount = -1
        frameEvaluationPending = false
        readyTimeoutWorkItem?.cancel()
        readyTimeoutWorkItem = nil
        isRendererReady = false
        isLoadingRenderer = false
        showFallback()
        reloadTimestamps.removeAll { now.timeIntervalSince($0) > Self.reloadWindow }
        guard reloadTimestamps.count < Self.reloadBudget else {
            log("renderer stays on the fallback view: \(reason); \(reloadTimestamps.count) reloads in the last \(Int(Self.reloadWindow)) s")
            scheduleBudgetRetry(at: now)
            return
        }
        budgetRetryWorkItem?.cancel()
        budgetRetryWorkItem = nil
        reloadTimestamps.append(now)
        log("renderer reload #\(reloadTimestamps.count) in the last \(Int(Self.reloadWindow)) s: \(reason)")
        loadRenderer()
    }

    private func scheduleReadyTimeout(forLoad loadID: Int) {
        guard pendingState?.visible == true, readyTimeoutWorkItem == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.readyTimeoutWorkItem = nil
            self?.rendererReadyTimedOut(forLoad: loadID)
        }
        readyTimeoutWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.readyTimeout, execute: work)
    }

    func rendererReadyTimedOut(forLoad loadID: Int) {
        guard pendingState?.visible == true,
              loadID == rendererLoadCountForTesting,
              isLoadingRenderer, !isRendererReady else { return }
        recoverRenderer(reason: "renderer did not become ready in \(Int(Self.readyTimeout)) s")
    }

    private func scheduleBudgetRetry(at now: Date) {
        guard budgetRetryWorkItem == nil, let oldest = reloadTimestamps.min() else { return }
        let delay = max(0.01, Self.reloadWindow - now.timeIntervalSince(oldest) + 0.01)
        let work = DispatchWorkItem { [weak self] in self?.retryAfterBudget(at: Date()) }
        budgetRetryWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func retryAfterBudget(at now: Date) {
        budgetRetryWorkItem?.cancel()
        budgetRetryWorkItem = nil
        guard pendingState?.visible == true, !isRendererReady, !isLoadingRenderer else { return }
        recoverRenderer(reason: "reload budget renewed", at: now)
    }

    func rendererProbeCompleted(isReady: Bool, error: Error?, forLoad loadID: Int) {
        guard loadID == rendererLoadCountForTesting,
              isLoadingRenderer, !isRendererReady else { return }
        if isReady {
            rendererBecameReady(via: "navigation finished")
        } else {
            recoverRenderer(reason: "runtime missing after navigation: \(error?.localizedDescription ?? "no runtime object")")
        }
    }

    func rendererApplyCompleted(isApplied: Bool = true, error: Error?, forLoad loadID: Int) {
        guard loadID == rendererLoadCountForTesting else { return }
        if let error {
            recoverRenderer(reason: "applyNativeState failed: \(error.localizedDescription)")
        } else if !isApplied {
            recoverRenderer(reason: "applyNativeState found no usable runtime")
        }
    }

    private func rendererBecameReady(via route: String) {
        let wasReady = isRendererReady
        isRendererReady = true
        isLoadingRenderer = false
        readyTimeoutWorkItem?.cancel()
        readyTimeoutWorkItem = nil
        budgetRetryWorkItem?.cancel()
        budgetRetryWorkItem = nil
        fallbackView.isHidden = true
        webView.isHidden = false
        if !wasReady { log("renderer ready via \(route)") }
        scheduleApply()
    }

    private func log(_ message: String) {
        DebugLogger.shared.log(message, source: "OverlayRenderer")
    }

    // MARK: - Health probe
    //
    // The owner reports the animation vanishing (20 October: "глючить
    // постійно, зникає кудись"), and every failure path above reports only a
    // dead web process or a failed script. A page can also be alive and not
    // painting: WebKit pauses requestAnimationFrame when it decides the view
    // is hidden or occluded, and the loop then freezes with `running` still
    // true. While a visible state is applied, the host asks the page once a
    // second for its visibility and frame count and logs the moment frames
    // stop advancing, once per stall, with what the page says about itself.
    private var outstandingProbe: (id: UUID, started: TimeInterval)?
    private var healthTimer: Timer?
    private var frameTimer: Timer?
    private var frameEvaluationPending = false

    // WebKit can suspend rAF on an ordered, transparent panel. Drive the same
    // renderer from AppKit until WebKit resumes delivery.
    private func advanceHiddenFrame() {
        guard isRendererReady, !frameEvaluationPending, isWindowOccluded || hiddenLogged else { return }
        frameEvaluationPending = true
        webView.evaluateJavaScript(Self.hiddenFrameScript) { [weak self] _, _ in
            self?.frameEvaluationPending = false
        }
    }

    static let hiddenFrameScript = """
    (() => {
        const r = window.__overlayRuntime, now = performance.now();
        if (document.hidden && r?.running && (r.lastFrame == null || now - r.lastFrame >= 30)) {
            cancelAnimationFrame(r.frameHandle);
            r.tick(now);
        }
    })()
    """
    private var lastHealthFrameCount = -1
    private var stallLogged = false
    private var hiddenLogged = false
    private var lastApplyAt: Date?
    private var silentProbes = 0
    private var silentLogged = false
    private var occludedLogged = false
    private static let healthInterval: TimeInterval = 1.0
    private static let silentProbesBeforeLog = 3

    private func updateHealthProbe(visible: Bool) {
        if visible {
            guard healthTimer == nil else { return }
            frameTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] timer in
                guard let self else { timer.invalidate(); return }
                self.advanceHiddenFrame()
            }
            lastHealthFrameCount = -1
            stallLogged = false
            hiddenLogged = false
            silentProbes = 0
            silentLogged = false
            occludedLogged = false
            healthTimer = Timer.scheduledTimer(withTimeInterval: Self.healthInterval, repeats: true) { [weak self] _ in
                self?.probeHealth()
            }
        } else {
            outstandingProbe = nil
            if healthTimer != nil { logFrameStats() }
            frameTimer?.invalidate()
            frameTimer = nil
            healthTimer?.invalidate()
            healthTimer = nil
        }
    }

    /// One line per dictation, when the overlay hides: how the frames went
    /// while it was up (mean and worst draw time by phase, frames over 8 and
    /// 16 ms, gaps between animation frames over 25 and 50 ms). The owner's
    /// "не тормозило ніколи" is checked against these numbers, not a feeling.
    private func logFrameStats() {
        guard isRendererReady, !webView.isHidden else { return }
        let script = """
        (() => { const r = window.__overlayRuntime; return r && typeof r.frameStats === 'function' ? JSON.stringify(r.frameStats(true)) : null; })();
        """
        webView.evaluateJavaScript(script) { [weak self] value, _ in
            guard let self, let json = value as? String else { return }
            self.log("frame stats: \(json)")
        }
    }

    private func probeHealth() {
        let detail = nativeHealthDetail()
        probeLevelFeed(detail: detail)
        probeOcclusion(detail: detail)
        guard isRendererReady, !webView.isHidden else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let pending = outstandingProbe {
            if now - pending.started >= 2 {
                // A blocked JS thread cannot acknowledge or service a page reload.
                let replacement = WKWebView(frame: bounds, configuration: webView.configuration)
                webView.navigationDelegate = nil
                webView.removeFromSuperview()
                webView = replacement
                configureWebView()
                recoverRenderer(reason: "renderer health probe stopped responding")
            }
            return
        }
        let id = UUID()
        outstandingProbe = (id, now)
        let script = """
        (() => { const r = window.__overlayRuntime; return JSON.stringify({v: document.visibilityState, r: !!(r && r.running), f: (r && r.frameCount) || 0}); })();
        """
        webView.evaluateJavaScript(script) { [weak self] value, error in
            guard let self, outstandingProbe?.id == id else { return }
            outstandingProbe = nil
            if let error {
                self.recoverRenderer(reason: "health probe failed: \(error.localizedDescription)")
                return
            }
            guard let json = value as? String, let data = json.data(using: .utf8),
                  let report = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            let visibility = report["v"] as? String ?? "?"
            let running = report["r"] as? Bool ?? false
            let frames = report["f"] as? Int ?? 0
            if visibility != "visible" {
                if !hiddenLogged {
                    hiddenLogged = true
                    log("page reports visibility=\(visibility) while a visible state is applied; running=\(running) frames=\(frames); \(detail)")
                }
            } else {
                hiddenLogged = false
            }
            if visibility == "visible", frames == lastHealthFrameCount {
                recoverRenderer(reason: "visible renderer stopped advancing at frame \(frames)")
                return
            }
            if frames == lastHealthFrameCount {
                if !stallLogged {
                    stallLogged = true
                    log("renderer stalled: no frame in \(Self.healthInterval) s; visibility=\(visibility) running=\(running) frames=\(frames); \(detail)")
                }
            } else if stallLogged {
                stallLogged = false
                log("renderer resumed: frames=\(frames)")
            }
            lastHealthFrameCount = frames
        }
    }

    /// What the native side knows at probe time: the applied state, the last
    /// level the host pushed and how long ago, and whether the window is
    /// occluded (the one thing that makes WebKit pause requestAnimationFrame).
    private func nativeHealthDetail() -> String {
        let state = pendingState?.stateID ?? "none"
        let level = pendingState.map { String(format: "%.3f", Double($0.rawLevel)) } ?? "-"
        let quantized = pendingState?.quantizedLevel ?? -1
        let applyAge = lastApplyAt.map { String(format: "%.1f", Date().timeIntervalSince($0)) } ?? "-"
        return "state=\(state) level=\(level) q=\(quantized) applyAge=\(applyAge)s occluded=\(isWindowOccluded)"
    }

    private var isWindowOccluded: Bool {
        window.map { !$0.occlusionState.contains(.visible) } ?? false
    }

    /// A glow that follows the voice goes grey and flat when the level feed
    /// dies while recording; that reads as "vanished" too. Three silent
    /// probes in a row while recording are logged once, and so is the return.
    private func probeLevelFeed(detail: String) {
        guard let state = pendingState, state.stateID == "recording" else {
            silentProbes = 0
            return
        }
        if state.rawLevel < 0.01 {
            silentProbes += 1
            if silentProbes >= Self.silentProbesBeforeLog, !silentLogged {
                silentLogged = true
                log("level feed silent: rawLevel<0.01 for \(silentProbes) probes while recording; \(detail)")
            }
        } else {
            silentProbes = 0
            if silentLogged {
                silentLogged = false
                log("level feed resumed; \(detail)")
            }
        }
    }

    private func probeOcclusion(detail: String) {
        let occluded = isWindowOccluded
        if occluded, !occludedLogged {
            occludedLogged = true
            log("window occluded while a visible state is applied; \(detail)")
        } else if !occluded, occludedLogged {
            occludedLogged = false
            log("window visible again; \(detail)")
        }
    }

    private func scheduleApply() {
        guard !applyScheduled else { return }
        applyScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.applyScheduled = false
            self?.flushPendingState()
        }
    }

    private func flushPendingState() {
        guard isRendererReady, let pendingState else { return }
        guard let payload = try? jsonEncoder.encode(pendingState), let json = String(data: payload, encoding: .utf8) else {
            recoverRenderer(reason: "native state encoding failed")
            return
        }
        // The canvas is sized from the view's box, and on the very first launch
        // that box changes after the page has loaded - the panel is only moved
        // onto the notch once something needs showing. No resize event reaches a
        // page that was still loading at the time, so the first animation of the
        // session drew at the wrong scale. Re-measuring before every apply costs
        // nothing and removes the whole class.
        //
        // The measurement is only worth anything after AppKit has actually
        // resized the web view: a panel that was moved onto the notch in this
        // same runloop turn still has the old box until layout runs, so the
        // first frame was measured against the previous size.
        layoutSubtreeIfNeeded()
        // A successful evaluation is not enough: a retired runtime used to
        // silently skip both calls and report nil without an error.
        let script = """
        (() => {
            const runtime = window.__overlayRuntime;
            if (!runtime || typeof runtime.resize !== 'function' ||
                typeof runtime.applyNativeState !== 'function') return false;
            const box = runtime.canvas.getBoundingClientRect();
            const scale = Math.min(2, window.devicePixelRatio || 1);
            if (runtime.canvas.width !== Math.max(1, Math.round(box.width * scale)) ||
                runtime.canvas.height !== Math.max(1, Math.round(box.height * scale)) ||
                runtime.ctx.getTransform().a !== scale) runtime.resize();
            runtime.applyNativeState(\(json));
            return true;
        })();
        """
        let loadID = rendererLoadCountForTesting
        webView.evaluateJavaScript(script) { [weak self] value, error in
            self?.rendererApplyCompleted(isApplied: value as? Bool == true, error: error, forLoad: loadID)
        }
    }
}

extension OverlayWebRendererView: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard isCurrentNavigation(navigation) else { return }
        let loadID = rendererLoadCountForTesting
        webView.evaluateJavaScript("Boolean(window.__overlayRuntime)") { [weak self] value, error in
            guard let self else { return }
            self.rendererProbeCompleted(isReady: value as? Bool == true, error: error, forLoad: loadID)
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }

        if url.isFileURL {
            if let rendererDirectoryURL, url.path.hasPrefix(rendererDirectoryURL.path) {
                decisionHandler(.allow)
                return
            }
            decisionHandler(.cancel)
            return
        }

        if url.scheme == "about" {
            decisionHandler(.allow)
            return
        }

        decisionHandler(.cancel)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard isCurrentNavigation(navigation), !isCancelledNavigation(error) else { return }
        recoverRenderer(reason: "navigation failed: \(error.localizedDescription)")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard isCurrentNavigation(navigation), !isCancelledNavigation(error) else { return }
        recoverRenderer(reason: "provisional navigation failed: \(error.localizedDescription)")
    }

    private func isCancelledNavigation(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        recoverRenderer(reason: "web content process terminated")
    }
}
