import AppKit
import UniformTypeIdentifiers

/// One window for everything the app knows, instead of four windows for four
/// views of the same thing.
///
/// Meetings, Knowledge, Memory and Voices were each built as their own window,
/// each with its own title bar, its own size, its own idea of headings and
/// spacing, and its own menu item to open it. They are not four subjects. They
/// are one subject - what has been said on this Mac - looked at four ways, and
/// presenting them as four windows made a person arrange four windows to answer
/// one question. The sidebar here is the correction: the same four views, one
/// window, one place to come back to.
///
/// The live meeting window deliberately stays outside this. It exists only
/// while a call is running and it is meant to sit small in a corner beside the
/// call, so folding it into a library window a person browses would be the same
/// mistake in the other direction.
///
/// ## One sidebar, not two
///
/// Knowledge used to draw its own Inbox/People/Projects/Search source list
/// inside the content area, which put a second nested sidebar directly beside
/// this one's - the defect this file now avoids. Knowledge's four pages are
/// nested here instead, as child rows under Knowledge, the way a mail app
/// nests mailboxes under an account. `KnowledgeWindowController` draws only
/// the page; which page is showing is this file's decision, carried through
/// `LibrarySection`'s child-aware methods below.
///
/// ## What this owns and what it does not
///
/// This owns the window, the sidebar, and which section (and, for Knowledge,
/// which child page) is showing. It owns none of the content: each section
/// hands over a view it already knew how to build, and keeps every behaviour
/// it already had. That boundary is why this could be added without reopening
/// four working screens - and it is the line to keep, because the moment this
/// file starts knowing what a person or a project row looks like, the four
/// designs start diverging again inside one window rather than across four.
/// Nesting Knowledge's pages does not move that line: this file knows Knowledge
/// has some children with ids and titles, never what any of them contain.
/// Main-actor isolated because every conforming type is a window controller
/// that builds AppKit views. Without this the four conformances each cross
/// into main-actor-isolated code and each earns the same Swift 6 warning,
/// which is the protocol's problem rather than theirs.
@MainActor
protocol LibrarySection: AnyObject {
    /// The view this section shows. Built on first use and kept, so switching
    /// away and back does not throw away scroll position or a typed query.
    func libraryContentView() -> NSView

    /// Called when the section becomes visible. Sections that load on open
    /// (a search that wants focus, a list that wants refreshing) do it here
    /// rather than in their own `show()`, which no longer runs.
    func libraryDidBecomeVisible()

    /// The child-aware form of `libraryDidBecomeVisible()`, called instead of
    /// it whenever the section is entered fresh - from another section, from
    /// a remembered launch state, or from a cross-link. `child` is one of
    /// `libraryChildren`'s ids, or nil to mean "no particular child was
    /// asked for". The default just calls `libraryDidBecomeVisible()`, so a
    /// section with no children never has to know this exists.
    func libraryDidBecomeVisible(child: String?)

    /// Child rows shown nested under this section in the sidebar, in display
    /// order. Empty for every section but Knowledge.
    var libraryChildren: [LibraryChild] { get }

    /// A child row was clicked while this section was already showing -
    /// cheaper than `libraryDidBecomeVisible(child:)`, because nothing about
    /// entering the section changed. Never called for a section with no
    /// children.
    func librarySelectChild(_ id: String)

    /// The child currently on screen, so the sidebar can keep its selection
    /// honest after a choice `libraryDidBecomeVisible(child:)` or
    /// `librarySelectChild(_:)` made on its own (Knowledge always lands on
    /// its own first page when no child was asked for, for instance). Nil
    /// for a section with no children.
    var libraryCurrentChild: String? { get }
}

@MainActor
extension LibrarySection {
    func libraryDidBecomeVisible() {}
    func libraryDidBecomeVisible(child: String?) { libraryDidBecomeVisible() }
    var libraryChildren: [LibraryChild] { [] }
    func librarySelectChild(_ id: String) {}
    var libraryCurrentChild: String? { nil }
}

/// One child row nested under a section - an id `librarySelectChild` and
/// `libraryCurrentChild` deal in, and a title the sidebar draws. Nothing
/// about what the child page shows lives here; that stays the section's.
struct LibraryChild: Equatable {
    let id: String
    let title: String
}

