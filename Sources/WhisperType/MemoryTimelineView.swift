import AppKit

/// The dictation timeline as a notched wheel.
///
/// The row on the centre line is the one being read; three rows above and below
/// are what was said before and after it, dimming with distance. Two fingers on
/// the trackpad move through history and the trackpad ticks once per row that
/// crosses the line, so the list can be scanned by feel without watching it.
@MainActor
final class MemoryTimelineView: NSView {

    private var entries: [TranscriptLog.Entry] = []
    private var timeline = MemoryTimeline(count: 0)
    private let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "d MMM  HH:mm"
        return formatter
    }()

    /// Called whenever the centred row changes, so the window can show which
    /// dictation is being read.
    var onCenterChanged: ((TranscriptLog.Entry?) -> Void)?

    var centeredEntry: TranscriptLog.Entry? {
        guard !entries.isEmpty else { return nil }
        return entries[timeline.centerIndex]
    }

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }

    func load(entries: [TranscriptLog.Entry], matches: [Int], center: Int?) {
        self.entries = entries
        timeline = MemoryTimeline(count: entries.count, matches: matches, centeredOn: center)
        needsDisplay = true
        onCenterChanged?(centeredEntry)
    }

    // MARK: - Input

    override func scrollWheel(with event: NSEvent) {
        // Natural scrolling reverses the sign; following it keeps the gesture
        // matching every other list on the machine.
        let delta = event.isDirectionInvertedFromDevice ? event.scrollingDeltaY : -event.scrollingDeltaY
        if delta != 0, timeline.scroll(by: delta) { tick() }

        // `scroll(by:)` leaves `offset` wherever the trackpad delta landed,
        // which is almost never a whole row - that fractional remainder is
        // what used to draw a row sliced in half at the edge once the finger
        // stopped. We snap it away here, using NSEvent's own phase and
        // momentumPhase - the same pair NSScrollView watches internally to
        // know a scroll has settled - rather than a fixed idle timer, which
        // would either fire mid-flick or lag behind a gesture that carried no
        // momentum at all. A plain (non-trackpad) mouse wheel reports neither
        // phase, and each of its ticks already is the whole gesture, so that
        // case settles immediately too.
        let atRest = (event.phase.isEmpty && event.momentumPhase.isEmpty)
            || (event.phase == .ended && event.momentumPhase.isEmpty)
            || event.momentumPhase == .ended
        if atRest {
            // Rows here are uniform height (`MemoryTimeline.pointsPerRow`), so
            // the nearest boundary is the single rounding step `centerIndex`
            // already performs - no per-row walk needed.
            timeline.center(on: timeline.centerIndex)
        }

        if delta != 0 || atRest {
            needsDisplay = true
        }
    }

    override func keyDown(with event: NSEvent) {
        let step: Int
        switch event.keyCode {
        case 125: step = 1        // arrow down
        case 126: step = -1       // arrow up
        default:
            super.keyDown(with: event)
            return
        }
        let target = event.modifierFlags.contains(.command)
            ? timeline.match(after: timeline.centerIndex, forward: step > 0)
            : timeline.centerIndex + step
        guard let target else { NSSound.beep(); return }
        if timeline.center(on: target) { tick() }
        needsDisplay = true
    }

    private func tick() {
        // .alignment is the dry notch macOS uses for snapping, not a buzz.
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .drawCompleted)
        onCenterChanged?(centeredEntry)
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill()
        dirtyRect.fill()
        guard !entries.isEmpty else {
            drawPlaceholder()
            return
        }

        let rowHeight = bounds.height / CGFloat(MemoryTimeline.context * 2 + 1)
        let drift = timeline.fractionalDrift * rowHeight
        let centerRow = CGFloat(MemoryTimeline.context)

        // The centre band is drawn first so every row sits on top of it.
        let band = NSRect(x: 0, y: centerRow * rowHeight, width: bounds.width, height: rowHeight)
        NSColor.controlAccentColor.withAlphaComponent(0.14).setFill()
        band.fill()
        NSColor.controlAccentColor.withAlphaComponent(0.45).setFill()
        NSRect(x: 0, y: band.minY, width: bounds.width, height: 1).fill()
        NSRect(x: 0, y: band.maxY - 1, width: bounds.width, height: 1).fill()

        for (slot, index) in timeline.visibleIndices.enumerated() {
            guard let index else { continue }
            let distance = abs(CGFloat(slot) - centerRow)
            let y = CGFloat(slot) * rowHeight - drift
            draw(entry: entries[index],
                 isMatch: timeline.matches.contains(index),
                 isCentered: slot == Int(centerRow),
                 distance: distance,
                 in: NSRect(x: 0, y: y, width: bounds.width, height: rowHeight))
        }
    }

    private func draw(
        entry: TranscriptLog.Entry,
        isMatch: Bool,
        isCentered: Bool,
        distance: CGFloat,
        in rect: NSRect
    ) {
        // Rows fade with distance from the line, which is what makes the centre
        // read as "here" without a heavy selection box.
        let fade = max(0.28, 1 - distance * 0.26)
        let inset = rect.insetBy(dx: 14, dy: 4)

        if isMatch {
            NSColor.systemYellow.withAlphaComponent(0.5 * fade).setFill()
            NSRect(x: 4, y: rect.midY - 3, width: 6, height: 6).fill()
        }

        let stampAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular),
            .foregroundColor: NSColor.tertiaryLabelColor.withAlphaComponent(fade)
        ]
        let stamp = formatter.string(from: entry.date) as NSString
        let stampWidth: CGFloat = 92
        stamp.draw(
            in: NSRect(x: inset.minX, y: inset.midY - 7, width: stampWidth, height: 14),
            withAttributes: stampAttributes
        )

        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let textAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: isCentered ? 14 : 12,
                                     weight: isCentered ? .medium : .regular),
            .foregroundColor: (isCentered ? NSColor.labelColor : NSColor.secondaryLabelColor)
                .withAlphaComponent(fade),
            .paragraphStyle: style
        ]
        let text = entry.corrected.trimmingCharacters(in: .whitespacesAndNewlines) as NSString
        text.draw(
            in: NSRect(x: inset.minX + stampWidth, y: inset.midY - 9,
                       width: inset.width - stampWidth, height: 18),
            withAttributes: textAttributes
        )
    }

    private func drawPlaceholder() {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        let text = "Nothing in memory to scroll through yet." as NSString
        text.draw(
            in: NSRect(x: 0, y: bounds.midY - 9, width: bounds.width, height: 18),
            withAttributes: [
                .font: NSFont.systemFont(ofSize: 12),
                .foregroundColor: NSColor.tertiaryLabelColor,
                .paragraphStyle: style
            ]
        )
    }
}
