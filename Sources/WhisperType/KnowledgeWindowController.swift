import AppKit

/// Shows what `KnowledgeStore` has been quietly collecting: people,
/// projects, and - the reason this window exists at all - an inbox of
/// everything still waiting on a decision. Six tasks of knowledge
/// infrastructure landed with nowhere to see any of it; this is that place.
///
/// Four fixed pages (Inbox, People, Projects, Search) and nothing else in
/// this file to pick between them - `LibraryWindowController` nests them as
/// child rows under Knowledge in its own sidebar, the way a mail app nests
/// mailboxes under an account, and this file only ever draws the page. It
/// used to draw its own Inbox/People/Projects/Search source list too, which
/// put a second nested sidebar directly beside the library's; the fix moved
/// selection out, not the pages themselves. Inbox is still the landing page
/// on purpose - it is the one page that tells a person whether opening
/// Knowledge was worth it before they click anything - see
/// `libraryDidBecomeVisible(child:)`.
///
/// Every write in this window goes through `KnowledgeBrowser`'s four action
/// methods, each the direct result of one button click - never a refresh,
/// never a selection change, never opening the window itself. That is the
/// invariant the whole Inbox section rests on, and it is enforced by
/// `KnowledgeBrowser` having no other way to move a claim or a task's
/// status - see its own doc comment.
///
/// Also hostable as one section of `LibraryWindowController`:
/// `buildContent()` builds the same pages-only view either way,
/// `libraryContentView()` builds it once and keeps it so the library window
/// can swap away and back without losing state, and `show()` still opens
/// this controller in its own panel exactly as it always has - the two ways
/// in share the builder, not the window around it. Nothing calls `show()`
/// today; it is kept working because nothing about hosting this required
/// breaking the standalone path.
///
/// Keep it plain. This is a beta.
@MainActor
final class KnowledgeWindowController: NSObject, LibrarySection {

    // MARK: - Sections

    private enum Section: Int, CaseIterable {
        case inbox
        case people
        case projects
        case search

        var title: String {
            switch self {
            case .inbox: return "Inbox"
            case .people: return "People"
            case .projects: return "Projects"
            case .search: return "Search"
            }
        }

        /// The id `LibraryWindowController` knows this page by - see
        /// `libraryChildren` below. Lowercase and stable because it is
        /// persisted as part of "remembered section" across launches.
        var id: String {
            switch self {
            case .inbox: return "inbox"
            case .people: return "people"
            case .projects: return "projects"
            case .search: return "search"
            }
        }

        init?(id: String) {
            switch id {
            case "inbox": self = .inbox
            case "people": self = .people
            case "projects": self = .projects
            case "search": self = .search
            default: return nil
            }
        }
    }

    private(set) var panel: NSPanel?
    private var contentView: NSView?
    private var currentSection: Section = .inbox

    // Pages - exactly one visible at a time, all pinned to the same frame.
    private var inboxPage: NSView!
    private var peoplePage: NSView!
    private var projectsPage: NSView!
    private var searchPage: NSView!
    private var pages: [Section: NSView] = [:]

    // Inbox
    private var inboxScroll: NSScrollView!
    private var inboxStack: NSStackView!
    private var inboxEmptyView: NSView!
    private var inbox: KnowledgeBrowser.Inbox = .empty

    // People
    private var peopleTable: NSTableView!
    private var peopleEmptyLabel: NSTextField!
    private var peopleDetailScroll: NSScrollView!
    private var peopleDetailContainer: NSView!
    private var people: [KnowledgeBrowser.PersonRow] = []
    private var selectedPersonID: String?

    // Projects
    private var projectsTable: NSTableView!
    private var projectsEmptyLabel: NSTextField!
    private var projectsDetailScroll: NSScrollView!
    private var projectsDetailContainer: NSView!
    private var projects: [KnowledgeBrowser.ProjectRow] = []
    private var selectedProjectID: String?

    // Search
    private var searchField: NSSearchField!
    private var searchResultsScroll: NSScrollView!
    private var searchResultsStack: NSStackView!
    private var searchEmptyLabel: NSTextField!
    private var searchGroups: [KnowledgeBrowser.SearchGroup] = []

    private let browser: KnowledgeBrowser

    /// Opens the meeting a search hit or a citation names. Wired by
    /// whoever owns this window (`AppDelegate`) - this controller only
    /// knows a meeting id it wants opened, the same shape
    /// `MeetingWindowController.openVoices` already uses to reach another
    /// window without holding it directly.
    var openMeeting: ((String) -> Void)?

    init(browser: KnowledgeBrowser = KnowledgeBrowser()) {
        self.browser = browser
    }

