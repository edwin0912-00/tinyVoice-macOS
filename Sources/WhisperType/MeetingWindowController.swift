import AppKit
import AVFoundation

// MARK: - Speaker colour

/// Assigns each speaker in a meeting a stable colour: `You` always gets the
/// meeting violet, everyone else gets the next colour off a small fixed
/// palette, in the order they are first seen. Calling `color(for:)` again
/// for a speaker already seen returns the same colour it got the first
/// time - that memoisation, not the palette itself, is the thing a caller
/// actually depends on, since it is what keeps one speaker's dot the same
/// colour for the whole meeting regardless of which row asks first.
///
/// Not `@MainActor` and not tied to `NSTableView` at all - it is pure
/// bookkeeping over `NSColor` values, which is exactly why it can be
/// exercised directly in a model-level test with no window involved.
struct SpeakerColorAssigner {
    /// The one identity violet - `DesignTokens.swift`'s own `accentIdentity`
    /// doc comment names this exact literal (`MeetingWindowController.swift:18`)
    /// as one of three independently-tuned "You" violets it consolidates,
    /// alongside `AppDelegate.meetingRecordTint` and the now-deleted
    /// `AppDelegate.meetingSummaryTint`. `transcriptCell(row:)` below keeps
    /// this row's own *dot* on the deeper `accentIdentityGlyph` instead -
    /// see that call site's own comment for why it does not follow this
    /// value.
    static let you = DesignTokens.Color.accentIdentity

    /// Offered after violet, in this order, so the second speaker heard in
    /// any meeting always reads the same colour as the second speaker in
    /// any other meeting - a small consistency that costs nothing.
    static let palette: [NSColor] = [
        NSColor(calibratedRed: 0.30, green: 0.82, blue: 0.65, alpha: 1),
        NSColor(calibratedRed: 0.88, green: 0.64, blue: 0.35, alpha: 1),
        NSColor(calibratedRed: 0.45, green: 0.68, blue: 0.95, alpha: 1),
        NSColor(calibratedRed: 0.90, green: 0.55, blue: 0.62, alpha: 1)
    ]

    private var assigned: [String: NSColor] = [:]
    private var nextPaletteIndex = 0

    mutating func color(for speakerID: String) -> NSColor {
        if speakerID == "You" { return Self.you }
        if let existing = assigned[speakerID] { return existing }
        let color = Self.palette[nextPaletteIndex % Self.palette.count]
        nextPaletteIndex += 1
        assigned[speakerID] = color
        return color
    }
}

// MARK: - Summary gist

/// Turns a meeting summary's full text into the one line the meeting list
/// shows: its first sentence.
enum MeetingGist {
    /// The first sentence of `text` - up to and including the first `.`,
    /// `!`, or `?`. A summary that never uses sentence-ending punctuation
    /// (a single short line, say) has no such mark to find, so this falls
    /// back to the first non-empty line, and failing that, the whole
    /// trimmed text - it always returns *something* rather than an empty
    /// gist, which is the one property the list row actually needs.
    static func firstSentence(of text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        if let markRange = trimmed.rangeOfCharacter(from: CharacterSet(charactersIn: ".!?")) {
            let sentence = trimmed[trimmed.startIndex...markRange.lowerBound]
            let cleaned = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty { return cleaned }
        }

        if let newlineRange = trimmed.rangeOfCharacter(from: .newlines) {
            let firstLine = trimmed[trimmed.startIndex..<newlineRange.lowerBound]
                .trimmingCharacters(in: .whitespaces)
            if !firstLine.isEmpty { return firstLine }
        }

        return trimmed
    }
}

// MARK: - Absent transcript/summary reason

/// Why a meeting has nothing to show - shared between the meeting list's
/// second line (when there is no summary) and the transcript area's empty
/// state (when there are no segments), so the two views never give a
/// person two different explanations for the same silent meeting.
///
/// Both callers only ever ask this when the meeting has zero segments, so
/// the one signal available to tell the two real cases apart is time: a
/// meeting older than every meeting that *does* have a transcript predates
/// the format; one no older than that just had nothing said in it. When no
/// meeting anywhere has a transcript yet, there is no such boundary to
/// compare against, so this falls back to the neutral case rather than
/// guessing.
enum MeetingSummaryAbsence {
    case nobodySpoke
    case beforeTranscripts
    case neutral

    var listReason: String {
        switch self {
        case .nobodySpoke: return "no transcript"
        case .beforeTranscripts: return "recorded before transcripts existed"
        case .neutral: return "no transcript"
        }
    }

    var emptyStateHeading: String {
        switch self {
        case .nobodySpoke: return "Nobody spoke during this meeting"
        case .beforeTranscripts: return "Recorded before transcripts existed"
        case .neutral: return "No transcript for this meeting"
        }
    }

    var emptyStateBody: String {
        switch self {
        case .nobodySpoke: return "The recording has no speech to transcribe."
        case .beforeTranscripts: return "It predates saved transcripts in this app."
        case .neutral: return "This meeting has no saved transcript."
        }
    }

