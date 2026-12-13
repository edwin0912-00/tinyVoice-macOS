import AppKit

/// Experimental live view of what is being dictated.
///
/// Parakeet is not a streaming model: it takes a chunk of audio and returns the
/// whole text for it. So this is not real streaming - every tick re-recognises
/// the take from the start and replaces the text on screen. Words can therefore
/// change until the take ends, which is exactly why this is a separate mode and
/// off by default.
///
/// It never touches the dictation path: it reads copies of the file the recorder
/// is writing, and the final transcript is still produced the usual way.
@MainActor
final class LivePreviewController {

    /// The screen is almost black on purpose: this mode is for watching the
    /// words, not the desktop.
    static let dimOpacity: Double = 0.98
    static let tickInterval: TimeInterval = 0.8

    var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: "live.preview.enabled") }
        set { UserDefaults.standard.set(newValue, forKey: "live.preview.enabled") }
    }

    private var window: NSWindow?
    private var label: NSTextField?
    private var timer: Timer?
    private var tickInFlight = false
    private var recordingURL: URL?
    private let engine: WhisperEngine
    private let dimmer: ScreenDimmer

    init(engine: WhisperEngine, dimmer: ScreenDimmer) {
        self.engine = engine
        self.dimmer = dimmer
    }

    func start(recordingURL: URL) {
        guard isEnabled else { return }
        self.recordingURL = recordingURL
        dimmer.previewOpacity(Self.dimOpacity)
        presentWindow()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: Self.tickInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        recordingURL = nil
        tickInFlight = false
        window?.orderOut(nil)
        window = nil
        label = nil
        dimmer.endPreview()
    }

    // MARK: - Window

    private func presentWindow() {
        guard window == nil, let screen = NSScreen.main else { return }
        let panel = NSPanel(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.maximumWindow)))
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let text = NSTextField(labelWithString: "…")
        text.font = .systemFont(ofSize: 44, weight: .medium)
        text.textColor = .white
        text.alignment = .center
        text.lineBreakMode = .byWordWrapping
        text.maximumNumberOfLines = 6
        text.frame = NSRect(
            x: screen.frame.width * 0.1,
            y: screen.frame.height * 0.35,
            width: screen.frame.width * 0.8,
            height: screen.frame.height * 0.3
        )
        panel.contentView?.addSubview(text)
        panel.orderFront(nil)

        window = panel
        label = text
    }

    // MARK: - Ticking

    private func tick() {
        guard !tickInFlight, let recordingURL else { return }
        tickInFlight = true
        let directory = FileManager.default.temporaryDirectory
        let engine = self.engine
        Task { [weak self] in
            defer { Task { @MainActor in self?.tickInFlight = false } }
            guard let copy = PartialWaveFile.makeDecodableCopy(of: recordingURL, in: directory) else { return }
            guard let text = try? await engine.transcribePreview(audioURL: copy), !text.isEmpty else { return }
            await MainActor.run { self?.label?.stringValue = text }
        }
    }
}
