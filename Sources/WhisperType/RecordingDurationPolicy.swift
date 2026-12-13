import Foundation

/// Decides which takes are real dictation and which are stray key taps.
///
/// A quick tap on the trigger produces a fraction of a second of silence. Sending
/// that to the recogniser yields an empty result, which used to surface as a red
/// error and a saved "Retry" recording — noise for something the user never
/// intended to say.
enum RecordingDurationPolicy {

    /// Below this, the take is a tap, not speech: never transcribe it.
    ///
    /// Matched to Parakeet's own floor — it rejects anything under 300 ms of
    /// 16 kHz audio — so a take can never be long enough to attempt and too
    /// short to decode, which used to end in a Whisper fallback on a scrap of
    /// noise.
    static let minimumSpeechDuration: TimeInterval = 0.3

    /// Below this, an empty transcript is the expected outcome rather than a
    /// failure — nobody says anything meaningful in a second and a half of a
    /// half-pressed key. Longer takes that come back empty are real failures and
    /// keep their Retry entry.
    static let plausiblyEmptyDuration: TimeInterval = 1.5

    /// Two stray taps this close together are a deliberate double-tap gesture,
    /// not two accidents.
    static let doubleTapWindow: TimeInterval = 0.6

    static func isStrayTap(duration: TimeInterval) -> Bool {
        duration < minimumSpeechDuration
    }

    /// The third tap gets a longer window than the second. Two quick taps are a
    /// reflex; three in a row is a deliberate sequence, and holding a hand to
    /// 0.6 s twice in a row is harder than it sounds.
    static let tripleTapWindow: TimeInterval = 1.1

    static func isDoubleTap(gapSincePreviousTap: TimeInterval) -> Bool {
        gapSincePreviousTap <= doubleTapWindow
    }

    static func isTripleTap(gapSincePreviousTap: TimeInterval) -> Bool {
        gapSincePreviousTap <= tripleTapWindow
    }

    /// How long a gesture waits to see whether another tap follows it.
    static func windowAfter(tapCount: Int) -> TimeInterval {
        tapCount >= 2 ? tripleTapWindow : doubleTapWindow
    }

    /// How long after a paste a single tap still means "submit this".
    ///
    /// Outside the window a tap does nothing, so an idle brush of the key can
    /// never fire Return into whatever happens to be focused.
    static let submitWindow: TimeInterval = 5

    static func isWithinSubmitWindow(sincePaste: TimeInterval) -> Bool {
        sincePaste >= 0 && sincePaste <= submitWindow
    }

    static func emptyTranscriptIsExpected(duration: TimeInterval) -> Bool {
        duration < plausiblyEmptyDuration
    }
}