    /// - Parameters:
    ///   - row: the meeting being explained. Callers only ask this once
    ///     `row.segmentCount == 0` - a meeting that has segments is never
    ///     "absent" in the first place.
    ///   - allMeetings: every meeting known, used only to find the newest
    ///     `startedAt` among the ones that *do* have a transcript.
    static func reason(for row: MeetingSummaryRow, among allMeetings: [MeetingSummaryRow]) -> MeetingSummaryAbsence {
        guard row.segmentCount == 0 else { return .nobodySpoke }
        guard let newestWithTranscript = allMeetings
            .filter({ $0.segmentCount > 0 })
            .map(\.startedAt)
            .max()
        else {
            return .neutral
        }
        return row.startedAt < newestWithTranscript ? .beforeTranscripts : .nobodySpoke
    }
}

/// Lets a person open a past meeting, read it, and jump straight to any
/// line's audio.
///
/// Two lists, side by side: every meeting on disk on the left, newest first,
/// and the selected meeting's transcript on the right, one row per segment,
/// laid out like a conversation rather than a spreadsheet. Double-clicking a
/// transcript row seeks an `AVAudioPlayer` to that segment's own chunk file
/// and offset - `MeetingBrowser.audioLocation` already worked out where that
/// is; nothing here decides it.
///
/// Keep it plain. This is a beta.
@MainActor
final class MeetingWindowController: NSObject {

    private(set) var panel: NSPanel?
    private var contentView: NSView?
    private(set) var meetingsTable: NSTableView!
    private(set) var transcriptTable: NSTableView!
    private var statusLabel: NSTextField!
    private var voicesButton: NSButton!
    private var exportButton: NSButton!
    private var summaryText: NSTextView!

    private var headerDateLabel: NSTextField!
    private var headerFactsLabel: NSTextField!

    private var transcriptScroll: NSScrollView!
    private var emptyStateView: NSView!
    private var emptyStateHeadingLabel: NSTextField!
    private var emptyStateBodyLabel: NSTextField!
    private var playRecordingButton: NSButton!
    private var transcribeAgainButton: NSButton!

    private let browser: MeetingBrowser
    private var directory = SpeakerDirectory.load()
    private var player: AVAudioPlayer?
    private var colorAssigner = SpeakerColorAssigner()

    private var meetings: [MeetingSummaryRow] = []
    private(set) var transcript: [MeetingSegment] = []
    private var lastMeasuredColumnWidth: CGFloat = 0
    private var isRemeasuringTranscriptRows = false
    private(set) var selectedMeetingID: String?

    var currentMeetingID: String? { selectedMeetingID }

    /// Opens the speaker window ("Voices…") for the currently selected
    /// meeting. Set by whoever owns both windows (`AppDelegate`) - this
    /// controller only knows the meeting id it wants opened, never the
    /// speaker window itself.
    var openVoices: ((String) -> Void)?

    /// The lifecycle owner supplies the idempotent retry action.
    var transcribeAgain: ((String) -> Void)?

    init(browser: MeetingBrowser = MeetingBrowser()) {
        self.browser = browser
    }

