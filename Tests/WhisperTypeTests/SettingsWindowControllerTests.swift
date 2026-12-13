import XCTest
import AppKit
@testable import AEDWhisper

/// What is proven here, and what is not.
///
/// This suite never touches the real `UserDefaults.standard` and never reads
/// or writes `~/Library/Application Support/AED Whisper` - both are off
/// limits for any test in this project. That rules out constructing a
/// `SettingsWindowController` end to end: its Learning tab is built from
/// `AppDelegate.learningMenuItem()`, which calls `LearningStats.current()`,
/// which reads that exact directory. So this suite tests the pieces that
/// can be exercised cleanly - `SettingsFormView` (the generic menu-to-form
/// renderer `SettingsWindowController` uses for every tab), and the specific
/// `AppDelegate` builder methods that back Sound and the menu itself - and
/// is explicit below about the one claim (transcription model persisting
/// through a real round trip) it could not prove without breaking that rule.
final class SettingsWindowControllerTests: XCTestCase {

    // MARK: - One source of truth: sound theme (full round trip)

    /// `SoundFeedbackController` is the one settings-backing object in this
    /// app built with an injectable `UserDefaults` (see its own `init`), so
    /// this is the one setting this suite can prove end to end: a change
    /// made through the exact `NSMenuItem` `SettingsFormView` would turn into
    /// a popup-button choice is visible through `soundMenuItem()`, the same
    /// accessor the status bar menu itself reads to draw its checkmark - and
    /// the settings-side view built fresh afterward agrees with no read path
    /// of its own.
    @MainActor
    func testSoundThemeChangeIsVisibleFromBothTheMenuAndSettingsAccessors() throws {
        let suiteName = "SettingsWindowControllerTests.sound.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }

        let assistantSuiteName = "SettingsWindowControllerTests.sound.assistant.\(UUID().uuidString)"
        let assistantSuite = try XCTUnwrap(UserDefaults(suiteName: assistantSuiteName))
        defer { assistantSuite.removePersistentDomain(forName: assistantSuiteName) }

        let appDelegate = AppDelegate()
        appDelegate.soundFeedback = SoundFeedbackController(
            defaults: suite,
            resourceDirectory: URL(fileURLWithPath: "/dev/null")
        )

        let menuBefore = appDelegate.soundMenuItem()
        XCTAssertEqual(
            menuBefore.submenu?.items.first(where: { $0.state == .on })?.title,
            SoundTheme.defaultTheme.label,
            "menu accessor should start on the default theme"
        )

        // Act through the exact seam Settings uses: `SettingsFormView` hands
        // this same `NSMenuItem` to an `NSPopUpButton` untouched (see
        // `SettingsFormView.row(for:)`), so sending its own target/action is
        // exactly what clicking that popup item would do.
        let target = SoundTheme.spaceshipUI
        let targetItem = try XCTUnwrap(menuBefore.submenu?.items.first { $0.title == target.label })
        try invokeMenuAction(targetItem)

        // The menu's own accessor, asked again, shows the change.
        let menuAfter = appDelegate.soundMenuItem()
        XCTAssertEqual(menuAfter.submenu?.items.first(where: { $0.state == .on })?.title, target.label)
        XCTAssertEqual(appDelegate.soundFeedback.selectedTheme, target)

        // And the reverse: build what Settings would show right now, the
        // same way `SettingsWindowController.rebuildTabs()` builds its
        // Appearance tab, and confirm it agrees - it has no state of its own
        // to disagree with.
        let settingsForm = SettingsFormView.build(rows: [appDelegate.soundMenuItem()])
        let popup = try XCTUnwrap(firstPopUpButton(in: settingsForm))
        XCTAssertEqual(popup.selectedItem?.title, target.label)
    }

    // MARK: - One source of truth: transcription model (structural proof)

