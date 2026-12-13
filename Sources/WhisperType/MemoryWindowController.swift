import AppKit

/// The window that asks the dictation history a question.
///
/// Two rules shape it. First, an answer must be traceable: the model's paragraph
/// sits above the dictations it was built from, with their timestamps, so a
/// wrong answer can be seen to come from wrong sources rather than being taken
/// on faith. Second, nothing here may hang: the model is given a bounded time
/// and the sources are shown either way.
///
/// Also a `LibrarySection`: the content this builds is the same content
/// whether it sits in its own panel or in the shared library window, so the
/// building of the view and the building of the panel are kept separate.
@MainActor
final class MemoryWindowController: NSObject, LibrarySection {
    private let engine: WhisperEngine
    private let corrector: TextCorrector
    private let queryStore = RecordingStore(
        directory: FileManager.default.temporaryDirectory.appendingPathComponent("aed-whisper-memory-query", isDirectory: true)
    )
    private lazy var queryRecorder = AudioRecorder(recordingStore: queryStore)

    private(set) var panel: NSPanel?
    /// Built once and kept, in the standalone panel or hosted in the shared
    /// library window alike, so switching away and back does not throw away
    /// a typed query or the timeline's scroll position.
    private var content: NSView?
    private var modeControl: NSSegmentedControl!
    private var queryField: NSSearchField!
    private var recordButton: NSButton!
    private var runButton: NSButton!
    private var statusLabel: NSTextField!
    private var outputView: NSTextView!
    private var revealButton: NSButton!
    private var timelineView: MemoryTimelineView!
    private var timelineCaption: NSTextField!
    private var spinner: NSProgressIndicator!
    private var latestInsight: URL?
    private var analysisTask: Task<Void, Never>?

    init(engine: WhisperEngine, corrector: TextCorrector) {
        self.engine = engine
        self.corrector = corrector
    }

    func show() {
        if panel == nil { buildPanel() }
        panel?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        libraryDidBecomeVisible()
    }

    // MARK: - LibrarySection

    func libraryContentView() -> NSView {
        buildContent()
    }

    func libraryDidBecomeVisible() {
        queryField.window?.makeFirstResponder(queryField)
        if timelineView.centeredEntry == nil { loadTimeline(query: "") }
    }

    // MARK: - Layout