@MainActor
final class LibraryWindowController: NSObject {

    /// The order is the order a person needs them, not alphabetical and not the
    /// order they happened to be built in. Meetings first because that is what
    /// the app records; Knowledge second because it is what meetings become;
    /// Memory third because it searches both; Voices last because it is
    /// maintenance, done once when a new person appears.
    enum Section: String, CaseIterable {
        case meetings
        case knowledge
        case memory
        case voices

        var title: String {
            switch self {
            case .meetings: return "Meetings"
            case .knowledge: return "Knowledge"
            case .memory: return "Memory"
            case .voices: return "Voices"
            }
        }

        /// Shown under the title in the sidebar. One short line saying what the
        /// section answers, because "Knowledge" and "Memory" do not tell a
        /// person which one to click and the difference is not obvious from the
        /// names alone. Kept short on purpose: at the sidebar's default width a
        /// longer line truncates mid-word, which is worse than no subtitle.
        var subtitle: String {
            switch self {
            case .meetings: return "Calls you recorded"
            case .knowledge: return "People, projects, decisions"
            case .memory: return "Search what you said"
            case .voices: return "Put names to speakers"
            }
        }

        var symbol: String {
            switch self {
            case .meetings: return "waveform"
            case .knowledge: return "book.closed"
            case .memory: return "magnifyingglass"
            case .voices: return "person.2"
            }
        }
    }

    /// The section (and, for Knowledge, the child) showing when the window
    /// opens, remembered across launches. A person who lives in one page
    /// should not have to click back to it every time. Stored as
    /// `"<section>"` or `"<section>/<child>"` - the plain form is what this
    /// key already held before children existed, so an old saved value keeps
    /// working.
    private static let lastSectionKey = "library.lastSection"

    private(set) var window: NSWindow?
    /// The sidebar outline view. Not `private`: the tree and selection logic
    /// below is exactly what this feature is, and none of it needs a real
    /// window to check - see `select(_:child:)` and `ensureShell()`. Nothing
    /// outside this file and its tests reaches through it.
    var sidebar: NSOutlineView!
    private var sidebarContainer: NSView?
    private var contentContainer: NSView!
    private var hosted: [Section: NSView] = [:]
    private var current: Section = .meetings
    private var currentChild: String?
    /// Set while `select` is driving the sidebar's own selection, so the
    /// resulting `outlineViewSelectionDidChange` is recognised as an echo
    /// rather than a new click and does not call back into `select`.
    private var isSyncingSelection = false

    /// Supplied by whoever owns the real controllers, so this file never
    /// constructs one and never has to know how they are built or shared.
    private let sections: [Section: LibrarySection]
    private let defaults: UserDefaults

    /// Where "Add document..." writes to - the same database
    /// `KnowledgeIngestion`/`KnowledgeWindowController` read, by default.
    /// Injectable so a test can point it at a scratch file instead of the
    /// real Application Support directory, the same reason `KnowledgeStore`
    /// itself takes a `databaseURL` rather than assuming its default.
    private let knowledgeDatabaseURL: URL
    /// The Knowledge-only toolbar holding "Add document...". Built once,
    /// shown only while `current == .knowledge` - see `select(_:child:)`.
    private lazy var knowledgeToolbar: NSView = makeKnowledgeToolbar()
    /// Where the Knowledge section says, in one plain line per meeting,
    /// what its last extraction pass produced or why it produced nothing.
    /// Built once as an empty shell; its rows are rebuilt on every visit by
    /// `refreshKnowledgeOutcomesPanel()`, unlike `knowledgeToolbar` above,
    /// whose own content never changes underneath it.
    private lazy var knowledgeOutcomesPanel: NSStackView = makeKnowledgeOutcomesPanel()
    /// How many of the most recent meetings the panel above shows - enough
    /// to catch a broken extraction pipeline within normal use without
    /// turning this into a second meetings list (`Meetings` already is one).
    private static let recentMeetingOutcomeCount = 8

    init(
        sections: [Section: LibrarySection],
        defaults: UserDefaults = .standard,
        knowledgeDatabaseURL: URL = KnowledgeIngestion.defaultDatabaseURL()
    ) {
        self.sections = sections
        self.defaults = defaults
        self.knowledgeDatabaseURL = knowledgeDatabaseURL
        super.init()
    }

