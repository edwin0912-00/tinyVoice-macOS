import AppKit

enum OverlayState: Equatable {
    case recording
    case processing
    /// The full model working on text that is already on screen. Not the mic, so
    /// the level means nothing here: the renderer drives it from elapsed time and
    /// builds towards the burst that lands with the new text.
    case refining
    /// A meeting is being recorded. Violet, quiet, and potentially hours long, so
    /// it never follows the microphone and never dims the screen.
    case meeting
    /// The meeting ended and the model is writing the summary: the same violet,
    /// swelling, ending in the burst.
    case meetingSummarizing
    /// A teaching or audit pass is running over the dictation log. Honey gold,
    /// pulsing slowly, for as long as the pass takes - and ending in a burst of
    /// the same gold, so a pass that was started from the menu is visibly over.
    case learning

    var rendererID: String {
        switch self {
        case .recording: return "recording"
        case .processing: return "processing"
        case .refining: return "refining"
        case .meeting: return "meeting"
        case .meetingSummarizing: return "meeting_summarizing"
        case .learning: return "learning"
        }
    }

    /// States that hold the notch until something explicitly ends them. An
    /// ordinary hide() must not touch these: the key release that starts them
    /// also runs cleanup that would otherwise kill the glow one frame in.
    var holdsOverlay: Bool {
        self == .refining || self == .meeting || self == .meetingSummarizing || self == .learning
    }

    /// States that must never take the notch away from something the user is
    /// doing right now. A teaching pass runs on a timer and can land in the
    /// middle of a dictation; the dictation wins.
    var yieldsToDictation: Bool { self == .learning }
}

enum OverlayStyle: String, CaseIterable {
    case liquidShadow = "liquid_shadow"
    case tideMark = "tide_mark"
    /// A glow and a texture chosen separately (`OverlayGlow`,
    /// `OverlayTexture`), 20 October: "розділи текстуру і глоу частини як
    /// різні елементи взагалі".
    case elements = "elements"

    static let storageKey = "overlay.style.v2"
    /// Every id a stored preference may still carry from an earlier
    /// catalogue; all of them resolve to the default. The eleven from the
    /// 20 October cut join the six from 28 August; Ember Line and Halo
    /// Breath followed the same evening, when the owner kept Tide Mark.
    static let legacyRawValues: Set<String> = [
        "ember_line",
        "halo_breath",
        "spectrum_silk",
        "glass_needles",
        "ribbon_spectrum",
        "pulse_gate",
        "aurora_threads",
        "equalizer_bloom",
        "voice_tunnel",
        "singularity_echo",
        "tension_field",
        "phase_bloom",
        "caustic_lens",
        "flux_vortex",
        "aperture_breathing",
        "gravitational_lens",
        "magnetic_crown",
        "depth_scanner",
        "kinetic_lattice",
    ]

    var label: String {
        switch self {
        case .liquidShadow: return "Liquid Shadow"
        case .tideMark: return "Tide Mark"
        case .elements: return "Elements"
        }
    }

    static let defaultStyle: OverlayStyle = .liquidShadow

    static func resolved(rawValue: String?) -> OverlayStyle {
        guard let rawValue else { return defaultStyle }
        return OverlayStyle(rawValue: rawValue) ?? defaultStyle
    }
}

internal struct OverlayApertureGeometry: Equatable {
    let screenFrame: CGRect
    let aperture: CGRect
    let panelFrame: CGRect
    let backingScaleFactor: CGFloat
    let hasPhysicalNotch: Bool
}

/// The soft light behind the notch body, one of the elements of the
/// `.elements` style. Drawn by `overlay-core.js`; the ids are its.
enum OverlayGlow: String, CaseIterable {
    case none
    case seam
    case wash
    case corners
    case beam

    static let storageKey = "overlay.glow.v1"
    /// The owner's pick, 20 October: the seam, as in Tide Mark.
    static let defaultGlow: OverlayGlow = .seam

    var label: String {
        switch self {
        case .none: return "None"
        case .seam: return "Seam"
        case .wash: return "Wash"
        case .corners: return "Corners"
        case .beam: return "Beam"
        }
    }

