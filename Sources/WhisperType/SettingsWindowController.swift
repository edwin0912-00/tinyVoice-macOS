import AppKit

/// The tabbed window every setting that used to live in the menu now lives
/// in - Dictation, Polish, Meeting, Learning, Appearance, in that order for the
/// reasoning below. Opened by Cmd-, and by the menu's own "Settings…" item
/// (see `AppDelegate.openSettings`); this file owns none of the storage
/// those settings live in.
///
/// Every row here is built by asking `AppDelegate` for the exact `NSMenu` the
/// status bar menu itself would show for that setting - `triggerMenuItem()`,
/// `transcriptionMenuItem()`, `polishMenuItem()` and the rest - and turning
/// each `NSMenuItem` into a plain AppKit control that keeps that item's own
/// `target` and `action`. Nothing here re-reads a default, re-derives a
/// label, or reimplements what a choice does: this file does not know what
/// `TriggerKey` or `SoundTheme` are, only that some menu handed it items with
/// titles, states, and (sometimes) actions. That is the whole guarantee -
/// there is no second copy of a setting's value for this window to drift
/// out of step with, because it never keeps one.
final class SettingsWindowController: NSWindowController {

    struct TabDefinition {
        let identifier: String
        let title: String
        let items: [NSMenuItem]
    }

    static let toggleIdentifier = "settings.toggle"
    static let tabTitles = ["Dictation", "Polish", "Meeting", "Learning", "Appearance"]

    private weak var appDelegate: AppDelegate?
    private weak var tabSelector: NSSegmentedControl?
    private weak var tabView: NSTabView?
    private var selectedTabIdentifier: String?
    private var scrollOrigins: [String: NSPoint] = [:]

    convenience init(appDelegate: AppDelegate) {
        self.init(window: Self.makeWindow())
        self.appDelegate = appDelegate
        rebuildTabs()
    }