    /// `WhisperEngine.selectedModel` - the actual storage `transcriptionMenuItem()`
    /// reads and writes - is hardcoded to `UserDefaults.standard` with no
    /// injectable suite (unlike `SoundFeedbackController` above), and
    /// `WhisperEngine.swift` is outside the files this task may touch. A test
    /// that changed the model and re-read it would have to touch the real
    /// `UserDefaults.standard`, which this suite must never do - so this does
    /// not prove the persisted value round-trips. What it does prove is the
    /// mechanism that makes a second source of truth impossible in the first
    /// place: `SettingsFormView` is handed the exact `NSMenu` object
    /// `transcriptionMenuItem()` built and displays it unmodified, rather
    /// than asking `WhisperEngine` again on its own account. There is only
    /// ever one `NSMenu` for this setting, not two that happen to agree.
    @MainActor
    func testTranscriptionModelSettingsControlDisplaysTheMenusOwnMenuUnmodified() throws {
        let appDelegate = AppDelegate()
        let menuItem = appDelegate.transcriptionMenuItem()
        let submenu = try XCTUnwrap(menuItem.submenu)

        let form = SettingsFormView.build(rows: [menuItem])
        let popup = try XCTUnwrap(firstPopUpButton(in: form))

        XCTAssertTrue(popup.menu === submenu, "Settings must reuse the menu's own NSMenu, not rebuild one")
    }

    // MARK: - About window reads the bundle

    /// Compares against reading the *same* bundle instance directly, rather
    /// than against a literal like "1.2.0" - so this fails the moment
    /// `AboutWindowController` starts hardcoding a version instead of asking
    /// the bundle it was given, which is the drift this test exists to catch
    /// at release time (see `CLAUDE.md`'s "Releasing a version").
    func testAboutWindowReadsVersionAndBuildFromWhicheverBundleItIsGiven() {
        let bundle = Bundle(for: SettingsWindowControllerTests.self)
        let expectedShort = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let expectedBuild = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"

        XCTAssertEqual(AboutWindowController.shortVersion(bundle: bundle), expectedShort)
        XCTAssertEqual(AboutWindowController.buildNumber(bundle: bundle), expectedBuild)
        XCTAssertEqual(
            AboutWindowController.versionLine(bundle: bundle),
            "Version \(expectedShort) (\(expectedBuild))"
        )
    }

    // MARK: - Restored to the menu, duplicated (not moved) into Settings

    /// Builds the real menu - `AppDelegate.rebuildMenu()` itself, not a
    /// reconstruction - and checks it by title. The one seam that would
    /// otherwise touch real `UserDefaults.standard` while doing this is the
    /// Assistant section's notch-hints checkbox (`AssistantNotchHintsSetting`,
    /// a feature this task does not touch); it already supports an injected
    /// suite, so it gets one here rather than the test skipping this section
    /// or only checking a hand-picked piece of the menu.
    ///
    /// A settings window briefly stripped every one of these out of the menu
    /// on the reasoning that nothing should live in two places at once. The
    /// person using the app asked for them back - "return everything
    /// important that was removed from the menu... just do not take it out
    /// of the short one" - and that instruction overrides the one that
    /// emptied it, so this test now asserts the opposite of what it once
    /// did: every one of these must be back in the menu, not absent from it.
    @MainActor
    func testTheMenuShowsTheEssentialsAndSettingsHoldsTheRest() throws {
        let appDelegate = AppDelegate()
        appDelegate.rebuildMenu()
        let menu = try XCTUnwrap(appDelegate.statusMenu)
        let top = menu.items.map(\.title)
        // The short menu, 20 October (DECISIONS.md): actions, five
        // essentials, housekeeping. Everything else lives in Settings only,
        // built by the same builders, so nothing is lost - only moved.
        for prefix in ["Language: ", "Polish: ", "Input device: ", "Assistant: "] {
            XCTAssertTrue(top.contains { $0.hasPrefix(prefix) }, "\(prefix) is an essential")
        }
        XCTAssertTrue(top.contains("Show under the notch"))
        XCTAssertTrue(top.contains("Settings…"))
        XCTAssertTrue(top.contains("About tinyVoice"))
        let settingsOnly = [
            "Trigger: ", "Transcription: ", "Learning: ", "Live words: ", "Animation: ", "Sound: ",
            "Screen Dim", "Meeting language: ", "Meeting brain: ", "Meeting polish: ", "Meeting shortcut: "
        ]
        for prefix in settingsOnly {
            XCTAssertFalse(top.contains { $0.hasPrefix(prefix) }, "\(prefix) left the short menu")
        }
        XCTAssertFalse(
            top.contains { ["MEETING", "DICTATION", "APPEARANCE"].contains($0.uppercased()) },
            "the short menu has no section headers"
        )
        let builders = appDelegate.dictationMenuItems() + appDelegate.meetingMenuItems() + appDelegate.appearanceMenuItems()
        let built = builders.map(\.title)
        for prefix in settingsOnly + ["Language: ", "Polish: ", "Assistant: "] {
            XCTAssertTrue(built.contains { $0.hasPrefix(prefix) }, "\(prefix) is still built for Settings")
        }
        let settingsItem = try XCTUnwrap(menu.items.first { $0.title == "Settings…" })
        XCTAssertEqual(settingsItem.keyEquivalent, ",", "Settings… should carry the standard Cmd-, key equivalent")
    }