    func show(section: Section? = nil, child: String? = nil) {
        if window == nil { build() }
        if let section {
            select(section, child: child)
        } else {
            selectRemembered()
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// The window's title is authored whole by this file, on purpose - see
    /// `select(_:child:)`. Setting `NSWindow.subtitle` instead would have
    /// AppKit join it to the title with its own dash, and that dash is not
    /// ours to choose.
    static func windowTitleText(for section: Section) -> String {
        "tinyVoice - \(section.title)"
    }

    // MARK: - Layout

    /// Builds the sidebar and the content container - everything `select`
    /// touches except the window frame around them. Split out of `build()`
    /// so selection can be exercised, including by tests, without a real
    /// `NSWindow` ever existing; `build()` calls this the same way.
    private func ensureShell() {
        guard sidebar == nil else { return }
        sidebarContainer = makeSidebar()
        contentContainer = NSView()
    }

    func build() {
        ensureShell()

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1020, height: 660),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "tinyVoice"
        window.titlebarAppearsTransparent = true
        window.minSize = NSSize(width: 820, height: 520)
        window.isReleasedWhenClosed = false
        window.center()
        window.setFrameAutosaveName("tinyVoice.library")

        let split = NSSplitView()
        split.isVertical = true
        split.dividerStyle = .thin
        split.translatesAutoresizingMaskIntoConstraints = false

        split.addArrangedSubview(sidebarContainer!)
        split.addArrangedSubview(contentContainer)

        let root = NSView()
        root.addSubview(split)
        WindowChrome.install(content: root, in: window)
        NSLayoutConstraint.activate([
            split.topAnchor.constraint(equalTo: root.topAnchor),
            split.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            split.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            split.trailingAnchor.constraint(equalTo: root.trailingAnchor)
        ])
        split.setPosition(232, ofDividerAt: 0)
        self.window = window
    }

    private func makeSidebar() -> NSView {
        let outline = NSOutlineView()
        outline.style = .sourceList
        outline.headerView = nil
        outline.rowSizeStyle = .custom
        outline.selectionHighlightStyle = .regular
        outline.indentationPerLevel = 16
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("section"))
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.dataSource = self
        outline.delegate = self
        sidebar = outline

        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.widthAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true

        let container = NSVisualEffectView()
        container.material = .sidebar
        container.blendingMode = .behindWindow
        container.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: container.topAnchor, constant: 8),
            scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -8),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor)
        ])

        outline.reloadData()
        // Knowledge's children are always there, not something a person
        // discovers by clicking a triangle - the only thing collapsing them
        // would do is hide the one page (Inbox) the section always lands on.
        for section in Section.allCases where !(sections[section]?.libraryChildren.isEmpty ?? true) {
            outline.expandItem(section.rawValue)
        }
        return container
    }

    // MARK: - Switching

    /// The single place a section (and, for Knowledge, a child) becomes the
    /// one showing. Reached from a sidebar click, from `show(section:child:)`,
    /// and from a cross-link another section fires - all three funnel through
    /// here so the sidebar's selection can never fall out of step with the
    /// content area, which is the whole of requirement 3 for this file.
    ///
    /// Not `private`: this is also the seam the tests below drive directly,
    /// since none of them may stand up a real window - see `ensureShell()`.
    func select(_ section: Section, child: String? = nil) {
        ensureShell()
        guard let provider = sections[section] else { return }
        let enteringSection = section != current
        current = section

        let view = hosted[section] ?? {
            let made = provider.libraryContentView()
            hosted[section] = made
            return made
        }()

        contentContainer.subviews.forEach { $0.removeFromSuperview() }
        view.translatesAutoresizingMaskIntoConstraints = false

        // Knowledge is the one section with an "Add document..." toolbar
        // above its page - every other section fills the content area
        // exactly as before. Rebuilding the constraints from scratch on
        // every switch is what already happens to `view` itself here; the
        // toolbar just joins the same rebuild for the one section that has it.
        if section == .knowledge {
            refreshKnowledgeOutcomesPanel()
            contentContainer.addSubview(knowledgeToolbar)
            contentContainer.addSubview(knowledgeOutcomesPanel)
            contentContainer.addSubview(view)
            knowledgeToolbar.translatesAutoresizingMaskIntoConstraints = false
            knowledgeOutcomesPanel.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                knowledgeToolbar.topAnchor.constraint(equalTo: contentContainer.topAnchor),
                knowledgeToolbar.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
                knowledgeToolbar.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
                knowledgeOutcomesPanel.topAnchor.constraint(equalTo: knowledgeToolbar.bottomAnchor),
                knowledgeOutcomesPanel.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
                knowledgeOutcomesPanel.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
                view.topAnchor.constraint(equalTo: knowledgeOutcomesPanel.bottomAnchor),
                view.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),
                view.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor)
            ])
        } else {
            contentContainer.addSubview(view)
            NSLayoutConstraint.activate([
                view.topAnchor.constraint(equalTo: contentContainer.topAnchor),
                view.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),
                view.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor)
            ])
        }

        // A child click while already on this section is a page swap only -
        // the same cheap switch Knowledge's own sidebar used to do. Entering
        // the section fresh (from elsewhere, from a remembered launch state,
        // from a cross-link) is what earns the full reload.
        if let child, !enteringSection {
            provider.librarySelectChild(child)
        } else {
            provider.libraryDidBecomeVisible(child: child)
        }
        currentChild = provider.libraryCurrentChild
        persistRemembered()

        window?.title = Self.windowTitleText(for: section)
        updateMinimumSize()
        syncSidebarSelection()
    }

    private func updateMinimumSize() {
        guard let window, let content = window.contentView else { return }
        content.layoutSubtreeIfNeeded()
        let fitting = content.fittingSize
        window.minSize = NSSize(
            width: max(820, ceil(fitting.width)),
            height: max(520, ceil(fitting.height))
        )
    }

    /// The selection half of `show(section: nil)`: resolve whatever was
    /// remembered and apply it. Split out so a test can drive the same
    /// resolution `show()` does without building a window to get there.
    func selectRemembered() {
        let (section, child) = remembered()
        select(section, child: child)
    }

    private func persistRemembered() {
        let raw = currentChild.map { "\(current.rawValue)/\($0)" } ?? current.rawValue
        defaults.set(raw, forKey: Self.lastSectionKey)
    }

    private func remembered() -> (Section, String?) {
        let raw = defaults.string(forKey: Self.lastSectionKey) ?? ""
        return Self.parse(raw) ?? (.meetings, nil)
    }

    /// Splits `"<section>"` or `"<section>/<child>"` into its parts. Shared
    /// by the remembered-value reader and the sidebar item reader below, so
    /// the two never drift into disagreeing about the format.
    private static func parse(_ raw: String) -> (Section, String?)? {
        let parts = raw.split(separator: "/", maxSplits: 1).map(String.init)
        guard let first = parts.first, let section = Section(rawValue: first) else { return nil }
        return (section, parts.count > 1 ? parts[1] : nil)
    }

    /// Selects whichever row matches `(current, currentChild)`, expanding
    /// Knowledge first if a child needs to be reached. `isSyncingSelection`
    /// stops the resulting selection notification from calling back into
    /// `select` - it is an echo of a choice already made, not a new one.
    private func syncSidebarSelection() {
        let item: String
        if let currentChild {
            sidebar.expandItem(current.rawValue)
            item = "\(current.rawValue)/\(currentChild)"
        } else {
            item = current.rawValue
        }
        let row = sidebar.row(forItem: item)
        guard row >= 0 else { return }
        isSyncingSelection = true
        sidebar.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        isSyncingSelection = false
    }

    // MARK: - Sidebar rows

    /// The one padding shared by every sidebar/toolbar row in this file -
    /// `DesignTokens.Spacing.xs`/`.s` collapse what the audit found as
    /// three unrelated `NSEdgeInsets` tuples sitting one above the other
    /// (`sectionRow`'s own `(4,10,4,8)`, `childRow`'s `(4,4,4,8)`, and the
    /// Knowledge toolbar's `(10,16,10,16)`) into this one named value,
    /// reused three times rather than three separate literals that only
    /// happened to look similar.
    private static let rowInsets = NSEdgeInsets(
        top: DesignTokens.Spacing.xs,
        left: DesignTokens.Spacing.s,
        bottom: DesignTokens.Spacing.xs,
        right: DesignTokens.Spacing.s
    )

    private func sectionRow(_ section: Section) -> NSView {
        let title = NSTextField(labelWithString: section.title)
        // 13pt medium -> `DesignTokens.Font.heading` (13pt semibold): the
        // same "sidebar row title" case that token's own doc comment names.
        title.font = DesignTokens.Font.heading

        let subtitle = NSTextField(labelWithString: section.subtitle)
        subtitle.font = DesignTokens.Font.caption
        subtitle.textColor = DesignTokens.Color.textSecondary
        subtitle.lineBreakMode = .byTruncatingTail

        let text = NSStackView(views: [title, subtitle])
        text.orientation = .vertical
        text.alignment = .leading
        // 1pt -> `DesignTokens.Spacing.xs` (4pt): the smallest of the
        // audit's own ten observed spacings, folded onto the smallest step
        // this app's scale actually has rather than kept as an eleventh,
        // even tighter one-off.
        text.spacing = DesignTokens.Spacing.xs

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: section.symbol, accessibilityDescription: nil)
        icon.contentTintColor = DesignTokens.Color.textSecondary
        icon.widthAnchor.constraint(equalToConstant: 18).isActive = true

        let row = NSStackView(views: [icon, text])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = DesignTokens.Spacing.s
        row.edgeInsets = Self.rowInsets
        return row
    }

    private func childRow(_ child: LibraryChild) -> NSView {
        let label = NSTextField(labelWithString: child.title)
        // 12pt regular -> `DesignTokens.Font.body` (13pt regular): ordinary
        // row text, the same case that token's own doc comment names.
        label.font = DesignTokens.Font.body
        label.textColor = DesignTokens.Color.textPrimary

        let row = NSStackView(views: [label])
        row.orientation = .horizontal
        row.edgeInsets = Self.rowInsets
        return row
    }

    // MARK: - Knowledge: add a document

    /// `DocumentIngest` has read PDF, DOCX, Markdown, TXT and CSV since it
    /// was built, and nothing anywhere opened a file picker that could reach
    /// it - the same shape of gap `KnowledgeIngestion` closed for meetings.
    /// This is that button for documents.
    private func makeKnowledgeToolbar() -> NSView {
        let button = NSButton(title: "Add document...", target: self, action: #selector(addDocumentTapped))
        button.bezelStyle = .rounded
        let row = NSStackView(views: [button, NSView()])
        row.orientation = .horizontal
        row.edgeInsets = Self.rowInsets

        // "The exact 'default NSButton in an otherwise-considered window'
        // case the brief asked to look for" (audit, Surface 2): the one
        // control anyone actually clicks in this window sat directly on
        // the plain content background, with no relationship to the
        // sidebar's genuine `.sidebar` material beside it. `Surface.card` +
        // `Radius.small` is this app's one existing "elevated block inside
        // a window" pattern (`MemoryWindowController`'s own output scroll
        // view) - the audit's own named minimum bar ("or at minimum sit it
        // inside a surface.card row") - so the row now sits inside one
        // instead of floating unstyled next to custom chrome.
        //
        // An `NSBox` rather than a raw `CALayer` fill: `Surface.card` is
        // `NSColor.textBackgroundColor`, a dynamic colour, and a `CALayer
        // .backgroundColor` is a plain `CGColor` resolved once and never
        // re-read on a light/dark switch - `knowledgeToolbar` is a `lazy
        // var` built once and reused for the rest of the app's run, so a
        // layer-cached colour here would go stale the first time the
        // system appearance changed while the window stayed open.
        // `NSBox.fillColor` draws through the ordinary, non-layer-cached
        // path instead, so it keeps tracking the dynamic colour the same
        // way `NSTextField.textColor` already does on every label above.
        let card = NSBox()
        card.boxType = .custom
        card.borderWidth = 0
        card.titlePosition = .noTitle
        card.fillColor = DesignTokens.Surface.card
        card.cornerRadius = DesignTokens.Radius.small
        card.contentViewMargins = .zero
        card.contentView = row
        return card
    }

    /// The formats `DocumentIngest.extract` actually knows how to read,
    /// named explicitly here rather than reused wholesale from
    /// `DocumentIngest.supportedExtensions` - that set also carries `rtf`,
    /// which the task this button answers never asked the picker to offer,
    /// and a picker that offers a format nobody asked for is not a smaller
    /// mistake than a picker that is missing one.
    private static let openableUTTypes: [UTType] = [
        .pdf,
        UTType(filenameExtension: "docx") ?? .data,
        .plainText,
        UTType(filenameExtension: "md") ?? .plainText,
        UTType(filenameExtension: "markdown") ?? .plainText,
        UTType(filenameExtension: "csv") ?? .commaSeparatedText
    ]

    @objc private func addDocumentTapped() {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.title = "Add Document"
        panel.allowedContentTypes = Self.openableUTTypes
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true

        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK else { return }
            self?.ingestDocuments(at: panel.urls)
        }
    }

    /// Extracts, chunks and stores each url through `DocumentIngest` and
    /// `KnowledgeStore.ingest(document:chunks:)` - the same pair
    /// `KnowledgeIngestion` uses for meetings, just fed from a picked file
    /// instead of a finished call. One file failing to extract (a corrupt
    /// PDF, an unreadable DOCX) must not stop the rest of the picked files,
    /// so each url is handled and reported on its own.
    private func ingestDocuments(at urls: [URL]) {
        guard !urls.isEmpty else { return }
        var failures: [(URL, Error)] = []
        do {
            let store = try KnowledgeStore(databaseURL: knowledgeDatabaseURL)
            for url in urls {
                do {
                    try Self.ingestDocument(at: url, into: store)
                } catch {
                    failures.append((url, error))
                    DebugLogger.shared.log(
                        "document add failed for \(url.lastPathComponent): \(error.localizedDescription)",
                        source: "Knowledge"
                    )
                }
            }
        } catch {
            DebugLogger.shared.log("could not open knowledge store to add a document: \(error.localizedDescription)", source: "Knowledge")
            presentDocumentAddFailure(fileNames: urls.map(\.lastPathComponent), reason: error.localizedDescription)
            return
        }

        // Counts changed on disk; the Knowledge page reloads them the same
        // way it does on every fresh visit, not through a bespoke refresh
        // path this file would have to keep in sync with the page's own.
        if let provider = sections[.knowledge] {
            provider.libraryDidBecomeVisible(child: provider.libraryCurrentChild)
        }

        if !failures.isEmpty {
            presentDocumentAddFailure(fileNames: failures.map { $0.0.lastPathComponent }, reason: failures[0].1.localizedDescription)
        }
    }

    static func ingestDocument(at url: URL, into store: KnowledgeStore) throws {
        let extracted = try DocumentIngest.extract(fileAt: url)
        let checksum = try DocumentIngest.checksum(ofFileAt: url)
        let document = KnowledgeDocument(
            title: url.deletingPathExtension().lastPathComponent,
            sourcePath: url.path,
            checksum: checksum,
            byteCount: (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? nil ?? 0
        )
        let chunks = DocumentIngest.chunk(text: extracted.text, documentID: document.id)
        try store.ingest(document: document, chunks: chunks)
    }

    private func presentDocumentAddFailure(fileNames: [String], reason: String) {
        guard let window else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = fileNames.count == 1 ? "Could not add \(fileNames[0])" : "Could not add \(fileNames.count) documents"
        alert.informativeText = reason
        alert.beginSheetModal(for: window)
    }

    // MARK: - Knowledge: recent extraction outcomes

    /// 26 meetings and 605 stored segments on this machine had produced 5
    /// claims and 9 tasks between them, and there was no way to tell from
    /// the Knowledge section whether that was a broken model or 26 quiet
    /// meetings - both looked like an inbox with nothing in it. This panel,
    /// and `KnowledgeIngestion.MeetingOutcomeRecord` underneath it, is the
    /// fix: one plain line per recent meeting, in words a person would use.
    private func makeKnowledgeOutcomesPanel() -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = DesignTokens.Spacing.xs
        // Left/right match `Self.rowInsets` so this panel's text keeps
        // lining up with the toolbar's button above it. Top stays a
        // literal 0 on purpose - this panel sits flush under the toolbar
        // with no gap by design, not a fourth ad hoc number to fold onto a
        // token.
        stack.edgeInsets = NSEdgeInsets(
            top: 0,
            left: Self.rowInsets.left,
            bottom: DesignTokens.Spacing.s,
            right: Self.rowInsets.right
        )
        return stack
    }

    /// Clears and rebuilds `knowledgeOutcomesPanel`'s rows from
    /// `knowledgeRecentOutcomeLines()`. Called every time the Knowledge
    /// section becomes visible (see `select(_:child:)`) - the underlying
    /// database can have changed since the last visit (a meeting recorded,
    /// an ingest pass run in the background) and this panel has no other
    /// signal telling it to reload.
    private func refreshKnowledgeOutcomesPanel() {
        knowledgeOutcomesPanel.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for line in knowledgeRecentOutcomeLines() {
            let label = NSTextField(labelWithString: line)
            label.font = DesignTokens.Font.caption
            label.textColor = DesignTokens.Color.textSecondary
            label.lineBreakMode = .byTruncatingTail
            knowledgeOutcomesPanel.addArrangedSubview(label)
        }
    }

    /// One plain-language line per recent meeting, newest first: what its
    /// last knowledge-extraction pass produced, or why it produced nothing,
    /// in words a person would use - never a raw error, never "JSON parse
    /// error". A meeting with no recorded outcome at all (an existing
    /// database whose meetings predate `MeetingOutcomeStore`, or a meeting
    /// that has not been through extraction) reads as
    /// `KnowledgeIngestion.MeetingOutcomeRecord.unknownLine` - absent means
    /// unknown, never "found nothing".
    ///
    /// Kept separate from the view-building code above it so a test can
    /// check the words themselves without walking an `NSStackView`'s
    /// subviews to find them - an existence check on a label proves nothing
    /// about what it says.
    ///
    /// Never throws: a database that does not exist yet (a fresh install,
    /// nobody has recorded a meeting) or any other read failure reads as no
    /// lines at all, rather than crashing the Library window trying to show
    /// them.
    func knowledgeRecentOutcomeLines() -> [String] {
        guard let store = try? KnowledgeStore(databaseURL: knowledgeDatabaseURL),
              let outcomes = try? MeetingOutcomeStore(databaseURL: knowledgeDatabaseURL),
              let meetings = try? store.allMeetings() else {
            return []
        }
        let recent = meetings.sorted { $0.startedAt > $1.startedAt }.prefix(Self.recentMeetingOutcomeCount)
        return recent.map { meeting in
            let record = try? outcomes.outcome(meetingID: meeting.id)
            let line = record?.plainLanguageLine ?? KnowledgeIngestion.MeetingOutcomeRecord.unknownLine
            return "\(Self.formattedMeetingDate(meeting.startedAt)) - \(line)"
        }
    }

    private static let meetingOutcomeDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    private static func formattedMeetingDate(_ date: Date) -> String {
        meetingOutcomeDateFormatter.string(from: date)
    }
}

