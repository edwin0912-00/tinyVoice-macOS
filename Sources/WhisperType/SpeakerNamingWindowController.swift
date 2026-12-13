import AppKit
import AVFoundation

/// Puts names to the voices the meetings collected.
///
/// Two things live in one window: the after-meeting review for whichever
/// meeting is open right now ("This meeting", top - only shown when `show`
/// is given a meeting), and the full cross-meeting voice directory ("Who is
/// who", always shown) - the one place a profile is actually renamed or
/// forgotten, because the name lives once, on the profile
/// (`SpeakerDirectory`, and the invariant in `CLAUDE.md`).
///
/// Nothing here ever assigns a name on its own. Every write - assign to an
/// existing person, create a new one, leave Unknown, rename - is the direct
/// result of a button a person clicked. A suggestion next to a speaker is
/// exactly that: a hint, never applied until "Use suggestion" is clicked.
///
/// Also hostable inside the shared library window as the "Voices" section
/// (`LibraryWindowController`). The content view is the same one `show()`
/// builds into its own panel; only the window each one puts it in differs,
/// so nothing about naming a voice changes depending on which one opened it.
@MainActor
final class SpeakerNamingWindowController: NSObject, LibrarySection {

    // `private(set)`, not `private`: `SpeakerNamingTokensTests` reads
    // `panel.minSize`/`panel.contentView` to prove the minimum size is
    // measured rather than guessed (see `buildPanel()` below) - the same
    // seam `@testable import` already relies on for every `internal`
    // member here, just made explicit for the one property a test needs
    // to read from outside the file. Writing it is still this file's own
    // business alone.
    private(set) var panel: NSPanel?
    private var content: NSView?

    // MARK: All-voices section (cross-meeting directory)

    private var voicesTable: NSTableView!
    private var voicesScroll: NSScrollView!
    private var voicesEmptyLabel: NSTextField!
    private var statusLabel: NSTextField!
    private var directory: SpeakerDirectory
    private var player: AVAudioPlayer?

    // MARK: This-meeting review section

    private var reviewHeading: NSTextField!
    private var reviewStatusLabel: NSTextField!
    private var reviewEmptyLabel: NSTextField!
    private var reviewTable: NSTableView!
    private var reviewScroll: NSScrollView!
    private var reviewControls: NSStackView!
    private var existingProfilePopup: NSPopUpButton!
    private var newNameField: NSTextField!
    private var assignButton: NSButton!
    private var useSuggestionButton: NSButton!
    private var createButton: NSButton!
    private var unknownButton: NSButton!
    private var forgetButton: NSButton!

    /// Injectable confirmation for deterministic workflow tests. Production
    /// falls back to the sheet below.
    var forgetConfirmation: ((String, @escaping () -> Void) -> Void)?

    private var meetingID: String?
    private var meetingStore: MeetingStore?
    private var meetingEmbeddings: [String: [Float]] = [:]
    private var reviewRows: [SpeakerReviewRow] = []

    init(directory: SpeakerDirectory = .load()) {
        self.directory = directory
        super.init()
    }

    /// Shows the window. With no arguments this is the plain cross-meeting
    /// voice directory it has always been. Passing `meetingID` and `store`
    /// additionally shows that meeting's review on top: every system-lane
    /// speaker, how much they talked, and any confident suggestion for who
    /// they are - built by `SpeakerAssignment.review`.
    ///
    /// `embeddings` is this meeting's per-speaker voice print, keyed like
    /// `MeetingSegment.speakerID` ("Speaker 1", ...). Nothing on disk keeps
    /// that once a meeting is filed, so a caller with none still gets a
    /// complete, honest review - just with no suggestions, rather than
    /// invented ones; the plumbing is ready for a caller that has them.
    /// Points this at a meeting without opening anything.
    ///
    /// Hosted in the library window there is no window of its own to order
    /// front, so the two halves of `show()` had to come apart: this is the
    /// half that says which meeting to review, and the caller decides how it
    /// becomes visible. Without this a cross-link from another section would
    /// have to call `show()` and get a second, floating window it never
    /// wanted.
    func configure(meetingID: String?, store: MeetingStore?, embeddings: [String: [Float]]) {
        self.meetingID = meetingID
        self.meetingStore = store
        self.meetingEmbeddings = embeddings
    }