    func show() {
        if panel == nil { buildPanel() }
        libraryDidBecomeVisible(child: nil)
        panel?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - LibrarySection

    /// Built once and kept, so leaving Knowledge for another section and
    /// coming back does not lose scroll position, a selection or a typed
    /// search query - the same reason `show()` only builds its panel once.
    func libraryContentView() -> NSView {
        if let contentView { return contentView }
        let view = buildContent()
        contentView = view
        return view
    }

    /// The four pages, exposed as child rows under Knowledge in the
    /// library's own sidebar - see the type doc comment on why this file no
    /// longer draws that list itself.
    var libraryChildren: [LibraryChild] {
        Section.allCases.map { LibraryChild(id: $0.id, title: $0.title) }
    }

    /// A child row was clicked while Knowledge was already showing: just the
    /// page swap the old internal sidebar did on a click, with no reload -
    /// scroll position and a typed query on the other pages are untouched.
    func librarySelectChild(_ id: String) {
        guard let section = Section(id: id) else { return }
        select(section)
    }

    var libraryCurrentChild: String? { currentSection.id }

    /// Everything `show()` used to do besides ordering the window front -
    /// the library window handles that part itself. Knowledge is entered
    /// fresh here, so this is also where the data actually gets reloaded:
    /// `child` picks which page to land on, defaulting to Inbox exactly as
    /// this window always has.
    func libraryDidBecomeVisible(child: String?) {
        reloadInbox()
        reloadPeople()
        reloadProjects()
        if let child, let section = Section(id: child) {
            select(section)
        } else {
            select(.inbox)
        }
    }

    // MARK: - Layout

    func buildPanel() {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 640),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        panel.title = "Knowledge"
        panel.minSize = NSSize(width: 720, height: 460)
        panel.isReleasedWhenClosed = false
        panel.center()
        WindowChrome.install(content: buildContent(), in: panel)
        self.panel = panel
    }