    func buildPanel() {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 780, height: 620),
            // No .fullSizeContentView: this window has an ordinary title bar, and
            // letting content slide under it hid the first row behind the title.
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        panel.title = "Memory"
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = false
        panel.hidesOnDeactivate = false
        panel.center()
        let content = buildContent()
        WindowChrome.install(content: content, in: panel)
        content.layoutSubtreeIfNeeded()
        let fitting = content.fittingSize
        panel.minSize = NSSize(
            width: max(640, ceil(fitting.width)),
            height: max(460, ceil(fitting.height))
        )
        self.panel = panel
    }

    /// Builds the content once and keeps it, so a second call - whether from
    /// the standalone panel or from the shared library window - hands back
    /// the same view rather than a fresh one that has forgotten the query.
    private func buildContent() -> NSView {
        if let content { return content }

        let content = NSView()

        let heading = NSTextField(labelWithString: "Memory")
        heading.font = DesignTokens.Font.title

        modeControl = NSSegmentedControl(
            labels: ["Search", "Today", "Project"],
            trackingMode: .selectOne,
            target: self,
            action: #selector(modeChanged)
        )
        modeControl.selectedSegment = MemoryWorkspace.Mode.search.rawValue

        queryField = NSSearchField()
        queryField.placeholderString = "What do you want to find?"
        queryField.target = self
        queryField.action = #selector(runAnalysis)
        queryField.sendsWholeSearchString = true

        recordButton = NSButton(title: "Dictate", target: self, action: #selector(toggleQueryRecording))
        recordButton.bezelStyle = .rounded
        recordButton.image = NSImage(systemSymbolName: "mic", accessibilityDescription: nil)
        recordButton.imagePosition = .imageLeading

        runButton = NSButton(title: "Ask", target: self, action: #selector(runAnalysis))
        runButton.bezelStyle = .rounded
        runButton.keyEquivalent = "\r"

        spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false

        statusLabel = NSTextField(labelWithString: "Local search ready.")
        statusLabel.font = DesignTokens.Font.caption
        statusLabel.textColor = DesignTokens.Color.textSecondary
        statusLabel.lineBreakMode = .byTruncatingTail

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = true
        scroll.backgroundColor = .textBackgroundColor
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 8

        outputView = NSTextView()
        outputView.isEditable = false
        outputView.isSelectable = true
        outputView.drawsBackground = false
        outputView.textContainerInset = NSSize(width: 14, height: 14)
        outputView.isVerticallyResizable = true
        outputView.autoresizingMask = [.width]
        outputView.textContainer?.widthTracksTextView = true
        scroll.documentView = outputView

        timelineView = MemoryTimelineView()
        timelineView.wantsLayer = true
        timelineView.layer?.cornerRadius = 8
        timelineView.onCenterChanged = { [weak self] entry in
            self?.updateTimelineCaption(entry)
        }

        timelineCaption = NSTextField(labelWithString: "No match selected.")
        timelineCaption.font = DesignTokens.Font.caption
        timelineCaption.textColor = DesignTokens.Color.textTertiary
        timelineCaption.lineBreakMode = .byTruncatingTail

        revealButton = NSButton(title: "Reveal saved note", target: self, action: #selector(revealResult))
        revealButton.bezelStyle = .rounded
        revealButton.isEnabled = false

        let queryRow = NSStackView(views: [queryField, recordButton, runButton])
        queryRow.orientation = .horizontal
        queryRow.spacing = 8
        queryRow.alignment = .firstBaseline

        let statusRow = NSStackView(views: [spinner, statusLabel])
        statusRow.orientation = .horizontal
        statusRow.spacing = 8
        statusRow.alignment = .centerY

        let footer = NSStackView(views: [revealButton, NSView()])
        footer.orientation = .horizontal
        footer.spacing = 8

        let root = NSStackView(views: [heading, modeControl, queryRow, statusRow,
                                       scroll, timelineView, timelineCaption, footer])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 10
        root.setCustomSpacing(4, after: heading)
        root.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(root)

        // Rows stretch to the stack's own width. Constraining them to the root
        // width instead made every row overflow by the inset on both sides.
        for row in [queryRow, statusRow, footer] {
            row.translatesAutoresizingMaskIntoConstraints = false
            row.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        }
        scroll.translatesAutoresizingMaskIntoConstraints = false
        timelineView.translatesAutoresizingMaskIntoConstraints = false

        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            root.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -18),
            modeControl.widthAnchor.constraint(greaterThanOrEqualToConstant: 220),
            scroll.widthAnchor.constraint(equalTo: root.widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 170),
            timelineView.widthAnchor.constraint(equalTo: root.widthAnchor),
            // Seven rows: the centred one plus three of context each way.
            timelineView.heightAnchor.constraint(equalToConstant: 7 * 34),
            queryField.widthAnchor.constraint(greaterThanOrEqualToConstant: 300)
        ])

        render(text: "No answer yet.")
        self.content = content
        return content
    }

    // MARK: - Actions

    @objc private func modeChanged() {
        guard let mode = MemoryWorkspace.Mode(rawValue: modeControl.selectedSegment) else { return }
        switch mode {
        case .search:  queryField.placeholderString = "What do you want to find?"
        case .today:   queryField.placeholderString = "Optional focus for today's brief"
        case .project: queryField.placeholderString = "Which project?"
        }
        queryField.isEnabled = true
    }

    @objc private func runAnalysis() {
        guard let mode = MemoryWorkspace.Mode(rawValue: modeControl.selectedSegment) else { return }
        let query = queryField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if mode != .today && query.isEmpty {
            statusLabel.stringValue = "Type or dictate a question first."
            return
        }

        analysisTask?.cancel()
        setBusy(true, message: mode == .today ? "Reading today…" : "Searching memory…")
        // The timeline is filled from the local index immediately: it does not
        // depend on the model, so there is something to read and scroll while
        // the answer is still being written.
        loadTimeline(query: mode == .today ? "" : query)

        analysisTask = Task { [weak self] in
            guard let self else { return }
            let result = await MemoryWorkspace.analyze(mode: mode, query: query, corrector: self.corrector)
            guard !Task.isCancelled else { return }
            self.present(result: result)
            self.setBusy(false, message: self.summaryLine(for: result))
        }
    }

    @objc private func toggleQueryRecording() {
        if queryRecorder.isRecording {
            recordButton.isEnabled = false
            recordButton.title = "Transcribing…"
            queryRecorder.stopRecording { [weak self] url in
                guard let self else { return }
                guard let url else {
                    self.resetRecordButton(message: "Nothing was recorded.")
                    return
                }
                Task { [weak self] in
                    guard let self else { return }
                    do {
                        let text = try await self.engine.transcribeMeeting(audioURL: url)
                        self.queryStore.discard(url)
                        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else {
                            self.resetRecordButton(message: "Nothing was said.")
                            return
                        }
                        self.queryField.stringValue = trimmed
                        self.resetRecordButton(message: "Heard: \(trimmed)")
                        // A dictated question is a question: run it.
                        self.runAnalysis()
                    } catch {
                        self.queryStore.discard(url)
                        self.resetRecordButton(message: "Could not transcribe that.")
                    }
                }
            }
            return
        }

        guard queryRecorder.startRecording() else {
            statusLabel.stringValue = "Microphone is unavailable."
            return
        }
        recordButton.title = "Stop"
        recordButton.contentTintColor = .systemRed
        statusLabel.stringValue = "Listening… press Stop when done."
    }

    @objc private func revealResult() {
        guard let latestInsight else { return }
        NSWorkspace.shared.activateFileViewerSelecting([latestInsight])
    }

    // MARK: - Presentation

    private func loadTimeline(query: String) {
        let selection = MemoryWorkspace.timeline(query: query)
        timelineView.load(
            entries: selection.entries,
            matches: selection.matchIndices,
            center: selection.bestIndex
        )
        timelineView.window?.makeFirstResponder(timelineView)
    }

    private func updateTimelineCaption(_ entry: TranscriptLog.Entry?) {
        guard let entry else {
            timelineCaption.stringValue = "No match selected."
            return
        }
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        timelineCaption.stringValue = formatter.string(from: entry.date)
    }

    private func resetRecordButton(message: String) {
        recordButton.isEnabled = true
        recordButton.title = "Dictate"
        recordButton.contentTintColor = nil
        statusLabel.stringValue = message
    }

    private func setBusy(_ busy: Bool, message: String) {
        runButton.isEnabled = !busy
        modeControl.isEnabled = !busy
        statusLabel.stringValue = message
        if busy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
    }

    private func summaryLine(for result: MemoryWorkspace.Result) -> String {
        guard result.sourceCount > 0 else { return "No matching dictations." }
        var parts = [result.usedFallback ? "Sources only - local model unavailable" : "Local model answered",
                     "\(result.sourceCount) dictations"]
        if !result.terms.isEmpty {
            parts.append("matched on \(result.terms.prefix(4).joined(separator: ", "))")
        }
        if result.usedFallback { parts.append("local model unavailable, sources only") }
        return parts.joined(separator: " · ")
    }

    /// The answer, then the dictations behind it. Sources are part of the result,
    /// not a debug view: an answer nobody can check is not an answer.
    private func present(result: MemoryWorkspace.Result) {
        latestInsight = result.fileURL
        revealButton.isEnabled = result.fileURL != nil

        let body = NSMutableAttributedString()
        body.append(NSAttributedString(
            string: result.body + "\n",
            attributes: [
                .font: DesignTokens.Font.body,
                .foregroundColor: DesignTokens.Color.textPrimary
            ]
        ))

        guard !result.sources.isEmpty else {
            outputView.textStorage?.setAttributedString(body)
            return
        }

        body.append(NSAttributedString(
            string: "\nSources\n",
            attributes: [
                .font: DesignTokens.Font.heading,
                .foregroundColor: DesignTokens.Color.textSecondary
            ]
        ))

        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d, HH:mm"
        for entry in result.sources.reversed() {
            body.append(NSAttributedString(
                string: "\(formatter.string(from: entry.date))  ",
                attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: DesignTokens.Font.captionSize, weight: .regular),
                    .foregroundColor: DesignTokens.Color.textTertiary
                ]
            ))
            body.append(NSAttributedString(
                string: entry.corrected + "\n",
                attributes: [
                    .font: DesignTokens.Font.caption,
                    .foregroundColor: DesignTokens.Color.textSecondary
                ]
            ))
        }
        outputView.textStorage?.setAttributedString(body)
        outputView.scrollToBeginningOfDocument(nil)
    }

    private func render(text: String) {
        outputView.textStorage?.setAttributedString(NSAttributedString(
            string: text,
            attributes: [
                .font: DesignTokens.Font.body,
                .foregroundColor: DesignTokens.Color.textSecondary
            ]
        ))
    }
}