    func show() {
        // Standalone entry point: builds its own panel and hosts the same
        // content a library section would, then does the window-only part
        // (`libraryContentView()`/`libraryDidBecomeVisible()` do not order a
        // window front - that is this method's job, and the library shell's).
        if panel == nil { buildPanel() }
        libraryDidBecomeVisible()
        panel?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - Layout

    /// Builds the panel that hosts this screen when it opens as its own
    /// window. The content itself comes from `libraryContentView()`, built
    /// once and shared with whatever else might host it.
    func buildPanel() {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 920, height: 640),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        panel.title = "Meetings"
        panel.isReleasedWhenClosed = false
        panel.center()
        let content = libraryContentView()
        WindowChrome.install(content: content, in: panel)
        content.layoutSubtreeIfNeeded()
        let fitting = content.fittingSize
        panel.minSize = NSSize(
            width: max(680, ceil(fitting.width)),
            height: max(440, ceil(fitting.height))
        )
        self.panel = panel

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidResize(_:)),
            name: NSWindow.didResizeNotification,
            object: panel
        )
    }

    /// Builds the screen's content view - meetings list, header, summary and
    /// transcript - and nothing about the window it might sit in. Built once;
    /// callers keep the returned view rather than asking again, so switching
    /// away and back (library sidebar) or reopening (standalone panel) never
    /// rebuilds it.
    private func buildContent() -> NSView {
        let content = NSView()

        // MARK: Meetings list

        let meetingsHeading = NSTextField(labelWithString: "Meetings")
        meetingsHeading.font = DesignTokens.Font.heading

        meetingsTable = NSTableView()
        // Alternating stripes keep drawing past the last row, which reads as
        // a screen full of empty placeholders rather than an empty list.
        meetingsTable.usesAlternatingRowBackgroundColors = false
        meetingsTable.rowHeight = 44
        meetingsTable.headerView = nil
        meetingsTable.dataSource = self
        meetingsTable.delegate = self

        let meetingColumn = NSTableColumn(identifier: .init("meeting"))
        meetingColumn.title = "Meeting"
        meetingColumn.width = 260
        meetingsTable.addTableColumn(meetingColumn)

        let meetingsScroll = NSScrollView()
        meetingsScroll.documentView = meetingsTable
        meetingsScroll.hasVerticalScroller = true
        meetingsScroll.borderType = .noBorder
        meetingsScroll.translatesAutoresizingMaskIntoConstraints = false

        let meetingsColumn = NSStackView(views: [meetingsHeading, meetingsScroll])
        meetingsColumn.orientation = .vertical
        meetingsColumn.alignment = .leading
        meetingsColumn.spacing = 8
        meetingsColumn.translatesAutoresizingMaskIntoConstraints = false
        meetingsColumn.widthAnchor.constraint(equalToConstant: 280).isActive = true

        // MARK: Header - date, facts, and the two actions for whatever
        // meeting is selected.

        headerDateLabel = NSTextField(labelWithString: " ")
        headerDateLabel.font = DesignTokens.Font.title

        headerFactsLabel = NSTextField(labelWithString: " ")
        headerFactsLabel.font = DesignTokens.Font.caption
        headerFactsLabel.textColor = DesignTokens.Color.textSecondary

        let headerTextColumn = NSStackView(views: [headerDateLabel, headerFactsLabel])
        headerTextColumn.orientation = .vertical
        headerTextColumn.alignment = .leading
        headerTextColumn.spacing = 2

        voicesButton = NSButton(title: "Voices…", target: self, action: #selector(openVoicesForSelectedMeeting))
        voicesButton.bezelStyle = .rounded
        exportButton = NSButton(title: "Export…", target: self, action: #selector(showExportMenu(_:)))
        exportButton.bezelStyle = .rounded

        let headerButtons = NSStackView(views: [voicesButton, exportButton])
        headerButtons.orientation = .horizontal
        headerButtons.spacing = 8

        let headerSpacer = NSView()
        headerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let headerRow = NSStackView(views: [headerTextColumn, headerSpacer, headerButtons])
        headerRow.orientation = .horizontal
        headerRow.alignment = .top
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        // MARK: Summary

        // The summary is the thing a person came for; the transcript is the
        // evidence under it. It used to be a file you had to find in Finder.
        let summaryHeading = NSTextField(labelWithString: "Summary")
        summaryHeading.font = DesignTokens.Font.caption
        summaryHeading.textColor = DesignTokens.Color.textSecondary

        summaryText = NSTextView()
        summaryText.isEditable = false
        summaryText.drawsBackground = false
        summaryText.font = DesignTokens.Font.body
        summaryText.textContainerInset = NSSize(width: 4, height: 4)

        let summaryScroll = NSScrollView()
        summaryScroll.documentView = summaryText
        summaryScroll.hasVerticalScroller = true
        summaryScroll.borderType = .noBorder
        summaryScroll.drawsBackground = false
        summaryScroll.translatesAutoresizingMaskIntoConstraints = false

        // MARK: Transcript

        statusLabel = NSTextField(labelWithString: "")
        statusLabel.font = DesignTokens.Font.caption
        statusLabel.textColor = DesignTokens.Color.textSecondary

        transcriptTable = NSTableView()
        transcriptTable.usesAlternatingRowBackgroundColors = false
        transcriptTable.rowHeight = 44
        transcriptTable.headerView = nil
        transcriptTable.dataSource = self
        transcriptTable.delegate = self
        transcriptTable.target = self
        transcriptTable.doubleAction = #selector(playSelectedSegment)
        transcriptTable.intercellSpacing = NSSize(width: 0, height: 0)
        transcriptTable.columnAutoresizingStyle = .uniformColumnAutoresizingStyle

        let segmentColumn = NSTableColumn(identifier: .init("segment"))
        segmentColumn.title = ""
        segmentColumn.width = 460
        segmentColumn.resizingMask = .autoresizingMask
        transcriptTable.addTableColumn(segmentColumn)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(transcriptColumnDidResize(_:)),
            name: NSTableView.columnDidResizeNotification,
            object: transcriptTable
        )

        transcriptScroll = NSScrollView()
        transcriptScroll.documentView = transcriptTable
        transcriptScroll.hasVerticalScroller = true
        transcriptScroll.borderType = .noBorder
        transcriptScroll.translatesAutoresizingMaskIntoConstraints = false

        emptyStateView = buildEmptyStateView()
        emptyStateView.translatesAutoresizingMaskIntoConstraints = false
        emptyStateView.isHidden = true

        let transcriptContainer = NSView()
        transcriptContainer.translatesAutoresizingMaskIntoConstraints = false
        transcriptContainer.addSubview(transcriptScroll)
        transcriptContainer.addSubview(emptyStateView)
        NSLayoutConstraint.activate([
            transcriptScroll.leadingAnchor.constraint(equalTo: transcriptContainer.leadingAnchor),
            transcriptScroll.trailingAnchor.constraint(equalTo: transcriptContainer.trailingAnchor),
            transcriptScroll.topAnchor.constraint(equalTo: transcriptContainer.topAnchor),
            transcriptScroll.bottomAnchor.constraint(equalTo: transcriptContainer.bottomAnchor),
            emptyStateView.leadingAnchor.constraint(equalTo: transcriptContainer.leadingAnchor),
            emptyStateView.trailingAnchor.constraint(equalTo: transcriptContainer.trailingAnchor),
            emptyStateView.topAnchor.constraint(equalTo: transcriptContainer.topAnchor),
            emptyStateView.bottomAnchor.constraint(equalTo: transcriptContainer.bottomAnchor)
        ])

        let transcriptHint = NSTextField(labelWithString: "Double-click a line to play its audio.")
        transcriptHint.font = DesignTokens.Font.caption
        transcriptHint.textColor = DesignTokens.Color.textTertiary

        let transcriptColumn = NSStackView(views: [
            headerRow,
            summaryHeading, summaryScroll,
            transcriptContainer, transcriptHint, statusLabel
        ])
        transcriptColumn.orientation = .vertical
        transcriptColumn.alignment = .leading
        transcriptColumn.spacing = 10
        transcriptColumn.translatesAutoresizingMaskIntoConstraints = false
        transcriptColumn.setCustomSpacing(8, after: headerRow)

        let root = NSStackView(views: [meetingsColumn, transcriptColumn])
        root.orientation = .horizontal
        root.alignment = .top
        root.spacing = 16
        root.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(root)

        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            root.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -18),
            meetingsScroll.widthAnchor.constraint(equalTo: meetingsColumn.widthAnchor),
            meetingsScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 300),
            headerRow.widthAnchor.constraint(equalTo: transcriptColumn.widthAnchor),
            transcriptContainer.widthAnchor.constraint(greaterThanOrEqualToConstant: 460),
            transcriptContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 260),
            summaryScroll.widthAnchor.constraint(equalTo: transcriptContainer.widthAnchor),
            summaryScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 120)
        ])

        return content
    }

    private func buildEmptyStateView() -> NSView {
        emptyStateHeadingLabel = NSTextField(labelWithString: "")
        emptyStateHeadingLabel.font = DesignTokens.Font.heading
        emptyStateHeadingLabel.alignment = .center

        emptyStateBodyLabel = NSTextField(labelWithString: "")
        emptyStateBodyLabel.font = DesignTokens.Font.body
        emptyStateBodyLabel.textColor = DesignTokens.Color.textSecondary
        emptyStateBodyLabel.alignment = .center
        emptyStateBodyLabel.lineBreakMode = .byWordWrapping
        emptyStateBodyLabel.maximumNumberOfLines = 3
        emptyStateBodyLabel.preferredMaxLayoutWidth = 260

        playRecordingButton = NSButton(title: "Play the recording", target: self, action: #selector(playRecordingFromStart))
        playRecordingButton.bezelStyle = .rounded
        transcribeAgainButton = NSButton(title: "Transcribe again", target: self, action: #selector(requestTranscribeAgain))
        transcribeAgainButton.bezelStyle = .rounded

        let buttonRow = NSStackView(views: [playRecordingButton, transcribeAgainButton])
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 8

        let column = NSStackView(views: [emptyStateHeadingLabel, emptyStateBodyLabel, buttonRow])
        column.orientation = .vertical
        column.alignment = .centerX
        column.spacing = 8

        let container = NSView()
        container.addSubview(column)
        column.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            column.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            column.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            column.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor, constant: 20),
            column.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -20)
        ])
        return container
    }

    @objc private func windowDidResize(_ note: Notification) {
        transcriptTable?.sizeLastColumnToFit()
        remeasureVisibleTranscriptRows()
    }

    @objc private func transcriptColumnDidResize(_ note: Notification) {
        remeasureVisibleTranscriptRows()
    }

    func remeasureVisibleTranscriptRows() {
        guard let table = transcriptTable, !transcript.isEmpty, !isRemeasuringTranscriptRows else { return }
        let currentWidth = table.tableColumns.first?.width ?? table.bounds.width
        guard currentWidth > 0, currentWidth != lastMeasuredColumnWidth else { return }
        isRemeasuringTranscriptRows = true
        defer { isRemeasuringTranscriptRows = false }
        lastMeasuredColumnWidth = currentWidth

        let visible = table.rows(in: table.visibleRect)
        let rowsToUpdate: IndexSet
        if visible.location != NSNotFound && visible.length > 0 {
            rowsToUpdate = IndexSet(integersIn: visible.location..<(visible.location + visible.length))
        } else {
            rowsToUpdate = IndexSet(0..<transcript.count)
        }
        table.noteHeightOfRows(withIndexesChanged: rowsToUpdate)
    }

    // MARK: - Data

    private func reloadMeetings() {
        meetings = browser.meetings()
        meetingsTable.reloadData()
        guard let meetingID = Self.preferredMeetingID(previousID: selectedMeetingID, meetings: meetings) else {
            transcript = []
            selectedMeetingID = nil
            transcriptTable.reloadData()
            loadSummary(meetingID: nil)
            updateHeader()
            updateEmptyState()
            return
        }
        let row = meetings.firstIndex { $0.meetingID == meetingID } ?? 0
        meetingsTable.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        loadTranscript(meetingID: meetingID)
        loadSummary(meetingID: meetingID)
    }

    static func preferredMeetingID(
        previousID: String?,
        meetings: [MeetingSummaryRow]
    ) -> String? {
        if let previousID, meetings.contains(where: { $0.meetingID == previousID }) {
            return previousID
        }
        return meetings.first?.meetingID
    }

    private func loadSummary(meetingID: String?) {
        guard let meetingID, let text = browser.summaryText(for: meetingID) else {
            summaryText.string = meetingID == nil
                ? ""
                : "This meeting has no summary. It either had no speech in it, or it "
                    + "was still being written when the app last closed."
            return
        }
        summaryText.string = text
        summaryText.scrollRangeToVisible(NSRange(location: 0, length: 0))
    }

    private func loadTranscript(meetingID: String) {
        selectedMeetingID = meetingID
        transcript = browser.transcript(for: meetingID)
        lastMeasuredColumnWidth = 0

        colorAssigner = SpeakerColorAssigner()
        for segment in transcript {
            _ = colorAssigner.color(for: segment.speakerID)
        }

        transcriptTable.reloadData()
        statusLabel.stringValue = ""
        updateHeader()
        updateEmptyState()
    }

    private func updateHeader() {
        guard let meetingID = selectedMeetingID,
              let row = meetings.first(where: { $0.meetingID == meetingID })
        else {
            headerDateLabel.stringValue = meetings.isEmpty ? "No meetings yet" : "Select a meeting"
            headerFactsLabel.stringValue = ""
            voicesButton.isEnabled = false
            exportButton.isEnabled = false
            transcribeAgainButton.isEnabled = false
            return
        }
        headerDateLabel.stringValue = Self.formattedDate(row.startedAt)
        headerFactsLabel.stringValue = Self.headerFacts(for: row)
        voicesButton.isEnabled = true
        exportButton.isEnabled = true
    }

    private func updateEmptyState() {
        guard let meetingID = selectedMeetingID,
              let row = meetings.first(where: { $0.meetingID == meetingID })
        else {
            emptyStateHeadingLabel.stringValue = "No meetings yet"
            emptyStateBodyLabel.stringValue = "Start Meeting Mode to record one."
            playRecordingButton.isHidden = true
            transcribeAgainButton.isHidden = true
            transcribeAgainButton.isEnabled = false
            setEmptyStateVisible(true)
            return
        }
        guard transcript.isEmpty else {
            setEmptyStateVisible(false)
            return
        }
        let absence = MeetingSummaryAbsence.reason(for: row, among: meetings)
        emptyStateHeadingLabel.stringValue = absence.emptyStateHeading
        emptyStateBodyLabel.stringValue = absence.emptyStateBody
        playRecordingButton.isHidden = false
        transcribeAgainButton.isHidden = false
        transcribeAgainButton.isEnabled = transcribeAgain != nil
        setEmptyStateVisible(true)
    }

    private func setEmptyStateVisible(_ visible: Bool) {
        emptyStateView.isHidden = !visible
        transcriptScroll.isHidden = visible
    }

    private func speakerLabel(for segment: MeetingSegment) -> String {
        if let profileID = segment.profileID,
           let name = directory.speakers.first(where: { $0.id == profileID })?.name {
            return name
        }
        return segment.speakerID
    }

    /// The gist shown on a meeting's second list line: the first sentence
    /// of its summary, or - when it has none - a short placeholder saying
    /// why, shown in tertiary italic by the caller.
    private func gist(for row: MeetingSummaryRow) -> (text: String, isPlaceholder: Bool) {
        if let summary = browser.summaryText(for: row.meetingID) {
            let sentence = MeetingGist.firstSentence(of: summary)
            if !sentence.isEmpty { return (sentence, false) }
        }
        if row.segmentCount > 0 {
            // It has a transcript but no summary yet - the "still being
            // written" case `loadSummary` already explains at length; here
            // there is room only for a few words.
            return ("summary not written yet", true)
        }
        return (MeetingSummaryAbsence.reason(for: row, among: meetings).listReason, true)
    }

    private static func formattedDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    private static func formatClock(startMs: Int) -> String {
        let totalSeconds = max(0, startMs / 1000)
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return String(format: "%d:%02d", minutes, seconds)
    }

    private static func headerFacts(for row: MeetingSummaryRow) -> String {
        let minutes = Int(row.duration / 60)
        let durationText = minutes >= 1 ? "\(minutes) min" : "\(Int(row.duration)) s"
        var facts = [durationText]
        if row.segmentCount > 0 {
            facts.append("\(row.segmentCount) line\(row.segmentCount == 1 ? "" : "s")")
            facts.append("\(row.speakerCount) speaker\(row.speakerCount == 1 ? "" : "s")")
        } else {
            facts.append("no transcript")
        }
        if row.hasSystemLane { facts.append("both lanes") }
        return facts.joined(separator: " · ")
    }

    // MARK: - Row height

    /// Shared with `TranscriptCellView`'s own layout constants, so the
    /// height this computes can never drift out of sync with what the cell
    /// actually lays out.
    static func transcriptRowHeight(for segment: MeetingSegment, availableWidth: CGFloat) -> CGFloat {
        let metrics = TranscriptCellView.Metrics.self
        let textWidth = metrics.textWidth(for: availableWidth)
        let font = DesignTokens.Font.body
        let text = segment.displayText.isEmpty ? " " : segment.displayText
        let bounds = (text as NSString).boundingRect(
            with: NSSize(width: textWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font, .paragraphStyle: metrics.bodyParagraphStyle()]
        )
        let total = metrics.topInset + metrics.speakerLineHeight + metrics.lineSpacing
            + ceil(bounds.height) + metrics.bottomInset
        return max(32, total)
    }

    // MARK: - Actions

    @objc private func playSelectedSegment() {
        let row = transcriptTable.clickedRow
        guard row >= 0, row < transcript.count, let meetingID = selectedMeetingID else { return }
        let segment = transcript[row]
        guard let location = browser.audioLocation(for: segment, meetingID: meetingID) else {
            statusLabel.stringValue = "That line's audio is not on disk."
            return
        }
        player?.stop()
        do {
            let player = try AVAudioPlayer(contentsOf: location.url)
            player.currentTime = location.offsetSeconds
            player.play()
            self.player = player
        } catch {
            statusLabel.stringValue = "Could not play that line's audio."
        }
    }

    /// The empty-state's "Play the recording" - there is no segment to hand
    /// `audioLocation(for:meetingID:)`, so this plays the meeting's first
    /// mic chunk from its own start instead.
    @objc private func playRecordingFromStart() {
        guard let meetingID = selectedMeetingID else { return }
        guard let url = browser.firstChunkAudioURL(for: meetingID) else {
            statusLabel.stringValue = "This meeting's recording is not on disk."
            return
        }
        player?.stop()
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            player.play()
            self.player = player
        } catch {
            statusLabel.stringValue = "Could not play the recording."
        }
    }

    @objc private func requestTranscribeAgain() {
        guard let meetingID = selectedMeetingID else { return }
        guard let transcribeAgain else {
            statusLabel.stringValue = "Retry is unavailable until Meeting Mode is ready."
            return
        }
        transcribeAgainButton.isEnabled = false
        statusLabel.stringValue = "Transcribing again…"
        transcribeAgain(meetingID)
    }

    /// Root calls this when the lifecycle owner reaches a terminal retry state.
    func transcribeAgainDidFinish(meetingID: String, message: String, failed: Bool) {
        guard selectedMeetingID == meetingID else { return }
        transcribeAgainButton.isEnabled = true
        statusLabel.stringValue = message
        if !failed {
            libraryDidBecomeVisible()
        }
    }

    /// Selects a meeting after Knowledge or another section navigates here.
    /// Returns false when the id is not present in the current browser snapshot.
    @discardableResult
    func selectMeeting(meetingID: String) -> Bool {
        if contentView == nil { _ = libraryContentView() }
        if meetings.isEmpty { libraryDidBecomeVisible() }
        guard let row = meetings.firstIndex(where: { $0.meetingID == meetingID }) else {
            return false
        }
        selectedMeetingID = meetingID
        meetingsTable.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        loadTranscript(meetingID: meetingID)
        loadSummary(meetingID: meetingID)
        return true
    }

    @objc private func openVoicesForSelectedMeeting() {
        guard let meetingID = selectedMeetingID else { return }
        openVoices?(meetingID)
    }

    /// Offers the four export formats for the currently selected meeting.
    /// `MeetingExport` is built fresh here rather than held as a stored
    /// property: it is a plain, stateless reader over `MeetingStore` and
    /// `directory`, and `directory` itself is reloaded every time this
    /// window is shown (see `show()`), so a freshly-built exporter is the
    /// only way a name given in the Voices window since this panel opened
    /// shows up in an export without a relaunch.
    @objc private func showExportMenu(_ sender: NSButton) {
        guard selectedMeetingID != nil else {
            statusLabel.stringValue = "Select a meeting to export."
            return
        }
        let menu = NSMenu()
        let items: [(String, MeetingExportFormat)] = [
            ("Markdown…", .markdown),
            ("JSON…", .json),
            ("SRT…", .srt),
            ("WebVTT…", .vtt)
        ]
        for (title, format) in items {
            let item = NSMenuItem(title: title, action: #selector(exportFormatSelected(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = format
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height), in: sender)
    }

    @objc private func exportFormatSelected(_ sender: NSMenuItem) {
        guard let format = sender.representedObject as? MeetingExportFormat,
              let meetingID = selectedMeetingID
        else { return }

        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(meetingID).\(format.fileExtension)"
        panel.begin { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            do {
                try MeetingExport(directory: self.directory).export(meetingID: meetingID, as: format, to: url)
                self.statusLabel.stringValue = "Exported to \(url.lastPathComponent)."
            } catch {
                self.statusLabel.stringValue = "Export failed: \(error.localizedDescription)"
            }
        }
    }
}