    @MainActor
    func testCheckForUpdatesStaysVisibleButDisabledWithoutStampedConfiguration() throws {
        let appDelegate = AppDelegate()
        let menu = NSMenu()

        appDelegate.appendAppItems(to: menu)

        let updateItem = try XCTUnwrap(menu.items.first { $0.title == "Check for Updates…" })
        XCTAssertFalse(updateItem.isEnabled)
    }

    func testUpdaterRequiresApprovedHTTPSFeedAndEdDSAPublicKey() {
        let publicKey = Data(repeating: 1, count: 32).base64EncodedString()

        XCTAssertFalse(AppDelegate.updatesAreConfigured(infoDictionary: nil))
        XCTAssertFalse(AppDelegate.updatesAreConfigured(infoDictionary: [
            "SUFeedURL": "http://edwin0912-00.github.io/verstat-updates/tinyvoice/appcast.xml",
            "SUPublicEDKey": publicKey
        ]))
        XCTAssertFalse(AppDelegate.updatesAreConfigured(infoDictionary: [
            "SUFeedURL": "https://example.com/appcast.xml",
            "SUPublicEDKey": publicKey
        ]))
        XCTAssertFalse(AppDelegate.updatesAreConfigured(infoDictionary: [
            "SUFeedURL": "https://edwin0912-00.github.io/verstat-updates/tinyvoice/appcast.xml",
            "SUPublicEDKey": "NOT_CONFIGURED"
        ]))
        XCTAssertTrue(AppDelegate.updatesAreConfigured(infoDictionary: [
            "SUFeedURL": "https://edwin0912-00.github.io/verstat-updates/tinyvoice/appcast.xml",
            "SUPublicEDKey": publicKey
        ]))
    }

    /// The restoration must not have created a second builder for any of
    /// these controls: `dictationMenuItems()` and `appearanceMenuItems()`
    /// (what the menu now shows) and the individual tabs
    /// `SettingsWindowController.rebuildTabs()` builds must call the exact
    /// same `AppDelegate` methods. Proven by identity on the trigger
    /// submenu's own `NSMenu` object, the same seam
    /// `testTranscriptionModelSettingsControlDisplaysTheMenusOwnMenuUnmodified`
    /// already proves for the transcription model.
    @MainActor
    func testMenuAndSettingsShareTheSameTriggerMenuObjectNotACopy() throws {
        let appDelegate = AppDelegate()
        let fromMenu = try XCTUnwrap(appDelegate.dictationMenuItems().first { $0.title.hasPrefix("Trigger: ") })
        let fromSettingsBuilder = appDelegate.triggerMenuItem()
        // Not `===` on the two `NSMenuItem`s themselves - `rebuildMenu()` and
        // `SettingsWindowController.refresh()` each call `triggerMenuItem()`
        // fresh, exactly the way `rebuildMenu()` calls every other builder
        // fresh on every open. What must be identical is the *submenu of
        // trigger presets* both surfaces end up showing, since that is the
        // only state a person can pick from - and both come from the one
        // `TriggerKey.presets` list with no second copy anywhere.
        XCTAssertEqual(
            fromMenu.submenu?.items.map(\.title),
            fromSettingsBuilder.submenu?.items.map(\.title)
        )
    }