    static func resolved(rawValue: String?) -> OverlayGlow {
        rawValue.flatMap(OverlayGlow.init(rawValue:)) ?? defaultGlow
    }
}

/// The crisp detail in front of the notch body, the other element of the
/// `.elements` style.
enum OverlayTexture: String, CaseIterable {
    case none
    case wave
    case drops
    case ticks
    case grain

    static let storageKey = "overlay.texture.v1"
    /// The owner's pick, 20 October: no texture.
    static let defaultTexture: OverlayTexture = .none

    var label: String {
        switch self {
        case .none: return "None"
        case .wave: return "Wave"
        case .drops: return "Drops"
        case .ticks: return "Ticks"
        case .grain: return "Grain"
        }
    }

    static func resolved(rawValue: String?) -> OverlayTexture {
        rawValue.flatMap(OverlayTexture.init(rawValue:)) ?? defaultTexture
    }
}

internal struct OverlayNativeState: Codable, Equatable {
    let styleID: String
    /// The glow and texture ids while the style is `.elements`, empty
    /// otherwise: the renderer merges states, so an absent key would keep
    /// a stale pair alive after a switch back to a preset.
    var glowID: String = ""
    var textureID: String = ""
    let stateID: String
    let rawLevel: CGFloat
    let quantizedLevel: Int
    let apertureWidth: CGFloat
    let apertureHeight: CGFloat
    let visible: Bool
    let message: String?
    let reduceMotion: Bool
    /// Kept in the native-state payload for renderer compatibility. The payoff
    /// now leaves the panel through `onFullScreenBurst`, so the web renderer
    /// intentionally ignores this value.
    let burstToken: Int
}

extension OverlayNativeState {
    /// Decoding tolerates payloads from before the element ids existed.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        styleID = try container.decode(String.self, forKey: .styleID)
        glowID = try container.decodeIfPresent(String.self, forKey: .glowID) ?? ""
        textureID = try container.decodeIfPresent(String.self, forKey: .textureID) ?? ""
        stateID = try container.decode(String.self, forKey: .stateID)
        rawLevel = try container.decode(CGFloat.self, forKey: .rawLevel)
        quantizedLevel = try container.decode(Int.self, forKey: .quantizedLevel)
        apertureWidth = try container.decode(CGFloat.self, forKey: .apertureWidth)
        apertureHeight = try container.decode(CGFloat.self, forKey: .apertureHeight)
        visible = try container.decode(Bool.self, forKey: .visible)
        message = try container.decodeIfPresent(String.self, forKey: .message)
        reduceMotion = try container.decode(Bool.self, forKey: .reduceMotion)
        burstToken = try container.decode(Int.self, forKey: .burstToken)
    }
}

internal enum OverlayMath {
    static let edgeFadeExtent: CGFloat = 0.25
    static let edgeTransparentInset: CGFloat = 0.025
    static let bottomFadeStart: CGFloat = 0.84
    static let bottomTransparentInset: CGFloat = 0.04

    static let entryTransitionPositions: [CGFloat] = (0..<16).map {
        expoOut(CGFloat($0) / 15)
    }

    static let exitTransitionPositions: [CGFloat] = (0..<16).map {
        expoIn(CGFloat($0) / 15)
    }

    static func clamp(_ value: CGFloat, min lower: CGFloat = 0, max upper: CGFloat = 1) -> CGFloat {
        Swift.min(upper, Swift.max(lower, value))
    }

    static func mix(_ a: CGFloat, _ b: CGFloat, t: CGFloat) -> CGFloat {
        a + (b - a) * t
    }

    static func quantizedLevel(_ value: CGFloat) -> Int {
        Int(round(clamp(value) * 15))
    }

    static func expoOut(_ t: CGFloat) -> CGFloat {
        let clamped = clamp(t)
        return clamped >= 1 ? 1 : 1 - pow(2, -10 * clamped)
    }

    static func expoIn(_ t: CGFloat) -> CGFloat {
        let clamped = clamp(t)
        return clamped <= 0 ? 0 : pow(2, 10 * (clamped - 1))
    }