extension MeetingWindowController: LibrarySection {
    /// Built once and kept, so switching to another section and back leaves
    /// the meetings list, the selection and the loaded transcript exactly as
    /// they were.
    func libraryContentView() -> NSView {
        if let contentView { return contentView }
        let built = buildContent()
        contentView = built
        return built
    }

    /// Everything `show()` used to do besides ordering a window front:
    /// reloading speaker names (a name given in the Voices window since this
    /// was last visible should show up without a relaunch) and reloading the
    /// meeting list, which also loads the first meeting's transcript and
    /// summary.
    func libraryDidBecomeVisible() {
        directory = SpeakerDirectory.load()
        reloadMeetings()
    }
}

extension MeetingWindowController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int {
        tableView === meetingsTable ? meetings.count : transcript.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if tableView === meetingsTable {
            return meetingCell(row: row)
        }
        return transcriptCell(tableColumn: tableColumn, row: row)
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        guard tableView === transcriptTable, row < transcript.count else { return nil }
        let rowView = TranscriptRowView()
        rowView.isYou = transcript[row].speakerID == "You"
        return rowView
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard tableView === transcriptTable, row < transcript.count else { return tableView.rowHeight }
        let columnWidth = tableView.tableColumns.first?.width ?? tableView.bounds.width
        return Self.transcriptRowHeight(for: transcript[row], availableWidth: columnWidth)
    }

    func tableViewColumnDidResize(_ notification: Notification) {
        guard let table = notification.object as? NSTableView, table === transcriptTable else { return }
        remeasureVisibleTranscriptRows()
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard let tableView = notification.object as? NSTableView, tableView === meetingsTable else { return }
        let row = meetingsTable.selectedRow
        guard row >= 0, row < meetings.count else { return }
        loadTranscript(meetingID: meetings[row].meetingID)
        loadSummary(meetingID: meetings[row].meetingID)
        // Redraws visible rows so the newly- and previously-selected rows'
        // date labels pick up their semibold/medium weight change.
        meetingsTable.reloadData()
    }

    private func meetingCell(row: Int) -> NSView? {
        guard row < meetings.count else { return nil }
        let meetingRow = meetings[row]
        let minutes = Int(meetingRow.duration / 60)
        let durationText = minutes >= 1 ? "\(minutes) min" : "\(Int(meetingRow.duration)) s"
        let (gistText, isPlaceholder) = gist(for: meetingRow)
        let selected = meetingsTable.selectedRowIndexes.contains(row)

        let cell = MeetingRowCellView()
        cell.configure(
            dateText: Self.formattedDate(meetingRow.startedAt),
            durationText: durationText,
            gist: gistText,
            gistIsPlaceholder: isPlaceholder,
            selected: selected
        )
        return cell
    }

    func transcriptCell(tableColumn: NSTableColumn? = nil, row: Int) -> NSView? {
        guard row < transcript.count else { return nil }
        let segment = transcript[row]
        let cell = TranscriptCellView()
        let isYou = segment.speakerID == "You"
        let columnWidth = tableColumn?.width ?? transcriptTable.tableColumns.first?.width ?? transcriptTable.bounds.width
        cell.configure(
            timeText: Self.formatClock(startMs: segment.startMs),
            speakerText: speakerLabel(for: segment),
            text: segment.displayText,
            // The dot this paints is 6pt (below), under DesignTokens'
            // documented ~8pt threshold for the paler `accentIdentity` to
            // keep contrast - so "You"'s dot stays on `accentIdentityGlyph`
            // even though `SpeakerColorAssigner.you` itself now points at
            // `accentIdentity`. Every other speaker's dot is untouched:
            // their palette colours were never the identity violet this
            // exception is about.
            color: isYou ? DesignTokens.Color.accentIdentityGlyph : colorAssigner.color(for: segment.speakerID),
            columnWidth: columnWidth
        )
        return cell
    }
}