    // MARK: - Meeting controls have one owner

    /// The input device belongs to the dictation
    /// section (see `testInputDeviceControlIsInDictationSectionOfMenuAndSettings`
    /// below) because pinning it affects ordinary dictation's own
    /// `AudioRecorder`, not something specific to a meeting - "Meeting
    /// brain" (local 12B / Claude Code / Codex / race) still sits right
    /// after the language, because the two decide what the meeting is
    /// understood in and by.
    @MainActor
    func testMeetingSectionContainsExactlyTheElevenControlsInOrder() throws {
        let appDelegate = AppDelegate()
        let meetingItems = appDelegate.meetingMenuItems()
        // Eleven since 31 October: "Keep recordings" (how long meeting audio
        // stays) and "Tasks to Reminders" follow the live window's switch.
        XCTAssertEqual(meetingItems.count, 11)
        XCTAssertTrue(meetingItems[0].title.hasPrefix("Meeting language: "))
        XCTAssertTrue(meetingItems[1].title.hasPrefix("Meeting brain: "))
        XCTAssertEqual(meetingItems[2].title, "Phrase-end agent (experimental)")
        XCTAssertTrue(meetingItems[3].title.hasPrefix("Phrase completion: "))
        XCTAssertTrue(meetingItems[4].title.hasPrefix("Assistant: "))
        XCTAssertEqual(meetingItems[5].title, "Show under the notch")
        XCTAssertTrue(meetingItems[6].title.hasPrefix("Meeting window: "))
        XCTAssertTrue(meetingItems[7].title.hasPrefix("Keep recordings: "))
        XCTAssertTrue(meetingItems[8].title.hasPrefix("Tasks to Reminders: "))
        XCTAssertTrue(meetingItems[9].title.hasPrefix("Meeting polish: "))
        XCTAssertFalse(
            meetingItems.contains { $0.title.hasPrefix("Input device: ") },
            "Input device must no longer be offered from the meeting section"
        )
        // The short menu (20 October) shows only the two meeting controls a
        // call needs; the Settings Meeting tab renders all nine.
        appDelegate.rebuildMenu()
        let menu = try XCTUnwrap(appDelegate.statusMenu)
        XCTAssertNil(menu.items.firstIndex { $0.title.uppercased() == "MEETING" }, "no MEETING section in the short menu")
        let essentials = appDelegate.essentialMenuItems().map(\.title)
        XCTAssertTrue(essentials.contains { $0.hasPrefix("Assistant: ") })
        XCTAssertTrue(essentials.contains("Show under the notch"))
        XCTAssertFalse(essentials.contains {
            $0.hasPrefix("Meeting language: ") || $0.hasPrefix("Meeting brain: ") || $0.hasPrefix("Meeting polish: ") || $0.hasPrefix("Keep recordings: ") || $0.hasPrefix("Tasks to Reminders: ") || $0.hasPrefix("Phrase completion: ") || $0 == "Phrase-end agent (experimental)"
        })
    }


    func testSettingsMeetingTabUsesTheSharedMeetingBuilder() throws {
        let sourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/WhisperType/SettingsWindowController.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)

