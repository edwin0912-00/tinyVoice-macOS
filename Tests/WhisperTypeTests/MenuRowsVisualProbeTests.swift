import XCTest
import AppKit
@testable import AEDWhisper

/// Draws the menu's action rows to a PNG so a colour change can be looked at
/// rather than described. Every string, colour and glyph in the image is
/// pulled out of the shipping `NSMenuItem`s that `rebuildMenu()` builds - this
/// is not a mockup of what the rows should say.
///
/// What it does NOT prove: AppKit's own row height, padding and highlight at
/// runtime. The layout here is this file's; only the contents are the app's.
/// For that, open the menu in the installed app.
///
/// Off by default, the same as the other probes: `TINYVOICE_PROBE=1`.
/// `TINYVOICE_PROBE_OUT` sets where the PNG lands.
final class MenuRowsVisualProbeTests: XCTestCase {

    @MainActor
    func testRenderActionRowsToPNG() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["TINYVOICE_PROBE"] == "1")

        let appDelegate = AppDelegate()
        appDelegate.rebuildMenu()
        let menu = try XCTUnwrap(appDelegate.statusMenu)
        let anchor = try XCTUnwrap(menu.items.firstIndex { $0.title.hasPrefix("Start meeting") })
        let start = menu.items[..<anchor].lastIndex { $0.isSeparatorItem }.map { $0 + 1 } ?? 0
        let end = menu.items[anchor...].firstIndex { $0.isSeparatorItem } ?? menu.items.endIndex
        let rows = Array(menu.items[start..<end])

        let rowHeight: CGFloat = 26
        let width: CGFloat = 320
        let inset: CGFloat = 14
        let size = NSSize(width: width, height: rowHeight * CGFloat(rows.count) + 16)

        let image = NSImage(size: size)
        image.lockFocus()
        NSColor(calibratedWhite: 0.13, alpha: 1).setFill()
        NSBezierPath(roundedRect: NSRect(origin: .zero, size: size), xRadius: 8, yRadius: 8).fill()

        for (index, row) in rows.enumerated() {
            let y = size.height - 8 - rowHeight * CGFloat(index + 1)
            if let glyph = row.image {
                let box = NSRect(x: inset, y: y + (rowHeight - 15) / 2, width: 15, height: 15)
                glyph.draw(in: box)
            }
            let text = row.attributedTitle ?? NSAttributedString(
                string: row.title,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 13),
                    .foregroundColor: NSColor.white
                ]
            )
            text.draw(at: NSPoint(x: inset + 24, y: y + (rowHeight - text.size().height) / 2))
        }
        image.unlockFocus()

        let tiff = try XCTUnwrap(image.tiffRepresentation)
        let rep = try XCTUnwrap(NSBitmapImageRep(data: tiff))
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        let out = ProcessInfo.processInfo.environment["TINYVOICE_PROBE_OUT"]
            ?? NSTemporaryDirectory() + "menu-action-rows.png"
        try png.write(to: URL(fileURLWithPath: out))
        print("menu rows PNG: \(out)")
        for row in rows {
            let colour = (row.attributedTitle?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)?
                .usingColorSpace(.deviceRGB)
            let rgb = colour.map { "rgb(\(Int($0.redComponent * 255)),\(Int($0.greenComponent * 255)),\(Int($0.blueComponent * 255)))" } ?? "system"
            print("row: \(row.title)  \(rgb)")
        }
    }

    /// The whole status-bar menu, top to bottom, as the owner reads it:
    /// every top-level row, separators as hairlines, submenu arrows on the
    /// right. Used to show a menu change as a before/after pair.
    /// `TINYVOICE_PROBE_FULL_OUT` sets where the PNG lands.
    @MainActor
    func testRenderWholeMenuToPNG() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["TINYVOICE_PROBE"] == "1")
        let appDelegate = AppDelegate()
        appDelegate.rebuildMenu()
        let menu = try XCTUnwrap(appDelegate.statusMenu)
        let rows = menu.items
        let rowHeight: CGFloat = 24
        let separatorHeight: CGFloat = 11
        let width: CGFloat = 340
        let inset: CGFloat = 14
        var height: CGFloat = 16
        for row in rows { height += row.isSeparatorItem ? separatorHeight : rowHeight }
        let size = NSSize(width: width, height: height)
        let image = NSImage(size: size)
        image.lockFocus()
        NSColor(calibratedWhite: 0.13, alpha: 1).setFill()
        NSBezierPath(roundedRect: NSRect(origin: .zero, size: size), xRadius: 10, yRadius: 10).fill()
        var y = size.height - 8
        for row in rows {
            if row.isSeparatorItem {
                y -= separatorHeight
                NSColor(calibratedWhite: 1, alpha: 0.12).setFill()
                NSRect(x: inset, y: y + separatorHeight / 2, width: width - 2 * inset, height: 1).fill()
                continue
            }
            y -= rowHeight
            if let glyph = row.image {
                glyph.draw(in: NSRect(x: inset, y: y + (rowHeight - 15) / 2, width: 15, height: 15))
            }
            let colour: NSColor = row.isEnabled ? .white : NSColor(calibratedWhite: 1, alpha: 0.45)
            let text = row.attributedTitle ?? NSAttributedString(
                string: row.title,
                attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: colour]
            )
            text.draw(at: NSPoint(x: inset + 24, y: y + (rowHeight - text.size().height) / 2))
            if row.state == .on {
                NSAttributedString(string: "✓", attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: colour])
                    .draw(at: NSPoint(x: inset + 6, y: y + 5))
            }
            if row.submenu != nil {
                NSAttributedString(string: "▸", attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: colour])
                    .draw(at: NSPoint(x: width - inset - 10, y: y + 5))
            }
        }
        image.unlockFocus()
        let tiff = try XCTUnwrap(image.tiffRepresentation)
        let rep = try XCTUnwrap(NSBitmapImageRep(data: tiff))
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        let out = ProcessInfo.processInfo.environment["TINYVOICE_PROBE_FULL_OUT"]
            ?? NSTemporaryDirectory() + "menu-whole.png"
        try png.write(to: URL(fileURLWithPath: out))
        print("whole menu PNG: \(out) rows=\(rows.count)")
    }
}
