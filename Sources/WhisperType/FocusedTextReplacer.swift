import AppKit
import ApplicationServices

/// Replaces text that was already typed into another application, in place.
///
/// Pasting a better version underneath the old one is not an improvement, it is
/// duplication. So the previous paste is located in the focused field through
/// the Accessibility API and swapped for the new text — and only when the field
/// still holds exactly what was pasted, character for character. Anything else
/// (the user typed on, focus moved, the app exposes nothing) fails cleanly and
/// the caller falls back to a normal paste.
enum FocusedTextReplacer {

    /// The range that holds `previous` immediately before the caret, or nil when
    /// the field no longer ends with it.
    static func trailingRange(in text: NSString, caret: Int, previous: NSString) -> NSRange? {
        guard previous.length > 0, caret >= previous.length, caret <= text.length else { return nil }
        let range = NSRange(location: caret - previous.length, length: previous.length)
        guard text.substring(with: range) == previous as String else { return nil }
        return range
    }

    /// The last range that holds `previous` ending at or before the caret, or
    /// nil when the field does not contain it before the caret. The polish
    /// that lands seconds after a paste uses this: measured 20-30 October,
    /// 32 of 59 answers found the owner already typing past the paste, and
    /// the trailing check refused every one of them. An exact match earlier
    /// in the field is still that paste, and only that paste is replaced.
    static func lastRange(of previous: NSString, in text: NSString, caret: Int) -> NSRange? {
        guard previous.length > 0, caret >= previous.length, caret <= text.length else { return nil }
        let searchRange = NSRange(location: 0, length: caret)
        let found = text.range(of: previous as String, options: [.backwards, .literal], range: searchRange)
        return found.location == NSNotFound ? nil : found
    }

    @discardableResult
    static func replaceTrailing(_ previous: String, with replacement: String) -> Bool {
        replace(previous, with: replacement, anywhereBeforeCaret: false)
    }

    /// The same swap, but the paste may sit anywhere before the caret.
    @discardableResult
    static func replaceLastOccurrence(_ previous: String, with replacement: String) -> Bool {
        replace(previous, with: replacement, anywhereBeforeCaret: true)
    }

    private static func replace(_ previous: String, with replacement: String, anywhereBeforeCaret: Bool) -> Bool {
        guard AXIsProcessTrusted(), !previous.isEmpty else { return false }

        let systemWide = AXUIElementCreateSystemWide()
        var focusedRef: AnyObject?
        guard AXUIElementCopyAttributeValue(
            systemWide,
            kAXFocusedUIElementAttribute as CFString,
            &focusedRef
        ) == .success, let focused = focusedRef else {
            return false
        }
        let element = focused as! AXUIElement

        var valueRef: AnyObject?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &valueRef) == .success,
              let text = valueRef as? String
        else {
            return false
        }

        var rangeRef: AnyObject?
        guard AXUIElementCopyAttributeValue(
            element,
            kAXSelectedTextRangeAttribute as CFString,
            &rangeRef
        ) == .success, let rangeValue = rangeRef else {
            return false
        }
        var selected = CFRange()
        guard AXValueGetValue(rangeValue as! AXValue, .cfRange, &selected) else { return false }

        let caret = selected.location + selected.length
        let target: NSRange?
        if anywhereBeforeCaret {
            target = lastRange(of: previous as NSString, in: text as NSString, caret: caret)
        } else {
            target = trailingRange(in: text as NSString, caret: caret, previous: previous as NSString)
        }
        guard let target else { return false }

        var cfTarget = CFRange(location: target.location, length: target.length)
        guard let axRange = AXValueCreate(.cfRange, &cfTarget) else { return false }
        guard AXUIElementSetAttributeValue(
            element,
            kAXSelectedTextRangeAttribute as CFString,
            axRange
        ) == .success else {
            return false
        }
        return AXUIElementSetAttributeValue(
            element,
            kAXSelectedTextAttribute as CFString,
            replacement as CFTypeRef
        ) == .success
    }
}