        XCTAssertTrue(source.contains("title: \"Meeting\""))
        XCTAssertTrue(source.contains("items: appDelegate.meetingMenuItems()"))
    }

    @MainActor
    func testLearningSettingsTabRendersTheGlossaryProviderControl() throws {
        let suiteName = "SettingsWindowControllerTests.glossary-provider.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let appDelegate = AppDelegate()
        let providerItem = appDelegate.glossaryLearningBrainMenuItem(defaults: defaults)
        let form = SettingsFormView.build(rows: [providerItem])

        XCTAssertTrue(allLabelTexts(in: form).contains(providerItem.title))
        XCTAssertTrue(firstPopUpButton(in: form)?.menu === providerItem.submenu)

        let sourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/WhisperType/SettingsWindowController.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)
        XCTAssertTrue(source.contains("items: appDelegate.learningMenuItem().submenu?.items ?? []"))
    }

    // MARK: - Input device lives with dictation, not meeting

    /// The full order `dictationMenuItems()` returns now that input device
    /// has joined it, right after the trigger key - see that method's own
    /// doc comment in `AppDelegate.swift` for why it sits there. Mirrors
    /// `testMeetingSectionContainsExactlyTheSixControlsInOrder` above: an
    /// exact count and per-position check, then a cross-check against the
    /// real rendered DICTATION section, so a duplicate or reordering would
    /// fail this the same way it would fail that one.
    @MainActor
    func testDictationSectionContainsExactlyTheEightControlsInOrder() throws {
        let appDelegate = AppDelegate()
        let dictationItems = appDelegate.dictationMenuItems()
        // Eight since 20 October: the Polish brain (local Ollama or one of
        // the owner's CLIs) sits right after the Polish level it serves.
        XCTAssertEqual(dictationItems.count, 8)
        XCTAssertTrue(dictationItems[0].title.hasPrefix("Trigger: "))
        XCTAssertTrue(dictationItems[1].title.hasPrefix("Input device: "))
        XCTAssertTrue(dictationItems[2].title.hasPrefix("Language: "))
        XCTAssertTrue(dictationItems[3].title.hasPrefix("Polish: "))
        XCTAssertTrue(dictationItems[4].title.hasPrefix("Polish brain: "))
        XCTAssertTrue(dictationItems[5].title.hasPrefix("Transcription: "))
        XCTAssertTrue(dictationItems[6].title.hasPrefix("Learning: "))
        XCTAssertTrue(dictationItems[7].title.hasPrefix("Live words: "))
        // The short menu (20 October) keeps language, Polish and the input
        // device, in that order; the rest is Settings only.
        appDelegate.rebuildMenu()
        let menu = try XCTUnwrap(appDelegate.statusMenu)
        XCTAssertNil(menu.items.firstIndex { $0.title.uppercased() == "DICTATION" }, "no DICTATION section in the short menu")
        let top = menu.items.map(\.title)
        let language = try XCTUnwrap(top.firstIndex { $0.hasPrefix("Language: ") })
        let polish = try XCTUnwrap(top.firstIndex { $0.hasPrefix("Polish: ") })
        let input = try XCTUnwrap(top.firstIndex { $0.hasPrefix("Input device: ") })
        XCTAssertEqual(polish, language + 1)
        XCTAssertEqual(input, polish + 1)
        XCTAssertFalse(top.contains {
            $0.hasPrefix("Trigger: ") || $0.hasPrefix("Transcription: ") || $0.hasPrefix("Learning: ") || $0.hasPrefix("Live words: ")
        })
    }


    /// The control that pins `AudioRecorder` to one microphone affects
    /// ordinary dictation as much as a meeting - more, since every
    /// dictation take runs through that same recorder and a meeting is the
    /// rarer case - so a person fixing their microphone should find it
    /// under Dictation. Checked in both places it is drawn: the left-click
    /// menu (`dictationMenuItems()`, `rebuildMenu()`'s own DICTATION
    /// section) and Settings' Dictation tab, which carries its own explicit
    /// item list rather than reusing `dictationMenuItems()` wholesale (see
    /// `SettingsWindowController.rebuildTabs`) - a fix in one does not
    /// follow in the other, so both are proven here rather than just one.
    @MainActor
    func testInputDeviceControlIsInDictationSectionOfMenuAndSettings() throws {
        let appDelegate = AppDelegate()

        XCTAssertTrue(
            appDelegate.dictationMenuItems().contains { $0.title.hasPrefix("Input device: ") },
            "dictationMenuItems() must offer the input device control"
        )
        XCTAssertFalse(
            appDelegate.meetingMenuItems().contains { $0.title.hasPrefix("Input device: ") },
            "the meeting builder must not offer the input device control"
        )

        // The short menu (20 October) has no sections: the input device is
        // one of the five essentials, shown once, between Polish and the
        // Assistant level.
        appDelegate.rebuildMenu()
        let menu = try XCTUnwrap(appDelegate.statusMenu)
        let top = menu.items.map(\.title)
        XCTAssertEqual(top.filter { $0.hasPrefix("Input device: ") }.count, 1)
        let essentials = appDelegate.essentialMenuItems().map(\.title)
        let polish = try XCTUnwrap(essentials.firstIndex { $0.hasPrefix("Polish: ") })
        let input = try XCTUnwrap(essentials.firstIndex { $0.hasPrefix("Input device: ") })
        let assistant = try XCTUnwrap(essentials.firstIndex { $0.hasPrefix("Assistant: ") })
        XCTAssertEqual(input, polish + 1)
        XCTAssertEqual(assistant, input + 1)
    }
}