    /// The window shell alone, with no tab or row built yet - split out of
    /// the convenience initialiser so a test can check its `styleMask`/size
    /// without going through `rebuildTabs()`, which reaches `AppDelegate
    /// .learningMenuItem()` and, through it, `LearningStats.current()`, a
    /// real read of `~/Library/Application Support/AED Whisper`.
    /// `SettingsWindowControllerTests`'s own doc comment already rules that
    /// out for every test in this project ("This suite never touches the
    /// real UserDefaults.standard and never reads or writes ~/Library
    /// /Application Support/AED Whisper"), so `SettingsAndLibraryTokensTests`
    /// calls this instead of constructing a full controller.
    static func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 440),
            // `.resizable` added: the audit's own complaint was that a tab
            // taller than 440pt ("Polish's and Learning's submenus can
            // grow") had no relief but its own internal scroller, never
            // more window. `applyMeasuredMinSize(to:)` below gives the new
            // resizability a real floor.
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "tinyVoice Settings"
        window.isReleasedWhenClosed = false
        window.center()
        return window
    }

    func showWindow() {
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if selectedTabIdentifier == "Meeting" {
            refreshMeetingReadiness()
        }
    }

    /// Called from `AppDelegate.rebuildMenu()` - the same place the status
    /// bar menu itself is thrown away and rebuilt after any change, from
    /// either window. This window keeps no cached value to invalidate; it
    /// just asks for fresh menus again, the same way `rebuildMenu()` does.
    func refresh() {
        rebuildTabs()
    }

    /// Rebuilds from injected menu items for deterministic native-view tests.
    func rebuildTabs(definitions: [TabDefinition]) {
        captureViewState()

        guard let window else { return }
        let selector = NSSegmentedControl(
            labels: definitions.map(\.title),
            trackingMode: .selectOne,
            target: self,
            action: #selector(tabSelectionChanged(_:))
        )
        selector.selectedSegment = selectedIndex(in: definitions)
        selector.toolTip = "Choose a settings section"
        selector.setAccessibilityLabel("Settings sections")

        let tabs = NSTabView()
        tabs.tabViewType = .noTabsNoBorder
        tabs.translatesAutoresizingMaskIntoConstraints = false
        for definition in definitions {
            let item = NSTabViewItem(identifier: definition.identifier)
            item.label = definition.title
            let formView = SettingsFormView.build(rows: definition.items)
            if definition.identifier == "Meeting" {
                if let scroll = formView as? NSScrollView,
                   let stack = scroll.documentView as? NSStackView {
                    let label = NSTextField(labelWithString: BrainReadiness(choice: MeetingBrainSettings.choice(), state: .unknown).summary)
                    label.font = DesignTokens.Font.caption
                    label.textColor = DesignTokens.Color.textSecondary
                    label.isEditable = false
                    label.isBordered = false
                    label.drawsBackground = false
                    label.translatesAutoresizingMaskIntoConstraints = false
                    stack.addArrangedSubview(label)
                    label.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -DesignTokens.Spacing.l * 2).isActive = true
                    meetingReadinessLabel = label
                }
            }
            item.view = formView
            tabs.addTabViewItem(item)
        }
        if !definitions.isEmpty {
            tabs.selectTabViewItem(at: selectedIndex(in: definitions))
        }

        let root = NSStackView(views: [selector, tabs])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = DesignTokens.Spacing.m
        root.edgeInsets = NSEdgeInsets(
            top: DesignTokens.Spacing.m + 6,
            left: DesignTokens.Spacing.l,
            bottom: DesignTokens.Spacing.m + 6,
            right: DesignTokens.Spacing.l
        )
        root.translatesAutoresizingMaskIntoConstraints = false
        selector.translatesAutoresizingMaskIntoConstraints = false
        selector.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -DesignTokens.Spacing.l * 2).isActive = true
        tabs.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -DesignTokens.Spacing.l * 2).isActive = true
        tabs.heightAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true

        WindowChrome.install(content: root, in: window)
        tabSelector = selector
        tabView = tabs
        selectedTabIdentifier = tabs.selectedTabViewItem?.identifier as? String
        window.layoutIfNeeded()
        restoreScrollState()
        Self.applyMeasuredMinSize(to: window)
    }

    // MARK: - Tabs

    /// Dictation first: trigger key, input device, transcription model and
    /// language are set up once, right after install, before anything is
    /// dictated - input device belongs on this tab, not Meeting's, because
    /// pinning it points the same `AudioRecorder` ordinary dictation runs
    /// through, at a specific microphone. Polish follows directly, since
    /// which model backs each rung only makes sense once Dictation has
    /// already chosen a language and a recogniser. Meeting then groups the
    /// controls needed before a call starts. Learning comes next - it
    /// describes what has already happened, not a choice to make going in.
    /// Appearance is last: how it looks and sounds is what a person tunes
    /// to taste once everything else already works.
    private func rebuildTabs() {
        guard let appDelegate else { return }
        rebuildTabs(definitions: [
            TabDefinition(
                identifier: "Dictation", title: "Dictation", items: [
                    appDelegate.triggerMenuItem(),
                    appDelegate.inputDeviceMenuItem(),
                    appDelegate.transcriptionMenuItem(),
                    appDelegate.languageMenuItem()
                ]
            ),
            TabDefinition(
                identifier: "Polish", title: "Polish",
                items: appDelegate.polishMenuItem().submenu?.items ?? []
            ),
            TabDefinition(
                identifier: "Meeting", title: "Meeting",
                items: appDelegate.meetingMenuItems()
            ),
            TabDefinition(
                identifier: "Learning", title: "Learning",
                items: appDelegate.learningMenuItem().submenu?.items ?? []
            ),
            TabDefinition(
                identifier: "Appearance", title: "Appearance", items: [
                    appDelegate.animationMenuItem(),
                    appDelegate.soundMenuItem(),
                    appDelegate.screenDimMenuItem()
                ]
            )
        ])
        if selectedTabIdentifier == "Meeting" {
            refreshMeetingReadiness()
        }
    }

    private var meetingReadinessLabel: NSTextField?
    private var meetingReadinessTask: Task<Void, Never>?

    private func refreshMeetingReadiness() {
        meetingReadinessTask?.cancel()
        let choice = MeetingBrainSettings.choice()
        meetingReadinessTask = Task { @MainActor [weak self] in
            let readiness = await BrainReadinessProbe.shared.probe(choice)
            guard !Task.isCancelled, let self else { return }
            self.meetingReadinessLabel?.stringValue = readiness.summary
        }
    }

    @objc private func tabSelectionChanged(_ sender: NSSegmentedControl) {
        guard let tabView, let window,
              sender.selectedSegment >= 0,
              sender.selectedSegment < tabView.numberOfTabViewItems else { return }
        captureViewState()
        tabView.selectTabViewItem(at: sender.selectedSegment)
        selectedTabIdentifier = tabView.selectedTabViewItem?.identifier as? String
        if selectedTabIdentifier == "Meeting" {
            refreshMeetingReadiness()
        }
        Self.applyMeasuredMinSize(to: window)
    }

    private func selectedIndex(in definitions: [TabDefinition]) -> Int {
        guard let selectedTabIdentifier,
              let index = definitions.firstIndex(where: { $0.identifier == selectedTabIdentifier }) else {
            return 0
        }
        return index
    }

    private func captureViewState() {
        guard let tabView else { return }
        selectedTabIdentifier = tabView.selectedTabViewItem?.identifier as? String
        for item in tabView.tabViewItems {
            guard let identifier = item.identifier as? String,
                  let scroll = item.view as? NSScrollView else { continue }
            scrollOrigins[identifier] = scroll.contentView.bounds.origin
        }
    }

    private func restoreScrollState() {
        guard let tabView else { return }
        for item in tabView.tabViewItems {
            guard let identifier = item.identifier as? String,
                  let origin = scrollOrigins[identifier],
                  let scroll = item.view as? NSScrollView else { continue }
            scroll.contentView.scroll(to: origin)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    /// A scroll view's fitting size does not measure its document. Reserve a
    /// useful viewport, then let long forms scroll instead of growing forever.
    static func applyMeasuredMinSize(to window: NSWindow) {
        guard let content = WindowChrome.content(in: window) ?? window.contentView else { return }
        var floor = content.fittingSize
        if let tabView = content.subviews.compactMap({ $0 as? NSTabView }).first
            ?? (content as? NSTabView) {
            let chrome = CGSize(width: max(0, floor.width - tabView.fittingSize.width),
                                height: max(0, floor.height - tabView.fittingSize.height))
            for item in tabView.tabViewItems {
                guard let view = item.view else { continue }
                var size = view.fittingSize
                if let document = (view as? NSScrollView)?.documentView {
                    size.width = max(size.width, document.fittingSize.width)
                    size.height = max(200, min(400, document.fittingSize.height))
                }
                floor.width = max(floor.width, size.width + chrome.width)
                floor.height = max(floor.height, size.height + chrome.height)
            }
        }
        window.contentMinSize = floor
    }

}

/// Turns a list of `NSMenuItem`s into a vertical form. One row per item,
/// picked by what the item already is - a submenu becomes a popup button
/// wired to that exact submenu, a clickable leaf becomes a button carrying
/// that item's own target and action, a separator becomes a divider, and a
/// disabled label-only item becomes static text. No item is inspected for
/// what setting it represents; the same four cases cover every tab.
enum SettingsFormView {

    static let toggleIdentifier = SettingsWindowController.toggleIdentifier

    static func build(rows items: [NSMenuItem]) -> NSView {
        let stack = TopAlignedStackView(views: items.map(row(for:)))
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = DesignTokens.Spacing.m
        // The audit's own "fifth, near-miss padding value": top16/left20
        // /bottom16/right20 sat close to, but not on, the 20/18 root-inset
        // pattern `KnowledgeWindowController`, `LiveMeetingWindowController`,
        // `MemoryWindowController` and `SpeakerNamingWindowController` all
        // independently chose (`Spacing.l` leading/trailing, `Spacing.m`
        // plus a fixed 6pt top/bottom - see `LiveMeetingWindowController
        // .buildPanel()`'s own comment for why 18 is kept as that sum
        // rather than promoted to a fifth spacing step). Settings now
        // shares it exactly instead of sitting a few points off.
        stack.edgeInsets = NSEdgeInsets(
            top: DesignTokens.Spacing.m + 6,
            left: DesignTokens.Spacing.l,
            bottom: DesignTokens.Spacing.m + 6,
            right: DesignTokens.Spacing.l
        )
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.widthAnchor.constraint(greaterThanOrEqualToConstant: 420).isActive = true
        for row in stack.arrangedSubviews {
            row.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -DesignTokens.Spacing.l * 2).isActive = true
        }

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = stack
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor)
        ])
        return scroll
    }

    private static func row(for item: NSMenuItem) -> NSView {
        if item.isSeparatorItem {
            let box = NSBox()
            box.boxType = .separator
            return box
        }

        // A custom-view item (the screen dim slider) already carries its own
        // fully wired controls - reuse the view outright rather than
        // building a second one around it.
        if let view = item.view {
            return view
        }

        if let submenu = item.submenu {
            let popup = NSPopUpButton(frame: .zero, pullsDown: false)
            popup.menu = submenu
            popup.isEnabled = item.isEnabled
            popup.toolTip = item.toolTip
            if let selectedIndex = submenu.items.firstIndex(where: { $0.state == .on }) {
                popup.selectItem(at: selectedIndex)
            }
            let label = NSTextField(labelWithString: item.title)
            // 12pt medium -> `DesignTokens.Font.heading` (13pt semibold):
            // this is the row's own name label, the same "sidebar row
            // title"/"panel's own name label" case that token's own doc
            // comment names.
            label.font = DesignTokens.Font.heading
            label.lineBreakMode = .byTruncatingTail
            label.toolTip = item.title
            label.widthAnchor.constraint(equalToConstant: 160).isActive = true
            popup.setContentHuggingPriority(.defaultLow, for: .horizontal)
            popup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let stack = NSStackView(views: [label, popup])
            stack.orientation = .horizontal
            stack.spacing = DesignTokens.Spacing.s
            stack.alignment = .firstBaseline
            if item.title.hasPrefix("Input device") {
                let caption = NSTextField(labelWithString: "Dictation and meetings")
                caption.font = DesignTokens.Font.caption
                caption.textColor = DesignTokens.Color.textSecondary
                caption.isEditable = false
                caption.isBordered = false
                caption.drawsBackground = false
                let container = NSStackView(views: [stack, caption])
                container.orientation = .vertical
                container.alignment = .leading
                container.spacing = 2
                return container
            }
            return stack
        }

        if item.action != nil {
            if item.identifier?.rawValue == Self.toggleIdentifier {
                let button = SettingsActionButton(menuItem: item, toggle: true)
                button.state = item.state
                button.isEnabled = item.isEnabled
                button.toolTip = item.toolTip
                return button
            }
            let button = SettingsActionButton(menuItem: item, toggle: false)
            button.isEnabled = item.isEnabled
            button.toolTip = item.toolTip
            button.image = item.image
            button.imagePosition = item.image == nil ? .noImage : .imageLeading
            return button
        }

        let label = NSTextField(labelWithString: item.title)
        label.font = DesignTokens.Font.caption
        label.textColor = DesignTokens.Color.textSecondary
        label.isEnabled = false
        return label
    }
}

private final class SettingsActionButton: NSButton {
    private var forwarder: SettingsMenuActionForwarder!

    init(menuItem: NSMenuItem, toggle: Bool) {
        super.init(frame: .zero)
        title = menuItem.title
        if toggle {
            setButtonType(.switch)
            bezelStyle = .regularSquare
        } else {
            bezelStyle = .rounded
        }
        forwarder = SettingsMenuActionForwarder(menuItem: menuItem)
        target = forwarder
        action = #selector(SettingsMenuActionForwarder.invoke(_:))
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

private final class SettingsMenuActionForwarder: NSObject {
    private let menuItem: NSMenuItem

    init(menuItem: NSMenuItem) {
        self.menuItem = menuItem
    }

    @objc func invoke(_ sender: Any?) {
        guard let target = menuItem.target as? NSObject,
              let action = menuItem.action else { return }
        _ = target.perform(action, with: menuItem)
    }
}