// MARK: - Row views

/// The transcript's single-column row: a time gutter, a speaker line with a
/// colour dot, and the wrapped text below it. `MeetingWindowController`'s
/// `transcriptRowHeight(for:availableWidth:)` measures against exactly
/// these constants, so a layout change here must move `Metrics` with it.
final class TranscriptCellView: NSTableCellView {
    enum Metrics {
        static let leadingInset: CGFloat = 4
        static let timeGutterWidth: CGFloat = 38
        static let gutterToContentGap: CGFloat = 6
        static let trailingInset: CGFloat = 10
        static let topInset: CGFloat = 7
        static let bottomInset: CGFloat = 7
        static let speakerLineHeight: CGFloat = 16
        static let lineSpacing: CGFloat = 3
        /// "A little loose": the body text's line height, applied both to
        /// what is actually drawn (`configure(...)` below) and to the
        /// row-height measurement (`MeetingWindowController.transcriptRowHeight`),
        /// so the two never disagree about how tall a wrapped line is.
        static let bodyLineHeightMultiple: CGFloat = 1.25

        static var totalHorizontalInsets: CGFloat {
            leadingInset + timeGutterWidth + gutterToContentGap + trailingInset
        }

        static func textWidth(for columnWidth: CGFloat) -> CGFloat {
            max(60, columnWidth - totalHorizontalInsets)
        }