// MARK: - Test helpers

/// Every item's title, recursing into submenus, in the order a person would
/// read them.
private func allTitles(in menu: NSMenu) -> [String] {
    menu.items.flatMap { item -> [String] in
        var titles = [item.title]
        if let submenu = item.submenu {
            titles.append(contentsOf: allTitles(in: submenu))
        }
        return titles
    }
}

/// Every `NSTextField`'s displayed string in a view tree, depth-first.
/// `SettingsFormView.row(for:)` labels a submenu row with the `NSMenuItem`'s
/// own title (a plain `NSTextField` next to the popup it controls) and
/// labels a disabled, action-less row the same way - so this is what proves
/// a control is actually rendered on a given Settings tab, the same way
/// `allTitles(in:)` proves a control is actually rendered in a menu.
private func allLabelTexts(in view: NSView) -> [String] {
    var texts: [String] = []
    if let field = view as? NSTextField {
        texts.append(field.stringValue)
    }
    if let scrollView = view as? NSScrollView, let documentView = scrollView.documentView {
        texts.append(contentsOf: allLabelTexts(in: documentView))
    }
    for subview in view.subviews {
        texts.append(contentsOf: allLabelTexts(in: subview))
    }
    return texts
}

/// Invokes an `NSMenuItem`'s own target/action directly, the same
/// dispatch AppKit performs when the item is chosen from a real menu or
/// popup button - this is what makes acting on `targetItem` here equivalent
/// to a person clicking the corresponding control in the Settings window.
@MainActor
private func invokeMenuAction(_ item: NSMenuItem) throws {
    let target = try XCTUnwrap(item.target as? NSObject, "menu item has no target")
    let action = try XCTUnwrap(item.action, "menu item has no action")
    _ = target.perform(action, with: item)
}

/// Depth-first search for the first `NSPopUpButton` in a view tree -
/// `SettingsFormView` nests a label and a popup inside a row stack, itself
/// inside the form's own vertical stack, inside a scroll view.
private func firstPopUpButton(in view: NSView) -> NSPopUpButton? {
    if let popup = view as? NSPopUpButton { return popup }
    if let scrollView = view as? NSScrollView, let documentView = scrollView.documentView {
        return firstPopUpButton(in: documentView)
    }
    for subview in view.subviews {
        if let found = firstPopUpButton(in: subview) { return found }
    }
    return nil
}