    func show(meetingID: String? = nil, store: MeetingStore? = nil, embeddings: [String: [Float]] = [:]) {
        configure(meetingID: meetingID, store: store, embeddings: embeddings)

        if panel == nil { buildPanel() }
        refreshForVisibility()

        panel?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - LibrarySection

    /// Built once and kept, so switching the library sidebar away from
    /// Voices and back does not lose a half-typed name or a table
    /// selection - the same reason `show()` only builds its panel once.
    func libraryContentView() -> NSView {
        buildContent()
    }

    func libraryDidBecomeVisible() {
        refreshForVisibility()
    }

    /// Everything `show()` does besides ordering its own window front:
    /// reloading the directory from disk, rebuilding this meeting's review,
    /// and showing or hiding the "This meeting" section. Shared with
    /// `libraryDidBecomeVisible()` so reopening from the menu and switching
    /// back to Voices in the library window refresh identically.
    private func refreshForVisibility() {
        directory = SpeakerDirectory.load()
        reloadReview()
        voicesTable.reloadData()
        updateStatus()
        updateVoiceTableState()

        let showingReview = meetingID != nil
        reviewHeading.isHidden = !showingReview
        reviewStatusLabel.isHidden = !showingReview
        reviewScroll.isHidden = !showingReview || reviewRows.isEmpty
        reviewEmptyLabel.isHidden = !showingReview || !reviewRows.isEmpty
        reviewControls.isHidden = !showingReview
        updateControlState()
    }

    // MARK: - Layout

    // Not `private`: `SpeakerNamingTokensTests.makePanel()` calls this
    // directly so it can measure the same panel `show()` would have
    // built, without also running `show()`'s `makeKeyAndOrderFront`/
    // `NSApp.activate` - ordering a real window front and stealing focus
    // is not something a unit test should do, and nothing here needs it.
    func buildPanel() {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 660),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        panel.title = "Voices"
        panel.isReleasedWhenClosed = false
        panel.center()
        let content = buildContent()
        WindowChrome.install(content: content, in: panel)

        // The audit's own worst finding
        // (`loop/evidence/audit-design-20260904.md`, Surface 6): this
        // panel declared a 420pt minimum height against roughly 638pt the
        // "This meeting" and "Who is who" sections actually need stacked
        // together - the state right after a call, and the state this
        // view is still in here, since `refreshForVisibility()` (the only
        // thing that hides "This meeting" when no meeting is open) has not
        // run yet. A ~52% shortfall by hand-summing is what let "Create
        // person" and "Leave Unknown" - the only way to name a new voice -
        // end up below the visible window. Measuring instead of summing by
        // hand a second time: `fittingSize` asks Auto Layout for the same
        // answer the constraints below already encode (including the
        // scroll views' own `greaterThanOrEqualToConstant` floors and the
        // two tables' real column widths), so a future change to any of
        // those numbers keeps `minSize` honest without anyone re-deriving
        // 638 by hand again.
        content.layoutSubtreeIfNeeded()
        panel.minSize = content.fittingSize

        self.panel = panel
    }