    static func smootherstep(_ t: CGFloat) -> CGFloat {
        let clamped = clamp(t)
        return clamped * clamped * clamped * (clamped * (clamped * 6 - 15) + 10)
    }

    static func symmetricEdgeOpacity(at normalizedX: CGFloat) -> CGFloat {
        let distanceToEdge = min(clamp(normalizedX), clamp(1 - normalizedX))
        guard distanceToEdge > edgeTransparentInset else { return 0 }
        guard distanceToEdge < edgeFadeExtent else { return 1 }
        return smootherstep(
            (distanceToEdge - edgeTransparentInset) / (edgeFadeExtent - edgeTransparentInset)
        )
    }

    static func bottomEdgeOpacity(at normalizedY: CGFloat) -> CGFloat {
        let y = clamp(normalizedY)
        let fadeEnd = 1 - bottomTransparentInset
        guard y > bottomFadeStart else { return 1 }
        guard y < fadeEnd else { return 0 }
        return 1 - smootherstep((y - bottomFadeStart) / (fadeEnd - bottomFadeStart))
    }

    static func pixelAligned(_ value: CGFloat, scale: CGFloat, lineWidth: CGFloat) -> CGFloat {
        guard scale > 0 else { return value }
        let scaledWidth = max(0, Int(round(lineWidth * scale)))
        let offset = scaledWidth > 0 && !scaledWidth.isMultiple(of: 2) ? 0.5 / scale : 0
        return (round((value - offset) * scale) / scale) + offset
    }

    static func pixelAlignedSize(_ value: CGFloat, scale: CGFloat) -> CGFloat {
        guard scale > 0 else { return value }
        return ceil(value * scale) / scale
    }

    /// The key remembered aperture measurements are scoped under. Two screens
    /// share a key only when their name and pixel size both match, so a value
    /// measured on one display can never surface as a remembered value on a
    /// different one.
    static func screenKey(localizedName: String, width: CGFloat, height: CGFloat) -> String {
        "\(localizedName)|\(Int(width))x\(Int(height))"
    }

    static func preferredScreenIndex(notched: [Bool], builtIn: [Bool], pointerIndex: Int?, mainIndex: Int?) -> Int? {
        if let pointerIndex, notched.indices.contains(pointerIndex), notched[pointerIndex] { return pointerIndex }
        if let notchIndex = notched.firstIndex(of: true) { return notchIndex }
        if let builtInIndex = builtIn.firstIndex(of: true), notched.indices.contains(builtInIndex) { return builtInIndex }
        if let pointerIndex, notched.indices.contains(pointerIndex) { return pointerIndex }
        if let mainIndex, notched.indices.contains(mainIndex) { return mainIndex }
        return notched.indices.first
    }

