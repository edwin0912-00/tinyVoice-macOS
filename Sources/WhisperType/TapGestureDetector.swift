import Foundation

/// Reads the trigger key's tap gestures, which are distinct both from dictation
/// (a hold) and from a single accidental brush of the key.
///
/// It works on the raw key-down/key-up pair: a tap fast enough to feel like a
/// gesture is cancelled before the recorder starts, so nothing downstream of the
/// recording pipeline ever sees it.
///
/// All three gestures share their first tap, so none of them can be acted on
/// immediately — each has to wait out the window to learn whether another tap
/// follows:
///   - tap, then quiet   → submit with Return, but only just after a paste
///   - tap tap, quiet    → paste the last transcript again
///   - tap tap tap       → run the last dictation through the full model
///
/// The window widens once a run has started: the second tap has to arrive
/// within `doubleTapWindow`, the third within the longer `tripleTapWindow`.
///
/// Only the triple tap acts at once: nothing can follow it.
struct TapGestureDetector {

    enum Action: Equatable {
        case none
        /// Wait `RecordingDurationPolicy.doubleTapWindow`; if nothing follows,
        /// the gesture was a single tap.
        case awaitSingleTap
        /// Two taps so far — a paste, unless a third tap turns it into a refine.
        case awaitDoubleTap
        /// Three taps: act now.
        case refineLastPaste
        /// A hold began — any pending gesture must be abandoned.
        case cancelPendingTap
    }

    private var tapCount = 0
    private var lastTapAt: Date?

    mutating func register(held: TimeInterval, at moment: Date) -> Action {
        guard RecordingDurationPolicy.isStrayTap(duration: held) else {
            let hadPendingTap = lastTapAt != nil
            reset()
            return hadPendingTap ? .cancelPendingTap : .none
        }

        let gap = lastTapAt.map { moment.timeIntervalSince($0) }
        let continuesGesture: Bool
        switch (gap, tapCount) {
        case (nil, _):
            continuesGesture = false
        case (let gap?, 1):
            continuesGesture = RecordingDurationPolicy.isDoubleTap(gapSincePreviousTap: gap)
        case (let gap?, _):
            // The run is already going, so the hand is allowed to be slower.
            continuesGesture = RecordingDurationPolicy.isTripleTap(gapSincePreviousTap: gap)
        }
        tapCount = continuesGesture ? tapCount + 1 : 1
        lastTapAt = moment

        switch tapCount {
        case 1:
            return .awaitSingleTap
        case 2:
            return .awaitDoubleTap
        default:
            reset()
            return .refineLastPaste
        }
    }

    mutating func reset() {
        tapCount = 0
        lastTapAt = nil
    }
}