    private func buildContent() -> NSView {
        if let content { return content }

        let content = NSView()

        // MARK: This meeting

        // Both headings collapse onto `Font.heading`, not `Font.title`:
        // per `DesignTokens.Font.title`'s own doc comment that token is
        // the app's one "read first" element (a running clock), and
        // "This meeting"/"Who is who" are instead the two peer section
        // headers `Font.heading` is explicitly documented for. The audit's
        // own count for this file was a sixth type scale of 18/15/12/11pt
        // ("Own sixth type scale" - `audit-design-20260904.md`, Surface
        // 6); the 18pt/15pt split between two structurally identical
        // section headings was drift, not a deliberate hierarchy, so both
        // now read the one token that names their shared role instead of
        // one of them keeping its old size by coincidence.
        reviewHeading = NSTextField(labelWithString: "This meeting")
        reviewHeading.font = DesignTokens.Font.heading

        reviewStatusLabel = NSTextField(labelWithString: "")
        reviewStatusLabel.font = DesignTokens.Font.caption
        reviewStatusLabel.textColor = DesignTokens.Color.textSecondary

        reviewEmptyLabel = NSTextField(labelWithString: "No speakers to name in this meeting.")
        reviewEmptyLabel.font = DesignTokens.Font.body
        reviewEmptyLabel.textColor = DesignTokens.Color.textSecondary
        reviewEmptyLabel.isHidden = true

        reviewTable = NSTableView()
        reviewTable.usesAlternatingRowBackgroundColors = true
        reviewTable.backgroundColor = .clear
        reviewTable.rowHeight = DesignTokens.RowHeight.standard
        reviewTable.dataSource = self
        reviewTable.delegate = self

        // Speaker and Suggestion are the two columns the audit measured
        // as clipping - `"Volodymyr Ivanenko? (82%)"` does not fit the old
        // fixed 150pt at 12pt. Both get a `minWidth` measured from real
        // worst-case text at the token font actually drawn in the cell
        // (`reviewCell(tableColumn:row:)` below uses `Font.body` for all
        // four columns now), not a second guessed number, and both can
        // grow: `resizingMask` adds `.userResizingMask` so a person can
        // still widen them by hand, and `columnAutoresizingStyle` below
        // spreads any extra window width across exactly these two
        // (`.uniformColumnAutoresizingStyle` - "distributing equal shares
        // of space simultaneously", straight from `NSTableView.h`) rather
        // than the AppKit default of only ever resizing the last column.
        // Talk time and Status stay at their declared width with an empty
        // `resizingMask`: fixed means neither kind of resizing, not just
        // "no auto-resize".
        let speakerColumn = NSTableColumn(identifier: .init("speaker"))
        speakerColumn.title = "Speaker"
        speakerColumn.minWidth = Self.measuredColumnWidth(fitting: "Speaker 12 · 42 turns")
        speakerColumn.width = speakerColumn.minWidth
        speakerColumn.resizingMask = [.autoresizingMask, .userResizingMask]
        let talkColumn = NSTableColumn(identifier: .init("talk"))
        talkColumn.title = "Talk time"
        talkColumn.width = 80
        talkColumn.resizingMask = []
        let suggestionColumn = NSTableColumn(identifier: .init("suggestion"))
        suggestionColumn.title = "Suggestion"
        suggestionColumn.minWidth = Self.measuredColumnWidth(fitting: "Volodymyr Ivanenko? (82%)")
        suggestionColumn.width = suggestionColumn.minWidth
        suggestionColumn.resizingMask = [.autoresizingMask, .userResizingMask]
        let statusColumn = NSTableColumn(identifier: .init("status"))
        statusColumn.title = "Status"
        statusColumn.width = 150
        statusColumn.resizingMask = []
        [speakerColumn, talkColumn, suggestionColumn, statusColumn].forEach(reviewTable.addTableColumn)
        reviewTable.columnAutoresizingStyle = .uniformColumnAutoresizingStyle

        reviewScroll = NSScrollView()
        reviewScroll.documentView = reviewTable
        reviewScroll.hasVerticalScroller = true
        reviewScroll.borderType = .noBorder
        reviewScroll.drawsBackground = false
        reviewScroll.translatesAutoresizingMaskIntoConstraints = false

        existingProfilePopup = NSPopUpButton()
        existingProfilePopup.translatesAutoresizingMaskIntoConstraints = false
        existingProfilePopup.widthAnchor.constraint(equalToConstant: 180).isActive = true

        assignButton = NSButton(title: "Assign", target: self, action: #selector(assignSelectedToPopupChoice))
        assignButton.bezelStyle = .rounded

        useSuggestionButton = NSButton(title: "Use suggestion", target: self, action: #selector(useSuggestionForSelected))
        useSuggestionButton.bezelStyle = .rounded

        let assignRow = NSStackView(views: [existingProfilePopup, assignButton, useSuggestionButton])
        assignRow.orientation = .horizontal
        assignRow.spacing = DesignTokens.Spacing.s

        newNameField = NSTextField()
        newNameField.placeholderString = "New person's name"
        newNameField.translatesAutoresizingMaskIntoConstraints = false
        newNameField.widthAnchor.constraint(equalToConstant: 180).isActive = true

        createButton = NSButton(title: "Create person", target: self, action: #selector(createPersonForSelected))
        createButton.bezelStyle = .rounded

        unknownButton = NSButton(title: "Leave Unknown", target: self, action: #selector(leaveSelectedUnknown))
        unknownButton.bezelStyle = .rounded

        let createRow = NSStackView(views: [newNameField, createButton, unknownButton])
        createRow.orientation = .horizontal
        createRow.spacing = DesignTokens.Spacing.s

        let reviewHint = NSTextField(labelWithString: "Select a speaker above, then pick what to do with them.")
        reviewHint.font = DesignTokens.Font.caption
        reviewHint.textColor = DesignTokens.Color.textTertiary

        reviewControls = NSStackView(views: [reviewHint, assignRow, createRow])
        reviewControls.orientation = .vertical
        reviewControls.alignment = .leading
        // `Spacing.xs`, not `.s`: this is a label sitting directly over
        // the rows it describes, the same "heading-and-what-follows-it"
        // grouping `LiveMeetingWindowController`'s own `header`/
        // `summarySection` stacks already use `.xs` for - `assignRow`/
        // `createRow` above are the horizontal button rows within it and
        // keep `.s`, the value that precedent uses for a row of controls.
        reviewControls.spacing = DesignTokens.Spacing.xs

        // MARK: All voices

        let heading = NSTextField(labelWithString: "Who is who")
        heading.font = DesignTokens.Font.heading

        statusLabel = NSTextField(labelWithString: "")
        statusLabel.font = DesignTokens.Font.caption
        statusLabel.textColor = DesignTokens.Color.textSecondary

        voicesTable = NSTableView()
        voicesTable.usesAlternatingRowBackgroundColors = true
        voicesTable.backgroundColor = .clear
        // Same constant as `reviewTable` below, not a second independently
        // -chosen number: the audit's own count was three row heights in
        // one window (26/30 here, 44 in `MeetingWindowController`'s
        // visually equivalent tables) with no shared constant anywhere.
        // `DesignTokens.RowHeight.standard` names this file's own two
        // values as the ones that needed to move onto it.
        voicesTable.rowHeight = DesignTokens.RowHeight.standard
        voicesTable.dataSource = self
        voicesTable.delegate = self

        let nameColumn = NSTableColumn(identifier: .init("name"))
        nameColumn.title = "Name"
        nameColumn.width = 180
        let heardColumn = NSTableColumn(identifier: .init("heard"))
        heardColumn.title = "Heard"
        heardColumn.width = 150
        let playColumn = NSTableColumn(identifier: .init("play"))
        playColumn.title = "Sample"
        playColumn.width = 90
        [nameColumn, heardColumn, playColumn].forEach(voicesTable.addTableColumn)

        voicesScroll = NSScrollView()
        voicesScroll.documentView = voicesTable
        voicesScroll.hasVerticalScroller = true
        voicesScroll.borderType = .noBorder
        voicesScroll.drawsBackground = false
        voicesScroll.translatesAutoresizingMaskIntoConstraints = false

        voicesEmptyLabel = NSTextField(labelWithString: "No saved voices yet. Name a speaker after a meeting.")
        voicesEmptyLabel.font = DesignTokens.Font.body
        voicesEmptyLabel.textColor = DesignTokens.Color.textSecondary
        voicesEmptyLabel.isHidden = !directory.speakers.isEmpty

        forgetButton = NSButton(title: "Forget this voice", target: self, action: #selector(forgetSelected))
        forgetButton.bezelStyle = .rounded

        let root = NSStackView(views: [
            reviewHeading, reviewStatusLabel, reviewEmptyLabel, reviewScroll, reviewControls,
            heading, statusLabel, voicesEmptyLabel, voicesScroll, forgetButton
        ])
        root.orientation = .vertical
        root.alignment = .leading
        // `Spacing.m`: this base spacing used to read 10, a value nowhere
        // in the app's own scale - the exact defect `LiveMeetingWindowController
        // .buildPanel()`'s own root stack already names and fixed the
        // same way for its own (also formerly-10) base spacing.
        root.spacing = DesignTokens.Spacing.m
        root.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(root)

        // Each table's own real minimum width - summed from the columns
        // just configured above, not a guessed floor - so `fittingSize`
        // below cannot report a width narrower than what the columns
        // actually need. Without this, measuring `minSize` purely from
        // Auto Layout's own fitting-size pass could shrink the window's
        // minimum width under the review table's four columns (the
        // `equalTo: root.widthAnchor` constraints on both scrolls tie
        // their width to root's, but carry no lower bound of their own),
        // clipping columns at minimum width instead of the rows the audit
        // measured - the same "pushed off the window" defect on the other
        // axis.
        let reviewColumnsMinWidth = reviewTable.tableColumns.reduce(CGFloat(0)) { $0 + max($1.width, $1.minWidth) }
        let voicesColumnsMinWidth = voicesTable.tableColumns.reduce(CGFloat(0)) { $0 + max($1.width, $1.minWidth) }

        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: DesignTokens.Spacing.l),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -DesignTokens.Spacing.l),
            // Top/bottom insets are `Spacing.m` plus a fixed 6pt (18pt
            // total) - the exact 20/18 pattern `DesignTokens.Spacing.l`'s
            // own doc comment already names this file as sharing with
            // `KnowledgeWindowController`, `LiveMeetingWindowController`
            // and `MemoryWindowController`; kept as this sum rather than
            // promoted to a fifth spacing step, same as those three.
            root.topAnchor.constraint(equalTo: content.topAnchor, constant: DesignTokens.Spacing.m + 6),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -(DesignTokens.Spacing.m + 6)),
            reviewScroll.widthAnchor.constraint(equalTo: root.widthAnchor),
            reviewScroll.widthAnchor.constraint(greaterThanOrEqualToConstant: reviewColumnsMinWidth),
            reviewScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 140),
            voicesScroll.widthAnchor.constraint(equalTo: root.widthAnchor),
            voicesScroll.widthAnchor.constraint(greaterThanOrEqualToConstant: voicesColumnsMinWidth),
            voicesScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 220)
        ])
        reviewHeading.isHidden = true
        reviewStatusLabel.isHidden = true
        reviewScroll.isHidden = true
        reviewControls.isHidden = true
        updateVoiceTableState()
        updateControlState()
        self.content = content
        return content
    }

    /// Sizes a column from real text at the token font the cell itself
    /// draws (`Font.body` - see `reviewCell(tableColumn:row:)`), not a
    /// number picked by eye. `fitting` should be the longest realistic
    /// value for that column; the Suggestion column's is the audit's own
    /// cited overflow case (`loop/evidence/audit-design-20260904.md`,
    /// Surface 6): `"Volodymyr Ivanenko? (82%)"` at 12pt did not fit the
    /// old fixed 150pt. `Spacing.s` pads the raw glyph measurement for the
    /// cell's own internal margin, reusing the existing token rather than
    /// inventing a second number for it.
    private static func measuredColumnWidth(fitting text: String) -> CGFloat {
        let glyphWidth = (text as NSString).size(withAttributes: [.font: DesignTokens.Font.body]).width
        return (glyphWidth + DesignTokens.Spacing.s).rounded(.up)
    }

    private func updateStatus() {
        let named = directory.speakers.filter { $0.name != nil }.count
        statusLabel.stringValue = directory.speakers.isEmpty
            ? "No voices recorded yet. Run Meeting Mode with more than one person."
            : "\(directory.speakers.count) voices, \(named) named. A name applies to every later meeting."
    }

    private func updateVoiceTableState() {
        let isEmpty = directory.speakers.isEmpty
        voicesScroll?.isHidden = isEmpty
        voicesEmptyLabel?.isHidden = !isEmpty
    }

    // MARK: - This-meeting review

    private func reloadReview() {
        guard let meetingID, let store = meetingStore else {
            reviewRows = []
            reviewTable?.reloadData()
            reviewStatusLabel?.stringValue = ""
            reviewScroll?.isHidden = true
            reviewEmptyLabel?.isHidden = true
            rebuildExistingProfilePopup()
            return
        }
        reviewRows = SpeakerAssignment.review(
            meetingID: meetingID,
            store: store,
            directory: directory,
            embeddings: meetingEmbeddings
        )
        reviewTable.reloadData()
        reviewStatusLabel.stringValue = reviewRows.isEmpty
            ? "No system-audio speakers in this meeting."
            : "\(reviewRows.count) speaker\(reviewRows.count == 1 ? "" : "s") heard, most talkative first."
        reviewScroll.isHidden = reviewRows.isEmpty
        reviewEmptyLabel.isHidden = !reviewRows.isEmpty
        rebuildExistingProfilePopup()
        updateControlState()
    }

    private func rebuildExistingProfilePopup() {
        guard let existingProfilePopup else { return }
        existingProfilePopup.removeAllItems()
        if directory.speakers.isEmpty {
            existingProfilePopup.addItem(withTitle: "No known people yet")
            existingProfilePopup.isEnabled = false
        } else {
            existingProfilePopup.isEnabled = true
            for speaker in directory.speakers {
                existingProfilePopup.addItem(withTitle: speaker.name ?? "Unnamed voice")
            }
        }
    }

    private func selectedReviewRow() -> SpeakerReviewRow? {
        let row = reviewTable.selectedRow
        guard row >= 0, row < reviewRows.count else { return nil }
        return reviewRows[row]
    }

    @objc private func assignSelectedToPopupChoice() {
        guard let meetingID, let store = meetingStore, let selected = selectedReviewRow() else { return }
        let index = existingProfilePopup.indexOfSelectedItem
        guard index >= 0, index < directory.speakers.count else { return }
        let profile = directory.speakers[index]
        do {
            try SpeakerAssignment.assign(
                speaker: selected.speakerID,
                toProfileID: profile.id,
                meetingID: meetingID,
                store: store,
                directory: &directory,
                embedding: meetingEmbeddings[selected.speakerID]
            )
            directory.save()
            reloadReview()
        } catch {
            DebugLogger.shared.log(
                "assign \(selected.speakerID) -> \(profile.id) failed: \(error.localizedDescription)",
                source: "SpeakerNamingWindowController"
            )
        }
    }

    @objc private func useSuggestionForSelected() {
        guard let meetingID, let store = meetingStore,
              let selected = selectedReviewRow(), let hint = selected.hint
        else {
            return
        }
        do {
            try SpeakerAssignment.assign(
                speaker: selected.speakerID,
                toProfileID: hint.profileID,
                meetingID: meetingID,
                store: store,
                directory: &directory,
                embedding: meetingEmbeddings[selected.speakerID]
            )
            directory.save()
            reloadReview()
        } catch {
            DebugLogger.shared.log(
                "assign \(selected.speakerID) -> suggested \(hint.profileID) failed: \(error.localizedDescription)",
                source: "SpeakerNamingWindowController"
            )
        }
    }

    @objc private func createPersonForSelected() {
        guard let meetingID, let store = meetingStore, let selected = selectedReviewRow() else { return }
        let name = newNameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        do {
            _ = try SpeakerAssignment.createProfile(
                named: name,
                fromSpeaker: selected.speakerID,
                meetingID: meetingID,
                store: store,
                directory: &directory,
                embedding: meetingEmbeddings[selected.speakerID]
            )
            directory.save()
            newNameField.stringValue = ""
            reloadReview()
        } catch {
            DebugLogger.shared.log(
                "create person for \(selected.speakerID) failed: \(error.localizedDescription)",
                source: "SpeakerNamingWindowController"
            )
        }
    }

    @objc private func leaveSelectedUnknown() {
        guard let meetingID, let store = meetingStore, let selected = selectedReviewRow() else { return }
        do {
            try SpeakerAssignment.unassign(speaker: selected.speakerID, meetingID: meetingID, store: store)
            reloadReview()
        } catch {
            DebugLogger.shared.log(
                "unassign \(selected.speakerID) failed: \(error.localizedDescription)",
                source: "SpeakerNamingWindowController"
            )
        }
    }

    private static func formatSeconds(_ seconds: Double) -> String {
        let whole = Int(seconds.rounded())
        let minutes = whole / 60
        let remainder = whole % 60
        return minutes >= 1 ? "\(minutes)m \(remainder)s" : "\(whole)s"
    }

    // MARK: - All-voices actions

    private func updateControlState() {
        let reviewSelection = selectedReviewRow()
        existingProfilePopup?.isEnabled = reviewSelection != nil && !directory.speakers.isEmpty
        newNameField?.isEnabled = reviewSelection != nil
        assignButton?.isEnabled = reviewSelection != nil && !directory.speakers.isEmpty
        useSuggestionButton?.isEnabled = reviewSelection?.hint != nil
        createButton?.isEnabled = reviewSelection != nil
        unknownButton?.isEnabled = reviewSelection != nil
        forgetButton?.isEnabled = (voicesTable?.selectedRow ?? -1) >= 0
    }

    @objc private func forgetSelected() {
        let row = voicesTable.selectedRow
        guard row >= 0, row < directory.speakers.count else { return }
        let speaker = directory.speakers[row]
        let commit: () -> Void = { [weak self] in self?.forgetSpeaker(id: speaker.id) }
        if let forgetConfirmation {
            forgetConfirmation(speaker.id, commit)
            return
        }
        guard let hostWindow = voicesTable.window ?? panel else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Forget \(speaker.name ?? "this voice")?"
        alert.informativeText = "This removes the saved voice profile and sample. Meeting transcripts remain."
        alert.addButton(withTitle: "Forget Voice")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: hostWindow) { response in
            if response == .alertFirstButtonReturn { commit() }
        }
    }

    private func forgetSpeaker(id: String) {
        guard let row = directory.speakers.firstIndex(where: { $0.id == id }) else { return }
        let speaker = directory.speakers[row]
        if let sample = speaker.sampleFile {
            try? FileManager.default.removeItem(
                at: SpeakerDirectory.samplesDirectory.appendingPathComponent(sample)
            )
        }
        directory.speakers.remove(at: row)
        directory.save()
        voicesTable.reloadData()
        voicesTable.deselectAll(nil)
        updateStatus()
        updateVoiceTableState()
        reloadReview()
        updateControlState()
    }

    @objc private func playSample(_ sender: NSButton) {
        let row = sender.tag
        guard row >= 0, row < directory.speakers.count,
              let sample = directory.speakers[row].sampleFile
        else {
            return
        }
        let url = SpeakerDirectory.samplesDirectory.appendingPathComponent(sample)
        player?.stop()
        player = try? AVAudioPlayer(contentsOf: url)
        player?.play()
    }

    @objc private func nameEdited(_ sender: NSTextField) {
        let row = sender.tag
        guard row >= 0, row < directory.speakers.count else { return }
        SpeakerAssignment.rename(profileID: directory.speakers[row].id, to: sender.stringValue, directory: &directory)
        directory.save()
        updateStatus()
        reloadReview()
    }
}