    /// Where the notch is, in three tiers of confidence.
    ///
    /// The auxiliary areas are the exact answer, but AppKit documents them as
    /// the *unobscured* strips beside the notch, and they go empty whenever
    /// nothing beside the notch is unobscured - a full-screen app, a hidden menu
    /// bar. Falling straight through to the notchless layout there is what made
    /// the lit notch come and go: same Mac, same screen, a differently shaped
    /// overlay in a different place. So the second tier trusts
    /// `safeAreaInsets.top`, which keeps reporting the notch height when the
    /// strips beside it have gone quiet, and reuses the width last measured on
    /// this screen.
    ///
    /// A third tier covers the case where the inset itself also reads zero -
    /// not just the strips. That leaves nothing left to measure from, so this
    /// falls back to the height (and width) last measured on this exact
    /// screen. Without it, a screen this code has already confirmed has a
    /// notch would collapse to a zero-height aperture and draw nothing at
    /// all, because `rememberedApertureWidth` alone cannot rescue a height
    /// that was never remembered. A screen with no remembered value here -
    /// because it never showed a notch in the first place - keeps falling
    /// through to the notchless layout below, exactly as it does today.
    static func resolveAperture(
        screenFrame: CGRect,
        safeAreaInsets: NSEdgeInsets,
        auxiliaryTopLeftArea: CGRect?,
        auxiliaryTopRightArea: CGRect?,
        backingScaleFactor: CGFloat,
        rememberedApertureWidth: CGFloat? = nil,
        rememberedApertureHeight: CGFloat? = nil
    ) -> OverlayApertureGeometry {
        let fallbackWidth = min(max(screenFrame.width * 0.17, 152), 192)
        let topInset = max(0, safeAreaInsets.top)

        var aperture = CGRect(
            x: screenFrame.midX - fallbackWidth * 0.5,
            y: screenFrame.maxY,
            width: fallbackWidth,
            height: 0
        )
        var hasPhysicalNotch = false

        if
            let auxiliaryTopLeftArea,
            let auxiliaryTopRightArea
        {
            let gapWidth = auxiliaryTopRightArea.minX - auxiliaryTopLeftArea.maxX
            if gapWidth > 40 {
                let apertureBottom = min(auxiliaryTopLeftArea.minY, auxiliaryTopRightArea.minY)
                let measuredHeight = max(screenFrame.maxY - apertureBottom, topInset)
                aperture = CGRect(
                    x: auxiliaryTopLeftArea.maxX,
                    y: screenFrame.maxY - max(measuredHeight, 24),
                    width: gapWidth,
                    height: max(measuredHeight, 24)
                )
                hasPhysicalNotch = true
            }
        }

        if !hasPhysicalNotch, topInset > 0 {
            // A screen with a top inset has a notch, whatever the strips beside
            // it are currently willing to say.
            let width = rememberedApertureWidth ?? fallbackWidth
            let height = max(topInset, 24)
            aperture = CGRect(
                x: screenFrame.midX - width * 0.5,
                y: screenFrame.maxY - height,
                width: width,
                height: height
            )
            hasPhysicalNotch = true
        }

        if !hasPhysicalNotch, let rememberedApertureHeight, rememberedApertureHeight > 0 {
            // Strips and inset have both gone quiet, but this exact screen has
            // shown a real notch before. Keep drawing that notch instead of
            // collapsing to the flat layout: the caller scopes this value to
            // one screen, so a screen that never measured a notch never
            // reaches this branch and is unaffected.
            let width = rememberedApertureWidth ?? fallbackWidth
            let height = rememberedApertureHeight
            aperture = CGRect(
                x: screenFrame.midX - width * 0.5,
                y: screenFrame.maxY - height,
                width: width,
                height: height
            )
            hasPhysicalNotch = true
        }

        let scale = max(1, backingScaleFactor)
        // Preserve the approved preview proportions at the measured hardware
        // notch size: 112 px aperture in a 520 px renderer, displayed in a
        // 1040 x 232 stage. This keeps the physical notch quiet and restores the
        // full-size tunnel without changing its pinned steady-state renderer.
        let previewWidthRatio: CGFloat = 520 / 112
        let previewHeightRatio: CGFloat = 232 / 1_040
        let panelWidth = pixelAlignedSize(
            min(
                screenFrame.width * 0.56,
                max(aperture.width * previewWidthRatio, aperture.width + 320)
            ),
            scale: scale
        )
        let animationHeight = pixelAlignedSize(
            max(184, min(220, panelWidth * previewHeightRatio)),
            scale: scale
        )
        let panelTop = hasPhysicalNotch ? screenFrame.maxY : aperture.minY
        let panelFrame = CGRect(
            x: pixelAligned(aperture.midX - panelWidth * 0.5, scale: scale, lineWidth: 0),
            y: pixelAligned(aperture.minY - animationHeight, scale: scale, lineWidth: 0),
            width: panelWidth,
            height: pixelAlignedSize(panelTop - (aperture.minY - animationHeight), scale: scale)
        )

        return OverlayApertureGeometry(
            screenFrame: screenFrame,
            aperture: aperture,
            panelFrame: panelFrame,
            backingScaleFactor: scale,
            hasPhysicalNotch: hasPhysicalNotch
        )
    }
}

