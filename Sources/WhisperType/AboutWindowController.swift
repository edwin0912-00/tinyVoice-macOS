import AppKit

/// tinyVoice's About window. No marketing, because there is nothing to sell -
/// this is a statement of fact for someone wondering what they installed:
/// which build this is, where its data lives, and that none of it leaves the
/// machine. See `CLAUDE.md`'s "Non-negotiables", "Nothing paid, nothing
/// remote" - this window is the one place that promise is written down for a
/// person rather than assumed from behaviour.
final class AboutWindowController: NSWindowController {

    convenience init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 310),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "About " + AboutWindowController.appName()
        window.isReleasedWhenClosed = false
        window.center()
        self.init(window: window)
        WindowChrome.install(content: AboutWindowController.buildContentView(), in: window)
    }

    func showWindow() {
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - Bundle-read facts

    /// `CFBundleDisplayName` first - it is what Finder and Spotlight show for
    /// this app - falling back to `CFBundleName`, and only then to the
    /// literal string, for a bundle that somehow carries neither key (a test
    /// bundle, say).
    static func appName(bundle: Bundle = .main) -> String {
        (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? "tinyVoice"
    }

    static func shortVersion(bundle: Bundle = .main) -> String {
        (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "?"
    }

    static func buildNumber(bundle: Bundle = .main) -> String {
        (bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "?"
    }

    /// "1.2.0 (42)" - read fresh from the bundle each call, never cached and
    /// never hand-typed, so a release that bumps `Info.plist` (see
    /// `CLAUDE.md`'s "Releasing a version") can never leave this window
    /// naming the wrong build.
    static func versionLine(bundle: Bundle = .main) -> String {
        "Version \(shortVersion(bundle: bundle)) (\(buildNumber(bundle: bundle)))"
    }

    /// The same "AED Whisper" Application Support directory every other file
    /// owner in this app computes for itself - `RecordingStore`,
    /// `TranscriptLog`, `StyleRules` and the rest each keep their own copy of
    /// this rather than reaching into one another (see this file's sibling
    /// doc comments, "duplicated rather than reached into"), because none of
    /// them may be edited to expose it for this task. Read-only here: this
    /// window only ever names the path, never writes into it.
    static func dataDirectory(fileManager: FileManager = .default) -> URL {
        let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("AED Whisper", isDirectory: true)
    }

    // MARK: - Layout

    static func buildContentView(brandImage: NSImage? = nil, bundle: Bundle = .main) -> NSView {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 380, height: 310))
        let mark = NSImageView()
        mark.image = brandImage ?? Bundle.main.resourceURL.flatMap {
            NSImage(contentsOf: $0.appendingPathComponent("Brand/15-waiting.png"))
        }
        mark.imageScaling = .scaleProportionallyUpOrDown
        mark.setAccessibilityLabel("tiny family CRT mark")
        mark.translatesAutoresizingMaskIntoConstraints = false

        let name = NSTextField(labelWithString: appName(bundle: bundle))
        name.font = DesignTokens.Font.title
        name.alignment = .center

        let version = NSTextField(labelWithString: versionLine(bundle: bundle))
        version.font = DesignTokens.Font.caption
        version.textColor = DesignTokens.Color.textSecondary
        version.alignment = .center

        let summary = NSTextField(wrappingLabelWithString: "Menu bar dictation and meeting notes.")
        summary.font = DesignTokens.Font.body
        summary.alignment = .center

        let dataLine = NSTextField(wrappingLabelWithString: "Data: \((dataDirectory().path as NSString).abbreviatingWithTildeInPath)")
        dataLine.font = DesignTokens.Font.caption
        dataLine.textColor = DesignTokens.Color.textSecondary
        dataLine.alignment = .center
        dataLine.lineBreakMode = .byTruncatingMiddle

        let localLine = NSTextField(labelWithString: "Local models by default.")
        localLine.font = DesignTokens.Font.caption
        localLine.textColor = DesignTokens.Color.textSecondary
        localLine.alignment = .center

        let reveal = NSButton(title: "Show data folder", target: nil, action: #selector(revealDataFolder))
        reveal.target = self
        reveal.bezelStyle = .rounded
        reveal.image = NSImage(systemSymbolName: "folder", accessibilityDescription: "Show data folder")
        reveal.imagePosition = .imageLeading
        let stack = NSStackView(views: [mark, name, version, summary, localLine, dataLine, reveal])
        stack.orientation = .vertical
        stack.spacing = DesignTokens.Spacing.s
        stack.edgeInsets = NSEdgeInsets(top: DesignTokens.Spacing.l, left: DesignTokens.Spacing.l,
                                       bottom: DesignTokens.Spacing.l, right: DesignTokens.Spacing.l)
        stack.alignment = .centerX
        stack.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(stack)
        NSLayoutConstraint.activate([
            mark.widthAnchor.constraint(equalToConstant: 64),
            mark.heightAnchor.constraint(equalToConstant: 64),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor)
        ])
        return container
    }

    @objc private static func revealDataFolder() {
        NSWorkspace.shared.activateFileViewerSelecting([dataDirectory()])
    }
}
