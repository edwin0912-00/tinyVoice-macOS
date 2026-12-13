import Foundation

/// The scrolling model behind the memory timeline.
///
/// Kept apart from the view because everything that can be wrong here is
/// arithmetic: which row sits on the centre line, when the trackpad has moved
/// far enough to count as another row, and where the ends of history are. The
/// view only draws what this decides.
struct MemoryTimeline: Equatable {

    /// How many rows are visible above and below the centred one.
    static let context = 3
    /// Trackpad points that equal one row. Matched to a comfortable notch: too
    /// small and the list buzzes, too large and it feels stuck.
    static let pointsPerRow: CGFloat = 34

    private(set) var offset: CGFloat = 0
    let count: Int
    /// Indices that matched the query, so the view can mark them and the caller
    /// can jump between them.
    let matches: [Int]

    init(count: Int, matches: [Int] = [], centeredOn index: Int? = nil) {
        self.count = max(0, count)
        self.matches = matches.filter { $0 >= 0 && $0 < count }.sorted()
        if let index { offset = CGFloat(clamp(index)) }
    }

    /// The row currently on the centre line.
    var centerIndex: Int {
        clamp(Int(offset.rounded()))
    }

    /// The rows to draw, centre first in the middle of the returned range. Nil
    /// entries are the empty space past the ends of history, so the centre line
    /// never drifts off the middle of the view.
    var visibleIndices: [Int?] {
        let center = Int(offset.rounded())
        return (-Self.context...Self.context).map { delta in
            let index = center + delta
            return (index >= 0 && index < count) ? index : nil
        }
    }

    /// How far the centred row sits from the line, in rows, for smooth drawing
    /// between notches.
    var fractionalDrift: CGFloat {
        offset - offset.rounded()
    }

    /// Applies a trackpad delta. Returns true when the centred row changed,
    /// which is exactly when the haptic tick should fire.
    @discardableResult
    mutating func scroll(by points: CGFloat) -> Bool {
        guard count > 0 else { return false }
        let before = centerIndex
        // History has ends: scrolling past them must stop rather than wrap, or
        // the reader loses the sense of where "now" is.
        offset = min(max(offset + points / Self.pointsPerRow, 0), CGFloat(count - 1))
        return centerIndex != before
    }

    @discardableResult
    mutating func center(on index: Int) -> Bool {
        guard count > 0 else { return false }
        let before = centerIndex
        offset = CGFloat(clamp(index))
        return centerIndex != before
    }

    /// The next matched row in the given direction, or nil when there is none
    /// left that way.
    func match(after index: Int, forward: Bool) -> Int? {
        forward
            ? matches.first(where: { $0 > index })
            : matches.last(where: { $0 < index })
    }

    private func clamp(_ index: Int) -> Int {
        guard count > 0 else { return 0 }
        return min(max(index, 0), count - 1)
    }
}