private final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class OverlayController: NSObject {
    private let panel: OverlayPanel
    private let rendererView: OverlayWebRendererView
    private let onFullScreenBurst: (OverlayState) -> Void
    private let onLongWorkStart: (OverlayState) -> Void
    private let onLongWorkCancel: () -> Void
    private var longWorkState: OverlayState?

    private enum Owner: Equatable {
        case dictation
        case refining
        case meeting
        case learning
        case message
    }

    private struct Layer {
        let id = UUID()
        let owner: Owner
        var state: OverlayState
        var level: CGFloat
        var message: String?
    }

    // Bottom to top. Releasing one layer reveals the layer below it.
    private var layers: [Layer] = []
    private var apertureGeometry: OverlayApertureGeometry?
    /// The notch as last measured, in screen coordinates, for anything that
    /// hangs off it - the panel under the notch positions itself from this
    /// rather than measuring a second time. `nil` until the first layout.
    var currentAperture: CGRect? { apertureGeometry?.aperture }
    private var panelHideWorkItem: DispatchWorkItem?
    private var releaseWorkItems: [UUID: DispatchWorkItem] = [:]

    var style: OverlayStyle {
        get {
            let stored = UserDefaults.standard.string(forKey: OverlayStyle.storageKey)
            let resolved = OverlayStyle.resolved(rawValue: stored)
            if stored != resolved.rawValue {
                UserDefaults.standard.set(resolved.rawValue, forKey: OverlayStyle.storageKey)
            }
            return resolved
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: OverlayStyle.storageKey)
            renderCurrentState()
        }
    }

    var glow: OverlayGlow {
        get { OverlayGlow.resolved(rawValue: UserDefaults.standard.string(forKey: OverlayGlow.storageKey)) }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: OverlayGlow.storageKey)
            renderCurrentState()
        }
    }

    var texture: OverlayTexture {
        get { OverlayTexture.resolved(rawValue: UserDefaults.standard.string(forKey: OverlayTexture.storageKey)) }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: OverlayTexture.storageKey)
            renderCurrentState()
        }
    }

    init(
        onFullScreenBurst: @escaping (OverlayState) -> Void,
        onLongWorkStart: @escaping (OverlayState) -> Void = { _ in },
        onLongWorkCancel: @escaping () -> Void = {}
    ) {
        self.onFullScreenBurst = onFullScreenBurst
        self.onLongWorkStart = onLongWorkStart
        self.onLongWorkCancel = onLongWorkCancel
        panel = OverlayPanel(
            contentRect: CGRect(x: 0, y: 0, width: 360, height: 96),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        rendererView = OverlayWebRendererView(frame: CGRect(x: 0, y: 0, width: 360, height: 96))
        super.init()
        buildPanel()
        positionPanel()
    }

    func show(state: OverlayState) {
        switch state {
        case .recording:
            remove(owner: .refining)
            remove(owner: .message)
            acquire(owner: .dictation, state: .recording, level: 0, newLayer: true)
        case .processing:
            acquire(owner: .dictation, state: .processing, level: max(level(for: .dictation), 0.68))
        case .refining:
            showRefining(message: nil)
        case .meeting:
            showMeeting()
        case .meetingSummarizing:
            showMeetingSummarizing()
        case .learning:
            _ = showLearning()
        }
    }

    func update(level newLevel: CGFloat) {
        let target = layers.lastIndex(where: { $0.owner == .dictation }) ?? layers.indices.last
        guard let target else { return }
        layers[target].level = OverlayMath.clamp(newLevel)
        if panel.isVisible, target == layers.indices.last {
            renderCurrentState()
        }
    }

    /// Whether the overlay is on screen. Read by tests and by callers that must
    /// not fight the refining state.
    var isPresenting: Bool { panel.isVisible }

    var isShowingRefining: Bool { panel.isVisible && layers.last?.owner == .refining }

    var currentDictationLayerID: UUID? { layers.last(where: { $0.owner == .dictation })?.id }

    /// Whether the gold teaching light is still the thing on the notch. A pass
    /// can outlive its own indicator - a dictation starting mid-pass takes the
    /// notch - and the closing flash must not then fire in the wrong colour on
    /// something else's overlay.
    var isShowingLearning: Bool { panel.isVisible && layers.last?.owner == .learning }

    /// A refining overlay outlives the gesture that started it: the same key
    /// release that fires the third tap also runs the stray-tap cleanup, and
    /// that cleanup used to hide the glow one frame after it appeared. Only the
    /// burst, or a new dictation, ends this state.
    func hide(force: Bool = false) {
        guard let layer = layers.last else { return }
        if layer.state.holdsOverlay, !force { return }
        release(layer.id)
    }

    func hide(ifCurrent id: UUID?, force: Bool = false) {
        guard let id, layers.last?.id == id else { return }
        hide(force: force)
    }

    func burst(ifCurrent id: UUID?, reason: String) {
        guard let id, layers.last?.id == id else { return }
        burst(reason: reason)
    }

    /// The thinking state: white, building, no dimming behind it.
    func showRefining(message: String?) {
        remove(owner: .dictation)
        remove(owner: .message)
        acquire(owner: .refining, state: .refining, level: 0, message: message, newLayer: true)
    }

    /// The payoff. Fires the flash and lets it play before the panel goes away.
    func burst(then hideAfter: TimeInterval = 0.52, reason: String = "unspecified") {
        guard let layer = layers.last, panel.isVisible else { return }
        // Instrumentation only, no change to what is drawn. An impulse the user
        // did not ask for is a bug, and a flash that has already gone leaves no
        // evidence, so every one of them says who asked and in what state.
        DebugLogger.shared.log(
            "burst reason=\(reason) state=\(layer.state.rendererID)",
            source: "Overlay"
        )
        longWorkState = nil
        if layer.state == .refining { onFullScreenBurst(layer.state) }
        setMessage(nil, for: layer.id)
        renderCurrentState()
        let workItem = DispatchWorkItem { [weak self] in self?.release(layer.id) }
        cancelRelease(for: layer.id)
        releaseWorkItems[layer.id] = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + hideAfter, execute: workItem)
    }

    /// A teaching or audit pass started. Gold notch for as long as it runs.
    /// Refuses to appear over a dictation or a meeting: the pass is background
    /// work and has no business interrupting the thing in the user's hands.
    @discardableResult
    func showLearning() -> Bool {
        acquireBackground(owner: .learning, state: .learning, level: 0)
        return true
    }

    /// Background learning either flashes while visible or quietly yields when
    /// a foreground owner is currently using the notch.
    func finishLearning() {
        guard let layer = layers.first(where: { $0.owner == .learning }) else { return }
        if layers.last?.id == layer.id {
            burst(reason: "glossary pass finished")
        } else {
            release(layer.id)
        }
    }

    /// A meeting is running: violet notch, no dim, no waveform, no message. It
    /// stays up for the whole meeting.
    func showMeeting() {
        remove(owner: .dictation)
        remove(owner: .refining)
        remove(owner: .message)
        acquire(owner: .meeting, state: .meeting, level: 0, newLayer: true)
    }

    /// The meeting stopped and the summary is being written: the same violet,
    /// brighter and climbing, until burst() lands with the finished summary.
    func showMeetingSummarizing() {
        acquire(owner: .meeting, state: .meetingSummarizing, level: 0)
    }

    @discardableResult
    func finishMeeting(shouldBurst: Bool) -> Bool {
        guard let layer = layers.first(where: { $0.owner == .meeting }) else { return false }
        if shouldBurst, layers.last?.id == layer.id {
            burst(reason: "meeting summary landed")
            return true
        }
        release(layer.id)
        return false
    }

    @discardableResult
    func showMessage(_ message: String, isListening: Bool) -> UUID {
        if let top = layers.last, top.owner == .dictation || top.owner == .refining {
            release(top.id)
        }
        acquire(
            owner: .message,
            state: isListening ? .recording : .processing,
            level: isListening ? 0 : 0.68,
            message: message,
            newLayer: true
        )
        return layers.last!.id
    }

    func hideMessage(_ id: UUID) {
        guard let top = layers.last, top.id == id, top.owner == .message else { return }
        release(id)
    }

    private func acquire(
        owner: Owner,
        state: OverlayState,
        level: CGFloat,
        message: String? = nil,
        newLayer: Bool = false
    ) {
        cancelPanelHide()
        if newLayer || owner == .message {
            remove(owner: owner)
            layers.append(Layer(owner: owner, state: state, level: level, message: message))
        } else if let index = layers.firstIndex(where: { $0.owner == owner }) {
            var layer = layers.remove(at: index)
            cancelRelease(for: layer.id)
            layer.state = state
            layer.level = level
            layer.message = message
            layers.append(layer)
        } else {
            layers.append(Layer(owner: owner, state: state, level: level, message: message))
        }
        presentTopLayer()
    }

    private func acquireBackground(owner: Owner, state: OverlayState, level: CGFloat) {
        cancelPanelHide()
        if let index = layers.firstIndex(where: { $0.owner == owner }) {
            layers[index].state = state
            layers[index].level = level
            layers[index].message = nil
        } else {
            layers.insert(Layer(owner: owner, state: state, level: level, message: nil), at: 0)
        }
        presentTopLayer()
    }

    private func remove(owner: Owner) {
        for layer in layers.filter({ $0.owner == owner }) {
            release(layer.id)
        }
    }

    private func release(_ id: UUID) {
        cancelRelease(for: id)
        guard let index = layers.firstIndex(where: { $0.id == id }) else { return }
        let wasTop = index == layers.count - 1
        let released = layers.remove(at: index)
        guard wasTop else { return }
        if longWorkState == released.state {
            longWorkState = nil
            onLongWorkCancel()
        }
        if layers.last != nil {
            presentTopLayer()
        } else {
            DebugLogger.shared.log("hide state=\(released.state.rendererID)", source: "Overlay")
            render(layer: released, visible: false)
            let workItem = DispatchWorkItem { [weak self] in
                guard let self, self.layers.isEmpty else { return }
                self.panel.orderOut(nil)
            }
            panelHideWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + hideDelay, execute: workItem)
        }
    }

    private func cancelRelease(for id: UUID) {
        releaseWorkItems.removeValue(forKey: id)?.cancel()
    }

    private func cancelPanelHide() {
        panelHideWorkItem?.cancel()
        panelHideWorkItem = nil
    }

    private func presentTopLayer() {
        guard let state = layers.last?.state else { return }
        syncLongWork(for: state)
        cancelPanelHide()
        positionPanel()
        panel.orderFrontRegardless()
        renderCurrentState(visible: true)
        DebugLogger.shared.log(
            "show state=\(state.rendererID) panel=\(panel.frame.integral) visible=\(panel.isVisible) occluded=\(!panel.occlusionState.contains(.visible))",
            source: "Overlay"
        )
    }

    private func syncLongWork(for state: OverlayState) {
        let drivesComet = state == .refining
        if longWorkState == state { return }
        if longWorkState != nil {
            onLongWorkCancel()
            longWorkState = nil
        }
        if drivesComet {
            longWorkState = state
            onLongWorkStart(state)
        }
    }

    private func level(for owner: Owner) -> CGFloat {
        layers.last(where: { $0.owner == owner })?.level ?? 0
    }

    private func setMessage(_ message: String?, for id: UUID) {
        guard let index = layers.firstIndex(where: { $0.id == id }) else { return }
        layers[index].message = message
    }

    private var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private var hideDelay: TimeInterval {
        reduceMotion ? 0.10 : 0.16
    }

    private func buildPanel() {
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.maximumWindow)))
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.alphaValue = 1

        rendererView.frame = CGRect(origin: .zero, size: panel.frame.size)
        rendererView.autoresizingMask = [.width, .height]
        panel.contentView = rendererView
    }

    /// Notch dimensions last observed on each screen, including observations
    /// from the top inset when the auxiliary strips are already unavailable.
    private var rememberedApertureWidths: [String: CGFloat] = [:]
    private var rememberedApertureHeights: [String: CGFloat] = [:]
    private var lastLayoutSignature: String?

    private func positionPanel() {
        let screens = NSScreen.screens
        guard !screens.isEmpty else {
            if lastLayoutSignature != "no-screens" {
                DebugLogger.shared.log("no screens available for notch placement", source: "Overlay")
                lastLayoutSignature = "no-screens"
            }
            return
        }
        let geometries = screens.map { screen in
            let key = OverlayMath.screenKey(
                localizedName: screen.localizedName,
                width: screen.frame.width,
                height: screen.frame.height
            )
            return OverlayMath.resolveAperture(
                screenFrame: screen.frame,
                safeAreaInsets: screen.safeAreaInsets,
                auxiliaryTopLeftArea: screen.auxiliaryTopLeftArea,
                auxiliaryTopRightArea: screen.auxiliaryTopRightArea,
                backingScaleFactor: screen.backingScaleFactor,
                rememberedApertureWidth: rememberedApertureWidths[key],
                rememberedApertureHeight: rememberedApertureHeights[key]
            )
        }
        let pointer = NSEvent.mouseLocation
        let pointerIndex = screens.firstIndex(where: { $0.frame.contains(pointer) })
        let mainIndex = NSScreen.main.flatMap { main in screens.firstIndex(where: { $0 === main }) }
        let builtIn = screens.map { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return false
            }
            return CGDisplayIsBuiltin(CGDirectDisplayID(number.uint32Value)) != 0
        }
        guard let index = OverlayMath.preferredScreenIndex(
            notched: geometries.map(\.hasPhysicalNotch),
            builtIn: builtIn,
            pointerIndex: pointerIndex,
            mainIndex: mainIndex
        ) else { return }
        let screen = screens[index]
        let geometry = geometries[index]
        let key = OverlayMath.screenKey(
            localizedName: screen.localizedName,
            width: screen.frame.width,
            height: screen.frame.height
        )
        if geometry.hasPhysicalNotch {
            rememberedApertureWidths[key] = geometry.aperture.width
            rememberedApertureHeights[key] = geometry.aperture.height
        }
        let layoutSignature = "\(key)|\(screen.safeAreaInsets.top)|\(screen.auxiliaryTopLeftArea != nil)|\(geometry.hasPhysicalNotch)|\(geometry.aperture)"
        if layoutSignature != lastLayoutSignature {
            DebugLogger.shared.log(
                "screen=\(key) safeTop=\(screen.safeAreaInsets.top) auxiliary=\(screen.auxiliaryTopLeftArea != nil) notch=\(geometry.hasPhysicalNotch) aperture=\(geometry.aperture) panel=\(geometry.panelFrame)",
                source: "Overlay"
            )
            lastLayoutSignature = layoutSignature
        }
        apertureGeometry = geometry
        if panel.frame != geometry.panelFrame {
            panel.setFrame(geometry.panelFrame, display: false)
            rendererView.frame = CGRect(origin: .zero, size: geometry.panelFrame.size)
            rendererView.layer?.contentsScale = screen.backingScaleFactor
        }
    }

    private func renderCurrentState(visible explicitVisibility: Bool? = nil) {
        guard let layer = layers.last else { return }
        render(layer: layer, visible: explicitVisibility)
    }

    private func render(layer: Layer, visible explicitVisibility: Bool? = nil) {
        let rawLevel = OverlayMath.clamp(layer.level)
        let style = self.style
        let nativeState = OverlayNativeState(
            styleID: style.rawValue,
            glowID: style == .elements ? glow.rawValue : "",
            textureID: style == .elements ? texture.rawValue : "",
            stateID: layer.state.rendererID,
            rawLevel: rawLevel,
            quantizedLevel: OverlayMath.quantizedLevel(rawLevel),
            apertureWidth: apertureGeometry?.aperture.width ?? panel.frame.width / 2.6,
            apertureHeight: apertureGeometry?.aperture.height ?? 0,
            visible: explicitVisibility ?? panel.isVisible,
            message: layer.message,
            reduceMotion: reduceMotion,
            burstToken: 0
        )
        rendererView.apply(state: nativeState)
    }
}