        static func bodyParagraphStyle() -> NSParagraphStyle {
            let style = NSMutableParagraphStyle()
            style.lineHeightMultiple = bodyLineHeightMultiple
            return style
        }
    }

    let timeLabel = NSTextField(labelWithString: "")
    let dotView = NSView()
    let speakerLabel = NSTextField(labelWithString: "")
    let textLabel = NSTextField(wrappingLabelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setUp()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setUp() {
        timeLabel.font = .monospacedDigitSystemFont(ofSize: DesignTokens.Font.captionSize, weight: .regular)
        timeLabel.textColor = DesignTokens.Color.textTertiary
        timeLabel.lineBreakMode = .byClipping
        timeLabel.translatesAutoresizingMaskIntoConstraints = false

        dotView.wantsLayer = true
        // DesignTokens.Radius.dot, not a second 3pt copy of the same
        // number - DesignTokens.swift's own `Radius.dot` doc comment
        // already named this exact line as the stray copy it was written
        // to retire.
        dotView.layer?.cornerRadius = DesignTokens.Radius.dot
        dotView.translatesAutoresizingMaskIntoConstraints = false

        speakerLabel.font = NSFont.systemFont(ofSize: DesignTokens.Font.captionSize, weight: .semibold)
        speakerLabel.translatesAutoresizingMaskIntoConstraints = false

        textLabel.font = DesignTokens.Font.body
        textLabel.textColor = DesignTokens.Color.textPrimary
        textLabel.lineBreakMode = .byWordWrapping
        textLabel.maximumNumberOfLines = 0
        textLabel.cell?.usesSingleLineMode = false
        textLabel.cell?.wraps = true
        textLabel.cell?.isScrollable = false
        textLabel.translatesAutoresizingMaskIntoConstraints = false

        let speakerLine = NSStackView(views: [dotView, speakerLabel])
        speakerLine.orientation = .horizontal
        speakerLine.spacing = 6
        speakerLine.alignment = .centerY
        speakerLine.translatesAutoresizingMaskIntoConstraints = false

        let contentStack = NSStackView(views: [speakerLine, textLabel])
        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = Metrics.lineSpacing
        contentStack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(timeLabel)
        addSubview(contentStack)

        NSLayoutConstraint.activate([
            dotView.widthAnchor.constraint(equalToConstant: 6),
            dotView.heightAnchor.constraint(equalToConstant: 6),

            timeLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.leadingInset),
            timeLabel.topAnchor.constraint(equalTo: topAnchor, constant: Metrics.topInset),
            timeLabel.widthAnchor.constraint(equalToConstant: Metrics.timeGutterWidth),

            contentStack.leadingAnchor.constraint(
                equalTo: timeLabel.trailingAnchor, constant: Metrics.gutterToContentGap
            ),
            contentStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Metrics.trailingInset),
            textLabel.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
            contentStack.topAnchor.constraint(equalTo: topAnchor, constant: Metrics.topInset),
            contentStack.bottomAnchor.constraint(
                lessThanOrEqualTo: bottomAnchor, constant: -Metrics.bottomInset
            )
        ])
    }

    override func layout() {
        super.layout()
        if bounds.width > 0 {
            let width = Metrics.textWidth(for: bounds.width)
            if textLabel.preferredMaxLayoutWidth != width {
                textLabel.preferredMaxLayoutWidth = width
            }
        }
    }

    func configure(
        timeText: String,
        speakerText: String,
        text: String,
        color: NSColor,
        columnWidth: CGFloat = 460
    ) {
        timeLabel.stringValue = timeText
        dotView.layer?.backgroundColor = color.cgColor
        speakerLabel.stringValue = speakerText
        textLabel.preferredMaxLayoutWidth = Metrics.textWidth(for: columnWidth)
        // Attributed, not `stringValue`, so the loose line height that
        // `transcriptRowHeight` reserves space for is the line height that
        // actually draws - otherwise wrapped lines sit tighter than the row
        // measured them at.
        textLabel.attributedStringValue = NSAttributedString(
            string: text,
            attributes: [
                .font: textLabel.font as Any,
                .foregroundColor: DesignTokens.Color.textPrimary,
                .paragraphStyle: Metrics.bodyParagraphStyle()
            ]
        )
    }
}

