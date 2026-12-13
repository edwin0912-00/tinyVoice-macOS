import AppKit

protocol TextPasteboard: AnyObject {
    var pasteboardItems: [NSPasteboardItem]? { get }
    var changeCount: Int { get }
    @discardableResult func clearContents() -> Int
    @discardableResult func setString(_ string: String, forType dataType: NSPasteboard.PasteboardType) -> Bool
    @discardableResult func writeObjects(_ objects: [NSPasteboardWriting]) -> Bool
}

extension NSPasteboard: TextPasteboard {}

class TextPaster {
    enum DeliveryResult: Equatable {
        case posted
        case focusChanged
        case clipboardUnavailable
        case keyEventUnavailable
        case superseded
    }

    private let pasteboard: TextPasteboard

    init(pasteboard: TextPasteboard = NSPasteboard.general) {
        self.pasteboard = pasteboard
    }

    /// Sends Return to whatever has focus — used to submit a message the user has
    /// just dictated, without making them reach for the keyboard.
    @discardableResult
    func pressReturn() -> Bool {
        let src = CGEventSource(stateID: .hidSystemState)
        // kVK_Return = 36
        let down = CGEvent(keyboardEventSource: src, virtualKey: 36, keyDown: true)
        let up   = CGEvent(keyboardEventSource: src, virtualKey: 36, keyDown: false)
        guard let down, let up else { return false }
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return true
    }

    /// Test seam: real code compares the live frontmost app against the one
    /// captured when `paste` was called; a test substitutes its own answer so
    /// the decision can be proved without posting a key event. Nil in the app.
    var isFrontmostOverride: ((NSRunningApplication?) -> Bool)?

    /// `completion` distinguishes a posted keystroke from focus loss and a
    /// clipboard write failure. Neither failure should claim delivery.
    ///
    /// Nothing before this checked that the app the user was dictating into
    /// was still the one about to receive Cmd-V, and the pasteboard's own
    /// changeCount cannot stand in for that check: a successful paste is the
    /// target app *reading* the clipboard, which never moves changeCount, so
    /// the only signal this process still has is which app is frontmost. When
    /// it is not the one dictation started with, the keystroke is skipped -
    /// it would land wherever stole focus, not where the user was typing -
    /// and the clipboard is left holding the dictated text instead of being
    /// silently restored over it, so the take is not lost even though it
    /// never got typed.
    func paste(
        text: String,
        shouldPost: (() -> Bool)? = nil,
        completion: ((DeliveryResult) -> Void)? = nil
    ) {
        let pasteboard = self.pasteboard
        let targetApp = NSWorkspace.shared.frontmostApplication
        let isFrontmost = isFrontmostOverride ?? { app in
            guard let app, let current = NSWorkspace.shared.frontmostApplication else { return false }
            return current.processIdentifier == app.processIdentifier
        }

        // Save current pasteboard contents before overwriting
        var savedItems: [[(type: NSPasteboard.PasteboardType, data: Data)]] = []
        if let items = pasteboard.pasteboardItems {
            for item in items {
                var itemData: [(type: NSPasteboard.PasteboardType, data: Data)] = []
                for type in item.types {
                    if let data = item.data(forType: type) {
                        itemData.append((type: type, data: data))
                    }
                }
                if !itemData.isEmpty {
                    savedItems.append(itemData)
                }
            }
        }

        pasteboard.clearContents()
        let clipboardWritten = pasteboard.setString(text, forType: .string)
        let pastedChangeCount = pasteboard.changeCount

        func restoreSavedItems(clearWhenEmpty: Bool = false) {
            guard (clearWhenEmpty || !savedItems.isEmpty),
                  pasteboard.changeCount == pastedChangeCount else { return }
            pasteboard.clearContents()
            var newItems: [NSPasteboardItem] = []
            for itemData in savedItems {
                let item = NSPasteboardItem()
                for (type, data) in itemData {
                    item.setData(data, forType: type)
                }
                newItems.append(item)
            }
            if !newItems.isEmpty { pasteboard.writeObjects(newItems) }
        }

        guard clipboardWritten else {
            // A failed write follows our clearContents; recover the user's
            // clipboard only while we still own this pasteboard revision.
            restoreSavedItems()
            DebugLogger.shared.log("paste aborted: clipboard is unavailable", source: "Paste")
            completion?(.clipboardUnavailable)
            return
        }

        // Small delay so the app has time to receive focus back
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            guard shouldPost?() != false else {
                DebugLogger.shared.log("paste aborted: a newer recording superseded it", source: "Paste")
                restoreSavedItems(clearWhenEmpty: true)
                completion?(.superseded)
                return
            }
            guard isFrontmost(targetApp) else {
                let currentApp = NSWorkspace.shared.frontmostApplication
                DebugLogger.shared.log(
                    "paste aborted: \(targetApp?.localizedName ?? "the target app") is no longer "
                        + "frontmost (now \(currentApp?.localizedName ?? "no app")), "
                        + "dictated text left on the clipboard",
                    source: "Paste"
                )
                completion?(.focusChanged)
                return
            }

            let src = CGEventSource(stateID: .hidSystemState)
            // kVK_ANSI_V = 9
            let down = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: true)
            let up   = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: false)
            guard let down, let up else {
                DebugLogger.shared.log("paste aborted: key event unavailable, dictated text left on the clipboard", source: "Paste")
                completion?(.keyEventUnavailable)
                return
            }
            down.flags = .maskCommand
            up.flags   = .maskCommand
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
            completion?(.posted)

            // Restore previous clipboard contents after paste completes
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                restoreSavedItems()
            }
        }
    }
}
