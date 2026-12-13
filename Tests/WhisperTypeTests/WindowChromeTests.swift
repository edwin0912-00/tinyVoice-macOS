import AppKit
import XCTest
@testable import AEDWhisper

@MainActor
final class WindowChromeTests: XCTestCase {
    func testOpaqueFallbackKeepsControlsAndResizesWithoutClipping() {
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 300))
        let control = NSButton(title: "Open meeting", target: nil, action: nil)
        content.addSubview(control)
        let surface = WindowSurface(content: content, reduceTransparency: true)
        surface.frame.size = NSSize(width: 620, height: 410)
        surface.layoutSubtreeIfNeeded()
        XCTAssertTrue(surface.isOpaque)
        XCTAssertTrue(control.superview === content)
        XCTAssertTrue(content.superview === surface)
        XCTAssertEqual(content.frame, surface.bounds)
    }

    func testSystemGlassOwnsTheActualContentView() throws {
        guard #available(macOS 26.0, *) else { throw XCTSkip("Native glass requires macOS 26") }
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 300))
        let surface = WindowSurface(content: content, reduceTransparency: false)
        let glass = try XCTUnwrap(surface.subviews.first as? NSGlassEffectView)
        XCTAssertTrue(glass.contentView === content)
        XCTAssertEqual(glass.style, .regular)
        XCTAssertFalse(surface.isOpaque)
    }

    func testRefreshingWindowReplacesOneShellWithoutWrappingHostedContent() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let old = NSView()
        WindowChrome.install(content: old, in: window)
        let updated = NSView()
        WindowChrome.install(content: updated, in: window)
        let surface = try XCTUnwrap(window.contentView as? WindowSurface)
        XCTAssertTrue(surface.content === updated)
        XCTAssertTrue(WindowChrome.content(in: window) === updated)
        XCTAssertFalse(updated is WindowSurface)
    }
}