/// Paints the faint violet background behind `You`'s rows. Selection is
/// still drawn by the superclass's own `drawSelection`, which this leaves
/// untouched.
private final class TranscriptRowView: NSTableRowView {
    var isYou = false

    override func drawBackground(in dirtyRect: NSRect) {
        guard isYou else { return }
        SpeakerColorAssigner.you.withAlphaComponent(0.08).setFill()
        dirtyRect.fill()
    }
}

/// The meeting list's row: a date + duration line, and a one-line gist
/// underneath it.
private final class MeetingRowCellView: NSTableCellView {
    private let dateLabel = NSTextField(labelWithString: "")
    private let durationLabel = NSTextField(labelWithString: "")
    private let gistLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setUp()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setUp() {
        durationLabel.font = .monospacedDigitSystemFont(ofSize: DesignTokens.Font.captionSize, weight: .regular)
        durationLabel.textColor = DesignTokens.Color.textTertiary
        durationLabel.setContentHuggingPriority(.required, for: .horizontal)

        let dateRow = NSStackView(views: [dateLabel, durationLabel])
        dateRow.orientation = .horizontal
        dateRow.spacing = 6
        dateRow.alignment = .firstBaseline

        gistLabel.lineBreakMode = .byTruncatingTail
        gistLabel.maximumNumberOfLines = 1

        let column = NSStackView(views: [dateRow, gistLabel])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 3
        column.translatesAutoresizingMaskIntoConstraints = false

        addSubview(column)
        NSLayoutConstraint.activate([
            column.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            column.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4),
            column.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            column.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -4)
        ])
    }

    func configure(dateText: String, durationText: String, gist: String, gistIsPlaceholder: Bool, selected: Bool) {
        dateLabel.stringValue = dateText
        dateLabel.font = NSFont.systemFont(ofSize: DesignTokens.Font.bodySize, weight: selected ? .semibold : .medium)

        durationLabel.stringValue = durationText

        gistLabel.stringValue = gist
        gistLabel.font = gistIsPlaceholder
            ? NSFontManager.shared.convert(DesignTokens.Font.caption, toHaveTrait: .italicFontMask)
            : DesignTokens.Font.caption
        gistLabel.textColor = gistIsPlaceholder ? DesignTokens.Color.textTertiary : DesignTokens.Color.textSecondary
    }
}
