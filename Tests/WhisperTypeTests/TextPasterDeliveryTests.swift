import XCTest
import AppKit
@testable import AEDWhisper

/// `TextPaster.paste` used to write the clipboard, wait 0.05 s, post Cmd-V
/// blind, and restore the old clipboard 0.3 s later regardless of anything -
/// nothing checked that the app the user was dictating into was still
/// frontmost, and nothing noticed when the keystroke could only have landed
/// somewhere else. A take could vanish with no error and no way to get it
/// back.
///
/// `isFrontmostOverride` is the seam that proves the fix without posting a
/// real Cmd-V: production code compares the live frontmost app to the one
/// captured when `paste` was called, and these tests substitute their own
/// answer instead. Only the rejection path is exercised here - the accepting
/// path falls through to the real `CGEvent` post, which a test must never
/// trigger on a shared machine.
final class TextPasterDeliveryTests: XCTestCase {

    private final class MemoryPasteboard: TextPasteboard {
        var pasteboardItems: [NSPasteboardItem]? = []
        var changeCount = 0
        var refusesWrites = false
        var refusesNextStringWrite = false

        @discardableResult func clearContents() -> Int {
            pasteboardItems = []
            changeCount += 1
            return changeCount
        }

        @discardableResult func setString(_ string: String, forType type: NSPasteboard.PasteboardType) -> Bool {
            if refusesNextStringWrite {
                refusesNextStringWrite = false
                return false
            }
            guard !refusesWrites else { return false }
            let item = NSPasteboardItem()
            item.setString(string, forType: type)
            pasteboardItems = [item]
            changeCount += 1
            return true
        }

        @discardableResult func writeObjects(_ objects: [NSPasteboardWriting]) -> Bool {
            guard !refusesWrites else { return false }
            pasteboardItems = objects.compactMap { $0 as? NSPasteboardItem }
            changeCount += 1
            return true
        }

        func string(forType type: NSPasteboard.PasteboardType) -> String? {
            pasteboardItems?.first?.string(forType: type)
        }
    }

    private let pasteboard = MemoryPasteboard()

    func testPasteReportsFailureWhenFrontmostAppChangedBeforeTheKeystroke() {
        let paster = TextPaster(pasteboard: pasteboard)
        paster.isFrontmostOverride = { _ in false } // focus moved during the 0.05 s delay

        let reported = expectation(description: "completion called")
        var result: TextPaster.DeliveryResult?
        paster.paste(text: "дослівний текст диктовки") { delivery in
            result = delivery
            reported.fulfill()
        }
        wait(for: [reported], timeout: 1)

        XCTAssertEqual(result, .focusChanged, "the caller must know why the keystroke was not sent")
    }

    func testPasteLeavesDictatedTextOnTheClipboardInsteadOfRestoringOverIt() {
        let paster = TextPaster(pasteboard: pasteboard)
        paster.isFrontmostOverride = { _ in false }
        pasteboard.clearContents()
        pasteboard.setString("what was there before", forType: .string)

        let reported = expectation(description: "completion called")
        paster.paste(text: "дослівний текст диктовки") { _ in reported.fulfill() }
        wait(for: [reported], timeout: 1)

        XCTAssertEqual(
            pasteboard.string(forType: .string), "дослівний текст диктовки",
            "a lost take must still be recoverable from the clipboard, not silently erased by the restore"
        )

        // The 0.3 s restore is unconditional in the old code; prove it does
        // not fire even after its own delay has passed.
        let stillThere = expectation(description: "restore did not overwrite the take")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { stillThere.fulfill() }
        wait(for: [stillThere], timeout: 1)
        XCTAssertEqual(pasteboard.string(forType: .string), "дослівний текст диктовки")
    }

    /// The override receives the app that was frontmost when `paste` was
    /// called, not a fresh read at keystroke time - proving the check is
    /// "did focus move since we started" and not just "is anything focused."
    func testPasteChecksAgainstTheAppCapturedWhenPasteWasCalled() {
        let paster = TextPaster(pasteboard: pasteboard)
        var seenTarget: NSRunningApplication?
        var sawCall = false
        paster.isFrontmostOverride = { app in
            sawCall = true
            seenTarget = app
            return false // still avoid the real keystroke
        }

        let reported = expectation(description: "completion called")
        paster.paste(text: "будь-який текст") { _ in reported.fulfill() }
        wait(for: [reported], timeout: 1)

        XCTAssertTrue(sawCall)
        XCTAssertEqual(
            seenTarget?.processIdentifier, NSWorkspace.shared.frontmostApplication?.processIdentifier,
            "nothing else changed the frontmost app between paste() and the check, so it must be the same one"
        )
    }

    func testClipboardWriteFailureNeverReportsDelivery() {
        pasteboard.refusesWrites = true
        let paster = TextPaster(pasteboard: pasteboard)
        var didCheckFocus = false
        paster.isFrontmostOverride = { _ in didCheckFocus = true; return false }
        var result: TextPaster.DeliveryResult?
        paster.paste(text: "Keep this take") { result = $0 }
        XCTAssertEqual(result, .clipboardUnavailable)
        XCTAssertFalse(didCheckFocus)
    }

    func testFailedClipboardWriteRestoresPreviousContents() {
        pasteboard.setString("previous clipboard", forType: .string)
        pasteboard.refusesNextStringWrite = true
        let paster = TextPaster(pasteboard: pasteboard)
        var result: TextPaster.DeliveryResult?
        paster.paste(text: "Keep this take") { result = $0 }

        XCTAssertEqual(result, .clipboardUnavailable)
        XCTAssertEqual(pasteboard.string(forType: .string), "previous clipboard")
    }

    func testRefinementPasteCanBeSupersededDuringTheFocusDelay() {
        let paster = TextPaster(pasteboard: pasteboard)
        paster.isFrontmostOverride = { _ in true }
        pasteboard.setString("previous clipboard", forType: .string)
        let reported = expectation(description: "superseded before Cmd-V")
        var result: TextPaster.DeliveryResult?
        paster.paste(text: "finished refinement", shouldPost: { false }) { delivery in
            result = delivery
            reported.fulfill()
        }
        wait(for: [reported], timeout: 1)

        XCTAssertEqual(result, .superseded)
        XCTAssertEqual(pasteboard.string(forType: .string), "previous clipboard")
    }
}