// MARK: - Sidebar tree

extension LibraryWindowController: NSOutlineViewDataSource, NSOutlineViewDelegate {

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let item else { return Section.allCases.count }
        guard let raw = item as? String, let section = Section(rawValue: raw) else { return 0 }
        return sections[section]?.libraryChildren.count ?? 0
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard let raw = item as? String, let section = Section(rawValue: raw) else { return false }
        return !(sections[section]?.libraryChildren.isEmpty ?? true)
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let item else { return Section.allCases[index].rawValue }
        guard let raw = item as? String, let section = Section(rawValue: raw),
              let children = sections[section]?.libraryChildren, index < children.count else {
            return ""
        }
        return "\(raw)/\(children[index].id)"
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let raw = item as? String else { return nil }
        if let section = Section(rawValue: raw) {
            return sectionRow(section)
        }
        guard let (section, childID) = Self.parse(raw), let childID,
              let child = sections[section]?.libraryChildren.first(where: { $0.id == childID }) else {
            return nil
        }
        return childRow(child)
    }

    func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
        guard let raw = item as? String, Section(rawValue: raw) != nil else { return 26 }
        return 46
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !isSyncingSelection else { return }
        let row = sidebar.selectedRow
        guard row >= 0, let raw = sidebar.item(atRow: row) as? String,
              let (section, child) = Self.parse(raw) else { return }
        guard section != current || child != currentChild else { return }
        select(section, child: child)
    }
}