    /// Builds the pages-only view. Used both as a standalone panel's content
    /// view and, hosted, as the return value of `libraryContentView()` -
    /// same views, same constraints, same order either way. No sidebar of
    /// its own any more: which page is showing is `LibraryWindowController`'s
    /// decision, reached through `librarySelectChild` and
    /// `libraryDidBecomeVisible(child:)` above.
    private func buildContent() -> NSView {
        let content = NSView()

        inboxPage = buildInboxPage()
        peoplePage = buildPeoplePage()
        projectsPage = buildProjectsPage()
        searchPage = buildSearchPage()
        pages = [.inbox: inboxPage, .people: peoplePage, .projects: projectsPage, .search: searchPage]
        // `buildPanel()` is also used by the native layout probe before the
        // visibility callback runs. Keep the default page singular there too.
        select(currentSection)

        let pageContainer = NSView()
        pageContainer.translatesAutoresizingMaskIntoConstraints = false
        for page in [inboxPage, peoplePage, projectsPage, searchPage] {
            page?.translatesAutoresizingMaskIntoConstraints = false
            pageContainer.addSubview(page!)
            NSLayoutConstraint.activate([
                page!.leadingAnchor.constraint(equalTo: pageContainer.leadingAnchor),
                page!.trailingAnchor.constraint(equalTo: pageContainer.trailingAnchor),
                page!.topAnchor.constraint(equalTo: pageContainer.topAnchor),
                page!.bottomAnchor.constraint(equalTo: pageContainer.bottomAnchor)
            ])
        }

        content.addSubview(pageContainer)
        NSLayoutConstraint.activate([
            pageContainer.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            pageContainer.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            pageContainer.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),
            pageContainer.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -18),
            pageContainer.widthAnchor.constraint(greaterThanOrEqualToConstant: 520)
        ])

        return content
    }

    private func select(_ section: Section) {
        currentSection = section
        for (candidate, view) in pages {
            view.isHidden = candidate != section
        }
    }

    // MARK: - Inbox page

    private func buildInboxPage() -> NSView {
        let heading = NSTextField(labelWithString: "Inbox")
        heading.font = DesignTokens.Font.title

        inboxStack = NSStackView()
        inboxStack.orientation = .vertical
        inboxStack.alignment = .leading
        inboxStack.spacing = 10
        inboxStack.translatesAutoresizingMaskIntoConstraints = false

        let clipView = NSView()
        clipView.translatesAutoresizingMaskIntoConstraints = false
        clipView.addSubview(inboxStack)
        NSLayoutConstraint.activate([
            inboxStack.leadingAnchor.constraint(equalTo: clipView.leadingAnchor),
            inboxStack.trailingAnchor.constraint(equalTo: clipView.trailingAnchor),
            inboxStack.topAnchor.constraint(equalTo: clipView.topAnchor),
            inboxStack.bottomAnchor.constraint(lessThanOrEqualTo: clipView.bottomAnchor)
        ])

        inboxScroll = NSScrollView()
        inboxScroll.documentView = clipView
        inboxScroll.hasVerticalScroller = true
        inboxScroll.borderType = .noBorder
        inboxScroll.translatesAutoresizingMaskIntoConstraints = false

        inboxEmptyView = buildEmptyState(
            heading: "You're up to date",
            body: "Nothing is waiting on a decision - no proposed claims, no contradictions, no carried-over tasks, no documents that moved under a claim."
        )
        inboxEmptyView.translatesAutoresizingMaskIntoConstraints = false
        inboxEmptyView.isHidden = true

        let container = NSView()
        container.addSubview(inboxScroll)
        container.addSubview(inboxEmptyView)
        NSLayoutConstraint.activate([
            inboxScroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            inboxScroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            inboxScroll.topAnchor.constraint(equalTo: container.topAnchor),
            inboxScroll.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            inboxEmptyView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            inboxEmptyView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            inboxEmptyView.topAnchor.constraint(equalTo: container.topAnchor),
            inboxEmptyView.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
        container.translatesAutoresizingMaskIntoConstraints = false

        let column = NSStackView(views: [heading, container])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 10
        column.setCustomSpacing(8, after: heading)
        container.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        return column
    }

    private func reloadInbox() {
        inbox = browser.inbox()
        inboxStack.arrangedSubviews.forEach { $0.removeFromSuperview() }

        guard !inbox.isEmpty else {
            inboxEmptyView.isHidden = false
            inboxScroll.isHidden = true
            return
        }
        inboxEmptyView.isHidden = true
        inboxScroll.isHidden = false

        if !inbox.proposedClaims.isEmpty {
            inboxStack.addArrangedSubview(sectionHeading("Claims to confirm"))
            for row in inbox.proposedClaims {
                inboxStack.addArrangedSubview(claimRow(row))
            }
        }
        if !inbox.contradictions.isEmpty {
            inboxStack.addArrangedSubview(sectionHeading("Contradictions to settle"))
            for pair in inbox.contradictions {
                inboxStack.addArrangedSubview(contradictionRow(pair))
            }
        }
        if !inbox.carriedOverTasks.isEmpty {
            inboxStack.addArrangedSubview(sectionHeading("Tasks carried over"))
            for row in inbox.carriedOverTasks {
                inboxStack.addArrangedSubview(taskRow(row))
            }
        }
        if !inbox.changedDocuments.isEmpty {
            inboxStack.addArrangedSubview(sectionHeading("Documents that moved"))
            for row in inbox.changedDocuments {
                inboxStack.addArrangedSubview(changedDocumentRow(row))
            }
        }
    }

    private func sectionHeading(_ text: String) -> NSView {
        let label = NSTextField(labelWithString: text)
        label.font = DesignTokens.Font.heading
        label.textColor = DesignTokens.Color.textPrimary
        return label
    }

    private func citationLabel(_ citation: KnowledgeBrowser.Citation) -> NSTextField {
        let label = NSTextField(labelWithString: citationText(citation))
        label.font = DesignTokens.Font.caption
        label.textColor = DesignTokens.Color.textSecondary
        label.lineBreakMode = .byTruncatingTail
        return label
    }

    private func citationText(_ citation: KnowledgeBrowser.Citation) -> String {
        var parts: [String] = []
        if let meetingID = citation.meetingID { parts.append("meeting \(Self.shortID(meetingID))") }
        if let speakerID = citation.speakerID { parts.append(speakerID) }
        if !citation.segmentIDs.isEmpty {
            parts.append("\(citation.segmentIDs.count) segment\(citation.segmentIDs.count == 1 ? "" : "s")")
        }
        return parts.isEmpty ? "no citation" : parts.joined(separator: " · ")
    }

    private static func shortID(_ id: String) -> String {
        String(id.prefix(8))
    }

    private func claimRow(_ row: KnowledgeBrowser.InboxClaim) -> NSView {
        let text = NSTextField(wrappingLabelWithString: row.claim.text)
        text.font = DesignTokens.Font.body
        text.textColor = DesignTokens.Color.textPrimary

        let confirm = NSButton(title: "Confirm", target: nil, action: nil)
        confirm.bezelStyle = .rounded
        let reject = NSButton(title: "Reject", target: nil, action: nil)
        reject.bezelStyle = .rounded
        wireButton(confirm) { [weak self] in self?.confirmClaim(row.claim.id) }
        wireButton(reject) { [weak self] in self?.rejectClaim(row.claim.id) }

        let buttons = NSStackView(views: [confirm, reject])
        buttons.orientation = .horizontal
        buttons.spacing = 8

        let textColumn = NSStackView(views: [text, citationLabel(row.citation)])
        textColumn.orientation = .vertical
        textColumn.alignment = .leading
        textColumn.spacing = 2

        return actionRow(textColumn: textColumn, buttons: buttons)
    }

    private func taskRow(_ row: KnowledgeBrowser.InboxTask) -> NSView {
        let text = NSTextField(wrappingLabelWithString: row.task.text)
        text.font = DesignTokens.Font.body
        text.textColor = DesignTokens.Color.textPrimary

        let done = NSButton(title: "Done", target: nil, action: nil)
        done.bezelStyle = .rounded
        let drop = NSButton(title: "Drop", target: nil, action: nil)
        drop.bezelStyle = .rounded
        wireButton(done) { [weak self] in self?.completeTask(row.task.id) }
        wireButton(drop) { [weak self] in self?.dropTask(row.task.id) }

        let buttons = NSStackView(views: [done, drop])
        buttons.orientation = .horizontal
        buttons.spacing = 8

        let textColumn = NSStackView(views: [text, citationLabel(row.citation)])
        textColumn.orientation = .vertical
        textColumn.alignment = .leading
        textColumn.spacing = 2

        return actionRow(textColumn: textColumn, buttons: buttons)
    }

    private func contradictionRow(_ pair: ClaimContradiction) -> NSView {
        let first = NSTextField(wrappingLabelWithString: "\u{2022} " + pair.first.text)
        first.font = DesignTokens.Font.body
        let second = NSTextField(wrappingLabelWithString: "\u{2022} " + pair.second.text)
        second.font = DesignTokens.Font.body
        let note = NSTextField(labelWithString: citationText(
            KnowledgeBrowser.Citation(meetingID: pair.first.meetingID, segmentIDs: [], speakerID: nil)
        ))
        note.font = DesignTokens.Font.caption
        note.textColor = DesignTokens.Color.textSecondary

        let column = NSStackView(views: [first, second, note])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 2
        return padded(column)
    }

    private func changedDocumentRow(_ row: KnowledgeBrowser.InboxDocumentChange) -> NSView {
        let text = NSTextField(wrappingLabelWithString: row.claim.text)
        text.font = DesignTokens.Font.body
        let detail = NSTextField(labelWithString: "\(row.document.title) changed · \(citationText(row.citation))")
        detail.font = DesignTokens.Font.caption
        detail.textColor = DesignTokens.Color.textSecondary

        let column = NSStackView(views: [text, detail])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 2
        return padded(column)
    }

    private func actionRow(textColumn: NSView, buttons: NSView) -> NSView {
        textColumn.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: [textColumn, buttons])
        row.orientation = .horizontal
        row.alignment = .firstBaseline
        row.spacing = 12
        return padded(row)
    }

    private func padded(_ view: NSView) -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(view)
        view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            view.topAnchor.constraint(equalTo: container.topAnchor, constant: 6),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -6)
        ])
        return container
    }

    // Buttons here are wired through a tiny closure-holding target, not
    // `@objc` selectors on `self`, because each row's Confirm/Reject/Done/
    // Drop needs to know which of many rows it belongs to, and a fresh
    // closure per row is a plainer way to carry that than a tag-indexed
    // lookup back into `inbox`.
    private var buttonActions: [ObjectIdentifier: () -> Void] = [:]

    private func wireButton(_ button: NSButton, action: @escaping () -> Void) {
        buttonActions[ObjectIdentifier(button)] = action
        button.target = self
        button.action = #selector(inboxButtonClicked(_:))
    }

    @objc private func inboxButtonClicked(_ sender: NSButton) {
        buttonActions[ObjectIdentifier(sender)]?()
    }

    private func confirmClaim(_ id: String) {
        _ = try? browser.confirmClaim(id)
        reloadInbox()
    }

    private func rejectClaim(_ id: String) {
        _ = try? browser.rejectClaim(id)
        reloadInbox()
    }

    private func completeTask(_ id: String) {
        _ = try? browser.completeTask(id)
        reloadInbox()
    }

    private func dropTask(_ id: String) {
        _ = try? browser.dropTask(id)
        reloadInbox()
    }

    // MARK: - People page

    private func buildPeoplePage() -> NSView {
        let heading = NSTextField(labelWithString: "People")
        heading.font = DesignTokens.Font.title

        peopleTable = NSTableView()
        peopleTable.usesAlternatingRowBackgroundColors = false
        peopleTable.rowHeight = 44
        peopleTable.headerView = nil
        peopleTable.dataSource = self
        peopleTable.delegate = self
        let column = NSTableColumn(identifier: .init("person"))
        column.width = 220
        peopleTable.addTableColumn(column)

        let listScroll = NSScrollView()
        listScroll.documentView = peopleTable
        listScroll.hasVerticalScroller = true
        listScroll.borderType = .noBorder
        listScroll.translatesAutoresizingMaskIntoConstraints = false
        listScroll.widthAnchor.constraint(equalToConstant: 240).isActive = true

        peopleEmptyLabel = NSTextField(labelWithString: "No people yet.")
        peopleEmptyLabel.font = DesignTokens.Font.caption
        peopleEmptyLabel.textColor = DesignTokens.Color.textTertiary
        peopleEmptyLabel.isHidden = true

        peopleDetailContainer = NSView()
        peopleDetailContainer.translatesAutoresizingMaskIntoConstraints = false

        peopleDetailScroll = NSScrollView()
        peopleDetailScroll.documentView = peopleDetailContainer
        peopleDetailScroll.hasVerticalScroller = true
        peopleDetailScroll.borderType = .noBorder
        peopleDetailScroll.drawsBackground = false
        peopleDetailScroll.translatesAutoresizingMaskIntoConstraints = false
        peopleDetailContainer.widthAnchor.constraint(equalTo: peopleDetailScroll.widthAnchor).isActive = true

        let split = NSStackView(views: [listScroll, peopleDetailScroll])
        split.orientation = .horizontal
        split.alignment = .top
        split.spacing = 16
        split.translatesAutoresizingMaskIntoConstraints = false

        let bodyContainer = NSView()
        bodyContainer.translatesAutoresizingMaskIntoConstraints = false
        bodyContainer.addSubview(split)
        bodyContainer.addSubview(peopleEmptyLabel)
        peopleEmptyLabel.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            split.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor),
            split.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor),
            split.topAnchor.constraint(equalTo: bodyContainer.topAnchor),
            split.bottomAnchor.constraint(equalTo: bodyContainer.bottomAnchor),
            peopleEmptyLabel.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor),
            peopleEmptyLabel.topAnchor.constraint(equalTo: bodyContainer.topAnchor)
        ])

        let column2 = NSStackView(views: [heading, bodyContainer])
        column2.orientation = .vertical
        column2.alignment = .leading
        column2.spacing = 10
        bodyContainer.widthAnchor.constraint(equalTo: column2.widthAnchor).isActive = true
        return column2
    }

    private func reloadPeople() {
        people = browser.people()
        peopleTable.reloadData()
        peopleEmptyLabel.isHidden = !people.isEmpty
        if let firstID = people.first?.id {
            peopleTable.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            loadPersonDetail(firstID)
        } else {
            selectedPersonID = nil
            clearDetail(peopleDetailContainer)
        }
    }

    private func loadPersonDetail(_ id: String) {
        selectedPersonID = id
        clearDetail(peopleDetailContainer)
        guard let detail = browser.person(id) else { return }

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false

        let name = NSTextField(labelWithString: detail.person.name)
        name.font = DesignTokens.Font.title
        stack.addArrangedSubview(name)

        if let company = detail.person.company, !company.isEmpty {
            let companyLabel = NSTextField(labelWithString: company)
            companyLabel.font = DesignTokens.Font.caption
            companyLabel.textColor = DesignTokens.Color.textSecondary
            stack.addArrangedSubview(companyLabel)
        }

        stack.addArrangedSubview(sectionHeading("Meetings"))
        if detail.meetings.isEmpty {
            stack.addArrangedSubview(placeholderLabel("No meetings yet."))
        } else {
            for meeting in detail.meetings {
                stack.addArrangedSubview(plainRow(Self.formattedDate(meeting.startedAt)))
            }
        }

        stack.addArrangedSubview(sectionHeading("Claims"))
        if detail.claims.isEmpty {
            stack.addArrangedSubview(placeholderLabel("No claims yet."))
        } else {
            for claim in detail.claims {
                stack.addArrangedSubview(plainRow("\(claim.text) (\(claim.status.rawValue))"))
            }
        }

        stack.addArrangedSubview(sectionHeading("Open tasks"))
        if detail.openTasks.isEmpty {
            stack.addArrangedSubview(placeholderLabel("Nothing open."))
        } else {
            for task in detail.openTasks {
                stack.addArrangedSubview(plainRow(task.text))
            }
        }

        peopleDetailContainer.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: peopleDetailContainer.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: peopleDetailContainer.trailingAnchor),
            stack.topAnchor.constraint(equalTo: peopleDetailContainer.topAnchor),
            stack.bottomAnchor.constraint(equalTo: peopleDetailContainer.bottomAnchor)
        ])
    }

    // MARK: - Projects page

    private func buildProjectsPage() -> NSView {
        let heading = NSTextField(labelWithString: "Projects")
        heading.font = DesignTokens.Font.title

        projectsTable = NSTableView()
        projectsTable.usesAlternatingRowBackgroundColors = false
        projectsTable.rowHeight = 40
        projectsTable.headerView = nil
        projectsTable.dataSource = self
        projectsTable.delegate = self
        let column = NSTableColumn(identifier: .init("project"))
        column.width = 220
        projectsTable.addTableColumn(column)

        let listScroll = NSScrollView()
        listScroll.documentView = projectsTable
        listScroll.hasVerticalScroller = true
        listScroll.borderType = .noBorder
        listScroll.translatesAutoresizingMaskIntoConstraints = false
        listScroll.widthAnchor.constraint(equalToConstant: 240).isActive = true

        projectsEmptyLabel = NSTextField(labelWithString: "No projects yet.")
        projectsEmptyLabel.font = DesignTokens.Font.caption
        projectsEmptyLabel.textColor = DesignTokens.Color.textTertiary
        projectsEmptyLabel.isHidden = true

        projectsDetailContainer = NSView()
        projectsDetailContainer.translatesAutoresizingMaskIntoConstraints = false

        projectsDetailScroll = NSScrollView()
        projectsDetailScroll.documentView = projectsDetailContainer
        projectsDetailScroll.hasVerticalScroller = true
        projectsDetailScroll.borderType = .noBorder
        projectsDetailScroll.drawsBackground = false
        projectsDetailScroll.translatesAutoresizingMaskIntoConstraints = false
        projectsDetailContainer.widthAnchor.constraint(equalTo: projectsDetailScroll.widthAnchor).isActive = true

        let split = NSStackView(views: [listScroll, projectsDetailScroll])
        split.orientation = .horizontal
        split.alignment = .top
        split.spacing = 16
        split.translatesAutoresizingMaskIntoConstraints = false

        let bodyContainer = NSView()
        bodyContainer.translatesAutoresizingMaskIntoConstraints = false
        bodyContainer.addSubview(split)
        bodyContainer.addSubview(projectsEmptyLabel)
        projectsEmptyLabel.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            split.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor),
            split.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor),
            split.topAnchor.constraint(equalTo: bodyContainer.topAnchor),
            split.bottomAnchor.constraint(equalTo: bodyContainer.bottomAnchor),
            projectsEmptyLabel.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor),
            projectsEmptyLabel.topAnchor.constraint(equalTo: bodyContainer.topAnchor)
        ])

        let column2 = NSStackView(views: [heading, bodyContainer])
        column2.orientation = .vertical
        column2.alignment = .leading
        column2.spacing = 10
        bodyContainer.widthAnchor.constraint(equalTo: column2.widthAnchor).isActive = true
        return column2
    }

    private func reloadProjects() {
        projects = browser.projects()
        projectsTable.reloadData()
        projectsEmptyLabel.isHidden = !projects.isEmpty
        if let firstID = projects.first?.id {
            projectsTable.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            loadProjectDetail(firstID)
        } else {
            selectedProjectID = nil
            clearDetail(projectsDetailContainer)
        }
    }

    private func loadProjectDetail(_ id: String) {
        selectedProjectID = id
        clearDetail(projectsDetailContainer)
        guard let detail = browser.project(id) else { return }

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false

        let name = NSTextField(labelWithString: detail.project.name)
        name.font = DesignTokens.Font.title
        stack.addArrangedSubview(name)

        stack.addArrangedSubview(sectionHeading("Meetings"))
        if detail.meetings.isEmpty {
            stack.addArrangedSubview(placeholderLabel("No meetings yet."))
        } else {
            for meeting in detail.meetings {
                stack.addArrangedSubview(plainRow(Self.formattedDate(meeting.startedAt)))
            }
        }

        stack.addArrangedSubview(sectionHeading("People"))
        if detail.people.isEmpty {
            stack.addArrangedSubview(placeholderLabel("Nobody linked yet."))
        } else {
            for person in detail.people {
                stack.addArrangedSubview(plainRow(person.name))
            }
        }

        stack.addArrangedSubview(sectionHeading("Documents"))
        if detail.documents.isEmpty {
            stack.addArrangedSubview(placeholderLabel("No documents filed under this project."))
        } else {
            for document in detail.documents {
                stack.addArrangedSubview(plainRow(document.title))
            }
        }

        projectsDetailContainer.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: projectsDetailContainer.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: projectsDetailContainer.trailingAnchor),
            stack.topAnchor.constraint(equalTo: projectsDetailContainer.topAnchor),
            stack.bottomAnchor.constraint(equalTo: projectsDetailContainer.bottomAnchor)
        ])
    }

    // MARK: - Search page

    private func buildSearchPage() -> NSView {
        let heading = NSTextField(labelWithString: "Search")
        heading.font = DesignTokens.Font.title

        searchField = NSSearchField()
        searchField.placeholderString = "Search meetings, claims, documents…"
        searchField.target = self
        searchField.action = #selector(searchFieldChanged)
        searchField.sendsWholeSearchString = true
        searchField.translatesAutoresizingMaskIntoConstraints = false

        searchEmptyLabel = NSTextField(labelWithString: "Type to search across meetings, claims and documents.")
        searchEmptyLabel.font = DesignTokens.Font.caption
        searchEmptyLabel.textColor = DesignTokens.Color.textTertiary

        searchResultsStack = NSStackView()
        searchResultsStack.orientation = .vertical
        searchResultsStack.alignment = .leading
        searchResultsStack.spacing = 10
        searchResultsStack.translatesAutoresizingMaskIntoConstraints = false

        let clipView = NSView()
        clipView.translatesAutoresizingMaskIntoConstraints = false
        clipView.addSubview(searchResultsStack)
        NSLayoutConstraint.activate([
            searchResultsStack.leadingAnchor.constraint(equalTo: clipView.leadingAnchor),
            searchResultsStack.trailingAnchor.constraint(equalTo: clipView.trailingAnchor),
            searchResultsStack.topAnchor.constraint(equalTo: clipView.topAnchor),
            searchResultsStack.bottomAnchor.constraint(lessThanOrEqualTo: clipView.bottomAnchor)
        ])

        searchResultsScroll = NSScrollView()
        searchResultsScroll.documentView = clipView
        searchResultsScroll.hasVerticalScroller = true
        searchResultsScroll.borderType = .noBorder
        searchResultsScroll.translatesAutoresizingMaskIntoConstraints = false

        let bodyContainer = NSView()
        bodyContainer.translatesAutoresizingMaskIntoConstraints = false
        bodyContainer.addSubview(searchResultsScroll)
        bodyContainer.addSubview(searchEmptyLabel)
        searchEmptyLabel.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            searchResultsScroll.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor),
            searchResultsScroll.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor),
            searchResultsScroll.topAnchor.constraint(equalTo: bodyContainer.topAnchor),
            searchResultsScroll.bottomAnchor.constraint(equalTo: bodyContainer.bottomAnchor),
            searchEmptyLabel.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor),
            searchEmptyLabel.topAnchor.constraint(equalTo: bodyContainer.topAnchor)
        ])

        let column = NSStackView(views: [heading, searchField, bodyContainer])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 10
        searchField.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        bodyContainer.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        return column
    }

    @objc private func searchFieldChanged() {
        let query = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        searchResultsStack.arrangedSubviews.forEach { $0.removeFromSuperview() }

        guard !query.isEmpty else {
            searchGroups = []
            searchEmptyLabel.stringValue = "Type to search across meetings, claims and documents."
            searchEmptyLabel.isHidden = false
            searchResultsScroll.isHidden = true
            return
        }

        searchGroups = browser.searchGrouped(query)
        guard !searchGroups.isEmpty else {
            searchEmptyLabel.stringValue = "No results for \u{201C}\(query)\u{201D}."
            searchEmptyLabel.isHidden = false
            searchResultsScroll.isHidden = true
            return
        }
        searchEmptyLabel.isHidden = true
        searchResultsScroll.isHidden = false

        for group in searchGroups {
            searchResultsStack.addArrangedSubview(sectionHeading(Self.groupTitle(group.source)))
            for hit in group.hits {
                searchResultsStack.addArrangedSubview(searchHitRow(hit))
            }
        }
    }

    private static func groupTitle(_ source: KnowledgeHit.Source) -> String {
        switch source {
        case .segment: return "Said in a meeting"
        case .claim: return "Claims"
        case .chunk: return "Document passages"
        case .document: return "Documents"
        }
    }

    private func searchHitRow(_ hit: KnowledgeHit) -> NSView {
        let text = NSTextField(wrappingLabelWithString: hit.text)
        text.font = DesignTokens.Font.body

        var citationParts: [String] = []
        if let meetingID = hit.meetingID { citationParts.append("meeting \(Self.shortID(meetingID))") }
        if let title = hit.documentTitle {
            let ordinal = hit.chunkOrdinal.map { " #\($0)" } ?? ""
            citationParts.append("\(title)\(ordinal)")
        }
        let citation = NSTextField(labelWithString: citationParts.isEmpty ? "no citation" : citationParts.joined(separator: " · "))
        citation.font = DesignTokens.Font.caption
        citation.textColor = DesignTokens.Color.textSecondary

        let column = NSStackView(views: [text, citation])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 2
        column.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let button = NSButton(title: "", target: nil, action: nil)
        button.isBordered = false
        button.isTransparent = false
        button.image = NSImage(systemSymbolName: "arrow.up.right.square", accessibilityDescription: "Open meeting")
        button.toolTip = "Open meeting"
        button.setAccessibilityLabel("Open meeting")
        button.setAccessibilityIdentifier("knowledge.search.openMeeting")
        button.widthAnchor.constraint(equalToConstant: 24).isActive = true
        button.heightAnchor.constraint(equalToConstant: 24).isActive = true
        wireButton(button) { [weak self] in
            guard let meetingID = hit.meetingID else { return }
            self?.openMeeting?(meetingID)
        }
        button.isEnabled = hit.meetingID != nil

        let rowContent = NSStackView(views: [column, button])
        rowContent.orientation = .horizontal
        rowContent.alignment = .top
        rowContent.spacing = DesignTokens.Spacing.s
        let row = padded(rowContent)
        let recognizer = NSClickGestureRecognizer(target: self, action: #selector(searchRowDoubleClicked(_:)))
        recognizer.numberOfClicksRequired = 2
        row.addGestureRecognizer(recognizer)
        rowMeetingIDs[ObjectIdentifier(row)] = hit.meetingID
        return row
    }

    private var rowMeetingIDs: [ObjectIdentifier: String?] = [:]

    @objc private func searchRowDoubleClicked(_ recognizer: NSClickGestureRecognizer) {
        guard let view = recognizer.view, let meetingID = rowMeetingIDs[ObjectIdentifier(view)] ?? nil else { return }
        openMeeting?(meetingID)
    }

    // MARK: - Shared helpers

    private func buildEmptyState(heading: String, body: String) -> NSView {
        let headingLabel = NSTextField(labelWithString: heading)
        headingLabel.font = DesignTokens.Font.heading
        headingLabel.alignment = .center

        let bodyLabel = NSTextField(wrappingLabelWithString: body)
        bodyLabel.font = DesignTokens.Font.body
        bodyLabel.textColor = DesignTokens.Color.textSecondary
        bodyLabel.alignment = .center
        bodyLabel.preferredMaxLayoutWidth = 320

        let column = NSStackView(views: [headingLabel, bodyLabel])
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

    private func placeholderLabel(_ text: String) -> NSView {
        let label = NSTextField(labelWithString: text)
        label.font = NSFontManager.shared.convert(DesignTokens.Font.caption, toHaveTrait: .italicFontMask)
        label.textColor = DesignTokens.Color.textTertiary
        return label
    }

    private func plainRow(_ text: String) -> NSView {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = DesignTokens.Font.body
        label.textColor = DesignTokens.Color.textPrimary
        return label
    }

    private func clearDetail(_ container: NSView) {
        container.subviews.forEach { $0.removeFromSuperview() }
    }

    private static func formattedDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}

extension KnowledgeWindowController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int {
        switch tableView {
        case peopleTable: return people.count
        case projectsTable: return projects.count
        default: return 0
        }
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch tableView {
        case peopleTable: return personCell(row: row)
        case projectsTable: return projectCell(row: row)
        default: return nil
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard let tableView = notification.object as? NSTableView else { return }
        switch tableView {
        case peopleTable:
            let row = peopleTable.selectedRow
            guard row >= 0, row < people.count else { return }
            loadPersonDetail(people[row].id)
        case projectsTable:
            let row = projectsTable.selectedRow
            guard row >= 0, row < projects.count else { return }
            loadProjectDetail(projects[row].id)
        default:
            break
        }
    }

    private func personCell(row: Int) -> NSView? {
        guard row < people.count else { return nil }
        let person = people[row]
        let name = NSTextField(labelWithString: person.name)
        name.font = NSFont.systemFont(ofSize: DesignTokens.Font.bodySize, weight: .medium)
        let counts = NSTextField(labelWithString: "\(person.meetingCount) meetings · \(person.claimCount) claims · \(person.openTaskCount) open")
        counts.font = DesignTokens.Font.caption
        counts.textColor = DesignTokens.Color.textSecondary
        let column = NSStackView(views: [name, counts])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 2
        return padded(column)
    }

    private func projectCell(row: Int) -> NSView? {
        guard row < projects.count else { return nil }
        let project = projects[row]
        let name = NSTextField(labelWithString: project.name)
        name.font = NSFont.systemFont(ofSize: DesignTokens.Font.bodySize, weight: .medium)
        let counts = NSTextField(labelWithString: "\(project.meetingCount) meetings · \(project.openTaskCount) open tasks")
        counts.font = DesignTokens.Font.caption
        counts.textColor = DesignTokens.Color.textSecondary
        let column = NSStackView(views: [name, counts])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 2
        return padded(column)
    }
}