extension SpeakerNamingWindowController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int {
        tableView === reviewTable ? reviewRows.count : directory.speakers.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if tableView === reviewTable {
            return reviewCell(tableColumn: tableColumn, row: row)
        }
        return voicesCell(tableColumn: tableColumn, row: row)
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updateControlState()
    }

    private func reviewCell(tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < reviewRows.count, let identifier = tableColumn?.identifier.rawValue else { return nil }
        let item = reviewRows[row]

        switch identifier {
        case "speaker":
            let turns = "\(item.segmentCount) turn\(item.segmentCount == 1 ? "" : "s")"
            let label = NSTextField(labelWithString: "\(item.label) · \(turns)")
            label.font = DesignTokens.Font.body
            return label

        case "talk":
            let label = NSTextField(labelWithString: Self.formatSeconds(item.totalTalkSeconds))
            label.font = DesignTokens.Font.body
            return label

        case "suggestion":
            let label: NSTextField
            if let hint = item.hint {
                let percent = Int((hint.score * 100).rounded())
                label = NSTextField(labelWithString: "\(hint.profileName ?? "Unnamed voice")? (\(percent)%)")
                label.textColor = DesignTokens.Color.textPrimary
            } else {
                label = NSTextField(labelWithString: "-")
                label.textColor = DesignTokens.Color.textTertiary
            }
            label.font = DesignTokens.Font.body
            return label

        case "status":
            let label: NSTextField
            if let profileID = item.assignedProfileID {
                let name = directory.speakers.first { $0.id == profileID }?.name ?? "Unnamed voice"
                label = NSTextField(labelWithString: "Assigned to \(name)")
                label.textColor = DesignTokens.Color.textPrimary
            } else {
                label = NSTextField(labelWithString: "Unknown")
                label.textColor = DesignTokens.Color.textSecondary
            }
            label.font = DesignTokens.Font.body
            return label

        default:
            return nil
        }
    }

    private func voicesCell(tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < directory.speakers.count, let identifier = tableColumn?.identifier.rawValue else {
            return nil
        }
        let speaker = directory.speakers[row]

        switch identifier {
        case "name":
            let field = NSTextField(string: speaker.name ?? "")
            field.placeholderString = "Unnamed voice"
            // Audit-named defect: `isBordered = false` plus
            // `drawsBackground = false` left this the one editable cell
            // in either table with zero visual cue that it was editable -
            // no border, no background, nothing beyond grey placeholder
            // text when empty. Rounded bezel is the same fix
            // `AssistantPanelView.swift`'s own `questionField` already got
            // for the identical defect (an unstyled `NSTextField` reading
            // as inert text rather than a real control).
            field.isBezeled = true
            field.bezelStyle = .roundedBezel
            field.tag = row
            field.target = self
            field.action = #selector(nameEdited(_:))
            return field

        case "heard":
            let formatter = DateFormatter()
            formatter.dateStyle = .short
            let minutes = Int(speaker.totalSeconds / 60)
            let spoken = minutes >= 1 ? "\(minutes) min" : "\(Int(speaker.totalSeconds)) s"
            let label = NSTextField(labelWithString: "\(formatter.string(from: speaker.lastHeard)) · \(spoken)")
            label.font = DesignTokens.Font.caption
            label.textColor = DesignTokens.Color.textSecondary
            return label

        case "play":
            let button = NSButton(title: "Listen", target: self, action: #selector(playSample(_:)))
            button.bezelStyle = .rounded
            button.controlSize = .small
            button.tag = row
            button.isEnabled = speaker.sampleFile != nil
            return button

        default:
            return nil
        }
    }
}
